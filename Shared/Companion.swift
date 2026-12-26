import Foundation

/// The second track has its own tag and task ID until it becomes the active
/// track. The URL and any authentication remain with the normal media request.
struct CompanionTrack:Codable {
    let generation:UUID
    let taskID:Int
    var fraction:Double=0
    var saved=false
    var failure:String?
    var networkCode:Int?
    var responseCode:Int?
    var pending:Bool {!saved && failure==nil}
}

extension Transfer {
    var companionURL:URL? {
        guard dual,!isSecond else{return nil}
        return asset.kind == .live ? asset.motion.first:asset.audio.first
    }
    var companionProgress:Double {(companion?.fraction ?? 0)*0.4}
    func ownsCompanion(_ task:URLSessionTask)->Bool {
        guard let companion,companion.pending,companion.taskID==task.taskIdentifier else{return false}
        if let tag=task.taskDescription,!tag.isEmpty {return tag==companion.generation.uuidString}
        guard let url=companionURL else{return false}
        return task.originalRequest?.url==url
    }
}

extension Transfers {
    /// Register both requests before resuming. In particular, do not wait for
    /// the first foreground request to complete before scheduling its sibling.
    func prepareCompanion(_ item:inout Transfer)->URLSessionDownloadTask? {
        guard let url=item.companionURL else{return nil}
        // The main file may be assembling while the companion finishes.
        if let old=item.companion,
           let latest=transfer(item.id),latest.companion?.generation==old.generation {
            item.companion=latest.companion
        }
        guard item.companion==nil,!FileManager.default.fileExists(atPath:item.secondary.path) else{return nil}
        item.recordBytes(0,secondary:true)
        var request=Resolver.request(url,site:item.site)
        request.timeoutInterval=TransferRecovery.requestTimeout
        let task=session(item.session).downloadTask(with:request)
        configure(task,request:request,expected:SizeHeader.declared(url))
        let token=UUID()
        task.taskDescription=token.uuidString
        item.companion=CompanionTrack(generation:token,taskID:task.taskIdentifier)
        traceStart(item,task,stage:item.asset.kind == .live ? "download.motion":"download.audio")
        return task
    }

    func cancelCompanion(_ item:Transfer) {
        guard item.companion?.pending==true else{return}
        session(item.session).getAllTasks {tasks in
            tasks.filter{item.ownsCompanion($0)}.forEach{$0.cancel()}
        }
    }

    func companionProgress(_ item:Transfer,fraction:Double,saved:Bool=false){
        var t=item
        let delta=fraction-(t.companion?.fraction ?? 0)
        guard saved || delta>=0.01 else{return}
        t.progress=min(0.95,t.progress+max(0,delta)*0.4)
        t.companion?.fraction=fraction
        t.companion?.saved=saved
        put(t,persist:saved)
    }

    func companionFailed(_ item:Transfer,reason:String,network:URLError?=nil){
        var t=item
        noteWaiting(t,code:t.responseIssueCode)
        t.diagnostic=tr(reason)
        t.progress=max(0,t.progress-t.companionProgress)
        t.companion?.fraction=0
        t.companion?.failure=reason
        t.companion?.networkCode=network?.code.rawValue
        t.companion?.responseCode=t.responseIssueCode
        put(t)
    }

    /// Called exactly once when the primary track is ready. An early sibling
    /// failure consumes the first attempt, just as in a serial transfer.
    func takeCompanion(_ original:Transfer){
        var t=original
        let current=transfer(t.id,generation:t.generation)
        let partner=current?.companion ?? t.companion
        // The second track may have advanced while the first was assembling.
        if let current {
            if let bytes=current.secondaryBytes {
                t.recordBytes(bytes,secondary:true,unknown:current.secondaryUnknown==true)
                t.secondaryTotalBytes=current.secondaryTotalBytes
            }
            t.diagnostic=current.diagnostic ?? t.diagnostic
        }
        t.isSecond=true;t.attempt=0;t.progress=0.55;t.companion=nil
        if FileManager.default.fileExists(atPath:t.secondary.path) {
            finish(t)
            return
        }
        guard let partner,!partner.saved else{start(t);return}
        // No retagging of an in-flight task: pending delegate messages will
        // now match the primary row under the same URLSession task identity.
        t.generation=partner.generation
        t.taskIDs=[-1:partner.taskID]
        t.phase = .running
        t.progress+=partner.fraction*0.4
        t.message=t.asset.kind == .live ? tr("实况视频"):tr("音轨")
        if let reason=partner.failure {
            t.responseIssueCode=partner.responseCode ?? partner.networkCode
            if let code=partner.networkCode {
                guard put(t) else{return}
                if handleInterruption(NSError(domain:NSURLErrorDomain,code:code),item:t) {return}
            }
            error(t,reason)
            return
        }
        guard put(t) else{return}
        // A suspended app may have lost the companion after its original
        // handoff. Confirm its presence before scheduling any replacement.
        checkTransfers(in:t.session)
    }
}
