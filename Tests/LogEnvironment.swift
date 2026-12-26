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
        for fragment in ["sig", "sign", "auth_key", "item_id"] {
            precondition(!TracePrivacy.text("failed \(fragment)=OMIT").contains("OMIT"))
        }
        precondition(!TracePrivacy.text("redirect #!/article/OMIT").contains("OMIT"))
        let unsafe:[String:Any]=[
            "success":false,"code":"-8","message":"permission denied sig=OMIT",
            "reason":"redirect #/story/OMIT","status":"OMIT","error_description":"unknown user OMIT",
            "error":["detail":"https%253A%252F%252Fexample.org%252Fwatch%253Fsig%253DOMIT","msg":"OMIT"]
        ]
        let hidden=TracePrivacy.response(try JSONSerialization.data(withJSONObject:unsafe),mime:"application/json")
        precondition(hidden["server.code"]=="-8" && hidden["server.success"]=="0")
        precondition(hidden["server.message"]=="permission denied" && hidden["server.msg"] != nil)
        precondition(hidden["server.detail"] != nil && !hidden.values.joined().contains("OMIT"))
        let transport=NSError(domain:NSURLErrorDomain,code:-1001,userInfo:[
            NSLocalizedDescriptionKey:"Operation timed out sig=OMIT",
            NSLocalizedFailureReasonErrorKey:"sign=OMIT", NSDebugDescriptionErrorKey:"auth_key=OMIT"])
        let details=RequestTrace.error(transport)
        precondition(details["error.message"]=="timed out" && details["error.code"]=="-1001")
        precondition(!details.values.joined().contains("OMIT"))
        let blocked=URL(string:"https://example.org/404?error_code=300031&redirectPath=OMIT&error_msg=当前笔记暂时无法浏览%20OMIT")!
        let redirect=RequestTrace.http(request,HTTPURLResponse(url:blocked,statusCode:200,httpVersion:"1.1",headerFields:["Content-Type":"text/html"])!)
        precondition(redirect["server.error_code"]=="300031" && redirect["final.route"]=="/404" && redirect["landing"]=="error")
        precondition(redirect["server.message"]=="当前笔记暂时无法浏览" && !redirect.values.joined().contains("OMIT"))
        precondition(TracePrivacy.landing(media,media).isEmpty)
        let cause=NSError(domain:NSPOSIXErrorDomain,code:60,userInfo:[NSLocalizedDescriptionKey:"https://media.example.org/OMIT"])
        let err=NSError(domain:NSURLErrorDomain,code:-1001,userInfo:[NSUnderlyingErrorKey:cause])
        let chain=RequestTrace.error(err)
        precondition(chain["error.code"]=="-1001" && chain["cause1.code"]=="60" && !chain.values.joined().contains("OMIT"))
        let legacy=Data(#"{"id":"12345678-0123-0123-0123-123456789ABC","date":0,"event":"failed","code":-1001}"#.utf8)
        let old=try JSONDecoder().decode(DiagnosticEntry.self,from:legacy)
        precondition(old.code == -1001 && old.fields==nil && old.event.isProblem)
        // A later process receives the report. Match by the reported build,
        // PID and incident interval and preserve the report in the result.
        func entry(_ event:String,_ date:Double,_ pid:Int,_ build:String,_ meta:[String:String])throws->DiagnosticEntry {
            let object:[String:Any]=["id":UUID().uuidString,"event":event,"date":date,"processID":pid,"build":build,"fields":meta]
            return try JSONDecoder().decode(DiagnosticEntry.self,from:JSONSerialization.data(withJSONObject:object))
        }
        let report=try entry("crash",86400,812,"new",["producer":"MetricKit","process_id":"400","build":"old",
            "report_start":"2001-01-01T00:02:00.000Z","report_end":"2001-01-01T00:02:03.000Z"])
        let exported=DiagnosticLog.report([report])
        let legacyJSON=String(decoding:try DiagnosticLog.jsonLines([report]),as:UTF8.self)
        precondition(exported.contains("event_prefix="+String(report.id.uuidString.prefix(18))))
        precondition(!exported.contains(report.id.uuidString) && legacyJSON.contains(report.id.uuidString))
        let window=DiagnosticContext(report)
        let rows=try [entry("request",60,400,"old",[:]),entry("transportError",133,400,"old",[:]),
                      entry("operation",59,400,"old",[:]),entry("request",134,400,"old",[:]),
                      entry("operation",70,812,"old",[:]),entry("operation",70,400,"new",[:]),report]
        precondition(rows.filter{window.includes($0)}.map{$0.event} == [.request,.transportError,.crash])
        print("PASS: diagnostic metadata, header and path privacy, nested error causes, old log decoding")
    }
}
