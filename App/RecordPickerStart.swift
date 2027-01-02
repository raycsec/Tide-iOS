import Foundation

/// A local starting directory is only a *hint* to Apple's browser. Do not
/// enumerate providers, manufacture grants or remember an external URL.
enum RecordPickerStart {
    static let didChoose = "records.systemPicker.hasDeliveredDocument"
    static func initialDirectory(hasDelivered: Bool, ownBackups: URL, accessible: (URL) -> Bool) -> URL? {
        guard !hasDelivered, ownBackups.isFileURL, ownBackups.hasDirectoryPath,
              accessible(ownBackups) else { return nil }
        return ownBackups
    }
}
