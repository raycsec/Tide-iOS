import Foundation

enum DiagnosticEvent:String,Codable,CaseIterable,Sendable {
    case queued, started, registered, firstByte, background, foreground, waiting, retry, recovery
    case paused, resumed, cancelled, failed, processing, completed, albumFailed
    case continued, expired, backgroundDenied, transportReplay, prepare, prepared, resolve, resolveFailed
    case resolved, resolveRetry, resolveCancelled, resolveWarning, operation, operationError, lookup
    case request, response, httpFailure, apiFailure, transportError, metrics, decodingError, selection, saved
    case crash, hang, cpuException, diskException, launchDiagnostic, memoryWarning, memoryException, systemDiagnostic

    var label:String {
        switch self {
        case .queued:return tr("进入下载队列")
        case .started:return tr("启动传输")
        case .registered:return tr("系统已登记请求")
        case .firstByte:return tr("收到首字节")
        case .background:return tr("切入后台")
        case .foreground:return tr("回到前台")
        case .waiting:return tr("等待传输")
        case .retry:return tr("重试传输")
        case .recovery:return tr("恢复传输任务")
        case .paused:return tr("暂停传输")
        case .resumed:return tr("继续传输")
        case .cancelled:return tr("取消传输")
        case .failed:return tr("传输失败")
        case .processing:return tr("处理媒体文件")
        case .completed:return tr("下载完成")
        case .albumFailed:return tr("存入相册失败")
        case .continued:return tr("后台处理已启动")
        case .expired:return tr("后台时间已到")
        case .backgroundDenied:return tr("后台调度未获准")
        case .transportReplay:return tr("同一请求再次发送")
        case .prepare:return tr("开始准备下载")
        case .prepared:return tr("下载准备完成")
        case .resolve:return tr("开始解析链接")
        case .resolveFailed:return tr("链接解析失败")
        case .resolved:return tr("解析结果")
        case .resolveRetry:return tr("解析重试")
        case .resolveCancelled:return tr("取消解析")
        case .resolveWarning:return tr("解析警告")
        case .operation:return tr("操作")
        case .operationError:return tr("操作失败")
        case .lookup:return tr("预览来源")
        case .request:return tr("发出请求")
        case .response:return tr("收到响应")
        case .httpFailure:return tr("HTTP 异常")
        case .apiFailure:return tr("接口返回错误")
        case .transportError:return tr("网络错误")
        case .metrics:return tr("网络耗时")
        case .decodingError:return tr("数据校验失败")
        case .selection:return tr("选定规格")
        case .saved:return tr("已存入相册")
        case .crash:return tr("崩溃报告")
        case .hang:return tr("卡顿报告")
        case .cpuException:return tr("CPU 异常")
        case .diskException:return tr("磁盘写入异常")
        case .launchDiagnostic:return tr("启动诊断")
        case .memoryWarning:return tr("内存警告")
        case .memoryException:return tr("内存超限终止")
        case .systemDiagnostic:return tr("系统诊断")
        }
    }
    var isProblem:Bool {
        switch self {
        case .operationError,.retry,.recovery,.backgroundDenied,.transportReplay,.failed,.albumFailed,.expired,.resolveFailed,.resolveRetry,.resolveWarning,
             .httpFailure,.apiFailure,.transportError,.decodingError,.crash,.hang,.cpuException,.diskException,.memoryException,.memoryWarning:return true
        default:return false
        }
    }
}

struct DiagnosticEntry:Codable,Identifiable,Sendable {
    let id:UUID
    let date:Date
    let event:DiagnosticEvent
    private let shortID:UInt32?
    let bytes:Int64?
    let attempt:Int?
    let code:Int?
    let elapsedMS:Int?
    let count:Int?

