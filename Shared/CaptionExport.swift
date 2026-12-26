import Foundation

/// A selection frozen at the tap, even if more links resolve while Files is
/// visible. The sole destination belongs to the user. There is no staging URL.
struct CaptionExport: Sendable {
    let filename: String
    private let entries: [String]
    var count: Int { entries.count }

    init?(title: String, caption: String) {
        self.init(title: title, captions: CollectionOfOne(caption))
    }

    static func hasText(_ value: String) -> Bool {
        value.unicodeScalars.contains {
            !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint &&
            $0.properties.generalCategory != .control
        }
    }

    init?<S: Sequence>(title: String, captions: S) where S.Element == String {
        let values = captions.filter(Self.hasText)
        guard !values.isEmpty else { return nil }
        entries = values
        filename = Self.stem(title) + ".txt"
    }

    // Encoded on demand by the system export callback, never by a view refresh.
    var data: Data {
        if entries.count == 1 { return Data(entries[0].utf8) }
        var bytes = Data()
        bytes.reserveCapacity(entries.reduce(0) { $0 + $1.utf8.count } + (entries.count - 1) * 2)
        for entry in entries {
            if !bytes.isEmpty { bytes.append(contentsOf: "\n\n".utf8) }
            bytes.append(contentsOf: entry.utf8)
        }
        return bytes
    }

    private static let unsafe = CharacterSet(charactersIn: "/\\:*?\"<>|\u{2044}\u{2215}")
        .union(.controlCharacters).union(.whitespacesAndNewlines)
    private static let trim = CharacterSet(charactersIn: ". ")
    private static let reserved = Set(["CON","PRN","AUX","NUL","CONIN$","CONOUT$"])
        .union((1...9).flatMap { ["COM\($0)", "LPT\($0)"] })

    private static func stem(_ title: String) -> String {
        // Bound work before normalization, then bound the final name by UTF-8
        // bytes. Leave room for an extension and any provider collision suffix.
        let source = String(title.unicodeScalars.prefix(256)).precomposedStringWithCompatibilityMapping
        guard !source.contains("://") else { return "Tide" }
        var value = ""
        for character in source {
            if character.unicodeScalars.contains(where: { unsafe.contains($0) && $0 != "\u{200D}" }) {
                if !value.isEmpty && value.last != " " { value.append(" ") }
                continue
            }
            guard value.utf8.count + character.utf8.count <= 160 else { break }
            value.append(character)
        }
        value = value.trimmingCharacters(in: trim)
        while value.lowercased().hasSuffix(".txt") {
            value = String(value.dropLast(4)).trimmingCharacters(in: trim)
        }
        let first = value.prefix(while: { $0 != "." }).trimmingCharacters(in: trim).uppercased()
        return !hasText(value) || reserved.contains(first) ? "Tide" : value
    }
}

#if os(iOS)
import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

extension CaptionExport: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { (item: CaptionExport) in item.data }
    }
}

extension View {
    /// A single optional snapshot owns the sheet and is released on dismissal,
    /// including cancellation. Never retain the destination URL or its contents.
    func captionExporter(_ item: Binding<CaptionExport?>, message: Binding<String>) -> some View {
        fileExporter(isPresented: Binding(
            get: { item.wrappedValue != nil },
            set: { if !$0 { item.wrappedValue = nil } }
        ), item: item.wrappedValue, contentTypes: [.plainText],
           defaultFilename: item.wrappedValue?.filename) { result in
            switch result {
            case .success: message.wrappedValue = tr("文案已保存")
            case .failure: message.wrappedValue = tr("无法保存文案，请重试。")
            }
        }
    }
}
#endif
