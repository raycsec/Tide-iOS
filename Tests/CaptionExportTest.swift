import Foundation

@main
enum CaptionExportTest {
    static func main() {
        precondition(CaptionExport(title: "Empty", caption: "") == nil)
        precondition(CaptionExport(title: "Empty", captions: [String]()) == nil)
        precondition(CaptionExport(title: "Space", captions: ["\n\t", "  ", "\u{3000}"]) == nil)
        precondition(CaptionExport(title: "Hidden", captions: ["\u{FEFF}", "\u{200B}\u{2060}", "\u{0000}"]) == nil)
        precondition(CaptionExport(title: "👩‍🚀", caption: "👩‍🚀")?.filename == "👩‍🚀.txt")

        let original = "一期一会 👩‍🚀\r\n第二行\n\n#été #🌊\n"
        let single = CaptionExport(title: "旅行.txt.TXT", caption: original)!
        precondition(single.filename == "旅行.txt" && single.count == 1)
        precondition(single.data == Data(original.utf8))
        var selected = ["第一篇", "\n", "第二篇\n正文", "第一篇"]
        let batch = CaptionExport(title: "Caption", captions: selected.lazy.map { $0 })!
        selected.removeAll()
        precondition(batch.count == 3)
        precondition(batch.data == Data("第一篇\n\n第二篇\n正文\n\n第一篇".utf8))
        print("PASS: empty captions excluded, UTF-8 preserved, selected posts snapshotted in order")

        for name in ["", " ... ", "CON", "Nul", "aux.txt", "Lpt1.JPG", "COM4", "／／", "https://host/?token=secret"] {
            precondition(CaptionExport(title: name, caption: "abc")?.filename == "Tide.txt", name)
        }
        let unsafe = CharacterSet(charactersIn: "/\\:*?\"<>|\u{202E}\u{2066}\u{2069}\n\u{2044}\u{2215}")
            .union(.controlCharacters)
        for name in ["../../文件/..\\b", "/tmp/a:b", "A\u{0000}B\u{2066}CD\u{2069}", "x\u{202E}txt.exe",
                     "abc\nxyz", "A\u{2044}B\u{2215}C", "ａ／ｂ：ｃ", "file?.txt.txt", "...\u{000C}",
                     String(repeating: "文", count: 400), String(repeating: "界🌊", count: 220),
                     "e" + String(repeating: "\u{0301}", count: 512)] {
            let file = CaptionExport(title: name, caption: "source")!
            precondition(file.filename.hasSuffix(".txt") && !file.filename.lowercased().hasSuffix(".txt.txt"))
            precondition(!file.filename.hasPrefix(".") && file.filename.utf8.count <= 164)
            precondition(file.filename.rangeOfCharacter(from: unsafe) == nil, file.filename)
            precondition(file.data == Data("source".utf8))
        }
        print("PASS: safe filename, reserved devices, path traversal, Unicode controls and UTF-8 length")

        let value = String(repeating: "海", count: 256)
        let many = CaptionExport(title: "Batch", captions: repeatElement(value, count: 4096))!
        precondition(many.count == 4096 && many.data.count == 4096 * (value.utf8.count + 2) - 2)
        print("PASS: 4096 captions produce one plain-text export")
    }
}
