import UIKit
import BackgroundTasks

/// URLSession owns the actual transfers. This covers local file and PhotoKit work only.
@MainActor final class ProcessingWindow {
    static let shared=ProcessingWindow()
    let identifier=(Bundle.main.bundleIdentifier ?? "app.raycsec.tide")+".finalize"
    private var token:UIBackgroundTaskIdentifier = .invalid
    private var pending=Set<UUID>()
    private var background:BGProcessingTask?
    private var registered=false
    func register(){
        guard !registered else{return}
        registered=BGTaskScheduler.shared.register(forTaskWithIdentifier:identifier,using:.main){ task in
            Task { @MainActor in
                guard let job=task as? BGProcessingTask else{task.setTaskCompleted(success:false);return}
                self.background=job
                job.expirationHandler={Task { @MainActor in self.expire() }}
                Transfers.shared.reload()
                if self.pending.isEmpty {self.finish()}
            }
        }
    }
    func begin(_ id:UUID){
        pending.insert(id)
        guard token == .invalid,background==nil else{return}
        token=UIApplication.shared.beginBackgroundTask(withName:"Tide.Export"){
            Task { @MainActor in self.expire() }
        }
        schedule()
    }
    private func schedule(){
        guard registered else{return}
        let request=BGProcessingTaskRequest(identifier:identifier)
        request.requiresExternalPower=false
        request.requiresNetworkConnectivity=false
        request.earliestBeginDate=Date(timeIntervalSinceNow:60)
        try? BGTaskScheduler.shared.submit(request)
    }
    private func stopToken(){
        guard token != .invalid else{return}
        UIApplication.shared.endBackgroundTask(token)
        token = .invalid
    }
    private func expire(){
        stopToken()
        background?.setTaskCompleted(success:false)
        background=nil
        if !pending.isEmpty {schedule()}
    }
    func end(_ id:UUID){
        pending.remove(id)
        if pending.isEmpty {finish()}
    }
    private func finish(){
        stopToken()
        background?.setTaskCompleted(success:true)
        background=nil
        if registered {BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:identifier)}
    }
}
