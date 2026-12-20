import Foundation

enum SizeHeader {
    private static let known:NSCache<NSURL,NSNumber> = {
        let result=NSCache<NSURL,NSNumber>()
        result.countLimit=512
        return result
    }()
    static func record(_ url:URL?,metadata:Object) {
        guard let u=url else{return}
        for key in ["contentLength","fileSize","file_size","size","dataSize","data_size"] {
            if let n=Int64(metadata.str(key)),n>0 {
                known.setObject(NSNumber(value:n),forKey:u as NSURL)
                return
            }
        }
    }
    static func declared(_ u:URL)->Int64? {known.object(forKey:u as NSURL)?.int64Value}

    // A display size from metadata or HEAD alone is never authority to send
    // multiple requests. Only a matching single-byte GET can prime this cache.
    final class RangeProof {
        let length:Int64
        let validator:String
        let expires=ContinuousClock.now.advanced(by:.seconds(120))
        init(length:Int64,validator:String) {self.length=length;self.validator=validator}
    }
    private static let proofs:NSCache<NSURL,RangeProof> = {
        let cache=NSCache<NSURL,RangeProof>()
        cache.countLimit=64
        return cache
    }()
    static func rangeProof(_ url:URL)->RangeProof? {
        guard let proof=proofs.object(forKey:url as NSURL),
              proof.expires>ContinuousClock.now else{return nil}
        return proof
    }
    static func invalidateRange(_ url:URL) {proofs.removeObject(forKey:url as NSURL)}

    private static let httpDate:DateFormatter = {
        let f=DateFormatter()
        f.locale=Locale(identifier:"en_US_POSIX")
        f.timeZone=TimeZone(secondsFromGMT:0)
        f.dateFormat="EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        f.isLenient=false
        return f
    }()
    private static func date(_ text:String)->Date? {
        guard text.utf8.count==29,let value=httpDate.date(from:text),httpDate.string(from:value)==text else{return nil}
        return value
    }
    private static func strong(_ tag:String)->Bool {
        let raw=tag.utf8
        guard (3...1024).contains(raw.count),raw.first==34,raw.last==34 else{return false}
        return raw.dropFirst().dropLast().allSatisfy{$0==33 || (35...126).contains($0)}
    }
    static func condition(for validator:String)->String? {
        if strong(validator) {return "If-Match"}
        return date(validator) == nil ? nil:"If-Unmodified-Since"
    }
    static func validator(_ http:HTTPURLResponse)->String? {
        if let tag=http.value(forHTTPHeaderField:"ETag"),strong(tag) {return tag}
        guard let raw=http.value(forHTTPHeaderField:"Last-Modified"),let modified=date(raw) else{return nil}
        if let field=http.value(forHTTPHeaderField:"Date") {
            guard let server=date(field),server.timeIntervalSince(modified)>=60 else{return nil}
        }
        return raw
    }
    private static func decimal(_ value:Substring)->Int64? {
        guard (1...19).contains(value.utf8.count),value.utf8.allSatisfy({(48...57).contains($0)}) else{return nil}
        return Int64(value)
    }
    static func partial(_ http:HTTPURLResponse)->(start:Int64,end:Int64,total:Int64)? {
        let encoding=http.value(forHTTPHeaderField:"Content-Encoding")?.lowercased()
        let type=http.mimeType?.lowercased() ?? ""
        guard http.statusCode==206,encoding==nil || encoding=="identity",
              !type.hasPrefix("multipart/"),!type.contains("html"),!type.contains("json"),
              !type.contains("xml"),!type.contains("mpegurl"),
              let raw=http.value(forHTTPHeaderField:"Content-Range"),raw.utf8.count<80 else{return nil}
        let fields=raw.split(whereSeparator:\.isWhitespace)
        guard fields.count==2,fields[0].lowercased()=="bytes" else{return nil}
        let range=fields[1].split(separator:"/",omittingEmptySubsequences:false)
        guard range.count==2,let total=decimal(range[1]) else{return nil}
        let offsets=range[0].split(separator:"-",omittingEmptySubsequences:false)
        guard offsets.count==2,let start=decimal(offsets[0]),let end=decimal(offsets[1]),
              start<=end,end<total else{return nil}
        if let rawSize=http.value(forHTTPHeaderField:"Content-Length"),decimal(rawSize[...]) != end-start+1 {return nil}
        return (start,end,total)
    }
    @discardableResult
    static func recordRange(_ http:HTTPURLResponse,for url:URL)->Bool {
        guard url.scheme?.lowercased()=="https",http.url==url,
              let part=partial(http),part.start==0,part.end==0,SegmentPlan.eligible(part.total),
              let version=validator(http) else{invalidateRange(url);return false}
        known.setObject(NSNumber(value:part.total),forKey:url as NSURL)
        proofs.setObject(RangeProof(length:part.total,validator:version),forKey:url as NSURL)
        return true
    }
    static func length(_ http:HTTPURLResponse)->Int64? {
        let type=http.mimeType?.lowercased() ?? ""
        if type.contains("html") || type.contains("json") || type.contains("mpegurl") {return nil}
        if http.statusCode==206 {
            guard let part=partial(http) else{return nil}
            if part.end==0,let u=http.url {recordRange(http,for:u)}
            return part.total
        }
        guard http.statusCode==200,let raw=http.value(forHTTPHeaderField:"Content-Length"),let n=Int64(raw),n>0 else{return nil}
        return n
    }
}
