import Foundation

/// A task may already be held by the system, including while suspended,
/// waiting for connectivity or delivering its completion delegate messages.
enum TransferRecovery {
    static let requestTimeout:TimeInterval=120
    static let maxHandoffs=2
    /// A system task can have reached .completed while its file delivery is
    /// still queued. Keep the exact task identity and progress evidence separate
    /// from a successful file validation or Photos import.
    struct Sample {
        let state:URLSessionTask.State
        let received:Int64
        let expected:Int64
        let status:Int?
        let error:Int?
        init(_ task:URLSessionTask){
            self.init(state:task.state,received:task.countOfBytesReceived,expected:task.countOfBytesExpectedToReceive,
                      status:(task.response as? HTTPURLResponse)?.statusCode,error:task.error.map{($0 as NSError).code})
        }
        init(state:URLSessionTask.State,received:Int64,expected:Int64,status:Int?,error:Int?){
            self.state=state;self.received=received;self.expected=expected;self.status=status;self.error=error
        }
        var pendingFile:Bool {
            guard state == .completed, error == nil, received>0, let status else{return false}
            return (200..<300).contains(status) && status != 204
        }
        var canShowProgress:Bool {state == .running || pendingFile}
        var label:String {
            switch state {
            case .running:return "running"
            case .suspended:return "suspended"
            case .canceling:return "canceling"
            case .completed:return "completed"
            @unknown default:return "unknown"
            }
        }
        func record(_ item:Transfer,owner:Owner,taskID:Int,pass:Int,started:TimeInterval,baseline:TimeInterval){
            guard DiagnosticLog.isEnabled else{return}
            let generation=RequestTrace.short(owner.generation)
            var fields:[String:String]=[
                "operation":"background.system_task","snapshot":String(pass),"system_state":label,
                "system_received_bytes":String(received),"system_expected_bytes":String(expected),
                "app_bytes":String(item.receivedBytes ?? 0),"awaiting_file":String(pendingFile),
                "task_id":String(taskID),"generation_id":generation,"request_id":generation+"-"+String(taskID),
                "session":item.session==Space.shareID ? "share":"app",
                "inventory_ms":String(RequestTrace.elapsed(started)),"app_sample_age_ms":String(RequestTrace.elapsed(baseline))
            ]
            if let error {fields["system_error_code"]=String(error)}
            if let status {fields["status"]=String(status)}
            if owner.part>=0 {fields["part"]=String(owner.part)}
            fields["track"]=owner.generation==item.generation ? (item.isSecond ? "secondary":"main"):"companion"
            DiagnosticLog.record(.operation,task:item.id,bytes:received,attempt:item.attempt,code:error ?? status,
                                 elapsedMS:item.elapsedMS,trace:item.traceID,fields:fields)
        }
    }
    struct Owner:Sendable {
        let index:Int
        let generation:UUID
        let part:Int
        var tag:String {generation.uuidString+(part<0 ? "":":\(part)")}
    }
    static func owners(_ items:[Transfer])->[Int:Owner] {
        var ids=[Int:Owner]()
        for (index,item) in items.enumerated(){
            for (part,id) in item.taskIDs ?? [:] {ids[id]=Owner(index:index,generation:item.generation,part:part)}
            if let companion=item.companion,companion.pending {
                ids[companion.taskID]=Owner(index:index,generation:companion.generation,part:-1)
            }
        }
        return ids
    }

    static func missing(in item:Transfer,held:Set<String>)->[Int] {
        guard item.phase == .running || item.phase == .waiting else{return []}
        let prefix=item.generation.uuidString
        if let plan=item.plan {
            return plan.remaining.filter{!held.contains(prefix+":\($0)")}
        }
        return held.contains(prefix) || held.contains(prefix+":0") ? []:[-1]
    }

    static func tag(for task:URLSessionTask,among items:[Transfer])->String? {
        if let tag=task.taskDescription,!tag.isEmpty {return tag}
        // Recover only from the session's own persisted task IDs. A URL by
        // itself cannot distinguish two versions or two explicit downloads.
        guard let url=task.originalRequest?.url else{return nil}
        if let track=items.first(where:{$0.ownsCompanion(task)})?.companion {
            return track.generation.uuidString
        }
        for item in items where item.urls.contains(url) || item.isStream {
            if let part=item.taskIDs?.first(where:{$0.value==task.taskIdentifier})?.key {
                return item.generation.uuidString+(part<0 ? "":":\(part)")
            }
        }
        return nil
    }
}

