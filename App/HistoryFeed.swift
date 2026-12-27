import Foundation
import Observation
import SQLite3

/// Convert continuous scroll updates into three boundaries. Ignore initial
/// layout and top overscroll, even with a large iPad window or a short list.
enum HistoryPageEdge: Equatable, Sendable {
    case away, near, reached

    init(visible: CGRect, contentHeight: CGFloat) {
        guard visible.height > 0, visible.minY > min(128, visible.height / 4),
              contentHeight > visible.height else { self = .away; return }
        let remaining = contentHeight - visible.maxY
        if remaining <= min(96, visible.height / 5) { self = .reached }
        else if remaining <= min(1280, visible.height * 1.25) { self = .near }
        else { self = .away }
    }
}

/// Main-actor state for one visible timeline. Store reads, queue checks and row
/// merging run off the main actor. A cancelled worker never publishes its page.
@MainActor @Observable final class HistoryFeed {
    private(set) var entries: [HistoryListing] = []
    private(set) var favorites = Set<String>()
    private(set) var selected: HistoryListing?
    private(set) var loaded = false
    private(set) var loading = false
    enum ReadIssue: Equatable, Sendable {
        case busy, space, unavailable

        init(_ error: Error) {
            switch error {
            case HistorySQLite.Failure.sqlite(let code) where code & 255 == SQLITE_BUSY || code & 255 == SQLITE_LOCKED:
                self = .busy
            case HistorySQLite.Failure.space:
                self = .space
            default:
                self = .unavailable
            }
        }
    }

    private(set) var readIssue: ReadIssue?
    var failed: Bool { readIssue != nil }
    private(set) var hasMore = false
    private(set) var writing = Set<String>()

    @ObservationIgnored private let projection = TransferProjection()
    @ObservationIgnored private var center: Transfers?
    @ObservationIgnored private var fixture: [HistoryItem]?
    @ObservationIgnored private var query: HistoryQuery?
    @ObservationIgnored private var displayed: HistoryQuery?
    @ObservationIgnored private var cache: (version: HistoryVersion, source: HistorySource)?
    @ObservationIgnored private var cursor: HistoryCursor?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var preparing = false
    @ObservationIgnored private var prepared: (next: HistoryCursor, rows: [HistoryListing])?

    var selection: HistoryEntry.ID? {
        get { selected?.id }
        set {
            if let id = newValue {
                if selected?.id != id { selected = entries.first { $0.id == id } }
            } else {
                selected = nil
            }
        }
    }

    func show(_ center: Transfers, query: HistoryQuery, fixture: [HistoryItem]? = nil) {
        guard self.center == nil || self.query != query else { return }
        self.center = center
        self.fixture = fixture
        self.query = query
        reload()
    }

    func hide() {
        task?.cancel()
        task = nil
        center = nil
        cache = nil
        cursor = nil
        preparing = false
        prepared = nil
        loading = false
        hasMore = false
    }

    func update(_ query: HistoryQuery) {
        guard center != nil, self.query != query else { return }
        let typing = self.query?.search != query.search && !query.search.isEmpty
        self.query = query
        begin(debounce: typing)
    }

    func refresh() async {
        // Pull-to-refresh starts at the top. Passive updates keep the window
        // that is already visible, including the row behind a pushed detail.
        displayed = nil
        reload()
        await task?.value
    }

    func retry() {
        if failed, cursor != nil { begin(append: true) }
        else { reload() }
    }

    /// Only speculative work is disposable. A promoted or manual page load
    /// owns the cursor and must survive memory warnings and scene changes.
    func discardPrefetch() {
        prepared = nil
        guard preparing else { return }
        task?.cancel()
        task = nil
        preparing = false
        loading = false
    }

    /// A row identifier ties every event to the window that produced it.
    /// Repeated layout events cannot consume a second page after an append.
    func scroll(_ edge: HistoryPageEdge, after tail: HistoryEntry.ID?) {
        guard let tail, tail == entries.last?.id, hasMore, !failed else { return }
        switch edge {
        case .away:
            discardPrefetch()
        case .near:
            guard !loading, prepared == nil else { return }
            begin(append: true, prepare: true)
        case .reached:
            more()
        }
    }

    func more() {
        guard hasMore, !failed else { return }
        // Demand can arrive while the speculative operation is still running.
        // Promote that same read instead of cancelling or issuing a second one.
        if preparing { preparing = false; return }
        guard !loading else { return }
        if let page = prepared {
            prepared = nil
            entries.append(contentsOf: page.rows)
            cursor = page.next
            hasMore = page.next.hasMore
        } else {
            begin(append: true)
        }
    }

