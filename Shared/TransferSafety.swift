import Foundation

extension Transfer {
    /// A record controls file paths and URLSession ownership on the next
    /// launch. Reject invalid metadata without deleting user media.
    var safeRecord: Bool {
        guard !pendingAdmission || phase == .waiting,
              session == Space.mainID || session == Space.shareID,
              (1...12).contains(fileExt.utf8.count),
              fileExt.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }),
              (0...RetryPolicy.limit).contains(retries), (0...1_000_000).contains(attempt),
              (0...1_000_000).contains(handoffs ?? 0), (0...1).contains(progress),
              (0...1).contains(companion?.fraction ?? 0), created.timeIntervalSince1970.isFinite,
              (0...DownloadBudget.maximumTransferBytes).contains(receivedBytes ?? 0),
              (0...(receivedBytes ?? 0)).contains(secondaryBytes ?? 0),
              (0...DownloadBudget.maximumTransferBytes).contains(primaryTotalBytes ?? 0),
              (0...DownloadBudget.maximumTransferBytes).contains(secondaryTotalBytes ?? 0),
              (taskIDs?.count ?? 0) <= 16, taskIDs?.allSatisfy({ $0.key >= -1 && $0.key < 1_000_000 && $0.value > 0 }) != false
        else { return false }
        if let plan {
            guard (1...DownloadBudget.maximumTransferBytes).contains(plan.total),
                  (1...9).contains(plan.pieces.count), plan.validator.utf8.count <= 1024 else { return false }
            var cursor: Int64 = 0
            for part in plan.pieces {
                guard part.start == cursor, part.end < plan.total, part.count > 0,
                      (0...part.count).contains(part.bytes) else { return false }
                cursor = part.end + 1
            }
            guard cursor == plan.total else { return false }
        }
        return true
    }

    var expectedBytes: Int64? {
        guard let primary = plan?.total ?? primaryTotalBytes, primary > 0 else { return nil }
        guard dual else { return primary }
        guard let second = secondaryTotalBytes, second > 0, primary <= Int64.max - second else { return nil }
        return primary + second
    }
}

extension Transfers {
    func releaseBudget(_ key: ObjectIdentifier) {
        monitor.finish(key)
        responseBudgets[key] = nil
        budgetOwners[key] = nil
    }

    func releaseBudget(for id: UUID, generation: UUID? = nil) {
        guard !budgetOwners.isEmpty else { return }
        let matches = budgetOwners.compactMap { key, value -> ObjectIdentifier? in
            guard value.transfer == id, generation == nil || value.generation == generation else { return nil }
            return key
        }
        for key in matches { releaseBudget(key) }
    }

    func releaseBudgets(in session: String) {
        let matches = budgetOwners.compactMap { key, item in item.session == session ? key : nil }
        for key in matches { releaseBudget(key) }
    }

    func stopForBudget(_ item: Transfer, failure: DownloadBudget.Failure) {
        // A late callback cannot stop a retry. A new generation being
        // persisted by start() may not have reached the store yet.
        if !item.pendingAdmission || item.pendingStart == .resume {
            stopTasks(item)
            cancelCompanion(item)
        }
        if let writer = assemblyTasks[item.generation] {
            stoppingWriters[item.id] = writer
            writer.cancel()
            Task { @MainActor in
                await writer.value
                if stoppingWriters[item.id] == writer { stoppingWriters[item.id] = nil }
            }
        }
        var stopped = item
        if stopped.companion?.saved != true, stopped.dual, !stopped.isSecond {
            stopped.progress = max(0, stopped.progress - stopped.companionProgress)
            stopped.recordBytes(0, secondary: true)
            stopped.companion = nil
        }
        if item.isStream {
            if let work = streamWork[item.id] {
                stopped.recordBytes(work.bytes, secondary: false)
                stopped.progress = work.progress
            }
            dropStream(item, files: false)
        } else if let plan = item.plan {
            stopped.recordBytes(plan.savedBytes, secondary: false)
            stopped.progress = stopped.savedProgress
        }
        stopped.generation = UUID()
        stopped.pendingStart = nil
        stopped.companion = nil
        stopped.taskIDs = nil
        stopped.phase = .failed
        switch failure {
        case .tooLarge:
            stopped.responseIssueCode = URLError.Code.dataLengthExceedsMaximum.rawValue
            stopped.message = tr("文件超过大小上限")
        case .space:
            stopped.responseIssueCode = URLError.Code.cannotWriteToFile.rawValue
            stopped.message = tr("写入失败，请检查剩余空间。")
        case .invalid:
            stopped.responseIssueCode = URLError.Code.cannotDecodeContentData.rawValue
            stopped.message = tr("文件返回不完整。")
        }
        stopped.diagnostic = stopped.message
        put(stopped)
    }

