import Observation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

final class ShareController:UIViewController {
    override func viewDidLoad(){
        super.viewDidLoad()
        ShareAccess.recordVisit()
        let items=extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let sources=items.flatMap{$0.attachments ?? []}
        let text=items.compactMap{$0.attributedContentText?.string}
        let host=UIHostingController(rootView:ShareRoot(sources:sources,sharedText:text){[weak self] in
            self?.extensionContext?.completeRequest(returningItems:nil)
        })
        addChild(host);host.view.frame=view.bounds;host.view.autoresizingMask=[.flexibleWidth,.flexibleHeight]
        view.addSubview(host.view);host.didMove(toParent:self)
    }
}
/// Keep the same action in the environment across progress, theme and status updates.
@MainActor @Observable private final class ShareSubmissionTarget {
    var request: ShareSubmission?
    @ObservationIgnored private(set) lazy var submit: ShareSubmission.Handler = { [weak self] value in
        guard let self, self.request == nil else { return [] }
        self.request = value
        return value.items.map(\.id)
    }
}

struct ShareRoot:View {
    let sources:[NSItemProvider]
    let sharedText:[String]
    @State private var batch:LinkBatchSession?
    var done:()->Void
    private let center=Transfers.shared
    @State private var post:Post?
    @State private var input:URL?
    @State private var status=""
    @State private var localIDs:[UUID]=[]
    @State private var loading=false
    @State private var submission = ShareSubmissionTarget()
    @State private var sending=false
    @AppStorage("theme",store:Space.defaults) private var theme=0

    var body:some View {
        NavigationStack {
            if let request=submission.request {
                ProgressView("正在交接下载…")
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(TideBackground()).interactiveDismissDisabled()
                    .task(id:request.items.first?.id){await send(request)}
            } else if !localIDs.isEmpty {
                LocalSharePanel(ids:localIDs,center:center,close:done).id(localIDs)
            } else if let batch {
                BatchReview(session:batch,center:center,close:done,onSubmit:submitted)
            } else if let p=post {
                Detail(post:p,center:center,input:input,shareClose:done,onSubmit:submitted)
            } else {
                Group {
                    if loading || status.isEmpty {ProgressView("正在读取分享内容…")}
                    else {
                        ContentUnavailableView {
                            Label("无法解析此链接。",systemImage:"link.badge.plus")
                        } description:{Text(status)}
                        actions:{
                            Button("重试",systemImage:"arrow.clockwise"){Task{await load()}}
                                .buttonStyle(.glass).controlSize(.large)
                        }
                    }
                }
                .frame(maxWidth:.infinity,maxHeight:.infinity).background(TideBackground())
                .navigationTitle("拾流").navigationBarTitleDisplayMode(.inline)
                .toolbar{ToolbarItem(placement:.topBarTrailing){Button("关闭",systemImage:"xmark",action:done)}}
            }
        }
        .environment(\.shareSubmission, submission.submit)
        .preferredColorScheme(theme==0 ? nil:theme==1 ? .light:.dark)
        .tint(.tide)
        .task{await load()}
    }

    private func submitted(_ ids:[UUID]) {
        post=nil
        batch=nil
    }