extension Transfers {
    func row(_ task:URLSessionTask,in session:URLSession)->Transfer? {
        let name=session.configuration.identifier ?? Space.own
        guard sessions[name] === session else{return nil}
        if task.taskDescription?.isEmpty != false {
            task.taskDescription=TransferRecovery.tag(for:task,among:rows.filter{$0.session==name && $0.active})
        }
        guard let ref=task.taskDescription,
              let generation=UUID(uuidString:String(ref.prefix(36))),
              let item=callbackTransfer(generation:generation),item.session==name else{return nil}
        guard !item.pendingAdmission else{return nil}
        if item.ownsCompanion(task) {return item}
        // A tag belonging to the other track must never pass as a main task.
        guard item.phase == .running,item.generation==generation else{return nil}
        let index=segment(task) ?? -1
        if item.isStream && item.taskIDs?[index] != task.taskIdentifier {return nil}
        if let expected=item.taskIDs?[index],expected != task.taskIdentifier {return nil}
        return item
    }

    private func inventory(_ channel:URLSession,items:[Transfer],owners:[Int:TransferRecovery.Owner],pass:Int,baseline:TimeInterval)async->Set<String>? {
        let started=RequestTrace.now
        return await withCheckedContinuation { continuation in
            channel.getAllTasks { tasks in
                var held=Set<String>()
                for task in tasks {
                    let sample=TransferRecovery.Sample(task)
                    guard let tag=TransferRecovery.tag(for:task,among:items) else{
                        if sample.state == .completed {continue}
                        // An unknown system task could still belong to this batch.
                        continuation.resume(returning:nil)
                        return
                    }
                    if let owner=owners[task.taskIdentifier],owner.tag==tag {
                        let item=items[owner.index]
                        if sample.state == .completed || (item.receivedBytes ?? 0)==0 || pass==2 {
                            sample.record(item,owner:owner,taskID:task.taskIdentifier,pass:pass,started:started,baseline:baseline)
                        }
                        if sample.pendingFile {held.insert(tag)}
                    }
                    if sample.state != .completed {held.insert(tag)}
                }
                continuation.resume(returning:held)
            }
        }
    }

    func checkTransfers(in name:String,afterLaunch:Bool=false,verifyDrift:Bool=true,only:Set<UUID>?=nil) {
        guard let channel=sessions[name] else{return}
        let baseline=RequestTrace.now
        let snapshot=rows.filter{$0.session==name && !$0.pendingAdmission && ($0.phase == .running || $0.phase == .waiting) && only?.contains($0.id) != false}
        guard !snapshot.isEmpty else{return}
        guard recoveryChecks.insert(name).inserted else{
            if !afterLaunch {checkAgain.insert(name)}
            return
        }
        Task {
            var drift=false
            defer {
                recoveryChecks.remove(name)
                if checkAgain.remove(name) != nil {checkTransfers(in:name)}
                else if drift && verifyDrift {checkTransfers(in:name,verifyDrift:false,only:only)}
                release(name)
            }
            // Let cold-start delegate delivery catch up. Never infer an orphan
            // from a single list or a temporary change in task state.
            try? await Task.sleep(for:.milliseconds(afterLaunch ? 1600:120))
            guard sessions[name] === channel else{return}
            let owners=TransferRecovery.owners(snapshot)
            guard let first=await inventory(channel,items:snapshot,owners:owners,pass:1,baseline:baseline) else{
                recordUnknownInventory(snapshot,pass:1,afterLaunch:afterLaunch)
                return
            }
            try? await Task.sleep(for:.milliseconds(afterLaunch ? 600:240))
            guard let second=await inventory(channel,items:snapshot,owners:owners,pass:2,baseline:baseline) else{
                recordUnknownInventory(snapshot,pass:2,afterLaunch:afterLaunch)
                return
            }
            guard sessions[name] === channel else{return}
            let held=first.union(second)
            for old in snapshot {
                guard let item=transfer(old.id),item.generation==old.generation,item.session==name,
                      !item.pendingAdmission,item.phase == .running || item.phase == .waiting,
                      item.taskIDs==old.taskIDs,
                      pendingValidation[item.generation]==nil else{continue}
                if only != nil && item.lastProgressAt != old.lastProgressAt {continue}
                if item.isStream {reconcileStream(item,held:held);continue}
                if let plan=item.plan,plan.remaining.isEmpty {recoverAssembly(item);continue}
                let missing=TransferRecovery.missing(in:item,held:held)
                if !missing.isEmpty {repair(item,missing:missing)}
                else if !TransferRecovery.missing(in:item,held:second).isEmpty {drift=true}
                if afterLaunch || (item.receivedBytes ?? 0)==0 || !missing.isEmpty {
                    RequestTrace.action("background.inventory",trace:item.traceID,task:item.id,values:[
                        "generation_id":RequestTrace.short(item.generation),
                        "known":String(item.taskIDs?.count ?? 0),"missing":String(missing.count),
                        "session_first":String(first.count),"session_second":String(second.count),
                        "after_launch":String(afterLaunch),"bytes":String(item.receivedBytes ?? 0),
                        "handoffs":String(item.handoffs ?? 0)
                    ])
                }
            }
        }
    }

