import Foundation

extension Transfer {
    var traceFields:[String:String] {
        var values=RequestTrace.media(asset)
        if let linkBatch {values["batch_id"]=linkBatch}
        if let linkNumber {values["batch_index"]=String(linkNumber)}
        values["platform"]=site.rawValue
        values["retry_limit"]=String(retries)
        values["backup"]=String(usedBackup)
        values["target"]=album ? "photos":"downloads"
        values["saved"]=String(saved)
        values["track"]=isSecond ? (asset.kind == .live ? "motion":"audio"):"main"
        values["handoffs"]=String(handoffs ?? 0)
        values["parts"]=String(taskIDs?.count ?? 0)
        switch phase {
        case .waiting:values["stage"]="waiting"
        case .running:values["stage"]="running"
        case .paused:values["stage"]="paused"
        case .processing:values["stage"]="processing"
        case .finished:values["stage"]="finished"
        case .failed:values["stage"]="failed"
        case .cancelled:values["stage"]="cancelled"
        }
        if phase != .waiting || taskIDs != nil {values["generation_id"]=RequestTrace.short(generation)}
        values["progress_permille"]=String(Int(min(1,max(0,progress.isFinite ? progress:0))*1000))
        if let diagnostic,!diagnostic.isEmpty {
            // A recovered CDN/connection error must not be presented as
            // the result of a successful local save or album import.
            let recovered=phase == .finished || phase == .processing
            values[recovered ? "previous_error":"failure"]=TracePrivacy.text(diagnostic)
        }
        if phase == .finished {
            values["result"]=saved ? "photos_saved":album ? "local_saved_album_failed":"local_saved"
            values["file_extension"]=TracePrivacy.text(fileExt,limit:16)
        }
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
        // Only a UUID parsed from our own task tag may become a correlation ID.
        let generation=task.taskDescription.flatMap{UUID(uuidString:String($0.prefix(36)))} ?? item.generation
        let submission=RequestTrace.short(generation)
        var fields=[
            "stage":stage,"platform":item.site.rawValue,"media":item.asset.kind.rawValue,
            "session":item.session==Space.shareID ? "share":"app",
            "task_id":String(task.taskIdentifier),
            "generation_id":submission,"request_id":submission+"-"+String(task.taskIdentifier),
            "submission":stage=="download.restored" ? "restored":"application",
            "candidate":String(max(0,item.attempt-item.retries)+1)
        ]
        if let batch=item.linkBatch {fields["batch_id"]=batch}
        if let number=item.linkNumber {fields["batch_index"]=String(number)}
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
        let transactions=values.transactionMetrics
        for i in transactions.indices.suffix(6) {
            let tx=transactions[i]
            var summary=fields
            summary["transaction"]=String(i)
            summary["request_sent"]=String(tx.requestEndDate != nil)
            summary["response_started"]=String(tx.responseStartDate != nil)
            summary["request_header_bytes"]=String(tx.countOfRequestHeaderBytesSent)
            summary["response_header_bytes"]=String(tx.countOfResponseHeaderBytesReceived)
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
            duration("request",tx.requestStartDate,tx.requestEndDate)
            duration("fetch",tx.fetchStartDate,tx.responseEndDate)
            // Report a resend only when the same task has actually sent two
            // identical GETs with no reply to the first one. Some transports
            // expose only the last transaction. Never infer a replay then.
            if i>0,values.redirectCount==0,tx.request.httpMethod=="GET",tx.requestEndDate != nil {
                let previous=transactions[i-1]
                if previous.request.httpMethod=="GET",previous.request.url != nil,previous.request.url==tx.request.url,
                   previous.request.value(forHTTPHeaderField:"Range")==tx.request.value(forHTTPHeaderField:"Range"),
                   previous.requestEndDate != nil,previous.response==nil,previous.responseStartDate==nil,
                   previous.resourceFetchType == .networkLoad,tx.resourceFetchType == .networkLoad {
                    summary["retry_source"]="urlsession"
                    summary["prior_transaction"]=String(i-1)
                    summary["reason"]="no_response"
                    duration("retry_gap",previous.requestEndDate,tx.requestStartDate)
                    DiagnosticLog.record(.transportReplay,task:transfer,attempt:attempt,elapsedMS:total,trace:trace,fields:summary)
                }
            }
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
        // Reattaching to a daemon-owned task is not a second HTTP submission.
        trace.log(.operation,task:task,more:["operation":"background.delegate.reattached"])
        return trace
    }
    // Missing associations should remain diagnosable after a process change.
    // A stale delegate must never be used to mutate a different download.
    func unmatchedCallback(_ task:URLSessionTask,in channel:URLSession,stage:String,error:Error?=nil) {
        guard DiagnosticLog.isEnabled else{return}
        let name=channel.configuration.identifier ?? Space.own
        let generation=task.taskDescription.flatMap{UUID(uuidString:String($0.prefix(36)))}
        let item=generation.flatMap{generation in rows.first{
            $0.session==name && ($0.generation==generation || $0.companion?.generation==generation)
        }}
        var details=error.map{RequestTrace.error($0)} ?? [:]
        if let request=task.originalRequest {
            details.merge(RequestTrace.http(request,task.response)){$1}
        }
        details["operation"]="background.delegate.unmatched"
        details["stage"]=stage
        details["reason"]=sessions[name] !== channel ? "superseded_session":
            generation==nil ? "unidentified_task":item==nil ? "missing_generation":"inactive_or_replaced_task"
        details["session"]=name==Space.shareID ? "share":"app"
        details["task_id"]=String(task.taskIdentifier)
        if let generation {
            let key=RequestTrace.short(generation)
            details["generation_id"]=key
            details["request_id"]=key+"-"+String(task.taskIdentifier)
        }
        let cancelled=(error as? URLError)?.code == .cancelled
        DiagnosticLog.record(cancelled ? .operation:.operationError,task:item?.id,
            code:error.map{($0 as NSError).code},trace:item?.traceID,fields:details)
    }

    func urlSession(_ session:URLSession,task:URLSessionTask,didFinishCollecting metrics:URLSessionTaskMetrics) {
        guard DiagnosticLog.isEnabled else{return}
        let trace=requestTraces.object(forKey:task) ?? row(task,in:session).flatMap{requestTrace(task,for:$0)}
        trace?.metrics(task,values:metrics)
    }
}