    private func send(_ request:ShareSubmission)async {
        guard !sending else{return}
        sending=true
        defer{sending=false}
        guard localIDs.isEmpty else{submission.request=nil;return}
        let ids=center.enqueuePrepared(request.items,title:request.title,coverPost:request.cover)
        localIDs=ids
        // No App Group means the extension must keep ownership. Do not send a
        // start alert, or copy private media URLs into a notification payload.
        guard Space.shared != nil else{
            RequestTrace.action("share.handoff.local",values:["count":String(ids.count)])
            submission.request=nil
            return
        }
        // Manifest reads and local assembly are not background URLSession
        // tasks. Wait only for registration / work already claimed here.
        let wanted=Set(ids)
        let start=ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled {
            let channel=center.session(Space.shareID)
            let registered=await channel.allTasks
            guard !Task.isCancelled else{return}
            let current=center.transfers(matching:wanted)
            guard let first=current.first,current.count==wanted.count else{submission.request=nil;return}
            if !current.contains(where:\.active) {
                await center.notices.waitForResult(of:first)
                guard !Task.isCancelled else{return}
                if center.canHandoff(wanted) && current.allSatisfy({$0.phase == .finished && (!$0.album || $0.saved)}) {done()}
                else {submission.request=nil}
                return
            }
            let local=current.contains { t in
                center.streamLoaders[t.id] != nil || center.processing.contains(t.id) ||
                center.joining.contains(t.id) || center.pendingValidation[t.generation] != nil
            }
            // One fast registration cannot prove the rest of a batch is safe
            // to leave. Check every active generation in a single inventory.
            let held=Set(registered.lazy.filter{$0.state == .running}.compactMap{
                TransferRecovery.tag(for:$0,among:current).map{String($0.prefix(36))}
            })
            // Deferred records have no system tasks yet. At least one owned,
            // registered transfer must be able to wake the app to drain them.
            let hasWake=current.contains{$0.active && !$0.pendingAdmission && held.contains($0.generation.uuidString)}
            if !local && hasWake && center.canHandoff(wanted) &&
                current.allSatisfy({!$0.active || $0.pendingAdmission || held.contains($0.generation.uuidString)}) {
                RequestTrace.action("share.handoff.background",values:["count":String(ids.count)])
                done()
                return
            }
            if ProcessInfo.processInfo.systemUptime-start>12 {submission.request=nil;return}
            try? await Task.sleep(for:.milliseconds(110))
        }
    }
    private static func read(_ provider: NSItemProvider, as type: UTType) async -> String? {
        let text: String? = await withCheckedContinuation { reply in
            if type == .url {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    reply.resume(returning: url?.absoluteString)
                }
            } else {
                _ = provider.loadObject(ofClass: String.self) { value, _ in
                    reply.resume(returning: value)
                }
            }
        }
        if let text { return text }
        // Some hosts register only a raw UTF-8 representation for the advertised UTI.
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { reply in
            _ = provider.loadDataRepresentation(for: type) { data, _ in
                reply.resume(returning: data.flatMap { String(data: $0, encoding: .utf8) })
            }
        }
    }

    func load() async {
        guard !loading,localIDs.isEmpty,post==nil,batch==nil else{return}
        loading=true
        defer{loading=false}
        var parts=[String]()
        for provider in sources {
            guard !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { continue }
            let types = [UTType.plainText, .url, .text].filter { provider.hasItemConformingToTypeIdentifier($0.identifier) }
            for type in types {
                guard !Task.isCancelled else { return }
                guard let value = await Self.read(provider, as: type),
                      value.drop(while: \.isWhitespace).prefix(5).lowercased() != "file:" else { continue }
                // Only scan ahead when a different representation might be needed.
                if type != types.last, await ShareLinks.scan([value]).first == nil { continue }
                parts.append(value)
                break
            }
        }
        // Hosts can provide text separately, or repeat it on the item and its attachment.
        parts.append(contentsOf:sharedText.filter{!parts.contains($0)})
        let links=await ShareLinks.scan(parts)
        guard !Task.isCancelled else{return}
        if links.multiple {
            await center.prepare()
            guard !Task.isCancelled else{return}
            guard center.inventoryCurrent else{status=tr("暂时无法读取下载记录，请重试。");return}
            batch=LinkBatchSession(links,origin:"share")
            return
        }
        guard let url=links.first else{status=tr("分享内容里没有可识别的链接。");return}
        input=url
        do {
            async let ready:Void = center.prepare()
            let resolved=try await Resolver.resolve(url,retries:Space.defaults.object(forKey:"retries") as? Int ?? 2,preview:true,origin:"share")
            await ready
            guard !Task.isCancelled else{return}
            guard center.inventoryCurrent else{status=tr("暂时无法读取下载记录，请重试。");return}
            post=resolved
        }
        catch {status=error.localizedDescription}
    }
}

private struct LocalSharePanel: View {
    let center: Transfers
    let close: () -> Void
    @StateObject private var batch: ShareTransferBatch

    init(ids: [UUID], center: Transfers, close: @escaping () -> Void) {
        self.center = center
        self.close = close
        _batch = StateObject(wrappedValue: ShareTransferBatch(ids: ids, center: center))
    }

    var body: some View {
        SharePanel(items: batch.items, center: center, close: close)
    }
}
