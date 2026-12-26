import Combine
import UIKit

/// A summary of *observed* callbacks. No requests, URLs, task identifiers or
/// post titles are persisted. No timers or polling are used to keep iOS awake.
struct BackgroundObservation {
    private var baseline=[UUID:Double]()
    private var initialBytes=[UUID:Int64]()
    private var complete=Set<UUID>()
    private var interrupted=Set<UUID>()
    private var advanced=false

    init(rows:[Transfer]){
        for row in rows where row.active {
            baseline[row.id]=row.progress
            initialBytes[row.id]=row.receivedBytes ?? 0
        }
    }
    mutating func update(_ rows:[Transfer]){
        for row in rows {
            if row.active && baseline[row.id]==nil {baseline[row.id]=row.progress}
            guard let initial=baseline[row.id] else{continue}
            if row.phase == .finished {complete.insert(row.id)}
            else if row.phase == .failed || row.canResume {interrupted.insert(row.id)}
            else if row.progress>initial || (row.receivedBytes ?? 0)>(initialBytes[row.id] ?? 0) {advanced=true}
        }
    }
    var result:BackgroundReport {
        BackgroundReport(total:baseline.count,completed:complete.count,interrupted:interrupted.count,advanced:advanced)
    }
}

struct BackgroundReport:Codable,Equatable {
    let total:Int
    let completed:Int
    let interrupted:Int
    let advanced:Bool
    var label:String {
        if interrupted>0 {return fmt("完成 %ld 项，中断 %ld 项",completed,interrupted)}
        if completed>0 {return fmt("已完成 %ld / %ld 项",completed,total)}
        return advanced ? tr("收到进度更新"):tr("未收到进度更新")
    }
}

@MainActor final class BackgroundStatus {
    static let shared=BackgroundStatus()
    private static let key="background.lastObservation"
    private var observation:BackgroundObservation?
    private var last:BackgroundReport?
    private var observers=Set<AnyCancellable>()
    static func latest()->BackgroundReport? {
        guard let data=UserDefaults.standard.data(forKey:key) else{return nil}
        return try? JSONDecoder().decode(BackgroundReport.self,from:data)
    }

    func start(){
        guard observers.isEmpty else{return}
        // Only restored work gets an event. A new PID proves a process
        // boundary, not a crash. The next inventory reports what iOS holds.
        if DiagnosticLog.isEnabled {
            let restored=Transfers.shared.rows.filter(\.active)
            for item in restored {
                let state=UIApplication.shared.applicationState
                var info=item.traceFields
                info["operation"]="background.task.restored"
                info["app_state"]=state == .background ? "background":state == .active ? "active":"inactive"
                info["session"]=item.session==Space.shareID ? "share":"app"
                info["session_tasks"]=String(item.taskIDs?.count ?? 0)
                info["companion_pending"]=String(item.companion?.pending == true)
                if let last=item.lastProgressAt {
                    info["since_progress_ms"]=String(max(0,Int(exactly:(-last.timeIntervalSinceNow*1000).rounded()) ?? 0))
                }
                DiagnosticLog.record(.operation,task:item.id,bytes:item.receivedBytes,attempt:item.attempt,
                                     elapsedMS:item.elapsedMS,count:restored.count,trace:item.traceID,fields:info)
            }
        }
        let notifications=NotificationCenter.default
        notifications.publisher(for:UIApplication.didEnterBackgroundNotification).sink { [weak self] _ in
            self?.begin()
        }.store(in:&observers)
        notifications.publisher(for:UIApplication.willEnterForegroundNotification).sink { [weak self] _ in
            self?.transition(.foreground)
            self?.observation=nil
        }.store(in:&observers)
        if UIApplication.shared.applicationState == .background {begin()}
        Transfers.shared.events.updates.sink { [weak self] change in
            guard let self,self.observation != nil,
                  UIApplication.shared.applicationState == .background else{return}
            if let id=change.id {
                if let item=Transfers.shared.transfer(id) {self.observation?.update([item])}
            } else {self.observation?.update(Transfers.shared.rows)}
            self.recordIfNeeded()
        }.store(in:&observers)
    }
    private func transition(_ event:DiagnosticEvent) {
        guard DiagnosticLog.isEnabled else{return}
        let active=Transfers.shared.rows.filter(\.active)
        for row in active {
            let fields=row.traceFields.merging(["low_power":String(ProcessInfo.processInfo.isLowPowerModeEnabled),
                "thermal_state":String(ProcessInfo.processInfo.thermalState.rawValue),
                "progress":String(row.progress),"session_tasks":String(row.taskIDs?.count ?? 0)]){$1}
            DiagnosticLog.record(event,task:row.id,bytes:row.receivedBytes,attempt:row.attempt,
                elapsedMS:row.elapsedMS,count:active.count,trace:row.traceID,fields:fields)
        }
    }
    private func begin(){
        transition(.background)
        observation=BackgroundObservation(rows:Transfers.shared.rows)
        last=nil
        recordIfNeeded()
    }
    private func recordIfNeeded(){
        guard let result=observation?.result,result.total>0,result != last,
              let data=try? JSONEncoder().encode(result) else{return}
        UserDefaults.standard.set(data,forKey:Self.key)
        last=result
    }
}
