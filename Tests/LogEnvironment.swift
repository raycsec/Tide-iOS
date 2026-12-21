import Foundation

/// Parser tests run outside the app. No App Group or persistent account state.
enum Space {
    static let shared:URL?=FileManager.default.temporaryDirectory.appendingPathComponent("TideTests-"+UUID().uuidString,isDirectory:true)
    static let defaults=UserDefaults(suiteName:"TideTests-"+UUID().uuidString)!
}

enum LogChecks {
    static func run() throws {
        let media=URL(string:"https://media.example.org/api/v1/OMIT/image/OMIT.jpg?ticket=OMIT&w=640")!
        var request=URLRequest(url:media,timeoutInterval:6)
        request.setValue("Bearer OMIT",forHTTPHeaderField:"Authorization")
        request.setValue("session=OMIT",forHTTPHeaderField:"Cookie")
        request.setValue("bytes=0-63",forHTTPHeaderField:"Range")
        let reply=HTTPURLResponse(url:media,statusCode:403,httpVersion:"1.1",headerFields:[
            "Content-Type":"application/json","Set-Cookie":"test=OMIT","X-Request-ID":"10F4A9120000ABCD"])!
        let http=RequestTrace.http(request,reply)
        precondition(http["host"]=="media.example.org" && http["route"]=="/api/v1/:id/image/:file.jpg")
        precondition(http["status"]=="403" && http["range"]=="bytes=0-63" && http["query.w"]=="640")
        precondition(!http.values.joined().contains("OMIT"))
        let body=Data(#"{"code":10008,"message":"permission denied token=OMIT","account":"OMIT","phone":"OMIT"}"#.utf8)
        let response=TracePrivacy.response(body,mime:"application/json")
        precondition(response["server.code"]=="10008" && response["server.message"]?.contains("permission denied")==true)
        precondition(!response.values.joined().contains("OMIT"))
        let cause=NSError(domain:NSPOSIXErrorDomain,code:60,userInfo:[NSLocalizedDescriptionKey:"https://media.example.org/OMIT"])
        let err=NSError(domain:NSURLErrorDomain,code:-1001,userInfo:[NSUnderlyingErrorKey:cause])
        let chain=RequestTrace.error(err)
        precondition(chain["error.code"]=="-1001" && chain["cause1.code"]=="60" && !chain.values.joined().contains("OMIT"))
        let legacy=Data(#"{"id":"12345678-0123-0123-0123-123456789ABC","date":0,"event":"failed","code":-1001}"#.utf8)
        let old=try JSONDecoder().decode(DiagnosticEntry.self,from:legacy)
        precondition(old.code == -1001 && old.fields==nil && old.event.isProblem)
        print("PASS: diagnostic metadata, header and path privacy, nested error causes, old log decoding")
    }
}
