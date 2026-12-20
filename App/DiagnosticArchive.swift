import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A single UTF-8 text member in a standard ZIP container. Keep the file
/// uncompressed so export works without a codec, network or shell command.
enum DiagnosticArchive {
    private static let table:[UInt32]=(0..<256).map{index in
        var c=UInt32(index)
        for _ in 0..<8 {c = (c>>1) ^ (c&1 == 0 ? 0:0xedb88320)}
        return c
    }
    static func zip(name:String,text:String)->Data {
        let payload=Data(text.utf8)
        // Callers supply our timestamped file name, never a post title.
        let filename=Data((name.range(of:"^[a-zA-Z0-9_-]{1,100}\\.txt$",options:.regularExpression) != nil ? name:"Tide.txt").utf8)
        var crc=UInt32.max
        for byte in payload {crc=(crc>>8)^table[Int((crc^UInt32(byte))&255)]}
        crc = ~crc
        var output=Data()
        output.reserveCapacity(payload.count+filename.count*2+98)
        func word(_ n:UInt16){
            var value=n.littleEndian
            withUnsafeBytes(of:&value){output.append(contentsOf:$0)}
        }
        func long(_ n:UInt32){
            var value=n.littleEndian
            withUnsafeBytes(of:&value){output.append(contentsOf:$0)}
        }
        let now=Calendar(identifier:.gregorian).dateComponents([.year,.month,.day,.hour,.minute,.second],from:Date())
        let dosTime=UInt16(now.hour ?? 0)<<11 | UInt16(now.minute ?? 0)<<5 | UInt16((now.second ?? 0)/2)
        let year=min(127,max(0,(now.year ?? 1980)-1980))
        let dosDate=UInt16(year)<<9 | UInt16(now.month ?? 1)<<5 | UInt16(now.day ?? 1)
        func header(){
            word(20);word(0x0800);word(0);word(dosTime);word(dosDate)
            long(crc);long(UInt32(payload.count));long(UInt32(payload.count))
            word(UInt16(filename.count));word(0)
        }
        long(0x04034b50);header()
        output.append(filename);output.append(payload)
        let central=UInt32(output.count)
        long(0x02014b50);word(20);header()
        word(0);word(0);word(0);long(0);long(0)
        output.append(filename)
        let size=UInt32(output.count)-central
        long(0x06054b50);word(0);word(0);word(1);word(1);long(size);long(central);word(0)
        return output
    }
}

struct DiagnosticFile:FileDocument {
    static var readableContentTypes:[UTType]{[.zip,.plainText]}
    let data:Data
    init(_ data:Data){self.data=data}
    init(configuration:ReadConfiguration)throws {
        guard let bytes=configuration.file.regularFileContents else{throw CocoaError(.fileReadCorruptFile)}
        data=bytes
    }
    func fileWrapper(configuration:WriteConfiguration)throws->FileWrapper {
        FileWrapper(regularFileWithContents:data)
    }
}
