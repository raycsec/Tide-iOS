import Combine
import Foundation
import Observation

/// Tab badges observe counts, history observes completed files. SwiftUI
/// coalesces adjacent writes without rebuilding an array of every saved ID.
@MainActor @Observable final class TransferSummary {
    private(set) var activeCount = 0
    private(set) var finishedRevision: UInt = 0

    func update(_ change: TransferStore.Change, activeCount: Int) {
        if self.activeCount != activeCount { self.activeCount = activeCount }
        if change.finished { finishedRevision &+= 1 }
    }
}

/// Subscribers read committed state by ID. Delayed work queues only a signal,
/// so pending deliveries cannot retain a full array for every progress tick.
@MainActor final class TransferEvents: ObservableObject {
    let summary = TransferSummary()
    private let changes = PassthroughSubject<TransferStore.Change, Never>()
    @Published private(set) var recordRevision: UInt = 0

    var updates: AnyPublisher<TransferStore.Change, Never> {
        changes.eraseToAnyPublisher()
    }

    func send(_ change: TransferStore.Change, activeCount: Int) {
        if change.active || change.finished { summary.update(change, activeCount: activeCount) }
        if change.records { recordRevision &+= 1 }
        else if change.sections { objectWillChange.send() }
        changes.send(change)
    }
}

extension Transfers {
    var changeEvents: AnyPublisher<Void, Never> {
        events.updates.map { _ in () }.prepend(()).eraseToAnyPublisher()
    }

    var activeEvents: AnyPublisher<Void, Never> {
        events.updates.filter(\.active).map { _ in () }.prepend(()).eraseToAnyPublisher()
    }

    func updates(for id: UUID) -> AnyPublisher<Transfer, Never> {
        events.updates.filter { $0.id == nil || $0.id == id }
            .compactMap { [weak self] _ in self?.transfer(id) }
            .eraseToAnyPublisher()
    }
}

#if !MAIN_APP
/// Only the foreground fallback panel needs byte updates in the extension.
/// Snapshot and subscribe on the same actor, preserving submission order even
/// when a transfer finishes before the panel appears. A nil ID means a reset
/// or a membership change, so removed items must be looked up again too.
@MainActor final class ShareTransferBatch: ObservableObject {
    @Published private(set) var items: [Transfer]
    private var observation: AnyCancellable?

    init(ids: [UUID], center: Transfers) {
        let selected = Set(ids)
        items = ids.compactMap { center.transfer($0) }
        observation = center.events.updates
            .filter { change in change.id.map(selected.contains) ?? true }
            .throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                self?.items = ids.compactMap { center.transfer($0) }
            }
    }
}
#endif
