import SwiftUI
import Photos
import AVKit
import ImageIO

struct Detail:View {
    let post:Post
    let center:Transfers
    var shareClose:(()->Void)?=nil
    var history:HistoryEntry?=nil
    var historyPending=false
    var historyError=""
    var onSubmit:([UUID])->Void
    @Environment(\.dismiss) var dismiss
    @AppStorage("album",store:Space.defaults) var album=true
    @AppStorage("retries",store:Space.defaults) var retries=2
    @State private var tracks=false
    @State var picked=Set<UUID>()
    @State var movie=false
    @State var withText=false
    @State var videoIndex=0
    @State var audioIndex=0
    @State var position=0
    @State var viewer=false
    @State var playing:Resource?
    @State var notice=""
    @State var saving=false
    @State var ready=false
    @State var actual:[UUID:CGSize]=[:]
    func adjusted(_ source:Resource)->Resource {
        var item=source
        if let s=actual[item.id] {item.w=Int(s.width);item.h=Int(s.height)}
        return item
    }
    func measure(_ item:Resource) async {
        guard actual[item.id]==nil,let url=item.urls.first,!url.isFileURL,(!item.key.isEmpty || item.w==0) else{return}
        var request=Resolver.request(url,site:post.site)
        request.setValue("bytes=0-32767",forHTTPHeaderField:"Range")
        do {
            let (bytes,response)=try await URLSession.shared.bytes(for:request)
            guard let http=response as? HTTPURLResponse,(200...299).contains(http.statusCode) else{return}
            var data=Data()
            for try await byte in bytes {data.append(byte);if data.count>=32768 {break}}
            let reader=CGImageSourceCreateIncremental(nil)
            CGImageSourceUpdateData(reader,data as CFData,false)
            if let info=CGImageSourceCopyPropertiesAtIndex(reader,0,nil) as? [CFString:Any],
               let w=info[kCGImagePropertyPixelWidth] as? Int,let h=info[kCGImagePropertyPixelHeight] as? Int,w>0,h>0 {
                actual[item.id]=CGSize(width:w,height:h)
            }
        } catch {}
    }
    var current:Resource? {post.videos.indices.contains(videoIndex) ? post.videos[videoIndex]:nil}
    var selected:[Resource] {
        var list=post.images.filter{picked.contains($0.id)}.map{v -> Resource in
            var item=adjusted(v)
            if !v.motion.isEmpty {item.kind = .live}
            return item
        }
        if movie,var video=current {
            if video.sounds.indices.contains(audioIndex){video.audio=video.sounds[audioIndex].urls}
            list.append(video)
        }
        return list
    }
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:20){
                VStack(alignment:.leading,spacing:10){
                    HStack{AuthorAvatar(post:post);Text(post.author.isEmpty ? post.site.label:post.author).font(.subheadline.bold());Spacer();Text(post.summary).font(.caption).foregroundStyle(.secondary)}
                    Text(post.title).font(.title2.bold()).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }
                #if MAIN_APP
                if let entry=history {
                    if !entry.files.isEmpty {LocalShelf(entry:entry,keys:post.historyKeys)}
                    Divider()
                    HStack {
                        Text("解析结果").font(.headline)
                        Spacer()
                        if historyPending {ProgressView()}
                        if !entry.record.url.isFileURL {CopyLinkButton(url:entry.record.url)}
                    }
                    if !historyError.isEmpty {Text(historyError).font(.footnote).foregroundStyle(.secondary)}
                }
                #endif
                if let warning=post.warning {
                    Label(warning,systemImage:"info.circle").font(.footnote).foregroundStyle(.secondary)
                    if post.site == .youtube,let u=URL(string:"https://studio.youtube.com/") {
                        Link("YouTube Studio",destination:u)
                    }
                }
                if let v=current {videoSection(v)}
                if !post.images.isEmpty {imagesSection}
                if !post.caption.isEmpty && !(post.warning != nil && post.text.isEmpty) {caption}
            }.frame(maxWidth:980).padding(18).frame(maxWidth:.infinity)
        }.background(TideBackground())
        .navigationTitle(tr(history == nil ? "预览":"作品详情")).navigationBarTitleDisplayMode(.inline)
        .toolbar{
            if history==nil {ToolbarItem(placement:.topBarLeading){ShareLink(item:post.source)}}
            if history != nil {
                ToolbarItem(placement:.topBarTrailing){ShareLink(item:post.source)}
            }else{
                ToolbarItem(placement:.topBarTrailing){Button("关闭",systemImage:"xmark"){if let close=shareClose {close()} else {dismiss()}}}
            }
        }
        .safeAreaInset(edge:.bottom){if post.warning==nil || !post.images.isEmpty || !post.videos.isEmpty {dock}}
        .onAppear{
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-GalleryProbe") {viewer=true}
            if ProcessInfo.processInfo.arguments.contains("-FormatsProbe") {tracks=true}
            #endif
            guard !ready else{return};ready=true
            if history==nil {HistoryItem.record(post)}
            withText=Space.defaults.bool(forKey:"copy") && !post.caption.isEmpty
            let maxEdge=Space.defaults.integer(forKey:"video")
            if maxEdge>0 {videoIndex=post.videos.firstIndex(where:{min($0.w,$0.h)<=maxEdge}) ?? max(0,post.videos.count-1)}
        }
        .fullScreenCover(isPresented:$viewer) {
            PhotoViewer(items:post.images.map{adjusted($0)},site:post.site,index:$position,picked:$picked)
        }
        .sheet(isPresented:$tracks){trackSheet}
        .sheet(item:$playing){resource in MoviePreview(resource:resource,site:post.site)}
    }
    var imagesSection:some View {
        VStack(alignment:.leading,spacing:12){
            HStack{
                Text("图片").font(.headline)
                Text("\(picked.count) / \(post.images.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if post.images.count==1,let pic=post.images.first,
                   let u=adjusted(pic).urls.first {CopyLinkButton(url:u)}
                Button(picked.count==post.images.count ? tr("取消全选"):tr("全选")){picked=picked.count==post.images.count ? []:Set(post.images.map(\.id))}
            }
            LazyVGrid(columns:post.images.count==1 ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum:142,maximum:320),spacing:12)],spacing:12){
                ForEach(Array(post.images.enumerated()),id:\.element.id){i,pic in
                    VStack(alignment:.leading,spacing:6){
                    Color.clear.aspectRatio(post.images.count==1 ? 1.22:0.85,contentMode:.fit)
                        .overlay{PhotoTile(item:pic,site:post.site)}
                        .overlay(alignment:.bottomLeading){
                            HStack(spacing:3){
                                if !pic.motion.isEmpty {Image(systemName:"livephoto");Text(pic.motionMillis>0 ? String(format:"%.1fs",Double(pic.motionMillis)/1000):tr("实况"))}
                                Spacer(minLength:1)
                                Text(adjusted(pic).resolution)
                            }.font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.white).padding(10).frame(maxWidth:.infinity,alignment:.leading).background(LinearGradient(colors:[.clear,.black.opacity(0.68)],startPoint:.top,endPoint:.bottom)).allowsHitTesting(false)
                        }
                        .clipShape(.rect(cornerRadius:17)).contentShape(.rect).onTapGesture{position=i;viewer=true}
                        .overlay(alignment:.topTrailing){Button{toggle(pic)}label:{mark(picked.contains(pic.id))}.accessibilityLabel("选择图片 \(i+1)")}
                        .task{await measure(pic)}
                    HStack(spacing:5){
                        FileSizeText(sources:adjusted(pic).fileComponents,site:post.site)
                        Spacer()
                        if post.images.count>1,let link=adjusted(pic).urls.first {
                            CopyLinkButton(url:link)
                        }
                    }.font(.caption).foregroundStyle(.secondary).padding(.leading,3)
                    }
                }
            }
        }
    }
    func mark(_ on:Bool)->some View {
        Image(systemName:on ? "checkmark.circle.fill":"circle").font(.system(size:27,weight:.medium)).symbolRenderingMode(.palette).foregroundStyle(.white,on ? Color.tide:Color.clear).background(.black.opacity(0.25),in:.circle).frame(width:46,height:46)
    }
    func toggle(_ item:Resource) {if picked.contains(item.id){picked.remove(item.id)}else{picked.insert(item.id)}}
    func videoSection(_ v:Resource)->some View {
        VStack(alignment:.leading,spacing:12) {
            HStack{Text("视频").font(.headline);Spacer();if let u=v.urls.first {CopyLinkButton(url:u)};Button(movie ? tr("取消选择"):tr("选择视频")){movie.toggle()}}
            Color.clear.aspectRatio(1.65,contentMode:.fit)
                .overlay{Thumb(url:v.preview,site:post.site)}
                .clipShape(.rect(cornerRadius:21))
                .overlay{
                    Button("播放",systemImage:"play.fill"){
                        let requested=withAudio(v)
                        let key=Transfer(title:post.title,site:post.site,asset:requested,album:false,retries:0,source:post.source).contentIdentity
                        let local=center.rows.first{$0.phase == .finished && $0.contentIdentity==key && FileManager.default.fileExists(atPath:$0.resultURL.path)}
                        playing=local?.localPreview ?? requested
                    }.labelStyle(.iconOnly).controlSize(.large).buttonStyle(.glass)
                }
                .overlay(alignment:.topTrailing){Button{movie.toggle()}label:{mark(movie)}}
            Button {tracks=true} label:{
                HStack(spacing:12) {
                    Image(systemName:"slider.horizontal.3")
                    VStack(alignment:.leading,spacing:5){
                        Text(v.quality).font(.subheadline.bold()).foregroundStyle(.primary)
                        HStack{
                            if v.sounds.indices.contains(audioIndex){Text(v.sounds[audioIndex].title)}
                            FileSizeText(sources:withAudio(v).fileComponents,site:post.site)
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName:"chevron.right").font(.caption)
                }.multilineTextAlignment(.leading).padding(15).background(Color.surface,in:.rect(cornerRadius:17))
            }.buttonStyle(.plain)

        }
    }
    var caption:some View {
        VStack(alignment:.leading,spacing:12){
            HStack{Text("文案").font(.headline);Spacer();Menu{
                Button("标题和正文"){copy(post.caption)}
                Button("仅标题"){copy(post.title)}
                if !post.text.isEmpty {Button("仅正文"){copy(post.text)}}
            }label:{Label("复制",systemImage:"doc.on.doc")}}
            if !post.text.isEmpty {Text(post.text).font(.subheadline).lineSpacing(4).textSelection(.enabled)}
            Toggle("下载时复制文案",isOn:$withText).font(.subheadline)
        }.frame(maxWidth:.infinity,alignment:.leading).panel()
    }
    func copy(_ s:String){UIPasteboard.general.string=s;notice=tr("文案已复制")}
    var selectionCount:Int {picked.count+(movie ? 1:0)}
    var dock:some View {
        VStack(spacing:8){
            if !notice.isEmpty {Text(notice).font(.footnote).foregroundStyle(.secondary).lineLimit(3)}
            HStack {
                Button("全部下载"){
                    picked=Set(post.images.map(\.id));movie=current != nil;submit()
                }.frame(maxWidth:.infinity).buttonStyle(.glass).disabled(post.images.isEmpty && current==nil)
                Button {submit()} label:{
                    HStack{if saving{ProgressView()}else{Image(systemName:selectionCount==0 && withText ? "doc.on.doc":"arrow.down.to.line")}
                        Text(selectionCount==0 ? (withText ? tr("复制文案"):tr("请选择内容")):fmt("下载 %ld 项",selectionCount)).bold()}
                        .foregroundStyle(Color.onAction).frame(maxWidth:.infinity)
                }.buttonStyle(.glassProminent).tint(.action).disabled(selectionCount==0 && !withText)
            }.controlSize(.large).disabled(saving)
        }.padding(.vertical,12).padding(.horizontal,18).frame(maxWidth:760).frame(maxWidth:.infinity).background(.ultraThinMaterial)
    }
    func submit(){
        let assets=selected
        if withText {copy(post.caption)}
        guard !assets.isEmpty,!saving else{return}
        saving=true
        Task {
            if album {_ = await Library.prepare()}
            let ids=center.enqueue(assets,post:post,album:album,retries:retries)
            onSubmit(ids)
        }
    }
    func withAudio(_ v:Resource)->Resource {
        var copy=v
        if copy.sounds.indices.contains(audioIndex){copy.audio=copy.sounds[audioIndex].urls}
        return copy
    }
    var trackSheet:some View {
        NavigationStack {
            List {
                Section("画质与帧率"){
                    ForEach(post.videos.indices,id:\.self){i in
                        let v=post.videos[i]
                        Button {
                            let name=current?.sounds.indices.contains(audioIndex)==true ? current?.sounds[audioIndex].title:nil
                            videoIndex=i
                            audioIndex=v.sounds.firstIndex(where:{$0.title==name}) ?? 0
                        }label:{
                            HStack(spacing:12) {
                                VStack(alignment:.leading,spacing:4){
                                    Text(v.resolution+(v.fpsLabel.isEmpty ? "":" · "+v.fpsLabel)).font(.body.weight(.semibold))
                                    let info=[v.codec ?? "",v.tag==v.resolution ? "":tr(v.tag),v.rate>0 ? String(format:"%.1f Mbps",Double(v.rate)/1e6):""].filter{!$0.isEmpty}
                                    if !info.isEmpty {Text(info.joined(separator:" · ")).font(.caption).foregroundStyle(.secondary)}
                                }
                                Spacer()
                                FileSizeText(sources:withAudio(v).fileComponents,site:post.site).font(.subheadline)
                                Image(systemName:"checkmark").foregroundStyle(Color.tide).opacity(videoIndex==i ? 1:0)
                            }.contentShape(.rect).padding(.vertical,5)
                        }.buttonStyle(.plain)
                    }
                }
                if let v=current,!v.sounds.isEmpty {
                    Section("音轨"){
                        ForEach(v.sounds.indices,id:\.self){i in
                            Button {audioIndex=i} label:{
                                HStack {
                                    Text(tr(v.sounds[i].title));Spacer()
                                    FileSizeText(sources:Array(v.sounds[i].urls.prefix(1)),site:post.site)
                                    Image(systemName:"checkmark").foregroundStyle(Color.tide).opacity(audioIndex==i ? 1:0)
                                }.contentShape(.rect)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }.navigationTitle("视频规格").navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.confirmationAction){Button("完成"){tracks=false}}}
        }.presentationDetents([.medium,.large])
    }

}
