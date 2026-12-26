import Foundation

/// Lossless remux for single-program HLS transport streams with one H.264
/// access unit per PES and optional ADTS AAC. Unsupported codecs are kept
/// as original TS by the caller. Never report an empty MP4 as successful.
enum TransportMux {
    private static let bad=StreamIssue.conversion
    private struct Sample {
        let offset:UInt64
        let size:UInt32
        let pts:Int64
        let dts:Int64
        let sync:Bool
    }
    private final class Track {
        var samples=[Sample]()
        var sps=[UInt8](),pps=[UInt8]()
        var format=[UInt8]()
        var frequency=0,channels=0
        var audio:Bool {frequency>0}
        var scale:Int {audio ? frequency:90000}
        var audioTail=[UInt8]()
        func append(_ payload:Data,pts:Int64,dts:Int64,sync:Bool,sink:FileHandle)throws {
            guard !payload.isEmpty,payload.count<=64*1024*1024,samples.count<3_000_000 else{throw bad}
            let offset=try sink.offset()
            guard offset<=UInt64(DownloadBudget.maximumTransferBytes)-UInt64(payload.count) else{throw DownloadBudget.Failure.tooLarge}
            try sink.write(contentsOf:payload)
            samples.append(Sample(offset:offset,size:UInt32(payload.count),pts:pts,dts:dts,sync:sync))
        }
        func video(_ body:[UInt8],pts:Int64,dts:Int64,sink:FileHandle)throws {
            var frame=Data(),anchor:Int?,sync=false,coded=false
            frame.reserveCapacity(body.count)
            func nal(_ start:Int,_ end:Int)throws {
                guard start<end else{return}
                let type=body[start]&31
                switch type {
                case 7,8:
                    guard end-start<=65535 else{throw bad}
                    let bytes=Array(body[start..<end])
                    if type==7 {
                        if !sps.isEmpty && sps != bytes {throw bad}
                        sps=bytes
                    } else {
                        if !pps.isEmpty && pps != bytes {throw bad}
                        pps=bytes
                    }
                    return
                case 9,12:return
                case 1,5:coded=true;sync = sync || type==5
                case 6:break
                default:throw bad
                }
                frame.append(be32(end-start));frame.append(contentsOf:body[start..<end])
            }
            var zeros=0
            for i in body.indices {
                if i & 0x3ffff == 0 {try Task.checkCancellation()}
                let byte=body[i]
                if byte==0 {zeros+=1;continue}
                if byte==1 && zeros>=2 {
                    if let a=anchor {try nal(a,i-zeros)}
                    anchor=i+1
                }
                zeros=0
            }
            if let a=anchor {try nal(a,body.count-zeros)}
            if coded {try append(frame,pts:pts,dts:dts,sync:sync,sink:sink)}
        }
        func sound(_ box:[UInt8],pts:Int64,sink:FileHandle)throws {
            var bytes=audioTail
            bytes+=box
            var start=0,number=0
            while start+7<=bytes.count {
                if number & 1023 == 0 {try Task.checkCancellation()}
                guard bytes[start]==0xff,bytes[start+1]&0xf6==0xf0 else{throw bad}
                let size=Int(bytes[start+3]&3)*2048+Int(bytes[start+4])*8+Int(bytes[start+5]>>5)
                let header=bytes[start+1]&1==1 ? 7:9
                guard size>header,bytes[start+6]&3==0 else{throw bad}
                if start+size>bytes.count {break}
                let frequencies=[96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000,7350]
                let idx=Int((bytes[start+2]>>2)&15)
                let profile=Int(bytes[start+2]>>6)+1
                let count=Int(bytes[start+2]&1)*4+Int(bytes[start+3]>>6)
                guard idx<frequencies.count,frequencies[idx]<=65535,(1...7).contains(count) else{throw bad}
                let config=[UInt8((profile<<3)|(idx>>1)),UInt8(((idx&1)<<7)|(count<<3))]
                if !format.isEmpty && config != format {throw bad}
                format=config;frequency=frequencies[idx];channels=count
                let time=pts+Int64(number*1024*90000/frequency)
                try append(Data(bytes[(start+header)..<(start+size)]),pts:time,dts:time,sync:true,sink:sink)
                number+=1;start+=size
            }
            audioTail=Array(bytes.dropFirst(start))
        }
    }

