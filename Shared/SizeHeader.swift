import Foundation

enum SizeHeader {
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
