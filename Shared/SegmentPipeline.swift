import Foundation

extension Transfers {
    func segment(_ task:URLSessionTask)->Int? {
        let parts=task.taskDescription?.split(separator:":") ?? []
        return parts.count==2 ? Int(parts[1]):nil
    }
    func stopTasks(_ item:Transfer) {
        let prefix=item.generation.uuidString
        session(item.session).getAllTasks{tasks in tasks.filter{$0.taskDescription?.hasPrefix(prefix)==true}.forEach{$0.cancel()}}
    }
    func clearParts(_ t:Transfer) {
        for i in t.plan?.pieces.indices ?? 0..<0 {try? FileManager.default.removeItem(at:t.file("part-\(i)"))}
    }
    func fallback(_ item:Transfer) {
        DiagnosticLog.record(.recovery,task:item.id,bytes:item.receivedBytes,attempt:item.attempt,code:item.responseIssueCode,trace:item.traceID,fields:item.traceFields)
        stopTasks(item)
        clearParts(item)
        if let url=item.urls.dropFirst(max(0,item.attempt-item.retries)).first {
            SizeHeader.invalidateRange(url)
        }
        var t=item;t.plan=nil;t.plain=true;t.progress=item.companionProgress
        if t.diagnostic==nil {t.diagnostic=tr("服务器不支持当前分段")}
        start(t)
    }
    /// Submit all slices while the user is initiating the download. Without
    /// fresh evidence, let start(_:) send its existing single range probe.
    func startKnownSegments(_ item:Transfer,url:URL)->Bool {
        guard item.asset.kind == .video,!item.isSecond,item.plain != true,item.plan==nil,
              item.phase == .running,item.urls.dropFirst(max(0,item.attempt-item.retries)).first==url,
              let proof=SizeHeader.rangeProof(url),
              let plan=SegmentPlan.foreground(proof.length,lanes:lanes,validator:proof.validator) else{return false}
        var t=item
        t.plan=plan
        t.taskIDs=nil
        t.message=fmt("并行下载 · %ld 路",plan.lanes)
        requestRemaining(t)
        return true
    }
    func acceptSegmentHeaders(_ item:Transfer,part:Int,response:HTTPURLResponse)->Bool {
        guard let plan=item.plan,plan.pieces.indices.contains(part),
              let range=SizeHeader.partial(response),range.total==plan.total,
              plan.validator==SizeHeader.validator(response) else{return false}
        let expected=plan.pieces[part]
        return range.start==expected.start && range.end==expected.end
    }
    func receive(_ original:Transfer,part:Int,response:HTTPURLResponse,path:URL) {
        var t=original
        t.responseIssueCode=response.statusCode
        let initialProbe=t.plan==nil
        let size=Int64((try? path.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0)
        if part==0 && !validMP4(path) {fallback(t);return}
        if initialProbe {
            guard part==0,let range=SizeHeader.partial(response),range.start==0 else{fallback(t);return}
            if range.total==size && range.end==size-1 {
                t.recordBytes(size,secondary:false)
                do {
                    try? FileManager.default.removeItem(at:t.primary)
                    try FileManager.default.moveItem(at:path,to:t.primary)
                    advance(t)
                } catch {fail(t,"无法保存视频。")}
                return
            }
            guard let validator=SizeHeader.validator(response) else{fallback(t);return}
            t.plan=SegmentPlan.layout(range.total,lanes:lanes,validator:validator)
        }
        guard let current=t.plan,acceptSegmentHeaders(t,part:part,response:response) else{fallback(t);return}
        var plan=current
        let p=plan.pieces[part]
        if p.done && !initialProbe {return}
        guard size==p.count else{fallback(t);return}
        do {
            let dest=t.file("part-\(part)")
            try? FileManager.default.removeItem(at:dest)
            try FileManager.default.moveItem(at:path,to:dest)
        } catch {fallback(t);return}
        plan.pieces[part].done=true;plan.pieces[part].bytes=size
        t.responseIssueCode=original.responseIssueCode
        t.plan=plan
        t.observe(bytes:size,expected:size,part:part,partner:false)
        t.message=fmt("并行下载 · %ld 路",plan.lanes)
        put(t)
        if initialProbe {requestRemaining(t)}
        else if plan.pieces.allSatisfy(\.done) {assemble(t)}
    }
    func requestRemaining(_ t:Transfer,only:Set<Int>?=nil) {
        guard let plan=t.plan,let u=t.urls.dropFirst(max(0,t.attempt-t.retries)).first else{fallback(t);return}
        let indices=plan.remaining
        if indices.isEmpty {assemble(t);return}
        guard let condition=SizeHeader.condition(for:plan.validator) else{fallback(t);return}
        var updated=t,tasks=[URLSessionDownloadTask]()
        var identifiers=t.taskIDs ?? [:]
        for i in indices where only?.contains(i) != false {
            var request=Resolver.request(u,site:t.site)
            request.timeoutInterval=TransferRecovery.requestTimeout
            request.setValue(plan.pieces[i].header,forHTTPHeaderField:"Range")
            // A failed If-Range instructs a server to send the entire file.
            // Require the original version instead, so stale requests get 412.
            request.setValue(plan.validator,forHTTPHeaderField:condition)
            request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            let task=session(t.session).downloadTask(with:request)
            configure(task,request:request,expected:plan.pieces[i].count)
            task.taskDescription=t.generation.uuidString+":\(i)"
            if t.attempt>0 {task.earliestBeginDate=Date(timeIntervalSinceNow:Double(min(5,t.attempt)))}
            identifiers[i]=task.taskIdentifier
            traceStart(t,task,stage:"download.segment",part:i)
            tasks.append(task)
        }
        updated.taskIDs=identifiers
        put(updated)
        tasks.forEach{$0.resume()}
    }
    // A kill between the atomic rename and the next task.json write can
    // leave the completed file in place even though its pieces are gone.
    func recoverAssembly(_ item:Transfer){
        guard let plan=item.plan,let length=try? item.primary.resourceValues(forKeys:[.fileSizeKey]).fileSize,
              Int64(length)==plan.total,validMP4(item.primary) else{assemble(item);return}
        var t=item
        clearParts(t);t.plan=nil
        t.recordBytes(plan.total,secondary:false)
        advance(t)
    }
    func validMP4(_ u:URL)->Bool {
        guard let f=try? FileHandle(forReadingFrom:u) else{return false}
        defer {try? f.close()}
        guard let data=try? f.read(upToCount:12),data.count>=12 else{return false}
        return ["ftyp","styp","moof","mdat"].contains(String(decoding:data[4..<8],as:UTF8.self))
    }
    func assemble(_ original:Transfer) {
        guard let plan=original.plan,joining.insert(original.id).inserted else{return}
        #if MAIN_APP
        let window=UUID()
        ProcessingWindow.shared.begin(window)
        #endif
        var t=original
        t.phase = .processing;t.message=tr("校验分段");put(t)
        let folder=t.folder,output=t.primary
        Task {
            defer {
                #if MAIN_APP
                ProcessingWindow.shared.end(window)
                #endif
                joining.remove(t.id);release(t.session)
            }
            do {
                try await Task.detached(priority:.utility){try plan.concatenate(at:folder,output:output)}.value
                clearParts(t);t.plan=nil;advance(t)
            }catch{fallback(t)}
        }
    }
}