    private func reload() {
        cache = nil
        begin()
    }

    private func begin(append: Bool = false, debounce: Bool = false, prepare: Bool = false) {
        guard let center, let query else { return }
        let continuation = append ? cursor : nil
        if append && continuation == nil { return }
        let sameFilter = displayed?.filter == query.filter && displayed?.search == query.search
        let target = max(fixture?.count ?? 0, !append && sameFilter ? entries.count : 0)
        task?.cancel()
        prepared = nil
        preparing = prepare
        if !append {
            cursor = nil
            hasMore = false
        }
        loading = true
        readIssue = nil
        let fixture = fixture
        task = Task {
            defer {
                if !Task.isCancelled {
                    preparing = false
                    loading = false
                    task = nil
                }
            }
            @MainActor func load() async throws {
                try Task.checkCancellation()
                let source: HistorySource
                if let cache, cache.version == query.version {
                    source = cache.source
                } else {
                    guard let result: Result<HistorySource, Error> = await projection.build(
                        from: center, including: { $0.phase == .finished },
                        using: { rows in Result { try HistorySource(transfers: rows, fixture: fixture) } }
                    ) else { return }
                    try Task.checkCancellation()
                    source = try result.get()
                    cache = (query.version, source)
                }
                let chosen = selection
                let worker = Task.detached(priority: prepare ? .utility : .userInitiated) {
                    var next = try continuation ?? source.cursor(for: query)
                    var rows = try next.next()
                    while rows.count < target && next.hasMore {
                        rows.append(contentsOf: try next.next())
                    }
                    var detail: HistoryListing?
                    if !append, let chosen {
                        if let local = rows.first(where: { $0.id == chosen }) {
                            detail = local
                        } else {
                            detail = try source.selection(chosen, query: query)
                        }
                    }
                    return (next, rows, detail)
                }
                let (next, rows, detail) = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                if preparing {
                    // Keep one local page out of the view tree. Its thumbnail
                    // tasks and the live cursor must wait for actual demand.
                    prepared = (next, rows)
                    return
                }
                if append {
                    entries.append(contentsOf: rows)
                } else {
                    entries = rows
                    displayed = query
                    favorites = source.favorites
                    if selection == chosen {
                        selected = detail
                    } else if let current = selected {
                        // A tap may arrive after the worker captured selection.
                        // Keep a matching detail even if it is off this page.
                        selected = rows.first { $0.id == current.id }
                            ?? (query.matches(current, favorites: source.favorites) ? current : nil)
                    }
                }
                cursor = next
                hasMore = next.hasMore
                loaded = true
                if !append { HistoryItem.checkLegacyNotice() }
            }
            do {
                if debounce { try await Task.sleep(for: .milliseconds(180)) }
                // A second process may be finishing its import. Retry one
                // visible read only, never a long import or speculative page.
                let deadline = ContinuousClock.now + .seconds(2)
                do { try await load() }
                catch where !preparing && ReadIssue(error) == .busy && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(180))
                    try await load()
                }
            } catch {
                guard !Task.isCancelled, !preparing else { return }
                readIssue = ReadIssue(error)
                if case HistorySQLite.Failure.sqlite(let code) = error {
                    DiagnosticLog.record(.operationError, code: Int(code), fields: ["operation": "history.read"])
                }
            }
        }
    }

    func remove(_ item: HistoryListing) { write(item, favorite: nil) }
    func toggleFavorite(_ item: HistoryListing) { write(item, favorite: !favorites.contains(item.id)) }

    private func write(_ item: HistoryListing, favorite: Bool?) {
        guard writing.insert(item.id).inserted else { return }
        let record = item.entry.record
        Task {
            let success = await Task.detached(priority: .userInitiated) {
                if let favorite { return HistoryItem.setFavorite(record, favorite: favorite) }
                return HistoryItem.remove(record)
            }.value
            writing.remove(item.id)
            // The shared store owns the durable warning. Never apply a write
            // optimistically on a locked, full or corrupted database.
            guard success else { return }
            if favorite == true { favorites.insert(item.id) }
            else { favorites.remove(item.id) }
            if favorite == nil || (favorite == false && query?.filter.favoritesOnly == true) {
                if selected?.id == item.id { selected = nil }
                entries.removeAll { $0.id == item.id }
            }
            if center != nil { reload() }
        }
    }
}
