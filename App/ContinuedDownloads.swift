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
              Space.defaults.object(forKey:"activity") as? Bool != false,
              Transfers.shared.activity==nil,
              items.count>1 || items.contains(where:{$0.dual || $0.asset.kind == .video}) else{return}
        let request=BGContinuedProcessingTaskRequest(identifier:identifier,title:tr("拾流"),subtitle:tr("正在下载"))
        // Keep the existing URLSession and ActivityKit path if the OS is busy.
        request.strategy = .fail
        ids=Set(items.map(\.id))
        let token=UUID()
        submission=token
        BGTaskScheduler.shared.submitTaskRequest(request){error in
            guard error != nil else{return}
            Task { @MainActor in
                guard self.submission==token else{return}
                self.submission=nil
                self.ids.removeAll()
                let center=Transfers.shared
                if let active=center.rows.first(where:\.active){
                    center.beginActivity(active.title)
                    center.updateActivity(force:true)
                }
            }
        }
    }

    private func accept(_ task:BGContinuedProcessingTask){
        guard submission != nil,job==nil else{task.setTaskCompleted(success:false);return}
        submission=nil
        job=task
        previous = .distantPast
        task.progress.totalUnitCount=1000
        task.expirationHandler={ [weak task] in
            Task { @MainActor in
                guard let task,self.job===task else{return}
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
        observer=Transfers.shared.$rows.receive(on:RunLoop.main).sink{[weak self] rows in
            self?.report(rows)
        }
    }

    private func report(_ rows:[Transfer]){
        guard let job else{return}
        let items=rows.filter{ids.contains($0.id)}
        guard items.contains(where:\.active) else{
            complete(!items.isEmpty && items.allSatisfy{$0.phase == .finished})
            return
        }
        guard Date().timeIntervalSince(previous)>0.6 else{return}
        previous=Date()
        let done=items.filter{$0.phase == .finished}.count
        let value=items.reduce(0.0){$0+max(0,min(1,$1.progress))}/Double(items.count)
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

/// Cover the small gap between the user's tap, native format checks, album
/// lookup and handing tasks to the system. This is not a periodic timer.
@MainActor final class DownloadHandoff {
    private var token:UIBackgroundTaskIdentifier = .invalid
    init(){
        token=UIApplication.shared.beginBackgroundTask(withName:"Tide.Handoff"){ [weak self] in
            self?.end()
        }
    }
    func end(){
        guard token != .invalid else{return}
        let old=token
        token = .invalid
        UIApplication.shared.endBackgroundTask(old)
    }
}

/// Keep a short transfer's delegate and file handoff runnable across the
/// foreground transition. There is one finite assertion for the batch.
/// No timer renews it, and losing it never cancels a URLSession task.
@MainActor private final class InitialTransferWindow {
    static let shared=InitialTransferWindow()
    private var token:UIBackgroundTaskIdentifier = .invalid
    private var generation=UUID()
    private var ids=Set<UUID>()
    private var observer:AnyCancellable?

    func include(_ items:[Transfer]){
        guard UIApplication.shared.applicationState == .active else{return}
        ids.formUnion(items.map(\.id))
        guard token == .invalid else{return}
        let id=UUID()
        generation=id
        token=UIApplication.shared.beginBackgroundTask(withName:"Tide.TransferHandoff"){[weak self] in
            self?.end(id)
        }
        guard token != .invalid else{ids.removeAll();return}
        // Subscribe after synchronous enqueue/resume has published the active
        // rows, so the initial value cannot end the assertion prematurely.
        Task { @MainActor in
            guard self.generation==id,self.token != .invalid else{return}
            self.observer=Transfers.shared.$rows.receive(on:RunLoop.main).sink{[weak self] _ in
                guard let self,self.generation==id else{return}
                if !Transfers.shared.rows.contains(where:{$0.active && self.ids.contains($0.id)}) {
                    self.end(id)
                }
            }
        }
    }
    private func end(_ id:UUID){
        guard generation==id,token != .invalid else{return}
        let previous=token
        token = .invalid
        observer?.cancel()
        observer=nil
        ids.removeAll()
        UIApplication.shared.endBackgroundTask(previous)
    }
}
