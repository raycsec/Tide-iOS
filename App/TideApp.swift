import SwiftUI
import UIKit
import ActivityKit
import AppIntents
import Combine
import QuickLook

final class Lifecycle:NSObject,UIApplicationDelegate {
    func application(_ application:UIApplication,handleEventsForBackgroundURLSession identifier:String,completionHandler:@escaping ()->Void) {
        Transfers.shared.reconnect(identifier,completion:completionHandler)
    }
}
@main
struct TideApp:App {
    @UIApplicationDelegateAdaptor(Lifecycle.self) var delegate
    @AppStorage("theme",store:Space.defaults) var theme=0
    var body:some Scene {
        WindowGroup {
            Root().tint(.tide).preferredColorScheme(theme==0 ? nil:theme==1 ? .light:.dark)
        }
    }
}
struct ImportLink:AppIntent {
    static var title:LocalizedStringResource="用拾流打开链接"
    static var openAppWhenRun:Bool=true
    @Parameter(title:"分享内容") var link:String
    @MainActor func perform() async throws -> some IntentResult {
        if let url=Resolver.link(link){Incoming.shared.url=url}
        return .result()
    }
}
@MainActor final class Incoming:ObservableObject {
    static let shared=Incoming()
    @Published var url:URL?
}
struct Root:View {
    @StateObject private var center=Transfers.shared
    @ObservedObject private var incoming=Incoming.shared
    @Environment(\.scenePhase) private var phase
    @AppStorage("autoClip",store:Space.defaults) private var autoClip=true
    @AppStorage("retries",store:Space.defaults) private var retries=2
    @State private var tab=0
    @State private var history=HistoryItem.load()
    @State private var historyTab=0
    @State private var previewFile:URL?
    @State private var deleting:Transfer?
    @State private var value=""
    @State private var hint=""
    @State private var card:Post?
    @State private var link:URL?
    @State private var selected:Post?
    @State private var busy=false
    @State private var settings=false
    @State private var lastChange = -1
    @State private var lookup:Task<Void,Never>?
    @State private var clipTask:Task<Void,Never>?
    @AppStorage("liveImport",store:Space.defaults) private var liveImport=false
    @State private var pending:LiveImport?
    @State private var importError=""
    @FocusState private var focused:Bool
    var body:some View {
        TabView(selection:$tab) {
            Tab("提取",systemImage:"square.and.arrow.down",value:0){home}
            Tab("下载",systemImage:"arrow.down.circle",value:1){QueueView(center:center)}
                .badge(center.rows.filter(\.active).count)
        }
        .sheet(isPresented:$settings){Settings()}
        .quickLookPreview($previewFile)
        .confirmationDialog("删除此下载记录和本地文件？相册内容会保留。",isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting=nil}}),titleVisibility:.visible){
            Button("删除",role:.destructive){if let t=deleting {center.remove(t)}}
        }
        .sheet(item:$selected,onDismiss:{history=HistoryItem.load()}){post in
            NavigationStack {
                Detail(post:post,center:center){ _ in selected=nil;tab=1 }
            }
        }
        .onOpenURL {url in
            route(url)
        }
        .alert("允许自动保存实况？",isPresented:Binding(get:{pending != nil},set:{if !$0 {pending=nil}}),presenting:pending){task in
            Button("允许并保存"){liveImport=true;accept(task)}
            Button("仅本次"){accept(task)}
            Button("取消",role:.cancel){}
        }message:{task in
            Text("这次共 \(task.items.count) 项。允许后，快捷指令或其他应用可通过拾流链接提交小红书实况任务。可在设置中关闭。")
        }
        .alert("无法接收任务",isPresented:Binding(get:{!importError.isEmpty},set:{if !$0 {importError=""}})){}message:{Text(importError)}
        .onReceive(incoming.$url){u in if let u=u{incoming.url=nil;open(u.absoluteString)}}
        .onChange(of:phase,initial:true){_,now in
            if now == .active {center.reload();history=HistoryItem.load();readPasteboard()}
        }
        .onChange(of:tab){_,current in if current==0 {readPasteboard()}}
        .onChange(of:autoClip){_,on in
            lastChange = -1
            if on {readPasteboard()} else {clipTask?.cancel();link=nil;card=nil}
        }
        #if DEBUG && targetEnvironment(simulator)
        .task {
            if ProcessInfo.processInfo.arguments.contains("-TideUITest") {
                await SimulatorProbe.run()
            }
        }
        .task {
            if ProcessInfo.processInfo.arguments.contains("-TideUITest") {
                try? await Task.sleep(nanoseconds:5_000_000_000)
                route(URL(string:"tide://downloads")!)
                try? await Task.sleep(nanoseconds:3_000_000_000)
                route(URL(string:"tide://download?url=https%3A%2F%2Fraw.githubusercontent.com%2Fgithub%2Fexplore%2Fmain%2Ftopics%2Fswift%2Fswift.png")!)
            }
        }
        #endif
    }
    var home:some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:22) {
                    if let u=link {
                        VStack(alignment:.leading,spacing:14){
                            Label("来自剪贴板",systemImage:"doc.on.clipboard").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                            HStack(spacing:14){
                                Thumb(url:card?.cover,site:Site.detect(u)).frame(width:82,height:92).clipShape(.rect(cornerRadius:17))
                                VStack(alignment:.leading,spacing:6){
                                    Text(Site.detect(u).rawValue).font(.caption.bold()).foregroundStyle(Color.tide)
                                    Text(card?.title ?? u.host ?? "链接").font(.headline).lineLimit(2)
                                    Text(card?.summary ?? "轻点查看内容").foregroundStyle(.secondary).font(.caption)
                                }
                                Spacer(minLength:0)
                            }
                            Button{if let post=card {selected=post} else{open(u.absoluteString)}} label:{
                                Label("直接预览",systemImage:"eye").frame(maxWidth:.infinity)
                            }.buttonStyle(.glassProminent).controlSize(.large)
                        }.panel()
                    }
                    VStack(alignment:.leading,spacing:14){
                        HStack {
                            Label("分享链接",systemImage:"link").font(.headline)
                            Spacer()
                            if !value.isEmpty {Button{value="";hint=""} label:{Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)}}
                        }
                        TextField("粘贴链接或整段分享文案",text:$value,axis:.vertical)
                            .focused($focused).lineLimit(3...6).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .padding(15).background(Color(.tertiarySystemFill),in:.rect(cornerRadius:17))
                        if !hint.isEmpty {Text(hint).foregroundStyle(.secondary).font(.footnote)}
                        HStack(spacing:12) {
                            PasteButton(payloadType:String.self){texts in value=texts.first ?? "";hint=""}.labelStyle(.iconOnly).buttonBorderShape(.circle).controlSize(.large).tint(.tide)
                            Button {
                                if busy {lookup?.cancel();busy=false} else {open(value)}
                            } label:{
                                HStack{if busy {ProgressView().tint(.white)};Text(busy ? "取消解析":"解析链接").bold()}.frame(maxWidth:.infinity)
                            }.buttonStyle(.glassProminent).controlSize(.large)
                        }
                    }.panel()
                    historySection
                }.padding(18).padding(.bottom,30)
            }.scrollDismissesKeyboard(.interactively)
            .background(TideBackground()).navigationTitle("拾流")
            .toolbar {ToolbarItem(placement:.topBarTrailing){Button("设置",systemImage:"gearshape"){settings=true}}}
        }
    }
    var downloads:[Transfer] {center.rows.filter{$0.phase == .finished}}
    @ViewBuilder var historySection:some View {
        if !history.isEmpty || !downloads.isEmpty {
            VStack(alignment:.leading,spacing:14){
                HStack{
                    Text("历史记录").font(.title3.bold())
                    Spacer()
                    Picker("类别",selection:$historyTab){
                        Text("解析过").tag(0);Text("下载过").tag(1)
                    }.pickerStyle(.segmented).frame(width:170)
                }
                if historyTab==0 {
                    if history.isEmpty {Text("暂无解析记录").foregroundStyle(.secondary).padding(.vertical)}
                    LazyVStack(spacing:12){
                        ForEach(history){item in
                            historyCard(item,subtitle:"重新预览"){open(item.url.absoluteString)}
                                .contextMenu{
                                    Button("复制链接",systemImage:"link"){UIPasteboard.general.url=item.url}
                                    Button("删除记录",systemImage:"trash",role:.destructive){HistoryItem.remove(item);history=HistoryItem.load()}
                                }
                        }
                    }
                } else {
                    if downloads.isEmpty {Text("暂无已完成的下载").foregroundStyle(.secondary).padding(.vertical)}
                    LazyVStack(spacing:12){
                        ForEach(downloads){t in
                            historyCard(HistoryItem(t),subtitle:"本地预览"){
                                previewFile=t.asset.kind == .live ? t.file("paired.mov"):t.resultURL
                            }.contextMenu{
                                if t.asset.kind == .live {Button("查看实况封面",systemImage:"photo"){previewFile=t.resultURL}}
                                ForEach(t.exportFiles,id:\.self){file in ShareLink(item:file){Label("导出 "+file.lastPathComponent,systemImage:"square.and.arrow.up")}}
                                Button("删除本地文件",systemImage:"trash",role:.destructive){deleting=t}
                            }
                        }
                    }
                }
            }.onAppear{if history.isEmpty {historyTab=1}}
        }
    }
    func historyCard(_ item:HistoryItem,subtitle:String,action:@escaping ()->Void)->some View{
        Button(action:action){
            HStack(spacing:13){
                Color.clear.frame(width:80,height:96)
                    .overlay{Thumb(url:item.thumb,site:item.site)}
                    .clipShape(.rect(cornerRadius:16))
                VStack(alignment:.leading,spacing:6){
                    HStack{Text(item.site.rawValue).foregroundStyle(Color.tide);Spacer();Text(item.date,style:.relative).foregroundStyle(.secondary)}.font(.caption)
                    Text(item.title).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                    Text(item.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Label(subtitle,systemImage:"eye").font(.caption.bold()).foregroundStyle(Color.tide)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.contentShape(.rect).padding(13).background(Color(.secondarySystemGroupedBackground),in:.rect(cornerRadius:23))
        }.buttonStyle(.plain)
    }
    func route(_ url:URL){
        let args=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems ?? []
        if url.host=="downloads" {selected=nil;settings=false;tab=1;return}
        if url.host=="live",let raw=args.first(where:{$0.name=="job"})?.value {
            do {
                let task=try LiveImport.parse(raw)
                selected=nil;settings=false
                if liveImport {accept(task)} else {pending=task}
            } catch {importError=error.localizedDescription}
            return
        }
        if let text=args.first(where:{$0.name=="url" || $0.name=="text"})?.value {open(text)}
    }
    func accept(_ task:LiveImport){
        pending=nil
        Task {
            do {
                let assets=try task.assets()
                _=await Library.prepare()
                let post=Post(source:URL(string:"https://www.xiaohongshu.com/")!,site:.red,title:task.title.isEmpty ? "小红书实况":task.title)
                _=center.enqueue(assets,post:post,album:true,retries:task.retries)
                tab=1
            } catch {importError=error.localizedDescription}
        }
    }
    func open(_ text:String){
        guard let url=Resolver.link(text) else {hint="没有识别到有效链接";return}
        lookup?.cancel();focused=false;busy=true;tab=0;hint="";settings=false
        lookup=Task {
            defer{if !Task.isCancelled {busy=false}}
            do {
                let post=try await Resolver.resolve(url,retries:retries)
                if !Task.isCancelled {selected=post}
            } catch {if !Task.isCancelled {hint=error.localizedDescription}}
        }
    }
    func readPasteboard(){
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-TideUITest"){return}
        #endif
        guard autoClip,tab==0,selected==nil,!settings,!busy,pending==nil else{return}
        let pb=UIPasteboard.general
        guard lastChange != pb.changeCount else{return}
        lastChange=pb.changeCount
        clipTask?.cancel();link=nil;card=nil
        guard pb.hasStrings || pb.hasURLs else{return}
        clipTask=Task {
            guard !Task.isCancelled,let u=Resolver.link(pb.string ?? pb.url?.absoluteString ?? "") else{return}
            let direct=["mp4","mov","m4v","jpg","jpeg","webp","png","heic"].contains(u.pathExtension.lowercased())
            guard Site.detect(u) != .web || direct || u.host?.lowercased()=="t.cn" else{return}
            link=u
            let post=try? await Resolver.resolve(u,retries:0)
            if !Task.isCancelled {card=post}
        }
    }
}
struct QueueView:View {
    @ObservedObject var center:Transfers
    @State private var remove:Transfer?
    var body:some View {
        NavigationStack {
            List {
                if !center.rows.filter(\.active).isEmpty {
                    Section("进行中"){ForEach(center.rows.filter(\.active)){row($0)}}
                }
                if !center.rows.filter({!$0.active}).isEmpty {
                    Section("记录"){ForEach(center.rows.filter{!$0.active}){row($0)}}
                }
            }.scrollContentBackground(.hidden).background(TideBackground()).navigationTitle("下载")
            .overlay{if center.rows.isEmpty {ContentUnavailableView("暂无下载",systemImage:"arrow.down.circle",description:Text("选择图片或视频后，进度会显示在这里。"))}}
            .refreshable{center.reload()}
            .confirmationDialog("删除本地文件和下载记录？相册不受影响。",isPresented:Binding(get:{remove != nil},set:{if !$0 {remove=nil}}),titleVisibility:.visible){
                Button("删除",role:.destructive){if let t=remove{center.remove(t)}}
            }
        }
    }
    func row(_ item:Transfer)->some View {
        HStack(spacing:12) {
            SiteBadge(site:item.site)
            VStack(alignment:.leading,spacing:5){
                Text(item.title).font(.headline).lineLimit(1)
                Text([item.asset.kind == .live ? "实况":item.asset.kind == .video ? "视频":"图片",item.asset.quality,item.phase.rawValue].joined(separator:" · ")).font(.caption).foregroundStyle(.secondary)
                if item.active {
                    ProgressView(value:item.progress)
                    Text("\(Int(item.progress*100))%  "+item.message).monospacedDigit().font(.caption)
                } else {Text(item.message).font(.caption).foregroundStyle(item.phase == .failed ? Color.orange:Color.secondary)}
            }
            Spacer(minLength:0)
            Menu {
                if item.phase == .running {Button("取消下载",role:.destructive){center.cancel(item)}}
                if !item.active {
                    if item.phase != .finished {Button("重试",systemImage:"arrow.clockwise"){center.retry(item)}}
                    if !item.saved && item.phase == .finished {Button("存入相册",systemImage:"photo"){center.retry(item,save:true)}}
                    ForEach(item.exportFiles,id:\.self){u in ShareLink(item:u){Label("导出 "+u.lastPathComponent,systemImage:"square.and.arrow.up")}}
                    Button("删除本地记录",systemImage:"trash",role:.destructive){remove=item}
                }
            } label:{Image(systemName:"ellipsis.circle").font(.title2).frame(width:34,height:42)}.disabled(item.phase == .processing)
        }.padding(.vertical,6)
    }
}
