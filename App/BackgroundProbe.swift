#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import Combine
import CryptoKit
import Foundation
import UIKit

/// The runner holds each response (including headers for a cold start) until
/// the app enters the background. The probe holds no background assertion.
@MainActor enum BackgroundProbe {
    private static var running = false
    private static var fixtureTraces=Set<String>()

    // A generation lives on one submitted URLSession task. Seeing an identical
    // header twice distinguishes a transport replay from a second submission.
    static func mark(_ request:inout URLRequest, generation:UUID) {
        guard let url=request.url,url.host=="127.0.0.1",url.scheme=="http" else{return}
        let foreground=url.lastPathComponent=="reconnect.jpg" && WebLink.isPublic(url)
        let background=running && UUID(uuidString:url.deletingPathExtension().lastPathComponent) != nil
        guard foreground || background else{return}
        request.setValue(generation.uuidString,forHTTPHeaderField:"X-Tide-Probe-ID")
    }

    /// The app is launched once. Each subsequent request belongs to this
    /// series and carries only a loopback port and a fresh fixture UUID.
    private static func command(_ file: URL) async throws -> (UInt16, String) {
        let deadline = ProcessInfo.processInfo.systemUptime + 90
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path) else {
                throw CancellationError()
            }
            if FileManager.default.fileExists(atPath: file.path) {
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) <= 48
                else { throw Problem("Invalid simulator control file") }
                let fields = try String(contentsOf: file, encoding: .utf8).split(separator: " ", omittingEmptySubsequences: false)
                guard fields.count == 2, let port = UInt16(fields[0]), port > 1023,
                      let nonce = UUID(uuidString: String(fields[1]))?.uuidString
                else { throw Problem("Invalid loopback port or fixture UUID") }
                try FileManager.default.removeItem(at: file)
                return (port, nonce)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Problem("No next simulator command within 90 seconds")
    }

    static func run() async {
        let args = ProcessInfo.processInfo.arguments
        guard !running, let i = args.firstIndex(of: "-BackgroundProbe"), args.count > i + 3,
              let firstPort = UInt16(args[i + 1]), firstPort > 1023,
              let firstID = UUID(uuidString: args[i + 2])?.uuidString,
              let seriesID = UUID(uuidString: args[i + 3])?.uuidString else { return }
        let series = URL.documentsDirectory.appendingPathComponent("BackgroundSeries-\(seriesID)", isDirectory: true)
        guard let info = try? series.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink != true else { return }
        running = true
        fixtureTraces.removeAll()
        defer { running = false;fixtureTraces.removeAll() }
        let fm = FileManager.default
        let pid = Data(String(ProcessInfo.processInfo.processIdentifier).utf8)
        var used = Set<String>()
        do {
            for name in ["cold", "still", "live"] {
                let port: UInt16, nonce: String
                if name == "cold" {
                    (port, nonce) = (firstPort, firstID)
                } else {
                    (port, nonce) = try await command(series.appendingPathComponent(name + ".request"))
                }
                guard used.insert(nonce).inserted,
                      let url = URL(string: "http://127.0.0.1:\(port)/\(nonce).jpg")
                else { throw Problem("Repeated or invalid simulator request") }
                let folder = series.appendingPathComponent(nonce, isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                try pid.write(to: folder.appendingPathComponent("accepted"), options: .atomic)
                do {
                    try await check(folder: folder, address: url, live: name == "live", cold: name == "cold")
                } catch {
                    let reason = (error as? Problem)?.message ?? "fixture error \((error as NSError).code)"
                    try Data(reason.utf8).write(to: folder.appendingPathComponent("failed"), options: .atomic)
                }
                // check() has returned through all of its defers: the per-round
                // observers, fixture transfer and private local files are gone.
                guard !Transfers.shared.rows.contains(where: { $0.source == url }) else {
                    throw Problem("Previous simulator transfer still present after cleanup")
                }
                // Only include this simulator series. Never export unrelated
                // launches, and keep failure evidence even if a round fails.
                try await exportSample(to:series)
                try pid.write(to: folder.appendingPathComponent("cleaned"), options: .atomic)
            }
        } catch {
            let reason = (error as? Problem)?.message ?? "series error \((error as NSError).code)"
            try? Data(reason.utf8).write(to: series.appendingPathComponent("failed"), options: .atomic)
        }
    }

    private static func exportSample(to series:URL) async throws {
        let rows=await DiagnosticLog.entries().filter{fixtureTraces.contains($0.trace ?? "")}
        let archive=try DiagnosticArchive.package(name:"Background.txt",entries:rows)
        try archive.write(to:series.appendingPathComponent("BackgroundSample.zip"),options:.atomic)
    }

    private static func fixture(in center: Transfers, live: Bool) throws -> (Data, Data?) {
        if live {
            // Reuse the two synthetic inputs from -URLProbe. The corresponding
            // pair was already saved and verified, so no new Photos write is needed.
            guard let seed = center.rows.first(where: {
                $0.phase == .finished && $0.asset.kind == .live && $0.saved &&
                $0.title == "Sunset · 01" && $0.source?.absoluteString == "https://example.org/photo" &&
                $0.asset.w == 640 && $0.asset.h == 480 && HistoryListing.readable($0)
            }) else { throw Problem("Missing the local Live Photo fixture from URLProbe") }
            return (try Data(contentsOf: seed.primary), try Data(contentsOf: seed.secondary))
        }
        guard let source = SimulatorProbe.example().images.first?.urls.first, source.isFileURL
        else { throw Problem("Missing local JPEG") }
        return (try Data(contentsOf: source), nil)
    }

    private static func scheduled(_ row: Transfer, in session: URLSession) async throws -> Set<UUID> {
        guard let still = row.asset.urls.first, let motion = row.asset.motion.first,
              let taskID = row.taskIDs?[-1], let companion = row.companion,
              companion.pending, taskID != companion.taskID else { throw Problem("No prefetched motion task") }
        let requests = [still: taskID, motion: companion.taskID]
        let generations = Set([row.generation, companion.generation])
        // Verify both task IDs in this exact session. The handoff may promote
        // the motion component's tag to be the transfer's current generation.
        for _ in 0..<100 {
            let tags: [URL: UUID] = await withCheckedContinuation { continuation in
                session.getAllTasks { tasks in
                    var result = [URL: UUID]()
                    for task in tasks where task.state == .running {
                        guard let url = task.originalRequest?.url, requests[url] == task.taskIdentifier,
                              let tag = TransferRecovery.tag(for: task, among: [row]),
                              let id = UUID(uuidString: String(tag.prefix(36))) else { continue }
                        result[url] = id
                    }
                    continuation.resume(returning: result)
                }
            }
            if tags[still] == row.generation, tags[motion] == companion.generation { return generations }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Problem("Both Live Photo tracks must be scheduled in the foreground")
    }

    private static func verifyPair(_ transfer: Transfer, jpeg: Data) async throws {
        let still = try Data(contentsOf: transfer.resultURL)
        let asset = AVURLAsset(url: transfer.file("paired.mov"))
        let metadata = try await asset.loadMetadata(for: .quickTimeMetadata)
        let tracks = try await asset.load(.tracks)
        let marker = Data([0xff, 0xda])
        guard let id = LiveJPEG.identifier(still), !id.isEmpty,
              let contentID = metadata.first(where: { $0.identifier == .quickTimeMetadataContentIdentifier }),
              try await contentID.load(.stringValue) == id,
              tracks.contains(where: { $0.mediaType == .video }), tracks.contains(where: { $0.mediaType == .metadata }),
              let originalScan = jpeg.range(of: marker), let scan = still.range(of: marker),
              jpeg[originalScan.lowerBound...].elementsEqual(still[scan.lowerBound...])
        else { throw Problem("Pair metadata, video track or JPEG scan mismatch") }
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Observe only this fixture. Never wait for inventory before allowing the
    /// runner to switch apps, and never log request URLs or session credentials.
    private static func snapshot(_ stage: String, folder: URL, session: URLSession, row: Transfer) {
        let targets = Set(row.asset.urls + row.asset.motion)
        let summary = "row=\(row.phase.rawValue) bytes=\(row.receivedBytes ?? 0) " +
            "attempt=\(row.attempt) handoffs=\(row.handoffs ?? 0) issue=\(row.responseIssueCode ?? 0)"
        let destination = folder.appendingPathComponent("inventory-" + stage)
        let started = ProcessInfo.processInfo.systemUptime
        session.getAllTasks { tasks in
            var values = [String]()
            for task in tasks {
                guard let url = task.originalRequest?.url, targets.contains(url) else { continue }
                let state: String
                switch task.state {
                case .running: state = "running"
                case .suspended: state = "suspended"
                case .canceling: state = "canceling"
                case .completed: state = "completed"
                @unknown default: state = "unknown"
                }
                let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
                let code = (task.error as NSError?)?.code ?? 0
                values.append("\(url.pathExtension) id=\(task.taskIdentifier) \(state) bytes=\(task.countOfBytesReceived) http=\(status) error=\(code)")
            }
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            let detail = values.isEmpty ? "no matching system task" : values.sorted().joined(separator: ", ")
            let result = "\(summary) inventory=\(elapsed)ms [\(detail)]"
            try? Data(result.utf8).write(to: destination, options: .atomic)
        }
    }

    private static func check(folder: URL, address: URL, live: Bool, cold: Bool) async throws {
        let app = UIApplication.shared
        for _ in 0..<200 {
            if app.applicationState == .active { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let center = Transfers.shared
        let session = center.session(Space.own)
        guard app.applicationState == .active, session.configuration.identifier == Space.own
        else { throw Problem("No active app or background session") }
        let (jpeg, motion) = try fixture(in: center, live: live)
        try jpeg.write(to: folder.appendingPathComponent("source.jpg"), options: .atomic)
        try motion?.write(to: folder.appendingPathComponent("motion.mp4"), options: .atomic)
        let entered = folder.appendingPathComponent("background")
        let returned = folder.appendingPathComponent("foreground")
        let completed = folder.appendingPathComponent("completed-in-background")
        let received = folder.appendingPathComponent("received-in-background")
        let processing = folder.appendingPathComponent("processing-in-background")
        let persisted = folder.appendingPathComponent("persisted-in-background")
        let notices = NotificationCenter.default
        let off = notices.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            try? Data().write(to: entered, options: .atomic)
        }
        let on = notices.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            guard FileManager.default.fileExists(atPath: entered.path) else { return }
            try? Data().write(to: returned, options: .atomic)
        }
        let active = notices.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            guard FileManager.default.fileExists(atPath: entered.path) else { return }
            try? Data().write(to: folder.appendingPathComponent("active-again"), options: .atomic)
        }
        defer { notices.removeObserver(off); notices.removeObserver(on); notices.removeObserver(active) }

        let motionURL = address.deletingPathExtension().appendingPathExtension("mp4")
        let photo = Resource(kind: live ? .live : .image, urls: [address], motion: live ? [motionURL] : [])
        let post = Post(source: address, site: .web, title: "Background fixture", images: [photo])
        fixtureTraces.insert(RequestTrace.short(post.id))
        guard let id = center.enqueue([photo], post: post, album: false, retries: 0).first,
              let initial = center.rows.first(where: { $0.id == id }) else { throw Problem("Enqueue failed") }
        defer {
            if let row = center.rows.first(where: { $0.id == id }), row.active { center.cancel(row) }
            if let row = center.rows.first(where: { $0.id == id }) { center.remove(row) }
        }
        let generations: Set<UUID>
        if live {
            try Data().write(to: folder.appendingPathComponent("enqueued"), options: .atomic)
            generations = try await scheduled(initial, in: session)
        } else {
            generations = [initial.generation]
        }
        guard app.applicationState == .active, initial.session == Space.own,
              generations.contains(initial.generation), !FileManager.default.fileExists(atPath: entered.path)
        else { throw Problem("Foreground scheduling was not confirmed") }
        let observation = center.$rows.sink { rows in
            guard app.applicationState == .background,
                  let row = rows.first(where: { $0.id == id && generations.contains($0.generation) }) else { return }
            if let bytes = row.receivedBytes, bytes > 0, !FileManager.default.fileExists(atPath: received.path) {
                try? Data(String(bytes).utf8).write(to: received, options: .atomic)
            }
            if row.phase == .processing, !FileManager.default.fileExists(atPath: processing.path) {
                try? Data().write(to: processing, options: .atomic)
            }
            if row.phase == .finished, !FileManager.default.fileExists(atPath: completed.path) {
                try? Data().write(to: completed, options: .atomic)
            }
        }
        var zeroCheck: AnyCancellable?
        if cold {
            let marker = folder.appendingPathComponent("background-at-zero")
            // Observe synchronously at the lifecycle transition, without waiting
            // for a network callback or keeping the app running in the background.
            zeroCheck = notices.publisher(for: UIApplication.didEnterBackgroundNotification).sink { _ in
                guard let current = center.rows.first(where: { $0.id == id }),
                      current.phase == .running, current.progress == 0, current.attempt == 0,
                      (current.receivedBytes ?? 0) == 0,
                      current.generation == initial.generation, current.session == Space.own else { return }
                try? Data(id.uuidString.utf8).write(to: marker, options: .atomic)
            }
        }
        defer { observation.cancel(); zeroCheck?.cancel() }
        try Data(id.uuidString.utf8).write(to: folder.appendingPathComponent("started"), options: .atomic)
        snapshot("start", folder: folder, session: session, row: initial)
        if cold {
            // The host's simctl launch may take seconds. Switch directly
            // after enqueue, even before the first socket has connected.
            // The sole permitted destination is this round's loopback page.
            let page = address.appendingPathExtension("foreground")
            app.open(page, options: [:], completionHandler: { ok in
                let marker = folder.appendingPathComponent(ok ? "browser-opened" : "browser-failed")
                try? Data().write(to: marker, options: .atomic)
            })
        }
        var enteredAt: TimeInterval?
        var checkpoints = [2, 10, 25, 50]
        var observedReturn = false
        var observedState = ""
        let abort = folder.appendingPathComponent("abort")
        for _ in 0..<2400 {
            if FileManager.default.fileExists(atPath: abort.path) { throw CancellationError() }
            guard let row = center.rows.first(where: { $0.id == id }) else { throw Problem("Row disappeared") }
            let state = String(app.applicationState.rawValue)+" "+row.phase.rawValue
            if state != observedState {
                observedState = state
                try? Data(state.utf8).write(to: folder.appendingPathComponent("last-state"), options: .atomic)
            }
            if !observedReturn, FileManager.default.fileExists(atPath: returned.path) {
                observedReturn = true
                snapshot("return", folder: folder, session: session, row: row)
            }
            guard row.phase != .failed, row.phase != .cancelled else { throw Problem("Download failed: "+row.message) }
            guard generations.contains(row.generation) else { throw Problem("Transfer restarted") }
            if app.applicationState == .background,
               FileManager.default.fileExists(atPath: entered.path),
               !FileManager.default.fileExists(atPath: returned.path) {
                let now = ProcessInfo.processInfo.systemUptime
                if enteredAt == nil { enteredAt = now }
                if let enteredAt, let checkpoint = checkpoints.first, now - enteredAt >= Double(checkpoint) {
                    checkpoints.removeFirst()
                    snapshot("bg\(checkpoint)", folder: folder, session: session, row: row)
                }
                if row.phase == .finished,!FileManager.default.fileExists(atPath: persisted.path) {
                    let saved=try JSONDecoder().decode(Transfer.self,from:Data(contentsOf:row.file("task.json")))
                    guard saved.id==id, saved.generation==row.generation, saved.phase == .finished,
                          saved.session==Space.own, saved.progress==1, saved.asset.kind==photo.kind,
                          try Data(contentsOf:saved.primary)==jpeg,
                          let info=try? saved.resultURL.resourceValues(forKeys:[.fileSizeKey]), (info.fileSize ?? 0)>0
                    else {throw Problem("Background persistence mismatch")}
                    // Take an independent snapshot *before* activating the
                    // simulator. A PID change must not discard the final round.
                    try await exportSample(to:folder.deletingLastPathComponent())
                    var proofs=[digest(jpeg)]
                    if let motion {
                        let clip=try Data(contentsOf:saved.secondary)
                        guard motion==clip else{throw Problem("Background motion mismatch")}
                        try await verifyPair(saved,jpeg:jpeg)
                        proofs.append(digest(clip))
                    }
                    if app.applicationState == .background,!FileManager.default.fileExists(atPath:returned.path) {
                        try Data(proofs.joined(separator:"\n").utf8).write(to:persisted,options:.atomic)
                    }
                }
            }
            if row.phase == .finished, app.applicationState == .active,
               FileManager.default.fileExists(atPath: returned.path) {
                let disk = try JSONDecoder().decode(Transfer.self, from: Data(contentsOf: row.file("task.json")))
                let file = try Data(contentsOf: disk.primary)
                guard disk.id == id, disk.generation == row.generation, disk.phase == .finished,
                      disk.session == Space.own, disk.asset.kind == photo.kind, disk.progress == 1,
                      disk.asset.w == (live ? 640 : 1080), disk.asset.h == (live ? 480 : 1440), file == jpeg
                else { throw Problem("Persisted transfer or JPEG mismatch") }
                var hashes = [digest(file)]
                if let motion {
                    let clip = try Data(contentsOf: disk.secondary)
                    guard clip == motion else { throw Problem("Downloaded motion track mismatch") }
                    try Data().write(to:folder.appendingPathComponent("checking-pair"),options:.atomic)
                    try await verifyPair(disk, jpeg: file)
                    hashes.append(digest(clip))
                }
                try Data(hashes.joined(separator: "\n").utf8).write(to: folder.appendingPathComponent("verified"), options: .atomic)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Problem("Timed out waiting for the finished row on return")
    }
}
#endif
