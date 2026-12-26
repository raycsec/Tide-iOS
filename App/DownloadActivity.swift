import ActivityKit
import Foundation
import UIKit

extension ActivityTotals {
    static func media(_ item: Transfer) -> TransferAttributes.Media {
        switch item.asset.kind {
        case .image: return .photo
        case .video: return .video
        case .live: return .live
        }
    }

    mutating func include(_ item: Transfer) {
        let phase: Phase
        switch item.phase {
        case .waiting, .running, .processing: phase = .running
        case .finished: phase = .complete
        case .failed: phase = .failed
        case .paused: phase = .paused
        case .cancelled: phase = .cancelled
        }
        include(phase, progress: item.visibleProgress ?? 0, received: item.receivedBytes ?? 0,
                album: item.album, savedToPhotos: item.saved, message: item.message, kind: Self.media(item),
                issueCode: item.responseIssueCode)
    }

    static func summarize(_ items: [Transfer], including removed: Self = Self()) -> Self {
        var counts = removed
        for item in items { counts.include(item) }
        return counts
    }
}

/// The delivery queue belongs to the specific ActivityKit ID. A late progress
/// update, a rapid retry or a foreground reload must never end a newer batch.
@MainActor final class DownloadActivity {
    typealias Card = Activity<TransferAttributes>
    typealias State = TransferAttributes.ContentState

    private var batchID = UUID()
    private var members = Set<UUID>()
    private var pending = Set<UUID>()
    private var removedTotals = ActivityTotals()
    private var current: Card?
    #if DEBUG && targetEnvironment(simulator)
    var probeCard: Card? { current }
    private(set) var probeFailure = ""
    #endif
    private let latestRows: (@MainActor (Set<UUID>) -> [Transfer])?
    private var scheduled: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?
    private var lastSnapshot: ContinuousClock.Instant?
    private var writing: Task<Void, Never>?
    private var queued: State?
    private var lastState: State?
    private var closing = [String: Completion]()
    private var dismissed = false
    private var requestFailed = false
    private var presentation = ActivityPresentation()

    init(rows: (@MainActor (Set<UUID>) -> [Transfer])? = nil) {
        latestRows = rows
    }

    var hasActiveCard: Bool { current.map(usable) ?? false }
    // A user dismissal, disabled preference or a background-only start must
    // never be mistaken for a request failure and bring up a second Island.
    var canUseSystemFallback: Bool {
        requestFailed && !dismissed && current == nil && !pending.isEmpty && enabled
    }

    private var enabled: Bool {
        Space.defaults.object(forKey: "activity") as? Bool != false &&
            ActivityAuthorizationInfo().areActivitiesEnabled
    }
    private var minutes: Int? { Space.defaults.object(forKey: "activity.minutes") as? Int }
    private func usable(_ card: Card) -> Bool {
        card.activityState == .active || card.activityState == .stale
    }

    /// Joining is synchronous and does not contact ActivityKit before resume().
    func include(_ item: inout Transfer) {
        item.liveBatch = batchID
        presentation.include(item)
        members.insert(item.id)
        pending.insert(item.id)
    }

    /// Keep aggregate progress stable if the user deletes finished downloads
    /// while a batch is still active. No history row or file is needed.
    func removed(_ item: Transfer) {
        guard !item.active, members.remove(item.id) != nil else { return }
        pending.remove(item.id)
        removedTotals.include(item)
    }

