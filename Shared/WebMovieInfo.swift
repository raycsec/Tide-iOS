import Foundation

/// Inspect the movie header without reading mdat. A CDN that ignores byte
/// ranges still offers the original file, just without speculative metadata.
struct WebMovieInfo:Sendable {
    var width:Int
    var height:Int
    var codec:String?
    var frames:Double?
    func applying(to value:Resource)->Resource {
        var v=value
        v.w=width;v.h=height
        v.fps=frames ?? v.fps
        v.codec=codec ?? v.codec
        return v
    }

    private struct Atom {
        var code:String
        var payload:Int
        var end:Int
        var length:Int {end-payload}
    }
    private struct Boxes {
        var bytes:[UInt8]
        func uint(_ pos:Int)->Int {
            guard pos>=0,pos<=bytes.count-4 else{return 0}
            return Int(bytes[pos])<<24 | Int(bytes[pos+1])<<16 | Int(bytes[pos+2])<<8 | Int(bytes[pos+3])
        }
        func string(_ pos:Int)->String {
            guard pos>=0,pos<=bytes.count-4 else{return ""}
            return String(decoding:bytes[pos..<(pos+4)],as:UTF8.self)
        }
        func atoms(in parent:Atom?=nil)->[Atom] {
            var out=[Atom](),pos=parent?.payload ?? 0
            let end=min(parent?.end ?? bytes.count,bytes.count)
            while pos<=end-8 {
                var size=uint(pos),header=8
                if size==1 {
                    guard pos<=end-16,uint(pos+8)<0x100000 else{break}
                    size=uint(pos+8)<<32|uint(pos+12);header=16
                }else if size==0 {size=end-pos}
                guard size >= header else { break }
                if let parent, pos + size > parent.end { break }
                out.append(Atom(code:string(pos+4),payload:pos+header,end:pos+size))
                pos+=size
            }
            return out
        }
        func child(_ name:String,in parent:Atom?)->Atom? {
            guard let parent else{return nil}
            return atoms(in:parent).first{$0.code==name}
        }
        func firstVideo(_ movie:Atom)->WebMovieInfo? {
            for track in atoms(in:movie) where track.code=="trak" {
                guard let head=child("tkhd",in:track),head.length>=84,head.end<=bytes.count,
                      let mdia=child("mdia",in:track),let handler=child("hdlr",in:mdia),
                      handler.length >= 12, string(handler.payload+8)=="vide" else{continue}
                var w=uint(head.end-8)>>16,h=uint(head.end-4)>>16
                let matrix=head.end-44
                if uint(matrix)==0 && uint(matrix+4) != 0 {swap(&w,&h)}
                guard w>0,h>0 else{continue}
                let stbl=child("stbl",in:child("minf",in:mdia))
                var codec:String?,fps:Double?
                if let desc=child("stsd",in:stbl), desc.length >= 16 {
                    codec=Object(dictionaryLiteral:("codecs",string(desc.payload+12))).encoding
                }
                if let times=child("stts",in:stbl),let mdhd=child("mdhd",in:mdia),
                   mdhd.payload<bytes.count, mdhd.length >= (bytes[mdhd.payload] == 1 ? 24 : 16),
                   times.end<=bytes.count,times.length>=8 {
                    let scale=uint(mdhd.payload+(bytes[mdhd.payload]==1 ? 20:12))
                    let entries=uint(times.payload+4)
                    if scale>0,entries<=(times.length-8)/8 {
                        var ticks=0.0,frames=0.0
                        for n in 0..<entries {
                            let p=times.payload+8+n*8
                            let count=Double(uint(p))
                            frames+=count;ticks+=count*Double(uint(p+4))
                        }
                        if ticks>0 {
                            let value=frames*Double(scale)/ticks
                            if value.isFinite && value>0 && value<=2000 {fps=value}
                        }
                    }
                }
                return WebMovieInfo(width:w,height:h,codec:codec,frames:fps)
            }
            return nil
        }
    }

    static func parse(_ data:Data)->(WebMovieInfo?,Int?) {
        let boxes=Boxes(bytes:Array(data.prefix(131072)))
        let top=boxes.atoms()
        if let info=top.first(where:{$0.code=="moov"}) {
            let found=boxes.firstVideo(info)
            let start=info.payload-8
            return (found,found==nil && start>0 ? start:nil)
        }
        guard let last=top.last,last.end>0,last.end<1<<52 else{return (nil,nil)}
        return (nil,last.end)
    }

    static func inspect(_ item:Resource,site:Site = .web)async->WebMovieInfo? {
        guard let url=item.urls.first,item.stream==nil,WebLink.isPublic(url),
              ["mp4","m4v","mov",""].contains(WebLink.suffix(url)),item.w==0 || item.h==0 || item.fps==nil else{return nil}
        var offset=0
        for _ in 0..<3 {
            do {
                try Task.checkCancellation()
                guard let chunk=try await WebNetwork.header(url,offset:offset,site:site) else{return nil}
                let (meta,skip)=parse(chunk.data)
                if let meta {return meta}
                guard let skip,skip>0,skip<chunk.total-offset else{return nil}
                offset+=skip
            }catch{return nil}
        }
        return nil
    }
}
