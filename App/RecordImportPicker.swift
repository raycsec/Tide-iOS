import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Hold the directory grant continuously from UIKit delivery until the sheet,
/// coordinated enumeration and selected-child read have all released it.
/// No bookmark is saved and no sibling contents are read.
final class RecordImportFolder: Sendable {
    let url: URL
    private let scoped: Bool
    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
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

/// Folder selection only; individual documents are never selectable here.
struct RecordImportFolderPicker: UIViewControllerRepresentable {
    var didPick: (RecordImportFolder?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(didPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var completion: ((RecordImportFolder?) -> Void)?
        init(_ completion: @escaping (RecordImportFolder?) -> Void) { self.completion = completion }
        private func finish(_ folder: RecordImportFolder?) {
            let callback = completion
            completion = nil
            callback?(folder)
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls.first.map(RecordImportFolder.init))
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
    }
}
