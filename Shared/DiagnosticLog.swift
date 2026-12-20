import Foundation

enum DiagnosticEvent:String,Codable,CaseIterable,Sendable {
    case queued, started, registered, firstByte, background, foreground, waiting, retry, recovery
    case paused, resumed, cancelled, failed, processing, completed, albumFailed
    case continued, expired, prepare, prepared, resolve, resolveFailed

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
        case .prepare:return tr("开始准备下载")
        case .prepared:return tr("下载准备完成")
        case .resolve:return tr("开始解析链接")
        case .resolveFailed:return tr("链接解析失败")
        }
    }
    var isProblem:Bool {
        switch self {
        case .retry,.recovery,.failed,.albumFailed,.expired,.resolveFailed:return true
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

    // Even a decoded record can only supply a number, never arbitrary text.
    var task:String? {shortID.map {String(format:"%08X",$0)}}
    fileprivate init(_ event:DiagnosticEvent,task:UUID?,bytes:Int64?,attempt:Int?,code:Int?,elapsedMS:Int?,count:Int?){
        id=UUID()
        date=Date()
        self.event=event
        shortID=task.flatMap{UInt32($0.uuidString.prefix(8),radix:16)}
        self.bytes=bytes
        self.attempt=attempt
        self.code=code
        self.elapsedMS=elapsedMS
        self.count=count
    }
    private static let stamp:DateFormatter = {
        let f=DateFormatter()
        f.locale=Locale(identifier:"en_US_POSIX")
        f.dateFormat="yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()
    var line:String {
        var fields=[Self.stamp.string(from:date),event.label]
        if let task {fields.append("#"+task)}
        if let bytes {fields.append("\(bytes) B")}
        if let attempt {fields.append(fmt("尝试 %ld",attempt))}
        if let code {fields.append(String(format:tr("代码 %ld"),code))}
        if let elapsedMS {fields.append("\(elapsedMS) ms")}
        if let count {fields.append(fmt("%ld 项",count))}
        return fields.joined(separator:" · ")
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
}

enum DiagnosticLog {
    static let changed=Notification.Name("TideDiagnosticLogChanged")
    static let maximumBytes=20_000_000
    static let retentionDays=7
    static var directory:URL {
        let base=Space.shared?.appendingPathComponent("Library/Caches",isDirectory:true) ?? URL.cachesDirectory
        return base.appendingPathComponent("TideDiagnostics",isDirectory:true)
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
    // Accessed only on queue. The extension has its own process and run ID.
    private static var current:UUID?
    private static var pending=[DiagnosticEntry]()
    private static var summaries=[UUID:DiagnosticPackage]()
    private static let encoder=JSONEncoder()
    private static let decoder=JSONDecoder()
    #if MAIN_APP
    private static let prefix="app-"
    #else
    private static let prefix="share-"
    #endif

    static func record(_ event:DiagnosticEvent, task:UUID?=nil, bytes:Int64?=nil, attempt:Int?=nil,
                       code:Int?=nil, elapsedMS:Int?=nil, count:Int?=nil) {
        guard isEnabled else{return}
        let entry=DiagnosticEntry(event,task:task,bytes:bytes,attempt:attempt,code:code,elapsedMS:elapsedMS,count:count)
        queue.async {
            pending.append(entry)
            if pending.count==1 {queue.async {flush()}}
        }
    }
    private struct File {
        let id:UUID
        let url:URL
        let size:Int
        let modified:Date
        let created:Date
        let isExtension:Bool
    }
    private static func files(_ root:URL)throws->[File] {
        let keys:[URLResourceKey]=[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey,.creationDateKey]
        let paths=try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:keys,options:.skipsHiddenFiles)
        return try paths.compactMap {url in
            guard url.pathExtension=="jsonl" else{return nil}
            let name=url.deletingPathExtension().lastPathComponent
            let share=name.hasPrefix("share-")
            guard share || name.hasPrefix("app-"),
                  let id=UUID(uuidString:String(name.dropFirst(share ? 6:4))) else{return nil}
            let info=try url.resourceValues(forKeys:Set(keys))
            guard info.isRegularFile==true,info.isSymbolicLink != true,
                  let bytes=info.fileSize,let date=info.contentModificationDate else{return nil}
            return File(id:id,url:url,size:bytes,modified:date,created:info.creationDate ?? .distantPast,isExtension:share)
        }.sorted{$0.modified<$1.modified}
    }
    private static func coordinated<T>(_ fallback:T,_ body:@escaping (URL)throws->T)->T {
        var root=directory
        do {try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)}
        catch {return fallback}
        var flags=URLResourceValues()
        flags.isExcludedFromBackup=true
        try? root.setResourceValues(flags)
        var result=fallback
        var error:NSError?
        let coordinator=NSFileCoordinator(filePresenter:nil)
        coordinator.coordinate(writingItemAt:root,options:.forMerging,error:&error,byAccessor:{folder in
            do {result=try body(folder)} catch {result=fallback}
        })
        return error==nil ? result:fallback
    }
    private static func removeFile(_ file:File)throws {
        try FileManager.default.removeItem(at:file.url)
        summaries[file.id]=nil
        if current==file.id {current=nil}
    }
    private static func write(_ data:Data,to url:URL)throws {
        try data.write(to:url,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    private static func encode(_ rows:[DiagnosticEntry])throws->Data {
        var data=Data()
        for row in rows {data.append(try encoder.encode(row));data.append(10)}
        return data
    }
    private static func read(_ file:File,offset:Int=0,limit:Int=Int.max)throws->[DiagnosticEntry] {
        guard limit>0 else{return []}
        let bytes=try Data(contentsOf:file.url,options:.mappedIfSafe)
        var rows=[DiagnosticEntry](),skipped=0
        var end=bytes.endIndex
        while end>bytes.startIndex && rows.count<limit {
            if bytes[end-1]==10 {end-=1}
            let start=bytes[..<end].lastIndex(of:10).map{$0+1} ?? bytes.startIndex
            defer {end=start}
            if skipped<offset {skipped+=1;continue}
            if let row=try? decoder.decode(DiagnosticEntry.self,from:bytes[start..<end]) {rows.append(row)}
        }
        return rows
    }
    /// Keep complete runs whenever possible. Only a single oversized active
    /// run needs a byte-aligned trim, always on a complete JSON line.
    private static func bounded(_ data:Data)->Data {
        guard data.count>maximumBytes else{return data}
        let target=data.count-maximumBytes+128*1024
        guard let boundary=data[target...].firstIndex(of:10) else{return Data()}
        return Data(data[(boundary+1)...])
    }
    private static func trim(_ root:URL,reserving bytes:Int=0,protecting id:UUID?=nil)throws->[File] {
        var list=try files(root)
        let cutoff=Date(timeIntervalSinceNow:-Double(retentionDays)*86400)
        var changedFiles=false
        for file in list {
            if file.modified<cutoff || file.size==0 {
                try removeFile(file)
                changedFiles=true
            }else if file.created<cutoff && (summaries[file.id]?.start ?? .distantPast)<cutoff {
                let rows=try read(file)
                let kept=rows.filter{$0.date>=cutoff}
                if kept.isEmpty {try removeFile(file)}
                else if kept.count<rows.count {
                    try write(encode(kept.reversed()),to:file.url)
                    summaries[file.id]=nil
                }else{continue}
                changedFiles=true
            }
        }
        if changedFiles {list=try files(root)}
        var total=list.reduce(bytes){$0+$1.size}
        for file in list where total>maximumBytes && file.id != id {
            if file.size>maximumBytes && list.count==1 && bytes==0 {
                try write(bounded(Data(contentsOf:file.url)),to:file.url)
                summaries[file.id]=nil
            }else{try removeFile(file)}
            total-=file.size
            changedFiles=true
        }
        if changedFiles {list=try files(root);notify()}
        let ids=Set(list.map(\.id))
        summaries=summaries.filter{ids.contains($0.key)}
        return list
    }
    private static func flush(){
        guard !pending.isEmpty else{return}
        let batch=pending
        pending.removeAll(keepingCapacity:false)
        let saved=coordinated(false){root in
            let added=try encode(batch)
            let list=try trim(root,reserving:added.count,protecting:current)
            let active=list.first{$0.id==current}
            let id=active?.id ?? UUID()
            let path=root.appendingPathComponent(prefix+id.uuidString+".jsonl")
            if let active,active.size+added.count<=maximumBytes {
                let handle=try FileHandle(forWritingTo:path)
                defer {try? handle.close()}
                try handle.seekToEnd()
                try handle.write(contentsOf:added)
                if let old=summaries[id],old.bytes==Int64(active.size) {
                    summaries[id]=DiagnosticPackage(id:id,start:old.start,end:batch.last!.date,
                        count:old.count+batch.count,problems:old.problems+batch.filter{$0.event.isProblem}.count,
                        bytes:old.bytes+Int64(added.count),isExtension:old.isExtension)
                }
            }else{
                var data=try active.map{try Data(contentsOf:$0.url)} ?? Data()
                data.append(added)
                try write(bounded(data),to:path)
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
                continuation.resume(returning:coordinated(fallback,body))
            }
        }
    }
    static func maintain()async {
        _=await access(false){root in _=try trim(root);return true}
    }
    static func packages()async->[DiagnosticPackage] {
        await access([DiagnosticPackage]()){root in
            try trim(root).compactMap{file -> DiagnosticPackage? in
                if let known=summaries[file.id],known.bytes==Int64(file.size) {return known}
                let rows=try read(file)
                guard let start=rows.last?.date,let end=rows.first?.date else{return nil}
                let summary=DiagnosticPackage(id:file.id,start:start,end:end,count:rows.count,
                    problems:rows.filter{$0.event.isProblem}.count,bytes:Int64(file.size),isExtension:file.isExtension)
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
    static func report(_ entries:[DiagnosticEntry])->String {
        func number(_ key:String)->String {
            guard let raw=Bundle.main.object(forInfoDictionaryKey:key) as? String,
                  !raw.isEmpty,raw.utf8.count<=32,raw.utf8.allSatisfy({$0==46 || (48...57).contains($0)}) else{return "–"}
            return raw
        }
        let os=ProcessInfo.processInfo.operatingSystemVersion
        let version=number("CFBundleShortVersionString"),build=number("CFBundleVersion")
        let title="\(tr("拾流")) \(version) (\(build)) · iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return ([title,""]+entries.sorted{$0.date<$1.date}.map(\.line)).joined(separator:"\n")+"\n"
    }
}