    // Keep v1 entries readable. These additional fields are absent in old runs.
    let trace: String?
    let fields: [String:String]?
    let systemReport: Data?
    let processID:Int32?
    let build:String?
    private static let os: String = {
        let n=ProcessInfo.processInfo.operatingSystemVersion
        return "\(n.majorVersion).\(n.minorVersion).\(n.patchVersion)"
    }()
    let osVersion:String?
    let process:String?
    private static let appBuild=Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String
    var hasReport:Bool { systemReport != nil }
    var reportName:String {"MetricKit-"+String(id.uuidString.prefix(12))+".json"}
    private static let firstFields=[
        "operation","stage","method","host","route","status","server.code","server.error_code",
        "server.errno","server.message","server.msg","error.domain","error.code","error.message",
        "cause1.domain","cause1.code","reason","failure","part","range","retry_source","result",
        "signal","exception_type","exception_code","hang_ms","report_start","report_end","request_id"
    ]
    private static let featured=Set(firstFields)
    var detail:String {
        // Put protocol diagnostics above process metadata. Full event IDs
        // remain in JSONL, and --context also accepts the TXT prefix.
        var lines=[String]()
        if let fields {
            for key in Self.firstFields {
                if let value=fields[key] {lines.append(key+"="+value)}
            }
        }
        if let trace {lines.append("trace="+trace)}
        lines.append("event_prefix="+String(id.uuidString.prefix(18)))
        if let processID {lines.append("pid="+String(processID))}
        if let build {lines.append("build="+build)}
        if let process {lines.append("process="+process)}
        if let osVersion {lines.append("os="+osVersion)}
        if let fields {
            for key in fields.keys.filter({!Self.featured.contains($0)}).sorted() {
                if let value=fields[key] {lines.append(key+"="+value)}
            }
        }
        if hasReport {lines.append("report="+reportName)}
        return lines.joined(separator:"\n")
    }
    var technical:String {
        var fields=["event="+event.rawValue,"at="+Self.stamp.string(from:date)]
        if let task {fields.append("task="+task)}
        if let attempt {fields.append("attempt=\(attempt)")}
        if let code {fields.append("code=\(code)")}
        if let count {fields.append("count=\(count)")}
        if let bytes {fields.append("bytes=\(bytes)")}
        if let elapsedMS {fields.append("elapsed_ms=\(elapsedMS)")}
        fields.append(detail)
        return fields.joined(separator:"\n")
    }
    var summary:String {
        guard let fields else{return ""}
        if fields["operation"]=="background.system_task",
           let state=fields["system_state"],let received=fields["system_received_bytes"],let app=fields["app_bytes"] {
            let pending=fields["awaiting_file"]=="true" ? " · awaiting_file":""
            return "URLSession.\(state) · \(received) B · app=\(app) B"+pending
        }
        if event == .backgroundDenied,let fallback=fields["fallback"] {
            let domain=fields["error.domain"] ?? "background"
            return domain+" · fallback="+fallback
        }
        let keys=["operation","progress_origin","method","status","server.code","server.error_code","server.errno","server.message","error.domain","error.code","error.message","reason","host","route","stage","platform","failure","media","resolution","signal","hang_ms","outcome"]
        return keys.compactMap{fields[$0]}.filter{!$0.isEmpty && $0 != "[redacted]"}.joined(separator:" · ")
    }
    var category:String {
        switch event {
        case .crash,.hang,.cpuException,.diskException,.launchDiagnostic,.memoryWarning,.memoryException,.systemDiagnostic:return "system"
        case .resolve,.resolved,.resolveFailed,.resolveRetry,.resolveCancelled,.resolveWarning:return "parse"
        case .request,.response,.httpFailure,.apiFailure,.transportError,.transportReplay,.metrics,.decodingError:return "http"
        case .foreground,.background,.operation,.operationError,.lookup,.selection:return "action"
        default:return "transfer"
        }
    }
    var priority:Int {
        switch event {
        case .crash,.hang,.cpuException,.diskException,.memoryException:return 6
        case .resolveFailed,.failed,.operationError,.albumFailed,.transportError,.httpFailure,.apiFailure,.decodingError:return 5
        case .resolveWarning,.resolveRetry,.retry,.recovery,.expired,.backgroundDenied,.transportReplay,.memoryWarning:return 4
        case .resolved,.completed,.saved:return 3
        case .resolve,.started,.queued,.processing,.operation,.lookup,.selection,.response:return 2
        default:return 1
        }
    }
    var headline:String {
        let keys=["server.code","server.error_code","server.errno","status","error.domain","reason","operation","media"]
        let item=keys.lazy.compactMap{fields?[$0]}.first
        let list:[String?]=[fields?["platform"],event.label,item]
        return list.compactMap{$0}.filter{!$0.isEmpty}.joined(separator:" · ")
    }
    var task:String? {shortID.map {String(format:"%08X",$0)}}
    func matchesTask(_ key:String)->Bool {
        if key.count>8,let extended=fields?["transfer_id"] {return key==extended}
        return task==String(key.prefix(8))
    }
    fileprivate init(_ event:DiagnosticEvent,task:UUID?,bytes:Int64?,attempt:Int?,code:Int?,elapsedMS:Int?,count:Int?,trace:UUID?,fields:[String:String],systemReport:Data?){
        id=UUID()
        date=Date()
        self.event=event
        shortID=task.flatMap{UInt32($0.uuidString.prefix(8),radix:16)}
        self.bytes=bytes
        self.attempt=attempt
        self.code=code
        self.elapsedMS=elapsedMS
        self.count=count
        self.trace=trace.map{ RequestTrace.short($0) }
        self.fields=fields.isEmpty ? nil:fields
        self.systemReport=systemReport
        processID=ProcessInfo.processInfo.processIdentifier
        build=Self.appBuild
        osVersion=Self.os
        #if MAIN_APP
        process="app"
        #else
        process="share"
        #endif
    }
    private static let stamp:DateFormatter = {
        let f=DateFormatter()
        f.locale=Locale(identifier:"en_US_POSIX")
        f.dateFormat="yyyy-MM-dd HH:mm:ss.SSS ZZZZZ"
        return f
    }()
    var line:String {
        var fields=[Self.stamp.string(from:date),event.rawValue,event.label]
        if let task {fields.append("#"+task)}
        if let bytes {fields.append("\(bytes) B")}
        if let attempt {fields.append(fmt("尝试 %ld",attempt))}
        if let code {fields.append(String(format:tr("代码 %ld"),code))}
        if let elapsedMS {fields.append("\(elapsedMS) ms")}
        if let count {fields.append(fmt("%ld 项",count))}
        return fields.joined(separator:" · ")+(detail.isEmpty ? "":"\n"+detail)
    }

