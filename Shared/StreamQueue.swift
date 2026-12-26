import Foundation

/// Large manifests live next to their partial files and are never expanded
/// into task.json, history snapshots, logs, or shortcut output.
final class StreamWork {
    let plan:StreamPlan
    var completed=Set<Int>()
    var partial=[Int:Int64]()
    var retries=[Int:Int]()
    private var expected=[Int:Int64]()
    private var pendingRanges:Int64=0
    private var unknownCount=0
    var bytes:Int64=0
    var cursor=0
    var finished:Bool {completed.count==plan.count}
    var expectedTotal:Int64? {
        guard unknownCount==expected.count else{return nil}
        return expected.values.reduce(bytes+pendingRanges,+)
    }
    var progress:Double {
        if let total=expectedTotal,total>0 {return 0.95*Double(bytes)/Double(total)}
        return 0.95*Double(completed.count)/Double(plan.count)
    }
    var runningProgress:Double {
        if let total=expectedTotal,total>0 {return 0.95*Double(totalBytes)/Double(total)}
        var fraction=Double(completed.count)
        for (i,n) in partial {
            if let size=plan[i].range?.count ?? expected[i],size>0 {
                fraction+=Double(n)/Double(size)
            }
        }
        return 0.95*fraction/Double(plan.count)
    }
    var totalBytes:Int64 {partial.values.reduce(bytes){$0+min(Int64.max-$0,max(0,$1))}}
    init(plan:StreamPlan)throws {
        self.plan=try plan.validated()
        for index in 0..<plan.count {
            if let range=plan[index].range {
                guard range.count<=DownloadBudget.maximumTransferBytes-pendingRanges else{throw DownloadBudget.Failure.tooLarge}
                pendingRanges+=range.count
            }else{unknownCount+=1}
        }
    }
    func reset(_ i:Int) {partial[i]=nil;expected[i]=nil}

    /// Count each lane once. Declared lengths include bytes already written
    /// on that lane, while completed segments live exclusively in bytes.
    func validate(_ i:Int,written:Int64,declared:Int64,final:Bool=false)throws {
        guard i>=0,i<plan.count,written>0,!completed.contains(i),
              !final || written >= (partial[i] ?? 0) else{throw DownloadBudget.Failure.invalid}
        let known=plan[i].range?.count ?? expected[i]
        if let known,declared>0 && declared != known {throw DownloadBudget.Failure.invalid}
        let length=known ?? (declared>0 ? declared:nil)
        if let length,written>length || (final && written != length) {throw DownloadBudget.Failure.invalid}
        if plan[i].range==nil {
            var available=DownloadBudget.maximumTransferBytes-bytes-pendingRanges
            for (index,n) in partial where index != i && plan[index].range==nil {
                let other=expected[index] ?? n
                guard other<=available else{throw DownloadBudget.Failure.tooLarge}
                available-=other
            }
            guard (length ?? written)<=available else{throw DownloadBudget.Failure.tooLarge}
            if let length {expected[i]=length}
        }
    }
    static func stored(_ folder:URL)throws->StreamPlan {
        let url=folder.appendingPathComponent("plan.json")
        guard let data=StorageMaintenance.read(url,limit:StreamLimits.planBytes) else{throw StreamIssue.malformed}
        do {return try JSONDecoder().decode(StreamPlan.self,from:data)}
        catch is DecodingError {throw StreamIssue.malformed}
    }
    static func load(_ folder:URL,plan:StreamPlan)throws->StreamWork {
        let work=try StreamWork(plan:plan)
        guard let files=FileManager.default.enumerator(at:folder,includingPropertiesForKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey],options:[.skipsSubdirectoryDescendants]) else{throw StreamIssue.invalid}
        for case let url as URL in files {
            try Task.checkCancellation()
            let name=url.lastPathComponent
            guard name.first=="s",let i=Int(name.dropFirst()),i>=0,i<plan.count,name=="s\(i)",
                  let n=try? StreamOutput.length(url),plan[i].range.map({n==$0.count}) ?? true else{continue}
            try work.validate(i,written:n,declared:n,final:true)
            work.mark(i,bytes:n)
        }
        return work
    }
    func mark(_ i:Int,bytes n:Int64) {
        reset(i)
        if completed.insert(i).inserted {
            if let range=plan[i].range {pendingRanges-=range.count}
            else {unknownCount-=1}
            bytes+=n
        }
    }
    // Without a committed plan no old slice can be associated with the
    // new manifest. Only the loader's own flat, regular files are disposable.
    private static func discardUncommitted(in folder:URL)throws {
        let fm=FileManager.default
        guard let files=fm.enumerator(at:folder,includingPropertiesForKeys:nil,
                                      options:[.skipsSubdirectoryDescendants]) else{throw StreamIssue.invalid}
        for case let file as URL in files {
            try Task.checkCancellation()
            let name=file.lastPathComponent
            let staging=name.hasPrefix("plan-") && file.pathExtension=="tmp" &&
                UUID(uuidString:String(file.deletingPathExtension().lastPathComponent.dropFirst(5))) != nil
            let segment=name.first=="s" && Int(name.dropFirst()).map{(0..<StreamLimits.slices).contains($0) && name=="s\($0)"} == true
            guard staging || segment,StorageMaintenance.Stamp(file) != nil else{continue}
            try fm.removeItem(at:file)
        }
    }
    static func prepare(_ t:Transfer,folder:URL)async throws->(work:StreamWork,staged:URL?) {
        try Task.checkCancellation()
        let fm=FileManager.default
        guard StorageMaintenance.directory(t.folder) else{throw DownloadBudget.Failure.space}
        try StorageMaintenance.ensureDirectory(folder)
        try Task.checkCancellation()
        if fm.fileExists(atPath:folder.appendingPathComponent("plan.json").path) {
            return (try load(folder,plan:stored(folder)),nil)
        }
        try discardUncommitted(in:folder)
        let plan=try await StreamLoader.plan(t.asset)
        try Task.checkCancellation()
        let work=try StreamWork(plan:plan)
        let data=try JSONEncoder().encode(plan)
        guard data.count<=StreamLimits.planBytes else{throw StreamIssue.tooLarge}
        try Task.checkCancellation()
        guard DownloadBudget.permitsWrite(Int64(data.count),at:folder) else{throw DownloadBudget.Failure.space}
        // A cancelled loader cannot overwrite the plan of a later retry.
        try data.write(to:stagedPlan(t),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        return (work,stagedPlan(t))
    }
    static func stagedPlan(_ t:Transfer)->URL {t.streamFolder.appendingPathComponent("plan-\(t.generation.uuidString).tmp")}
}

