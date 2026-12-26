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
    private var pending = [UUID: (session: String, task: Task<Void, Never>)]()

    /// Assign before the first start() persists the row. A closed batch's
    /// notification can still be scheduling while the next download starts.
    func prepare(_ item: inout Transfer, replacing previous: Transfer? = nil) {
        item.resultBatchID = results.prepare(item.id, activity: item.liveBatch ?? item.id,
                                             replacing: previous?.resultBatch)
    }

    func begin(_ item: Transfer, replacing previous: Transfer? = nil) {
        results.begin(item.id, in: item.resultBatch, replacing: previous?.resultBatch, activity: item.liveBatch)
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
        guard let outcome = item.resultOutcome,
              let notice = results.finish(item.id, in: item.resultBatch, as: outcome, metadata: { id in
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
            guard settings.authorizationStatus == .authorized, settings.alertSetting == .enabled else { return }
            do {
                try await system.add(notice.request)
            } catch {
                DiagnosticLog.record(.operationError, code: (error as NSError).code,
                                     fields: ["operation": "notification.result"])
            }
        }
        pending[notice.batch] = (session, task)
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
