import UIKit
import BackgroundTasks

enum ProcessingPolicy {
    /// Re-signing may change CFBundleIdentifier without rewriting the scheduler
    /// allowlist. Never submit an invented identifier or another feature's wildcard.
    static func identifier(bundleID:String?,permitted:[String])->String? {
        let candidates=permitted.filter {
            $0.hasSuffix(".finalize") && $0.count > ".finalize".count &&
            !$0.contains("*") && !$0.contains("$")
        }
        if let bundleID,candidates.contains(bundleID+".finalize") {return bundleID+".finalize"}
        return candidates.first
    }
}

/// A segment join can hand off to a merge or a save before its defer runs.
/// One owner releasing its hold must not tear down a concurrent operation.
struct ProcessingWorkload {
    private var holds=[UUID:Int]()
    var isEmpty:Bool {holds.isEmpty}

    mutating func begin(_ id:UUID) {holds[id,default:0]+=1}

    mutating func end(_ id:UUID)->Bool {
        guard let count=holds[id] else{return false}
        if count==1 {holds.removeValue(forKey:id)}
        else {holds[id]=count-1}
        return holds.isEmpty
    }
}

/// An expiration callback may arrive on another queue while reload() is
/// reading the disk. Acknowledge the exact job immediately, at most once.
private final class FinalizationJob:@unchecked Sendable {
    private let lock=NSLock()
    private var task:BGProcessingTask?

    init(_ task:BGProcessingTask) {self.task=task}

    var isActive:Bool {
        lock.lock()
        defer {lock.unlock()}
        return task != nil
    }

    @discardableResult
    func complete(success:Bool)->Bool {
        lock.lock()
        let active=task
        task=nil
        lock.unlock()
        guard let active else{return false}
        active.setTaskCompleted(success:success)
        return true
    }
}

/// URLSession owns all transfers. These assertions only cover local assembly,
/// media export and PhotoKit saves. Losing an assertion never fails a transfer.
@MainActor final class ProcessingWindow {
    static let shared=ProcessingWindow()
    private var workload=ProcessingWorkload()
    private var assertion:(generation:UUID,token:UIBackgroundTaskIdentifier)?
    private var jobs=[UUID:FinalizationJob]()
    // A previous export can release its last hold while a new job is still
    // discovering persisted work. That scan also owns the processing window.
    private var restoring=Set<UUID>()
    private var registeredID:String?
    private var attemptedRegistration=false
    private var requestID:UUID?
    private var activationObserver:NSObjectProtocol?

    func register(){
        guard !attemptedRegistration else{return}
        attemptedRegistration=true
        activationObserver=NotificationCenter.default.addObserver(
            forName:UIApplication.didBecomeActiveNotification,object:nil,queue:.main
        ){[weak self] _ in
            MainActor.assumeIsolated {
                self?.protectLocalWork()
                self?.schedule()
            }
        }
        let bundle=Bundle.main
        let allowed=bundle.object(forInfoDictionaryKey:"BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        guard let id=ProcessingPolicy.identifier(bundleID:bundle.bundleIdentifier,permitted:allowed) else{return}
        let accepted=BGTaskScheduler.shared.register(forTaskWithIdentifier:id,using:.main){task in
            guard let job=task as? BGProcessingTask else{task.setTaskCompleted(success:false);return}
            MainActor.assumeIsolated {self.receive(job)}
        }
        if accepted {registeredID=id;schedule()}
    }

    func begin(_ id:UUID){
        let first=workload.isEmpty
        workload.begin(id)
        if first || UIApplication.shared.applicationState == .active {protectLocalWork()}
        schedule()
    }

    func end(_ id:UUID){
        if workload.end(id) {finish()}
    }

    private func protectLocalWork(){
        guard !workload.isEmpty,assertion==nil,jobs.isEmpty else{return}
        let generation=UUID()
        let token=UIApplication.shared.beginBackgroundTask(withName:"Tide.Export"){[weak self] in
            // UIKit calls this synchronously on the main thread. Deferring
            // endBackgroundTask to a new Task risks suspension before it runs.
            guard let self,self.assertion?.generation==generation else{return}
            DiagnosticLog.record(.expired,fields:["stage":"background.export"])
            self.stopAssertion()
        }
        if token != .invalid {assertion=(generation,token)}
    }

    private func stopAssertion(){
        guard let current=assertion else{return}
        assertion=nil
        UIApplication.shared.endBackgroundTask(current.token)
    }

    private func receive(_ task:BGProcessingTask){
        requestID=nil
        let generation=UUID()
        let job=FinalizationJob(task)
        jobs[generation]=job
        restoring.insert(generation)
        task.expirationHandler={ @Sendable [weak self,weak job] in
            guard let job,job.complete(success:false) else{return}
            Task { @MainActor in self?.expired(generation) }
        }
        stopAssertion()
        // Re-enter the persisted .processing stages through the same guards
        // used by URLSession restoration. Do not create a second export.
        Task { @MainActor in
            guard job.isActive else {expired(generation);return}
            let center=Transfers.shared
            var accepted=false
            await center.reload(requireFresh:true,ifCurrent:{
                // Expiration can claim the job off the main actor before the
                // queued expired() call removes it from the dictionary.
                guard self.jobs[generation] === job,job.isActive,
                      center.inventoryReady,center.inventoryCurrent else {return false}
                accepted=true
                return true
            })
            guard restoring.remove(generation) != nil else {return}
            guard accepted,job.isActive else {
                job.complete(success:false)
                expired(generation)
                return
            }
            if workload.isEmpty {finish()} else {schedule()}
        }
    }

    private func expired(_ generation:UUID){
        guard jobs.removeValue(forKey:generation) != nil else{return}
        restoring.remove(generation)
        if workload.isEmpty {finish();return}
        if UIApplication.shared.applicationState == .active {protectLocalWork()}
        schedule()
    }

    private func schedule(){
        guard let id=registeredID,!workload.isEmpty,requestID==nil else{return}
        let generation=UUID()
        requestID=generation
        let request=BGProcessingTaskRequest(identifier:id)
        request.requiresExternalPower=false
        request.requiresNetworkConnectivity=false
        request.earliestBeginDate=Date(timeIntervalSinceNow:60)
        BGTaskScheduler.shared.submitTaskRequest(request){[weak self] error in
            if let error {
                DiagnosticLog.record(.backgroundDenied,code:(error as NSError).code,
                    fields:RequestTrace.error(error).merging(["stage":"background.finalize",
                        "operation":"background.finalize.rejected","fallback":"next_transition"]){$1})
            }
            let accepted=error==nil
            Task { @MainActor in
                guard let self else{return}
                if self.requestID==generation {
                    // Retry a rejected request on the next real transition.
                    if !accepted {self.requestID=nil}
                }else if accepted && self.workload.isEmpty && self.restoring.isEmpty && self.requestID==nil {
                    // An asynchronous submission can land after finish().
                    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:id)
                }
            }
        }
    }

    private func finish(){
        guard workload.isEmpty,restoring.isEmpty else{return}
        stopAssertion()
        let active=jobs
        jobs.removeAll()
        for job in active.values {job.complete(success:true)}
        requestID=nil
        if let id=registeredID {BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:id)}
    }
}
