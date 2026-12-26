import Foundation

/// Never run directory walks or JSON decoding on MainActor. A foreground
/// scan has at most two readers (one in the extension) and no per-file tasks.
enum TransferDisk {
    typealias Stamps = [UUID: StorageMaintenance.Stamp]
    struct Batch: Sendable {
        var readFailed = false
        var decoded = [Transfer]()
        var kept = Set<UUID>()
        var stamps = Stamps()
    }
    struct Snapshot: Sendable {
        let fresh: TransferStore
        let kept: Set<UUID>
        let stamps: Stamps
        var rootVersion: StorageMaintenance.Stamp? = nil

        // A directory entry can have disappeared during I/O. Protect edits
        // even for IDs that are no longer in the live collection.
        func applying(to current: TransferStore, changed: Set<UUID>, dirty: Set<UUID>) -> TransferStore? {
            if current.rows.isEmpty && changed.isEmpty { return fresh }
            if fresh.rows.isEmpty && kept.count == current.rows.count && changed.isEmpty && dirty.isEmpty {
                return nil
            }
            let retained = current.rows.filter {
                changed.contains($0.id) || kept.contains($0.id) ||
                ($0.session == Space.own && $0.active) || dirty.contains($0.id)
            }
            let protected = Set(retained.map(\.id)).union(changed)
            let incoming = fresh.rows.filter { !protected.contains($0.id) }
            // An unchanged warm queue, even one with active local transfers,
            // must not rebuild the SwiftUI timeline or its selection.
            if incoming.isEmpty && retained.count == current.rows.count { return nil }
            return TransferStore((retained + incoming).sorted { $0.created > $1.created })
        }
    }

    private static let scanQueue = DispatchQueue(label: "app.raysec.tide.inventory", qos: .userInitiated)
    #if MAIN_APP
    private static let second = DispatchQueue(label: "app.raysec.tide.inventory.secondary", qos: .utility)
    #endif

    private typealias Entry = (id: UUID, folder: URL)

