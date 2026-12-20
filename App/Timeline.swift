import SwiftUI
import QuickLook

struct Timeline:View {
    @Binding var records:[HistoryItem]
    let finished:[UUID]
    let center:Transfers
    let onSubmit:()->Void
    @State private var groups:[HistoryEntry]=[]
    @State private var search=""
    var visible:[HistoryEntry] {
        if search.isEmpty {return groups}
        return groups.filter{$0.record.title.localizedCaseInsensitiveContains(search) || $0.record.site.label.localizedCaseInsensitiveContains(search)}
    }
    func refresh(){groups=HistoryEntry.joined(records:records,transfers:center.rows)}
    var body:some View {
        NavigationStack {
            List {
                ForEach(visible){entry in
                    Section {
                    NavigationLink {
                        HistoryDetail(entry:entry,center:center,onSubmit:onSubmit)
                    } label:{ HistoryRow(entry:entry) }
                    .swipeActions(edge:.trailing,allowsFullSwipe:true) {
                        Button("删除记录",systemImage:"trash",role:.destructive){
                            HistoryItem.remove(entry.record)
                            records=HistoryItem.load();refresh()
                        }
                    }
                    .contextMenu{
                        if !entry.record.url.isFileURL {
                            Button("复制链接",systemImage:"link"){UIPasteboard.general.string=entry.record.url.absoluteString}
                        }
                        Button("删除记录",systemImage:"trash",role:.destructive){
                            HistoryItem.remove(entry.record);records=HistoryItem.load();refresh()
                        }
                    }
                    }
                }
            }.listStyle(.insetGrouped).listSectionSpacing(12).navigationTitle("历史")
            .searchable(text:$search,prompt:"搜索标题或平台")
            .overlay{
                if groups.isEmpty {ContentUnavailableView("暂无记录",systemImage:"clock")}
                else if visible.isEmpty {ContentUnavailableView.search(text:search)}
            }
            .refreshable{records=HistoryItem.load();refresh()}
            .onAppear{refresh()}
            .onChange(of:finished){_,_ in refresh()}
            .onChange(of:records.map(\.date)){_,_ in refresh()}
            #if DEBUG && targetEnvironment(simulator)
            .sheet(isPresented:.constant(ProcessInfo.processInfo.arguments.contains("-DetailProbe"))){
                if let entry=groups.first(where:{$0.files.count>1}) {
                    NavigationStack {HistoryDetail(entry:entry,center:center,onSubmit:{})}
                }
            }
            #endif
        }
    }
}
private struct HistoryRow:View {
    let entry:HistoryEntry
    @State private var first:Resource?
    var body:some View {
        HStack(spacing:13) {
            ZStack {
                if let t=entry.files.first {
                    TransferPreview(item:t)
                    if t.asset.kind == .live {LiveLayer(item:t.localPreview,site:t.site)}
                } else if let item=first {PhotoTile(item:item,site:entry.record.site)}
                else {Thumb(url:entry.record.thumb,site:entry.record.site)}
            }
            .frame(width:76,height:88).clipShape(.rect(cornerRadius:12))
            .task(id:entry.id){
                if entry.files.isEmpty {first=await entry.record.snapshot()?.images.first}
            }
            VStack(alignment:.leading,spacing:5) {
                HStack{
                    Text(entry.record.site.label).foregroundStyle(.secondary)
                    Spacer(minLength:3)
                    Text(entry.date,style:.date).foregroundStyle(.secondary)
                }.font(.caption)
                Text(entry.record.title).font(.headline).lineLimit(2)
                if !entry.files.isEmpty {
                    Label("已下载",systemImage:"checkmark.circle.fill").foregroundStyle(.green).font(.subheadline)
                }else{Text(entry.record.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)}
            }
        }.padding(.vertical,6)
    }
}
struct HistoryDetail:View {
    let entry:HistoryEntry
    let center:Transfers
    let onSubmit:()->Void
    @State private var stored:Post?
    @State private var full:Post?
    @State private var pending=false
    @State private var error=""
    @State private var viewer=false
    @State private var index=0
    @State private var movie:Resource?
    @State private var others=Set<UUID>()
    @State private var shown=false
    @Environment(\.dismiss) private var dismiss
    private var record:HistoryItem {entry.record}
    private var photos:[Resource]{entry.files.filter{$0.asset.kind != .video}.map(\.localPreview)}
    var body:some View {
        List {
            Section {
                VStack(alignment:.leading,spacing:8){
                    HStack{Text(record.site.label);Spacer();Text(entry.date,style:.date)}.font(.subheadline).foregroundStyle(.secondary)
                    Text(record.title).font(.title2.bold()).textSelection(.enabled)
                    if !record.url.isFileURL {
                        HStack {CopyLinkButton(url:record.url);Spacer();ShareLink(item:record.url)}
                    }
                }.padding(.vertical,5)
            }
            if !entry.files.isEmpty {
                Section {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:126,maximum:270),spacing:12)],spacing:16){
                        ForEach(entry.files){item in
                            VStack(alignment:.leading,spacing:6) {
                                Color.clear.aspectRatio(item.asset.kind == .video ? 1.35:0.94,contentMode:.fit)
                                    .overlay{
                                        TransferPreview(item:item)
                                        if item.asset.kind == .live {
                                            LiveLayer(item:item.localPreview,site:item.site)
                                        } else if item.asset.kind == .video {
                                            Image(systemName:"play.circle.fill").symbolRenderingMode(.palette)
                                                .foregroundStyle(.white,.black.opacity(0.45)).font(.largeTitle)
                                        }
                                    }.clipShape(.rect(cornerRadius:14)).contentShape(.rect)
                                    .onTapGesture{play(item)}
                                    .accessibilityAddTraits(.isButton).accessibilityLabel("预览").accessibilityAction{play(item)}
                                HStack {
                                    Text(item.asset.quality).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                                    Spacer(minLength:2)
                                    Menu {
                                        Button("预览",systemImage:"eye"){play(item)}
                                        ForEach(item.exportFiles,id:\.self){file in
                                            ShareLink(item:file){Label(tr("导出 ")+file.lastPathComponent,systemImage:"square.and.arrow.up")}
                                        }
                                    }label:{Image(systemName:"ellipsis.circle").frame(width:34,height:36)}.buttonStyle(.borderless)
                                }
                            }
                        }
                    }.padding(.vertical,8)
                }header:{Label("已下载",systemImage:"checkmark.circle.fill")}
            }
            Section("解析结果"){
                if let stored=stored {
                    Text(stored.summary).font(.subheadline).foregroundStyle(.secondary)
                    if !stored.images.isEmpty {
                        ScrollView(.horizontal,showsIndicators:false){
                            LazyHStack(spacing:9){
                                ForEach(stored.images){image in
                                    PhotoTile(item:sourceForPreview(image),site:stored.site).frame(width:86,height:105)
                                        .clipShape(.rect(cornerRadius:12)).onTapGesture{full=stored}
                                }
                            }
                        }
                    }
                    if !stored.text.isEmpty {
                        Text(stored.text).lineLimit(shown ? nil:5).textSelection(.enabled)
                        HStack{
                            if stored.text.count>96 {Button(shown ? tr("收起"):tr("展开全文")){shown.toggle()}}
                            Spacer();Button("复制文案",systemImage:"doc.on.doc"){UIPasteboard.general.string=stored.caption}
                        }.buttonStyle(.borderless)
                    }
                    Button("查看解析内容",systemImage:"rectangle.stack"){full=stored}
                } else if !record.summary.isEmpty {Text(record.summary).foregroundStyle(.secondary)}
                if !record.url.isFileURL && record.url.path.count>1 {
                    Button {resolve()}label:{
                        if pending {ProgressView()}else{Label("重新解析",systemImage:"arrow.clockwise")}
                    }.disabled(pending)
                }
                if !error.isEmpty {Text(error).font(.footnote).foregroundStyle(.secondary)}
            }
        }.navigationTitle("作品详情").navigationBarTitleDisplayMode(.inline)
        .task(id:record.id){stored=await record.snapshot()}
        .sheet(item:$full){post in
            NavigationStack{Detail(post:post,center:center){_ in full=nil;dismiss();onSubmit()}}
        }
        .fullScreenCover(isPresented:$viewer){PhotoViewer(items:photos,site:record.site,index:$index,picked:$others,readOnly:true)}
        .sheet(item:$movie){resource in MoviePreview(resource:resource,site:record.site)}
    }
    func sourceForPreview(_ image:Resource)->Resource {
        if let item=entry.files.first(where:{$0.asset.urls.first==image.urls.first && $0.asset.kind != .video}){return item.localPreview}
        return image
    }
    func play(_ item:Transfer) {
        if item.asset.kind == .video {movie=item.localPreview;return}
        index=photos.firstIndex{$0.id==item.asset.id} ?? 0
        viewer=true
    }
    func resolve(){
        pending=true;error=""
        Task{
            defer{pending=false}
            do{
                let post=try await Resolver.resolve(record.url,retries:Space.defaults.object(forKey:"retries") as? Int ?? 2)
                stored=post;full=post
            }catch let problem{error=problem.localizedDescription}
        }
    }
}