    private func recordUnknownInventory(_ snapshot:[Transfer],pass:Int,afterLaunch:Bool) {
        guard DiagnosticLog.isEnabled else{return}
        for item in snapshot {
            RequestTrace.action("background.inventory.inconclusive",trace:item.traceID,task:item.id,values:[
                "reason":"unidentified_system_task","snapshot":String(pass),"after_launch":String(afterLaunch),
                "generation_id":RequestTrace.short(item.generation),"action":"keep_existing_tasks"
            ])
        }
    }

    private func repair(_ item:Transfer,missing:[Int]){
        var t=item
        let network=networkInterruptions.contains(t.generation)
        let total=t.plan?.remaining.count ?? 1
        if network && t.attempt<t.retries {
            t.attempt+=1
        }else if !network && (t.handoffs ?? 0)<TransferRecovery.maxHandoffs {
            t.handoffs=(t.handoffs ?? 0)+1
        }else{
            // Allow healthy siblings to finish before surfacing an interruption.
            if missing.count<total {return}
            networkInterruptions.remove(t.generation)
            if network && t.attempt+1<t.retries+t.urls.count {
                clearParts(t);t.plan=nil
                error(t,t.diagnostic ?? tr("网络连接中断"))
            } else {
                park(t,message:"传输中断，点继续重试。")
            }
            return
        }
        networkInterruptions.remove(t.generation)
        DiagnosticLog.record(network ? .retry:.recovery,task:t.id,bytes:t.receivedBytes,
                             attempt:network ? t.attempt:t.handoffs,code:t.responseIssueCode,count:missing.count,trace:t.traceID,
                             fields:t.traceFields.merging(["reason":network ? "network_interruption":"missing_in_two_snapshots",
                                "missing_parts":missing.prefix(16).map{String($0)}.joined(separator:",")]){$1})
        if t.plan==nil {restartTrack(t)}
        else if missing.count==total {restoreParts(t)}
        else {
            for i in missing {t.plan?.pieces[i].bytes=0}
            if let plan=t.plan {t.recordBytes(plan.pieces.reduce(0){$0+$1.bytes},secondary:false)}
            t.phase = .running
            t.message=tr("恢复分段下载")
            requestRemaining(t,only:Set(missing))
        }
    }

    private func park(_ item:Transfer,message:String){
        var t=item
        if sessions[t.session] != nil {stopTasks(t);cancelCompanion(t)}
        if t.isStream {dropStream(t,files:false)}
        t.companion=nil
        t.phase = .paused
        t.generation=UUID()
        t.taskIDs=nil
        if let plan=t.plan {t.recordBytes(plan.savedBytes,secondary:false)}
        t.progress=t.savedProgress
        t.message=tr(message)
        put(t)
    }

    func handleInterruption(_ error:Error,item source:Transfer)->Bool {
        guard let problem=error as? URLError else{return false}
        var item=source
        item.diagnostic=TransferIssue.network(error)
        item.responseIssueCode=problem.code.rawValue
        switch problem.code {
        case .backgroundSessionInUseByAnotherProcess:
            noteWaiting(item,code:item.responseIssueCode)
            put(item)
            return true
        case .cancelled,.backgroundSessionWasDisconnected:
            // A user's explicit cancel/pause no longer satisfies row(_:in:).
            if problem.backgroundTaskCancelledReason == .userForceQuitApplication ||
                problem.backgroundTaskCancelledReason == .backgroundUpdatesDisabled {
                park(item,message:"后台传输已停止，点继续下载。")
                return true
            }
        case .timedOut,.networkConnectionLost,.notConnectedToInternet,.cannotConnectToHost:
            networkInterruptions.insert(item.generation)
        default:return false
        }
        var t=item
        t.message=tr("正在重新连接")
        noteWaiting(t,code:t.responseIssueCode)
        put(t)
        checkTransfers(in:t.session)
        return true
    }

    func urlSession(_ channel:URLSession,didBecomeInvalidWithError error:Error?) {
        let name=channel.configuration.identifier ?? Space.own
        guard sessions[name] === channel else{return}
        sessions[name]=nil
        releaseBudgets(in:name)
        let busy=(error as? URLError)?.code == .backgroundSessionInUseByAnotherProcess
        let affected=rows.filter{$0.session==name && $0.canPause}
        if let error {
            for var t in affected {
                t.diagnostic=TransferIssue.network(error)
                t.responseIssueCode=(error as? URLError)?.code.rawValue
                noteWaiting(t,code:t.responseIssueCode)
                put(t)
            }
        }
        if !busy && error != nil && !affected.isEmpty {
            if sessionResets.insert(name).inserted {
                _=session(name)
                checkTransfers(in:name)
            } else {
                for item in rows where item.session==name && item.canPause {park(item,message:"后台传输已停止，点继续下载。")}
            }
        }
        if callbacks[name] != nil {flushed.insert(name);release(name)}
    }
}