    // Flat on disk, chronological in the exported JSON Lines. A MetricKit
    // payload is its own JSON member so tools do not need to decode base64.
    func jsonLine(_ stamp:ISO8601DateFormatter) throws -> Data {
        var row:[String:Any]=["schema":2,"event":event.rawValue,"at":stamp.string(from:date),
                             "event_id":id.uuidString,"category":category,"problem":event.isProblem]
        row["pid"]=processID
        row["build"]=build
        row["os"]=osVersion
        row["process"]=process
        row["trace"]=trace
        row["task"]=task
        row["code"]=code
        row["attempt"]=attempt
        row["bytes"]=bytes
        row["count"]=count
        row["elapsed_ms"]=elapsedMS
        row["fields"]=fields
        if hasReport {row["report"]=reportName}
        return try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys,.withoutEscapingSlashes])
    }
}

/// For reports delivered on a later launch, match the affected process
/// during the incident, never the process which received the report.
struct DiagnosticContext:Equatable,Sendable {
    let eventID:UUID
    let start:Date
    let end:Date
    let pid:Int32?
    let build:String?
    init(_ entry:DiagnosticEntry) {
        eventID=entry.id
        if let meta=entry.fields,meta["producer"]=="MetricKit" {
            let iso=ISO8601DateFormatter()
            iso.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
            let from=meta["report_start"].flatMap{iso.date(from:$0)}
            let to=meta["report_end"].flatMap{iso.date(from:$0)}
            start=(from ?? to ?? entry.date).addingTimeInterval(-60)
            end=(to ?? from ?? entry.date).addingTimeInterval(10)
            pid=meta["process_id"].flatMap{Int32($0)}
            build=meta["build"]
        } else {
            start=entry.date.addingTimeInterval(-60)
            end=entry.date.addingTimeInterval(10)
            pid=entry.processID
            build=entry.build
        }
    }
    func includes(_ row:DiagnosticEntry)->Bool {
        if row.id==eventID {return true}
        guard row.date>=start,row.date<=end else{return false}
        if let pid,row.processID != pid {return false}
        if let build,!build.isEmpty,row.build != build {return false}
        return true
    }
}

