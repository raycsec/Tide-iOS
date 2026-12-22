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
struct ShareRoot:View {
    let sources:[NSItemProvider]
    let sharedText:[String]
    @State private var batch:LinkBatchSession?
    var done:()->Void
    @ObservedObject var center=Transfers.shared
    @State private var post:Post?
    @State private var input:URL?
    @State private var status=""
    @State private var localIDs:[UUID]=[]
    @State private var loading=false
    @State private var submission:ShareSubmission?
    @State private var sending=false
    @AppStorage("theme",store:Space.defaults) private var theme=0

    var body:some View {
        NavigationStack {
            if let request=submission {
                ProgressView("正在交接下载…")
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(TideBackground()).interactiveDismissDisabled()
                    .task(id:request.items.first?.id){await send(request)}
            } else if !localIDs.isEmpty {
                let wanted=Set(localIDs)
                let records=Dictionary(uniqueKeysWithValues:center.rows.filter{wanted.contains($0.id)}.map{($0.id,$0)})
                SharePanel(items:localIDs.compactMap{records[$0]},center:center,close:done)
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
        .environment(\.shareSubmission,{request in
            submission=request
            return request.items.map(\.id)
        })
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
        if Space.shared==nil {
            // No shared container means this process cannot create a background
            // URLSession. The app can accept the same selection from a local alert.
            do {
                try await ShareDelivery(title:request.title,plans:request.items).notify()
                RequestTrace.action("share.handoff.notification",values:["count":String(request.items.count)])
                done()
                return
            } catch {
                guard !Task.isCancelled else{return}
                RequestTrace.action("share.handoff.local",values:["count":String(request.items.count)])
            }
        }
        let ids=center.enqueuePrepared(request.items,title:request.title,coverPost:request.cover)
        localIDs=ids
        guard Space.shared != nil else{submission=nil;return}
        // Manifest reads and local assembly are not background URLSession
        // tasks. Wait only for registration / work already claimed here.
        let wanted=Set(ids)
        let start=ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled {
            let channel=center.session(Space.shareID)
            let registered=await channel.allTasks
            let current=center.rows.filter{wanted.contains($0.id)}
            if !current.contains(where:\.active) {
                if current.allSatisfy({$0.phase == .finished && (!$0.album || $0.saved)}) {done()}
                else {submission=nil}
                return
            }
            let local=current.contains { t in
                center.streamLoaders[t.id] != nil || center.processing.contains(t.id) ||
                center.joining.contains(t.id) || center.pendingValidation[t.generation] != nil
            }
            if !local && registered.contains(where:{task in
                current.contains(where:{task.taskDescription?.hasPrefix($0.generation.uuidString)==true})
            }) {
                RequestTrace.action("share.handoff.background",values:["count":String(ids.count)])
                if Space.defaults.object(forKey:"activity") as? Bool != false {
                    try? await ShareDelivery(title:"",plans:[]).notify()
                }
                done()
                return
            }
            if ProcessInfo.processInfo.systemUptime-start>12 {submission=nil;return}
            try? await Task.sleep(for:.milliseconds(110))
        }
    }
    func load() async {
        guard !loading,localIDs.isEmpty,post==nil,batch==nil else{return}
        loading=true
        defer{loading=false}
        var parts=[String]()
        for provider in sources {
            for type in [UTType.plainText,UTType.url,UTType.text] where provider.hasItemConformingToTypeIdentifier(type.identifier){
                let value=try? await provider.loadItem(forTypeIdentifier:type.identifier,options:nil)
                guard !Task.isCancelled else{return}
                let s=(value as? URL)?.absoluteString ?? (value as? String) ?? ((value as? Data).flatMap{String(data:$0,encoding:.utf8)} ?? "")
                if ShareLinks(s).first != nil {parts.append(s);break}
            }
        }
        // Hosts can provide text separately, or repeat it on the item and its attachment.
        parts.append(contentsOf:sharedText.filter{!parts.contains($0)})
        let links=await ShareLinks.scan(parts)
        guard !Task.isCancelled else{return}
        if links.multiple {batch=LinkBatchSession(links,origin:"share");return}
        guard let url=links.first else{status=tr("分享内容里没有可识别的链接。");return}
        input=url
        do {post=try await Resolver.resolve(url,retries:Space.defaults.object(forKey:"retries") as? Int ?? 2,preview:true,origin:"share")}
        catch {status=error.localizedDescription}
    }
}
