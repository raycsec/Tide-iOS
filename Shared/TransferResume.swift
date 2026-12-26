import Foundation

extension Transfer {
    var canPause:Bool {phase == .running}
    var canResume:Bool {phase == .paused}
    var savedProgress:Double {
        guard let plan,plan.total>0 else{return isSecond ? 0.55:companionProgress}
        return Double(plan.savedBytes)/Double(plan.total)*(dual ? 0.55:0.95)+companionProgress
    }
}

extension Transfers {
    func pause(_ item:Transfer){
        guard var t=transfer(item.id,generation:item.generation),t.canPause else{return}
        t.phase = .paused
        t.message=tr("已暂停")
        if t.isStream {
            if let work=streamWork[t.id] {
                t.recordBytes(work.bytes,secondary:false)
                t.progress=work.progress
            }
            stopTasks(t)
            dropStream(t,files:false)
            t.generation=UUID();t.taskIDs=nil
            put(t);return
        }
        if t.plan != nil {
            // Invalidating the generation discards late completions from old parts.
            stopTasks(t)
            if t.companion?.pending==true {cancelCompanion(t);t.companion=nil}
            if t.companion==nil {t.recordBytes(0,secondary:true)}
            t.recordBytes(t.plan?.savedBytes ?? 0,secondary:false)
            t.generation=UUID()
            t.progress=t.savedProgress
        }
        put(t)
        if t.plan==nil {suspendPausedTasks(in:t.session)}
    }

    /// Keep partial files and authenticated requests inside URLSession. Do not
    /// serialize opaque resume data or Cookie headers in the shared container.
    func suspendPausedTasks(in name:String){
        session(name).getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard let self else{return}
                let paused=self.rows.filter{$0.session==name && $0.canResume && $0.plan==nil}
                let ids=Set(paused.map{$0.generation.uuidString}+paused.compactMap{$0.companion?.generation.uuidString})
                for task in tasks where task.state == .running {
                    if let tag=TransferRecovery.tag(for:task,among:paused),ids.contains(String(tag.prefix(36))) {task.suspend()}
                }
            }
        }
    }

    // A paused duplicate does not choose which original the user resumes.
    // Reserve each live rendition once, in the order of this selection.
    func resume(_ selection:[Transfer], blocked:()->Void) {
        guard !selection.isEmpty else{return}
        var occupied=Set(rows.lazy.filter(\.active).map(\.submissionIdentity))
        var skipped=false
        for item in selection {
            guard let current=transfer(item.id,generation:item.generation),current.canResume else{continue}
            guard occupied.insert(current.submissionIdentity).inserted else{skipped=true;continue}
            resumeSelected(current)
        }
        if skipped {blocked()}
    }

    private func resumeSelected(_ item:Transfer){
        var t=item
        DiagnosticLog.record(.resumed,task:t.id,bytes:t.receivedBytes,trace:t.traceID)
        t.handoffs=nil
        #if MAIN_APP
        liveDownloads.include(&t)
        ContinuedDownloads.shared.track([t], activity:liveDownloads, title:t.title)
        #else
        t.liveBatch=UUID()
        #endif
        if t.isStream || t.plan != nil {t.session=Space.own}
        notices.prepare(&t,replacing:item)
        offer(t,action:.resume)
    }

    func resumeAdmitted(_ item:Transfer){
        guard DownloadBudget.permitsWrite(0,at:Space.root) else{stopForBudget(item,failure:.space);return}
        var t=item
        if t.isStream {t.session=Space.own;startStream(t);return}
        if t.plan != nil {
            t.session=Space.own
            restoreParts(t)
            return
        }
        t.phase = .waiting
        t.message=tr("继续下载")
        guard put(t) else{return}
        let id=t.id,generation=t.generation
        session(t.session).getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard let self,var latest=self.transfer(id,generation:generation),latest.phase == .waiting,!latest.pendingAdmission else{return}
                let live=tasks.filter{$0.state == .suspended || $0.state == .running}
                let sibling=live.first(where:{latest.ownsCompanion($0)})
                if latest.companion?.pending==true && sibling==nil {latest.companion=nil}
                if let task=live.first(where:{TransferRecovery.tag(for:$0,among:[latest])?.hasPrefix(generation.uuidString)==true}) {
                    latest.phase = .running
                    let replacement=self.prepareCompanion(&latest)
                    guard self.put(latest) else{replacement?.cancel();return}
                    if task.state == .suspended {task.resume()}
                    if sibling?.state == .suspended {sibling?.resume()}
                    replacement?.resume()
                } else {
                    // iOS may discard an old task. Only restart its current track.
                    self.stopTasks(latest)
                    if latest.session != Space.own,sibling != nil {
                        sibling?.cancel()
                        latest.companion=nil
                    }else if sibling?.state == .suspended {sibling?.resume()}
                    if latest.session != Space.own,latest.resultOwnerIsShare == nil {
                        latest.resultOwnerIsShare = latest.session == Space.shareID
                    }
                    latest.session=Space.own
                    self.restartTrack(latest)
                }
            }
        }
    }

    func restartTrack(_ item:Transfer){
        var t=item
        let local=FileManager.default.fileExists(atPath:t.primary.path)
        if local && (!t.dual || FileManager.default.fileExists(atPath:t.secondary.path)){
            cancelCompanion(t)
            t.companion=nil
            finish(t)
            return
        }
        if local && t.dual && !t.isSecond {advance(t);return}
        if t.dual {
            let second=local
            if second != t.isSecond {t.attempt=0}
            t.isSecond=second
        }
        t.progress=t.isSecond ? 0.55:t.companionProgress
        start(t)
    }

    func restoreParts(_ item:Transfer){
        guard let plan=item.plan else{return}
        stopTasks(item)
        var pending=item
        pending.generation=UUID()
        pending.taskIDs=nil
        pending.phase = .waiting
        pending.recordBytes(plan.savedBytes,secondary:false)
        let partner=prepareCompanion(&pending)
        pending.progress=pending.savedProgress
        pending.message=tr("校验分段")
        guard put(pending) else{partner?.cancel();return}
        partner?.resume()
        let folder=pending.folder,id=pending.id,token=pending.generation,name=pending.session
        // A failed segment may be the final background delegate event. Keep
        // the event completion until the replacement requests are scheduled.
        pendingValidation[token]=name
        Task {
            defer {pendingValidation[token]=nil;release(name)}
            let checked=await Task.detached(priority:.utility){plan.validatedForResume(at:folder)}.value
            guard var t=transfer(id,generation:token),t.phase == .waiting else{return}
            guard let checked else{fallback(t);return}
            t.plan=checked
            t.phase = .running
            t.message=fmt("并行下载 · %ld 路",checked.lanes)
            guard put(t) else{return}
            requestRemaining(t)
        }
    }

    func segmentInterrupted(_ item:Transfer,reason:String){
        var t=item
        if t.attempt<t.retries {
            t.attempt+=1
            DiagnosticLog.record(.retry,task:t.id,bytes:t.receivedBytes,attempt:t.attempt,code:t.responseIssueCode,trace:t.traceID,fields:t.traceFields)
            restoreParts(t)
        } else if t.attempt+1<t.retries+t.urls.count {
            // A different URL may describe a different rendition.
            stopTasks(t);clearParts(t);t.plan=nil
            error(t,reason)
        } else {
            stopTasks(t)
            t.progress=t.savedProgress
            fail(t,reason)
        }
    }
}
