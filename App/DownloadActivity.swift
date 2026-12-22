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

    static func summarize(_ items: [Transfer]) -> Self {
        var counts = Self()
        for item in items {
            let phase: Phase
            switch item.phase {
            case .waiting, .running, .processing: phase = .running
            case .finished: phase = .complete
            case .failed: phase = .failed
            case .paused: phase = .paused
            case .cancelled: phase = .cancelled
            }
            counts.include(phase, progress: item.progress, received: item.receivedBytes ?? 0,
                           album: item.album, savedToPhotos: item.saved, message: item.message, kind: media(item))
        }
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
    private var current: Card?
    #if DEBUG && targetEnvironment(simulator)
    var probeCard: Card? { current }
    private(set) var probeFailure = ""
    #endif
    private var writing: Task<Void, Never>?
    private var lastState: State?
    private var lastSent = Date.distantPast
    private var closing = [String: Completion]()
    private var dismissed = false
    private var media: TransferAttributes.Media?
    private var presentation = ActivityPresentation()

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
        let kind = ActivityTotals.media(item)
        media = media == nil || media == kind ? kind : .mixed
        presentation.include(item)
        item.liveBatch = batchID
        members.insert(item.id)
        pending.insert(item.id)
    }

    func start(_ title: String, intent: Bool = false, post: Post? = nil, submitted: [Transfer] = []) {
        guard !pending.isEmpty, !dismissed, current == nil,
              intent || UIApplication.shared.applicationState == .active, enabled else { return }
        // A new batch may start before the checkmark's dwell time expires.
        // Finish the previous Island now, leaving its Lock Screen result intact.
        for ticket in closing.values { ticket.shorten() }
        let text = TransferAttributes.short(title)
        let attributes = TransferAttributes(title: text.isEmpty ? tr("拾流") : text, batchID: batchID)
        let items = submitted.isEmpty ? [presentation.lead].compactMap { $0 } : submitted
        presentation.configure(post: post)
        var state = State(progress: 0, detail: tr("正在下载"), total: members.count, ended: false,
                          result: .running, completed: 0, media: media)
        state.overview = presentation.describe(items)
        state = state.withThumbnail(presentation.picture,attributes:attributes)
        do {
            current = try Card.request(attributes: attributes,
                                       content: ActivityContent(state: state, staleDate: Date(timeIntervalSinceNow: 1800)),
                                       pushType: nil)
        } catch {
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
        lastSent = .distantPast
        if let current {loadCurrent(items, card:current)}
    }

    private func loadCurrent(_ items: [Transfer], card: Card) {
        let batch = batchID
        presentation.advance(items) { [weak self] bytes in
            guard let self, self.current?.id == card.id, self.batchID == batch,
                  let state = self.lastState, !state.ended, self.usable(card) else {return}
            self.publish(state.withThumbnail(bytes,attributes:card.attributes),to:card)
        }
    }

    private func publish(_ state:State,to card:Card) {
        guard state != lastState else {return}
        lastState = state
        let prior = writing
        writing = Task {
            await prior?.value
            guard !Task.isCancelled else {return}
            await card.update(ActivityContent(state: state, staleDate: Date(timeIntervalSinceNow:900)))
        }
    }

    func coverPreferenceChanged(rows:[Transfer]) {
        presentation.preferenceChanged()
        if current != nil { refresh(rows) }
    }

    func changed(_ item: Transfer, rows: [Transfer]) {
        guard members.contains(item.id) else { return }
        if item.active { pending.insert(item.id) } else { pending.remove(item.id) }
        if !item.active, presentation.focused == item.id {
            // Invalidate the prior picture even during progress throttling.
            presentation.cancel()
            if !pending.isEmpty, let current {
                loadCurrent(rows.filter { pending.contains($0.id) && $0.active },card:current)
            }
        }
        // A flood of completions should not publish hundreds of Live Activity
        // updates. The final row always bypasses throttling.
        guard pending.isEmpty || (current != nil && Date().timeIntervalSince(lastSent) >= 1.2) else { return }
        refresh(rows)
    }

    func refresh(_ rows: [Transfer]) {
        guard let card = current, usable(card) else {
            if current != nil { dismissed = true; current = nil }
            if pending.isEmpty { reset() }
            return
        }
        let items = rows.filter { members.contains($0.id) }
        guard !items.isEmpty else {
            reset()
            Task { await card.end(nil, dismissalPolicy: .immediate) }
            return
        }
        let now = Date()
        var state = ActivityTotals.summarize(items).snapshot(at: now, minutes: minutes)
        state.overview = presentation.describe(items)
        lastSent = now
        if state.ended {
            // Retained results include outright failures, even before 1%.
            // Keep the displayed frame if decoding the original cover times out.
            state = state.withThumbnail(presentation.picture, attributes:card.attributes)
            let artwork = state.phase.retain ? presentation.finalPicture(items) : nil
            finish(card, state: state, after: writing, animate: true, artwork:artwork)
            reset()
        } else {
            loadCurrent(items, card:card)
            publish(state.withThumbnail(presentation.picture, attributes:card.attributes),to:card)
        }
    }

    private func reset() {
        presentation.cancel()
        presentation = ActivityPresentation()
        current = nil
        writing = nil
        lastState = nil
        lastSent = .distantPast
        batchID = UUID()
        media = nil
        members.removeAll()
        pending.removeAll()
        dismissed = false
    }

    func preferenceChanged(_ show: Bool, rows: [Transfer]) {
        guard show else {
            writing?.cancel()
            ActivityArtwork.purge()
            let card = current
            reset()
            for ticket in closing.values { ticket.discard() }
            for old in Card.activities where closing[old.id] == nil && old.id != card?.id {
                Task { await old.end(nil, dismissalPolicy: .immediate) }
            }
            if let card { Task { await card.end(nil, dismissalPolicy: .immediate) } }
            return
        }
        restore(rows)
    }

    /// Rejoin only the active batch. Never reuse a completed card as a new
    /// progress indicator when returning to the app from the Lock Screen.
    func restore(_ rows: [Transfer]) {
        guard enabled else { preferenceChanged(false, rows: rows); return }
        let active = rows.filter(\.active)
        if let card = current, !usable(card) { current = nil; dismissed = true }
        for card in Card.activities where card.id != current?.id && closing[card.id] == nil && usable(card) {
            let state = card.content.state
            if state.ended {
                finish(card, state: state, after: nil, animate: false)
                continue
            }
            let restored = card.attributes.batchID.map { id in rows.filter { $0.liveBatch == id } } ?? active
            if !restored.isEmpty, !restored.contains(where: \.active) {
                let recovered = ActivityPresentation()
                if let lead = restored.last {recovered.include(lead)}
                recovered.configure(post:nil,restored:state)
                var final = ActivityTotals.summarize(restored).snapshot(at: Date(), minutes: minutes)
                final.overview = state.overview ?? recovered.describe(restored)
                final = final.withThumbnail(recovered.picture,attributes:card.attributes)
                let art = final.phase.retain ? recovered.finalPicture(restored) : nil
                finish(card, state: final, after: nil, animate: true, artwork:art)
            } else if current == nil, !restored.isEmpty, !dismissed {
                current = card
                batchID = card.attributes.batchID ?? batchID
                members.formUnion(restored.map(\.id))
                if let lead = restored.last {presentation.include(lead)}
                presentation.configure(post:nil,restored:state)
                lastState = state
            } else {
                Task { await card.end(nil, dismissalPolicy: .immediate) }
            }
        }
        pending = Set(active.map(\.id))
        members.formUnion(pending)
        if let first = active.first { presentation.include(first);start(first.title,submitted:active) }
        refresh(rows)
    }

    private func finish(_ card: Card, state: State, after prior: Task<Void, Never>?, animate: Bool,
                        artwork:Task<Data?,Never>? = nil) {
        guard closing[card.id] == nil else { return }
        let ticket = Completion()
        closing[card.id] = ticket
        ticket.run(card, state: state, after: prior, animate: animate, artwork:artwork) { [weak self] in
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
        private var finalImage: Data?
        private var imageReady = false

        func shorten() { shortened = true; wait?.cancel() }
        func discard() { discarded = true; shorten() }
        private func release() {
            guard assertion != .invalid else { return }
            let id = assertion
            assertion = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }

        func run(_ card: Card, state: State, after prior: Task<Void, Never>?, animate: Bool,
                 artwork:Task<Data?,Never>?, done: @escaping @MainActor () -> Void) {
            // Only protect delivery of this last ActivityKit update and end.
            // The download itself is already complete and unblocked.
            if animate {
                assertion = UIApplication.shared.beginBackgroundTask(withName: "Tide.ActivityResult") { [weak self] in
                    self?.shorten()
                    self?.release()
                }
            }
            Task { @MainActor in
                defer { release(); done() }
                await prior?.value
                // A slow local movie decoder must not hold the island open.
                // Never make file delivery depend on the result of this task.
                if let artwork, !discarded {
                    let watch = Task { @MainActor [weak self] in
                        let data = await artwork.value
                        guard let self, !Task.isCancelled else {return}
                        finalImage = data
                        imageReady = true
                    }
                    for _ in 0..<20 {
                        if imageReady || discarded {break}
                        try? await Task.sleep(for:.milliseconds(35))
                    }
                    watch.cancel()
                    if !imageReady {artwork.cancel()}
                }
                let bytes = ActivityArtwork.enabled ? (finalImage ?? state.picture) : nil
                let final = state.withThumbnail(bytes, attributes:card.attributes)
                let outcome:String
                if discarded {outcome = "discarded"}
                else if !ActivityArtwork.enabled {outcome = "disabled"}
                else if bytes != nil && final.picture == nil {outcome = "payload-limit"}
                else if artwork != nil && !imageReady {outcome = "timeout"}
                else {outcome = final.picture == nil ? "unavailable" : "ready"}
                DiagnosticLog.record(.lookup,count:state.total,fields:[
                    "stage":"activity.thumbnail.final","result":outcome,"phase":state.phase.rawValue,
                    "activity_batch":card.attributes.batchID.map {RequestTrace.short($0)} ?? "legacy",
                    "thumbnail_bytes":String(final.picture?.count ?? 0)
                ])
                let content = ActivityContent(state: final, staleDate: nil)
                if animate && !discarded && card.activityState != .dismissed {
                    await card.update(content)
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
                await card.end(discarded ? nil : content, dismissalPolicy: policy)
            }
        }
    }
}
