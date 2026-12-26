#if DEBUG && targetEnvironment(simulator)
import UIKit
import Photos
import AVFoundation

/// No remote locator in this test can supply an image. The still's local
/// download has already been removed by SimulatorProbe.
@MainActor enum AlbumPreviewProbe {
    // No poster, no history thumbnail and no remote request. The only
    // possible image is a frame from the first, already downloaded track.
    private static func activeMovie(_ movie: Transfer) async throws {
        var row = movie
        row.id = UUID()
        row.asset.id = UUID()
        row.asset.preview = nil
        row.asset.audio = movie.asset.urls
        row.phase = .running
        row.isSecond = true
        let files = FileManager.default
        try files.createDirectory(at: row.folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: row.folder) }
        try files.copyItem(at: movie.primary, to: row.primary)
        guard let bytes = await ActivityArtwork.read(row.asset, site: row.site, local: row),
              bytes.count <= TransferAttributes.ContentState.thumbnailLimit,
              let frame = UIImage(data: bytes)?.cgImage, frame.width == frame.height,
              (32...96).contains(frame.width), !files.fileExists(atPath: row.resultURL.path)
        else { throw Problem("Missing live thumbnail while the audio track is downloading") }
    }

    static func run(still: Transfer, live: Transfer, movie: Transfer) async throws -> String {
        let clock = ContinuousClock()
        let start = clock.now
        guard !FileManager.default.fileExists(atPath: still.primary.path) else { throw Problem("Still must be album-only") }
        let parsed = PreviewSource(still.asset, site: still.site, source: still.source)
        let first = await parsed.localFrame(pixels: 640)
        let firstTime = start.duration(to: clock.now)
        guard first?.origin == .photos, first?.image.cgImage != nil else { throw Problem("Album-only grid failed") }
        let visibleInfo = await parsed.displayInfo()
        guard visibleInfo.format == "JPEG" else { throw Problem("Missing saved image format") }
        var receivedThumb = false
        let full = await parsed.picture(full: true) { _ in receivedThumb = true }
        guard receivedThumb else { throw Problem("Grid bitmap was not reused by the viewer") }
        guard full?.origin == .photos, let cg = full?.image.cgImage, cg.width >= 600, cg.height >= 440
        else { throw Problem("Album-only viewer failed") }
        var direct = still
        direct.saved = true
        guard await RecordCoverStore.shared.image(for: direct) != nil else { throw Problem("Album-only history cover failed") }
        let request = PreviewSource(live)
        guard let asset = await request.match().asset,
              await AlbumPreview.live(asset, pixels: 700) != nil,
              await request.livePhoto(full: true) != nil else { throw Problem("Missing native album Live Photo") }

        let localMovie = PreviewSource(movie)
        guard let poster = await localMovie.localFrame(pixels: 280), poster.origin == .downloads
        else { throw Problem("Local movie fallback failed") }
        try await activeMovie(movie)
        try await Library.add(movie)
        guard let video = await localMovie.match().asset, video.mediaType == .video,
              let player = await AlbumPreview.video(video),
              !(try await player.asset.loadTracks(withMediaType: .video)).isEmpty
        else { throw Problem("Missing Photos video track") }
        let playback = PreviewPlayer()
        playback.player.isMuted = true
        // Start from a parsed resource without an already resolved file.
        // A successful Photos lookup must not ask for the queue snapshot.
        Transfers.shared.previewSnapshot=nil
        playback.play(PreviewSource(movie.asset,site:movie.site,source:movie.source))
        defer { playback.stop() }
        for _ in 0..<80 {
            if playback.player.currentTime().seconds > 0.05 || !playback.issue.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard playback.issue.isEmpty, playback.player.currentTime().seconds > 0.05 else { throw Problem("Album playback failed") }

        guard Transfers.shared.previewSnapshot==nil else { throw Problem("Queue index read before Photos playback") }
        let wrongPost = PreviewSource(still.asset, site: still.site, source: URL(string: "https://example.org/other")!)
        var unrelated = still.asset
        unrelated.key = "different-key"
        let wrongKey = PreviewSource(unrelated, site: still.site, source: still.source)
        guard await wrongPost.localFrame(pixels: 640) == nil, await wrongKey.localFrame(pixels: 640) == nil else {
            throw Problem("Unrelated source matched a Photos asset")
        }
        var original = still.asset
        original.codec = "JPEG"
        original.w = 640
        original.h = 480
        var png = original
        png.codec = "PNG"
        guard let a = AlbumDuplicates.identity(original, site: still.site, source: still.source),
              let b = AlbumDuplicates.identity(png, site: still.site, source: still.source),
              !a.matches(b) else { throw Problem("Wrong image rendition selected") }
        let cancelled = Task { () -> PreviewSource.Frame? in
            do { try await Task.sleep(for: .seconds(1)) } catch {}
            return await parsed.localFrame(pixels: 640)
        }
        cancelled.cancel()
        guard await cancelled.value == nil else { throw Problem("Cancelled cell received an image") }
        AlbumPreview.purge()
        await PreviewIndex.shared.purge()
        await ImagePipeline.shared.purge()
        ActivityArtwork.purge()
        guard let cover = await ActivityArtwork.original(still,parsed:still.asset),
              cover.count <= TransferAttributes.ContentState.thumbnailLimit,
              let restored = UIImage(data:cover)?.cgImage, restored.width == restored.height,
              restored.width <= 96, restored.width >= 32 else {throw Problem("Activity cover from Photos")}
        // Keep the existing twelve-way cold Photos read a genuine cold test.
        AlbumPreview.purge()
        await PreviewIndex.shared.purge()
        var count = 0
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<12 {
                group.addTask { await parsed.localFrame(pixels: 320)?.origin == .photos }
            }
            for await success in group { if success { count += 1 } }
        }
        guard count == 12 else { throw Problem("Concurrent Photos reads \(count)/12") }
        return """
        PASS: Live Activity cover restored from Photos without a local file, \(restored.width) px
        PASS: Live Activity uses a local video frame while its audio track is downloading
        PASS: album-only still, grid, history cover and viewer \(cg.width)x\(cg.height), first image \(firstTime)
        PASS: native Photos Live Photo and movie playback, local video poster fallback
        PASS: album video started without indexing the download queue
        PASS: different posts, keys, formats and cancelled cells isolated, 12/12 concurrent reads after purge
        """
    }
}
#endif
