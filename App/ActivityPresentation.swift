import Foundation
import UIKit

/// One presentation per ActivityKit batch. Keep a separate copy of the
/// parsed cover so finishing a subset never leaves the last download on screen.
@MainActor final class ActivityPresentation {
    typealias Overview = TransferAttributes.Overview
    private(set) var lead: Transfer?
    private var parsed: Resource?
    private var overview: Overview?
    private var pinned: Task<Data?, Never>?
    private var loading: Task<Void, Never>?
    private var revision = UUID()
    private(set) var focused: UUID?
    private var lastPicture = Date.distantPast
    private var attemptedLocal = false
    private(set) var picture: Data?

    func include(_ row: Transfer) {
        if lead == nil { lead = row }
    }

    func configure(post: Post?, restored: TransferAttributes.ContentState? = nil) {
        if let post, let row = lead, row.traceID == post.id || row.source == post.source {
            let live = post.images.lazy.filter { $0.kind == .live || !$0.motion.isEmpty }.count
            let summary = MediaText.summary(photos: post.images.count-live, live: live,
                                            videos: post.clipGroups.count, text: !post.text.isEmpty)
            overview = Overview(platform: post.site.label, contents: summary)
            parsed = post.images.first ?? post.videos.first
        } else if let restored {
            overview = restored.overview
            if ActivityArtwork.enabled {picture = restored.picture}
        }
        pin()
    }

    private func pin() {
        guard pinned == nil, ActivityArtwork.enabled, let row = lead else {return}
        let cover = parsed
        pinned = Task.detached(priority: .utility) {
            // Reattached and retried tasks may only have the saved snapshot.
            var item = cover
            if item == nil, row.source != nil, let post = await HistoryItem(row).snapshot() {
                item = post.images.first ?? post.videos.first
            }
            guard !Task.isCancelled else {return nil}
            guard let item else {return await ActivityArtwork.read(row.asset,site:row.site,local:row)}
            return await ActivityArtwork.read(item, site:row.site)
        }
    }

    func describe(_ items:[Transfer]) -> Overview? {
        guard let first = items.first else {return overview}
        let works = Set(items.map { $0.traceID?.uuidString ?? $0.source?.absoluteString ?? $0.title })
        if works.count == 1, let overview, overview.groupTitle == nil,
           let lead, lead.traceID == first.traceID || lead.source == first.source {return overview}
        let oneSite = items.allSatisfy { $0.site == first.site }
        let clips = items.lazy.filter { $0.asset.kind == .video }.count
        let live = items.lazy.filter { $0.asset.kind == .live }.count
        let summary = MediaText.summary(photos:items.count-clips-live,live:live,videos:clips)
        return Overview(platform: oneSite ? first.site.label : tr("多平台"), contents: summary,
                        groupTitle: works.count > 1 ? fmt("%ld 个作品", works.count) : nil)
    }

    /// Stay on the current transfer while it is moving. Prefer a row with
    /// bytes to a waiting one. Break ties by original submission order.
    static func focus(_ items:[Transfer], current: UUID?, first: UUID?) -> Transfer? {
        let active = items.filter(\.active)
        func moving(_ row: Transfer) -> Bool {
            (row.receivedBytes ?? 0)>0 || row.progress>0 || row.phase == .processing
        }
        let inFlight = active.filter(moving)
        let options = inFlight.isEmpty ? active : inFlight
        return options.first { $0.id == current } ?? options.first { $0.id == first } ?? options.last
    }

    func advance(_ items:[Transfer], update: @escaping @MainActor (Data?)->Void) {
        guard ActivityArtwork.enabled,
              let row = Self.focus(items,current:focused,first:lead?.id) else {return}
        let hasFile = row.phase == .processing || row.isSecond
        guard row.id != focused || (hasFile && !attemptedLocal) else {return}
        loading?.cancel()
        let token = UUID()
        revision = token
        focused = row.id
        attemptedLocal = hasFile
        let delay = 1.2 - Date().timeIntervalSince(lastPicture)
        loading = Task { [weak self] in
            if delay > 0 {try? await Task.sleep(for:.seconds(min(1.2,delay)))}
            guard !Task.isCancelled, self?.revision == token else {return}
            var data = await ActivityArtwork.read(row.asset,site:row.site,local:row)
            if data == nil, !Task.isCancelled {
                // A gallery thumbnail can finish slightly after the transfer
                // begins. Give it time to join the cache before falling back.
                try? await Task.sleep(for:.milliseconds(450))
                guard !Task.isCancelled, self?.revision == token else {return}
                data = await ActivityArtwork.read(row.asset,site:row.site,local:row)
            }
            guard let self, !Task.isCancelled, self.revision == token,
                  data != self.picture, ActivityArtwork.enabled else {return}
            self.picture = data
            self.lastPicture = Date()
            update(data)
        }
    }

    func finalPicture(_ rows:[Transfer]) -> Task<Data?, Never>? {
        guard ActivityArtwork.enabled else {return nil}
        let saved = pinned, resource = parsed, original = lead?.id
        let local = rows.first { $0.asset.id == resource?.id && $0.phase == .finished }
            ?? rows.first { $0.id == original && $0.phase == .finished }
            ?? rows.last { $0.phase == .finished } ?? lead
        let prior = picture
        return Task.detached(priority:.utility) {
            if let cover = await saved?.value {return cover}
            guard let local, !Task.isCancelled else {return prior}
            if let resource, let hit = await ActivityArtwork.read(resource,site:local.site) {return hit}
            return await ActivityArtwork.read(local.asset,site:local.site,local:local) ?? prior
        }
    }

    func cancel() {
        focused = nil
        revision = UUID()
        loading?.cancel()
        loading = nil
    }
    func preferenceChanged() {
        cancel()
        focused = nil
        picture = nil
        pinned?.cancel()
        pinned = nil
        if ActivityArtwork.enabled {pin()} else {ActivityArtwork.purge()}
    }
}
