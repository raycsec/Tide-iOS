import UserNotifications
import UIKit
import SwiftUI

/// A response belongs to its destination scene. Keep cold-launch responses
/// until that scene can consume them, even if another iPad window is active.
struct ShareRequest: Identifiable {
    let id = UUID()
    let packet: ShareDelivery
    let scene: String?
    let resultBatch: UUID?
}

struct ShareSceneReader: UIViewRepresentable {
    @Binding var identifier: String?
    let onFirstDisplay: @MainActor () -> Void
    @Environment(\.scenePhase) private var phase

    final class Reader: UIView {
        var identifier: Binding<String?>?
        private var pending: (@MainActor () -> Void)?
        private var updates: UIUpdateLink?
        private var delivered = false

        private func publish(_ scene: UIWindowScene) {
            let id = scene.session.persistentIdentifier
            if identifier?.wrappedValue != id { identifier?.wrappedValue = id }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard let window else { return }
            // Scene routing remains available before activation and on reattachment.
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window, let scene = window.windowScene else { return }
                self.publish(scene)
            }
            observeIfNeeded()
        }

        func requestDisplay(_ action: (@MainActor () -> Void)?) {
            guard !delivered else { return }
            pending = action
            if action == nil { stop() } else { observeIfNeeded() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // A zero-size background can acquire its first real bounds after
            // the initial update. Ask once more only when it becomes visible.
            if let updates, !updates.requiresContinuousUpdates, visibleScene != nil {
                updates.requiresContinuousUpdates = true
            }
        }

        private func stop() {
            updates?.isEnabled = false
            updates = nil
        }

        private var visibleScene: UIWindowScene? {
            guard let window, let scene = window.windowScene, scene.activationState == .foregroundActive,
                  !bounds.isEmpty, window.bounds.intersects(convert(bounds, to: window)) else { return nil }
            var node: UIView? = self
            while let view = node {
                guard !view.isHidden, view.alpha > 0 else { return nil }
                node = view.superview
            }
            return scene
        }

        private func observeIfNeeded() {
            guard window != nil, pending != nil, updates == nil else { return }
            let link = UIUpdateLink(view: self)
            updates = link
            // UIKit calls this after the Core Animation commit. Request an
            // update even when this launch has no animation or user input.
            link.addAction(to: .afterUpdateComplete) { [weak self] link, _ in
                guard let self, self.updates === link else { link.isEnabled = false; return }
                // Remain a passive observer while hidden. A later layout,
                // visibility change or activation can deliver the first frame.
                if link.requiresContinuousUpdates { link.requiresContinuousUpdates = false }
                guard let scene = self.visibleScene, let action = self.pending else { return }
                self.delivered = true
                self.pending = nil
                self.stop()
                self.publish(scene)
                action()
            }
            link.requiresContinuousUpdates = true
            link.isEnabled = true
        }
    }

    func makeUIView(context: Context) -> Reader {
        let view = Reader()
        view.identifier = $identifier
        view.isUserInteractionEnabled = false
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Reader, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height,
              width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateUIView(_ view: Reader, context: Context) {
        view.identifier = $identifier
        view.requestDisplay(phase == .active ? onFirstDisplay : nil)
    }

    static func dismantleUIView(_ view: Reader, coordinator: ()) {
        view.identifier = nil
        view.requestDisplay(nil)
    }
}

/// A fresh identity also resets search and scrolling for repeated taps on
/// the same link. Keep IDs, never a stale copy of a transfer's phase.
struct DownloadDestination: Identifiable {
    let id = UUID()
    let ids: [UUID]? // nil opens all downloads. An empty list means the records were removed.

    private static func ordered(_ rows: [Transfer], matching: (Transfer) -> Bool) -> Self {
        var problems = [UUID](), others = [UUID]()
        for row in rows where matching(row) {
            if row.phase == .failed || (row.phase == .finished && row.album && !row.saved) {
                problems.append(row.id)
            } else { others.append(row.id) }
        }
        return Self(ids: problems + others)
    }

    @MainActor static func result(_ batch: UUID, in center: Transfers) -> Self {
        ordered(center.rows) { $0.resultBatch == batch }
    }

    @MainActor static func activity(_ url: URL, in center: Transfers) -> Self {
        guard url.absoluteString.utf8.count <= 512,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return Self(ids: nil) }
        func value(_ key: String) -> UUID? {
            guard let token = query.first(where: { $0.name == key })?.value, token.utf8.count == 36 else { return nil }
            return UUID(uuidString: token)
        }
        // The visible item may belong to a second background session sharing
        // the same Island. Its own ID is more precise than the card's batch.
        let item = value("transfer")
        if let item, center.transfer(item) != nil { return Self(ids: [item]) }
        if let batch = value("activity") {
            let linked = DownloadActivity.linkedBatches(batch)
            return ordered(center.rows) { $0.liveBatch.map(linked.contains) == true }
        }
        return Self(ids: item == nil ? nil : [])
    }
}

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
            let scene = response.targetScene?.session.persistentIdentifier
            let batch = DownloadResults.Notice.batchID(in: request)
            Incoming.shared.receive(ShareRequest(packet: packet, scene: scene, resultBatch: batch))
            completionHandler()
        }
    }
}

extension Root {
    @MainActor static func acceptShare(_ packet: ShareDelivery, center: Transfers) {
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
