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
        stopTasks(item)
        clearParts(item)
        var t=item;t.plan=nil;t.plain=true;t.progress=0
        start(t)
    }
    func receive(_ original:Transfer,part:Int,response:HTTPURLResponse,path:URL) {
        var t=original
        let content=response.value(forHTTPHeaderField:"Content-Range") ?? ""
        let length=Int64(content.split(separator:"/").last.map(String.init) ?? "") ?? 0
        let size=Int64((try? path.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0)
        let tag=response.value(forHTTPHeaderField:"ETag") ?? ""
        let validator=tag.hasPrefix("\"") ? tag:(response.value(forHTTPHeaderField:"Last-Modified") ?? "")
        if part==0 {
            if length==size && size>0 && content=="bytes 0-\(size-1)/\(size)" {
                guard validMP4(path) else{fallback(t);return}
                do {
                    try? FileManager.default.removeItem(at:t.primary)
                    try FileManager.default.moveItem(at:path,to:t.primary)
                    advance(t)
                } catch {fail(t,"无法保存视频。")}
                return
            }
            if !validMP4(path) {fallback(t);return}
            t.plan=SegmentPlan.layout(length,lanes:lanes,validator:validator)
        }
        guard var plan=t.plan,plan.total==length,plan.validator==validator,plan.pieces.indices.contains(part) else{fallback(t);return}
        let p=plan.pieces[part]
        guard content=="bytes \(p.start)-\(p.end)/\(length)",size==p.count else{fallback(t);return}
        do {
            let dest=t.file("part-\(part)")
            try? FileManager.default.removeItem(at:dest)
            try FileManager.default.moveItem(at:path,to:dest)
        } catch {fallback(t);return}
        plan.pieces[part].done=true;plan.pieces[part].bytes=size
        t.plan=plan
        t.message=fmt("并行下载 · %ld 路",plan.pieces.count-1)
        put(t)
        if part==0 {requestRemaining(t)}
        else if plan.pieces.allSatisfy(\.done) {assemble(t)}
    }
    func requestRemaining(_ t:Transfer,only:Set<Int>?=nil) {
        guard let plan=t.plan,let u=t.urls.dropFirst(max(0,t.attempt-t.retries)).first else{fallback(t);return}
        let indices=plan.remaining
        if indices.isEmpty {assemble(t);return}
        var updated=t,tasks=[URLSessionDownloadTask]()
        var identifiers=t.taskIDs ?? [:]
        for i in indices where only?.contains(i) != false {
            var request=Resolver.request(u,site:t.site)
            request.timeoutInterval=TransferRecovery.requestTimeout
            request.setValue(plan.pieces[i].header,forHTTPHeaderField:"Range")
            request.setValue(plan.validator,forHTTPHeaderField:"If-Range")
            request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            let task=session(t.session).downloadTask(with:request)
            task.taskDescription=t.generation.uuidString+":\(i)"
            if t.attempt>0 {task.earliestBeginDate=Date(timeIntervalSinceNow:Double(min(5,t.attempt)))}
            identifiers[i]=task.taskIdentifier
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
