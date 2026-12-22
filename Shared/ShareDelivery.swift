import SwiftUI
import UserNotifications

/// Only local, user-initiated notifications carry a selection. Never accept
/// transfer state, file paths, cookies or request headers from a URL scheme.
struct ShareDelivery: Codable, Identifiable {
    struct Selection: Codable {
        let id: UUID
        let title: String
        let site: Site
        let asset: Resource
        let source: URL?
        let album: Bool
        let expectedCount: Int?
        let traceID: UUID?
        let linkBatch: String?
        let linkNumber: Int?

        init(_ item: Transfer) {
            id = item.id
            title = item.title
            site = item.site
            var selected = item.asset
            selected.sounds = []
            asset = selected
            source = item.source
            album = item.album
            expectedCount = item.expectedCount
            traceID = item.traceID
            linkBatch = item.linkBatch
            linkNumber = item.linkNumber
        }

        var valid: Bool {
            let related = [source, asset.preview, asset.photoSource, asset.stream?.master, asset.stream?.audio]
            let addresses = asset.urls + asset.audio + asset.motion + related.compactMap { $0 }
            return !asset.urls.isEmpty && addresses.allSatisfy { url in
                url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil && url.password == nil
            }
        }
        func transfer(retries: Int) -> Transfer {
            var task = Transfer(id: id, title: title, site: site, asset: asset, album: album,
                                retries: RetryPolicy.count(retries), source: source, expectedCount: expectedCount)
            task.traceID = traceID
            task.linkBatch = linkBatch
            task.linkNumber = linkNumber
            return task
        }
    }

    static let prefix = "app.raysec.tide.share."
    let id: UUID
    let title: String
    let selection: [Selection]
    var identifier: String { Self.prefix + id.uuidString }

    init(title: String, plans: [Transfer]) {
        id = UUID()
        self.title = title
        selection = plans.map(Selection.init)
    }

    func payload() throws -> Data {
        guard selection.allSatisfy(\.valid) else { throw Problem("无法交接下载。") }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    static func read(_ request: UNNotificationRequest) -> Self? {
        guard request.trigger == nil, request.identifier.hasPrefix(prefix),
              let data = request.content.userInfo["tide.selection"] as? Data,
              let packet = try? PropertyListDecoder().decode(Self.self, from: data),
              packet.identifier == request.identifier, packet.selection.allSatisfy(\.valid),
              Set(packet.selection.map(\.id)).count == packet.selection.count else { return nil }
        return packet
    }

    #if !MAIN_APP
    func notify() async throws {
        let system = UNUserNotificationCenter.current()
        let settings = await system.notificationSettings()
        guard settings.authorizationStatus == .authorized, settings.alertSetting == .enabled else {
            throw Problem("通知不可用")
        }
        let content = UNMutableNotificationContent()
        content.title = tr("拾流")
        content.body = selection.isEmpty ? tr("下载已开始，轻点查看进度。") :
            fmt("轻点在拾流中开始下载 %ld 项。", selection.count)
        content.userInfo = ["tide.selection": try payload()]
        try await system.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
    #endif
}

/// Normal app previews and the share extension use the same reviewed selection.
struct ShareSubmission {
    let items: [Transfer]
    let title: String
    let cover: Post?
}
extension EnvironmentValues {
    @Entry var shareSubmission: (@MainActor (ShareSubmission) -> [UUID])? = nil
}
