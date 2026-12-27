import Foundation

/// The active picture belongs to exactly one transfer. The parsed cover
/// lives separately and is considered only when publishing the result.
@MainActor final class ActivityPresentation {
    typealias Overview = TransferAttributes.Overview
    typealias Current = TransferAttributes.Current
    private(set) var lead: Transfer?
    private(set) var focused: UUID?
    private(set) var picture: Data?
    private var ordinals = [UUID: Int]()
    private var parsed: Resource?
    private var overview: Overview?
    private var pinned: Task<ActivityArtwork.Cover, Never>?
    private var loading: Task<Void, Never>?
    private var waiting: ActivityArtwork.Subscription?
    private var focusedAsset: UUID?
    private var revision = UUID()
    private var attempted: Lookup?

    func include(_ row: Transfer) {
        if lead == nil { lead = row }
        if ordinals[row.id] == nil { ordinals[row.id] = ordinals.count + 1 }
    }

    func configure(post: Post?, restored: TransferAttributes.ContentState? = nil) {
        if let post, let row = lead, row.site == post.site,
           row.source.map({ $0 == post.source }) ?? (row.traceID == post.id) {
            let live = post.images.lazy.filter { $0.kind == .live || !$0.motion.isEmpty }.count
            let summary = MediaText.summary(photos: post.images.count - live, live: live,
                                            videos: post.clipGroups.count, text: !post.text.isEmpty)
            overview = Overview(platform: post.site.label, contents: summary)
            parsed = post.images.first ?? post.videos.first
        } else if let restored {
            overview = restored.overview
        }
        // An old widget can carry pixels with no transfer ID. Never restore
        // those into a new active row, even if the title or post matches.
        if let id = restored?.current?.id, ordinals[id] != nil {
            cancel()
            focused = id
            if ActivityArtwork.enabled, let image = restored?.picture,
               !image.isEmpty, image.count <= TransferAttributes.ContentState.thumbnailLimit {
                picture = image
            }
        } else if let lead {
            use(lead)
        }
        pin()
    }

    private func pin() {
        guard pinned == nil, ActivityArtwork.enabled, let row = lead else { return }
        let cover = parsed
        pinned = Task.detached(priority: .utility) {
            await ActivityArtwork.prepareCover(row, parsed: cover)
        }
    }

    private enum Work: Hashable {
        case trace(UUID), source(URL), title(String)
        init(_ item: Transfer) {
            if let id = item.traceID { self = .trace(id) }
            else if let url = item.source { self = .source(url) }
            else { self = .title(item.title) }
        }
    }

    func describe(_ items: [Transfer]) -> Overview? {
        guard let first = items.first else { return overview }
        let work = Work(first)
        var others = Set<Work>()
        var clips = 0, live = 0, oneSite = true
        for i in items.indices {
            let key = Work(items[i])
            if key != work { others.insert(key) }
            if items[i].site != first.site { oneSite = false }
            if items[i].asset.kind == .video { clips += 1 }
            if items[i].asset.kind == .live { live += 1 }
        }
        if others.isEmpty, oneSite, let overview, overview.groupTitle == nil,
           let lead, Work(lead) == work { return overview }
        let summary = MediaText.summary(photos: items.count - clips - live, live: live, videos: clips)
        return Overview(platform: oneSite ? first.site.label : tr("多平台"), contents: summary,
                        groupTitle: others.isEmpty ? nil : fmt("%ld 个作品", others.count + 1))
    }

    /// Prefer actual traffic to queued rows, even when an earlier row still
    /// holds partial bytes from before a suspension. Within the same class,
    /// keep the current transfer stable as concurrent callbacks interleave.
    static func focus(_ items: [Transfer], current: UUID?, first: UUID?) -> Transfer? {
        let stale = Date(timeIntervalSinceNow: -8)
        var best: Int?
        var score = (-1, -1)
        for i in items.indices {
            let rank: Int
            switch items[i].phase {
            case .running:
                if (items[i].receivedBytes ?? 0) > 0 || (items[i].progress.isFinite && items[i].progress > 0) {
                    rank = (items[i].lastProgressAt ?? .distantFuture) >= stale ? 5 : 3
                } else { rank = 2 }
            case .processing: rank = 4
            // A staged batch may have thousands of rows that have not
            // entered URLSession yet. An admitted row always wins.
            case .waiting: rank = items[i].pendingAdmission ? 0 : 1
            case .paused, .finished, .failed, .cancelled: continue
            }
            if rank == 5, items[i].id == current { return items[i] }
            let candidate = (rank, items[i].id == current ? 2 : items[i].id == first ? 1 : 0)
            // Rows are newest first. On a tie, the original submission wins.
            if candidate >= score { score = candidate; best = i }
        }
        return best.map { items[$0] }
    }

