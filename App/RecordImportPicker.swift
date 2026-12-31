import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// The provider, not Tide, supplies the document's UTType. Some providers
/// report an ordinary file as public.data (or another data subtype). The
/// extension on the user's selection and the archive itself are checked
/// after selection; a guessed/reported UTI never authenticates a backup.
struct RecordImportPicker: UIViewControllerRepresentable {
    enum Selection { case file, folder }
    var selection: Selection = .file
    var suggestedDirectory: URL?
    var didPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(didPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // A provider may expose the visible filename as public.item, and may
        // vend only a read-only copy. The type filter is not a trust boundary.
        // A folder is always opened in place; never import a copy of a tree.
        let picker: UIDocumentPickerViewController
        switch selection {
        case .file:
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        case .folder:
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        }
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.directoryURL = suggestedDirectory
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private var completion: ((URL?) -> Void)?
        init(_ completion: @escaping (URL?) -> Void) { self.completion = completion }
        private func finish(_ url: URL?) {
            let callback = completion
            completion = nil
            callback?(url)
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls.first)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
    }
}
