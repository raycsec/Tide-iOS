import Foundation

extension Transfer {
    var traceFields:[String:String] {
        var values=RequestTrace.media(asset)
        values["platform"]=site.rawValue
        values["retry_limit"]=String(retries)
        values["backup"]=String(usedBackup)
        values["target"]=album ? "photos":"downloads"
        values["saved"]=String(saved)
        values["track"]=isSecond ? (asset.kind == .live ? "motion":"audio"):"main"
        values["handoffs"]=String(handoffs ?? 0)
        values["parts"]=String(taskIDs?.count ?? 0)
        values["stage"]=phase.rawValue
        if let diagnostic,!diagnostic.isEmpty {values["failure"]=TracePrivacy.text(diagnostic)}
        if !message.isEmpty {values["outcome"]=TracePrivacy.text(message)}
        return values
    }
}

/// No task, payload, absolute URL, or credentials survive inside the trace.
/// URLSession may return the metrics after the row starts its next attempt.
final class TransferTrace {
    let transfer:UUID
    let trace:UUID?
    let attempt:Int
    let start:TimeInterval
    let info:[String:String]
    init(_ item:Transfer,task:URLSessionTask,stage:String,part:Int?,retry:Int?=nil) {
        transfer=item.id
        trace=item.traceID
        attempt=(retry ?? item.attempt)+1
        start=RequestTrace.now
        var fields=[
            "stage":stage,"platform":item.site.rawValue,"media":item.asset.kind.rawValue,
            "session":item.session==Space.shareID ? "share":"app",
            "task_id":String(task.taskIdentifier),
            "request_id":String((task.taskDescription ?? item.generation.uuidString).prefix(8))+"-"+String(task.taskIdentifier),
            "candidate":String(max(0,item.attempt-item.retries)+1)
        ]
        if let part {fields["part"]=String(part)}
        if let date=task.earliestBeginDate {fields["delay_ms"]=String(max(0,Int(date.timeIntervalSinceNow*1000)))}
        info=fields
    }
    func log(_ event:DiagnosticEvent,task:URLSessionTask,more:[String:String]=[:],code:Int?=nil) {
        guard DiagnosticLog.isEnabled else{return}
        var fields=info
        fields.merge(RequestTrace.http(task.originalRequest,task.response)){$1}
        fields.merge(more){$1}
        fields["expected"]=String(task.countOfBytesExpectedToReceive)
        let http=(task.response as? HTTPURLResponse)?.statusCode
        DiagnosticLog.record(event,task:transfer,bytes:task.countOfBytesReceived,attempt:attempt,
            code:code ?? http,elapsedMS:RequestTrace.elapsed(start),trace:trace,fields:fields)
    }
    func received(_ task:URLSessionDownloadTask,location:URL) {
        guard DiagnosticLog.isEnabled else{return}
        let response=task.response as? HTTPURLResponse
        let success=(200..<300).contains(response?.statusCode ?? 0)
        let mime=response?.mimeType ?? ""
        var more=[String:String]()
        if let bytes=try? location.resourceValues(forKeys:[.fileSizeKey]).fileSize {
            more["file_bytes"]=String(bytes)
        }
        // The temporary file exists only during this callback. Read a
        // bounded prefix solely for error pages in place of a media file.
        if (!success || mime.contains("html") || mime.contains("json")),
           (mime.contains("json") || mime.hasPrefix("text/")),
           let file=try? FileHandle(forReadingFrom:location) {
            defer {try? file.close()}
            if let data=try? file.read(upToCount:8192) {more.merge(TracePrivacy.response(data,mime:mime)){$1}}
        }
        log(success ? .response:.httpFailure,task:task,more:more)
    }
    func metrics(_ task:URLSessionTask,values:URLSessionTaskMetrics) {
        guard DiagnosticLog.isEnabled else{return}
        var fields=info
        fields["redirects"]=String(values.redirectCount)
        fields["transactions"]=String(values.transactionMetrics.count)
        let total=Int(values.taskInterval.duration*1000)
        for (i,tx) in values.transactionMetrics.suffix(6).enumerated() {
            var summary=fields
            summary["transaction"]=String(i+max(0,values.transactionMetrics.count-6))
            summary.merge(RequestTrace.http(tx.request,tx.response)){$1}
            func duration(_ name:String,_ start:Date?,_ end:Date?) {
                if let start,let end,end>=start {summary[name+"_ms"]=String(Int((end.timeIntervalSince(start)*1000).rounded()))}
            }
            duration("dns",tx.domainLookupStartDate,tx.domainLookupEndDate)
            duration("connect",tx.connectStartDate,tx.connectEndDate)
            duration("tls",tx.secureConnectionStartDate,tx.secureConnectionEndDate)
            duration("ttfb",tx.requestStartDate,tx.responseStartDate)
            duration("download",tx.responseStartDate,tx.responseEndDate)
            duration("before_request",values.taskInterval.start,tx.requestStartDate)
            summary["protocol"]=tx.networkProtocolName ?? "unknown"
            summary["reused"]=String(tx.isReusedConnection)
            summary["cellular"]=String(tx.isCellular)
            summary["constrained"]=String(tx.isConstrained)
            summary["expensive"]=String(tx.isExpensive)
            summary["fetch_type"]=String(tx.resourceFetchType.rawValue)
            DiagnosticLog.record(.metrics,task:transfer,bytes:tx.countOfResponseBodyBytesReceived,attempt:attempt,
                code:(tx.response as? HTTPURLResponse)?.statusCode,elapsedMS:total,trace:trace,fields:summary)
        }
        if values.transactionMetrics.isEmpty {log(.metrics,task:task,more:fields)}
    }
}

extension Transfers {
    func traceStart(_ item:Transfer,_ task:URLSessionTask,stage:String,part:Int?=nil,retry:Int?=nil) {
        guard DiagnosticLog.isEnabled else{return}
        let trace=TransferTrace(item,task:task,stage:stage,part:part,retry:retry)
        requestTraces.setObject(trace,forKey:task)
        trace.log(.request,task:task)
    }
    func requestTrace(_ task:URLSessionTask,for item:Transfer)->TransferTrace? {
        guard DiagnosticLog.isEnabled else{return nil}
        if let restored=requestTraces.object(forKey:task) {return restored}
        let trace=TransferTrace(item,task:task,stage:"download.restored",part:segment(task))
        requestTraces.setObject(trace,forKey:task)
        return trace
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didFinishCollecting metrics:URLSessionTaskMetrics) {
        guard DiagnosticLog.isEnabled else{return}
        let trace=requestTraces.object(forKey:task) ?? row(task,in:session).flatMap{requestTrace(task,for:$0)}
        trace?.metrics(task,values:metrics)
    }
}
