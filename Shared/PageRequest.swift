import Foundation

/// Only the resolver's page reads use this observer. It never issues its
/// own request or reads media, account pages, cookies or response bodies
/// from authentication calls.
struct PageRequest {
    private let request:URLRequest
    private let id:String
    private let start:TimeInterval
    private let stage:String
    private let enabled:Bool
    init(_ request:URLRequest,stage:String) {
        self.request=request
        self.stage=stage
        self.start=RequestTrace.now
        enabled=RequestTrace.current != nil && DiagnosticLog.isEnabled
        id=enabled ? RequestTrace.short(UUID()):""
        guard enabled else{return}
        DiagnosticLog.record(.request,attempt:RequestTrace.attempt,fields:details())
    }
    private func details(_ reply:URLResponse?=nil)->[String:String] {
        var fields=RequestTrace.http(request,reply)
        fields["request_id"]=id
        fields["stage"]=stage
        return fields
    }
    func perform<T>(_ action:()async throws->T)async throws->T {
        do {return try await action()}
        catch {
            if enabled,!Task.isCancelled,!(error is Problem) {
                DiagnosticLog.record(.transportError,attempt:RequestTrace.attempt,code:(error as NSError).code,
                    elapsedMS:RequestTrace.elapsed(start),fields:details().merging(RequestTrace.error(error)){$1})
            }
            throw error
        }
    }
    /// The header is an early rejection hint only. Count decoded bytes too,
    /// including chunked and compressed responses without a reliable length.
    func document(_ stream: URLSession.AsyncBytes, reply: URLResponse, limit: Int,
                  tooLarge: Error, budget: WebReadBudget? = nil) async throws -> Data {
        guard limit > 0, reply.expectedContentLength <= Int64(min(limit, budget?.remaining ?? limit)) else {
            response(reply, reason: "page.limit")
            throw tooLarge
        }
        var data = Data()
        data.reserveCapacity(Int(min(256 * 1024, max(0, reply.expectedContentLength))))
        var billed = 0
        defer { if data.count > billed { _ = budget?.charge(data.count - billed) } }
        for try await byte in stream {
            guard data.count < limit else {
                response(reply, reason: "page.limit")
                throw tooLarge
            }
            data.append(byte)
            if data.count & 8191 == 0 {
                try Task.checkCancellation()
                if let budget, !budget.charge(data.count - billed) {
                    response(reply, reason: "page.budget")
                    throw tooLarge
                }
                billed = data.count
            }
        }
        if let budget, !budget.charge(data.count - billed) {
            response(reply, reason: "page.budget")
            throw tooLarge
        }
        billed = data.count
        try Task.checkCancellation()
        response(reply, body: data)
        return data
    }

    func reject(_ reply:URLResponse,from stream:URLSession.AsyncBytes)async {
        guard enabled,DiagnosticLog.isEnabled else{return}
        let mime=reply.mimeType?.lowercased() ?? ""
        var sample=Data()
        // Error responses also arrive chunked. Bound time and bytes, and
        // only cancel a request already rejected by the resolver.
        if reply.expectedContentLength != 0,mime.contains("json") || mime.hasPrefix("text/") {
            let task=stream.task
            let deadline=Task {
                do {try await Task.sleep(for:.milliseconds(400))} catch {return}
                if !Task.isCancelled {task.cancel()}
            }
            defer {deadline.cancel()}
            do {
                for try await b in stream {
                    sample.append(b)
                    if sample.count>=8192 || b==10 && mime.contains("text/plain") {break}
                }
            }catch{}
        }
        response(reply,body:sample)
    }
    func response(_ reply:URLResponse,body:Data=Data(),reason:String?=nil) {
        guard enabled,DiagnosticLog.isEnabled else{return}
        let status=(reply as? HTTPURLResponse)?.statusCode ?? 0
        let ok=(200..<300).contains(status)
        let mime=reply.mimeType ?? ""
        var fields=details(reply)
        var apiError=false
        if !ok || (body.count<=8192 && (mime.contains("json") || body.first==123)) {
            let sample=TracePrivacy.response(body,mime:mime)
            let codeKeys=["server.code","server.errno","server.errcode","server.error_code","server.status_code"]
            let negative=codeKeys.compactMap{sample[$0].flatMap(Int.init)}.contains{n in n<0 || n>=400}
            let hasMessage=sample["server.error"] != nil || sample["server.msg"] != nil || sample["server.message"] != nil
            let nonzero=codeKeys.compactMap{sample[$0].flatMap(Int.init)}.contains{![0,200].contains($0)}
            let failed=sample["server.success"].map{["false","0"].contains($0.lowercased())} ?? false
            apiError=ok && (failed || negative || (nonzero && hasMessage && sample["server.success"]==nil))
            for (k,v) in sample where !ok || apiError || codeKeys.contains(k) || k=="server.status" || k=="server.success" {fields[k]=v}
        }
        if ok && mime.contains("html") {
            if let landing=fields["landing"] {
                apiError=true
                fields["reason"]="redirect."+landing
                if fields["server.message"]==nil {
                    fields["server.message"]=TracePrivacy.response(body,mime:mime,allowJSON:false)["server.message"]
                }
            }
            let prefix=String(decoding:body.prefix(131072),as:UTF8.self)
            let markers=["__INITIAL_STATE__","__NEXT_DATA__","RENDER_DATA","og:image","og:video","ytInitialPlayerResponse","__playinfo__","__INITIAL_SSR_STATE__","window._ROUTER_DATA","<video","<img"]
            fields["markers"]=markers.filter{prefix.contains($0)}.joined(separator:",")
        }
        if let reason {fields["failure"]=reason}
        let event:DiagnosticEvent = !ok ? .httpFailure : apiError ? .apiFailure : reason == nil ? .response:.decodingError
        DiagnosticLog.record(event,bytes:Int64(body.count),
                             attempt:RequestTrace.attempt,code:status,elapsedMS:RequestTrace.elapsed(start),fields:fields)
    }
}
