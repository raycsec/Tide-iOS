import Foundation

/// Use an allowlist of error labels. NSError text may include signed URLs,
/// local paths or account details, so it must not be stored in task history.
enum TransferIssue {
    static func network(_ error: Error) -> String {
        let label = TransferIssueLabel.network((error as? URLError)?.code)
        return label + " · " + String((error as NSError).code)
    }

    static func http(_ status: Int) -> String {
        let label = TransferIssueLabel.http(status)
        return status > 0 ? "HTTP \(status) · " + label : label
    }
}

extension Transfer {
    var elapsedMS:Int? {Int(exactly:max(0,(-created.timeIntervalSinceNow*1000).rounded()))}
    var lengthUnknown:Bool {primaryUnknown==true || secondaryUnknown==true}
    var primaryBytes:Int64 {max(0,max(0,receivedBytes ?? 0)-max(0,secondaryBytes ?? 0))}

    /// Transfer.progress weights the tracks and reserves time for merging.
    /// When both lengths are verified, every display uses the actual byte
    /// fraction. Keep the final percent until the result is safely committed.
    var visibleProgress: Double? {
        if phase == .finished { return 1 }
        guard progress.isFinite, !lengthUnknown || phase == .processing else { return nil }
        if progress > 1 { return 0.99 }
        if !lengthUnknown, let total = expectedBytes, let bytes = receivedBytes, bytes > 0 {
            guard bytes <= total else { return nil }
            return min(0.99, Double(bytes) / Double(total))
        }
        // Receiving one track tells us nothing about the eventual size
        // of its sibling. Do not promote the track weighting to a percent.
        if phase != .processing, dual, expectedBytes == nil,
           primaryTotalBytes != nil || secondaryTotalBytes != nil || plan != nil { return nil }
        return progress > 0 ? min(0.99, progress) : nil
    }

    /// Counts are absolute per logical track, never the sum of delegate deltas.
    /// Retrying a track replaces its old partial count but keeps its sibling.
    mutating func recordBytes(_ bytes:Int64,secondary:Bool,unknown:Bool=false) {
        let value=max(0,bytes)
        let other=secondary ? primaryBytes:max(0,secondaryBytes ?? 0)
        if secondary && (value==0 || unknown) {secondaryTotalBytes=nil}
        if !secondary && (value==0 || unknown) {primaryTotalBytes=nil}
        if secondary {
            secondaryBytes=value>0 ? value:nil
            secondaryUnknown=unknown && value>0
        } else {primaryUnknown=unknown && value>0}
        let amount=other+min(Int64.max-other,value)
        receivedBytes=amount>0 ? amount:nil
        if value>0 {lastProgressAt=Date()}
    }

    mutating func observe(bytes:Int64,expected:Int64,part:Int?,partner:Bool) {
        guard bytes>0 else{return}
        if let index=part,var state=plan,state.pieces.indices.contains(index),state.total>0{
            state.pieces[index].bytes=min(state.pieces[index].count,bytes)
            plan=state
            let total=state.pieces.reduce(Int64(0)){$0+min(state.total-$0,max(0,$1.bytes))}
            primaryTotalBytes=state.total
            recordBytes(total,secondary:false)
            progress=Double(total)/Double(state.total)*(dual ? 0.55:0.95)+companionProgress
            return
        }
        let known=expected>=bytes
        recordBytes(bytes,secondary:partner || isSecond,unknown:!known)
        guard known else{return}
        if partner || isSecond {secondaryTotalBytes=expected}
        else {primaryTotalBytes=expected}
        let f=min(1,Double(bytes)/Double(expected))
        if partner {
            let primary=max(0,progress-companionProgress)
            companion?.fraction=f
            progress=min(0.95,primary+companionProgress)
        } else if isSecond {progress=0.55+f*0.4}
        else {progress=f*(dual ? 0.55:0.95)+companionProgress}
    }
}

