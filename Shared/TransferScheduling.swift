import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import func WinSDK.MoveFileExW
#endif

extension Transfers {
    /// Reconstruct both the queue and occupied slots from persisted rows.
    /// A restored, deliberately queued row is never an orphaned URLSession task.
    func rebuildAdmission() {
        admission = TransferAdmission()
        guard activeCount > 0 else {return}
        for item in rows.reversed() where item.active {
            admission.add(item.id, in: item.session, waiting: item.pendingAdmission)
        }
    }

    func offer(_ item: Transfer, action: Transfer.Pending) {
        if admission.admit(item.id, in: item.session) {
            begin(item, action: action)
        } else {
            var queued = item
            queued.pendingStart = action
            queued.phase = .waiting
            put(queued)
        }
    }

    func begin(_ item: Transfer, action: Transfer.Pending) {
        var current = item
        current.pendingStart = nil
        switch action {
        case .start: start(current)
        case .retry: retryAdmitted(current)
        case .resume: resumeAdmitted(current)
        }
    }

    func settleAdmission(_ item: Transfer, previous: Transfer?) {
        if let previous, previous.session != item.session {
            admission.release(previous.id, in: previous.session)
            drain(previous.session)
        }
        if !item.active {
            admission.release(item.id, in: item.session)
            drain(item.session)
        } else if previous?.active != true || previous?.pendingStart != item.pendingStart ||
                    previous?.session != item.session {
            admission.add(item.id, in: item.session, waiting: item.pendingAdmission)
        }
    }

    func drain(_ name: String) {
        guard name == Space.own || callbacks[name] != nil,
              admission.ready(in: name), draining.insert(name).inserted else { return }
        // Don't recurse through a long batch of synchronous failures. Keep a
        // background delivery open until all replacement tasks are registered.
        Task { @MainActor in
            defer { draining.remove(name); release(name) }
            var group = 0
            while let id = admission.next(in: name) {
                guard let item = transfer(id), item.session == name, item.phase == .waiting,
                      let action = item.pendingStart else {
                    admission.release(id, in: name)
                    continue
                }
                DiagnosticLog.record(.queued,task:item.id,trace:item.traceID,fields:item.traceFields)
                begin(item, action: action)
                DiagnosticLog.record(.started,task:item.id,elapsedMS:item.elapsedMS,trace:item.traceID)
                group += 1
                if group.isMultiple(of: 8) { await Task.yield() }
            }
        }
    }

    /// Small submissions are already durable when enqueue returns. For large
    /// galleries the main actor only authorizes publication of complete rows.
    func checkpoint(_ queued: [Transfer]) {
        guard !queued.isEmpty else { return }
        if queued.count <= 8 {
            for item in queued {
                guard let current = transfer(item.id, generation: item.generation), current.pendingAdmission else { continue }
                if let failure = current.writeFailure() { stopForBudget(current, failure: failure) }
            }
            return
        }
        let key = UUID()
        let name = Space.own
        pendingValidation[key] = name
        for item in queued { uncheckpointed[item.id] = key }
        #if MAIN_APP
        ProcessingWindow.shared.begin(key)
        #endif
        Task { @MainActor in
            defer {
                #if MAIN_APP
                ProcessingWindow.shared.end(key)
                #endif
                pendingValidation[key] = nil
                release(name)
            }
            var previous: QueuedRecords.Batch?
            for start in stride(from: 0, to: queued.count, by: 8) {
                let waiting = queued[start..<min(start + 8, queued.count)].filter { uncheckpointed[$0.id] == key }
                guard !waiting.isEmpty else { continue }
                let batch = await QueuedRecords.prepare(waiting, reusing: previous)
                var installed = 0
                var nextYield = ContinuousClock.now.advanced(by: .milliseconds(2))
                for record in batch.records {
                    if ContinuousClock.now >= nextYield {
                        await Task.yield()
                        nextYield = ContinuousClock.now.advanced(by: .milliseconds(2))
                    }
                    // A synchronous put or delete owns its state immediately.
                    // Re-enqueueing the same UUID also gives it a new ticket.
                    guard uncheckpointed[record.id] == key else { continue }
                    defer { if uncheckpointed[record.id] == key { uncheckpointed[record.id] = nil } }
                    guard let current = transfer(record.id, generation: record.generation),
                          current.session == name, current.phase == .waiting, current.pendingStart == .start else { continue }
                    if let failure = record.install(at: current.folder) {
                        if FileManager.default.fileExists(atPath: current.folder.path) {
                            rejectDuplicate(current)
                        } else {
                            stopForBudget(current, failure: failure)
                        }
                    } else {
                        installed += 1
                    }
                }
                // Reuse an empty workspace only. A skipped or failed row may
                // still own bytes, so retire its lease before staging more.
                if installed == batch.records.count {
                    previous = batch
                } else {
                    await batch.discard()
                    previous = nil
                }
            }
            if let previous { await previous.discard() }
        }
    }
}

