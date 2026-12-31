import Foundation

enum RecordFiles {
    typealias Failure = RecordArchive.Failure
    private static let file = LocalFiles.backups.appendingPathComponent("拾流记录.tidebackup")

    // A file provider may vend a different URL during coordinated reading.
    // Retain an immutable verified copy for the preview and the subsequent
    // merge, so replacement in Files cannot change what the user approved.
    final class Selection: Sendable {
        private let url: URL
        #if os(iOS)
        private let scoped: Bool
        #endif

        init(_ url: URL) throws {
            guard RecordImportReader.accepts(url) else { throw RecordImportReader.Failure.wrongType }
            self.url = url
            #if os(iOS)
            scoped = url.startAccessingSecurityScopedResource()
            // A local Documents URL or an imported copy may not require scope.
            // In either case actual coordinated access must still succeed.
            if scoped { RecordImportTrace.mark("scope-acquired") }
            else { RecordImportTrace.mark("scope-not-issued") }
            #endif
        }
        deinit {
            #if os(iOS)
            if scoped { url.stopAccessingSecurityScopedResource() }
            #endif
        }
        func verified() throws -> RecordArchive.Verified {
            defer { withExtendedLifetime(self) {} }
            #if os(iOS)
            var coordinationError: NSError?
            var result: Result<RecordArchive.Verified, Error>?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: .withoutChanges,
                                                            error: &coordinationError) { source in
                RecordImportTrace.mark("provider-accessor")
                result = Result { try RecordArchive.Verified(RecordImportReader.bytes(at: source, limit: RecordArchive.limit)) }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw Failure.invalid }
            return try result.get()
            #else
            return try RecordArchive.Verified(RecordImportReader.bytes(at: url, limit: RecordArchive.limit))
            #endif
        }
    }

    static func load(_ url: URL) throws -> RecordArchive.Verified {
        try Selection(url).verified()
    }

    // The Files view may refuse to select an item in Tide's own Documents.
    // Open only the selected immediate child through a pinned directory; the
    // same archive verifier and immutable preview remain mandatory.
    static func loadLocal(_ row: RecordBackupShelf.Row) throws -> RecordArchive.Verified {
        guard LocalFiles.accessible(LocalFiles.backups) else { throw RecordBackupShelf.Failure.unavailable }
        // No picker, NSFileProvider, or security-scoped handle is needed for
        // our own container. A rename cannot redirect the pinned descriptor.
        let data = try RecordBackupShelf.localBytes(named: row.name, in: LocalFiles.backups,
                                                   limit: RecordArchive.limit)
        return try RecordArchive.Verified(data)
    }

    private static func read(_ url: URL) throws -> RecordArchive.Verified {
        guard let stamp = StorageMaintenance.Stamp(url), stamp.bytes > 0 else { throw Failure.invalid }
        guard stamp.bytes <= RecordArchive.limit else { throw Failure.tooLarge }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        bytes.reserveCapacity(Int(stamp.bytes))
        while bytes.count < stamp.bytes {
            try Task.checkCancellation()
            let size = min(Int(stamp.bytes) - bytes.count, 256 * 1024)
            guard let part = try handle.read(upToCount: size), !part.isEmpty else { throw Failure.invalid }
            bytes.append(part)
        }
        guard StorageMaintenance.Stamp(url) == stamp else { throw Failure.invalid }
        return try RecordArchive.Verified(bytes)
    }

    // One explicit export slot. A failed write keeps the last good backup.
    // Never replace an unrelated file, folder, link or corrupted archive.
    static func save(_ bytes: Data) throws -> URL {
        guard !bytes.isEmpty, bytes.count <= RecordArchive.limit else { throw Failure.tooLarge }
        try LocalFiles.prepare(LocalFiles.backups)
        #if os(iOS)
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: file, options: .forReplacing,
                                                        error: &coordinationError) { target in
            result = Result { try write(bytes, to: target) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw Failure.occupied }
        try result.get()
        #else
        try write(bytes, to: file)
        #endif
        return file
    }

    private static func write(_ bytes: Data, to target: URL) throws {
        guard target.standardizedFileURL.resolvingSymlinksInPath() == file.standardizedFileURL.resolvingSymlinksInPath(),
              LocalFiles.accessible(LocalFiles.backups) else { throw Failure.occupied }
        guard DownloadBudget.permitsWrite(Int64(bytes.count), at: LocalFiles.backups) else { throw Failure.space }
        var options: Data.WritingOptions
        if let before = StorageMaintenance.Stamp(target) {
            guard (try? read(target)) != nil, before == StorageMaintenance.Stamp(target) else { throw Failure.occupied }
            options = .atomic
        } else {
            guard !FileManager.default.fileExists(atPath: target.path) else { throw Failure.occupied }
            options = .withoutOverwriting
        }
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try Task.checkCancellation()
        try bytes.write(to: target, options: options)
    }
}
