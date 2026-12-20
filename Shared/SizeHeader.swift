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
    static func length(_ http:HTTPURLResponse)->Int64? {
        let type=http.mimeType?.lowercased() ?? ""
        if type.contains("html") || type.contains("json") || type.contains("mpegurl") {return nil}
        if http.statusCode==206 {
            guard let field=http.value(forHTTPHeaderField:"Content-Range"),field.hasPrefix("bytes "),
                  let part=field.split(separator:"/").last,let total=Int64(part),total>0 else{return nil}
            return total
        }
        guard http.statusCode==200,let raw=http.value(forHTTPHeaderField:"Content-Length"),let n=Int64(raw),n>0 else{return nil}
        return n
    }
}
