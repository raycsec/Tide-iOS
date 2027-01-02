import Foundation

/// Hold the directory grant continuously from UIKit delivery until the inline browser,
/// coordinated enumeration and selected-child read have all released it.
/// No bookmark is saved and no sibling contents are read.
final class RecordImportFolder: Sendable {
    let url: URL
    private let scoped: Bool
    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
        if scoped { RecordImportTrace.mark("folder-scope-acquired") }
        else { RecordImportTrace.mark("folder-scope-not-issued") }
    }
    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }

    func rows() throws -> [RecordBackupShelf.Row] {
        defer { withExtendedLifetime(self) {} }
        var error: NSError?
        var result: Result<[RecordBackupShelf.Row], Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: .withoutChanges,
                                                         error: &error) { coordinated in
            result = Result { try RecordBackupShelf.rows(in: coordinated) }
        }
        if let error { throw error }
        guard let result else { throw RecordBackupShelf.Failure.unavailable }
        return try result.get()
    }

    func verified(_ row: RecordBackupShelf.Row) throws -> RecordArchive.Verified {
        defer { withExtendedLifetime(self) {} }
        // Source rows contain only regular, direct children of the folder.
        // Re-use the normal coordinated, bounded, no-follow archive reader.
        return try RecordFiles.load(url.appendingPathComponent(row.name, isDirectory: false))
    }
}