struct DiagnosticPackage:Identifiable,Sendable {
    let id:UUID
    let start:Date
    let end:Date
    let count:Int
    let problems:Int
    let bytes:Int64
    let isExtension:Bool
    let highlight: String
    let rank: Int
    let technicalCount:Int
    static func make(id:UUID,rows:[DiagnosticEntry],bytes:Int64,share:Bool,previous:DiagnosticPackage?=nil)->DiagnosticPackage? {
        guard let start=rows.map(\.date).min(),let end=rows.map(\.date).max(),let best=rows.max(by:{
            $0.priority==$1.priority ? $0.date<$1.date:$0.priority<$1.priority
        }) else{return nil}
        let keep=(previous?.rank ?? 0)>best.priority
        return DiagnosticPackage(id:id,start:previous?.start ?? start,end:max(previous?.end ?? end,end),
            count:(previous?.count ?? 0)+rows.count,problems:(previous?.problems ?? 0)+rows.filter{$0.event.isProblem}.count,
            bytes:bytes,isExtension:share,highlight:keep ? (previous?.highlight ?? best.headline):best.headline,
            rank:max(previous?.rank ?? 0,best.priority),technicalCount:(previous?.technicalCount ?? 0)+rows.filter{$0.priority>1}.count)
    }
}

/// IDs in the internal JSONL have an ASCII spelling in both schemas. Use
/// those bytes to skip unrelated rows, always retaining the typed predicate
/// as the authority (including a v1 row's numeric shortID).
struct DiagnosticLookup:Sendable {
    let bytes:Data
    init?(request:String?=nil,trace:String?=nil,task:String?=nil) {
        if let value=request ?? trace {
            guard (8...64).contains(value.utf8.count),value.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0==45
            }) else{return nil}
            bytes=Data(value.utf8)
        } else if let task,task.count>=8,let short=UInt32(task.prefix(8),radix:16) {
            bytes=Data(String(short).utf8)
        } else{return nil}
    }
}

enum DiagnosticLog {
    static let changed=Notification.Name("TideDiagnosticLogChanged")
    static let maximumBytes=20_000_000
    static let retentionDays=7
    private static let maximumPackages=128
    /// The reserve belongs to real downloads. Below it, only remove older
    /// packages and stop appending or rewriting partially expired files.
    struct Retention:Sendable {
        let bytes:Int
        let days:Int
        let writable:Bool

        init(headroom:Int64?) {
            guard let headroom else {
                bytes=maximumBytes;days=retentionDays;writable=false
                return
            }
            if headroom < 64 << 20 {
                bytes=2_000_000;days=1;writable=false
            } else if headroom < 256 << 20 {
                bytes=8_000_000;days=3;writable=true
            } else {
                bytes=maximumBytes;days=retentionDays;writable=true
            }
        }

        static func current(at root:URL)->Self {
            #if os(iOS)
            return Self(headroom:DownloadBudget.freeBytes(at:root).map{max(0,$0-DownloadBudget.reserve)})
            #else
            // Command-line checks inject pressure instead of depending on
            // how much space the host running those checks happens to have.
            return Self(headroom:.max)
            #endif
        }
    }
    // Rotate before the whole cache fills. Rewriting a 20 MB active log for
    // every few new lines would multiply disk writes during long downloads.
    private static let rotationBytes=4_000_000
    static var sharedDirectory: URL {
        let base=Space.shared?.appendingPathComponent("Library/Caches",isDirectory:true) ?? URL.cachesDirectory
        return base.appendingPathComponent("TideDiagnostics",isDirectory:true)
    }
    static var directory:URL {
        #if MAIN_APP && os(iOS)
        return LocalFiles.logs
        #else
        return sharedDirectory
        #endif
    }
    private static let enabledKey="diagnostics.enabled"
    static var isEnabled:Bool {Space.defaults.object(forKey:enabledKey) as? Bool ?? true}
    static func setEnabled(_ flag:Bool){
        Space.defaults.set(flag,forKey:enabledKey)
        notify()
    }
    private static func notify(){
        DispatchQueue.main.async {NotificationCenter.default.post(name:changed,object:nil)}
    }

