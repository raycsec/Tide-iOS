import Foundation

/// Large manifests live next to their partial files and are never expanded
/// into task.json, history snapshots, logs, or shortcut output.
final class StreamWork {
    let plan:StreamPlan
    var completed=Set<Int>()
    var partial=[Int:Int64]()
    var retries=[Int:Int]()
    var bytes:Int64=0
    var cursor=0
    var finished:Bool {completed.count==plan.count}
    var progress:Double {0.95*Double(completed.count)/Double(plan.count)}
    var totalBytes:Int64 {partial.values.reduce(bytes){$0+min(Int64.max-$0,max(0,$1))}}
    init(plan:StreamPlan) {self.plan=plan}
    static func stored(_ folder:URL)throws->StreamPlan {
        let url=folder.appendingPathComponent("plan.json")
        guard let length=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize,length<=24*1024*1024 else{throw StreamIssue.tooLarge}
        return try JSONDecoder().decode(StreamPlan.self,from:Data(contentsOf:url,options:.mappedIfSafe)).validated()
    }
    static func load(_ folder:URL,plan:StreamPlan)throws->StreamWork {
        let work=StreamWork(plan:try plan.validated())
        let files=(try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])) ?? []
        for url in files {
            let name=url.lastPathComponent
            guard name.first=="s",let i=Int(name.dropFirst()),i>=0,i<plan.count,name=="s\(i)",
                  let info=try? url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),
                  info.isRegularFile==true,info.isSymbolicLink != true,let n=info.fileSize,n>0,
                  plan[i].range.map({Int64(n)==$0.count}) ?? true else{continue}
            work.mark(i,bytes:Int64(n))
        }
        return work
    }
    func mark(_ i:Int,bytes n:Int64) {
        partial[i]=nil
        if completed.insert(i).inserted {bytes+=min(n,Int64.max-bytes)}
    }
    static func prepare(_ t:Transfer,folder:URL)async throws->StreamWork {
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath:folder.appendingPathComponent("plan.json").path) {
            return try load(folder,plan:stored(folder))
        }
        let plan=try await StreamLoader.plan(t.asset)
        try Task.checkCancellation()
        let fm=FileManager.default
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let data=try JSONEncoder().encode(plan)
        guard data.count<24*1024*1024 else{throw StreamIssue.tooLarge}
        try data.write(to:folder.appendingPathComponent("plan.json"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        return try load(folder,plan:plan)
    }
}

extension Transfer {
    var streamFolder:URL {StreamFiles.directory(folder)}
    var isStream:Bool {asset.stream != nil}
    var streamName:String {asset.stream?.label ?? ""}
}

extension Transfers {
    func dropStream(_ item:Transfer,files:Bool){
        streamLoaders.removeValue(forKey:item.id)?.cancel()
        streamWork[item.id]=nil
        if files {try? FileManager.default.removeItem(at:item.streamFolder)}
    }
    private func streamError(_ item:Transfer,_ error:Error){
        let detail=(error as? StreamIssue)?.rawValue ?? (error as? Problem)?.message ??
            (error is URLError ? TransferIssue.network(error):tr("无法合并当前流格式。"))
        dropStream(item,files:false)
        fail(item,detail)
    }
    func startStream(_ t:Transfer){
        guard streamLoaders[t.id]==nil else{return}
        var item=t
        item.phase = .running;item.taskIDs=nil;item.responseIssueCode=nil
        item.generation=UUID();item.message=tr("正在读取播放列表…")
        let id=item.id,generation=item.generation
        put(item)
        pendingValidation[generation]=item.session
        #if MAIN_APP
        ProcessingWindow.shared.begin(id)
        #endif
        streamLoaders[id]=Task { @MainActor in
            defer {
                #if MAIN_APP
                ProcessingWindow.shared.end(id)
                #endif
                pendingValidation[generation]=nil
                if self.rows.contains(where:{$0.id==id && $0.generation==generation}) {streamLoaders[id]=nil}
                release(item.session)
            }
            do {
                let work=try await StreamWork.prepare(item,folder:item.streamFolder)
                guard !Task.isCancelled,let latest=rows.first(where:{$0.id==id && $0.generation==generation && $0.canPause}) else{return}
                streamWork[id]=work
                sendStream(latest,work:work)
            } catch {
                guard !Task.isCancelled,let latest=rows.first(where:{$0.id==id && $0.generation==generation && $0.canPause}) else{return}
                if error is URLError && item.attempt<item.retries {
                    try? await Task.sleep(for:.seconds(min(item.attempt+1,5)))
                    guard !Task.isCancelled,rows.contains(where:{$0.id==id && $0.generation==generation && $0.canPause}) else{return}
                    var retry=latest;retry.attempt+=1
                    streamLoaders[id]=nil
                    DiagnosticLog.record(.retry,task:id,attempt:retry.attempt,code:(error as? URLError)?.code.rawValue,trace:retry.traceID,fields:RequestTrace.error(error))
                    startStream(retry)
                }else{streamError(latest,error)}
            }
        }
    }

