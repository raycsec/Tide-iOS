import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// The provider, not Tide, supplies the document's UTType. Some providers
/// report an ordinary file as public.data (or another data subtype). The
/// extension on the user's selection and the archive itself are checked
/// after selection; a guessed/reported UTI never authenticates a backup.
struct RecordImportPicker: UIViewControllerRepresentable {
    var suggestedDirectory: URL?
    var didPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(didPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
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