    private static let queue=DispatchQueue(label:"app.raysec.tide.diagnostics",qos:.utility)
    // Bound submissions before dispatch. A slow disk must not turn the GCD
    // queue itself into an unbounded buffer of events or MetricKit payloads.
    private static let submissionLock=NSLock()
    private static var pendingCost=0
    private static var pending=[DiagnosticEntry]()
    // Accessed only on queue. The extension has its own process and run ID.
    private static var current:UUID?
    private static var retryWritesAfter:ContinuousClock.Instant?
    private static var summaries=[UUID:DiagnosticPackage]()
    private static let encoder=JSONEncoder()
    private static let decoder=JSONDecoder()
    #if MAIN_APP
    private static let prefix="app-"
    #else
    private static let prefix="share-"
    #endif

    static func record(_ event:DiagnosticEvent, task:UUID?=nil, bytes:Int64?=nil, attempt:Int?=nil,
                       code:Int?=nil, elapsedMS:Int?=nil, count:Int?=nil, trace:UUID?=nil,
                       fields:@autoclosure ()->[String:String]=[:],systemReport:Data?=nil,
                       file:StaticString=#fileID,line:UInt=#line,function:StaticString=#function) {
        guard isEnabled else{return}
        var metadata=fields()
        if let batch=RequestTrace.linkBatch {for (key,value) in batch {metadata[key]=value}}
        // The short display key is retained for v1 exports. A second, longer
        // prefix disambiguates tasks with colliding eight-character IDs.
        if let task {metadata["transfer_id"]=RequestTrace.short(task)}
        if (event == .retry || event == .resolveRetry || event == .recovery) && metadata["retry_source"]==nil {
            metadata["retry_source"]="application"
        }
        metadata["at_source"]="\(file):\(line)"
        metadata["function"]=String(describing:function)
        guard metadata.count<=256,(systemReport?.count ?? 0)<=4_000_000 else{return}
        var characters=0
        for (key,value) in metadata {
            characters+=key.utf8.count+value.utf8.count
            if characters>64*1024 {return}
        }
        // Worst-case JSON escaping and base64 expansion, with room for the
        // fixed schema, keep a single batch below the total disk budget.
        let cost=2048+characters*6+metadata.count*8+(systemReport?.count ?? 0)*2
        let entry=DiagnosticEntry(event,task:task,bytes:bytes,attempt:attempt,code:code,elapsedMS:elapsedMS,count:count,trace:trace ?? RequestTrace.current,fields:metadata,systemReport:systemReport)
        let schedule=submissionLock.withLock {
            guard pending.count<1024,pendingCost+cost<=12_000_000 else{return false}
            pendingCost+=cost
            pending.append(entry)
            return pending.count==1
        }
        if schedule {queue.async {flush()}}
    }
    private struct File {
        let id:UUID
        let url:URL
        let size:Int
        let cost:Int
        let modified:Date
        let created:Date
        let isExtension:Bool
    }
    private static func files(_ root:URL)throws->[File] {
        let keys:[URLResourceKey]=[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.totalFileAllocatedSizeKey,
                                   .contentModificationDateKey,.creationDateKey]
        let paths=try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:keys,options:.skipsHiddenFiles)
        return paths.compactMap {url -> File? in
            guard url.pathExtension=="jsonl" else{return nil}
            let name=url.deletingPathExtension().lastPathComponent
            let share=name.hasPrefix("share-")
            guard share || name.hasPrefix("app-"),
                  let id=UUID(uuidString:String(name.dropFirst(share ? 6:4))) else{return nil}
            guard let info=try? url.resourceValues(forKeys:Set(keys)),
                  info.isRegularFile==true,info.isSymbolicLink != true,
                  let bytes=info.fileSize,bytes>=0,let date=info.contentModificationDate else{return nil}
            return File(id:id,url:url,size:bytes,cost:max(bytes,info.totalFileAllocatedSize ?? 0),
                        modified:date,created:info.creationDate ?? date,isExtension:share)
        }.sorted{$0.modified<$1.modified}
    }
    private static func coordinated<T>(_ fallback:T,_ body:@escaping (URL)throws->T)->T {
        var root=directory
        #if MAIN_APP && os(iOS)
        do { try LocalFiles.prepare(root) } catch { return fallback }
        #else
        do {try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)}
        catch {return fallback}
        #endif
        guard (try? FileManager.default.attributesOfItem(atPath:root.path)[.type] as? FileAttributeType) == .typeDirectory
        else{return fallback}
        var flags=URLResourceValues()
        flags.isExcludedFromBackup=true
        try? root.setResourceValues(flags)
        var result=fallback
        #if canImport(Darwin)
        var error:NSError?
        let coordinator=NSFileCoordinator(filePresenter:nil)
        coordinator.coordinate(writingItemAt:root,options:.forMerging,error:&error,byAccessor:{folder in
            guard (try? FileManager.default.attributesOfItem(atPath:folder.path)[.type] as? FileAttributeType) == .typeDirectory else{return}
            do {result=try body(folder)} catch {result=fallback}
        })
        return error==nil ? result:fallback
        #else
        do {result=try body(root)} catch {result=fallback}
        return result
        #endif
    }
    private static func removeFile(_ file:File)throws {
        try FileManager.default.removeItem(at:file.url)
        summaries[file.id]=nil
        if current==file.id {current=nil}
    }
    // Share extensions cannot access the host app’s Documents folder.
    // Take closed packages under the same coordinator used by the writer.
    #if MAIN_APP && os(iOS)
    private static func receiveShareLogs() {
        let source = sharedDirectory
        guard Space.shared != nil, StorageMaintenance.directory(source),
              (try? LocalFiles.prepare(directory)) != nil else { return }
        var issue: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: source, options: .forMerging, error: &issue) { path in
            guard StorageMaintenance.directory(path), LocalFiles.accessible(directory),
                  let incoming = try? files(path) else { return }
            for file in incoming where file.isExtension && file.cost <= maximumBytes {
                let target = directory.appendingPathComponent(file.url.lastPathComponent)
                guard !FileManager.default.fileExists(atPath: target.path) else { continue }
                try? FileManager.default.moveItem(at: file.url, to: target)
            }
        }
    }
    #endif
    // A failed atomic write or an old format can leave files which are not
    // valid packages. This private cache contains no account or media files.
    private static func cleanDebris(_ root:URL,all:Bool,days:Int=retentionDays)throws {
        #if MAIN_APP && os(iOS)
        // The public log folder may also contain files placed there by the user.
        if root.lastPathComponent == LocalFiles.logs.lastPathComponent { return }
        #endif
        let fm=FileManager.default
        let packages=Set(try files(root).map{$0.url.lastPathComponent})
        let cutoff=Date(timeIntervalSinceNow:-Double(days)*86400)
        for url in try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil) {
            guard !packages.contains(url.lastPathComponent),
                  let info=try? fm.attributesOfItem(atPath:url.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let modified=info[.modificationDate] as? Date else{continue}
            if all || modified<cutoff || url.pathExtension=="jsonl" {
                try fm.removeItem(at:url)
            }
        }
    }
    private static func write(_ data:Data,to url:URL)throws {
        #if os(iOS)
        try data.write(to:url,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to:url,options:.atomic)
        #endif
    }
    private static func encode(_ rows:[DiagnosticEntry])throws->Data {
        var data=Data()
        for row in rows {data.append(try encoder.encode(row));data.append(10)}
        return data
    }
    private static func read(_ file:File,offset:Int=0,limit:Int=Int.max,lookup:DiagnosticLookup?=nil,accept:(DiagnosticEntry)->Bool={_ in true})throws->[DiagnosticEntry] {
        guard limit>0,file.size>0,file.size<=maximumBytes else{return []}
        let bytes=try Data(contentsOf:file.url,options:.mappedIfSafe)
        var rows=[DiagnosticEntry](),skipped=0
        var end=bytes.endIndex
        while end>bytes.startIndex && rows.count<limit {
            if bytes[end-1]==10 {end-=1}
            let start=bytes[..<end].lastIndex(of:10).map{$0+1} ?? bytes.startIndex
            defer {end=start}
            if skipped<offset {skipped+=1;continue}
            let encoded=bytes[start..<end]
            if let lookup,encoded.range(of:lookup.bytes)==nil {continue}
            if let row=try? decoder.decode(DiagnosticEntry.self,from:encoded),accept(row) {rows.append(row)}
        }
        return rows
    }
    private static func trim(_ root:URL,reserving bytes:Int=0,policy:Retention?=nil)throws->[File] {
        let limits=policy ?? Retention.current(at:root)
        var list=try files(root)
        let cutoff=Date(timeIntervalSinceNow:-Double(limits.days)*86400)
        var changedFiles=false
        for file in list {
            if file.modified<cutoff || file.size==0 || file.cost>limits.bytes {
                try removeFile(file)
                changedFiles=true
            }else if file.created<cutoff && (summaries[file.id]?.start ?? .distantPast)<cutoff {
                let rows=try read(file)
                let kept=rows.filter{$0.date>=cutoff}
                if kept.isEmpty || (!limits.writable && kept.count<rows.count) {try removeFile(file)}
                else if kept.count<rows.count {
                    try write(encode(kept.reversed()),to:file.url)
                    summaries[file.id]=nil
                }else{continue}
                changedFiles=true
            }
        }
        if changedFiles {list=try files(root)}
        if bytes>0,let active=list.first(where:{$0.id==current}),
           active.cost+bytes>min(rotationBytes,limits.bytes/2) {current=nil}
        let appending=bytes>0 ? list.first(where:{$0.id==current}):nil
        let newPackage=bytes>0 && appending==nil
        let overCount=list.count>maximumPackages-(newPackage ? 1:0)
        var slots=(overCount ? maximumPackages*3/4:maximumPackages)-(bytes>0 ? 1:0)
        // Run down to 75% only after crossing a ceiling. Include the next
        // append once, even when it continues an existing package.
        var remaining=limits.bytes-bytes
        for file in list {
            remaining-=file.cost
            if remaining<0 {break}
        }
        let target=remaining<0 ? limits.bytes*3/4:limits.bytes
        remaining=target-bytes-(appending?.cost ?? 0)
        for file in list.reversed() where file.url != appending?.url {
            if slots>0 && file.cost<=remaining {
                remaining-=file.cost
                slots-=1
            }else{
                try removeFile(file)
                changedFiles=true
            }
        }
        if changedFiles {list=try files(root);notify()}
        let ids=Set(list.map(\.id))
        summaries=summaries.filter{ids.contains($0.key)}
        return list
    }
    private static func flush(){
        let batch=submissionLock.withLock {
            let rows=pending
            pending=[]
            pendingCost=0
            return rows
        }
        guard !batch.isEmpty else{return}
        if let deadline=retryWritesAfter,ContinuousClock.now<deadline {return}
        let saved=coordinated(false){root in
            let limits=Retention.current(at:root)
            guard limits.writable else {
                if retryWritesAfter==nil {_=try? trim(root,policy:limits)}
                retryWritesAfter=ContinuousClock.now.advanced(by:.seconds(5))
                return false
            }
            retryWritesAfter=nil
            let added=try encode(batch)
            guard added.count<=limits.bytes else{return false}
            let list=try trim(root,reserving:added.count,policy:limits)
            let active=list.first{$0.id==current}
            let id=active?.id ?? UUID()
            let path=root.appendingPathComponent(prefix+id.uuidString+".jsonl")
            if let active {
                let handle=try FileHandle(forWritingTo:path)
                defer {try? handle.close()}
                guard try handle.seekToEnd()==UInt64(active.size) else{return false}
                try handle.write(contentsOf:added)
                if let old=summaries[id],old.bytes==Int64(active.size) {
                    summaries[id]=DiagnosticPackage.make(id:id,rows:batch,
                        bytes:old.bytes+Int64(added.count),share:old.isExtension,previous:old)
                }
            }else{
                try write(added,to:path)
                summaries[id]=nil
            }
            current=id
            return true
        }
        if saved {notify()}
    }
    private static func access<T:Sendable>(_ fallback:T,_ body:@escaping @Sendable (URL)throws->T)async->T {
        await withCheckedContinuation {continuation in
            queue.async {
                flush()
                #if MAIN_APP && os(iOS)
                receiveShareLogs()
                #endif
                continuation.resume(returning:coordinated(fallback,body))
            }
        }
    }
    static func maintain(policy:Retention?=nil)async {
        _=await access(false){root in
            let limits=policy ?? Retention.current(at:root)
            _=try trim(root,policy:limits)
            try cleanDebris(root,all:false,days:limits.days)
            return true
        }
    }
    static func packages()async->[DiagnosticPackage] {
        await access([DiagnosticPackage]()){root in
            try trim(root).compactMap{file -> DiagnosticPackage? in
                if let known=summaries[file.id],known.bytes==Int64(file.size) {return known}
                let rows=try read(file)
                guard let summary=DiagnosticPackage.make(id:file.id,rows:rows,bytes:Int64(file.size),share:file.isExtension) else{return nil}
                summaries[file.id]=summary
                return summary
            }.sorted{$0.end>$1.end}
        }
    }
    static func entries(package:UUID,offset:Int=0,limit:Int=Int.max)async->[DiagnosticEntry] {
        await access([DiagnosticEntry]()){root in
            guard let file=try trim(root).first(where:{$0.id==package}) else{return []}
            return try read(file,offset:max(0,offset),limit:limit)
        }
    }
    /// Match on the serial reader before retaining rows, even across app
    /// and share runs. Never bring a full cache of payloads into SwiftUI.
    static func matching(package:UUID?,limit:Int,lookup:DiagnosticLookup?=nil,accept:@escaping @Sendable (DiagnosticEntry)->Bool)async->[DiagnosticEntry] {
        await access([DiagnosticEntry]()){root in
            guard limit>0 else{return []}
            var rows=[DiagnosticEntry]()
            for file in try trim(root).reversed() where package==nil || package==file.id {
                rows.append(contentsOf:try read(file,limit:limit,lookup:lookup,accept:accept))
                if rows.count>limit {
                    rows.sort{$0.date>$1.date}
                    rows.removeLast(rows.count-limit)
                }
            }
            return rows.sorted{$0.date>$1.date}
        }
    }
    static func entries()async->[DiagnosticEntry] {
        await access([DiagnosticEntry]()){root in
            try trim(root).flatMap{try read($0)}.sorted{$0.date>$1.date}
        }
    }
    static func removePackage(_ id:UUID)async->Bool {
        await access(false){root in
            guard let file=try files(root).first(where:{$0.id==id}) else{return false}
            try removeFile(file)
            notify()
            return true
        }
    }
    static func clear()async->Bool {
        await access(false){root in
            for file in try files(root) {try removeFile(file)}
            try cleanDebris(root,all:true)
            current=nil
            summaries.removeAll()
            notify()
            return true
        }
    }
    #if DEBUG && targetEnvironment(simulator)
    static func beginTestPackage()async {
        _=await access(false){_ in current=nil;return true}
    }
    #endif
    static func jsonLines(_ entries:[DiagnosticEntry])throws->Data {
        let time=ISO8601DateFormatter()
        time.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
        var data=Data()
        for entry in entries.sorted(by:{$0.date<$1.date}) {
            data.append(try entry.jsonLine(time))
            data.append(10)
        }
        return data
    }
    static func report(_ entries:[DiagnosticEntry],includePayload:Bool=true)->String {
        func number(_ key:String)->String {
            guard let raw=Bundle.main.object(forInfoDictionaryKey:key) as? String,
                  !raw.isEmpty,raw.utf8.count<=32,raw.utf8.allSatisfy({$0==46 || (48...57).contains($0)}) else{return "–"}
            return raw
        }
        let os=ProcessInfo.processInfo.operatingSystemVersion
        let version=number("CFBundleShortVersionString"),build=number("CFBundleVersion")
        let title="\(tr("拾流")) \(version) (\(build)) · iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let rows=entries.sorted{$0.date<$1.date}
        let traces=Set(rows.compactMap(\.trace))
        let header="schema=2 events=\(entries.count) problems=\(rows.filter{$0.event.isProblem}.count) traces=\(traces.count)"
        return ([title,header,""]+rows.map{entry in
            if includePayload,let payload=entry.systemReport {return entry.line+"\n"+String(decoding:payload,as:UTF8.self)}
            return entry.line
        }).joined(separator:"\n")+"\n"
    }
}