    private final class Demux {
        let sink:FileHandle
        let video=Track(),audio=Track()
        var pmt:Int?,videoPID:Int?,audioPID:Int?
        var buffers=[Int:[UInt8]]()
        var counters=[Int:UInt8]()
        init(_ sink:FileHandle){self.sink=sink}
        func flush(_ pid:Int)throws {
            guard let bytes=buffers.removeValue(forKey:pid),!bytes.isEmpty else{return}
            guard bytes.count>=14,bytes[0]==0,bytes[1]==0,bytes[2]==1,bytes[7]&0x80 != 0 else{throw bad}
            let size=Int(bytes[4])*256+Int(bytes[5])
            let end=size==0 ? bytes.count:size+6
            let start=9+Int(bytes[8])
            guard start<end,end<=bytes.count,start>=14 else{throw bad}
            func clock(_ at:Int)->Int64 {
                var raw=Int64((bytes[at]>>1)&7)<<30
                raw|=Int64(bytes[at+1])<<22
                raw|=Int64(bytes[at+2]>>1)<<15
                raw|=Int64(bytes[at+3])<<7
                raw|=Int64(bytes[at+4]>>1)
                return raw
            }
            let pts=clock(9)
            if pid==videoPID {
                let hasDTS=bytes[7]&0x40 != 0
                if hasDTS && start<19 {throw bad}
                try video.video(Array(bytes[start..<end]),pts:pts,dts:hasDTS ? clock(14):pts,sink:sink)
            }else if pid==audioPID {
                try audio.sound(Array(bytes[start..<end]),pts:pts,sink:sink)
            }
        }
        func packet(_ b:UnsafeBufferPointer<UInt8>,at k:Int)throws {
            guard b[k]==0x47,b[k+1]&0x80==0,b[k+3]&0xc0==0 else{throw bad}
            let pid=Int(b[k+1]&31)*256+Int(b[k+2])
            let begin=b[k+1]&0x40 != 0
            let counter=b[k+3]&15
            if b[k+3]&16==0 {return}
            let start=k+4+(b[k+3]&32 != 0 ? Int(b[k+4])+1:0)
            let end=k+188
            guard start<end else{return}
            if pid==0 || pid==pmt {
                guard begin else{return}
                let offset=start+1+Int(b[start])
                guard offset+8<=end else{throw bad}
                let boundary=offset+3+Int(b[offset+1]&15)*256+Int(b[offset+2])-4
                guard boundary>=offset+8,boundary<=end else{throw bad}
                if pid==0 {
                    var p=offset+8
                    while p+4<=boundary {
                        if b[p] != 0 || b[p+1] != 0 {pmt=Int(b[p+2]&31)*256+Int(b[p+3]);break}
                        p+=4
                    }
                } else {
                    guard offset+12<=boundary else{throw bad}
                    var p=offset+12+Int(b[offset+10]&15)*256+Int(b[offset+11])
                    while p+5<=boundary {
                        let n=Int(b[p+1]&31)*256+Int(b[p+2])
                        switch b[p] {
                        case 0x1b:
                            if let videoPID,videoPID != n {throw bad}
                            videoPID=n
                        case 0x0f:if audioPID==nil {audioPID=n}
                        case 0x03,0x04,0x11,0x81,0x87,0x24:throw bad
                        default:break
                        }
                        p+=5+Int(b[p+3]&15)*256+Int(b[p+4])
                    }
                }
                return
            }
            guard pid==videoPID || pid==audioPID else{return}
            if let previous=counters[pid],!begin,((previous+1)&15) != counter {throw bad}
            counters[pid]=counter
            if begin {try flush(pid);buffers[pid]=[]}
            guard let count=buffers[pid]?.count,count<=64*1024*1024-(end-start) else{throw bad}
            buffers[pid]?.append(contentsOf:b[start..<end])
        }
    }
    private struct Bits {
        var data:[UInt8]
        var offset=0
        init(_ sps:[UInt8]){
            data=[]
            var zeros=0
            for byte in sps.dropFirst() {
                if zeros==2 && byte==3 {zeros=0;continue}
                zeros=byte==0 ? zeros+1:0
                data.append(byte)
            }
        }
        mutating func read(_ n:Int)throws->Int {
            guard n>=0,n<=32,offset+n<=data.count*8 else{throw bad}
            var v=0
            for _ in 0..<n {v=(v<<1)|Int((data[offset/8]>>(7-offset%8))&1);offset+=1}
            return v
        }
        mutating func ue()throws->Int {
            var leading=0
            while try read(1)==0 {leading+=1;if leading>28 {throw bad}}
            return (1<<leading)-1+(try read(leading))
        }
        mutating func dimensions()throws->(Int,Int) {
            let profile=try read(8)
            _=try read(16);_=try ue()
            var color=1
            if [100,110,122,244,44,83,86,118,128,138,139,134,135].contains(profile) {
                color=try ue()
                if color==3 {_=try read(1)}
                _=try ue();_=try ue();_=try read(1)
                if try read(1)>0 {
                    for i in 0..<(color==3 ? 12:8) where try read(1)>0 {
                        var value=8,last=8
                        for _ in 0..<(i<6 ? 16:64) {
                            if value != 0 {
                                let code=try ue()
                                value=(last+(code%2==0 ? -(code/2):(code+1)/2)+256)&255
                            }
                            if value != 0 {last=value}
                        }
                    }
                }
            }
            _=try ue()
            let order=try ue()
            if order==0 {_=try ue()}
            else if order==1 {
                _=try read(1);_=try ue();_=try ue()
                let total=try ue()
                guard total<256 else{throw bad}
                for _ in 0..<total {_=try ue()}
            }
            _=try ue();_=try read(1)
            var w=try (ue()+1)*16,h=try (ue()+1)*16
            let interlace=try 2-read(1)
            h*=interlace
            if interlace==2 {_=try read(1)}
            _=try read(1)
            if try read(1)>0 {
                w-=try (ue()+ue())*(color==1 || color==2 ? 2:1)
                h-=try (ue()+ue())*(color==1 ? 2:1)*interlace
            }
            guard (1...65535).contains(w),(1...65535).contains(h) else{throw bad}
            return (w,h)
        }
    }

