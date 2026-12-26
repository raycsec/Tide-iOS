import UserNotifications
import UIKit

final class ShareReceiver: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ShareReceiver()

    private func isResult(_ request: UNNotificationRequest) -> Bool {
        request.trigger == nil && DownloadResults.Notice.recognizes(request.identifier)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(isResult(notification.request) ? [.banner, .list] : [])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let request = response.notification.request
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { completionHandler(); return }
        // An empty selection opens Downloads only. A result tap must never
        // re-enqueue media, even when a legacy handoff is still in the tray.
        let destination = isResult(request) ? ShareDelivery(title: "", plans: []) : ShareDelivery.read(request)
        guard let packet = destination else { completionHandler(); return }
        Task { @MainActor in
            Incoming.shared.shareRequests.append(packet)
            completionHandler()
        }
    }
}

extension Root {
    @MainActor static func acceptShare(_ packet: ShareDelivery, center: Transfers) {
        center.reload()
        guard !packet.selection.isEmpty else { return }
        let known = Set(center.rows.map(\.id))
        let retries = Space.defaults.object(forKey:"retries") as? Int ?? 2
        let transfers = packet.selection.filter { !known.contains($0.id) }.map { $0.transfer(retries: retries) }
        let ready = BatchDownload.available(transfers, in: center.rows)
        guard !ready.isEmpty else { return }
        RequestTrace.action("share.handoff.accepted",values:["count":String(ready.count)])
        _ = center.enqueuePrepared(ready, title:packet.title)
    }
}
