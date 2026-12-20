#if DEBUG && targetEnvironment(simulator)
import Combine
import CryptoKit
import Foundation
import UIKit

/// The runner only sends the rest of the JPEG once this app has actually
/// entered the background. The probe holds no extra background assertion.
@MainActor enum BackgroundProbe {
    static func run() async {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-BackgroundProbe"), args.count > i + 2,
              let port = UInt16(args[i + 1]), port > 1023,
              let nonce = UUID(uuidString: args[i + 2])?.uuidString,
              let address = URL(string: "http://127.0.0.1:\(port)/\(nonce).jpg") else { return }
        let folder = URL.documentsDirectory.appendingPathComponent("Background-\(nonce)", isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try await check(folder: folder, address: address)
        } catch {
            let reason = (error as? Problem)?.message ?? "fixture error \((error as NSError).code)"
            try? Data(reason.utf8).write(to: folder.appendingPathComponent("failed"), options: .atomic)
        }
    }

    private static func check(folder: URL, address: URL) async throws {
        let app = UIApplication.shared
        for _ in 0..<80 {
            if app.applicationState == .active { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let center = Transfers.shared
        guard app.applicationState == .active,
              center.session(Space.own).configuration.identifier == Space.own,
              let source = SimulatorProbe.example().images.first?.urls.first, source.isFileURL
        else { throw Problem("No active app, background session or local JPEG") }
        let jpeg = try Data(contentsOf: source)
        try jpeg.write(to: folder.appendingPathComponent("source.jpg"), options: .atomic)
        let entered = folder.appendingPathComponent("background")
        let returned = folder.appendingPathComponent("foreground")
        let completed = folder.appendingPathComponent("completed-in-background")
        let notices = NotificationCenter.default
        let off = notices.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            try? Data().write(to: entered, options: .atomic)
        }
        let on = notices.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            guard FileManager.default.fileExists(atPath: entered.path) else { return }
            try? Data().write(to: returned, options: .atomic)
        }
        defer { notices.removeObserver(off); notices.removeObserver(on) }

        let photo = Resource(kind: .image, urls: [address])
        let post = Post(source: address, site: .web, title: "Background fixture", images: [photo])
        guard let id = center.enqueue([photo], post: post, album: false, retries: 0).first,
              let initial = center.rows.first(where: { $0.id == id }) else { throw Problem("Enqueue failed") }
        let observation = center.$rows.sink { rows in
            if app.applicationState == .background,
               rows.contains(where: { $0.id == id && $0.phase == .finished && $0.generation == initial.generation }) {
                try? Data().write(to: completed, options: .atomic)
            }
        }
        defer {
            observation.cancel()
            if let row = center.rows.first(where: { $0.id == id }), row.active { center.cancel(row) }
            if let row = center.rows.first(where: { $0.id == id }) { center.remove(row) }
        }
        try Data(id.uuidString.utf8).write(to: folder.appendingPathComponent("started"), options: .atomic)
        for _ in 0..<600 {
            guard let row = center.rows.first(where: { $0.id == id }) else { throw Problem("Row disappeared") }
            guard row.phase != .failed, row.phase != .cancelled else { throw Problem("Download failed: "+row.message) }
            guard row.generation == initial.generation else { throw Problem("Transfer restarted") }
            if row.phase == .finished, app.applicationState == .active,
               FileManager.default.fileExists(atPath: returned.path) {
                let disk = try JSONDecoder().decode(Transfer.self, from: Data(contentsOf: row.file("task.json")))
                let file = try Data(contentsOf: disk.resultURL)
                guard disk.id == id, disk.generation == initial.generation, disk.phase == .finished,
                      disk.progress == 1, disk.asset.w == 1080, disk.asset.h == 1440, file == jpeg
                else { throw Problem("Persisted transfer or JPEG mismatch") }
                let digest = SHA256.hash(data: file).map { String(format: "%02x", $0) }.joined()
                try Data(digest.utf8).write(to: folder.appendingPathComponent("verified"), options: .atomic)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Problem("Timed out waiting for the finished row on return")
    }
}
#endif
