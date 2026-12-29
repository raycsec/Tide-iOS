import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Limits are only for temporary viewer inputs. Explicit downloads never use
/// this transport and retain their original bytes, resolution and format.
enum PreviewLimits {
    static let mib = 1_048_576
    static let dash = 48 * mib
    #if MAIN_APP
    static let movie = 192 * mib, audio = 32 * mib
    static let still = 16 * mib, motion = 64 * mib
    static let process = 512 * mib
    static let displaySide = 2880
    #else
    static let movie = 96 * mib, audio = 16 * mib
    static let still = 8 * mib, motion = 32 * mib
    static let process = 256 * mib
    static let displaySide = 1920
    #endif

    static func picture(_ pixels: Int) -> Int {
        if pixels <= 120 { return 4 * mib }
        return pixels <= 640 ? 16 * mib : 48 * mib
    }

    /// One visible image can have hundreds of alternative URLs. Do not let
    /// the configured retry count multiply that list into a long write loop.
    struct PictureAttempts {
        private var mirrors = Set<URL>()
        private(set) var remaining = 10

        mutating func allow(_ url: URL) -> Bool {
            if url.isFileURL { return true }
            guard remaining > 0, mirrors.count < 6 || mirrors.contains(url) else { return false }
            mirrors.insert(url)
            remaining -= 1
            return true
        }
    }

    // ImageIO is asked to downsample. Also reject nonsensical canvases
    // before the codec gets a chance to allocate the original dimensions.
    static func validCanvas(width: Int, height: Int) -> Bool {
        (1...32768).contains(width) && (1...32768).contains(height)
            && width <= 160_000_000 / height
    }

    enum Issue: Error, Equatable {
        case invalid, oversized, noSpace, temporaryServer
    }

    /// Content-Length is a veto and a consistency check, never permission to
    /// write. A stream without a length is subject to exactly the same cap.
    struct Body {
        let limit: Int
        private(set) var received = 0
        private(set) var expected: Int?
        private(set) var accepted = false

        init(limit: Int) { self.limit = limit }

        mutating func start(_ response: HTTPURLResponse, rangeBytes: Int? = nil) throws {
            guard !accepted, limit > 0 else { throw Issue.invalid }
            if response.statusCode == 408 || response.statusCode >= 500 { throw Issue.temporaryServer }
            let type = response.mimeType?.lowercased() ?? ""
            let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard response.statusCode == (rangeBytes == nil ? 200 : 206),
                  encoding == nil || encoding == "identity",
                  !type.hasPrefix("multipart/"), !type.contains("html"), !type.contains("json"),
                  !type.contains("xml"), !type.contains("mpegurl"),
                  rangeBytes != nil || response.value(forHTTPHeaderField: "Content-Range") == nil
            else { throw Issue.invalid }
            var announced = rangeBytes
            if let raw = response.value(forHTTPHeaderField: "Content-Length") {
                guard (1...19).contains(raw.utf8.count), raw.utf8.allSatisfy({ (48...57).contains($0) }),
                      let count = Int(raw), count > 0, rangeBytes == nil || rangeBytes == count
                else { throw Issue.invalid }
                announced = count
            }
            if let announced, announced <= 0 || announced > limit { throw Issue.oversized }
            expected = announced
            accepted = true
        }

        mutating func consume(_ count: Int) throws {
            guard accepted, count >= 0 else { throw Issue.invalid }
            guard count <= (expected ?? limit) - received else { throw Issue.oversized }
            received += count
        }

        func finish() throws -> Int {
            guard accepted, received > 0, expected == nil || received == expected else { throw Issue.invalid }
            return received
        }
    }

