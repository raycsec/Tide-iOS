#if os(iOS)
import Foundation
import UserNotifications

/// Keep a private copy alive only until UNUserNotificationCenter has consumed
/// the request. Never hand it the download or a shared thumbnail cache file.
final class DownloadAttachment: @unchecked Sendable {
    private let url: URL
    let value: UNNotificationAttachment
    let jpeg: Data

    static var enabled: Bool { Space.defaults.object(forKey: "activity.cover") as? Bool != false }

    static func permitted(_ settings: UNNotificationSettings) -> Bool {
        guard enabled else { return false }
        switch settings.showPreviewsSetting {
        case .always, .whenAuthenticated: return true
        case .never: return false
        @unknown default: return false
        }
    }

    private static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("Tide-Result-Previews", isDirectory: true)
    private static let cleanup = DispatchQueue(label: "app.raysec.tide.result.cleanup", qos: .utility)

    // A process-private tmp directory never contains another target's files.
    // Lazy initialization runs once and before any producer writes its first
    // image. Only leftovers from a terminated process can be present then.
    private static let reap: Void = {
        guard StorageMaintenance.directory(folder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasSuffix(".jpg") && UUID(uuidString: String(name.dropLast(4))) != nil {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }()

    static func cleanAfterInterruption() {
        cleanup.async { _ = reap }
    }

    private init(jpeg: Data) throws {
        _ = Self.reap
        try StorageMaintenance.ensureDirectory(Self.folder)
        let file = Self.folder.appendingPathComponent(UUID().uuidString + ".jpg")
        try jpeg.write(to: file, options: [.atomic, .completeFileProtection])
        do {
            value = try UNNotificationAttachment(identifier: "preview", url: file,
                                                options: [UNNotificationAttachmentOptionsThumbnailHiddenKey: false])
            url = file
            self.jpeg = jpeg
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    deinit {
        let file = url
        Self.cleanup.async { try? FileManager.default.removeItem(at: file) }
    }

    // A cancelled native decoder may still be unwinding. Keep the bound until
    // it really exits, and never delay a new result behind an older decoder.
    private static let slots = DispatchSemaphore(value: 2)

    static func prepare(for row: Transfer) async -> DownloadAttachment? {
        guard !Task.isCancelled, enabled, slots.wait(timeout: .now()) == .success else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        let (stream, sink) = AsyncStream<DownloadAttachment>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let producer = Task.detached(priority: .utility) {
            defer { slots.signal(); sink.finish() }
            guard !Task.isCancelled, enabled, let jpeg = await NotificationArtwork.jpeg(for: row),
                  !Task.isCancelled, enabled, ContinuousClock.now < deadline,
                  (4...NotificationArtwork.byteLimit).contains(jpeg.count), jpeg.starts(with: [0xff, 0xd8]),
                  jpeg.suffix(2).elementsEqual([0xff, 0xd9]),
                  let image = try? DownloadAttachment(jpeg: jpeg),
                  !Task.isCancelled, ContinuousClock.now < deadline else { return }
            sink.yield(image)
        }
        let timer = Task.detached(priority: .utility) {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            sink.finish()
        }
        // Unlike a task group, ending the stream returns promptly even when
        // ImageIO has not yet returned from a synchronous decode.
        defer { producer.cancel(); timer.cancel(); sink.finish() }
        return await withTaskCancellationHandler {
            for await image in stream {
                return !Task.isCancelled && enabled && ContinuousClock.now < deadline ? image : nil
            }
            return nil
        } onCancel: {
            producer.cancel()
            sink.finish()
        }
    }
}
#endif
