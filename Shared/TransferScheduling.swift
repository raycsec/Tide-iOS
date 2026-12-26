import Foundation

extension Transfers {
    /// Reconstruct both the queue and occupied slots from persisted rows.
    /// A restored, deliberately queued row is never an orphaned URLSession task.
    func rebuildAdmission() {
        admission = TransferAdmission()
        guard activeCount > 0 else {return}
        for item in rows.reversed() where item.active {
            admission.add(item.id, in: item.session, waiting: item.pendingAdmission)
        }
    }

    func offer(_ item: Transfer, action: Transfer.Pending) {
        if admission.admit(item.id, in: item.session) {
            begin(item, action: action)
        } else {
            var queued = item
            queued.pendingStart = action
            queued.phase = .waiting
            put(queued)
        }
    }

    func begin(_ item: Transfer, action: Transfer.Pending) {
        var current = item
        current.pendingStart = nil
        switch action {
        case .start: start(current)
        case .retry: retryAdmitted(current)
        case .resume: resumeAdmitted(current)
        }
    }

    func settleAdmission(_ item: Transfer, previous: Transfer?) {
        if let previous, previous.session != item.session {
            admission.release(previous.id, in: previous.session)
            drain(previous.session)
        }
        if !item.active {
            admission.release(item.id, in: item.session)
            drain(item.session)
        } else if previous?.active != true || previous?.pendingStart != item.pendingStart ||
                    previous?.session != item.session {
            admission.add(item.id, in: item.session, waiting: item.pendingAdmission)
        }
    }

    func drain(_ name: String) {
        guard name == Space.own || callbacks[name] != nil,
              admission.ready(in: name), draining.insert(name).inserted else { return }
        // Don't recurse through a long batch of synchronous failures. Keep a
        // background delivery open until all replacement tasks are registered.
        Task { @MainActor in
            defer { draining.remove(name); release(name) }
            var group = 0
            while let id = admission.next(in: name) {
                guard let item = transfer(id), item.session == name, item.phase == .waiting,
                      let action = item.pendingStart else {
                    admission.release(id, in: name)
                    continue
                }
                DiagnosticLog.record(.queued,task:item.id,trace:item.traceID,fields:item.traceFields)
                begin(item, action: action)
                DiagnosticLog.record(.started,task:item.id,elapsedMS:item.elapsedMS,trace:item.traceID)
                group += 1
                if group.isMultiple(of: 8) { await Task.yield() }
            }
        }
    }

    /// Save waiting metadata in small slices so a long gallery does not block
    /// the main actor. Promotions, removals and cancellations win over a stale
    /// checkpoint. Share handoff waits until every queued row is durable.
    func checkpoint(_ queued: [Transfer]) {
        guard !queued.isEmpty else { return }
        func save(_ item: Transfer) {
            guard let current = transfer(item.id, generation: item.generation), current.pendingAdmission else { return }
            if let failure = current.writeFailure() { stopForBudget(current, failure: failure) }
        }
        if queued.count <= 8 {
            for item in queued { save(item) }
            return
        }
        let key = UUID()
        let name = Space.own
        pendingValidation[key] = name
        uncheckpointed.formUnion(queued.map(\.id))
        #if MAIN_APP
        ProcessingWindow.shared.begin(key)
        #endif
        Task { @MainActor in
            defer {
                #if MAIN_APP
                ProcessingWindow.shared.end(key)
                #endif
                pendingValidation[key] = nil
                release(name)
            }
            for (index, item) in queued.enumerated() {
                save(item)
                uncheckpointed.remove(item.id)
                if index.isMultiple(of: 8) { await Task.yield() }
            }
        }
    }
}
