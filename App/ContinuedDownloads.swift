import UIKit
import Combine

/// The system-generated continued-processing card cannot present our
/// media. Only the app’s ActivityKit extension owns download progress.
/// The initial handoff, background URLSession and processing window
/// operate independently, even when ActivityKit permission is denied.
@MainActor final class ContinuedDownloads {
    static let shared = ContinuedDownloads()

    func track(_ items: [Transfer], activity: DownloadActivity, title: String,
               intent: Bool = false, post: Post? = nil) {
        guard !items.isEmpty else { return }
        InitialTransferWindow.shared.include(items)
        activity.start(title, intent: intent, post: post, submitted: items)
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