    /// Set ownership synchronously, before building either the content state
    /// or a thumbnail request. Focus is independent of the image preference.
    func select(_ items: [Transfer]) -> Current? {
        guard let row = Self.focus(items, current: focused, first: lead?.id) else {
            if let focused, !items.indices.contains(where: { items[$0].id == focused }) { cancel() }
            return nil
        }
        use(row)
        if ordinals[row.id] == nil {
            for item in items.reversed() { include(item) }
        }
        // DownloadActivity retains totals for deleted siblings. Their original
        // positions still count toward this batch's progress and item number.
        let index = ordinals[row.id] ?? 1
        let (step, label) = Self.stage(row)
        return Current(id: row.id, name: row.title, index: index, media: ActivityTotals.media(row),
                       progress: row.visibleProgress, received: row.receivedBytes,
                       stage: label, expected: row.lengthUnknown ? nil : row.expectedBytes, step: step)
    }

    static func stage(_ row: Transfer) -> (Current.Step, String) {
        // Compare only known stage labels. No diagnostics or free-form
        // message from the source goes to the widget.
        if row.phase == .waiting { return (.queued, tr("正在排队")) }
        if row.phase == .processing {
            if row.plan != nil { return (.processing, tr("校验分段")) }
            if row.isStream, row.message == tr("正在合并分片…") {
                return (.processing, tr("正在合并分片…"))
            }
            if row.asset.kind == .live { return (.processing, tr("合成实况")) }
            if row.dual { return (.processing, tr("合并音视频")) }
            return (.processing, tr("保存中"))
        }
        if row.responseIssueCode != nil, row.message == tr("正在重新连接") {
            return (.retry, tr("正在重新连接"))
        }
        // On a dual-track retry the completed track can still contribute
        // bytes and progress. Check the retried track, not the aggregate.
        let trackBytes = row.isSecond ? (row.secondaryBytes ?? 0) : row.primaryBytes
        if trackBytes == 0, row.attempt > 0 {
            return (.retry, row.message == tr("备用地址") ? tr("备用地址") : fmt("重试 %ld", row.attempt))
        }
        if row.isStream, row.message == tr("正在读取播放列表…") {
            return (.connecting, tr("正在读取播放列表…"))
        }
        if row.isSecond { return (.receiving, row.asset.kind == .live ? tr("实况视频") : tr("音轨")) }
        if (row.receivedBytes ?? 0) == 0 && row.progress <= 0 { return (.connecting, tr("正在连接")) }
        return (.receiving, tr("正在下载"))
    }

    private func use(_ row: Transfer) {
        if focused != row.id || (focusedAsset != nil && focusedAsset != row.asset.id) {
            cancel()
            focused = row.id
        }
        focusedAsset = row.asset.id
        if !ActivityArtwork.enabled { picture = nil }
        else if picture == nil { picture = ActivityArtwork.cached(row.asset.id) }
    }

    // Recheck only when a new local source becomes readable. Progress ticks
    // must never repeatedly run an image decoder or restart a poster fetch.
    private enum Lookup {
        case initial, firstPiece, secondary, processingSegments, processing
        init(_ row: Transfer) {
            if row.phase == .processing { self = row.plan == nil ? .processing : .processingSegments }
            else if row.isSecond { self = .secondary }
            else if row.plan?.pieces.first?.done == true { self = .firstPiece }
            else { self = .initial }
        }
    }