    /// Reuse a connection pool without a second URLCache copy of media.
    static func session(seconds: TimeInterval, configuration config: URLSessionConfiguration = .ephemeral) -> URLSession {
        config.urlCache = nil
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = seconds
        return URLSession(configuration: config, delegate: Streams(), delegateQueue: nil)
    }
    static let mediaSession = session(seconds: 60)
    static let rangeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config)
    }()

    /// Only publish a complete, verified file. The caller owns the enclosing
    /// scratch directory. Failed mirrors never leave a prefix at the final URL.
    @discardableResult
    static func fetch(_ request: URLRequest, session: URLSession, to file: URL, limit: Int,
                      quota: PreviewQuota,
                      range: (@Sendable (HTTPURLResponse) throws -> Int)? = nil) async throws -> Int {
        try Task.checkCancellation()
        guard file.isFileURL, limit > 0 else { throw Issue.invalid }
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let partial = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".partial")
        let sink = FileSink(file: partial, limit: limit, quota: quota, range: range)
        defer { try? FileManager.default.removeItem(at: partial) }
        // Production pools use a serial delegate. Injected sessions retain
        // their protocol handlers and cookie policy via the same configuration.
        let existing = session.delegate as? Streams
        let streams = existing ?? Streams()
        let client = existing == nil
            ? URLSession(configuration: session.configuration, delegate: streams, delegateQueue: nil) : session
        defer { if existing == nil { client.finishTasksAndInvalidate() } }
        let bytes = try await sink.receive(request, session: client, streams: streams)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial, to: file)
        return bytes
    }

    /// A single delegate owns each pool. The lock protects registration from
    /// concurrent callers. File writes happen outside it on the serial queue.
    private final class Streams: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var streams = [Int: FileSink]()

        func attach(_ sink: FileSink, to task: URLSessionTask) {
            lock.withLock { streams[task.taskIdentifier] = sink }
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            let sink = lock.withLock { streams[dataTask.taskIdentifier] }
            completionHandler(sink?.accept(response) == true ? .allow : .cancel)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let sink = lock.withLock { streams[dataTask.taskIdentifier] }
            if sink?.append(data) != true { dataTask.cancel() }
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        willCacheResponse proposedResponse: CachedURLResponse,
                        completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void) {
            completionHandler(nil)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let sink = lock.withLock { streams.removeValue(forKey: task.taskIdentifier) }
            sink?.finish(error)
        }
    }

    /// A plain download task would let URLSession write an unlimited
    /// temporary file before returning control to the preview.
    private final class FileSink: @unchecked Sendable {
        private let file: URL
        private let quota: PreviewQuota
        private let range: (@Sendable (HTTPURLResponse) throws -> Int)?
        private var body: Body
        private var output: FileHandle?
        private var failure: Error?
        private var reply: CheckedContinuation<Int, Error>?
        private var batch = Data()
        private let lock = NSLock()
        private var cancelled = false
        private var current: URLSessionDataTask?

        init(file: URL, limit: Int, quota: PreviewQuota,
             range: (@Sendable (HTTPURLResponse) throws -> Int)?) {
            self.file = file
            self.quota = quota
            self.range = range
            self.body = Body(limit: limit)
        }

        private func cancel() {
            let task = lock.withLock { cancelled = true; return current }
            task?.cancel()
        }

        func receive(_ request: URLRequest, session: URLSession, streams: Streams) async throws -> Int {
            // A stalled server may keep an idle timeout alive with single
            // bytes. The absolute deadline also applies to injected sessions.
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(65)) } catch { return }
                self?.cancel()
            }
            defer { timer.cancel() }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiter in
                    lock.withLock {
                        guard !cancelled else { waiter.resume(throwing: CancellationError()); return }
                        let task = session.dataTask(with: request)
                        streams.attach(self, to: task)
                        current = task
                        reply = waiter
                        task.resume()
                    }
                }
            } onCancel: { self.cancel() }
        }

        func accept(_ response: URLResponse) -> Bool {
            do {
                guard let http = response as? HTTPURLResponse else { throw Issue.invalid }
                try body.start(http, rangeBytes: try range?(http))
                try quota.check(file, needed: body.expected ?? 1)
                guard FileManager.default.createFile(atPath: file.path, contents: nil)
                else { throw Issue.noSpace }
                output = try FileHandle(forWritingTo: file)
                return true
            } catch {
                failure = error
                return false
            }
        }

        private func write(_ data: Data) throws {
            guard let output else { throw Issue.invalid }
            try quota.charge(data.count, at: file)
            try output.write(contentsOf: data)
        }

        func append(_ data: Data) -> Bool {
            guard failure == nil else { return false }
            if data.isEmpty { return true }
            do {
                try body.consume(data.count)
                if data.count >= 65536 {
                    if !batch.isEmpty {
                        try write(batch)
                        batch.removeAll(keepingCapacity: false)
                    }
                    try write(data)
                }
                else {
                    batch.append(data)
                    if batch.count >= 65536 {
                        try write(batch)
                        batch.removeAll(keepingCapacity: false)
                    }
                }
                return true
            } catch {
                failure = error
                return false
            }
        }

        func finish(_ error: Error?) {
            let stopped = lock.withLock { current = nil; return cancelled }
            guard let reply else { return }
            self.reply = nil
            do {
                if stopped { throw CancellationError() }
                if let problem = failure ?? error { throw problem }
                let bytes = try body.finish()
                if !batch.isEmpty { try write(batch) }
                try output?.close()
                output = nil
                reply.resume(returning: bytes)
            } catch {
                try? output?.close()
                output = nil
                reply.resume(throwing: error)
            }
        }
    }
}