    func start(_ title: String, intent: Bool = false, post: Post? = nil, submitted: [Transfer] = []) {
        guard !pending.isEmpty, !dismissed, current == nil, !ContinuedDownloads.shared.isManaging,
              intent || UIApplication.shared.applicationState == .active, enabled else { return }
        // The rows may already contain a synchronous failure or a resumed
        // transfer's saved bytes. Never start a restored batch at a fake 0%.
        var items = latestRows?(members) ?? submitted
        if items.isEmpty { items = [presentation.lead].compactMap { $0 } }
        for i in items.indices where pending.contains(items[i].id) && !items[i].active {
            // Retry/resume joins just before the transfer is restarted.
            items[i].phase = .waiting
            items[i].message = ""
        }
        guard items.contains(where: \.active) else { return }
        // A new batch may start before the checkmark's dwell time expires.
        // Finish the previous Island now, leaving its Lock Screen result intact.
        for ticket in closing.values { ticket.shorten() }
        let text = TransferAttributes.short(title)
        let attributes = TransferAttributes(title: text.isEmpty ? tr("拾流") : text, batchID: batchID)
        presentation.configure(post: post)
        let state = snapshot(items, attributes: attributes)
        do {
            current = try Card.request(attributes: attributes,
                                       content: ActivityContent(state: state, staleDate: Date(timeIntervalSinceNow: 1800)),
                                       pushType: nil)
            requestFailed = false
        } catch {
            requestFailed = true
            DiagnosticLog.record(.operationError,task:presentation.lead?.id,trace:presentation.lead?.traceID,
                fields:RequestTrace.error(error).merging(["operation":"activity.request",
                    "activity_batch":RequestTrace.short(batchID)]){$1})
            #if DEBUG && targetEnvironment(simulator)
            probeFailure = String(describing: error).prefix(100).description
            #endif
            return
        }
        DiagnosticLog.record(.operation,task:presentation.lead?.id,count:items.count,trace:presentation.lead?.traceID,fields:[
            "operation":"activity.request","activity_batch":RequestTrace.short(batchID),
            "thumbnail_bytes":String(state.picture?.count ?? 0)
        ])
        lastState = state
        lastSnapshot = nil
        if let current {
            JoinedBatches.save(items, for: current)
            loadCurrent(items, card: current)
        }
    }

    private func snapshot(_ items: [Transfer], attributes: TransferAttributes) -> State {
        var state = ActivityTotals.summarize(items, including: removedTotals).snapshot(at: Date(), minutes: minutes)
        state.overview = presentation.describe(items)
        state.current = presentation.select(items)
        return state.withThumbnail(presentation.picture, attributes: attributes)
    }

    private func loadCurrent(_ items: [Transfer], card: Card) {
        let batch = batchID
        presentation.advance(items) { [weak self] bytes in
            guard let self, self.current?.id == card.id, self.batchID == batch,
                  let state = self.lastState, !state.ended, self.usable(card),
                  let id = state.current?.id, self.pending.contains(id),
                  self.presentation.focused == id, ActivityArtwork.enabled else {return}
            self.publish(state.withThumbnail(bytes,attributes:card.attributes),to:card)
        }
    }

    /// At most one update in flight and one replaceable successor. A slow
    /// ActivityKit call cannot build a chain of obsolete snapshots or images.
    private func publish(_ state: State, to card: Card) {
        guard state != lastState || card.activityState == .stale else { return }
        lastState = state
        queued = state
        guard writing == nil else { return }
        writing = Task { [weak self] in
            guard let self else { return }
            while self.current?.id == card.id, let next = self.queued {
                self.queued = nil
                guard self.usable(card) else { break }
                await card.update(ActivityContent(state: next, staleDate: Date(timeIntervalSinceNow: 900)))
            }
            if self.current?.id == card.id { self.writing = nil }
        }
    }

    func coverPreferenceChanged(rows:[Transfer]) {
        presentation.preferenceChanged()
        if !ActivityArtwork.enabled {
            for ticket in closing.values { ticket.removeArtwork() }
        }
        if current != nil { refresh(rows) }
    }

    func changed(_ item: Transfer, rows: [Transfer]) {
        guard members.contains(item.id) else { return }
        if item.active { pending.insert(item.id) } else { pending.remove(item.id) }
        guard !pending.isEmpty else { refresh(rows); return }
        guard current != nil else { return }
        let switching = !item.active && presentation.focused == item.id
        if switching { presentation.cancel() }
        // Bound work even if a gallery finishes in a burst. Read rows only
        // when the timer fires: retaining the published array on every tick
        // would force a full copy on each URLSession progress callback.
        guard latestRows != nil, let lastSnapshot else { refresh(rows); return }
        let due = lastSnapshot.advanced(by: switching ? .milliseconds(200) : .seconds(1))
        if due <= .now { refresh(rows); return }
        if let deadline, deadline <= due { return }
        scheduled?.cancel()
        deadline = due
        scheduled = Task { [weak self] in
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.scheduled = nil
            self.refresh()
        }
    }

