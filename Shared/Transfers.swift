import Foundation
import ActivityKit
#if MAIN_APP
import UIKit
#endif
import Photos
import Combine
import ImageIO
import UniformTypeIdentifiers
import AVFoundation

enum Space {
    static let group="group.app.raysec.tide"
    static let shared=FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:group)
    static let root:URL = {
        let u=(shared ?? URL.applicationSupportDirectory).appendingPathComponent("Transfers",isDirectory:true)
        try? FileManager.default.createDirectory(at:u,withIntermediateDirectories:true)
        var loc=u,flags=URLResourceValues()
        flags.isExcludedFromBackup=true
        try? loc.setResourceValues(flags)
        return loc
    }()
    static let defaults=shared == nil ? UserDefaults.standard : (UserDefaults(suiteName:group) ?? .standard)
    static let mainID="app.raysec.tide.transfers"
    static let shareID="app.raysec.tide.share.transfers"
    #if MAIN_APP
    static let own=mainID
    #else
    static let own=shareID
    #endif
}
struct Transfer:Identifiable,Codable {
    enum Phase:String,Codable {
        case waiting="等待",running="下载中",paused="已暂停",processing="处理中",finished="已完成",failed="失败",cancelled="已取消"
    }
    var id=UUID()
    var created=Date()
    var title:String
    var site:Site
    var asset:Resource
    var album:Bool
    var retries:Int
    var source:URL?=nil
    var expectedCount:Int?=nil
    var plan:SegmentPlan?
    var plain:Bool?=nil
    // Optional to keep previously saved task records readable.
    var handoffs:Int?=nil
    var taskIDs:[Int:Int]?=nil
    var companion:CompanionTrack?=nil
    var session=Space.own
    var phase:Phase = .waiting
    var message=""
    var attempt=0
    var isSecond=false
    var progress=0.0
    var receivedBytes:Int64?=nil
    var secondaryBytes:Int64?=nil
    var primaryUnknown:Bool?=nil
    var secondaryUnknown:Bool?=nil
    var lastProgressAt:Date?=nil
    var diagnostic:String?=nil
    var responseIssueCode:Int?=nil
    var saved=false
    var usedBackup=false
    var generation=UUID()
    var fileExt="jpg"
    var folder:URL {Space.root.appendingPathComponent(id.uuidString,isDirectory:true)}
    func file(_ s:String)->URL {folder.appendingPathComponent(s)}
    var primary:URL {
        let videoType=WebLink.movies.contains(fileExt) ? fileExt:"mp4"
        return file(asset.kind == .video ? "video."+videoType:"image."+fileExt)
    }
    var secondary:URL {file(asset.kind == .live ? "motion.mp4":"audio.m4a")}
    var resultURL:URL {asset.kind == .live ? file("paired."+fileExt):asset.audio.isEmpty ? primary:file("merged.mov")}
    var urls:[URL] {isSecond ? (asset.kind == .live ? asset.motion:asset.audio) : asset.urls}
    var dual:Bool {asset.kind == .live || !asset.audio.isEmpty}
    var active:Bool {phase == .running || phase == .processing || phase == .waiting}
    var exportFiles:[URL] {
        let paths=[resultURL,file("paired.mov"),primary,secondary]
        var seen=Set<URL>()
        return paths.filter{FileManager.default.fileExists(atPath:$0.path) && seen.insert($0).inserted}
    }
    func write(){
        try? FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try? JSONEncoder().encode(self).write(to:file("task.json"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    static func readAll()->[Transfer] {
        let dirs=(try? FileManager.default.contentsOfDirectory(at:Space.root,includingPropertiesForKeys:nil)) ?? []
        return dirs.compactMap{u -> Transfer? in
            guard let d=try? Data(contentsOf:u.appendingPathComponent("task.json")) else{return nil}
            return try? JSONDecoder().decode(Transfer.self,from:d)
        }.sorted{$0.created>$1.created}
    }
}
@MainActor
final class Transfers:NSObject,ObservableObject, @preconcurrency URLSessionDownloadDelegate {
    static let shared=Transfers()
    @Published private(set) var rows:[Transfer]=[]
    var sessions:[String:URLSession]=[:]
    var callbacks=[String:[()->Void]]()
    var processing=Set<UUID>()
    var joining=Set<UUID>()
    var streamWork=[UUID:StreamWork]()
    var streamLoaders=[UUID:Task<Void,Never>]()
    var pendingValidation=[UUID:String]()
    var recoveryChecks=Set<String>()
    var checkAgain=Set<String>()
    var networkInterruptions=Set<UUID>()
    private var waitingNotices=[UUID:Int]()
    var sessionResets=Set<String>()
    var lanes:Int {min(8,max(1,Space.defaults.object(forKey:"lanes") as? Int ?? 4))}
    var batch=Set<UUID>()
    var previous=Date.distantPast
    var activity:Activity<TransferAttributes>?
    private override init(){
        super.init()
        rows=Transfer.readAll()
    }
    func session(_ name:String)->URLSession {
        if let s=sessions[name]{return s}
        let config:URLSessionConfiguration
        if name==Space.shareID && Space.shared==nil {config = .default}
        else {
            config = .background(withIdentifier:name)
            config.sessionSendsLaunchEvents=true
            config.isDiscretionary=false
            if Space.shared != nil {config.sharedContainerIdentifier=Space.group}
        }
        // A background session outlives Settings. Each new segment plan reads
        // its own lane count, so a previous low limit must not cap later jobs.
        config.httpMaximumConnectionsPerHost=8
        config.timeoutIntervalForRequest=TransferRecovery.requestTimeout
        config.timeoutIntervalForResource=3*86400
        config.waitsForConnectivity=true
        let s=URLSession(configuration:config,delegate:self,delegateQueue:OperationQueue.main)
        sessions[name]=s
        return s
    }
    // Establish the foreground application's connection to the transfer
    // daemon before a download tap. Never take a session from the extension.
    #if MAIN_APP
    private weak var warmed:URLSession?
    func warmForegroundSession(){
        guard UIApplication.shared.applicationState != .background,callbacks[Space.own]==nil else{return}
        let channel=session(Space.own)
        guard warmed !== channel else{return}
        warmed=channel
        channel.getAllTasks{_ in}
    }
    #endif

    private func confirmSubmission(_ new:[Transfer]){
        guard DiagnosticLog.isEnabled,let channel=sessions[Space.own] else{return}
        let ids=Set(new.map(\.id))
        let started=ProcessInfo.processInfo.systemUptime
        channel.getAllTasks{ [weak self] tasks in
            let running=Set(tasks.filter{$0.state == .running}.map(\.taskIdentifier))
            Task { @MainActor in
                guard let self,self.sessions[Space.own]===channel else{return}
                for item in self.rows where ids.contains(item.id) && item.active {
                    let known=Set(item.taskIDs?.map{$0.value} ?? [])
                    let present=known.intersection(running)
                    let companion=item.companion.map{running.contains($0.taskID)} ?? false
                    let count=present.count+(companion ? 1:0)
                    guard count>0 else{continue}
                    DiagnosticLog.record(.registered,task:item.id,
                        elapsedMS:Int((ProcessInfo.processInfo.systemUptime-started)*1000),count:count)
                }
            }
        }
    }
    func reconnect(_ name:String,completion:@escaping ()->Void) {
        guard name==Space.own || (name==Space.shareID && Space.shared != nil) else{completion();return}
        // UIKit can deliver a second completion while local work is in flight.
        // Register it before creating the session that starts delegate delivery.
        callbacks[name,default:[]].append(completion)
        _=session(name)
        reload()
        if flushed.contains(name) {checkTransfers(in:name);release(name)}
    }
    func reload(){
        let disk=Transfer.readAll()
        let own=Dictionary(uniqueKeysWithValues:rows.filter{$0.session==Space.own && $0.active}.map{($0.id,$0)})
        let ids=Set(disk.map(\.id))
        rows=disk.map{own[$0.id] ?? $0}+own.values.filter{!ids.contains($0.id)}
        for name in Set(rows.filter{$0.canResume && $0.plan==nil && ($0.session==Space.own || callbacks[$0.session] != nil)}.map(\.session)) {
            suspendPausedTasks(in:name)
        }
        for item in rows where item.phase == .processing && !processing.contains(item.id) && !joining.contains(item.id) && (item.session==Space.own || callbacks[item.session] != nil) {
            if item.isStream {recoverStream(item)}
            else if item.plan != nil {recoverAssembly(item)} else {finish(item)}
        }
        #if MAIN_APP
        // The extension owns its session until iOS explicitly hands us its events.
        let enabled=ActivityAuthorizationInfo().areActivitiesEnabled && (Space.defaults.object(forKey:"activity") as? Bool ?? true)
        if !enabled {activity=nil;batch.removeAll()}
        for a in Activity<TransferAttributes>.activities where activity?.id != a.id {
            if enabled && rows.contains(where:{$0.active}) && activity==nil {activity=a;batch=Set(rows.filter(\.active).map(\.id))}
            else {Task{await a.end(nil,dismissalPolicy:.immediate)}}
        }
        let active=rows.filter(\.active)
        if !active.isEmpty, UIApplication.shared.applicationState == .active {
            if enabled {
                batch.formUnion(active.map(\.id))
                beginActivity(active.first?.title ?? tr("拾流"))
                updateActivity(force:true)
            }
            if active.contains(where:{$0.session==Space.own}),callbacks[Space.own]==nil {
                _=session(Space.own)
                checkTransfers(in:Space.own,afterLaunch:true)
            }
        }
        #endif
    }
    func put(_ t:Transfer,persist:Bool=true){
        if let i=rows.firstIndex(where:{$0.id==t.id}) {
            let previous=rows[i]
            // Covers tiny files delivered directly to didFinishDownloadingTo.
            // lastProgressAt survives a retry even when the byte count resets.
            if previous.active && previous.lastProgressAt==nil && (t.receivedBytes ?? 0)>0 {
                DiagnosticLog.record(.firstByte,task:t.id,bytes:t.receivedBytes,elapsedMS:t.elapsedMS)
            }
            if !t.active || previous.generation != t.generation || previous.lastProgressAt != t.lastProgressAt {
                waitingNotices[t.id]=nil
            }
            if previous.phase != t.phase {
                switch t.phase {
                case .finished:DiagnosticLog.record(.completed,task:t.id,bytes:t.receivedBytes,elapsedMS:t.elapsedMS)
                case .failed:DiagnosticLog.record(.failed,task:t.id,bytes:t.receivedBytes,attempt:t.attempt,code:t.responseIssueCode,elapsedMS:t.elapsedMS)
                case .cancelled:DiagnosticLog.record(.cancelled,task:t.id,bytes:t.receivedBytes)
                case .paused:DiagnosticLog.record(.paused,task:t.id,bytes:t.receivedBytes,code:t.responseIssueCode)
                default:break
                }
            }
            if rows[i].generation != t.generation || !t.active {networkInterruptions.remove(rows[i].generation)}
            rows[i]=t
        }
        else {rows.insert(t,at:0)}
        if persist {t.write()}
        updateActivity(force:!t.active)
    }
    func noteWaiting(_ item:Transfer,code:Int?=nil){
        // One entry per stall, and at most one additional entry if the
        // transport later supplies a more specific numeric error.
        if let old=waitingNotices[item.id],old != 0 || code==nil {return}
        waitingNotices[item.id]=code ?? 0
        DiagnosticLog.record(.waiting,task:item.id,bytes:item.receivedBytes,attempt:item.attempt,code:code,elapsedMS:item.elapsedMS)
    }
    func enqueue(_ assets:[Resource],post:Post,album:Bool,retries:Int)->[UUID] {
        guard !assets.isEmpty else{return []}
        let total=max(post.historyKeys.count,Set(assets.map{$0.historyKey(site:post.site)}).count)
        let new=assets.map{Transfer(title:post.title,site:post.site,asset:$0,album:album,retries:RetryPolicy.count(retries),source:post.source,expectedCount:total)}
        // Send the first resume() before requesting UI or doing disk I/O for
        // the rest of a batch. start persists the real task IDs before resume.
        _=session(Space.own)
        batch.formUnion(new.map(\.id))
        rows.insert(contentsOf:new.reversed(),at:0)
        for item in new {
            DiagnosticLog.record(.queued,task:item.id)
            start(item)
            DiagnosticLog.record(.started,task:item.id,elapsedMS:item.elapsedMS)
        }
        confirmSubmission(new)
        #if MAIN_APP
        ContinuedDownloads.shared.track(new)
        #endif
        beginActivity(post.title)
        return new.map(\.id)
    }
    // Scheduling hints include an allowance for the headers. They are not
    // content lengths and must never be used to display download progress.
    func configure(_ task:URLSessionDownloadTask,request:URLRequest,expected:Int64?){
        task.priority=URLSessionTask.highPriority
        let headers=(request.allHTTPHeaderFields ?? [:]).reduce(0){n,pair in
            n+pair.key.utf8.count+pair.value.utf8.count+4
        }
        task.countOfBytesClientExpectsToSend=Int64(4096+headers+(request.url?.absoluteString.utf8.count ?? 0))
        if let expected,expected>0,expected<Int64.max-8192 {
            task.countOfBytesClientExpectsToReceive=expected+8192
        }
    }
    func start(_ source:Transfer) {
        if source.isStream {startStream(source);return}
        var item=source
        let index=max(0,item.attempt-item.retries)
        guard index<item.urls.count else{fail(item,"资源不可用，请重新解析。");return}
        let url=item.urls[index]
        var req=Resolver.request(url,site:item.site)
        req.timeoutInterval=TransferRecovery.requestTimeout
        if index>0 {item.usedBackup=true}
        item.generation=UUID()
        item.responseIssueCode=nil
        item.recordBytes(0,secondary:item.isSecond)
        item.phase = .running
        item.message=item.attempt>0 ? (index>0 ? tr("备用地址"):fmt("重试 %ld",item.attempt)) : item.isSecond ? (item.asset.kind == .live ? tr("实况视频"):tr("音轨")) : ""
        let partner=prepareCompanion(&item)
        defer {partner?.resume()}
        let probe=item.asset.kind == .video && !item.isSecond && item.plain != true && lanes>1
        if probe && startKnownSegments(item,url:url) {return}
        if probe {
            req.setValue("bytes=0-\(SegmentPlan.first-1)",forHTTPHeaderField:"Range")
            req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        }
        let task=session(item.session).downloadTask(with:req)
        var expected=SizeHeader.declared(url)
        if probe {expected=min(SegmentPlan.first,expected ?? SegmentPlan.first)}
        else if expected==nil && item.asset.kind != .video && !item.isSecond {expected=8*1024*1024}
        configure(task,request:req,expected:expected)
        task.taskDescription=item.generation.uuidString+(probe ? ":0":"")
        item.taskIDs=[(probe ? 0:-1):task.taskIdentifier]
        if item.attempt>0 {task.earliestBeginDate=Date(timeIntervalSinceNow:Double(min(5,item.attempt)))}
        put(item);task.resume()
    }
    func urlSession(_ session:URLSession,taskIsWaitingForConnectivity task:URLSessionTask){
        if let item=row(task,in:session){noteWaiting(item)}
    }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didWriteData bytesWritten:Int64,totalBytesWritten:Int64,totalBytesExpectedToWrite:Int64){
        guard var item=row(downloadTask,in:session) else{return}
        if item.isStream {
            streamProgress(item,task:downloadTask,bytes:totalBytesWritten,expected:totalBytesExpectedToWrite)
            return
        }
        if let part=segment(downloadTask),item.plan != nil,
           let http=downloadTask.response as? HTTPURLResponse,
           http.statusCode != 206 || totalBytesWritten==bytesWritten,
           !acceptSegmentHeaders(item,part:part,response:http) {
            item.responseIssueCode=http.statusCode
            item.diagnostic=http.statusCode==206 ? tr("分段信息已失效"):
                http.statusCode==200 ? tr("服务器不支持当前分段"):TransferIssue.http(http.statusCode)
            downloadTask.cancel();fallback(item);return
        }
        reportBytes(item,task:downloadTask,written:totalBytesWritten,expected:totalBytesExpectedToWrite)
    }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL) {
        guard var item=row(downloadTask,in:session) else{return}
        sessionResets.remove(item.session)
        if item.isStream {receiveStream(item,task:downloadTask,file:location);return}
        let http=downloadTask.response as? HTTPURLResponse
        let code=http?.statusCode ?? 0
        let mime=http?.mimeType ?? ""
        let partner=item.ownsCompanion(downloadTask)
        func invalid(_ reason:String){
            item.responseIssueCode=http?.statusCode
            if partner {companionFailed(item,reason:reason)}
            else {error(item,reason)}
        }
        if let idx=segment(downloadTask),!(idx==0 && code==200 && item.plan==nil) {
            if code==206,let http=http {
                receive(item,part:idx,response:http,path:location)
            } else {
                item.responseIssueCode=http?.statusCode
                item.diagnostic=code==200 ? tr("服务器不支持当前分段"):TransferIssue.http(code)
                fallback(item)
            }
            return
        }
        if code==206 {
            let value=http?.value(forHTTPHeaderField:"Content-Range")
            let length=(try? location.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0
            guard SegmentPlan.isCompleteRange(value,length:Int64(length)) else{invalid("文件返回不完整。");return}
        }
        guard (200...299).contains(code),!mime.contains("html"),!mime.contains("json"),!mime.contains("mpegurl") else {
            invalid(TransferIssue.http(code));return
        }
        if !partner && !item.isSecond && item.asset.kind != .video {
            if item.site == .web,mime.lowercased()=="image/svg+xml",let prefix=try? StreamFiles.prefix(location),
               String(decoding:prefix,as:UTF8.self).range(of:#"(?i)<svg[\s>]"#,options:.regularExpression) != nil {
                item.fileExt="svg";item.asset.codec="SVG"
            }else{
            guard let img=CGImageSourceCreateWithURL(location as CFURL,nil),CGImageSourceGetCount(img)>0,
                  let type=CGImageSourceGetType(img) as String? else {invalid("图片解码失败。");return}
            let ext=UTType(type)?.preferredFilenameExtension ?? ""
            item.fileExt=(ext=="jpeg" ? "jpg":ext.isEmpty ? "img":ext)
            item.asset.codec=PhotoVersion.format(ext)
            if let info=CGImageSourceCopyPropertiesAtIndex(img,0,nil) as? [CFString:Any] {
                item.asset.w=info[kCGImagePropertyPixelWidth] as? Int ?? item.asset.w
                item.asset.h=info[kCGImagePropertyPixelHeight] as? Int ?? item.asset.h
            }
            }
        } else if item.site == .web && item.asset.kind == .video && !item.dual {
            guard let data=try? StreamFiles.prefix(location),
                  let ext=StreamFiles.originalType(data,from:http?.url,mime:mime) else{
                invalid("平台未返回可保存的媒体文件。");return
            }
            item.fileExt=ext
        } else {
            guard let h=try? FileHandle(forReadingFrom:location) else{invalid("视频无法读取。");return}
            let data=(try? h.read(upToCount:128)) ?? Data()
            try? h.close()
            guard data.count>=12 && (["ftyp","moof","styp","moov","mdat"].contains(String(decoding:data[4..<8],as:UTF8.self)) || data.starts(with:Data("fLaC".utf8))) else {
                invalid("平台未返回可保存的媒体文件。");return
            }
        }
        let dest=(partner || item.isSecond) ? item.secondary:item.primary
        do {
            if let bytes=try? location.resourceValues(forKeys:[.fileSizeKey]).fileSize {
                item.recordBytes(Int64(bytes),secondary:partner || item.isSecond)
            }
            try? FileManager.default.removeItem(at:dest)
            try FileManager.default.moveItem(at:location,to:dest)
        } catch {
            if partner {invalid("写入失败，请检查剩余空间。")}
            else {fail(item,"写入失败，请检查剩余空间。")}
            return
        }
        if partner {companionProgress(item,fraction:1,saved:true);return}
        advance(item)
    }
    func advance(_ original:Transfer) {
        var item=original
        item.handoffs=nil;item.taskIDs=nil
        if item.dual && !item.isSecond {takeCompanion(item)}
        else {finish(item)}
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError e:Error?) {
        guard var item=row(task,in:session) else{return}
        if let e {item.responseIssueCode=(e as? URLError)?.code.rawValue}
        if item.isStream {
            if let error=e,let index=segment(task),item.taskIDs?[index]==task.taskIdentifier {
                streamFailed(item,index:index,reason:TransferIssue.network(error),code:item.responseIssueCode)
            }
            return
        }
        if item.ownsCompanion(task) {
            if let e {companionFailed(item,reason:TransferIssue.network(e),network:e as? URLError)}
            return
        }
        guard let e else{
            if networkInterruptions.contains(item.generation) || (item.handoffs ?? 0)>=TransferRecovery.maxHandoffs {
                checkTransfers(in:item.session)
            }
            return
        }
        let issue=TransferIssue.network(e)
        item.diagnostic=issue
        if handleInterruption(e,item:item) {return}
        if segment(task) != nil {
            if item.plan != nil {segmentInterrupted(item,reason:issue)}
            else {fallback(item)}
            return
        }
        error(item,issue)
    }
    func error(_ item:Transfer,_ reason:String){
        var t=item
        t.diagnostic=tr(reason)
        t.attempt+=1
        if t.attempt<t.urls.count+t.retries {
            DiagnosticLog.record(.retry,task:t.id,bytes:t.receivedBytes,attempt:t.attempt,code:t.responseIssueCode)
            t.progress=t.isSecond ? 0.55:t.companionProgress
            start(t)
        } else {fail(t,reason)}
    }
    func fail(_ item:Transfer,_ reason:String){
        cancelCompanion(item)
        var t=item;t.companion=nil;t.phase = .failed;t.diagnostic=tr(reason);t.message=tr(reason);put(t)
    }
    func finish(_ input:Transfer) {
        guard processing.insert(input.id).inserted else{return}
        #if MAIN_APP
        ProcessingWindow.shared.begin(input.id)
        #endif
        var t=input
        t.responseIssueCode=nil
        t.phase = .processing;t.progress=0.96
        t.message=t.asset.kind == .live ? tr("合成实况"):t.dual ? tr("合并音视频"):tr("保存中")
        put(t)
        DiagnosticLog.record(.processing,task:t.id,bytes:t.receivedBytes,elapsedMS:t.elapsedMS)
        Task {
            defer {
                #if MAIN_APP
                ProcessingWindow.shared.end(input.id)
                #endif
                processing.remove(t.id);release(t.session)
            }
            do {
                if t.asset.kind == .live {
                    try await Library.pair(t.primary,motion:t.secondary,output:t.resultURL,video:t.file("paired.mov"))
                } else if t.dual {
                    try await Library.merge(t.primary,audio:t.secondary,out:t.resultURL)
                }
                if t.album && !t.saved {
                    do {try await Library.add(t);t.saved=true}
                    catch {
                        DiagnosticLog.record(.albumFailed,task:t.id,bytes:t.receivedBytes)
                        // The final file is complete. A PhotoKit error can be
                        // retried from Downloads without rebuilding the media.
                        t.phase = .finished;t.progress=1
                        t.message=tr("已下载，未存入相册")
                        put(t)
                        return
                    }
                }
                t.phase = .finished;t.progress=1
                t.message=t.saved ? (t.asset.kind == .live ? tr("实况已存入相册"):tr("已存入相册")):tr("已保存在下载中")
                if t.usedBackup {t.message += tr(" · 使用备用源")}
                put(t)
            }catch{
                let detail=(error as? Problem)?.errorDescription ?? (tr("媒体处理失败")+" · "+String((error as NSError).code))
                fail(t,detail+(t.exportFiles.isEmpty ? "" : tr(" 原件已保留。")))
            }
        }
    }
    /// Export a finished local file without queuing another download or rebuilding
    /// a Live Photo. Keep the finished record intact even if PhotoKit fails.
    func saveExisting(_ item:Transfer) async throws {
        try Task.checkCancellation()
        guard var t=rows.first(where:{$0.id==item.id && $0.generation==item.generation}),
              t.phase == .finished,processing.insert(t.id).inserted else{throw CancellationError()}
        defer {processing.remove(t.id);release(t.session)}
        let files=t.asset.kind == .live ? [t.resultURL,t.file("paired.mov")]:[t.resultURL]
        guard files.allSatisfy({FileManager.default.isReadableFile(atPath:$0.path)}) else{
            throw Problem("本机文件不完整，请重新下载。")
        }
        guard await Library.prepare() else{
            DiagnosticLog.record(.albumFailed,task:t.id,bytes:t.receivedBytes)
            throw Problem("请允许添加到相册，文件仍保留在下载中。")
        }
        try Task.checkCancellation()
        guard rows.contains(where:{$0.id==t.id && $0.generation==t.generation && $0.phase == .finished}) else{
            throw CancellationError()
        }
        #if MAIN_APP
        ProcessingWindow.shared.begin(t.id)
        defer {ProcessingWindow.shared.end(t.id)}
        #endif
        // Once PhotoKit commits, record the result even if the caller went away.
        do {try await Library.add(t)}
        catch {
            DiagnosticLog.record(.albumFailed,task:t.id,bytes:t.receivedBytes)
            throw error
        }
        guard rows.contains(where:{$0.id==t.id && $0.generation==t.generation && $0.phase == .finished}) else{return}
        t.saved=true;t.album=true;t.generation=UUID()
        t.message=t.asset.kind == .live ? tr("实况已存入相册"):tr("已存入相册")
        if t.usedBackup {t.message+=tr(" · 使用备用源")}
        put(t)
    }
    func retry(_ item:Transfer) {
        guard var t=rows.first(where:{$0.id==item.id && $0.generation==item.generation}),
              t.phase == .failed || t.phase == .cancelled else{return}
        DiagnosticLog.record(.retry,task:t.id,bytes:t.receivedBytes,attempt:0,code:t.responseIssueCode)
        t.session=Space.own
        t.handoffs=nil
        batch.insert(t.id)
        #if MAIN_APP
        ContinuedDownloads.shared.track([t])
        #endif
        beginActivity(t.title)
        if t.isStream && !FileManager.default.fileExists(atPath:t.primary.path) {
            if [401,403,404,410].contains(t.responseIssueCode ?? 0) ||
                t.message==tr(StreamIssue.failed.rawValue) || t.message==tr(StreamIssue.malformed.rawValue){
                dropStream(t,files:true)
            }
            t.attempt=0;startStream(t);return
        }
        if t.plan != nil && t.phase == .failed {
            if t.attempt<=t.retries {t.attempt=0}
            restoreParts(t)
            return
        }
        clearParts(t);t.plan=nil
        if FileManager.default.fileExists(atPath:t.primary.path) && (!t.dual || FileManager.default.fileExists(atPath:t.secondary.path)) {
            finish(t)
        } else {
            t.attempt=0;t.progress=0;t.isSecond=t.dual && FileManager.default.fileExists(atPath:t.primary.path)
            start(t)
        }
    }
    func cancel(_ item:Transfer){
        guard var t=rows.first(where:{$0.id==item.id && $0.generation==item.generation}),
              t.canPause || t.canResume || t.phase == .waiting else{return}
        stopTasks(t)
        if t.isStream {dropStream(t,files:true)}
        cancelCompanion(t)
        clearParts(t)
        t.plan=nil;t.companion=nil;t.phase = .cancelled;t.message=tr("已停止");put(t)
    }
    func remove(_ item:Transfer){
        guard !processing.contains(item.id),rows.contains(where:{
            $0.id==item.id && $0.generation==item.generation && !$0.active
        }) else{return}
        if item.canResume {stopTasks(item);cancelCompanion(item)}
        if item.isStream {dropStream(item,files:false)}
        PhotoIndex.preserveBeforeRemoval(item)
        try? FileManager.default.removeItem(at:item.folder)
        rows.removeAll{$0.id==item.id}
    }
    var flushed=Set<String>()
    func urlSessionDidFinishEvents(forBackgroundURLSession session:URLSession) {
        guard let name=session.configuration.identifier,sessions[name] === session else{return}
        flushed.insert(name)
        checkTransfers(in:name)
        release(name)
    }
    func release(_ name:String){
        guard flushed.contains(name),!recoveryChecks.contains(name),!pendingValidation.values.contains(name),
              !rows.contains(where:{$0.session==name && (processing.contains($0.id) || joining.contains($0.id))}) else{return}
        guard let handlers=callbacks.removeValue(forKey:name) else{return}
        flushed.remove(name)
        handlers.forEach{$0()}
    }
    #if MAIN_APP
    func activityPreferenceChanged(_ enabled:Bool){
        batch.removeAll()
        if !enabled {
            activity=nil
            for existing in Activity<TransferAttributes>.activities {
                Task {await existing.end(nil,dismissalPolicy:.immediate)}
            }
            return
        }
        let current=rows.filter(\.active)
        guard let first=current.first else{return}
        batch=Set(current.map(\.id))
        beginActivity(first.title)
        updateActivity(force:true)
    }
    #endif
    func beginActivity(_ title:String) {
        #if MAIN_APP
        guard !ContinuedDownloads.shared.isManaging else{return}
        guard activity==nil,UIApplication.shared.applicationState == .active,ActivityAuthorizationInfo().areActivitiesEnabled,Space.defaults.object(forKey:"activity") as? Bool != false else{return}
        let state=TransferAttributes.ContentState(progress:0,detail:tr("正在下载"),total:batch.count,ended:false)
        activity=try? Activity.request(attributes:TransferAttributes(title:String(title.prefix(52))),content:ActivityContent(state:state,staleDate:Date(timeIntervalSinceNow:1800)),pushType:nil)
        #endif
    }
    func updateActivity(force:Bool){
        #if MAIN_APP
        guard let activity=activity else {
            if force {batch.formIntersection(rows.lazy.filter(\.active).map(\.id))}
            return
        }
        guard force || Date().timeIntervalSince(previous)>1.2 else{return}
        let items=rows.filter{batch.contains($0.id)}
        guard !items.isEmpty else{return}
        previous=Date()
        let done=items.filter{$0.phase == .finished}.count
        let ended=items.allSatisfy{!$0.active}
        let value=items.map(\.progress).reduce(0,+)/Double(items.count)
        let detail:String
        if ended {
            detail=items.contains(where:\.canResume) ? tr("已暂停"):fmt("已完成 %ld / %ld 项",done,items.count)
        }else if done==0,let current=items.first(where:\.active),items.filter(\.active).allSatisfy({$0.progress<0.01}) {
            let bytes=items.filter(\.active).reduce(Int64(0)){$0+min(Int64.max-$0,$1.receivedBytes ?? 0)}
            if bytes>0 {detail=fmt("已接收 %@",ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file))}
            else {detail=current.message.isEmpty ? tr("正在连接"):current.message}
        }else {detail=fmt("%ld 项 · 已完成 %ld",items.count,done)}
        let state=TransferAttributes.ContentState(progress:value,detail:detail,total:items.count,ended:ended)
        let content=ActivityContent(state:state,staleDate:Date(timeIntervalSinceNow:900))
        if ended {
            self.activity=nil;batch.removeAll()
            Task{await activity.end(content,dismissalPolicy:.after(Date(timeIntervalSinceNow:30)))}
        } else { Task{await activity.update(content)} }
        #endif
    }
}
