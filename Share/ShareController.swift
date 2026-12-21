import SwiftUI
import UniformTypeIdentifiers
import UIKit

final class ShareController:UIViewController {
    override func viewDidLoad(){
        super.viewDidLoad()
        let sources=(extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap{$0.attachments ?? []}
        let host=UIHostingController(rootView:ShareRoot(sources:sources){[weak self] in
            self?.extensionContext?.completeRequest(returningItems:nil)
        })
        addChild(host);host.view.frame=view.bounds;host.view.autoresizingMask=[.flexibleWidth,.flexibleHeight]
        view.addSubview(host.view);host.didMove(toParent:self)
    }
}
struct ShareRoot:View {
    let sources:[NSItemProvider]
    var done:()->Void
    @ObservedObject var center=Transfers.shared
    @State private var liveShare:Resource?
    @State private var post:Post?
    @State private var input:URL?
    @State private var status=""
    @State private var localIDs:[UUID]=[]
    @State private var loading=false
    var body:some View {
        NavigationStack {
            if let p=post {
                Detail(post:p,center:center,input:input,shareClose:done){ids in
                    if Space.shared != nil {done()}
                    else {localIDs=ids;post=nil}
                }
            } else {
                Group {
                    if !localIDs.isEmpty {
                        let ids=Set(localIDs)
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:20){
                                Text("当前签名未配置 App 群组，请保持窗口打开。").font(.footnote)
                                ForEach(center.rows.filter{ids.contains($0.id)}){item in
                                    VStack(alignment:.leading,spacing:8){
                                        Text(item.message.isEmpty ? tr(item.phase.rawValue):item.message)
                                        ProgressView(value:item.progress)
                                        if item.phase == .finished && item.asset.kind == .live {
                                            Button("分享实况照片",systemImage:"square.and.arrow.up"){liveShare=item.localPreview}
                                        } else if !item.active && !item.canResume {
                                            ForEach(item.exportFiles,id:\.self){u in
                                                ShareLink(item:u){
                                                    Text("导出 "+u.lastPathComponent).frame(minHeight:44).contentShape(.rect)
                                                }
                                            }
                                        }
                                    }
                                }
                            }.frame(maxWidth:680,alignment:.leading).padding()
                                .frame(maxWidth:.infinity)
                        }
                    } else if loading {ProgressView("正在读取分享内容…")}
                    else {VStack(spacing:22){Text(status);Button("重试"){Task{await load()}}.buttonStyle(.glassProminent)}.padding()}
                }.navigationTitle("拾流").navigationBarTitleDisplayMode(.inline)
                    .toolbar{ToolbarItem(placement:.topBarTrailing){Button("关闭",systemImage:"xmark",action:done)}}
            }
        }.tint(.tide).liveShare($liveShare).task{await load()}
    }
    func load() async {
        guard localIDs.isEmpty else{return}
        loading=true
        defer{loading=false}
        for provider in sources {
            for type in [UTType.url,UTType.plainText,UTType.text] where provider.hasItemConformingToTypeIdentifier(type.identifier){
                let value=try? await provider.loadItem(forTypeIdentifier:type.identifier,options:nil)
                let s=(value as? URL)?.absoluteString ?? (value as? String) ?? ((value as? Data).flatMap{String(data:$0,encoding:.utf8)} ?? "")
                if let url=Resolver.link(s){
                    input=url
                    do {post=try await Resolver.resolve(url,retries:Space.defaults.object(forKey:"retries") as? Int ?? 2,preview:true,origin:"share")}
                    catch {status=error.localizedDescription}
                    return
                }
            }
        }
        status=tr("分享内容里没有可识别的链接。")
    }
}
