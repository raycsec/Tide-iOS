import SwiftUI
import UIKit
import Combine
import UniformTypeIdentifiers
import OSLog

enum RecordImportTrace {
    private static let log = Logger(subsystem: "app.raysec.tide", category: "RecordImport")
    // Only source-defined stage names and bounded numeric error codes. Never
    // record file paths, provider identities or contents of backup records.
    static func mark(_ stage: StaticString, code: Int = 0) {
        let name = String(describing: stage)
        log.notice("stage=\(name, privacy: .public) code=\(code, privacy: .public)")
    }
}

// The anchor stays in the backup screen throughout the system presentation.
// Its owning StateObject, rather than a transient SwiftUI sheet coordinator,
// is the document picker's delegate. A presentation change carries no payload.
@MainActor final class RecordFilePickerPresenter: NSObject, ObservableObject, UIDocumentPickerDelegate {
    enum Event { case picked(RecordFiles.Selection), failed(Error), cancelled }
    enum Failure: Error { case unavailable, noSelection }
    typealias Completion = @MainActor (Event) -> Void
    private var completion: Completion?
    fileprivate weak var anchor: UIViewController?
    private var active: UIDocumentPickerViewController?
    private var once = RecordPickerOnce<ObjectIdentifier>()

    func show(in directory: URL?, asCopy: Bool, onResult: @escaping Completion) {
        guard let host = anchor, host.viewIfLoaded?.window != nil else {
            onResult(.failed(Failure.unavailable))
            return
        }
        if let active {
            // A new, explicit tap after an interactive dismissal may supersede
            // an old request which the provider ended without any callback.
            guard active.presentingViewController == nil && !active.isBeingPresented else { return }
            once.clear()
            self.active = nil
            completion = nil
            RecordImportTrace.mark("retired-without-selection")
        }
        var ancestor: UIViewController? = host
        while let parent = ancestor {
            guard parent.presentedViewController == nil, !parent.isBeingDismissed else {
                onResult(.failed(Failure.unavailable))
                return
            }
            ancestor = parent.parent
        }
        // public.item covers concrete, generic and provider-inferred types.
        // The source suffix and the verified envelope, not this UI filter,
        // decide whether a chosen item can ever reach the preview.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: asCopy)
        picker.modalPresentationStyle = .formSheet
        picker.directoryURL = directory
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        guard once.begin(ObjectIdentifier(picker)) else { return }
        active = picker
        completion = onResult
        if asCopy { RecordImportTrace.mark("present-copy") }
        else { RecordImportTrace.mark("present-original") }
        host.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let deliver = take(controller) else { return }
        RecordImportTrace.mark("did-pick", code: urls.count)
        guard urls.count == 1, let url = urls.first else {
            deliver(.failed(Failure.noSelection))
            return
        }
        do {
            // Acquire the URL lease synchronously, while the provider grant
            // is delivered. Only the coordinated read/verification runs off-main.
            let file = try RecordFiles.Selection(url)
            deliver(.picked(file))
        } catch { deliver(.failed(error)) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard let deliver = take(controller) else { return }
        RecordImportTrace.mark("picker-cancelled")
        deliver(.cancelled)
    }

    private func take(_ controller: UIDocumentPickerViewController) -> Completion? {
        guard once.consume(ObjectIdentifier(controller)) else { return nil }
        let deliver = completion
        active = nil
        completion = nil
        return deliver
    }

    fileprivate func detach(_ host: UIViewController) {
        guard anchor === host else { return }
        once.clear()
        active?.delegate = nil
        active = nil
        anchor = nil
        completion = nil
    }
}

struct RecordFilePickerAnchor: UIViewControllerRepresentable {
    let presenter: RecordFilePickerPresenter
    final class Host: UIViewController {
        weak var owner: RecordFilePickerPresenter?
        override func loadView() {
            let anchor = UIView()
            anchor.backgroundColor = .clear
            anchor.isUserInteractionEnabled = false
            view = anchor
        }
    }
    func makeUIViewController(context: Context) -> Host {
        let host = Host()
        host.owner = presenter
        presenter.anchor = host
        return host
    }
    func updateUIViewController(_ host: Host, context: Context) {}
    static func dismantleUIViewController(_ host: Host, coordinator: Void) {
        host.owner?.detach(host)
    }
}
