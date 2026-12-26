import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import func WinSDK.MoveFileExW
#endif

enum StreamOutput {
    static func length(_ file:URL)throws->Int64 {
        // A retry can replace a staging file before URL's cached size or
        // type expires. Always validate the current directory entry.
        guard file.isFileURL else{throw CocoaError(.fileReadCorruptFile)}
        let info=try FileManager.default.attributesOfItem(atPath:file.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              let n=info[.size] as? NSNumber,n.int64Value>0 else{
            throw CocoaError(.fileReadCorruptFile)
        }
        return n.int64Value
    }

    /// The transfer directory and its staging file live on one volume.
    /// Renaming the closed, verified source does not unlink a good original
    /// first, nor does it need space for a third copy of the same bytes.
    static func install(_ source:URL,at destination:URL,capacity:((Int64,URL)->Bool)?=nil)throws {
        guard source.isFileURL,destination.isFileURL,source.standardizedFileURL != destination.standardizedFileURL else{
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let size=try length(source)
        if let info=try? FileManager.default.attributesOfItem(atPath:destination.path),
           info[.type] as? FileAttributeType != .typeRegular {throw CocoaError(.fileWriteFileExists)}
        do {try commit(source,at:destination)}
        catch let error as POSIXError where error.code == .EXDEV {
            // Some system download locations are on a different volume from
            // the app group. Only this path needs space for a second copy.
            guard let capacity else{throw error}
            try copyAcrossVolumes(source,at:destination,size:size,capacity:capacity)
        }
    }
    static func copyAcrossVolumes(_ source:URL,at destination:URL,size:Int64,capacity:(Int64,URL)->Bool)throws {
        let fm=FileManager.default,folder=destination.deletingLastPathComponent()
        let scratch=destination.appendingPathExtension("incoming")
        guard size>0,scratch.standardizedFileURL != source.standardizedFileURL else{throw CocoaError(.fileReadCorruptFile)}
        if fm.fileExists(atPath:scratch.path) {
            let info=try fm.attributesOfItem(atPath:scratch.path)
            guard info[.type] as? FileAttributeType == .typeRegular else{throw CocoaError(.fileWriteFileExists)}
            try fm.removeItem(at:scratch)
        }
        try Task.checkCancellation()
        guard capacity(size,folder) else{throw CocoaError(.fileWriteOutOfSpace)}
        let input=try FileHandle(forReadingFrom:source)
        defer {try? input.close()}
        try Data().write(to:scratch,options:.withoutOverwriting)
        defer {try? fm.removeItem(at:scratch)}
        let output=try FileHandle(forWritingTo:scratch)
        defer {try? output.close()}
        var remaining=size,checked=size
        while remaining>0 {
            try Task.checkCancellation()
            if checked-remaining>=8*1024*1024 {
                guard capacity(remaining,folder) else{throw CocoaError(.fileWriteOutOfSpace)}
                checked=remaining
            }
            guard let data=try input.read(upToCount:Int(min(remaining,512*1024))),!data.isEmpty else{
                throw CocoaError(.fileReadCorruptFile)
            }
            try output.write(contentsOf:data)
            remaining-=Int64(data.count)
        }
        guard try input.read(upToCount:1)?.isEmpty != false,try output.offset()==UInt64(size) else{
            throw CocoaError(.fileReadCorruptFile)
        }
        try output.synchronize()
        try output.close()
        try input.close()
        try Task.checkCancellation()
        try commit(scratch,at:destination)
        try? fm.removeItem(at:source)
    }
    private static func commit(_ source:URL,at destination:URL)throws {
        #if canImport(Darwin) || canImport(Glibc)
        try source.withUnsafeFileSystemRepresentation { src in
            try destination.withUnsafeFileSystemRepresentation { dst in
                guard let src,let dst else{throw CocoaError(.fileWriteInvalidFileName)}
                if rename(src,dst) != 0 {throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
            }
        }
        #elseif os(Windows)
        // swift-corelibs Foundation does not implement replaceItemAt on Windows.
        let replaceExisting:UInt32=1
        let ok=source.path.withCString(encodedAs:UTF16.self){from in
            destination.path.withCString(encodedAs:UTF16.self){to in
                MoveFileExW(from,to,replaceExisting)
            }
        }
        guard ok else{throw CocoaError(.fileWriteUnknown)}
        #else
        let fm=FileManager.default
        if fm.fileExists(atPath:destination.path) {_=try fm.replaceItemAt(destination,withItemAt:source)}
        else {try fm.moveItem(at:source,to:destination)}
        #endif
    }
}

struct Segment:Codable {
    let start:Int64
    let end:Int64
    var bytes:Int64=0
    var done=false
    var count:Int64 {start>=0 && end>=start && end<Int64.max ? end-start+1:0}
    var header:String {"bytes=\(start)-\(end)"}
}
struct SegmentPlan:Codable {
    var total:Int64
    var validator:String
    var pieces:[Segment]
    // Legacy plans have an already downloaded 1 MiB probe in part zero.
    // Foreground plans start all parts together, so zero can finish last.
    var queuedTogether:Bool?=nil
    var lanes:Int {pieces.count-(queuedTogether==true ? 0:1)}
    static let first:Int64=1024*1024
    static func eligible(_ length:Int64)->Bool {length>=8*first && length<128*1024*first}
    // An unsolicited 206 may contain just the file signature and a few bytes.
    // Outside the segment pipeline only a proven full range is a complete file.
    static func isCompleteRange(_ header:String?,length:Int64)->Bool {
        guard length>0,let header else{return false}
        let parts=header.split(whereSeparator:\.isWhitespace)
        return parts.count==2 && parts[0].lowercased()=="bytes" && parts[1]=="0-\(length-1)/\(length)"
    }
    static func layout(_ length:Int64,lanes:Int,validator:String)->SegmentPlan? {
        guard eligible(length),(2...8).contains(lanes),!validator.isEmpty else{return nil}
        var parts=[Segment(start:0,end:first-1,bytes:first,done:true)]
        let step=(length-first+Int64(lanes)-1)/Int64(lanes)
        var offset=first
        while offset<length {
            let end=min(length-1,offset+step-1)
            parts.append(Segment(start:offset,end:end))
            offset=end+1
        }
        return SegmentPlan(total:length,validator:validator,pieces:parts)
    }
    static func foreground(_ length:Int64,lanes:Int,validator:String)->SegmentPlan? {
        guard eligible(length),(2...8).contains(lanes),SizeHeader.condition(for:validator) != nil else{return nil}
        let parts=(0..<lanes).map {index in
            let start=length*Int64(index)/Int64(lanes)
            let next=length*Int64(index+1)/Int64(lanes)
            return Segment(start:start,end:next-1)
        }
        return SegmentPlan(total:length,validator:validator,pieces:parts,queuedTogether:true)
    }
    // Never count partial URLSession writes as durable progress.
    var savedBytes:Int64 {
        guard Self.eligible(total),pieces.count<=9 else{return 0}
        var n:Int64=0
        for p in pieces where p.done {
            guard p.count>0,p.count<=total-n else{return 0}
            n+=p.count
        }
        return n
    }
    var remaining:[Int] {pieces.indices.filter{!pieces[$0].done}}
    func validatedForResume(at folder:URL)->Self? {
        guard queuedTogether==true || pieces.first?.done==true else{return nil}
        let layout=queuedTogether==true
            ? Self.foreground(total,lanes:lanes,validator:validator)
            : Self.layout(total,lanes:lanes,validator:validator)
        guard var verified=layout,verified.pieces.count==pieces.count else{return nil}
        for (i,p) in pieces.enumerated() {
            guard p.start==verified.pieces[i].start,p.end==verified.pieces[i].end else{return nil}
            if !p.done {continue}
            let url=folder.appendingPathComponent("part-\(i)")
            guard (try? StreamOutput.length(url))==p.count else{return nil}
            verified.pieces[i].done=true
            verified.pieces[i].bytes=p.count
        }
        return verified
    }
    func stage(at folder:URL,checkSpace:(Int64)throws->Void={_ in})throws->URL {
        let temp=folder.appendingPathComponent("assembled.tmp")
        let fm=FileManager.default
        if fm.fileExists(atPath:temp.path){try fm.removeItem(at:temp)}
        try Task.checkCancellation()
        guard pieces.allSatisfy(\.done),validatedForResume(at:folder) != nil else{throw Problem("缺少分段。")}
        try checkSpace(total)
        try Data().write(to:temp,options:.withoutOverwriting)
        var ready=false
        defer {if !ready {try? fm.removeItem(at:temp)}}
        let handle=try FileHandle(forWritingTo:temp)
        defer {try? handle.close()}
        var written:Int64=0,nextCheck:Int64=8*1024*1024
        for (i,p) in pieces.enumerated(){
            guard try handle.offset()==UInt64(p.start) else{throw Problem("缺少分段。")}
            let input=try FileHandle(forReadingFrom:folder.appendingPathComponent("part-\(i)"))
            defer {try? input.close()}
            var left=p.count
            while left>0 {
                try Task.checkCancellation()
                if written>=nextCheck {
                    try checkSpace(total-written)
                    nextCheck=written+8*1024*1024
                }
                guard let chunk=try input.read(upToCount:Int(min(left,512*1024))),!chunk.isEmpty else{
                    throw Problem("分段大小不一致。")
                }
                try handle.write(contentsOf:chunk)
                written+=Int64(chunk.count)
                left-=Int64(chunk.count)
            }
            guard try input.read(upToCount:1)?.isEmpty != false,try handle.offset()==UInt64(p.end+1) else{
                throw Problem("分段大小不一致。")
            }
        }
        guard try handle.offset()==UInt64(total) else{throw Problem("合并校验失败。")}
        try Task.checkCancellation()
        try handle.synchronize()
        try handle.close()
        ready=true
        return temp
    }
    func concatenate(at folder:URL,output:URL)throws {
        let temp=try stage(at:folder)
        defer {try? FileManager.default.removeItem(at:temp)}
        try Task.checkCancellation()
        try StreamOutput.install(temp,at:output)
    }
}
