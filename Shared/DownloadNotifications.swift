import Foundation
import UserNotifications

extension DownloadResults.Notice {
    var request: UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }

    static func batchID(in request: UNNotificationRequest) -> UUID? {
        request.trigger == nil ? batchID(for: request.identifier) : nil
    }
}

extension Transfer {
    // Rows created by an earlier extension may have no Live Activity batch.
    var resultBatch: UUID { resultBatchID ?? liveBatch ?? traceID ?? id }
    fileprivate var resultOutcome: DownloadResults.Outcome? {
        switch phase {
        case .waiting, .running, .processing: return nil
        case .paused: return .paused
        case .cancelled: return .cancelled
        case .failed: return .failed
        case .finished: return saved ? .saved : album ? .albumFailed : .local
        }
    }
}

@MainActor final class DownloadNotifications {
    private var results = DownloadResults()
    private var pending = [UUID: (session: String, focus: UUID?, task: Task<Void, Never>)]()

    // A stop or error can be deleted before its last sibling settles. Retain
    // only the result UUID, never a deleted title, transfer ID or outcome.
    private static var file: URL { Space.root.appendingPathComponent(".quiet-results.json") }
    private static func load() -> [UUID] {
        guard let data = StorageMaintenance.read(file, limit: 4096),
              let ids = try? JSONDecoder().decode([UUID].self, from: data), ids.count <= 64 else { return [] }
        return ids
    }
    private lazy var quiet = Self.load()
    private func save() {
        guard StorageMaintenance.directory(Space.root) else { return }
        if quiet.isEmpty {
            if let stamp = StorageMaintenance.Stamp(Self.file) { StorageMaintenance.remove(Self.file, ifUnchanged: stamp) }
            return
        }
        try? JSONEncoder().encode(quiet).write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func removed(_ ids: Set<UUID>, in center: Transfers) {
        var batches = Set<UUID>()
        for id in ids {
            guard let row = center.transfer(id) else { continue }
            if let delivery = pending[row.resultBatch] {
                if (row.resultOutcome?.priority ?? 0) > 1 { pending[row.resultBatch]?.focus = nil }
                else if delivery.focus == id { delivery.task.cancel() }
            }
            if results.discardProblem(id, in: row.resultBatch) { batches.insert(row.resultBatch) }
        }
        guard !batches.isEmpty else { return }
        quiet = Array((quiet.filter { !batches.contains($0) } + batches).suffix(64))
        save()
    }

    private func consume(_ batch: UUID) -> Bool {
        #if MAIN_APP
        guard let index = quiet.firstIndex(of: batch) else { return false }
        quiet.remove(at: index)
        save()
        return true
        #else
        // Only the app edits this shared list. A resumed extension may have
        // been running before the deletion and needs the current value.
        return Self.load().contains(batch)
        #endif
    }

    // A problem disappeared while waiting for authorization settings. Only
    // this narrow case needs to inspect the surviving rows again.
    private static func remainingError(_ batch: UUID, in center: Transfers) -> DownloadResults.Notice? {
        let rows = center.rows
        guard let first = rows.first(where: { $0.resultBatch == batch && ($0.resultOutcome?.priority ?? 0) > 1 }),
              let outcome = first.resultOutcome else { return nil }
        var visible = DownloadResults()
        visible.begin(first.id, in: batch)
        for row in rows where row.id != first.id && row.resultBatch == batch {
            guard let value = row.resultOutcome else { return nil }
            visible.restore(row.id, in: batch, as: value)
        }
        return visible.finish(first.id, in: batch, as: outcome) { id in
            center.transfer(id).map { ($0.title, $0.responseIssueCode) }
        }
    }

    /// Assign before the first start() persists the row. A closed batch's
    /// notification can still be scheduling while the next download starts.
    func prepare(_ item: inout Transfer, replacing previous: Transfer? = nil) {
        item.resultOwnerIsShare = nil
        item.resultBatchID = results.prepare(item.id, activity: item.liveBatch ?? item.id,
                                             replacing: previous?.resultBatch, session: item.session)
    }

    func begin(_ item: Transfer, replacing previous: Transfer? = nil) {
        let owner = item.resultOwnerIsShare.map { $0 ? Space.shareID : Space.mainID } ?? item.session
        results.begin(item.id, in: item.resultBatch, replacing: previous?.resultBatch,
                      activity: item.liveBatch, session: owner)
    }

    func restore(from center: Transfers) {
        let previous = results
        results = DownloadResults()
        guard center.activeCount > 0 else { return }
        for row in center.rows where row.active { begin(row) }
        for row in center.rows {
            if let outcome = row.resultOutcome {
                results.restore(row.id, in: row.resultBatch, as: outcome)
            }
        }
        results.retainRemoved(from: previous) { center.transfer($0) != nil }
    }

    func changed(_ item: Transfer, in center: Transfers) {
        guard let outcome = item.resultOutcome else { return }
        let silent = results.closes(item.id, in: item.resultBatch) && consume(item.resultBatch)
        if silent && item.session == Space.shareID {
            // The app can delete a failed row while the extension still owns
            // its siblings. Check only prior errors in that marked batch.
            results.discardMissingErrors(in: item.resultBatch) {
                StorageMaintenance.directory(Space.root.appendingPathComponent($0.uuidString, isDirectory: true))
            }
        }
        guard let notice = results.finish(item.id, in: item.resultBatch, as: outcome, silenceSuccess: silent, metadata: { id in
                  guard let row = id == item.id ? item : center.transfer(id), row.resultBatch == item.resultBatch else { return nil }
                  return (row.title, row.responseIssueCode)
              }),
              pending[notice.batch] == nil else { return }
        #if !MAIN_APP
        // Without a container the extension is the only owner. Its visible
        // result panel can save or export these files; the app cannot.
        guard Space.shared != nil else { return }
        #endif
        let session = item.session
        let task = Task { @MainActor [weak self, weak center] in
            defer {
                self?.pending[notice.batch] = nil
                center?.release(session)
            }
            let system = UNUserNotificationCenter.current()
            let settings = await system.notificationSettings()
            guard !Task.isCancelled, settings.authorizationStatus == .authorized, settings.alertSetting == .enabled else { return }
            var result = notice
            if self?.pending[notice.batch]?.focus == nil {
                guard let center, let current = Self.remainingError(notice.batch, in: center) else { return }
                result = current
            }
            do {
                try await system.add(result.request)
            } catch {
                DiagnosticLog.record(.operationError, code: (error as NSError).code,
                                     fields: ["operation": "notification.result"])
            }
        }
        pending[notice.batch] = (session, notice.focus, task)
    }

    // Finish the short scheduling call before returning the last background
    // session callback to iOS, or closing an extension that completed early.
    func isDelivering(in session: String) -> Bool {
        pending.values.contains { $0.session == session }
    }

    #if !MAIN_APP
    func waitForResult(of item: Transfer) async {
        await pending[item.resultBatch]?.task.value
    }
    #endif
}