    private func cancelRefresh() {
        scheduled?.cancel()
        scheduled = nil
        deadline = nil
    }

    func refresh(_ rows: [Transfer] = [], restoring: Bool = false) {
        cancelRefresh()
        guard let card = current, usable(card) else {
            if current != nil { detach(); dismissed = true }
            if pending.isEmpty { reset() }
            return
        }
        let items = latestRows?(members) ?? rows.filter { members.contains($0.id) }
        guard !items.isEmpty else {
            finish(card, state: nil, after: writing, animate: false)
            reset()
            return
        }
        if restoring { JoinedBatches.save(items, for: card) }
        lastSnapshot = .now
        let state = snapshot(items, attributes: card.attributes)
        if state.ended {
            // Retained results include outright failures, even before 1%.
            // Keep the displayed frame if decoding the local file times out.
            let artwork = state.phase.retain ? presentation.finalPicture(items) : nil
            finish(card, state: state, after: writing, animate: true, artwork:artwork)
            reset()
        } else {
            publish(state, to: card)
            loadCurrent(items, card:card)
        }
    }

    private func detach() {
        cancelRefresh()
        presentation.cancel()
        if let current, closing[current.id] == nil { JoinedBatches.clear(current.id) }
        current = nil
        queued = nil
        writing = nil
        lastState = nil
        lastSnapshot = nil
        requestFailed = false
    }

    private func reset() {
        detach()
        presentation = ActivityPresentation()
        batchID = UUID()
        members.removeAll()
        pending.removeAll()
        removedTotals = ActivityTotals()
        dismissed = false
    }

    func preferenceChanged(_ show: Bool, rows: [Transfer]) {
        guard show else {
            ActivityArtwork.purge()
            JoinedBatches.clear()
            for ticket in closing.values { ticket.discard() }
            if let current { finish(current, state: nil, after: writing, animate: false) }
            reset()
            for old in Card.activities where closing[old.id] == nil {
                finish(old, state: nil, after: nil, animate: false)
            }
            return
        }
        restore(rows)
    }

    /// A Lock Screen result may outlive its ActivityKit instance. Resolve the
    /// primary batch and its joined sessions without growing the widget payload.
    static func linkedBatches(_ batch: UUID) -> Set<UUID> { JoinedBatches.linked(to: batch) }

    /// Only the main app restores the card. Keep additional batch IDs out of
    /// the widget's image budget, and persist them before the next async write.
    /// A single bounded record also covers suspension just before focus moves.
    @MainActor private enum JoinedBatches {
        private static let key = "activity.joinedBatches"
        private static let linksKey = "activity.downloadLinks"
        private static let limit = 64
        private static let historyLimit = 8
        private static var record: [String]? { UserDefaults.standard.stringArray(forKey: key) }
        private static var links: [[String]] { UserDefaults.standard.object(forKey: linksKey) as? [[String]] ?? [] }

        static func linked(to batch: UUID) -> Set<UUID> {
            guard let groups = links.first(where: { $0.first == batch.uuidString }) else { return [batch] }
            return Set(groups.prefix(limit + 1).compactMap(UUID.init(uuidString:)))
        }

        static func load(_ cardID: String) -> Set<UUID> {
            guard let record, record.first == cardID else { return [] }
            return Set(record.dropFirst().prefix(limit).compactMap(UUID.init(uuidString:)))
        }

        static func save(_ items: [Transfer], for card: Card) {
            var groups = Set<UUID>()
            for item in items {
                guard let id = item.liveBatch, id != card.attributes.batchID else { continue }
                groups.insert(id)
                if groups.count == limit { break }
            }
            guard !groups.isEmpty else { clear(card.id); return }
            let joined = groups.map(\.uuidString).sorted()
            let value = [card.id] + joined
            if record != value { UserDefaults.standard.set(value, forKey: key) }
            // Only mixed sessions need a lookup. Store batch IDs once, never
            // one UUID per download or any title, address, or media metadata.
            guard let primary = card.attributes.batchID?.uuidString else { return }
            let entry = [primary] + joined
            var recent = links
            guard recent.first != entry else { return }
            recent.removeAll { $0.first == primary }
            recent.insert(entry, at: 0)
            UserDefaults.standard.set(Array(recent.prefix(historyLimit)), forKey: linksKey)
        }

