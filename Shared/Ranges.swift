import Foundation

struct Segment:Codable {
    let start:Int64
    let end:Int64
    var bytes:Int64=0
    var done=false
    var count:Int64 {end-start+1}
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
    var savedBytes:Int64 {pieces.filter(\.done).reduce(0){$0+$1.count}}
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
            guard let info=try? url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey,.isSymbolicLinkKey]),
                  info.isRegularFile==true,info.isSymbolicLink != true,let size=info.fileSize,
                  Int64(size)==p.count else{return nil}
            verified.pieces[i].done=true
            verified.pieces[i].bytes=p.count
        }
        return verified
    }
    func concatenate(at folder:URL,output:URL)throws {
        let temp=folder.appendingPathComponent("assembled.tmp")
        try? FileManager.default.removeItem(at:temp)
        guard FileManager.default.createFile(atPath:temp.path,contents:nil) else{throw Problem("空间不足。")}
        let handle=try FileHandle(forWritingTo:temp)
        defer {try? handle.close();try? FileManager.default.removeItem(at:temp)}
        for (i,p) in pieces.enumerated(){
            guard p.done,try handle.offset()==UInt64(p.start) else{throw Problem("缺少分段。")}
            let input=try FileHandle(forReadingFrom:folder.appendingPathComponent("part-\(i)"))
            defer {try? input.close()}
            while let chunk=try input.read(upToCount:512*1024),!chunk.isEmpty {try handle.write(contentsOf:chunk)}
            guard try handle.offset()==UInt64(p.end+1) else{throw Problem("分段大小不一致。")}
        }
        guard try handle.offset()==UInt64(total) else{throw Problem("合并校验失败。")}
        try handle.close()
        try? FileManager.default.removeItem(at:output)
        try FileManager.default.moveItem(at:temp,to:output)
    }
}