    /// No admission decisions from HEAD or parsed HTML. Use response
    /// metadata only when it describes the bytes URLSession actually stores.
    func enforceBudget(_ item: Transfer, task: URLSessionDownloadTask, written: Int64,
                       expected: Int64, final: Bool = false) -> Bool {
        let id = ObjectIdentifier(task)
        if budgetOwners[id]?.transfer != item.id {
            let generation = item.ownsCompanion(task) ? item.companion?.generation ?? item.generation : item.generation
            budgetOwners[id] = (item.session, item.id, generation)
        }
        var body: DownloadBudget.Body
        let secondary = item.isSecond || item.ownsCompanion(task)
        if let prior = responseBudgets[id] {
            body = prior
        } else {
            let kind: DownloadBudget.Kind = item.isStream ? .stream : secondary ? .secondary :
                item.asset.kind == .video ? .movie : .image
            body = .init(kind: kind)
            if let http = task.response as? HTTPURLResponse {
                let type = http.mimeType?.lowercased() ?? ""
                let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
                if !(200..<300).contains(http.statusCode) || type.contains("html") || type.contains("json") || type.contains("mpegurl") {
                    body = .init(kind: .errorBody)
                }
                if encoding == nil || encoding == "identity" {
                    if let range = SizeHeader.partial(http) {
                        body.responseLength = range.end - range.start + 1
                        if !item.isStream { body.trackLength = range.total }
                    } else if http.expectedContentLength > 0 {
                        body.responseLength = http.expectedContentLength
                    } else if expected > 0 {
                        body.responseLength = expected
                    }
                }
                // Do not allow a server to manufacture an unlimited response
                // by withholding its length on a validated byte-range request.
                if http.statusCode == 206, let i = segment(task), i >= 0 {
                    if let plan = item.plan, plan.pieces.indices.contains(i) {
                        body.responseLength = plan.pieces[i].count
                        body.trackLength = plan.total
                    } else if let plan = streamWork[item.id]?.plan, i < plan.count,
                              let range = plan[i].range {
                        body.responseLength = range.count
                    }
                }
                if !final { responseBudgets[id] = body }
            } else if expected > 0 {
                // Some URLSession implementations report a length on the
                // callback before exposing the HTTP response. This value
                // never comes from countOfBytesClientExpectsToReceive.
                // Re-evaluate headers on the next callback when available.
                body.responseLength = expected
            }
        }
        let sibling: Int64
        if !item.dual || item.isStream { sibling = 0 }
        else if secondary { sibling = max(item.primaryBytes, item.plan?.total ?? item.primaryTotalBytes ?? 0) }
        else { sibling = max(item.secondaryBytes ?? 0, item.secondaryTotalBytes ?? 0) }
        do {
            // A short HTTP error response still belongs to the ordinary
            // status / alternate-source path. Its body has a hard upper cap.
            let errorPage = body.kind == .errorBody
            let remaining = try body.remaining(written: written, sibling: errorPage ? 0 : sibling,
                                               final: final && !errorPage)
            try monitor.check(id, written: written, remaining: remaining,
                              now: ProcessInfo.processInfo.systemUptime, final: final) {
                DownloadBudget.freeBytes(at: Space.root)
            }
            return true
        } catch {
            releaseBudget(id)
            if !final { task.cancel() }
            stopForBudget(item, failure: error as? DownloadBudget.Failure ?? .invalid)
            return false
        }
    }

    // A background daemon may deliver progress before a row can be matched.
    // Bound its writes without turning a temporary lookup miss into a user
    // failure, and never install a file or publish state from this path.
    func guardUnclaimed(_ task: URLSessionDownloadTask, in session: URLSession,
                        written: Int64, expected: Int64) {
        guard task.state == .running else { return }
        let name = session.configuration.identifier ?? Space.own
        guard sessions[name] === session else { return }
        let id = ObjectIdentifier(task)
        if budgetOwners[id] == nil { budgetOwners[id] = (name, UUID(), UUID()) }
        let http = task.response as? HTTPURLResponse
        let bad = http.map { !(200..<300).contains($0.statusCode) } ?? false
        let kind: DownloadBudget.Kind = bad ? .errorBody : .movie
        let declared = max(expected, http?.expectedContentLength ?? -1)
        do {
            guard max(written, declared) <= kind.maximum(known: declared > 0) else {
                throw DownloadBudget.Failure.tooLarge
            }
            let remaining = max(0, declared) - min(max(0, written), max(0, declared))
            try monitor.check(id, written: written, remaining: remaining,
                              now: ProcessInfo.processInfo.systemUptime) {
                DownloadBudget.freeBytes(at: Space.root)
            }
        } catch {
            releaseBudget(id)
            task.cancel()
        }
    }

    static func storageFailure(_ error: Error) -> DownloadBudget.Failure? {
        if let failure = error as? DownloadBudget.Failure { return failure }
        if let code = (error as? URLError)?.code {
            switch code {
            case .dataLengthExceedsMaximum: return .tooLarge
            case .cannotCreateFile, .cannotWriteToFile, .cannotMoveFile, .cannotCloseFile: return .space
            default: break
            }
        }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC {
            return .space
        }
        return nil
    }
}
