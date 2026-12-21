import UIKit
import BackgroundTasks
import ActivityKit
import Combine

/// A download still belongs to URLSession. This foreground-initiated request
/// lets iOS also run the local work between transfers and finish a batch.
@MainActor final class ContinuedDownloads:ObservableObject {
    static let shared=ContinuedDownloads()
    private var identifier:String?
    @Published private var job:BGContinuedProcessingTask?
    private var ids=Set<UUID>()
    private var observer:AnyCancellable?
    private var previous=Date.distantPast
    @Published private var submission:UUID?
    var isManaging:Bool {submission != nil || job != nil}

    var mode:String {
        if job != nil {return tr("持续处理中")}
        if submission != nil {return tr("正在申请")}
        return tr("系统后台传输")
    }

    static func permittedID(bundleID:String?,permitted:[String])->String? {
        guard let bundleID,!bundleID.isEmpty else{return nil}
        let base=bundleID+".downloadBatch."
        guard permitted.contains(base+"*") || permitted.contains(base+"current") else{return nil}
        return base+"current"
    }

    func register(){
        let info=Bundle.main
        guard identifier==nil,
              let allowed=info.object(forInfoDictionaryKey:"BGTaskSchedulerPermittedIdentifiers") as? [String],
              let name=Self.permittedID(bundleID:info.bundleIdentifier,permitted:allowed) else{return}
        // Only one aggregate batch is active. Register the concrete identifier
        // once, and submit that exact identifier every time.
        if BGTaskScheduler.shared.register(forTaskWithIdentifier:name,using:.main,launchHandler:{task in
            Task { @MainActor in
                guard let job=task as? BGContinuedProcessingTask else{
                    task.setTaskCompleted(success:false)
                    return
                }
                self.accept(job)
            }
        }) {identifier=name}
    }

    func track(_ items:[Transfer]){
        guard !items.isEmpty else{return}
        InitialTransferWindow.shared.include(items)
        if isManaging {ids.formUnion(items.map(\.id));return}
        guard let identifier,UIApplication.shared.applicationState == .active,
              Space.defaults.object(forKey:"activity") as? Bool != false else{return}
        // Small static images with a known length already have a short handoff
        // window. Unknown-length media may need a longer user-visible job.
        let needsTime=items.count>1 || items.contains{item in
            if item.dual || item.asset.kind == .video {return true}
            guard let url=item.urls.first,let bytes=SizeHeader.declared(url) else{return true}
            return bytes>=8*1024*1024
        }
        guard needsTime else{return}
        let request=BGContinuedProcessingTaskRequest(identifier:identifier,title:tr("拾流"),subtitle:tr("正在下载"))
        // Keep the existing URLSession and ActivityKit path if the OS is busy.
        request.strategy = .fail
        ids=Set(items.map(\.id))
        let token=UUID()
        submission=token
        BGTaskScheduler.shared.submitTaskRequest(request){error in
            guard let error else{return}
            let failure=RequestTrace.error(error)
            Task { @MainActor in
                guard self.submission==token else{return}
                for row in Transfers.shared.rows where self.ids.contains(row.id) {
                    DiagnosticLog.record(.backgroundDenied,task:row.id,code:failure["error.code"].flatMap(Int.init),
                        trace:row.traceID,fields:failure.merging(["stage":"background.continued",
                        "operation":"background.continued.rejected","fallback":"URLSession"]) {$1})
                }
                self.submission=nil
                self.ids.removeAll()
                let center=Transfers.shared
                if let active=center.rows.first(where:\.active) {
                    center.liveDownloads.start(active.title)
                    center.liveDownloads.refresh(center.rows)
                }
            }
        }
    }

    private func accept(_ task:BGContinuedProcessingTask){
        guard submission != nil,job==nil else{task.setTaskCompleted(success:false);return}
        submission=nil
        job=task
        DiagnosticLog.record(.continued,count:ids.count,fields:["stage":"background.continued"])
        previous = .distantPast
        task.progress.totalUnitCount=1000
        task.expirationHandler={ [weak task] in
            Task { @MainActor in
                guard let task,self.job===task else{return}
                DiagnosticLog.record(.expired,count:self.ids.count,fields:["stage":"background.continued"])
                let cancel=task.progress.isCancelled
                let tracked=self.ids
                self.complete(false)
                if cancel {
                    for item in Transfers.shared.rows where tracked.contains(item.id) && item.canPause {
                        Transfers.shared.pause(item)
                    }
                }
            }
        }
        observer=Transfers.shared.$rows.receive(on:RunLoop.main).sink{[weak self] _ in
            // An older queued snapshot may predate a newly appended batch.
            self?.report(Transfers.shared.rows)
        }
    }