    @discardableResult private func work(for item:Transfer)->StreamWork?{
        if let current=streamWork[item.id] {return current}
        do{
            let work=try StreamWork.load(item.streamFolder,plan:StreamWork.stored(item.streamFolder))
            streamWork[item.id]=work
            return work
        }catch{
            stopTasks(item);streamError(item,error);return nil
        }
    }
    private func sendStream(_ source:Transfer,work:StreamWork,replace:[Int]=[]){
        if work.finished {assembleStream(source,work:work);return}
        var item=source
        var scheduled=item.taskIDs ?? [:],fresh=[URLSessionDownloadTask]()
        for i in replace {scheduled[i]=nil;work.partial[i]=nil}
        func schedule(_ i:Int){
            guard i>=0,i<work.plan.count,scheduled[i]==nil,!work.completed.contains(i) else{return}
            let slice=work.plan[i]
            var req=Resolver.request(slice.url,site:.web)
            req.timeoutInterval=TransferRecovery.requestTimeout
            req.httpShouldHandleCookies=false
            req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            if let interval=slice.range {req.setValue("bytes=\(interval.offset)-\(interval.last)",forHTTPHeaderField:"Range")}
            let task=session(item.session).downloadTask(with:req)
            configure(task,request:req,expected:slice.range?.count)
            task.taskDescription=item.generation.uuidString+":\(i)"
            if let retry=work.retries[i],retry>0 {task.earliestBeginDate=Date(timeIntervalSinceNow:Double(min(5,retry)))}
            scheduled[i]=task.taskIdentifier;fresh.append(task)
            traceStart(item,task,stage:"download.stream",part:i,retry:work.retries[i])
        }
        for i in replace {schedule(i)}
        while scheduled.count<lanes && work.cursor<work.plan.count {
            let next=work.cursor;work.cursor+=1
            schedule(next)
        }
        item.phase = .running;item.taskIDs=scheduled
        item.recordBytes(work.totalBytes,secondary:false)
        item.progress=work.progress
        item.message="\(item.streamName) · \(work.completed.count) / \(work.plan.count)"
        put(item)
        for task in fresh {task.resume()}
        if !fresh.isEmpty && scheduled.count==fresh.count {
            DiagnosticLog.record(.registered,task:item.id,count:fresh.count,trace:item.traceID,fields:item.traceFields)
        }
    }