extension Transfers {
    /// The first valid byte matters even if a server omits Content-Length.
    /// After that update the UI at most five times per second per transfer.
    func reportBytes(_ source:Transfer,task:URLSessionDownloadTask,written:Int64,expected:Int64,fromSystem:Bool=false) {
        guard written>0 else{return}
        let partner=source.ownsCompanion(task)
        let index=segment(task)
        let previous:Int64
        if let index,let plan=source.plan,plan.pieces.indices.contains(index){
            previous=plan.pieces[index].bytes
        } else {previous=partner || source.isSecond ? source.secondaryBytes ?? 0:source.primaryBytes}
        guard written>previous else{return}
        if previous>0,let stamp=source.lastProgressAt,Date().timeIntervalSince(stamp)<0.2 {return}
        var length=expected
        if let response=task.response as? HTTPURLResponse {
            let type=response.mimeType?.lowercased() ?? ""
            guard (200...299).contains(response.statusCode),!type.contains("html"),
                  !type.contains("json"),!type.contains("mpegurl") else{return}
            if source.plan==nil || partner {
                // A probe's Content-Length describes its slice, not the movie.
                let encoding=response.value(forHTTPHeaderField:"Content-Encoding")?.lowercased()
                if encoding != nil && encoding != "identity" {length = -1}
                else if response.statusCode==206 {length=SizeHeader.partial(response)?.total ?? -1}
                else if length<=0 {length=SizeHeader.length(response) ?? -1}
            }
        }else if index != nil && source.plan==nil {length = -1}
        var t=source
        t.observe(bytes:written,expected:length,part:index,partner:partner)
        put(t,persist:source.receivedBytes==nil,progressOrigin:fromSystem ? "system_snapshot":"progress_callback")
    }

    /// A one-shot check for existing system tasks, never a cancellation timer.
    func reconcileStalled(){
        let now=Date()
        let candidates=rows.filter{
            !$0.pendingAdmission && ($0.phase == .running || $0.phase == .waiting) &&
            ($0.session==Space.own || callbacks[$0.session] != nil) &&
            now.timeIntervalSince($0.lastProgressAt ?? $0.created)>=8
        }
        for name in Set(candidates.map(\.session)) {
            guard let channel=sessions[name],!recoveryChecks.contains(name) else{continue}
            let ids=Set(candidates.filter{$0.session==name}.map(\.id))
            for t in candidates where t.session==name {noteWaiting(t)}
            let started=RequestTrace.now
            channel.getAllTasks { [weak self] tasks in
                Task { @MainActor in
                    guard let self,self.sessions[name] === channel else{return}
                    for case let task as URLSessionDownloadTask in tasks {
                        guard let item=self.row(task,in:channel),ids.contains(item.id) else{continue}
                        let sample=TransferRecovery.Sample(task)
                        if sample.received>0,!self.enforceBudget(item,task:task,written:sample.received,expected:sample.expected) {continue}
                        if sample.received>0,let owner=TransferRecovery.owners([item])[task.taskIdentifier] {
                            sample.record(item,owner:owner,taskID:task.taskIdentifier,pass:0,
                                          started:started,baseline:RequestTrace.now)
                        }
                        // Progress is provisional. Only the download delegate can
                        // accept the temporary file and advance to processing.
                        guard sample.canShowProgress,let http=task.response as? HTTPURLResponse,
                              (200..<300).contains(http.statusCode) else{continue}
                        let mime=http.mimeType?.lowercased() ?? ""
                        guard !mime.contains("html"),!mime.contains("json"),!mime.contains("mpegurl") else{continue}
                        if item.isStream {
                            self.streamProgress(item,task:task,bytes:sample.received,expected:sample.expected,fromSystem:true)
                        }else{
                            self.reportBytes(item,task:task,written:sample.received,expected:sample.expected,fromSystem:true)
                        }
                    }
                }
            }
            checkTransfers(in:name,only:ids)
        }
    }
}
