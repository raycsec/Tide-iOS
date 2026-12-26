import Foundation

/// A selection frozen at the tap, even if more links resolve while Files is
/// visible. The sole destination belongs to the user. There is no staging URL.
struct CaptionExport: Sendable {
    let filename: String
    let text: String
    let count: Int

    #if MAIN_APP || !canImport(UIKit)
    static let maximumMiB = 8
    #else
    static let maximumMiB = 2
    #endif
    static let maximumBytes = maximumMiB * 1024 * 1024
    struct TooLarge: LocalizedError {
        var errorDescription: String? {
            #if os(iOS)
            return fmt("文案超过 %ld MiB，请减少所选条目后重试。", CaptionExport.maximumMiB)
            #else
            return String(format: "文案超过 %ld MiB，请减少所选条目后重试。", CaptionExport.maximumMiB)
            #endif
        }
    }

    private init(title: String, text: String, count: Int) {
        filename = Self.stem(title) + ".txt"
        self.text = text
        self.count = count
    }

    init?(title: String, caption: String) {
        self.init(title: title, captions: CollectionOfOne(caption))
    }

    init?<S: Sequence>(title: String, captions: S) where S.Element == String {
        guard let item = try? Self.checked(title: title, captions: captions) else { return nil }
        self = item
    }

    static func hasText(_ value: String) -> Bool {
        value.unicodeScalars.contains {
            !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint &&
            $0.properties.generalCategory != .control
        }
    }

    private static func unsafeControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 9, 10, 13: return false
        case 0...31, 127...159, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }

    /// Preserve the original UTF-8 (including line endings and emoji) on
    /// ordinary pages. Never split a scalar or copy hidden terminal controls.
    private static func cleaned(_ input: String) -> String {
        guard input.unicodeScalars.contains(where: unsafeControl) else { return input }
        var output = ""
        output.reserveCapacity(input.utf8.count)
        for scalar in input.unicodeScalars where !unsafeControl(scalar) {
            output.unicodeScalars.append(scalar)
        }
        return output
    }

    /// Build the entire snapshot before publishing to Files or the clipboard.
    /// Measure UTF-8 bytes including separators and stop at the first overflow.
    static func checked<S: Sequence>(title: String, captions: S) throws -> Self? where S.Element == String {
        var result = "", count = 0, remaining = maximumBytes
        for raw in captions {
            try Task.checkCancellation()
            guard raw.utf8.count <= maximumBytes else { throw TooLarge() }
            let value = cleaned(raw)
            guard hasText(value) else { continue }
            let needed = value.utf8.count + (count == 0 ? 0 : 2)
            guard needed <= remaining else { throw TooLarge() }
            if count == 0 { result = value }
            else {
                result.append("\n\n")
                result.append(value)
            }
            count += 1
            remaining -= needed
        }
        guard count > 0 else { return nil }
        return Self(title: title, text: result, count: count)
    }

    static func checked(title: String, caption: String) throws -> Self? {
        try checked(title: title, captions: CollectionOfOne(caption))
    }

    // File encoding runs only in the export callback. Copy uses text directly.
    var data: Data { Data(text.utf8) }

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
        var device = ""
        for scalar in first.unicodeScalars where !scalar.properties.isDefaultIgnorableCodePoint {
            device.unicodeScalars.append(scalar)
        }
        return !hasText(value) || reserved.contains(device) ? "Tide" : value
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