    func streamProgress(_ item:Transfer,task:URLSessionDownloadTask,bytes:Int64,expected:Int64,fromSystem:Bool=false){
        guard bytes>0,let i=segment(task),item.taskIDs?[i]==task.taskIdentifier,
              let work=work(for:item),!work.completed.contains(i) else{return}
        let previous=work.partial[i] ?? 0
        if previous>=bytes {return}
        work.partial[i]=bytes
        if let stamp=item.lastProgressAt,Date().timeIntervalSince(stamp)<0.2 {return}
        var updated=item
        updated.recordBytes(work.totalBytes,secondary:false)
        let fraction=expected>0 ? min(1,Double(bytes)/Double(expected)):0
        updated.progress=max(item.progress,work.progress+0.95*fraction/Double(work.plan.count))
        put(updated,persist:item.receivedBytes==nil,progressOrigin:fromSystem ? "system_snapshot":"progress_callback")
    }
    func receiveStream(_ item:Transfer,task:URLSessionDownloadTask,file:URL){
        guard let i=segment(task),item.taskIDs?[i]==task.taskIdentifier,
              let work=work(for:item),i>=0,i<work.plan.count,!work.completed.contains(i) else{return}
        let http=task.response as? HTTPURLResponse
        let type=http?.mimeType?.lowercased() ?? ""
        let code=http?.statusCode ?? 0
        let bytes=Int64((try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0)
        var valid=bytes>0 && !type.contains("html") && !type.contains("json") && !type.contains("mpegurl") && !type.contains("xml")
        if let range=work.plan[i].range {
            let response=http.flatMap(SizeHeader.partial)
            valid=valid && code==206 && response?.start==range.offset && response?.end==range.last && bytes==range.count
        } else {
            valid=valid && (code==200 || (code==206 && SegmentPlan.isCompleteRange(http?.value(forHTTPHeaderField:"Content-Range"),length:bytes)))
        }
        if work.plan[i].protection != nil && bytes%16 != 0 {valid=false}
        guard valid else{
            if (200...299).contains(code) {
                var fields=["operation":"stream.validate","file_bytes":String(bytes),
                            "reason":bytes==0 ? "empty_response":"unexpected_payload"]
                if let range=work.plan[i].range {
                    fields["expected_offset"]=String(range.offset)
                    fields["expected_last"]=String(range.last)
                    fields["expected_bytes"]=String(range.count)
                    if let reply=http.flatMap(SizeHeader.partial),
                       reply.start != range.offset || reply.end != range.last || bytes != range.count {
                        fields["reason"]="range.mismatch"
                    } else if code != 206 || http.flatMap(SizeHeader.partial)==nil {
                        fields["reason"]="range.missing"
                    }
                }
                requestTrace(task,for:item)?.log(.decodingError,task:task,more:fields)
            }
            let issue=(200...299).contains(code) ? tr(StreamIssue.malformed.rawValue):TransferIssue.http(code)
            streamFailed(item,index:i,reason:issue,code:code)
            return
        }
        do {
            let target=StreamFiles.part(item.streamFolder,i)
            try? FileManager.default.removeItem(at:target)
            try FileManager.default.moveItem(at:file,to:target)
        }catch{stopTasks(item);dropStream(item,files:false);fail(item,"写入失败，请检查剩余空间。");return}
        work.mark(i,bytes:bytes)
        work.retries[i]=nil
        var next=item
        next.taskIDs?[i]=nil;next.handoffs=nil;next.responseIssueCode=nil
        next.recordBytes(work.totalBytes,secondary:false)
        sendStream(next,work:work)
    }
    func streamFailed(_ item:Transfer,index:Int,reason:String,code:Int?){
        guard let work=work(for:item),!work.completed.contains(index) else{return}
        let retries=work.retries[index,default:0]
        var t=item
        t.diagnostic=reason;t.responseIssueCode=code
        if retries<t.retries && ![401,403,404,410].contains(code ?? 0) {
            work.retries[index]=retries+1
            t.attempt=max(t.attempt,retries+1)
            DiagnosticLog.record(.retry,task:t.id,bytes:t.receivedBytes,attempt:retries+1,code:code,trace:t.traceID,
                                 fields:t.traceFields.merging(["part":String(index),"scope":"stream.segment",
                                     "prior_task_id":t.taskIDs?[index].map{String($0)} ?? "unknown"]){$1})
            sendStream(t,work:work,replace:[index])
        }else{
            t.taskIDs=nil
            stopTasks(item)
            dropStream(item,files:false)
            fail(t,reason)
        }
    }
    func reconcileStream(_ item:Transfer,held:Set<String>){
        guard streamLoaders[item.id]==nil else{return}
        if !FileManager.default.fileExists(atPath:item.streamFolder.appendingPathComponent("plan.json").path),
           item.taskIDs?.isEmpty != false {
            startStream(item);return
        }
        guard let work=work(for:item) else{return}
        var latest=item
        let ids=Array((item.taskIDs ?? [:]).keys)
        for i in ids where work.completed.contains(i) {latest.taskIDs?[i]=nil}
        let missing=ids.filter{!work.completed.contains($0) && !held.contains(item.generation.uuidString+":\($0)")}
        if missing.isEmpty && !work.finished && !(latest.taskIDs ?? [:]).isEmpty {return}
        if !missing.isEmpty {
            guard (item.handoffs ?? 0)<TransferRecovery.maxHandoffs else{
                pause(item);return
            }
            latest.handoffs=(item.handoffs ?? 0)+1
            DiagnosticLog.record(.recovery,task:item.id,bytes:item.receivedBytes,count:missing.count,trace:item.traceID,fields:item.traceFields)
        }
        sendStream(latest,work:work,replace:missing)
    }
    func recoverStream(_ item:Transfer){
        if FileManager.default.fileExists(atPath:item.primary.path){finish(item);return}
        guard let work=work(for:item) else{return}
        if work.finished {assembleStream(item,work:work)}
        else{startStream(item)}
    }
    private func assembleStream(_ source:Transfer,work:StreamWork) {
        guard joining.insert(source.id).inserted else{return}
        #if MAIN_APP
        ProcessingWindow.shared.begin(source.id)
        #endif
        var item=source
        item.phase = .processing;item.taskIDs=nil;item.progress=0.96;item.message=tr("正在合并分片…")
        item.recordBytes(work.bytes,secondary:false)
        put(item)
        streamWork[item.id]=nil
        let plan=work.plan
        DiagnosticLog.record(.processing,task:item.id,bytes:item.receivedBytes,count:plan.count,trace:item.traceID,
                             fields:item.traceFields.merging(["operation":"stream.assemble"]) {$1})
        Task {
            defer{
                #if MAIN_APP
                ProcessingWindow.shared.end(item.id)
                #endif
                joining.remove(item.id);release(item.session)
            }
            do {
                let ext=try await StreamFiles.assemble(plan,folder:item.streamFolder,to:item.file("video"))
                item.fileExt=ext
                item.write()
                dropStream(item,files:true)
                finish(item)
            }catch{streamError(item,error)}
        }
    }
}
