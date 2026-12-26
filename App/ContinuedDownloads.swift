import UIKit
import BackgroundTasks
import ActivityKit
import Combine

/// A download still belongs to URLSession. This foreground-initiated request
/// lets iOS also run the local work between transfers and finish a batch.
@MainActor final class ContinuedDownloads:ObservableObject {
    static let shared=ContinuedDownloads()
    // Keep potentially blocking scheduler calls off the main actor. Serialize
    // submission and cancellation so a preference change cannot overtake it.
    private let schedulerQueue=DispatchQueue(label:"app.raysec.tide.continued", qos:.userInitiated)
    private var identifier:String?
    @Published private var job:BGContinuedProcessingTask?
    private var ids=Set<UUID>()
    private var observer:AnyCancellable?
    private var focusID:UUID?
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
            // Registration uses .main. Do not enqueue acceptance behind a
            // cancellation or the next foreground submission.
            MainActor.assumeIsolated {
                guard let job=task as? BGContinuedProcessingTask else{
                    task.setTaskCompleted(success:false)
                    return
                }
                self.accept(job)
            }
        }) {identifier=name}
    }

    /// A continued-processing request presents its own system Live Activity.
    /// Give one presenter ownership of the batch. URLSession, the finite handoff
    /// window and local export protection are independent of that decision.
    func track(_ items:[Transfer], activity:DownloadActivity, title:String, intent:Bool = false, post:Post? = nil) {
        guard !items.isEmpty else{return}
        InitialTransferWindow.shared.include(items)
        if isManaging {
            // The final callback may still be inside the reporting throttle.
            // Never give an already-settled job a new batch to manage.
            if !presentationAllowed {stopPresenting()}
            else if ids.contains(where:{Transfers.shared.transfer($0)?.active == true}) {
                ids.formUnion(items.map(\.id))
                return
            } else if job != nil {report()}
            else {stopPresenting()}
        }
        activity.start(title,intent:intent,post:post,submitted:items)
        guard !activity.hasActiveCard, activity.canUseSystemFallback,
              let identifier, UIApplication.shared.applicationState == .active else{return}
        // Small static images with a known length already have a short handoff
        // window. Unknown-length media may need a longer user-visible job.
        let needsTime=items.count>1 || items.contains{item in
            if item.dual || item.asset.kind == .video {return true}
            guard let url=item.urls.first,let bytes=SizeHeader.declared(url) else{return true}
            return bytes>=8*1024*1024
        }
        guard needsTime else{return}
        let focused=ActivityPresentation.focus(items,current:nil,first:items.first?.id)
        let name=TransferAttributes.short(focused?.title ?? title)
        let requestTitle=name.isEmpty ? tr("拾流"):name
        let subtitle=focused.map { ActivityPresentation.stage($0).1 } ?? tr("正在下载")
        ids=Set(items.map(\.id))
        let token=UUID()
        submission=token
        schedulerQueue.async {
            let request=BGContinuedProcessingTaskRequest(identifier:identifier,title:requestTitle,subtitle:subtitle)
            request.strategy = .fail
            BGTaskScheduler.shared.submitTaskRequest(request) { error in
                guard let error else{return}
                let failure=RequestTrace.error(error)
                Task { @MainActor in self.rejected(token,failure:failure) }
            }
        }
    }

    private func rejected(_ token:UUID,failure:[String:String]) {
        guard submission==token else{return}
        let center=Transfers.shared
        let tracked=center.transfers(matching:ids)
        for row in tracked {
            DiagnosticLog.record(.backgroundDenied,task:row.id,code:failure["error.code"].flatMap(Int.init),
                trace:row.traceID,fields:failure.merging(["stage":"background.continued",
                "operation":"background.continued.rejected","fallback":"URLSession"]) {$1})
        }
        submission=nil
        ids.removeAll()
        if let active=tracked.first(where:\.active) {
            center.liveDownloads.start(active.title,submitted:tracked)
            center.liveDownloads.refresh(center.rows)
        }
    }

    /// Disabling the feature also retires the OS presentation without
    /// cancelling a network task or any independent local export.
    func stopPresenting() {
        guard isManaging else { return }
        if submission != nil, let identifier {
            schedulerQueue.async { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:identifier) }
        }
        complete(false)
    }

    private var presentationAllowed:Bool {
        Space.defaults.object(forKey:"activity") as? Bool != false &&
            ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func reconcileAuthorization() {
        if isManaging && !presentationAllowed {stopPresenting()}
    }

    private func accept(_ task:BGContinuedProcessingTask){
        reconcileAuthorization()
        guard submission != nil,job==nil else{task.setTaskCompleted(success:false);return}
        submission=nil
        job=task
        DiagnosticLog.record(.continued,count:ids.count,fields:["stage":"background.continued"])
        focusID=nil
        task.progress.totalUnitCount=1000
        task.expirationHandler={ [weak task] in
            Task { @MainActor in
                guard let task,self.job===task else{return}
                DiagnosticLog.record(.expired,count:self.ids.count,fields:["stage":"background.continued"])
                let cancel=task.progress.isCancelled
                let tracked=self.ids
                self.complete(false)
                if cancel {
                    for item in Transfers.shared.transfers(matching:tracked) where item.canPause {
                        Transfers.shared.pause(item)
                    }
                }
            }
        }
        observer=Transfers.shared.changeEvents
            .throttle(for:.milliseconds(600),scheduler:RunLoop.main,latest:true)
            .sink { [weak self] _ in self?.report() }
    }

    private func report(){
        guard let job else{return}
        let items=Transfers.shared.transfers(matching:ids)
        guard !items.isEmpty else {complete(false);return}
        let state=ActivityTotals.summarize(items).snapshot(at:Date(),minutes:0)
        if state.ended {
            job.updateTitle(state.resultTitle,subtitle:state.detail)
            complete(state.phase == .complete)
            return
        }
        job.progress.completedUnitCount=Int64(state.progress*1000)
        let focused=ActivityPresentation.focus(items,current:focusID,first:nil)
        focusID=focused?.id
        let name=TransferAttributes.short(focused?.title ?? "")
        let stage=focused.map { ActivityPresentation.stage($0).1 } ?? state.detail
        let detail=state.total > 1 && state.hasAmount ? state.doneCount : stage
        let subtitle=state.hasAmount ? "\(state.compact) · \(detail)" : detail
        job.updateTitle(name.isEmpty ? tr("拾流"):name,subtitle:subtitle)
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
        observer=Transfers.shared.activeEvents.receive(on:RunLoop.main).sink{ [weak self] _ in
            guard let self,self.generation==id else{return}
            // Read the newest published state. enqueue() first installs all
            // rows synchronously, then hands the individual tasks to iOS.
            if !self.ids.contains(where:{Transfers.shared.transfer($0)?.active == true}) {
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
