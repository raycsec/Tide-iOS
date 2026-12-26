import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// No network, credentials, large fixtures or device-specific SDKs required.
/// swiftc -swift-version 5 -parse-as-library Shared/StorageMaintenance.swift Shared/PreviewLimits.swift Tests/PreviewLimitsTest.swift -o check-preview
private final class PreviewFixture: URLProtocol {
    private static let lock = NSLock()
    private static var pending = 0
    static var started: Int { lock.withLock { pending } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "preview.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        guard request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        var headers = ["Content-Type": "image/jpeg"]
        switch url.path {
        case "/oversized": headers["Content-Length"] = "2147483647"
        case "/lie": headers["Content-Length"] = "3"
        case "/truncated": headers["Content-Length"] = "6"
        case "/json": headers["Content-Type"] = "application/json"
        case "/range":
            headers["Content-Length"] = "5"
            headers["Content-Range"] = "bytes 10-14/50"
        default: break
        }
        let response = HTTPURLResponse(url: url, statusCode: url.path == "/range" ? 206 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/pending" {
            client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 65536))
            Self.lock.withLock { Self.pending += 1 }
            return
        }
        if url.path == "/unbounded" {
            // No advertised length. The second block crosses the hard limit.
            client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 65536))
            client?.urlProtocol(self, didLoad: Data(repeating: 2, count: 65536))
        } else if url.path != "/oversized" {
            client?.urlProtocol(self, didLoad: Data([1, 2]))
            client?.urlProtocol(self, didLoad: Data([3, 4, 5]))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main enum PreviewLimitsTest {
    static func main() async throws {
        typealias Limits = PreviewLimits
        func response(_ headers: [String:String] = [:], status:Int = 200) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string:"https://preview.invalid")!,statusCode:status,
                            httpVersion:"HTTP/1.1",headerFields:headers)!
        }
        func rejects(_ work: () throws -> Void) {
            do { try work(); fatalError("expected rejection") } catch {}
        }
        var streaming = Limits.Body(limit: 17)
        try streaming.start(response())
        try streaming.consume(16)
        rejects { try streaming.consume(Int.max) }
        try streaming.consume(1)
        rejects { try streaming.consume(1) }
        rejects { try streaming.start(response()) }
        let accepted = try streaming.finish()
        precondition(accepted == 17)
        for headers in [
            ["Content-Length":"999999999999999999999999"], ["Content-Length":"-1"],
            ["Content-Length":"0"], ["Content-Length":"17,17"], ["Content-Encoding":"gzip"],
            ["Content-Range":"bytes 0-7/80"], ["Content-Type":"multipart/x-mixed-replace"]
        ] {
            var body = Limits.Body(limit: 17)
            rejects { try body.start(response(headers)) }
        }
        var partial = Limits.Body(limit: 8)
        try partial.start(response(status: 206), rangeBytes: 8)
        try partial.consume(7)
        rejects { _ = try partial.finish() }
        precondition(!Limits.validCanvas(width:Int.max,height:Int.max))
        precondition(!Limits.validCanvas(width:0,height:0))
        precondition(Limits.validCanvas(width:15360,height:8640))
        precondition(!PreviewQuota.permits(available: 96 * 1048576, needed: 1))
        precondition(!PreviewQuota.permits(available: Int64.max, needed: Int.max))
        precondition(PreviewQuota.permits(available: 97 * 1048576, needed: 1048576))
        print("PASS: preview lengths, malformed ranges, integer overflow, pixel and low-space guards")

        var attempts = Limits.PictureAttempts()
        let mirrors = (0..<256).map { URL(string: "https://preview.invalid/image-\($0)")! }
        let initial = mirrors.filter { attempts.allow($0) }
        let retried = mirrors.filter { attempts.allow($0) }
        precondition(initial.count == 6 && retried.count == 4 && attempts.remaining == 0)
        precondition(!attempts.allow(mirrors[0]) && attempts.allow(FileManager.default.temporaryDirectory))
        print("PASS: 256 mirrors limited to six remote URLs and ten attempts, local fallback available")

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PreviewFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let area = try PreviewScratch(picture:true)
        defer { withExtendedLifetime(area) {} }
        precondition(MovieFolders.active(area.folder) && StorageMaintenance.ExportLease.active(area.folder))
        func dataFiles() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: area.folder.path).filter { $0 != ".lease" }
        }
        let destination = area.folder.appendingPathComponent("finished")
        func request(_ name:String) -> URLRequest {
            URLRequest(url:URL(string:"https://preview.invalid/" + name)!)
        }
        for name in ["oversized", "lie", "truncated", "json", "unbounded", "range"] {
            do {
                try await Limits.fetch(request(name),session:session,to:destination,limit:100000,quota:area.quota)
                fatalError("unsafe preview accepted: \(name)")
            } catch {}
            let files = try dataFiles()
            precondition(files.isEmpty, "preview debris \(files)")
        }
        let count = try await Limits.fetch(request("range"),session:session,to:destination,limit:5,quota:area.quota) { http in
            guard http.value(forHTTPHeaderField:"Content-Range") == "bytes 10-14/50" else { throw Limits.Issue.invalid }
            return 5
        }
        do {
            try await Limits.fetch(request("ok"),session:session,to:destination,limit:5,quota:area.quota)
            fatalError("overwrote a published file")
        } catch {}
        let actual = try Data(contentsOf: destination)
        precondition(count == 5 && actual == Data([1, 2, 3, 4, 5]))
        print("PASS: real URLSession rejects excess, truncated, spoofed and unknown-size floods, keeps complete ranges")
        try FileManager.default.removeItem(at: destination)

        let pool = Limits.session(seconds: 12, configuration: config)
        defer { pool.invalidateAndCancel() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in 0..<32 {
                let valid = id.isMultiple(of: 2)
                let file = area.folder.appendingPathComponent("item-\(id)")
                let input = request(valid ? "ok" : "lie")
                group.addTask {
                    do {
                        let bytes = try await Limits.fetch(input, session: pool, to: file, limit: 5, quota: area.quota)
                        let value = try Data(contentsOf: file)
                        precondition(valid && bytes == 5 && value == Data([1, 2, 3, 4, 5]))
                        try FileManager.default.removeItem(at: file)
                    } catch {
                        if valid { throw error }
                        precondition(!FileManager.default.fileExists(atPath: file.path))
                    }
                }
            }
            try await group.waitForAll()
        }
        let leftover = try dataFiles()
        precondition(leftover.isEmpty)
        print("PASS: shared session keeps 32 interleaved valid and malformed responses isolated")

        let pending = request("pending")
        let job = Task { try await Limits.fetch(pending,session:session,to:destination,limit:100000,quota:area.quota) }
        for _ in 0..<200 {
            if PreviewFixture.started > 0 {break}
            try await Task.sleep(for:.milliseconds(5))
        }
        precondition(PreviewFixture.started == 1)
        job.cancel()
        do { _ = try await job.value; fatalError("cancelled write succeeded") } catch {}
        let files = try dataFiles()
        precondition(files.isEmpty)
        let other = PreviewQuota()
        rejects { try other.charge(Limits.process, at:destination) }
        var movie: PreviewScratch? = try PreviewScratch()
        let path = movie!.folder
        precondition(MovieFolders.active(path) && StorageMaintenance.ExportLease.active(path))
        movie = nil
        precondition(!MovieFolders.active(path) && !StorageMaintenance.ExportLease.active(path))
        precondition(!FileManager.default.fileExists(atPath:path.path))
        print("PASS: cancellation, shared process budget, active directory lifetime and partial-file cleanup")
    }
}
