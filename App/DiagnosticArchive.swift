import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Standard ZIP with a human-readable timeline, machine-readable event
/// stream, and a separate JSON document for each OS diagnostic report.
enum DiagnosticArchive {
    private static let table:[UInt32]=(0..<256).map{index in
        var c=UInt32(index)
        for _ in 0..<8 {c = (c>>1) ^ (c&1 == 0 ? 0:0xedb88320)}
        return c
    }
    static func zip(name:String,text:String)->Data {
        (try? archive([(name,Data(text.utf8))])) ?? Data()
    }
    static func package(name:String,entries:[DiagnosticEntry])throws->Data {
        let stream=try DiagnosticLog.jsonLines(entries)
        var files=[(name,Data(DiagnosticLog.report(entries,includePayload:false).utf8)),("events.jsonl",stream)]
        for entry in entries {
            if let report=entry.systemReport {files.append((entry.reportName,report))}
        }
        return try archive(files)
    }
    private static func archive(_ files:[(String,Data)])throws->Data {
        struct Member {
            let name:Data
            let checksum:UInt32
            let size:UInt32
            let offset:UInt32
        }
        // Classic ZIP uses 16-bit entry counts and 32-bit offsets. Reject
        // pathological inputs before allocating or converting those fields.
        guard files.count<=Int(UInt16.max) else{throw CocoaError(.fileWriteOutOfSpace)}
        var capacity=22
        for (_,data) in files {
            guard data.count<=4*DiagnosticLog.maximumBytes-capacity-300 else{throw CocoaError(.fileWriteOutOfSpace)}
            capacity+=data.count+300
        }
        var members=[Member]()
        var output=Data()
        output.reserveCapacity(capacity)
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
        func header(_ member:Member) {
            word(20);word(0x0800);word(0);word(dosTime);word(dosDate)
            long(member.checksum);long(member.size);long(member.size)
            word(UInt16(member.name.count));word(0)
        }
        for (name,payload) in files {
            let valid=name.range(of:#"^[a-zA-Z0-9_-]{1,100}\.(?:txt|json|jsonl)$"#,options:.regularExpression) != nil
            let filename=Data((valid ? name:"Tide.txt").utf8)
            var crc=UInt32.max
            for byte in payload {crc=(crc>>8)^table[Int((crc^UInt32(byte))&255)]}
            let member=Member(name:filename,checksum:~crc,size:UInt32(payload.count),offset:UInt32(output.count))
            long(0x04034b50);header(member)
            output.append(filename);output.append(payload)
            members.append(member)
        }
        let central=UInt32(output.count)
        for member in members {
            long(0x02014b50);word(20);header(member)
            word(0);word(0);word(0);long(0);long(member.offset)
            output.append(member.name)
        }
        let size=UInt32(output.count)-central
        long(0x06054b50);word(0);word(0);word(UInt16(members.count));word(UInt16(members.count));long(size);long(central);word(0)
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
