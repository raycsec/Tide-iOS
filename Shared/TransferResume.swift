import Foundation

extension Transfer {
    var canPause:Bool {phase == .running}
    var canResume:Bool {phase == .paused}
    var savedProgress:Double {
        guard let plan,plan.total>0 else{return isSecond ? 0.55:0}
        return Double(plan.savedBytes)/Double(plan.total)*(dual ? 0.55:0.95)
    }
}

extension Transfers {
    func pause(_ item:Transfer){
        guard var t=rows.first(where:{$0.id==item.id && $0.generation==item.generation && $0.canPause}) else{return}
        t.phase = .paused
        t.message=tr("已暂停")
        if t.plan != nil {
            // Invalidating the generation discards late completions from old parts.
            stopTasks(t)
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
                let ids=Set(self.rows.filter{$0.session==name && $0.canResume && $0.plan==nil}.map{$0.generation.uuidString})
                for task in tasks where task.state == .running {
                    if let tag=task.taskDescription,ids.contains(String(tag.prefix(36))) {task.suspend()}
                }
            }
        }
    }

    func resume(_ item:Transfer){
        guard var t=rows.first(where:{$0.id==item.id && $0.generation==item.generation && $0.canResume}) else{return}
        t.handoffs=nil
        batch.insert(t.id)
        beginActivity(t.title)
        if t.plan != nil {
            t.session=Space.own
            restoreParts(t)
            return
        }
        t.phase = .waiting
        t.message=tr("继续下载")
        put(t)
        let id=t.id,generation=t.generation
        session(t.session).getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard let self,var latest=self.rows.first(where:{$0.id==id && $0.generation==generation && $0.phase == .waiting}) else{return}
                if let task=tasks.first(where:{$0.taskDescription?.hasPrefix(generation.uuidString)==true && ($0.state == .suspended || $0.state == .running)}) {
                    latest.phase = .running
                    self.put(latest)
                    if task.state == .suspended {task.resume()}
                } else {
                    // iOS may discard an old task. Only restart its current track.
                    self.stopTasks(latest)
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
            finish(t)
            return
        }
        if t.dual {
            let second=local
            if second != t.isSecond {t.attempt=0}
            t.isSecond=second
        }
        t.progress=t.isSecond ? 0.55:0
        start(t)
    }

    func restoreParts(_ item:Transfer){
        guard let plan=item.plan else{return}
        stopTasks(item)
        var pending=item
        pending.generation=UUID()
        pending.taskIDs=nil
        pending.phase = .waiting
        pending.progress=pending.savedProgress
        pending.message=tr("校验分段")
        put(pending)
        let folder=pending.folder,id=pending.id,token=pending.generation,name=pending.session
        // A failed segment may be the final background delegate event. Keep
        // the event completion until the replacement requests are scheduled.
        pendingValidation[token]=name
        Task {
            defer {pendingValidation[token]=nil;release(name)}
            let checked=await Task.detached(priority:.utility){plan.validatedForResume(at:folder)}.value
            guard var t=rows.first(where:{$0.id==id && $0.generation==token && $0.phase == .waiting}) else{return}
            guard let checked else{fallback(t);return}
            t.plan=checked
            t.phase = .running
            t.message=fmt("并行下载 · %ld 路",checked.pieces.count-1)
            put(t)
            requestRemaining(t)
        }
    }

    func segmentInterrupted(_ item:Transfer,reason:String){
        var t=item
        if t.attempt<t.retries {
            t.attempt+=1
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
