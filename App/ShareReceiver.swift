import UserNotifications
import UIKit

final class ShareReceiver: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ShareReceiver()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(DownloadResults.Notice.batchID(in: notification.request) != nil ? [.banner, .list] : [])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let request = response.notification.request
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let packet = ShareDelivery.read(request) else { completionHandler(); return }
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
