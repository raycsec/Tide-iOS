import SwiftUI
import UIKit
import CryptoKit

#if targetEnvironment(simulator)
// Simulator-only publisher. The seed is not visible to Files. Exporting it
// as a directory via Apple's standard Save picker creates a normal folder
// in the chosen provider; the recipient never receives a URL from this app.
@main struct TideImportSourceApp: App {
    var body: some Scene { WindowGroup { Publisher() } }
}

private struct Publisher: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> SourceController { SourceController() }
    func updateUIViewController(_ controller: SourceController, context: Context) {}
}

@MainActor private final class SourceController: UIViewController, UIDocumentPickerDelegate {
    private let fm = FileManager.default
    private let status = UILabel()
    private let publish = UIButton(type: .system)
    private let shelf = "Tide QA Backups"
    private let stems = ["TideExternalCopy", "TideExternalOriginal", "TideExternalHandoff"]
    private var support: URL { fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }
    private var receipt: URL { support.appendingPathComponent("qa-publication.json") }
    private var expected: String?
    private func hash(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        publish.setTitle("Save fixture to Files", for: .normal)
        publish.accessibilityIdentifier = "qa.export"
        publish.addTarget(self, action: #selector(SourceController.publishTestFixtureToFiles), for: .touchUpInside)
        status.numberOfLines = 0
        status.isAccessibilityElement = true
        status.accessibilityIdentifier = "qa.status"
        status.text = fm.fileExists(atPath: receipt.path) ? "Published" : "Ready"
        // Keep the disposable publisher's Files container visibly registered;
        // never store the external test payloads in its shared Documents.
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? Data("Synthetic test publisher. Actual backups are exported separately.".utf8)
            .write(to: docs.appendingPathComponent("Publisher.txt"), options: .withoutOverwriting)
        let stack = UIStackView(arrangedSubviews: [publish, status])
        stack.axis = .vertical; stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                     stack.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor)])
    }
    @objc private func publishTestFixtureToFiles() {
        guard !fm.fileExists(atPath: receipt.path) else { return }
        do {
            let seed = try Data(contentsOf: support.appendingPathComponent("qa-seed.bin"))
            guard !seed.isEmpty && seed.count < 1024*1024 else { throw CocoaError(.fileReadCorruptFile) }
            expected = hash(seed)
            let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let folder = scratch.appendingPathComponent(shelf, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for stem in stems {
                let f = folder.appendingPathComponent(stem + ".tidebackup")
                try seed.write(to: f, options: .withoutOverwriting)
                try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path)
            }
            let picker = UIDocumentPickerViewController(forExporting: [folder], asCopy: true)
            picker.delegate = self
            status.text = "Awaiting Files save"
            present(picker, animated: true)
        } catch { status.text = "Prepare failed: " + String((error as NSError).code) }
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { status.text = "Cancelled" }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard urls.count == 1, let dest = urls.first, dest.isFileURL,
              dest.lastPathComponent == shelf, let expected else {
            status.text = "Wrong export destination"; return
        }
        let scope = dest.startAccessingSecurityScopedResource()
        defer { if scope { dest.stopAccessingSecurityScopedResource() } }
        do {
            let canon = dest.resolvingSymlinksInPath().standardizedFileURL.path
            let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().standardizedFileURL.path
            guard !canon.hasPrefix(home + "/") else { status.text = "Not external"; return }
            // The exported directory was just created by this app. Only the
            // test driver receives its receipt for independent BEFORE/AFTER
            // byte checks. Do not send the URL to Tide or to the test runner.
            let body = try JSONSerialization.data(withJSONObject: [
                "destination": dest.path, "folder": shelf, "sha256": expected, "count": stems.count
            ])
            try body.write(to: receipt, options: .withoutOverwriting)
            status.text = "Published"
        } catch { status.text = "Receipt failed: " + String((error as NSError).code) }
    }
}
#endif