    private func report(_ rows:[Transfer]){
        guard let job else{return}
        let items=rows.filter{ids.contains($0.id)}
        guard items.contains(where:\.active) else{
            guard !items.isEmpty else {complete(false);return}
            let final=ActivityTotals.summarize(items).snapshot(at:Date(),minutes:0)
            job.updateTitle(final.phase.label,subtitle:final.detail)
            complete(final.phase == .complete)
            return
        }
        guard Date().timeIntervalSince(previous)>0.6 else{return}
        previous=Date()
        let done=items.filter{$0.phase == .finished}.count
        let value=items.reduce(0.0){$0+($1.progress.isFinite ? max(0,min(1,$1.progress)):0)}/Double(items.count)
        job.progress.completedUnitCount=min(999,Int64(value*1000))
        let detail=items.count==1 ? (items[0].message.isEmpty ? tr("正在下载"):items[0].message)
            : fmt("%ld 项 · 已完成 %ld",items.count,done)
        job.updateTitle(tr("拾流"),subtitle:detail)
    }

    private func complete(_ success:Bool){
        observer?.cancel();observer=nil
        let current=job
        job=nil;submission=nil;ids.removeAll()
        current?.expirationHandler=nil
        if success {current?.progress.completedUnitCount=1000}
        current?.setTaskCompleted(success:success)
    }
}

/// Acquire one finite background assertion at the tap, before any asynchronous
/// photo inspection or album checks. Transfer ownership of that same window
/// to the queued tasks even if the scene becomes inactive in the meantime.
@MainActor final class DownloadHandoff {
    private var lease:UUID?
    init(){lease=InitialTransferWindow.shared.reserve()}
    func end(){
        guard let lease else{return}
        self.lease=nil
        InitialTransferWindow.shared.release(lease)
    }
}

@MainActor private final class InitialTransferWindow {
    static let shared=InitialTransferWindow()
    private var token:UIBackgroundTaskIdentifier = .invalid
    private var generation=UUID()
    private var preparing=Set<UUID>()
    private var ids=Set<UUID>()
    private var observer:AnyCancellable?
    private var firstCheck:Task<Void,Never>?

    private func acquire()->Bool {
        if token != .invalid {return true}
        guard UIApplication.shared.applicationState != .background else{return false}
        let id=UUID()
        generation=id
        token=UIApplication.shared.beginBackgroundTask(withName:"Tide.TransferHandoff"){[weak self] in
            DiagnosticLog.record(.expired,count:self?.ids.count,fields:["stage":"background.initial"])
            self?.end(id)
        }
        return token != .invalid
    }
    func reserve()->UUID? {
        guard acquire() else{return nil}
        let id=UUID()
        preparing.insert(id)
        return id
    }
    func release(_ id:UUID){
        guard preparing.remove(id) != nil else{return}
        if preparing.isEmpty && ids.isEmpty {end(generation)}
    }
    func include(_ items:[Transfer]){
        guard !items.isEmpty,acquire() else{return}
        ids.formUnion(items.map(\.id))
        let id=generation
        // A single delayed check can repair an orphan. Do not poll or
        // duplicate a scheduled request merely because a server is slow.
        if firstCheck==nil {
            firstCheck=Task { [weak self] in
                do {try await Task.sleep(for:.seconds(10))} catch {return}
                guard let self,self.generation==id,self.token != .invalid else{return}
                self.firstCheck=nil
                Transfers.shared.reconcileStalled()
            }
        }
        guard observer==nil else{return}
        observer=Transfers.shared.$rows.receive(on:RunLoop.main).sink{ [weak self] _ in
            guard let self,self.generation==id else{return}
            // Read the newest published state. enqueue() first installs all
            // rows synchronously, then hands the individual tasks to iOS.
            if !Transfers.shared.rows.contains(where:{$0.active && self.ids.contains($0.id)}) {
                self.ids.removeAll()
                if self.preparing.isEmpty {self.end(id)}
            }
        }
    }
    private func end(_ id:UUID){
        guard generation==id,token != .invalid else{return}
        let previous=token
        token = .invalid
        firstCheck?.cancel();firstCheck=nil
        observer?.cancel();observer=nil
        preparing.removeAll()
        ids.removeAll()
        UIApplication.shared.endBackgroundTask(previous)
    }
}