        static func clear(_ cardID: String? = nil) {
            guard let record, cardID == nil || record.first == cardID else { return }
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Attributes retain the first batch ID even after an extension joins.
    /// The displayed transfer can identify a second batch after a relaunch.
    /// Never match a nil batch to every untagged entry in the user's history.
    private func restoredRows(for card: Card, state: State, rows: [Transfer], active: [Transfer]) -> [Transfer] {
        guard let original = card.attributes.batchID else { return active }
        let focus = state.current.flatMap { item in rows.first { $0.id == item.id } }
        var joined = JoinedBatches.load(card.id)
        joined.insert(original)
        if let id = focus?.liveBatch { joined.insert(id) }
        return rows.filter { row in
            row.id == focus?.id || row.liveBatch.map(joined.contains) == true
        }
    }

    /// Rejoin only the active batch. Never reuse a completed card as a new
    /// progress indicator when returning to the app from the Lock Screen.
    func restore(_ rows: [Transfer]) {
        guard enabled else { preferenceChanged(false, rows: rows); return }
        let active = rows.filter(\.active)
        let systemManaged = ContinuedDownloads.shared.isManaging
        if let card = current, !usable(card) { detach(); dismissed = true }
        if dismissed && !active.contains(where: { members.contains($0.id) }) { reset() }
        if systemManaged, let current {
            finish(current, state: nil, after: writing, animate: false)
            detach()
        }
        for card in Card.activities where card.id != current?.id && closing[card.id] == nil && usable(card) {
            let state = card.content.state
            if state.ended {
                finish(card, state: state, after: nil, animate: false)
                continue
            }
            let restored = restoredRows(for: card, state: state, rows: rows, active: active)
            if !restored.isEmpty, !restored.contains(where: \.active) {
                let recovered = ActivityPresentation()
                for row in restored.reversed() { recovered.include(row) }
                recovered.configure(post:nil,restored:state)
                var final = ActivityTotals.summarize(restored).snapshot(at: Date(), minutes: minutes)
                final.overview = state.overview ?? recovered.describe(restored)
                final.current = recovered.select(restored)
                final = final.withThumbnail(recovered.picture,attributes:card.attributes)
                let art = final.phase.retain ? recovered.finalPicture(restored) : nil
                finish(card, state: final, after: nil, animate: !systemManaged, artwork:art)
            } else if current == nil, !restored.isEmpty, !dismissed, !systemManaged {
                current = card
                requestFailed = false
                batchID = card.attributes.batchID ?? batchID
                members.formUnion(restored.map(\.id))
                for row in restored.reversed() { presentation.include(row) }
                presentation.configure(post:nil,restored:state)
                lastState = state
            } else {
                finish(card, state: nil, after: nil, animate: false)
            }
        }
        pending = Set(active.map(\.id))
        if current == nil, members.isEmpty, let id = active.first?.liveBatch {
            batchID = id
        }
        // Count finished siblings of a newly joined group as well. A fully
        // settled, unrelated group has no active member and stays in history.
        let joining = Set(active.lazy.filter { !self.members.contains($0.id) }.compactMap(\.liveBatch))
        let candidates = joining.isEmpty ? active : rows
        for row in candidates.reversed() where row.active || row.liveBatch.map(joining.contains) == true {
            if members.insert(row.id).inserted { presentation.include(row) }
        }
        if current == nil, closing.isEmpty { JoinedBatches.clear() }
        let rejoining = current != nil
        if let first = active.first { start(first.title, submitted: active) }
        refresh(rows, restoring: rejoining)
    }

    private func finish(_ card: Card, state: State?, after prior: Task<Void, Never>?, animate: Bool,
                        artwork:Task<Data?,Never>? = nil) {
        guard closing[card.id] == nil else { return }
        let ticket = Completion()
        closing[card.id] = ticket
        ticket.run(card, state: state, after: prior, animate: animate, artwork:artwork) { [weak self] in
            JoinedBatches.clear(card.id)
            self?.closing[card.id] = nil
        }
    }

    /// Activity.end removes the Dynamic Island immediately. First publish the
    /// terminal content, then allow the native symbol transition to settle.
    @MainActor private final class Completion {
        private var assertion: UIBackgroundTaskIdentifier = .invalid
        private var wait: Task<Void, Never>?
        private var shortened = false
        private var discarded = false
        private var hideArtwork = false
        private var finalImage: Data?
        private var imageReady = false

        func shorten() { shortened = true; wait?.cancel() }
        func discard() { discarded = true; shorten() }
        func removeArtwork() { hideArtwork = true; shorten() }
        private func release() {
            guard assertion != .invalid else { return }
            let id = assertion
            assertion = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }

        func run(_ card: Card, state: State?, after prior: Task<Void, Never>?, animate: Bool,
                 artwork:Task<Data?,Never>?, done: @escaping @MainActor () -> Void) {
            // Only protect delivery of this last ActivityKit update and end.
            // The download itself is already complete and unblocked.
            if animate {
                assertion = UIApplication.shared.beginBackgroundTask(withName: "Tide.ActivityResult") { [weak self] in
                    self?.shorten()
                    self?.release()
                }
            }
            Task { @MainActor [self] in
                defer { release(); done() }
                await prior?.value
                guard let state, !discarded else {
                    artwork?.cancel()
                    await card.end(nil, dismissalPolicy: .immediate)
                    return
                }
                // A slow local movie decoder must not hold the island open.
                // One cancellable deadline, with no polling while decoding.
                if let artwork, !shortened, ActivityArtwork.enabled {
                    let timeout = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(700)) }
                    wait = timeout
                    let watch = Task { @MainActor [weak self] in
                        let data = await artwork.value
                        guard let self, !Task.isCancelled else {return}
                        finalImage = data
                        imageReady = true
                        timeout.cancel()
                    }
                    await timeout.value
                    wait = nil
                    watch.cancel()
                }
                if !imageReady { artwork?.cancel() }
                let bytes = ActivityArtwork.enabled && !hideArtwork ? (finalImage ?? state.picture) : nil
                var final = state.withThumbnail(bytes, attributes:card.attributes)
                let outcome:String
                if discarded {outcome = "discarded"}
                else if !ActivityArtwork.enabled || hideArtwork {outcome = "disabled"}
                else if shortened && !imageReady {outcome = "shortened"}
                else if bytes != nil && final.picture == nil {outcome = "payload-limit"}
                else if artwork != nil && !imageReady {outcome = "timeout"}
                else {outcome = final.picture == nil ? "unavailable" : "ready"}
                DiagnosticLog.record(.lookup,count:state.total,fields:[
                    "stage":"activity.thumbnail.final","result":outcome,"phase":state.phase.rawValue,
                    "activity_batch":card.attributes.batchID.map {RequestTrace.short($0)} ?? "legacy",
                    "thumbnail_bytes":String(final.picture?.count ?? 0)
                ])
                if animate && !shortened && card.activityState != .dismissed {
                    await card.update(ActivityContent(state: final, staleDate: nil))
                    if !shortened && (assertion != .invalid || UIApplication.shared.applicationState == .active) {
                        let delay = Task<Void, Never> { try? await Task.sleep(for: ActivityTiming.island) }
                        wait = delay
                        await delay.value
                        wait = nil
                    }
                }
                let policy: ActivityUIDismissalPolicy
                if !discarded, let until = state.removeAt, until > Date() {
                    policy = .after(until)
                } else { policy = .immediate }
                if hideArtwork || !ActivityArtwork.enabled { final.picture = nil }
                let content = ActivityContent(state: final, staleDate: nil)
                await card.end(discarded ? nil : content, dismissalPolicy: policy)
            }
        }
    }
}
