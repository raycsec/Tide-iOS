#if DEBUG && targetEnvironment(simulator)
import Foundation
import UIKit

/// Local URLProtocol keeps the transfer pending until its last reader leaves.
/// No network traffic, cookies or source data are used in this fixture.
private final class PhotoFixture: URLProtocol {
    private static let lock = NSLock()
    private static var requests = [String: Int]()
    private static var stops = 0
    static var counts: ([String: Int], Int) { lock.withLock { (requests, stops) } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "preview.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.withLock { Self.requests[url.path, default: 0] += 1 }
        if url.path == "/pending" { return }
        let status = url.path == "/expired" ? 403 : 503
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/plain", "Content-Length": "1"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data([0]))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        if request.url?.path == "/pending" { Self.lock.withLock { Self.stops += 1 } }
    }
}

enum PreviewFetchProbe {
    static func run(local: URL) async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PhotoFixture.self]
        configuration.timeoutIntervalForResource = 8
        let client = URLSession(configuration: configuration)
        defer { client.invalidateAndCancel() }
        let images = ImagePipeline(network: client)
        let pending = URL(string: "https://preview.invalid/pending")!
        guard await images.existingPreview([pending], site: .web) == nil, PhotoFixture.counts.0["/pending"] == nil
        else { throw Problem("A cold activity thumbnail started a duplicate request") }
        let a = Task { await images.load(pending, site: .web, pixels: 640) }
        defer { a.cancel() }
        for _ in 0..<120 {
            if await images.subscriberCount() == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard await images.existingPreview([pending], site: .web, join: false) == nil
        else { throw Problem("An on-disk thumbnail waited for the network") }
        let b = Task { await images.existingPreview([pending], site: .web) }
        defer { b.cancel() }
        for _ in 0..<120 {
            if await images.subscriberCount() == 2, PhotoFixture.counts.0["/pending"] == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard await images.subscriberCount() == 2, PhotoFixture.counts.0["/pending"] == 1
        else { throw Problem("Expected a single shared preview request") }
        b.cancel()
        guard await b.value == nil, await images.subscriberCount() == 1, PhotoFixture.counts.1 == 0
        else { throw Problem("Changing activity focus cancelled the gallery request") }
        a.cancel()
        guard await a.value == nil, await images.subscriberCount() == 0 else { throw Problem("Reader left waiting") }
        for _ in 0..<80 {
            if PhotoFixture.counts.1 > 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard PhotoFixture.counts.1 == 1 else { throw Problem("Orphaned thumbnail request") }
        let bad = URL(string: "https://preview.invalid/expired")!
        let busy = URL(string: "https://preview.invalid/retry")!
        guard let picture = await images.fetch([bad, bad, busy, local], site: .web, full: false),
              let cached = await images.cached(local, pixels: 640), cached === picture,
              let reused = await images.existingPreview([bad, local], site: .web), reused === picture,
              PhotoFixture.counts.0["/expired"] == 1, PhotoFixture.counts.0["/retry"] == 1
        else { throw Problem("Mirror or cache lookup failed") }
        await images.purge()
        guard await images.cached(local, pixels: 640) == nil else { throw Problem("Purge left a stale image") }
        return "PASS: scrolling joins preview readers, cancels the last reader and tries a mirror before retrying"
    }
}
#endif
