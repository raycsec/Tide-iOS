import Foundation

enum LocalStorage {
    private static let fm = FileManager.default
    private static let scratch = StorageMaintenance.scratchRoots
    private static let keys: Set<URLResourceKey> = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey, .fileSizeKey
    ]

    struct ThumbnailContext: Sendable {
        var protected = Set<UUID>()
        var promised: Int64 = 0
    }

    @MainActor static func thumbnailContext() -> ThumbnailContext {
        let center = Transfers.shared
        var result = ThumbnailContext(promised:center.monitor.reserved)
        guard center.activeCount > 0 else { return result }
        result.protected.reserveCapacity(center.activeCount)
        let rows = center.rows
        for i in rows.indices where rows[i].active { result.protected.insert(rows[i].id) }
        return result
    }

    static func thumbnailBudget(promised: Int64) -> StorageMaintenance.ThumbnailBudget {
        StorageMaintenance.ThumbnailBudget(available:DownloadBudget.freeBytes(at:Space.root),
            reserve:DownloadBudget.reserve,promised:promised)
    }

    static func trimThumbnails(all: Bool, context: ThumbnailContext) {
        let budget = thumbnailBudget(promised:context.promised)
        StorageMaintenance.trimThumbnails(in:Space.root,all:all,maxBytes:budget.bytes,
            maxCount:budget.count,keeping:context.protected)
    }

    private struct Completed: Sendable {
        let id: UUID
        let generation: UUID
        let names: Transfer.OutputNames

        func outputs(in folder: URL) -> [URL] {
            let result = folder.appendingPathComponent(names.result)
            return names.kind == .live ? [result, folder.appendingPathComponent("paired.mov")] : [result]
        }
    }

    private struct Tasks: Sendable {
        var busy = Set<UUID>()
        var unfinished = Set<UUID>()
        var finished = [UUID:Completed]()

        init(_ rows: [Transfer]) {
            for row in rows {
                if row.active || row.pendingAdmission { busy.insert(row.id) }
                if row.phase == .finished {
                    finished[row.id] = Completed(id:row.id, generation:row.generation, names:row.outputNames)
                } else { unfinished.insert(row.id) }
            }
        }
    }

    // File identifiers and output names only. Do not retain all transfer URLs
    // or create a Task per file while walking the sandbox.
    private static func tasks() async -> Tasks {
        Tasks(await MainActor.run { Transfers.shared.rows })
    }

    // The owner roots are normalized once. Resolve system aliases above
    // them, never follow links inside the trees or count a nested root twice.
    private static func scan(_ dir: URL, skipping: Set<String> = [], report: inout DiskReport,
                             classify: (URL, ArraySlice<String>) -> StorageArea) {
        guard !Task.isCancelled else { return }
        guard StorageMaintenance.directory(dir) else {
            if fm.fileExists(atPath:dir.path) { report.incomplete = true }
            return
        }
        let canonical = dir.resolvingSymlinksInPath()
        let depth = canonical.pathComponents.count
        var hadError = false
        defer { if hadError { report.incomplete = true } }
        guard let files = fm.enumerator(at:canonical,includingPropertiesForKeys:Array(keys),
            options:[], errorHandler:{ _,_ in hadError = true; return !Task.isCancelled }) else {
            report.incomplete = true
            return
        }
        for case let url as URL in files {
            if Task.isCancelled { return }
            guard let info = try? url.resourceValues(forKeys:keys) else {
                hadError = true
                files.skipDescendants()
                continue
            }
            if info.isSymbolicLink == true || (info.isDirectory == true && skipping.contains(url.standardizedFileURL.path)) {
                files.skipDescendants()
                continue
            }
            guard info.isRegularFile == true else { continue }
            let size = Int64(info.totalFileAllocatedSize ?? info.fileAllocatedSize ?? info.fileSize ?? 0)
            report.add(classify(url, url.pathComponents.dropFirst(depth)),size)
        }
    }

    static func report() async -> DiskReport {
        var result = DiskReport()
        let home = URL(fileURLWithPath:NSHomeDirectory(),isDirectory:true).resolvingSymlinksInPath()
        let pairs = URL.cachesDirectory.appendingPathComponent("TidePaired",isDirectory:true)
        let dirs = scratch.map { URL.temporaryDirectory.appendingPathComponent($0,isDirectory:true) }
        let skip = Set(([Space.root,DiagnosticLog.directory,pairs]+dirs)
            .filter(StorageMaintenance.directory).map { $0.resolvingSymlinksInPath().path })
        scan(Bundle.main.bundleURL,report:&result) { _,_ in .bundle }
        scan(home,skipping:skip,report:&result) { _,parts in StorageArea.home(parts) }
        let network = URLCache.shared
        result.networkInMemory = network.currentMemoryUsage > 0
        result.assign(Int64(network.currentDiskUsage),from:.managedCaches,to:.network)
        scan(DiagnosticLog.directory,report:&result) { _,parts in
            parts.count == 1 ? .cache(.logs) : .unknown
        }
        let occupied = await PairCache.shared.occupiedKeys()
        scan(pairs,report:&result) { _,parts in
            guard parts.count > 1, let id = parts.first, StorageMaintenance.digest(id) else { return .unknown }
            return occupied.contains(id) ? .busyFiles : .cache(.livePhotos)
        }
        for root in dirs {
            guard let kind = CacheKind.scratch(root.lastPathComponent) else { continue }
            scan(root,report:&result) { _,parts in
                guard parts.count > 1, let id = parts.first, UUID(uuidString:id) != nil else { return .unknown }
                let owner = root.appendingPathComponent(id,isDirectory:true)
                return inUse(owner) ? .busyFiles : .cache(kind)
            }
        }

        let queue = await tasks()
        // A folder normally contains only a record and its media. Only open
        // the checkpoint when a possible intermediate is actually present.
        var inspected: UUID?
        var removable = Set<String>()
        scan(Space.root,report:&result) { url,parts in
            guard let first = parts.first else { return .unknown }
            if parts.count == 1 { return StorageArea.rootFile(first) }
            let rest = parts.dropFirst()
            guard let next = rest.first else { return .unknown }
            switch first {
            case "Details": return .details
            case "PhotoRefs": return .photoIndex
            case StreamRetirement.bin:
                return parts.count >= 3 && StreamRetirement.owns(next) ? .cache(.fragments) : .unknown
            case StorageMaintenance.queuedRecords:
                guard parts.count >= 3, UUID(uuidString:next) != nil else { return .unknown }
                let staged = Space.root.appendingPathComponent(first).appendingPathComponent(next,isDirectory:true)
                return inUse(staged) ? .busyFiles : .cache(.fragments)
            default: break
            }
            guard let id = UUID(uuidString:first) else { return .unknown }
            let nested = rest.count > 1
            let active = queue.busy.contains(id) || (queue.finished[id] == nil && !queue.unfinished.contains(id))
            var disposable = false
            if !nested, !active, StorageMaintenance.isWorkFile(next), let row = queue.finished[id] {
                if inspected != id {
                    inspected = id
                    removable.removeAll(keepingCapacity:true)
                    let folder = url.deletingLastPathComponent()
                    StorageMaintenance.inspectCompleted(folder,outputs:row.outputs(in:folder),
                        generation:row.generation,finishedPhase:Transfer.Phase.finished.rawValue) { item,_ in
                        removable.insert(item.lastPathComponent)
                    }
                }
                disposable = removable.contains(next)
            }
            return StorageArea.transfer(next,nested:nested,active:active,
                                        unfinished:queue.unfinished.contains(id),disposable:disposable)
        }
        let capacity = try? home.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey])
        result.deviceFree = capacity?.volumeAvailableCapacityForImportantUsage ?? 0
        return result
    }

    private static func inUse(_ folder: URL) -> Bool {
        StorageMaintenance.ExportLease.active(folder) || MovieFolders.active(folder)
    }

    // Background maintenance keeps its budget and grace periods. A manual
    // selection never calls this broad sweep.
    static func trim(all: Bool, context: ThumbnailContext = ThumbnailContext()) {
        guard !Task.isCancelled else { return }
        StreamRetirement.sweep(in:Space.root)
        trimThumbnails(all:all,context:context)
        for name in scratch {
            guard !Task.isCancelled else { return }
            StorageMaintenance.trimScratch(in:URL.temporaryDirectory.appendingPathComponent(name,isDirectory:true),
                                           active:inUse)
        }
        HistoryItem.maintainSnapshots()
        PhotoIndex.maintain()
    }

    static func recoverScratch(force: Bool) async {
        let key = "storage.lastCompletedTransferCleanup"
        let now = Date()
        if !force, let last = Space.defaults.object(forKey:key) as? Date,
           (0..<86400).contains(now.timeIntervalSince(last)) { return }
        let root = Space.root
        guard !Task.isCancelled, StorageMaintenance.directory(root) else { return }
        let queue = await tasks()
        for (id,row) in queue.finished where !queue.busy.contains(id) {
            if Task.isCancelled { return }
            let folder = root.appendingPathComponent(row.id.uuidString,isDirectory:true)
            StorageMaintenance.trimCompleted(folder,outputs:row.outputs(in:folder),generation:row.generation,
                finishedPhase:Transfer.Phase.finished.rawValue,now:now)
        }
        if !Task.isCancelled { Space.defaults.set(now,forKey:key) }
    }

    @discardableResult static func clear() async -> Bool {
        let failed = await clear(selected:CacheKind.standard,unused:[])
        return failed.isEmpty
    }

    static func clear(selected: Set<CacheKind>, unused: [PhotoIndex.UnusedReference]) async -> Set<CacheKind> {
        guard !selected.isEmpty else { return [] }
        return await StorageSchedule.shared.clearSelected {
            await clearNow(selected,unused:unused)
        }
    }

    private static func clearNow(_ selected: Set<CacheKind>, unused: [PhotoIndex.UnusedReference]) async -> Set<CacheKind> {
        var failed = Set<CacheKind>()
        if selected.contains(.web) { await WebCacheReclaimer.clearAll() }
        if selected.contains(.network) {
            URLCache.shared.removeAllCachedResponses()
            await MediaSize.shared.clearCache()
        }
        if selected.contains(.logs) {
            let success = await DiagnosticLog.clear()
            if !success { failed.insert(.logs) }
        }
        if selected.contains(.livePhotos) { await PairCache.shared.purgeUnused() }
        for name in scratch {
            guard let kind = CacheKind.scratch(name), selected.contains(kind) else { continue }
            let root = URL.temporaryDirectory.appendingPathComponent(name,isDirectory:true)
            StorageMaintenance.trimScratch(in:root,onError:{ _,_ in failed.insert(kind) },active:inUse)
        }
        if selected.contains(.stalePhotoIndex) {
            if !PhotoIndex.clearUnused(unused) { failed.insert(.stalePhotoIndex) }
            await PreviewIndex.shared.purge()
        }
        // A failed queue scan must not block an independent web or log clear.
        let guarded = selected.intersection([.fragments,.thumbnails])
        if !guarded.isEmpty {
            await Transfers.shared.prepare()
            guard await Transfers.shared.inventoryCurrent else { return failed.union(guarded) }
            if selected.contains(.thumbnails) {
                await ImagePipeline.shared.trimMemory()
                AlbumPreview.purge()
                await RecordCoverStore.shared.clearCachedFrames()
                await HistoryCoverStore.shared.purge()
                // A new share-extension folder may appear after admission.
                // Only touch inactive rows confirmed in this inventory.
                let queue = await tasks()
                var eligible = queue.unfinished
                eligible.formUnion(queue.finished.keys)
                eligible.subtract(queue.busy)
                StorageMaintenance.trimThumbnails(in:Space.root,all:true,allowing:eligible)
            }
            if selected.contains(.fragments) {
                StreamRetirement.sweep(in:Space.root)
                if StorageMaintenance.directory(Space.root) {
                    let staged = Space.root.appendingPathComponent(StorageMaintenance.queuedRecords,isDirectory:true)
                    StorageMaintenance.trimScratch(in:staged,onError:{ _,_ in failed.insert(.fragments) },active:inUse)
                }
                await recoverScratch(force:true)
            }
            await Transfers.shared.retryDeferredRecords()
        }
        return failed
    }

    static func scheduleMaintenance() async {
        await StorageSchedule.shared.followForeground {
            guard !Task.isCancelled else { return }
            await DiagnosticLog.maintain()
            guard !Task.isCancelled else { return }
            await PairCache.shared.trim()
            guard !Task.isCancelled else { return }
            let context = await thumbnailContext()
            trim(all:false,context:context)
            guard !Task.isCancelled else { return }
            await recoverScratch(force:false)
        }
    }
}