    func advance(_ items: [Transfer], update: @escaping @MainActor (Data?) -> Void) {
        guard ActivityArtwork.enabled else { return }
        // Do not recompute a time-sensitive ranking after the labels have
        // been captured. The callback must target the exact same transfer.
        let index = items.indices.first { items[$0].id == focused && items[$0].active }
        guard let row = index.map({ items[$0] })
                ?? Self.focus(items, current: focused, first: lead?.id) else { return }
        if row.id != focused || focusedAsset != row.asset.id { use(row) }
        // Reuse any cached preview while waiting. Don't start a separate
        // poster request ahead of admission into the download queue.
        guard !row.pendingAdmission else { return }
        let source = Lookup(row)
        guard picture == nil, attempted != source else { return }
        let initial = attempted == nil
        // A platform can list a movie's poster as a separate original in
        // this batch. Reuse existing pixels, but don't duplicate that GET.
        let posterInQueue = initial && (row.asset.preview.map { poster in
            items.contains { $0.id != row.id && $0.active && $0.asset.urls.contains(poster) }
        } ?? false)
        attempted = source
        loading?.cancel()
        let token = UUID()
        revision = token
        let id = row.id, asset = row.asset.id
        let receive: @MainActor (Data) -> Void = { [weak self] data in
            guard let self, self.revision == token, self.focused == id, self.focusedAsset == asset,
                  self.picture == nil, ActivityArtwork.enabled else { return }
            self.waiting = nil
            self.picture = data
            update(data)
        }
        // A gallery image can arrive after the first cache lookup or a
        // completed poster miss. Subscribe before the lookup, not on a timer.
        waiting = ActivityArtwork.Subscription(asset) { [weak self] bytes in
            guard let self, self.revision == token else { return }
            self.loading?.cancel()
            receive(bytes)
        }
        loading = Task { [weak self] in
            guard !Task.isCancelled, self?.revision == token else { return }
            let started = RequestTrace.now
            var origin = "preview"
            var data = await ActivityArtwork.read(row.asset, site: row.site, local: row)
            if data == nil, initial, !Task.isCancelled {
                origin = "local-library"
                data = await ActivityArtwork.archived(row.asset, site: row.site, source: row.source)
            }
            if data == nil, initial, !posterInQueue, !Task.isCancelled {
                origin = "poster"
                data = await ActivityArtwork.poster(row.asset, site: row.site)
            }
            guard let self, !Task.isCancelled, revision == token, focused == row.id,
                  ActivityArtwork.enabled else { return }
            DiagnosticLog.record(.lookup, task: row.id, elapsedMS: RequestTrace.elapsed(started), trace: row.traceID, fields: [
                "stage": "activity.thumbnail", "result": data == nil ? "unavailable" : origin,
                "activity_batch": row.liveBatch.map { RequestTrace.short($0) } ?? "legacy",
                "thumbnail_bytes": String(data?.count ?? 0), "kind": row.asset.kind.rawValue
            ])
            if let data { receive(data) }
        }
    }

    // When the last displayed frame is available, only wait briefly for a
    // cold local cover. A non-cooperative movie decoder must not hold the
    // terminal state until the outer ActivityKit delivery deadline.
    private nonisolated static func quickCover(_ item: Resource, file: Transfer) async -> Data? {
        let (images, result) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reader = Task {
            if let image = await ActivityArtwork.read(item, site: file.site, local: file) { result.yield(image) }
            result.finish()
        }
        let timeout = Task {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            result.finish()
        }
        defer { reader.cancel(); timeout.cancel(); result.finish() }
        for await image in images { return image }
        return nil
    }

    func finalPicture(_ rows: [Transfer]) -> Task<Data?, Never>? {
        guard ActivityArtwork.enabled else { return nil }
        let original = rows.first { $0.id == lead?.id }
        let saved = original == nil ? nil : pinned
        let cover = original == nil ? nil : parsed
        let selection = rows.first { $0.id == focused }
        let prior = selection == nil ? nil : picture
        let local = selection ?? rows.last { $0.phase == .finished } ?? original
        return Task.detached(priority: .utility) {
            let prepared = await saved?.value
            guard !Task.isCancelled, ActivityArtwork.enabled else { return nil }
            if let image = prepared?.image { return image }
            if let original, let item = cover ?? prepared?.item {
                // A gallery can finish before its first preview was decoded.
                // Never borrow a completed row from a different joined work.
                let file = rows.first { row in
                    guard row.phase == .finished, row.site == original.site, row.asset.id == item.id else {
                        return false
                    }
                    if row.id == original.id { return true }
                    if let source = original.source { return row.source == source }
                    return original.traceID != nil && row.traceID == original.traceID
                }
                if let file, let prior { return await Self.quickCover(item, file: file) ?? prior }
                if let hit = await ActivityArtwork.read(item, site: original.site, local: file) { return hit }
            }
            if let prior { return prior }
            guard let local, !Task.isCancelled else { return nil }
            // Terminal delivery may read local files and cached frames only.
            return await ActivityArtwork.read(local.asset, site: local.site, local: local)
        }
    }

    func cancel() {
        focused = nil
        focusedAsset = nil
        waiting = nil
        picture = nil
        attempted = nil
        revision = UUID()
        loading?.cancel()
        loading = nil
    }

    func preferenceChanged() {
        cancel()
        pinned?.cancel()
        pinned = nil
        if ActivityArtwork.enabled { pin() } else { ActivityArtwork.purge() }
    }
}