/// One owner per preview, shared between simultaneous audio and video reads.
/// Charge actual data before writing and retain the charge until the scratch
/// folder is discarded. Failed mirrors count toward the same finite allowance.
final class PreviewQuota: @unchecked Sendable {
    private static let lock = NSLock()
    private static var used = 0
    private var charged = 0
    private var sinceCheck = 0
    private static let reserve = 96 * PreviewLimits.mib

    static func permits(available: Int64, needed: Int) -> Bool {
        needed >= 0 && available >= Int64(reserve) && Int64(needed) <= available - Int64(reserve)
    }

    func check(_ file: URL, needed: Int) throws {
        let info = try FileManager.default.attributesOfFileSystem(forPath: file.deletingLastPathComponent().path)
        guard let available = info[.systemFreeSize] as? NSNumber,
              Self.permits(available: available.int64Value, needed: needed) else { throw PreviewLimits.Issue.noSpace }
    }

    func charge(_ bytes: Int, at file: URL, forceCheck: Bool = false) throws {
        let verify = try Self.lock.withLock {
            guard bytes >= 0, bytes <= PreviewLimits.process - Self.used else { throw PreviewLimits.Issue.oversized }
            charged += bytes
            Self.used += bytes
            sinceCheck += bytes
            guard forceCheck || sinceCheck >= 4 * PreviewLimits.mib else { return false }
            sinceCheck = 0
            return true
        }
        if verify { try check(file, needed: bytes) }
    }

    deinit { Self.lock.withLock { Self.used -= charged } }
}

enum MovieFolders {
    private static let lock = NSLock()
    private static var inUse = Set<String>()
    static func reserve(_ dir: URL) { lock.withLock { _ = inUse.insert(dir.lastPathComponent) } }
    static func release(_ dir: URL) { lock.withLock { _ = inUse.remove(dir.lastPathComponent) } }
    static func active(_ dir: URL) -> Bool { lock.withLock { inUse.contains(dir.lastPathComponent) } }
}

/// A writer can finish cancelling after AVPlayer has detached. Keep both the
/// reservation and the directory until the last owner has released them.
final class PreviewScratch: Sendable {
    let folder: URL
    let quota = PreviewQuota()
    private let lease: StorageMaintenance.ExportLease

    #if !MAIN_APP && os(iOS)
    // A share extension can be terminated without deinitializing its writers.
    // The app's startup maintenance cannot reach this private tmp container.
    private static let recover: Void = {
        for name in StorageMaintenance.scratchRoots {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
            StorageMaintenance.trimScratch(in: root, active: MovieFolders.active)
        }
    }()
    #endif

    init(picture: Bool = false) throws {
        #if !MAIN_APP && os(iOS)
        _ = Self.recover
        #endif
        let name = picture ? "TidePictures" : "TideMovies"
        #if MAIN_APP && os(iOS)
        let root = LocalFiles.scratch(name)
        try LocalFiles.prepare(root)
        #else
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        #endif
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        MovieFolders.reserve(directory)
        do {
            lease = try StorageMaintenance.ExportLease(directory)
            folder = directory
        } catch {
            MovieFolders.release(directory)
            throw error
        }
    }

    deinit {
        lease.discard()
        MovieFolders.release(folder)
    }
}
