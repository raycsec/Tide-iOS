import Foundation

struct LiveImport:Decodable,Identifiable {
    struct Entry:Decodable {
        var kind:String
        var url:String
        var backup:String?
        var motion:[String]?
        var duration:Int?
        var index:Int
    }
    var version:Int
    var title:String
    var items:[Entry]
    var retries:Int
    var id:String {items.first?.url ?? title}
    static func parse(_ token:String)throws->LiveImport {
        guard token.utf8.count<=120000 else{throw Problem("任务过大，请分批保存。")}
        var raw=token.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        raw += String(repeating:"=",count:(4-raw.count%4)%4)
        guard let data=Data(base64Encoded:raw),let x=try? JSONDecoder().decode(Self.self,from:data),
              x.version==1,x.title.count<=160,(1...40).contains(x.items.count),(0...3).contains(x.retries),
              x.items.contains(where:{$0.kind=="live"}) else{throw Problem("无法读取快捷指令任务，请重新选择。")}
        _=try x.assets()
        return x
    }
    func assets() throws -> [Resource] {
        func validated(_ text:String,video:Bool) throws->URL {
            guard text.utf8.count<=4096,let u=text.address,u.port==nil,let h=u.host?.lowercased(),!u.path.isEmpty,
                  (video ? ((h.hasPrefix("sns-") && h.hasSuffix(".xhscdn.com")) || h=="sns-video.xiaohongshu.com")
                         : (h=="ci.xiaohongshu.com" || h=="sns-img-bd.xhscdn.com")) else{
                throw Problem("此任务包含不支持的媒体地址。")
            }
            return u
        }
        return try items.map{entry in
            guard ["photo","live","video"].contains(entry.kind),(1...100).contains(entry.index) else{throw Problem("未知媒体类型。")}
            let live=entry.kind=="live",video=entry.kind=="video"
            var urls=[try validated(entry.url,video:video)]
            if let backup=entry.backup,!backup.isEmpty {urls.append(try validated(backup,video:video))}
            // Older Shortcuts may pass a resized JPEG URL. Restore the source key.
            if !video,let u=urls.first,u.host=="ci.xiaohongshu.com",u.query?.hasPrefix("imageView2/")==true,
               let clean=("https://sns-img-bd.xhscdn.com"+u.path).address {
                urls=[clean]
            } else if !video {urls=Array(urls.prefix(1))}
            var r=Resource(kind:live ? .live : video ? .video:.image,urls:urls)
            if live {
                guard let motion=entry.motion,(1...3).contains(motion.count) else{throw Problem("实况视频轨缺失，请重新解析。")}
                r.motion=try motion.map{try validated($0,video:true)}
                r.motionMillis=max(0,min(entry.duration ?? 0,90000))
                r.tag=r.motionMillis>0 ? String(format:tr("%.1f 秒"),Double(r.motionMillis)/1000):"实况"
            }
            return r
        }
    }
}
