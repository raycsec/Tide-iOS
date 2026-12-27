import Foundation

/// One owner per scene. Keep the raw first page outside the view tree so a
/// background launch won't start cover requests or inspect completed media.
@MainActor final class HistoryWarmup {
    private var request: (id: UUID, worker: Task<Void, Never>)?

    func start() {
        guard request == nil else { return }
        let id = UUID()
        if let worker = HistoryItem.warmFirstPage(id) { request = (id, worker) }
    }

    func cancel() {
        guard let request else { return }
        request.worker.cancel()
        HistoryItem.discardFirstPage(request.id)
        self.request = nil
    }

    deinit {
        if let request {
            request.worker.cancel()
            HistoryItem.discardFirstPage(request.id)
        }
    }
}

/// A database snapshot and the completed transfers have independent invalidation
/// sources. Searching or toggling a filter can reuse the latter's file checks.
struct HistoryVersion: Equatable, Sendable {
    let revision: UInt
    let finished: UInt
    let locale: String
}

struct HistoryQuery: Equatable, Sendable {
    let version: HistoryVersion
    let filter: HistoryFilter
    let search: String

    var includesPlain: Bool {
        filter.status == .all || filter.status == .undownloaded
    }

    func matches(_ item: HistoryListing, favorites: Set<String>) -> Bool {
        guard filter.matches(item.coverage, favorite: favorites.contains(item.id)) else { return false }
        let record = item.entry.record
        return search.isEmpty || record.title.localizedCaseInsensitiveContains(search)
            || record.site.label.localizedCaseInsensitiveContains(search)
    }
}

/// Only completed transfers and the history rows they can affect are resident.
/// A missing file still owns its key, even in the undownloaded filter.
struct HistorySource: Sendable {
    let completed: [HistoryListing]
    let excluding: Set<String>
    let favorites: Set<String>
    private let fixture: Bool

    init(transfers: [Transfer], fixture: [HistoryItem]? = nil) throws {
        var references = [String: HistoryItem]()
        for transfer in transfers where transfer.phase == .finished {
            try Task.checkCancellation()
            let row = HistoryItem(transfer)
            let key = HistoryFavorites.key(row)
            if references[key] == nil { references[key] = row }
        }
        self.fixture = fixture != nil
        excluding = Set(references.keys)
        let records: [HistoryItem]
        if let fixture { records = fixture }
        else if excluding.isEmpty { records = [] }
        else { records = try HistoryItem.records(for: excluding) }
        try Task.checkCancellation()
        for row in records { references.removeValue(forKey: HistoryFavorites.key(row)) }
        let hidden: [String: Date]
        if references.isEmpty || fixture != nil { hidden = [:] }
        else { hidden = try HistoryItem.hiddenDates(for: Array(references.values)) }
        try Task.checkCancellation()
        let listings = HistoryListing.build(records: records, transfers: transfers, hiddenDates: hidden)
        try Task.checkCancellation()
        completed = listings.sorted(by: HistoryListing.precedes)
        favorites = try HistoryItem.favoriteKeysForReading()
    }

    func cursor(for query: HistoryQuery) throws -> HistoryCursor {
        let filtered = try completed.filter {
            try Task.checkCancellation()
            return query.matches($0, favorites: favorites)
        }
        return HistoryCursor(query: query, local: filtered, excluding: excluding,
                             allowPlain: !fixture && query.includesPlain)
    }

    /// Selection is independent of the loaded window. A refresh must not
    /// discard a still-matching detail just because it belongs to a later page.
    func selection(_ id: String, query: HistoryQuery) throws -> HistoryListing? {
        let candidate: HistoryListing
        if excluding.contains(id) || fixture {
            guard let item = completed.first(where: { $0.id == id }) else { return nil }
            candidate = item
        } else {
            guard query.includesPlain,
                  let record = try HistoryItem.records(for: [id]).first else { return nil }
            candidate = HistoryListing(record: record)
        }
        return query.matches(candidate, favorites: favorites) ? candidate : nil
    }
}

/// Both inputs are sorted by (date DESC, workKey DESC). The database cursor is
/// the last row *fetched*, and its unread suffix travels with it. Never advance
/// it to the last displayed item, which may be a transfer-only row.
struct HistoryCursor: Sendable {
    private let query: HistoryQuery
    private let excluding: Set<String>
    private var local: ArraySlice<HistoryListing>
    private var plain = ArraySlice<HistoryListing>()
    private var before: HistoryItem?
    private var mayRead: Bool

    fileprivate init(query: HistoryQuery, local: [HistoryListing], excluding: Set<String>, allowPlain: Bool) {
        self.query = query
        self.local = local[...]
        self.excluding = excluding
        mayRead = allowPlain
    }

    var hasMore: Bool { !local.isEmpty || !plain.isEmpty || mayRead }

    mutating func next(limit: Int = 50) throws -> [HistoryListing] {
        precondition(limit > 0 && limit < Int.max)
        var output: [HistoryListing] = []
        output.reserveCapacity(limit)
        while hasMore {
            try Task.checkCancellation()
            if plain.isEmpty && mayRead {
                let rows = try HistoryItem.page(before: before, limit: limit + 1,
                    favoritesOnly: query.filter.favoritesOnly, search: query.search, excluding: excluding)
                try Task.checkCancellation()
                before = rows.last
                mayRead = rows.count == limit + 1
                plain = rows.map { HistoryListing(record: $0) }[...]
            }
            guard output.count < limit else { break }
            if let first = local.first, plain.first.map({ HistoryListing.precedes(first, $0) }) ?? true {
                output.append(local.removeFirst())
            } else if let next = plain.popFirst() {
                output.append(next)
            }
        }
        return output
    }
}
