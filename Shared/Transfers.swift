import Foundation
import ActivityKit
#if MAIN_APP
import UIKit
#endif
import Photos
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
    var primaryTotalBytes:Int64?=nil
    var secondaryTotalBytes:Int64?=nil
    var primaryUnknown:Bool?=nil
    var secondaryUnknown:Bool?=nil
    var lastProgressAt:Date?=nil
    var diagnostic:String?=nil
    var responseIssueCode:Int?=nil
    var saved=false
    var usedBackup=false
    var generation=UUID()
    var fileExt="jpg"
    var liveBatch:UUID?=nil
    // An Island can outlive this result while a second session is still busy.
    var resultBatchID:UUID?=nil
    // A discarded suspended task can move to another URLSession. Keep the
    // notification's original owner only while that attempt is in flight.
    var resultOwnerIsShare:Bool?=nil
    var traceID:UUID?=nil
    var linkBatch:String?=nil
    var linkNumber:Int?=nil
    enum Pending:String,Codable {case start,retry,resume}
    var pendingStart:Pending?=nil
    var pendingAdmission:Bool {pendingStart != nil}
    var folder:URL {Space.root.appendingPathComponent(id.uuidString,isDirectory:true)}
    func file(_ s:String)->URL {folder.appendingPathComponent(s)}
    /// Cleanup can retain this small description without retaining a transfer,
    /// its media URLs or a snapshot of the whole queue during directory I/O.
    struct OutputNames:Sendable {
        let kind:Kind
        let fileExt:String
        let hasAudio:Bool
        var primary:String {
            guard kind == .video else{return "image."+fileExt}
            return "video."+(WebLink.movies.contains(fileExt) ? fileExt:"mp4")
        }
        var result:String {kind == .live ? "paired."+fileExt:hasAudio ? "merged.mov":primary}
    }
    var outputNames:OutputNames {OutputNames(kind:asset.kind,fileExt:fileExt,hasAudio:!asset.audio.isEmpty)}
    var primary:URL {file(outputNames.primary)}
    var secondary:URL {file(asset.kind == .live ? "motion.mp4":"audio.m4a")}
    var resultURL:URL {file(outputNames.result)}
    var urls:[URL] {
        if isSecond { return asset.kind == .live ? asset.motion : asset.audio }
        return site == .red ? RedPhoto.transferURLs(asset) : asset.urls
    }
    var dual:Bool {asset.kind == .live || !asset.audio.isEmpty}
    var active:Bool {phase == .running || phase == .processing || phase == .waiting}
    var exportFiles:[URL] {
        let paths=[resultURL,file("paired.mov"),primary,secondary]
        var seen=Set<URL>()
        return paths.filter{FileManager.default.fileExists(atPath:$0.path) && seen.insert($0).inserted}
    }
    @discardableResult
    func write() -> Bool { writeFailure() == nil }

    func writeFailure() -> DownloadBudget.Failure? {
        return writeFailure(replacingOnly: false)
    }

    fileprivate func writeFailure(replacingOnly: Bool) -> DownloadBudget.Failure? {
        let room = Self.recordRoom()
        // A new failure on a full device has no stale record to retire.
        // Skip re-encoding the same potentially large payload on MainActor.
        if room <= Self.recordOverhead && !StorageMaintenance.directory(folder) { return .space }
        return saveRecord(in: folder, unpublished: false, replacingOnly: replacingOnly) { bytes in
            if bytes <= room { return true }
            // A failed or cancelled transfer must be able to replace its own
            // active metadata even when the reserve is all that remains.
            guard !active else { return false }
            return Checkpoint(file("task.json"))?.read(id) != nil || Self.recover(folder, id: id) != nil
        }
    }

    // Allow for block rounding and directory entries in addition to JSON.
    static let recordOverhead: Int64 = 16 * 1024

    static func recordRoom() -> Int64 {
        guard let free = DownloadBudget.freeBytes(at: Space.root), free > DownloadBudget.reserve else { return 0 }
        return free - DownloadBudget.reserve
    }

    func stageRecord(in folder: URL, remaining: inout Int64) -> DownloadBudget.Failure? {
        let staging = folder.deletingLastPathComponent()
        guard phase == .waiting, pendingStart == .start, session == Space.own,
              folder.lastPathComponent == id.uuidString,
              staging.deletingLastPathComponent() == Space.root.appendingPathComponent(StorageMaintenance.queuedRecords, isDirectory: true),
              StorageMaintenance.ExportLease.active(staging) else { return .invalid }
        return saveRecord(in: folder, unpublished: true) { bytes in
            guard remaining >= bytes else { return false }
            remaining -= bytes
            return true
        }
    }

    private func saveRecord(in folder: URL, unpublished: Bool, replacingOnly: Bool = false,
                            permits: (Int64) -> Bool) -> DownloadBudget.Failure? {
        guard safeRecord else{return .invalid}
        guard StorageMaintenance.directory(Space.root) else{return .space}
        do {
            var data=try JSONEncoder().encode(self)
            if data.count>DownloadBudget.maximumRecordBytes {
                // Keep a terminal record after rejecting pathological metadata.
                // It must not resurrect a previous active generation on disk.
                guard !active else{return .tooLarge}
                var summary=self
                summary.title=String(title.unicodeScalars.prefix(256))
                summary.message=String(message.unicodeScalars.prefix(256))
                summary.diagnostic=nil;summary.linkBatch=nil
                summary.source=source.flatMap{$0.absoluteString.utf8.count<=16384 ? $0:nil}
                summary.asset.sounds=[]
                summary.asset.codec=asset.codec.map{String($0.unicodeScalars.prefix(128))}
                summary.asset.urls=Self.shortList(asset.urls)
                summary.asset.audio=Self.shortList(asset.audio)
                summary.asset.motion=Self.shortList(asset.motion)
                summary.asset.preview=nil;summary.asset.photoSource=nil
                summary.asset.key=String(asset.key.unicodeScalars.prefix(256))
                summary.asset.tag=String(asset.tag.unicodeScalars.prefix(256))
                summary.asset.videoGroup=nil
                data=try JSONEncoder().encode(summary)
                if data.count>DownloadBudget.maximumRecordBytes {
                    // Keep every required track and its original rendition ID.
                    // An incomplete record could silently point a dual-track
                    // download at its video-only file on the next launch.
                    summary.asset.urls=Array(asset.urls.prefix(1))
                    summary.asset.audio=Array(asset.audio.prefix(1))
                    summary.asset.motion=Array(asset.motion.prefix(1))
                    data=try JSONEncoder().encode(summary)
                }
                guard data.count<=DownloadBudget.maximumRecordBytes else{return .tooLarge}
            }
            guard permits(Int64(data.count) + Self.recordOverhead) else { return .space }
            let target = folder.appendingPathComponent("task.json")
            if unpublished {
                // This directory is private until the main actor publishes
                // the complete row with an exclusive same-volume rename.
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try data.write(to: target, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            } else {
                if replacingOnly {
                    guard StorageMaintenance.directory(folder) else { return .space }
                } else { try StorageMaintenance.ensureDirectory(folder) }
                try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            return nil
        } catch {return .space}
    }
    static func shortList(_ urls:[URL])->[URL] {
        guard let primary=urls.first else{return []}
        // The first address also describes the file layout. Bound optional
        // mirrors only. Never trim a URL or lose an entire track.
        return [primary]+urls.dropFirst().lazy.filter{$0.absoluteString.utf8.count<=16384}.prefix(7)
    }

    /// A same-directory rename normally works even if the volume is too full
    /// to atomically write another JSON file. Recovery treats it as stopped.
    private struct Checkpoint {
        let file: URL
        let stamp: StorageMaintenance.Stamp
        let live: UUID?
        let result: UUID?

        init?(_ file: URL) {
            let name = file.lastPathComponent
            if name == "task.json" || name == "interrupted.json" {
                live = nil; result = nil
            } else {
                let fields = name.split(separator: ".", omittingEmptySubsequences: false)
                guard fields.count == 4, fields[0] == "interrupted", fields[3] == "json",
                      let a = UUID(uuidString: String(fields[1])), a.uuidString == fields[1],
                      let b = UUID(uuidString: String(fields[2])), b.uuidString == fields[2] else { return nil }
                live = a; result = b
            }
            guard let stamp = StorageMaintenance.Stamp(file) else { return nil }
            self.file = file
            self.stamp = stamp
        }

        func read(_ id: UUID) -> Transfer? {
            guard let data = StorageMaintenance.read(file, limit: DownloadBudget.maximumRecordBytes),
                  let row = try? JSONDecoder().decode(Transfer.self, from: data),
                  row.id == id, row.safeRecord, StorageMaintenance.Stamp(file) == stamp else { return nil }
            return row
        }
    }

    // Never enumerate the contents of a healthy transfer directory.
    private static func interruptions(_ folder: URL) -> [Checkpoint] {
        guard StorageMaintenance.directory(folder),
              StorageMaintenance.Stamp(folder.appendingPathComponent("task.json")) == nil,
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { $0.lastPathComponent.hasPrefix("interrupted.") }
            .compactMap(Checkpoint.init).sorted { $0.stamp.modified > $1.stamp.modified }
    }

    private static func recover(_ folder: URL, id: UUID) -> (Checkpoint, Transfer)? {
        for record in interruptions(folder) {
            if let row = record.read(id) { return (record, row) }
        }
        return nil
    }

    func quarantineStaleRecord() {
        guard !active, StorageMaintenance.directory(folder) else { return }
        let normal = file("task.json")
        let source: Checkpoint, original: Transfer
        if let record = Checkpoint(normal) {
            guard let prior = record.read(id) else { return }
            source = record; original = prior
        } else if let recovered = Self.recover(folder, id: id) {
            (source, original) = recovered
        } else { return }
        func available(_ path: URL) -> Bool {
            if source.file == path { return true }
            guard let prior = Checkpoint(path) else { return !FileManager.default.fileExists(atPath: path.path) }
            return prior.stamp.modified <= source.stamp.modified && prior.read(id) != nil
        }
        var target = file("interrupted.json")
        if original.liveBatch != liveBatch || original.resultBatchID != resultBatchID || !available(target) {
            guard let liveBatch, let resultBatchID else { return }
            target = file("interrupted.\(liveBatch.uuidString).\(resultBatchID.uuidString).json")
            guard available(target) else { return }
        }
        if source.file != target {
            guard StorageMaintenance.Stamp(source.file) == source.stamp else { return }
            do { try StreamOutput.install(source.file, at: target) } catch { return }
        }
        for old in Self.interruptions(folder) where old.file != target && old.stamp.modified <= source.stamp.modified {
            guard old.read(id) != nil, StorageMaintenance.Stamp(target) == source.stamp,
                  StorageMaintenance.Stamp(normal) == nil else { continue }
            StorageMaintenance.remove(old.file, ifUnchanged: old.stamp)
        }
    }
    static func readAll()->[Transfer] { TransferDisk.records() }
    static func recovered(_ folder:URL,id:UUID)->Transfer? {
        guard let (record, original) = Self.recover(folder, id: id) else { return nil }
        var item = original
        if let live = record.live, let result = record.result {
            item.liveBatch = live
            item.resultBatchID = result
        }
        item.phase = .failed; item.taskIDs = nil; item.companion = nil; item.pendingStart = nil
        item.responseIssueCode = URLError.Code.cannotWriteToFile.rawValue
        item.message = tr("写入失败，请检查剩余空间。")
        return item
    }
}
@MainActor
final class Transfers:NSObject, @preconcurrency URLSessionDownloadDelegate {
    static let shared=Transfers()
    let events = TransferEvents()
    let notices = DownloadNotifications()
    private var store = TransferStore()
    private let inventory = TransferInventory()
    var inventoryReady: Bool { inventory.ready }
    var inventoryCurrent: Bool { inventory.current }
    private var activated = false
    var rows: [Transfer] { store.rows }
    var activeCount: Int { store.activeCount }
    func transfer(_ id: UUID) -> Transfer? { store.transfer(id) }
    // Protected files can be temporarily inaccessible without being deleted.
    private static func confirmedMissing(_ folder:URL)->Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath:folder.path);return false }
        catch CocoaError.fileReadNoSuchFile {return true}
        catch CocoaError.fileNoSuchFile {return true}
        catch {return false}
    }
    func retainsFailedRecord(_ id:UUID)->Bool {
        if dirtyRecords.contains(id) && !deferredFolders.contains(id) {return true}
        return !Self.confirmedMissing(Space.root.appendingPathComponent(id.uuidString,isDirectory:true))
    }
    private func clearDeferred(_ id:UUID) {
        if dirtyRecords.remove(id) != nil { deferredFolders.remove(id) }
    }
    func canHandoff(_ ids:Set<UUID>)->Bool {
        guard ids.isDisjoint(with:dirtyRecords) else { return false }
        return uncheckpointed.isEmpty || ids.allSatisfy { uncheckpointed[$0] == nil }
    }

    /// Before resuming work after an await, reject both removed and retried
    /// tasks. A retry may reuse the same row ID with a different generation.
    func transfer(_ id: UUID, generation: UUID) -> Transfer? {
        guard let row=store.transfer(id), row.generation == generation else {return nil}
        return row
    }
    func transfers(matching ids: Set<UUID>) -> [Transfer] { store.transfers(matching: ids) }
    func callbackTransfer(generation: UUID) -> Transfer? { store.callback(generation: generation) }
    var previewSnapshot:Task<PreviewDownloads,Never>?
    let requestTraces=NSMapTable<URLSessionTask,TransferTrace>(keyOptions:[.weakMemory,.objectPointerPersonality],valueOptions:.strongMemory)
    var sessions:[String:URLSession]=[:]
    var callbacks=[String:[()->Void]]()
    private var attaching = [String:Int]()
    var processing=Set<UUID>()
    var joining=Set<UUID>()
    var streamWork=[UUID:StreamWork]()
    var assemblyTasks=[UUID:Task<Void,Never>]()
    var stoppingWriters=[UUID:Task<Void,Never>]()
    var admission=TransferAdmission()
    var draining=Set<String>()
    var uncheckpointed=[UUID:UUID]()
    private var dirtyRecords=Set<UUID>()
    // A peer can remove a prior interrupted record, never a memory-only row.
    private var deferredFolders=Set<UUID>()
    private var recordRetry:Task<Void,Never>?
    private var retryWaiters=Set<UUID>()
    var monitor=DownloadBudget.Monitor()
    var responseBudgets=[ObjectIdentifier:DownloadBudget.Body]()
    var budgetOwners=[ObjectIdentifier:(session:String,transfer:UUID,generation:UUID)]()
    var streamLoaders=[UUID:Task<Void,Never>]()
    var pendingValidation=[UUID:String]()
    var recoveryChecks=Set<String>()
    var checkAgain=Set<String>()
    var networkInterruptions=Set<UUID>()
    private var waitingNotices=[UUID:Int]()
    var sessionResets=Set<String>()
    var lanes:Int {min(8,max(1,Space.defaults.object(forKey:"lanes") as? Int ?? 4))}
    #if MAIN_APP
    private(set) lazy var liveDownloads = DownloadActivity(rows: { [weak self] ids in self?.transfers(matching:ids) ?? [] })
    #endif
    private override init(){super.init()}

    /// Share one cold read between foreground, intents and background work.
    /// Install the transfer and callback indexes before attaching URLSession.
    func prepare() async {
        await inventory.read(initialOnly:true) { [self] in install($0,changed:$1) }
    }

    /// A long-lived intent process may predate a new share-extension batch.
    /// Querying status must not itself start paused or pending work.
    func prepareForIntent() async throws {
        if inventoryReady && Space.shared != nil {await refreshInventory(requireFresh:true)}
        else {await prepare()}
        try Task.checkCancellation()
        guard inventoryCurrent else {throw Problem("暂时无法读取下载记录，请重试。")}
    }

    // Constructing the home screen touches Transfers.shared. Defer the staging
    // sweep until the first successful read, including a headless reconnect.
    private static let recoverStaging: Void = QueuedRecords.recover()

    private func install(_ snapshot: TransferDisk.Snapshot, changed: Set<UUID>) {
        _ = Self.recoverStaging
        if let loaded = snapshot.applying(to:store,changed:changed,dirty:dirtyRecords) {
            store = loaded
            previewSnapshot = nil
            rebuildAdmission()
            notices.restore(from:self)
            events.send(.reset,activeCount:store.activeCount)
        }
        #if MAIN_APP && os(iOS)
        // A system wake may never create a scene. Even an unchanged index
        // can be the first wake after foreground activation was interrupted.
        if UIApplication.shared.applicationState == .background {
            BackgroundStatus.shared.start()
        }
        #endif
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
        config.timeoutIntervalForResource=12*3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache=nil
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
        guard inventoryCurrent,UIApplication.shared.applicationState != .background,callbacks[Space.own]==nil else{return}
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
                for item in self.transfers(matching:ids) where item.active {
                    let known=Set(item.taskIDs?.map{$0.value} ?? [])
                    let present=known.intersection(running)
                    let companion=item.companion.map{running.contains($0.taskID)} ?? false
                    let count=present.count+(companion ? 1:0)
                    guard count>0 else{continue}
                    DiagnosticLog.record(.registered,task:item.id,
                        elapsedMS:Int((ProcessInfo.processInfo.systemUptime-started)*1000),count:count,trace:item.traceID,fields:item.traceFields)
                }
            }
        }
    }
    func reconnect(_ name:String,completion:@escaping ()->Void) {
        guard name==Space.own || (name==Space.shareID && Space.shared != nil) else{completion();return}
        // UIKit can deliver a second completion while local work is in flight.
        // Register it before creating the session that starts delegate delivery.
        if sessions[name] == nil {flushed.remove(name)}
        callbacks[name,default:[]].append(completion)
        attaching[name,default:0] += 1
        let key = UUID()
        pendingValidation[key] = name
        Task { @MainActor in
            // The extension may just have written a new task while an earlier
            // scan was running. Inventory must precede delegate delivery.
            await refreshInventory(requireFresh:true)
            if !inventoryCurrent {
                try? await Task.sleep(for:.milliseconds(180))
                await refreshInventory(requireFresh:true)
            }
            // The last overlapping reconnect owns registration and flush.
            if let count=attaching[name],count>1 {
                attaching[name]=count-1
                pendingValidation[key]=nil
                return
            }
            attaching[name]=nil
            guard inventoryCurrent else {
                // Never attach a new session to an empty or stale index. If a
                // session was already attached, let its real flush release it.
                pendingValidation[key]=nil
                if sessions[name]==nil {flushed.insert(name)}
                release(name)
                return
            }
            _=session(name)
            recoverWork()
            pendingValidation[key] = nil
            if flushed.contains(name) {checkTransfers(in:name);release(name)}
        }
    }

    private func refreshInventory(requireFresh: Bool) async {
        // A previous write may have failed on a full volume. A newer in-memory
        // terminal state must take precedence over a stale running record.
        await retryDeferredRecords()
        await inventory.read(initialOnly:false, requireFresh:requireFresh) { [self] in install($0,changed:$1) }
    }

    /// Foreground refresh, manual cache reclaim and a background wake can
    /// overlap. Share one bounded pass. Never retry a deleted or replaced row.
    func retryDeferredRecords() async {
        if let recordRetry {await recordRetry.value;return}
        guard !dirtyRecords.isEmpty else{return}
        let ids=Array(dirtyRecords)
        let retry=Task { @MainActor in
            defer {recordRetry=nil}
            var yieldAt=ContinuousClock.now.advanced(by:.milliseconds(2))
            for id in ids {
                if ContinuousClock.now >= yieldAt {
                    await Task.yield()
                    yieldAt=ContinuousClock.now.advanced(by:.milliseconds(2))
                }
                guard dirtyRecords.contains(id) else{continue}
                guard let item=transfer(id) else{clearDeferred(id);continue}
                let replacing=deferredFolders.contains(id)
                if item.writeFailure(replacingOnly:replacing)==nil {
                    clearDeferred(id)
                    inventory.changed(id)
                    if item.phase == .finished { await DownloadCleanup.shared.finished(item) }
                } else if replacing && Self.confirmedMissing(item.folder) {
                    clearDeferred(id)
                    // The peer already removed it. Retire only the local row.
                    rejectDuplicate(item)
                }
            }
        }
        recordRetry=retry
        await retry.value
    }

    #if MAIN_APP
    /// Capture an index snapshot without starting or resuming a transfer.
    func recordsForBackup() async throws -> [Transfer] {
        await refreshInventory(requireFresh: true)
        guard inventoryCurrent else { throw Problem("暂时无法读取下载记录，请重试。") }
        return rows
    }
    #endif

    func reload(requireFresh: Bool = false, ifCurrent: @MainActor () -> Bool = {true}) async {
        await refreshInventory(requireFresh:requireFresh)
        guard ifCurrent() else { return }
        recoverWork()
    }

    // On normal first activation there has been no background transition.
    // Reuse the initial scan. Explicit handoffs always request a fresh view.
    func requireRefreshOnActivation() { activated=true }

    func activateQueue() async {
        if !activated, !needsSharedRefresh {
            activated = true
            await prepare()
            if inventoryCurrent && !needsSharedRefresh {
                if Space.shared == nil {recoverWork();return}
                if !(await TransferDisk.rootChanged(since:inventory.rootVersion)) {recoverWork();return}
            }
        }
        activated = true
        // An in-flight read may have started before the app was suspended.
        // Extension handoffs made while suspended require a newer snapshot.
        await reload(requireFresh: Space.shared != nil)
    }

    private var needsSharedRefresh: Bool {
        Space.shared != nil && rows.contains { $0.active && $0.session == Space.shareID }
    }

    private func recoverWork() {
        guard inventoryCurrent else{return}
        // A pending callback is a promise to reconnect, not an attached
        // session. An older foreground read must wait for its newer index.
        func ready(_ name:String)->Bool {
            attaching[name] == nil && (name == Space.own || callbacks[name] != nil)
        }
        if ready(Space.own) {drain(Space.own)}
        for name in callbacks.keys where name != Space.own && ready(name) {drain(name)}
        for name in Set(rows.filter{$0.canResume && $0.plan==nil && ready($0.session)}.map(\.session)) {
            suspendPausedTasks(in:name)
        }
        for item in rows where item.phase == .processing && !processing.contains(item.id) && !joining.contains(item.id) && ready(item.session) {
            if item.isStream {recoverStream(item)}
            else if item.plan != nil {recoverAssembly(item)} else {finish(item)}
        }
        #if MAIN_APP
        liveDownloads.restore(rows)
        WebCacheReclaimer.resume()
        let active=rows.filter(\.active)
        if !active.isEmpty, UIApplication.shared.applicationState == .active {
            if active.contains(where:{$0.session==Space.own}),callbacks[Space.own]==nil {
                _=session(Space.own)
                checkTransfers(in:Space.own,afterLaunch:true)
            }
        }
        #endif
    }
    @discardableResult
    func put(_ t:Transfer,persist:Bool=true,progressOrigin:String="state_update") -> Bool {
        // Do not start a task whose identity cannot survive a relaunch.
        // A terminal error is still visible in memory on a full volume.
        let failure=persist ? (deferredFolders.contains(t.id) ? t.writeFailure(replacingOnly:true) : t.writeFailure()) : nil
        if let failure,t.active {
            stopForBudget(t,failure:failure)
            return false
        }
        let committed=failure==nil
        if persist {
            uncheckpointed[t.id]=nil
            if committed {clearDeferred(t.id)}
            else {
                dirtyRecords.insert(t.id)
                if !Self.confirmedMissing(t.folder) {
                    deferredFolders.insert(t.id)
                    t.quarantineStaleRecord()
                }
            }
        }
        let before=transfer(t.id)
        if let previous=before {
            if previous.phase == .finished || t.phase == .finished {previewSnapshot=nil}
            // Covers tiny files delivered directly to didFinishDownloadingTo.
            // lastProgressAt survives a retry even when the byte count resets.
            if previous.active && previous.lastProgressAt==nil && (t.receivedBytes ?? 0)>0 {
                DiagnosticLog.record(.firstByte,task:t.id,bytes:t.receivedBytes,elapsedMS:t.elapsedMS,trace:t.traceID,
                                     fields:["progress_origin":progressOrigin])
            }
            if !t.active || previous.generation != t.generation || previous.lastProgressAt != t.lastProgressAt {
                waitingNotices[t.id]=nil
            }
            if previous.phase != t.phase {
                switch t.phase {
                case .finished:DiagnosticLog.record(.completed,task:t.id,bytes:t.receivedBytes,elapsedMS:t.elapsedMS,trace:t.traceID,fields:t.traceFields)
                case .failed:DiagnosticLog.record(.failed,task:t.id,bytes:t.receivedBytes,attempt:t.attempt,code:t.responseIssueCode,elapsedMS:t.elapsedMS,trace:t.traceID,fields:t.traceFields)
                case .cancelled:DiagnosticLog.record(.cancelled,task:t.id,bytes:t.receivedBytes,trace:t.traceID)
                case .paused:DiagnosticLog.record(.paused,task:t.id,bytes:t.receivedBytes,code:t.responseIssueCode,trace:t.traceID,fields:t.traceFields)
                default:break
                }
            }
            if previous.generation != t.generation || !t.active {networkInterruptions.remove(previous.generation)}
        }
        else {
            if t.phase == .finished {previewSnapshot=nil}
        }
        inventory.changed(t.id)
        let change=store.put(t)
        settleAdmission(t,previous:before)
        if !t.active {
            releaseBudget(for:t.id)
        } else if let before,before.generation != t.generation {
            releaseBudget(for:t.id,generation:before.generation)
        }
        events.send(change,activeCount:store.activeCount)
        if !t.active {notices.changed(t,in:self)}
        #if os(iOS)
        if t.phase == .finished && before?.phase != .finished { DownloadCacheSites.record(t) }
        #endif
        #if MAIN_APP
        if store.activeCount == 0 && (change.active || t.phase == .finished) { WebCacheReclaimer.queueIdle() }
        liveDownloads.changed(t,rows:rows)
        #endif
        return committed
    }
    // A concurrently installed directory belongs to another writer. Drop
    // only this unstarted local admission. Never erase or replace that row.
    func rejectDuplicate(_ item: Transfer) {
        inventory.changed(item.id)
        admission.release(item.id, in: item.session)
        let change = store.remove([item.id])
        notices.restore(from: self)
        #if MAIN_APP
        liveDownloads.removed(item)
        if store.activeCount == 0 { WebCacheReclaimer.queueIdle() }
        #endif
        events.send(change, activeCount: store.activeCount)
        drain(item.session)
    }

    func noteWaiting(_ item:Transfer,code:Int?=nil){
        // One entry per stall, and at most one additional entry if the
        // transport later supplies a more specific numeric error.
        if let old=waitingNotices[item.id],old != 0 || code==nil {return}
        waitingNotices[item.id]=code ?? 0
        DiagnosticLog.record(.waiting,task:item.id,bytes:item.receivedBytes,attempt:item.attempt,code:code,elapsedMS:item.elapsedMS,trace:item.traceID,fields:item.traceFields)
    }
    func enqueue(_ assets:[Resource],post:Post,album:Bool,retries:Int,liveIntent:Bool=false,forward:(@MainActor (ShareSubmission)->[UUID])?=nil)->[UUID] {
        guard !assets.isEmpty, !assets.contains(where: { $0.redLimited != nil }) else{return []}
        let total=max(post.historyKeys.count,Set(assets.map{$0.historyKey(site:post.site)}).count)
        let plans=assets.map{Transfer(title:post.title,site:post.site,asset:$0,album:album,retries:RetryPolicy.count(retries),source:post.source,expectedCount:total,traceID:post.id)}
        if let forward {return forward(ShareSubmission(items:plans,title:post.title,cover:post))}
        return enqueuePrepared(plans,title:post.title,liveIntent:liveIntent,coverPost:post)
    }
    /// One handoff, registration check and Live Activity for a mixed batch.
    func enqueuePrepared(_ plans:[Transfer],title:String,liveIntent:Bool=false,coverPost:Post?=nil)->[UUID] {
        guard !plans.isEmpty else{return []}
        #if MAIN_APP
        let startup=DownloadHandoff()
        defer {startup.end()}
        #endif
        // Replayed handoffs keep their original UUIDs. Never start a second
        // URLSession task for an item already admitted to the queue.
        var seen=Set<UUID>()
        var new=plans.filter{$0.asset.redLimited == nil && transfer($0.id)==nil && seen.insert($0.id).inserted}
        guard !new.isEmpty else{return []}
        // Send the first resume() before requesting UI or doing disk I/O for
        // the rest of a batch. start persists the real task IDs before resume.
        _=session(Space.own)
        #if MAIN_APP
        for i in new.indices {liveDownloads.include(&new[i])}
        #else
        let batch=UUID()
        for i in new.indices {new[i].liveBatch=batch}
        #endif
        // A missing URL can fail synchronously on the first start().
        for i in new.indices {
            notices.prepare(&new[i])
            if !admission.admit(new[i].id,in:new[i].session) {
                new[i].phase = .waiting
                new[i].pendingStart = .start
            }
        }
        for item in new {inventory.changed(item.id)}
        let change=store.prepend(Array(new.reversed()))
        events.send(change,activeCount:store.activeCount)
        for item in new where !item.pendingAdmission {
            DiagnosticLog.record(.queued,task:item.id,trace:item.traceID,fields:item.traceFields)
            start(item)
            DiagnosticLog.record(.started,task:item.id,elapsedMS:item.elapsedMS,trace:item.traceID)
        }
        checkpoint(new.filter(\.pendingAdmission))
        confirmSubmission(new.filter{!$0.pendingAdmission})
        #if MAIN_APP
        ContinuedDownloads.shared.track(new, activity:liveDownloads, title:title, intent:liveIntent, post:coverPost)
        #endif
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
        guard DownloadBudget.permitsWrite(0,at:Space.root) else{stopForBudget(source,failure:.space);return}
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
        defer {
            if let partner {
                if let current=transfer(item.id),current.active,current.ownsCompanion(partner) {partner.resume()}
                else {partner.cancel()}
            }
        }
        let probe=item.asset.kind == .video && !item.isSecond && item.plain != true && lanes>1
        if probe && startKnownSegments(item,url:url) {return}
        if probe {
            req.setValue("bytes=0-\(SegmentPlan.first-1)",forHTTPHeaderField:"Range")
            req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        }
        #if MAIN_APP && DEBUG && targetEnvironment(simulator)
        BackgroundProbe.mark(&req,generation:item.generation)
        #endif
        let task=session(item.session).downloadTask(with:req)
        var expected=SizeHeader.declared(url)
        if probe {expected=min(SegmentPlan.first,expected ?? SegmentPlan.first)}
        else if expected==nil && item.asset.kind != .video && !item.isSecond {expected=8*1024*1024}
        configure(task,request:req,expected:expected)
        task.taskDescription=item.generation.uuidString+(probe ? ":0":"")
        item.taskIDs=[(probe ? 0:-1):task.taskIdentifier]
        if item.attempt>0 {task.earliestBeginDate=Date(timeIntervalSinceNow:Double(min(5,item.attempt)))}
        traceStart(item,task,stage:probe ? "download.rangeProbe":item.isSecond ? "download.secondary":"download.main",part:probe ? 0:nil)
        guard put(item) else{task.cancel();return}
        task.resume()
    }
    func urlSession(_ session:URLSession,taskIsWaitingForConnectivity task:URLSessionTask){
        if let item=row(task,in:session){noteWaiting(item)}
    }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didWriteData bytesWritten:Int64,totalBytesWritten:Int64,totalBytesExpectedToWrite:Int64){
        guard var item=row(downloadTask,in:session) else{
            guardUnclaimed(downloadTask,in:session,written:totalBytesWritten,expected:totalBytesExpectedToWrite)
            return
        }
        guard enforceBudget(item,task:downloadTask,written:totalBytesWritten,expected:totalBytesExpectedToWrite) else{return}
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
            requestTrace(downloadTask,for:item)?.log(.decodingError,task:downloadTask,more:["failure":"range.response_mismatch"])
            downloadTask.cancel();fallback(item);return
        }
        reportBytes(item,task:downloadTask,written:totalBytesWritten,expected:totalBytesExpectedToWrite)
    }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL) {
        guard var item=row(downloadTask,in:session) else{
            unmatchedCallback(downloadTask,in:session,stage:"download.received")
            return
        }
        sessionResets.remove(item.session)
        guard let info=try? location.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
              info.isRegularFile==true,info.isSymbolicLink != true,let bytes=info.fileSize,bytes>=0 else{
            stopForBudget(item,failure:.invalid);return
        }
        guard enforceBudget(item,task:downloadTask,written:Int64(bytes),expected:downloadTask.countOfBytesExpectedToReceive,final:true) else{return}
        let diagnostic=requestTrace(downloadTask,for:item)
        diagnostic?.received(downloadTask,location:location)
        if item.isStream {receiveStream(item,task:downloadTask,file:location);return}
        let http=downloadTask.response as? HTTPURLResponse
        let code=http?.statusCode ?? 0
        let mime=http?.mimeType ?? ""
        let partner=item.ownsCompanion(downloadTask)
        func invalid(_ reason:String,_ cause:String){
            // Non-success HTTP status has its own httpFailure event already.
            if (200..<300).contains(code) || http==nil {
                diagnostic?.log(.decodingError,task:downloadTask,more:["operation":"media.validate",
                    "reason":cause,"failure":TracePrivacy.text(tr(reason))])
            }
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
            guard SegmentPlan.isCompleteRange(value,length:Int64(length)) else{invalid("文件返回不完整。","range.incomplete");return}
        }
        guard (200...299).contains(code),!mime.contains("html"),!mime.contains("json"),!mime.contains("mpegurl") else {
            invalid(TransferIssue.http(code),http==nil ? "http.missing":"mime.unexpected");return
        }
        if !partner && !item.isSecond && item.asset.kind != .video {
            if item.site == .web,mime.lowercased()=="image/svg+xml",let prefix=try? StreamFiles.prefix(location),
               String(decoding:prefix,as:UTF8.self).range(of:#"(?i)<svg[\s>]"#,options:.regularExpression) != nil {
                item.fileExt="svg";item.asset.codec="SVG"
            }else{
            guard let img=CGImageSourceCreateWithURL(location as CFURL,nil),CGImageSourceGetCount(img)>0,
                  let type=CGImageSourceGetType(img) as String? else {invalid("图片解码失败。","image.decode");return}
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
                invalid("平台未返回可保存的媒体文件。","container.unsupported");return
            }
            item.fileExt=ext
        } else {
            guard let h=try? FileHandle(forReadingFrom:location) else{invalid("视频无法读取。","video.unreadable");return}
            let data=(try? h.read(upToCount:128)) ?? Data()
            try? h.close()
            guard data.count>=12 && (["ftyp","moof","styp","moov","mdat"].contains(String(decoding:data[4..<8],as:UTF8.self)) || data.starts(with:Data("fLaC".utf8))) else {
                invalid("平台未返回可保存的媒体文件。","container.unsupported");return
            }
        }
        let dest=(partner || item.isSecond) ? item.secondary:item.primary
        do {
            try StreamOutput.install(location,at:dest,capacity:DownloadBudget.permitsWrite)
            item.recordBytes(Int64(bytes),secondary:partner || item.isSecond)
            if partner || item.isSecond {item.secondaryTotalBytes=Int64(bytes)}
            else {item.primaryTotalBytes=Int64(bytes)}
        } catch {
            diagnostic?.log(.decodingError,task:downloadTask,more:RequestTrace.error(error).merging(["operation":"file.move"]){$1})
            stopForBudget(item,failure:.space)
            return
        }
        if partner {companionProgress(item,fraction:1,saved:true);return}
        advance(item)
    }
    func advance(_ original:Transfer) {
        var item=original
        item.handoffs=nil;item.taskIDs=nil
        if !item.isSecond && item.primaryBytes>0 {item.primaryTotalBytes=item.primaryBytes}
        if item.dual && !item.isSecond {takeCompanion(item)}
        else {finish(item)}
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError e:Error?) {
        releaseBudget(ObjectIdentifier(task))
        defer {requestTraces.removeObject(forKey:task)}
        if let e,DiagnosticLog.isEnabled {
            let trace=requestTraces.object(forKey:task) ?? row(task,in:session).flatMap{requestTrace(task,for:$0)}
            if trace==nil {unmatchedCallback(task,in:session,stage:"download.error",error:e)}
            let cancelled=(e as? URLError)?.code == .cancelled
            trace?.log(cancelled ? .operation:.transportError,task:task,more:RequestTrace.error(e).merging([
                "operation":cancelled ? "request.cancelled":"request.failed"
            ]){$1},code:(e as NSError).code)
        }
        guard var item=row(task,in:session) else{return}
        if let e,let failure=Self.storageFailure(e) {stopForBudget(item,failure:failure);return}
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
            DiagnosticLog.record(.retry,task:t.id,bytes:t.receivedBytes,attempt:t.attempt,code:t.responseIssueCode,trace:t.traceID,fields:t.traceFields)
            t.progress=t.isSecond ? 0.55:t.companionProgress
            start(t)
        } else {fail(t,reason)}
    }
    func fail(_ item:Transfer,_ reason:String){
        cancelCompanion(item)
        var t=item;t.companion=nil;t.phase = .failed;t.diagnostic=tr(reason);t.message=tr(reason);put(t)
    }
    private func commitFinished(_ item: Transfer) async {
        guard transfer(item.id,generation:item.generation)?.phase == .processing else { return }
        var result = item
        result.phase = .finished
        result.progress = 1
        result.taskIDs = nil
        result.handoffs = nil
        guard put(result) else { return }
        await DownloadCleanup.shared.finished(result)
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
        guard put(t) else{
            #if MAIN_APP
            ProcessingWindow.shared.end(input.id)
            #endif
            processing.remove(input.id);release(input.session)
            return
        }
        let operation=t.asset.kind == .live ? "live.pair":t.dual ? "media.mux":"file.finalize"
        DiagnosticLog.record(.processing,task:t.id,bytes:t.receivedBytes,elapsedMS:t.elapsedMS,trace:t.traceID,
                             fields:t.traceFields.merging(["operation":operation]){$1})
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
                    do {
                        try await Library.add(t);t.saved=true
                        DiagnosticLog.record(.saved,task:t.id,trace:t.traceID,fields:RequestTrace.media(t.asset))
                    }
                    catch {
                        DiagnosticLog.record(.albumFailed,task:t.id,bytes:t.receivedBytes,trace:t.traceID,fields:RequestTrace.error(error))
                        // The final file is complete. A PhotoKit error can be
                        // retried from Downloads without rebuilding the media.
                        t.message=tr("已下载，未存入相册")
                        await commitFinished(t)
                        return
                    }
                }
                t.message=t.saved ? (t.asset.kind == .live ? tr("实况已存入相册"):tr("已存入相册")):tr("已保存在下载中")
                if t.usedBackup {t.message += tr(" · 使用备用源")}
                await commitFinished(t)
            }catch{
                DiagnosticLog.record(.decodingError,task:t.id,code:(error as NSError).code,trace:t.traceID,
                                     fields:RequestTrace.error(error).merging(["stage":"media.assemble","operation":operation]){$1})
                if let failure=Self.storageFailure(error) {stopForBudget(t,failure:failure);return}
                let detail=(error as? Problem)?.errorDescription ?? (tr("媒体处理失败")+" · "+String((error as NSError).code))
                fail(t,detail+(t.exportFiles.isEmpty ? "" : tr(" 原件已保留。")))
            }
        }
    }
    /// Export a finished local file without queuing another download or rebuilding
    /// a Live Photo. Keep the finished record intact even if PhotoKit fails.
    func saveExisting(_ item:Transfer) async throws {
        try Task.checkCancellation()
        guard var t=transfer(item.id,generation:item.generation),
              t.phase == .finished,processing.insert(t.id).inserted else{throw CancellationError()}
        defer {processing.remove(t.id);release(t.session)}
        let files=t.asset.kind == .live ? [t.resultURL,t.file("paired.mov")]:[t.resultURL]
        guard files.allSatisfy({FileManager.default.isReadableFile(atPath:$0.path)}) else{
            throw Problem("本机文件不完整，请重新下载。")
        }
        guard await Library.prepare() else{
            DiagnosticLog.record(.albumFailed,task:t.id,bytes:t.receivedBytes,trace:t.traceID,fields:["failure":"photos.permission_denied"])
            throw Problem("请允许添加到相册，文件仍保留在下载中。")
        }
        try Task.checkCancellation()
        guard transfer(t.id,generation:t.generation)?.phase == .finished else{
            throw CancellationError()
        }
        #if MAIN_APP
        ProcessingWindow.shared.begin(t.id)
        defer {ProcessingWindow.shared.end(t.id)}
        #endif
        // Once PhotoKit commits, record the result even if the caller went away.
        do {try await Library.add(t)}
        catch {
            DiagnosticLog.record(.albumFailed,task:t.id,bytes:t.receivedBytes,trace:t.traceID,fields:RequestTrace.error(error))
            throw error
        }
        guard transfer(t.id,generation:t.generation)?.phase == .finished else{return}
        t.saved=true;t.album=true;t.generation=UUID()
        DiagnosticLog.record(.saved,task:t.id,trace:t.traceID,fields:t.traceFields)
        t.message=t.asset.kind == .live ? tr("实况已存入相册"):tr("已存入相册")
        if t.usedBackup {t.message+=tr(" · 使用备用源")}
        put(t)
    }
    // Count only requests accepted by this caller. A duplicate tap while
    // media assembly unwinds must not announce or submit another retry.
    @discardableResult
    func retryConfirmed(_ selection:[Transfer],liveIntent:Bool=false,blocked:(@MainActor ()->Void)?=nil)->Int {
        var accepted=0
        var waiting=[(item:Transfer,worker:Task<Void,Never>)]()
        for item in selection {
            guard let t=transfer(item.id,generation:item.generation),t.phase==item.phase,
                  t.phase == .failed || t.phase == .cancelled,!retryWaiters.contains(t.id) else{continue}
            if joining.contains(t.id),let worker=stoppingWriters[t.id] ?? assemblyTasks[t.generation] {
                retryWaiters.insert(t.id)
                waiting.append((t,worker))
            } else {retrySelected(t,liveIntent:liveIntent)}
            accepted+=1
        }
        guard !waiting.isEmpty else{return accepted}
        // Revalidate deferred items together. Another window or a shortcut
        // may submit the same asset while we wait for the former file writer.
        Task { @MainActor [waiting] in
            for entry in waiting {await entry.worker.value}
            for entry in waiting {retryWaiters.remove(entry.item.id)}
            if liveIntent,waiting.count==1 {
                guard let current=Transfer.latestRetryCandidate(in:rows,matching:waiting[0].item) else{blocked?();return}
                retrySelected(current,liveIntent:true)
                return
            }
            let ready=Transfer.retryCandidates(waiting.map(\.item),in:rows,includeCancelled:true)
            for item in ready {retrySelected(item,liveIntent:liveIntent)}
            if ready.count<waiting.count {blocked?()}
        }
        return accepted
    }

    private func retrySelected(_ item:Transfer,liveIntent:Bool) {
        var t=item
        DiagnosticLog.record(.retry,task:t.id,bytes:t.receivedBytes,attempt:0,code:t.responseIssueCode,trace:t.traceID,fields:t.traceFields.merging(["retry_source":"user"]){$1})
        t.session=Space.own
        t.handoffs=nil
        #if MAIN_APP
        liveDownloads.include(&t)
        ContinuedDownloads.shared.track([t], activity:liveDownloads, title:t.title, intent:liveIntent)
        #else
        t.liveBatch=UUID()
        #endif
        notices.prepare(&t,replacing:item)
        offer(t,action:.retry)
    }
    func retryAdmitted(_ item:Transfer) {
        var t=item
        if t.isStream && !FileManager.default.fileExists(atPath:t.primary.path) {
            if [401,403,404,410].contains(t.responseIssueCode ?? 0) ||
                t.message==tr(StreamIssue.failed.rawValue) || t.message==tr(StreamIssue.malformed.rawValue){
                guard dropStream(t,files:true) else {stopForBudget(t,failure:.space);return}
            }
            t.attempt=0;startStream(t);return
        }
        if t.plan != nil {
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
        guard var t=transfer(item.id),t.generation==item.generation,
              t.canPause || t.canResume || t.phase == .waiting else{return}
        stopTasks(t)
        if t.isStream {dropStream(t,files:true)}
        cancelCompanion(t)
        clearParts(t)
        assemblyTasks[t.generation]?.cancel()
        t.generation=UUID();t.taskIDs=nil;t.pendingStart=nil
        t.plan=nil;t.companion=nil;t.phase = .cancelled;t.message=tr("已停止");put(t)
    }
    func remove(_ item:Transfer){remove([item])}
    func remove(_ items:[Transfer]){
        var removed=Set<UUID>()
        for item in items {
            guard !processing.contains(item.id),let stored=transfer(item.id),
                  stored.generation==item.generation,!stored.active,
                  !removed.contains(stored.id),!joining.contains(stored.id) else{continue}
            if stored.canResume {stopTasks(stored);cancelCompanion(stored)}
            if stored.isStream {
                // Keep resumable pieces in place until deletion succeeds.
                dropStream(stored,files:stored.phase == .finished || stored.phase == .cancelled)
            }
            PhotoIndex.preserveBeforeRemoval(stored)
            do {try FileManager.default.removeItem(at:stored.folder)}
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
            catch {continue}
            removed.insert(stored.id)
            #if MAIN_APP
            liveDownloads.removed(stored)
            #endif
            RequestTrace.action("download.remove",trace:stored.traceID,task:stored.id,values:stored.traceFields)
        }
        guard !removed.isEmpty else{return}
        notices.removed(removed,in:self)
        previewSnapshot=nil
        dirtyRecords.subtract(removed)
        deferredFolders.subtract(removed)
        for id in removed {uncheckpointed[id]=nil;inventory.changed(id)}
        let change=store.remove(removed)
        events.send(change,activeCount:store.activeCount)
    }
    var flushed=Set<String>()
    func urlSessionDidFinishEvents(forBackgroundURLSession session:URLSession) {
        guard let name=session.configuration.identifier,sessions[name] === session else{return}
        flushed.insert(name)
        checkTransfers(in:name)
        release(name)
    }
    func release(_ name:String){
        guard flushed.contains(name),!draining.contains(name),!recoveryChecks.contains(name),!pendingValidation.values.contains(name),
              !notices.isDelivering(in:name),
              !rows.contains(where:{$0.session==name && (processing.contains($0.id) || joining.contains($0.id))}) else{return}
        guard let handlers=callbacks.removeValue(forKey:name) else{return}
        flushed.remove(name)
        handlers.forEach{$0()}
    }
    #if MAIN_APP
    func activityPreferenceChanged(_ enabled:Bool) {
        liveDownloads.preferenceChanged(enabled,rows:rows)
    }
    #endif
}