extension Transfer {
    var streamFolder:URL {StreamFiles.directory(folder)}
    var isStream:Bool {asset.stream != nil}
    var streamName:String {asset.stream?.label ?? ""}
}

extension Transfers {
    @discardableResult func dropStream(_ item:Transfer,files:Bool)->Bool {
        streamLoaders.removeValue(forKey:item.id)?.cancel()
        streamWork[item.id]=nil
        if files {
            do {try StreamRetirement.discard(item.folder,id:item.id)}
            catch {return false}
        }
        else if !joining.contains(item.id),StorageMaintenance.directory(item.streamFolder) {
            try? FileManager.default.removeItem(at:item.streamFolder.appendingPathComponent("assembly"))
        }
        return true
    }
    private func streamError(_ item:Transfer,_ error:Error){
        if let failure=error as? DownloadBudget.Failure {stopForBudget(item,failure:failure);return}
        if error is CocoaError || error is POSIXError {stopForBudget(item,failure:.space);return}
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
        guard put(item) else{return}
        pendingValidation[generation]=item.session
        #if MAIN_APP
        ProcessingWindow.shared.begin(generation)
        #endif
        streamLoaders[id]=Task { @MainActor in
            defer {
                try? FileManager.default.removeItem(at:StreamWork.stagedPlan(item))
                #if MAIN_APP
                ProcessingWindow.shared.end(generation)
                #endif
                pendingValidation[generation]=nil
                if self.transfer(id,generation:generation) != nil {streamLoaders[id]=nil}
                release(item.session)
            }
            do {
                let (work,staged)=try await StreamWork.prepare(item,folder:item.streamFolder)
                guard !Task.isCancelled,let latest=transfer(id,generation:generation),latest.canPause else{return}
                if let staged {
                    try StreamOutput.install(staged,at:item.streamFolder.appendingPathComponent("plan.json"))
                }
                streamWork[id]=work
                sendStream(latest,work:work)
            } catch {
                guard !Task.isCancelled,let latest=transfer(id,generation:generation),latest.canPause else{return}
                if let failure=error as? URLError,Self.retryableStream(failure.code.rawValue),item.attempt<item.retries {
                    try? await Task.sleep(for:.seconds(min(item.attempt+1,5)))
                    guard !Task.isCancelled,transfer(id,generation:generation)?.canPause == true else{return}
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
            // Recovery must not reset a failed segment's entire retry budget.
            if item.attempt>0 {
                for i in (item.taskIDs ?? [:]).keys {work.retries[i]=min(item.attempt,item.retries)}
            }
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
        let capacity=lanes
        for i in replace {scheduled[i]=nil;work.reset(i)}
        func schedule(_ i:Int){
            guard i>=0,i<work.plan.count,scheduled[i]==nil,!work.completed.contains(i) else{return}
            guard scheduled.count<capacity else{work.cursor=min(work.cursor,i);return}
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
        while scheduled.count<capacity && work.cursor<work.plan.count {
            let next=work.cursor;work.cursor+=1
            schedule(next)
        }
        item.phase = .running;item.taskIDs=scheduled
        item.recordBytes(work.totalBytes,secondary:false)
        item.primaryTotalBytes=work.expectedTotal
        item.progress=work.runningProgress
        item.message="\(item.streamName) · \(work.completed.count) / \(work.plan.count)"
        guard put(item) else{fresh.forEach{$0.cancel()};return}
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
        if previous==0,let http=task.response as? HTTPURLResponse {
            guard let final=http.url,WebLink.isPublic(final),i>=0,i<work.plan.count else{
                task.cancel();stopForBudget(item,failure:.invalid);return
            }
            let code=http.statusCode
            // Error bodies have a separate small cap. Let normal file delivery
            // retain their HTTP status, response diagnostics and retry policy.
            guard code==200 || code==206 else{return}
            if let r=work.plan[i].range {
                guard let reply=SizeHeader.partial(http),reply.start==r.offset,reply.end==r.last else{
                    task.cancel();stopForBudget(item,failure:.invalid);return
                }
            }else if code==206 {
                guard let reply=SizeHeader.partial(http),reply.start==0,reply.end==reply.total-1 else{
                    task.cancel();stopForBudget(item,failure:.invalid);return
                }
            }
        }
        do {try work.validate(i,written:bytes,declared:expected)}
        catch {task.cancel();stopForBudget(item,failure:(error as? DownloadBudget.Failure) ?? .invalid);return}
        work.partial[i]=bytes
        if let stamp=item.lastProgressAt,Date().timeIntervalSince(stamp)<0.2 {return}
        var updated=item
        updated.recordBytes(work.totalBytes,secondary:false)
        updated.primaryTotalBytes=work.expectedTotal
        updated.progress=work.runningProgress
        put(updated,persist:item.receivedBytes==nil,progressOrigin:fromSystem ? "system_snapshot":"progress_callback")
    }
    func receiveStream(_ item:Transfer,task:URLSessionDownloadTask,file:URL){
        guard let i=segment(task),item.taskIDs?[i]==task.taskIdentifier,
              let work=work(for:item),i>=0,i<work.plan.count,!work.completed.contains(i) else{return}
        let http=task.response as? HTTPURLResponse
        let type=http?.mimeType?.lowercased() ?? ""
        let code=http?.statusCode ?? 0
        let bytes=(try? StreamOutput.length(file)) ?? 0
        let encoding=http?.value(forHTTPHeaderField:"Content-Encoding")?.lowercased()
        var valid=bytes>0 && http?.url.map(WebLink.isPublic)==true && (encoding==nil || encoding=="identity") &&
            !type.hasPrefix("multipart/") && !type.contains("html") && !type.contains("json") && !type.contains("mpegurl") && !type.contains("xml")
        if let range=work.plan[i].range {
            let response=http.flatMap(SizeHeader.partial)
            valid=valid && code==206 && response?.start==range.offset && response?.end==range.last && bytes==range.count
        } else {
            valid=valid && (code==200 || (code==206 && http.flatMap(SizeHeader.partial) != nil &&
                SegmentPlan.isCompleteRange(http?.value(forHTTPHeaderField:"Content-Range"),length:bytes)))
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
                stopForBudget(item,failure:.invalid)
                return
            }
            streamFailed(item,index:i,reason:TransferIssue.http(code),code:code)
            return
        }
        do {
            try work.validate(i,written:bytes,declared:http?.expectedContentLength ?? -1,final:true)
            let target=StreamFiles.part(item.streamFolder,i)
            try StreamOutput.install(file,at:target,capacity:DownloadBudget.permitsWrite)
        }catch{stopForBudget(item,failure:(error as? DownloadBudget.Failure) ?? .space);return}
        work.mark(i,bytes:bytes)
        work.retries[i]=nil
        var next=item
        next.taskIDs?[i]=nil;next.handoffs=nil;next.responseIssueCode=nil
        next.recordBytes(work.totalBytes,secondary:false)
        sendStream(next,work:work)
    }
    private static func retryableStream(_ code:Int?)->Bool {
        guard let code else{return true}
        if code>=0 {return code==408 || code==429 || (500...599).contains(code)}
        return ![URLError.cancelled,.cannotWriteToFile,.cannotCreateFile,.cannotOpenFile,
                 .dataLengthExceedsMaximum,.httpTooManyRedirects,.badURL,.unsupportedURL].contains(URLError.Code(rawValue:code))
    }
    func streamFailed(_ item:Transfer,index:Int,reason:String,code:Int?){
        guard let work=work(for:item),index>=0,index<work.plan.count,!work.completed.contains(index) else{return}
        let retries=work.retries[index,default:0]
        var t=item
        t.diagnostic=reason;t.responseIssueCode=code
        if retries<t.retries && Self.retryableStream(code) {
            work.retries[index]=retries+1
            t.attempt=max(t.attempt,retries+1)
            DiagnosticLog.record(.retry,task:t.id,bytes:t.receivedBytes,attempt:retries+1,code:code,trace:t.traceID,
                                 fields:t.traceFields.merging(["part":String(index),"scope":"stream.segment",
                                     "prior_task_id":t.taskIDs?[index].map{String($0)} ?? "unknown"]){$1})
            sendStream(t,work:work,replace:[index])
        }else{
            t.taskIDs=nil
            t.recordBytes(work.bytes,secondary:false);t.progress=work.progress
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
        guard ids.count<=8,ids.allSatisfy({$0>=0 && $0<work.plan.count}) else{
            stopForBudget(item,failure:.invalid);return
        }
        for i in ids where work.completed.contains(i) {latest.taskIDs?[i]=nil}
        let missing=ids.filter{!work.completed.contains($0) && !held.contains(item.generation.uuidString+":\($0)")}
        if missing.isEmpty && !work.finished && !(latest.taskIDs ?? [:]).isEmpty && latest.taskIDs==item.taskIDs {return}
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
        // The system may kill us after the atomic rename and before the new
        // extension (.ts or .mov) reaches task.json. Never download it twice.
        for ext in ["mp4","mov","ts"] {
            var recovered=item
            recovered.fileExt=ext
            guard let size=try? StreamOutput.length(recovered.primary),size<=DownloadBudget.maximumTransferBytes,
                  let data=try? StreamFiles.prefix(recovered.primary),
                  (ext=="ts" ? StreamFiles.ts(data):StreamFiles.iso(data)) else{continue}
            guard put(recovered) else{return}
            dropStream(recovered,files:true)
            finish(recovered);return
        }
        guard let work=work(for:item) else{return}
        if work.finished {assembleStream(item,work:work)}
        else{startStream(item)}
    }
    private func assembleStream(_ source:Transfer,work:StreamWork) {
        guard joining.insert(source.id).inserted else{return}
        var item=source
        item.phase = .processing;item.taskIDs=nil;item.progress=0.96;item.message=tr("正在合并分片…")
        item.recordBytes(work.bytes,secondary:false)
        item.primaryTotalBytes=work.bytes
        guard put(item) else{joining.remove(item.id);return}
        #if MAIN_APP
        ProcessingWindow.shared.begin(source.id)
        #endif
        streamWork[item.id]=nil
        let plan=work.plan
        DiagnosticLog.record(.processing,task:item.id,bytes:item.receivedBytes,count:plan.count,trace:item.traceID,
                             fields:item.traceFields.merging(["operation":"stream.assemble"]) {$1})
        let token=item.generation
        assemblyTasks[token]=Task { @MainActor in
            defer{
                #if MAIN_APP
                ProcessingWindow.shared.end(item.id)
                #endif
                assemblyTasks[token]=nil
                joining.remove(item.id);release(item.session)
            }
            do {
                try Task.checkCancellation()
                let ext=try await StreamFiles.assemble(plan,folder:item.streamFolder,to:item.file("video"))
                guard !Task.isCancelled,var latest=transfer(item.id,generation:token),latest.phase == .processing else{return}
                latest.fileExt=ext
                guard put(latest) else{return}
                // A large VOD can leave thousands of small files. Keep the
                // processing hold while cleaning them off the UI thread.
                let folder=latest.streamFolder
                await Task.detached(priority:.utility){try? FileManager.default.removeItem(at:folder)}.value
                guard !Task.isCancelled,let ready=transfer(item.id,generation:token),ready.phase == .processing else{return}
                finish(ready)
            }catch{
                guard !Task.isCancelled,let latest=transfer(item.id,generation:token),latest.phase == .processing else{return}
                streamError(latest,error)
            }
        }
    }
}