    private static func big<T:FixedWidthInteger>(_ x:T)->Data {
        var value=x.bigEndian
        return withUnsafeBytes(of:&value){Data($0)}
    }
    private static func be32(_ value:Int)->Data {big(UInt32(truncatingIfNeeded:value))}
    private static func short(_ value:Int)->Data {big(UInt16(truncatingIfNeeded:value))}
    private static func ascii(_ name:String)->Data {Data(name.utf8)}
    private static func zeros(_ count:Int)->Data {Data(repeating:0,count:count)}
    private static func box(_ type:String,_ parts:Data...)->Data {
        let size=parts.reduce(8){$0+$1.count}
        var result=be32(size)+ascii(type)
        result.reserveCapacity(size)
        for p in parts {result.append(p)}
        return result
    }
    private static var matrix:Data {be32(65536)+zeros(12)+be32(65536)+zeros(12)+be32(1<<30)}
    private static func format(_ v:Track,w:Int,h:Int)throws->Data {
        let common=zeros(6)+short(1)
        if v.audio {
            var config=Data([3,25,0,2,0,4,17,64,21])
            config+=zeros(11)
            config+=Data([5,2])+Data(v.format)+Data([6,1,2])
            return box("mp4a",common,zeros(8),short(v.channels),short(16),zeros(4),be32(v.frequency<<16),box("esds",zeros(4),config))
        }
        guard v.sps.count>3,!v.pps.isEmpty else{throw bad}
        var avcc=Data([1,v.sps[1],v.sps[2],v.sps[3],255,225])
        avcc+=short(v.sps.count);avcc+=Data(v.sps);avcc+=Data([1])
        avcc+=short(v.pps.count);avcc+=Data(v.pps)
        return box("avc1",common,zeros(16),short(w),short(h),be32(72<<16),be32(72<<16),
                   zeros(4),short(1),zeros(32),short(24),short(65535),box("avcC",avcc))
    }
    private static func runBox(_ name:String,values:[Int],version:Int=0)throws->Data {
        var entries=Data(),last=0,count=0
        for (i,v) in values.enumerated() {
            if i & 8191 == 0 {try Task.checkCancellation()}
            if count>0 && v != last {entries+=be32(count);entries+=be32(last);count=0}
            count+=1;last=v
        }
        if count>0 {entries+=be32(count);entries+=be32(last)}
        return box(name,be32(version<<24),be32(entries.count/8),entries)
    }
    private static func delta(_ a:Int64,_ b:Int64)->Int {
        let d=Int(a-b)
        return d < -(1<<32) ? d+(1<<33):d>(1<<32) ? d-(1<<33):d
    }
    private static func makeTrack(_ t:Track,start:Int64)throws->(Data,Int) {
        guard let first=t.samples.first else{throw bad}
        var w=0,h=0
        if !t.audio {var sps=Bits(t.sps);(w,h)=try sps.dimensions()}
        var durations=[Int](),shifts=[Int](),sizes=Data(),offsets=Data(),keys=Data()
        sizes.reserveCapacity(t.samples.count*4);offsets.reserveCapacity(t.samples.count*8)
        var previous=3003
        for (i,s) in t.samples.enumerated() {
            if i & 8191 == 0 {try Task.checkCancellation()}
            sizes+=big(s.size);offsets+=big(s.offset)
            if t.audio {continue}
            if s.sync {keys+=be32(i+1)}
            var duration=previous
            if i+1<t.samples.count {
                let d=delta(t.samples[i+1].dts,s.dts)
                if d>0 && d<900000 {duration=d}
            }
            previous=duration
            durations.append(duration)
            let p=delta(s.pts,s.dts)
            guard abs(p)<900000 else{throw bad}
            shifts.append(p)
        }
        let count=t.samples.count
        let length=t.audio ? 1024*count:durations.reduce(0,+)
        guard length>0,length<=Int(UInt32.max) else{throw bad}
        let duration=Int((Double(length)*1000/Double(t.scale)).rounded())
        let delay=max(0,delta(first.pts,start)/90)
        guard duration>0,delay<=60000 else{throw bad}
        let id=t.audio ? 2:1
        let tkhd=box("tkhd",be32(7),zeros(8),be32(id),zeros(4),be32(duration+delay),zeros(12),
                     short(t.audio ? 256:0),zeros(2),matrix,be32(w<<16),be32(h<<16))
        var edits=Data()
        if delay>0 {edits+=be32(delay);edits+=be32(-1);edits+=be32(65536)}
        edits+=be32(duration);edits+=be32(max(0,shifts.first ?? 0));edits+=be32(65536)
        let edts=box("edts",box("elst",zeros(4),be32(edits.count/12),edits))
        let mdhd=box("mdhd",zeros(12),be32(t.scale),be32(length),short(0x55c4),zeros(2))
        let hdlr=box("hdlr",zeros(8),ascii(t.audio ? "soun":"vide"),zeros(12),ascii(t.audio ? "Audio":"Video"),zeros(1))
        let mh=t.audio ? box("smhd",zeros(8)):box("vmhd",be32(1),zeros(8))
        let dinf=box("dinf",box("dref",zeros(4),be32(1),box("url ",be32(1))))
        let stsd=try box("stsd",zeros(4),be32(1),format(t,w:w,h:h))
        let stts=t.audio ? box("stts",zeros(4),be32(1),be32(count),be32(1024)):try runBox("stts",values:durations)
        let ctts=t.audio || shifts.allSatisfy{$0==0} ? Data():try runBox("ctts",values:shifts,version:shifts.contains(where:{$0<0}) ? 1:0)
        let stss=t.audio ? Data():box("stss",zeros(4),be32(keys.count/4),keys)
        let stsc=box("stsc",zeros(4),be32(1),be32(1),be32(1),be32(1))
        let stsz=box("stsz",zeros(8),be32(count),sizes)
        let co64=box("co64",zeros(4),be32(count),offsets)
        let stbl=box("stbl",stsd,stts,ctts,stss,stsc,stsz,co64)
        let mdia=box("mdia",mdhd,hdlr,box("minf",mh,dinf,stbl))
        return (box("trak",tkhd,edts,mdia),duration+delay)
    }
    static func remux(_ input:URL,to output:URL,audioOnly:Bool=false)throws {
        try Task.checkCancellation()
        let fm=FileManager.default
        var remaining=try StreamOutput.length(input)
        guard remaining<=DownloadBudget.maximumTransferBytes else{throw DownloadBudget.Failure.tooLarge}
        guard remaining%188==0 else{throw StreamIssue.malformed}
        guard DownloadBudget.permitsWrite(remaining,at:input) else{throw DownloadBudget.Failure.space}
        let file=try FileHandle(forReadingFrom:input)
        defer {try? file.close()}
        try Data().write(to:output,options:.withoutOverwriting)
        var success=false
        defer{if !success {try? fm.removeItem(at:output)}}
        let sink=try FileHandle(forWritingTo:output)
        defer {try? sink.close()}
        let demux=Demux(sink)
        try sink.write(contentsOf:box("ftyp",ascii("isom"),be32(512),ascii("isomiso2avc1mp41")))
        let begin=try sink.offset()
        try sink.write(contentsOf:be32(1)+ascii("mdat")+zeros(8))
        var tail=Data()
        var checked=remaining
        while remaining>0 {
            try Task.checkCancellation()
            if checked-remaining>=8*1024*1024 {
                guard DownloadBudget.permitsWrite(remaining,at:input) else{throw DownloadBudget.Failure.space}
                checked=remaining
            }
            guard let block=try file.read(upToCount:Int(min(remaining,188*2048))),!block.isEmpty else{throw StreamIssue.malformed}
            remaining-=Int64(block.count)
            var bytes=tail
            bytes+=block
            let bound=bytes.count-bytes.count%188
            try bytes.withUnsafeBytes {raw in
                let pointer=raw.bindMemory(to:UInt8.self)
                for i in stride(from:0,to:bound,by:188) {try demux.packet(pointer,at:i)}
            }
            tail=Data(bytes.dropFirst(bound))
        }
        guard tail.isEmpty,try file.read(upToCount:1)?.isEmpty != false else{throw StreamIssue.malformed}
        for key in Array(demux.buffers.keys){try demux.flush(key)}
        guard demux.audio.audioTail.isEmpty else{throw bad}
        if !audioOnly && (demux.video.samples.first?.sync != true || demux.video.sps.isEmpty){throw bad}
        if demux.audioPID != nil && demux.audio.samples.isEmpty {throw bad}
        let tracks=[demux.video,demux.audio].filter{!$0.samples.isEmpty}
        guard let start=tracks.compactMap({$0.samples.first?.pts}).min() else{throw bad}
        let dataEnd=try sink.offset()
        try sink.seek(toOffset:begin+8)
        try sink.write(contentsOf:big(dataEnd-begin))
        try sink.seek(toOffset:dataEnd)
        var contents=Data(),duration=0
        for track in tracks {
            let (atom,len)=try makeTrack(track,start:start)
            contents.append(atom);duration=max(duration,len)
        }
        let header=box("mvhd",zeros(12),be32(1000),be32(duration),be32(65536),short(256),zeros(10),matrix,zeros(24),be32(3))
        try Task.checkCancellation()
        let footer=Int64(8+header.count+contents.count)
        guard Int64(dataEnd)<=DownloadBudget.maximumTransferBytes-footer else{throw DownloadBudget.Failure.tooLarge}
        guard DownloadBudget.permitsWrite(footer,at:output) else{throw DownloadBudget.Failure.space}
        try sink.write(contentsOf:box("moov",header,contents))
        try sink.synchronize()
        try sink.close()
        success=true
    }
}
