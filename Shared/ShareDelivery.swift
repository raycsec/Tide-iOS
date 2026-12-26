import SwiftUI
#if MAIN_APP
import UserNotifications

/// Decode local handoff alerts left by earlier builds. New notifications
/// contain only a result summary and never a selection or a media address.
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

        #if DEBUG && targetEnvironment(simulator)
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
        #endif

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

    private init(openDownloads batch: UUID) {
        id = batch
        title = ""
        selection = []
    }

    #if DEBUG && targetEnvironment(simulator)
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
    #endif

    static func read(_ request: UNNotificationRequest) -> Self? {
        // A result tap opens Downloads only, even if an old selection was
        // unexpectedly attached. Never restart transfers from a result.
        if let batch = DownloadResults.Notice.batchID(in: request) {
            return Self(openDownloads: batch)
        }
        guard request.trigger == nil, request.identifier.hasPrefix(prefix),
              let data = request.content.userInfo["tide.selection"] as? Data,
              let packet = try? PropertyListDecoder().decode(Self.self, from: data),
              packet.identifier == request.identifier, packet.selection.allSatisfy(\.valid),
              Set(packet.selection.map(\.id)).count == packet.selection.count else { return nil }
        return packet
    }
}
#endif

/// Normal app previews and the share extension use the same reviewed selection.
struct ShareSubmission {
    typealias Handler = @MainActor (ShareSubmission) -> [UUID]

    let items: [Transfer]
    let title: String
    let cover: Post?
}

private enum ShareSubmissionKey: EnvironmentKey {
    static let defaultValue: ShareSubmission.Handler? = nil
}

extension EnvironmentValues {
    var shareSubmission: ShareSubmission.Handler? {
        get { self[ShareSubmissionKey.self] }
        set { self[ShareSubmissionKey.self] = newValue }
    }
}