/// Only invisible, leased directories are touched off the main actor. A
/// worker cannot create or repopulate an actual transfer directory.
enum QueuedRecords {
    private static let worker = DispatchQueue(label: "app.raysec.tide.queued-records", qos: .userInitiated)

    private static var root: URL {
        Space.root.appendingPathComponent(StorageMaintenance.queuedRecords, isDirectory: true)
    }

    static func recover() {
        worker.async {
            guard StorageMaintenance.directory(Space.root) else { return }
            StorageMaintenance.trimScratch(in: root, active: StorageMaintenance.ExportLease.active)
        }
    }

    struct Record: Sendable {
        let id: UUID
        let generation: UUID
        let folder: URL
        let failure: DownloadBudget.Failure?

        /// The actor checked the live ticket immediately before this call.
        /// Publish the entire directory in one exclusive same-volume rename.
        @MainActor func install(at destination: URL) -> DownloadBudget.Failure? {
            if let failure { return failure }
            #if canImport(Darwin)
            return renamex_np(folder.path, destination.path, UInt32(RENAME_EXCL)) == 0 ? nil : .space
            #elseif os(Windows)
            let moved = folder.path.withCString(encodedAs: UTF16.self) { source in
                destination.path.withCString(encodedAs: UTF16.self) { target in
                    MoveFileExW(source, target, 0)
                }
            }
            return moved ? nil : .space
            #else
            do { try FileManager.default.moveItem(at: folder, to: destination); return nil }
            catch { return .space }
            #endif
        }
    }

    struct Batch: Sendable {
        let staging: URL
        let remaining: Int64
        let records: [Record]
        let lease: StorageMaintenance.ExportLease?

        func discard() async {
            guard let lease else { return }
            await withCheckedContinuation { continuation in
                worker.async { lease.discard(); continuation.resume() }
            }
        }
    }

    static func prepare(_ rows: [Transfer], reusing previous: Batch? = nil) async -> Batch {
        await withCheckedContinuation { continuation in
            worker.async {
                let staging = previous?.staging ?? root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                // One capacity query per slice. Deduct each encoded row,
                // including the workspace allocation, before opening its file.
                var remaining = min(previous?.remaining ?? .max, Transfer.recordRoom())
                if previous == nil { remaining = max(0, remaining - Transfer.recordOverhead) }
                let lease = previous?.lease ?? (remaining > Transfer.recordOverhead && StorageMaintenance.directory(Space.root)
                    ? try? StorageMaintenance.ExportLease(staging) : nil)
                let records = rows.map { row -> Record in
                    let folder = staging.appendingPathComponent(row.id.uuidString, isDirectory: true)
                    let failure: DownloadBudget.Failure? = lease == nil || remaining <= Transfer.recordOverhead
                        ? .space : row.stageRecord(in: folder, remaining: &remaining)
                    return Record(id: row.id, generation: row.generation, folder: folder, failure: failure)
                }
                continuation.resume(returning: Batch(staging: staging, remaining: remaining, records: records, lease: lease))
            }
        }
    }
}