    private static func folders(in root: URL) -> [Entry]? {
        guard StorageMaintenance.directory(root),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path)
        else { return nil }
        return names.compactMap { name in
            guard name.utf8.count == 36, let id = UUID(uuidString: name), id.uuidString == name else { return nil }
            return (id, root.appendingPathComponent(name, isDirectory: true))
        }
    }

    private static func batch(_ folders: ArraySlice<Entry>, known: Stamps) -> Batch {
        let decoder = JSONDecoder()
        var result = Batch()
        for (id, folder) in folders {
            guard StorageMaintenance.directory(folder) else { continue }
            let file = folder.appendingPathComponent("task.json")
            guard let stamp = StorageMaintenance.Stamp(file) else {
                if let recovered = Transfer.recovered(folder, id: id) { result.decoded.append(recovered) }
                continue
            }
            guard stamp.bytes > 0, stamp.bytes <= DownloadBudget.maximumRecordBytes else { continue }
            if stamp.fileNumber != nil, stamp == known[id] {
                result.kept.insert(id)
                result.stamps[id] = stamp
                continue
            }
            // An extension can publish an atomic replacement during a read.
            // Revalidate the entry. Never cache a partial file or use its URLs.
            let payload = try? Data(contentsOf: file, options: .mappedIfSafe)
            if let data = payload,
               data.count == stamp.bytes, StorageMaintenance.Stamp(file) == stamp,
               let item = try? decoder.decode(Transfer.self, from: data), item.id == id, item.safeRecord {
                result.decoded.append(item)
                if !item.active, stamp.fileNumber != nil { result.stamps[id] = stamp }
            } else if StorageMaintenance.Stamp(file) != stamp,
                      let data = StorageMaintenance.read(file, limit: DownloadBudget.maximumRecordBytes),
                      let item = try? decoder.decode(Transfer.self, from: data), item.id == id, item.safeRecord {
                result.decoded.append(item)
            } else if payload == nil && StorageMaintenance.Stamp(file) == stamp {
                // A protected file can have readable metadata but inaccessible
                // bytes. Retain the old index and retry before attaching delegates.
                result.readFailed = true
            }
        }
        return result
    }

    // Synchronous diagnostic reader. Production launch always uses read(known:).
    static func records() -> [Transfer] {
        guard let folders = folders(in: Space.root) else { return [] }
        return batch(folders[...], known: [:]).decoded.sorted { $0.created > $1.created }
    }

    private static func run<T: Sendable>(_ queue: DispatchQueue, _ job: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { result in
            queue.async { result.resume(returning: job()) }
        }
    }

    static func rootChanged(since stamp: StorageMaintenance.Stamp?) async -> Bool {
        guard let stamp else { return true }
        return await run(scanQueue) { StorageMaintenance.Stamp(Space.root, type: .typeDirectory) != stamp }
    }

    static func read(known: Stamps, in root: URL = Space.root) async -> Snapshot? {
        let (version, list) = await run(scanQueue) {
            (StorageMaintenance.Stamp(root, type: .typeDirectory), folders(in: root))
        }
        guard let dirs = list else { return nil }
        #if MAIN_APP
        #if os(iOS)
        let singleLane = ProcessInfo.processInfo.isLowPowerModeEnabled
        #else
        let singleLane = false
        #endif
        if dirs.count >= 96 && !singleLane {
            let mid = dirs.count / 2
            async let first = run(scanQueue) { batch(dirs[..<mid], known: known) }
            async let last = run(second) { batch(dirs[mid...], known: known) }
            var result = await first
            let other = await last
            result.readFailed = result.readFailed || other.readFailed
            result.decoded.append(contentsOf: other.decoded)
            result.kept.formUnion(other.kept)
            result.stamps.merge(other.stamps) { old, _ in old }
            return snapshot(result, expected: dirs.count, version: version)
        }
        #endif
        return await run(scanQueue) { snapshot(batch(dirs[...], known: known), expected: dirs.count, version: version) }
    }

    private static func snapshot(_ result: Batch, expected: Int, version: StorageMaintenance.Stamp?) -> Snapshot? {
        guard !result.readFailed else { return nil }
        // The extension creates the directory before publishing task.json.
        // Publishing within that directory does not change the root stamp.
        let complete = result.decoded.count + result.kept.count == expected
        return Snapshot(fresh: TransferStore(result.decoded.sorted { $0.created > $1.created }),
                        kept: result.kept, stamps: result.stamps, rootVersion: complete ? version : nil)
    }
}

/// All mutations go through the main actor. Only metadata is cached here.
/// Waiters share one scan. Changes during I/O always win over its snapshot,
/// including removal, a newer generation or a live URLSession callback.
@MainActor final class TransferInventory {
    private var known = TransferDisk.Stamps()
    private var pending: Task<Void, Never>?
    private var edits = Set<UUID>()
    private(set) var ready = false
    private(set) var current = false
    private(set) var rootVersion: StorageMaintenance.Stamp?

    func changed(_ id: UUID) {
        if pending != nil { edits.insert(id) }
        else { known.removeValue(forKey: id) }
    }

    func read(initialOnly: Bool, requireFresh: Bool = false,
              load: @escaping @Sendable (TransferDisk.Stamps) async -> TransferDisk.Snapshot? = { await TransferDisk.read(known: $0) },
              publish: @escaping @MainActor (TransferDisk.Snapshot, Set<UUID>) -> Void) async {
        if let pending {
            await pending.value
            if !requireFresh { return }
        }
        if initialOnly && current { return }
        if let pending { await pending.value; return }
        let baseline = known
        let task = Task { @MainActor in
            #if MAIN_APP && DEBUG && targetEnvironment(simulator)
            if let probe = FirstInputProbe.current { await probe.pauseFirstRead() }
            EmptyLaunchProbe.willRead()
            #endif
            let result = await load(baseline)
            let changed = edits
            edits.removeAll(keepingCapacity: false)
            pending = nil
            current = result != nil
            guard let result else {
                for id in changed { known.removeValue(forKey: id) }
                return
            }
            rootVersion = result.rootVersion
            known = result.stamps
            for id in changed { known.removeValue(forKey: id) }
            ready = true
            publish(result, changed)
        }
        pending = task
        await task.value
    }
}
