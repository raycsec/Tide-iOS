import SwiftUI
import Photos
import AVKit
import ImageIO

// Root can present a preview before the cold read finishes. Other entry
// points, including Share, already wait for their own transfer inventory.
private enum DownloadQueueReadyKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var downloadQueueReady: Bool {
        get { self[DownloadQueueReadyKey.self] }
        set { self[DownloadQueueReadyKey.self] = newValue }
    }
}

struct Detail:View {
    private let original:Post
    private let input:URL?
    let center:Transfers
    @State private var updated:Post?
    @State private var imageSource:WebOrigin?
    @State private var webBusy=false
    @State private var webScanning=false
    @State private var clipSelection=ClipSelection()
    @State private var gallery=[Resource]()
    var post:Post {updated ?? original}
    private var usesClipGroups:Bool {
        guard let first=post.videos.first else{return false}
        if post.site == .web && (first.videoGroup != nil || first.stream != nil) {return true}
        // A single platform video can have many qualities. Switch to the
        // per-clip picker only when a second distinct group actually appears.
        let key=first.videoGroup ?? "video"
        return post.videos.dropFirst().contains { ($0.videoGroup ?? "video") != key }
    }
    private var visiblePhotos:[Resource] {
        guard let imageSource else{return post.images}
        return post.images.filter{$0.origin==imageSource}
    }
    init(post:Post,center:Transfers,input:URL?=nil,shareClose:(()->Void)?=nil,history:HistoryEntry?=nil,
         historyPending:Bool=false,historyError:String="",onRefresh:((Post)->Void)?=nil,onSubmit:@escaping([UUID])->Void){
        self.original=post;self.input=input;self.center=center;self.shareClose=shareClose
        self.history=history;self.historyPending=historyPending;self.historyError=historyError
        self.onRefresh=onRefresh;self.onSubmit=onSubmit
    }
    var shareClose:(()->Void)?=nil
    var history:HistoryEntry?=nil
    var historyPending=false
    var historyError=""
    var onRefresh:((Post)->Void)?
    @Environment(\.shareSubmission) private var shareSubmission
    @Environment(\.downloadQueueReady) private var downloadQueueReady
    var onSubmit:([UUID])->Void
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("album",store:Space.defaults) var album=true
    @AppStorage("retries",store:Space.defaults) var retries=2
    #if MAIN_APP
    @State private var openStudio=false
    #endif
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
    @State private var captionExport:CaptionExport?
    @State var saving=false
    private struct Submission {
        let batch:DownloadBatch
        let post:Post
        let toAlbum:Bool
        let needsLocalConsent:Bool
        let retries:Int
        let caption:String?
    }
    @State private var pending:Submission?
    @State private var limitedPhotos: LimitedPhotoQuestion?
    @State private var preparing:Task<Void,Never>?
    @State var ready=false
    @AppStorage("photoPreference",store:Space.defaults) private var preference="AUTO"
    @State private var versions=[UUID:[PhotoVersion]]()
    @State private var overrides=[UUID:URL]()
    @State private var localFormats=[UUID:String]()
    @State private var specifying:Resource?
    func adjusted(_ image:Resource)->Resource {
        PhotoVersion.resolve(image,versions:versions[image.id] ?? [],preference:preference,manual:overrides[image.id])
    }
    private func options(_ item:Resource)->PhotoOptions {
        let image=post.images.first{$0.id==item.id} ?? item
        let binding=Binding<URL?>(get:{overrides[image.id]},set:{ url in
            overrides[image.id]=url
            var info=RequestTrace.media(image)
            if let url,let selected=versions[image.id]?.first(where:{$0.url==url}) {
                info["codec"]=selected.format
                info["resolution"]="\(selected.w)x\(selected.h)"
            }
            info["operation"]=url == nil ? "image.auto":"image.variant"
            DiagnosticLog.record(.selection,trace:post.id,fields:info)
        })
        return PhotoOptions(image:image,site:post.site,source:post.source,preference:preference,choices:versions[image.id] ?? [],choice:binding,loaded:{values in versions[image.id]=values})
    }
    private func measure(_ item:Resource)async{
        guard versions[item.id]==nil else{return}
        let available=await PhotoInspector.inspect(item,site:post.site)
        // A sheet opened during the probe may have already recovered more
        // choices. Never overwrite them with a late, partial grid response.
        if !Task.isCancelled,versions[item.id]==nil {versions[item.id]=available}
    }
    private func inspectVisible(_ item:Resource)async {
        guard versions[item.id]==nil,!Task.isCancelled else{return}
        if !item.urls.allSatisfy(\.isFileURL) {
            guard history==nil else{return}
            let preview=PreviewSource(item,site:post.site,source:post.source)
            if await preview.hasLocalMedia(){return}
        }
        if !Task.isCancelled {await measure(item)}
    }
    var current:Resource? {post.videos.indices.contains(videoIndex) ? post.videos[videoIndex]:nil}
    var selected:[Resource] {
        var list=post.images.filter{picked.contains($0.id)}.map{v -> Resource in
            var item=adjusted(v)
            if !v.motion.isEmpty {item.kind = .live}
            return item
        }
        if usesClipGroups {list+=clipSelection.items(post.clipGroups)}
        else if movie,var video=current {
            if video.sounds.indices.contains(audioIndex){video.audio=video.sounds[audioIndex].urls}
            list.append(video)
        }
        return list
    }
    private var hasCaption:Bool {post.hasCaption}
    private var hasMedia:Bool {!post.images.isEmpty || !post.videos.isEmpty}
    @ViewBuilder private func media(width:CGFloat) -> some View {
        let photos = !post.images.isEmpty
        let wide = width>=650 && !typeSize.isAccessibilitySize
        if wide,photos,let video=current {
            HStack(alignment:.top,spacing:24) {
                VStack(alignment:.leading,spacing:20) {
                    videoSection(video)
                    if hasCaption {caption}
                }.frame(width:(width-24)*0.46)
                imagesSection.frame(maxWidth:.infinity)
            }
        } else if wide,hasCaption,photos || current != nil {
            HStack(alignment:.top,spacing:24) {
                Group {
                    if photos {imagesSection}
                    else if let video=current {videoSection(video)}
                }.frame(width:(width-24)*0.56)
                caption.frame(maxWidth:.infinity)
            }
        } else {
            if let video=current {videoSection(video)}
            if photos {imagesSection}
            if hasCaption {caption}
        }
    }
    private func content(in viewport:GeometryProxy)->some View {
        let side:CGFloat = viewport.size.width>=700 ? 24:16
        let width=max(0,min(1120,viewport.size.width-2*side))
        return ScrollView {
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
                        if historyPending {PreviewWait()}
                        if !entry.record.url.isFileURL {CopyLinkButton(url:entry.record.url,trace:post.id)}
                    }
                    if !historyError.isEmpty {Text(historyError).font(.footnote).foregroundStyle(.secondary)}
                }
                #endif
                if let summary=post.webScan {
                    WebTools(post:post,info:summary,busy:$webBusy,scanning:$webScanning,apply:acceptWebUpdate,automatic:history==nil)
                        .disabled(saving || historyPending)
                }
                if let warning=post.warning {
                    Label(warning,systemImage:"info.circle").font(.footnote).foregroundStyle(.secondary)
                    if post.site == .youtube {
                        #if MAIN_APP
                        Button("YouTube Studio"){openStudio=true}
                        #else
                        Link("YouTube Studio",destination:URL(string:"https://studio.youtube.com/")!)
                        #endif
                    }
                }
                media(width:width)
            }.frame(width:width,alignment:.leading).padding(.vertical,16).frame(maxWidth:.infinity)
        }
        .safeAreaBar(edge:.bottom,spacing:0) {
            if hasMedia || hasCaption {
                dock.padding(.bottom,viewport.safeAreaInsets.bottom>0 ? 0:8)
            }
        }
    }
    private func acceptWebUpdate(_ value:Post){
        let ids=Set(value.images.map(\.id))
        picked.formIntersection(ids)
        if let imageSource,!value.images.contains(where:{$0.origin==imageSource}) {self.imageSource=nil}
        let groups=value.clipGroups
        clipSelection.selected.formIntersection(groups.map(\.id))
        if !usesClipGroups && movie,let video=current,
           let group=groups.first(where:{$0.id==video.videoGroup || $0.choices.contains(where:{$0.id==video.id})}) {
            clipSelection.selected.insert(group.id)
            if group.choices.contains(where:{$0.id==video.id}) {clipSelection.choices[group.id]=video.id}
        }
        if !value.videos.indices.contains(videoIndex) {videoIndex=0;audioIndex=0}
        for item in value.images {
            if let list=versions[item.id],!list.isEmpty {
                versions[item.id]=list.filter{item.urls.contains($0.url)}
            }
            if let chosen=overrides[item.id],!item.urls.contains(chosen){overrides[item.id]=nil}
        }
        updated=value
        onRefresh?(value)
        let matchingRecord = history?.record ?? HistoryItem(value)
        Task { await matchingRecord.updateSnapshotAsync(value) }
    }
    var body:some View {
        GeometryReader {viewport in content(in:viewport)}
        .background(TideBackground())
        .captionExporter($captionExport,message:$notice)
        .limitedPhotoAlert($limitedPhotos)
        .navigationTitle(tr(history == nil ? "预览":"作品详情")).navigationBarTitleDisplayMode(.inline)
        .toolbar{
            if history==nil {ToolbarItem(placement:.topBarLeading){ShareLink(item:post.source)}}
            if history != nil {
                ToolbarItem(placement:.topBarTrailing){ShareLink(item:post.source)}
            }else{
                ToolbarItem(placement:.topBarTrailing){Button("关闭",systemImage:"xmark"){if let close=shareClose {close()} else {dismiss()}}}
            }
        }
        .task(id:post.id){
            RequestTrace.action(history==nil ? "preview.open":"history.open",trace:post.id,values:RequestTrace.result(post))
            if history==nil && !post.images.isEmpty {
                let missing=await PreviewIndex.shared.uncachedImages(post)
                if !Task.isCancelled {await PhotoInspector.prewarm(missing,site:post.site)}
            }
        }
        .onChange(of:downloadQueueReady) { _,ready in
            // A previously opened confirmation cannot authorize a later read.
            if !ready {
                preparing?.cancel();preparing=nil;saving=false
                pending=nil
            }
        }
        .onDisappear {
            // Leaving the foreground must not cancel a confirmed download.
            if scenePhase == .active {preparing?.cancel();preparing=nil;saving=false}
        }
        .onAppear{
            #if DEBUG && targetEnvironment(simulator)
            let arguments=ProcessInfo.processInfo.arguments
            if !ready,arguments.contains("-GalleryProbe") || arguments.contains("-GalleryDarkProbe") || arguments.contains("-GalleryPagesProbe") {
                // A second presentation must wait for the preview sheet to settle.
                Task { @MainActor in
                    try? await Task.sleep(for:.milliseconds(1100))
                    if arguments.contains("-GalleryDarkProbe") {picked=Set(post.images.map(\.id))}
                    showPhoto(arguments.contains("-GalleryPagesProbe") ? 1:0)
                }
            }
            if !ready,arguments.contains("-FormatsProbe") {
                Task { @MainActor in
                    try? await Task.sleep(for:.milliseconds(1100))
                    tracks=true
                }
            }
            #if MAIN_APP
            if ProcessInfo.processInfo.arguments.contains("-DuplicateProbe"),!ready {
                picked=Set(post.images.map(\.id))
                Task {
                    try? await Task.sleep(for:.milliseconds(750))
                    submit()
                }
            }
            if ProcessInfo.processInfo.arguments.contains("-PhotoProbe"),let image=post.images.first {
                Task{
                    await measure(image)
                    try? await Task.sleep(for:.milliseconds(300))
                    specifying=image
                }
            }
            #endif
            #endif
            guard !ready else{return};ready=true
            if history==nil {
                #if DEBUG && targetEnvironment(simulator)
                if !ProcessInfo.processInfo.arguments.contains("-TideUITest"){HistoryItem.enqueue(post,input:input)}
                #else
                HistoryItem.enqueue(post,input:input)
                #endif
            }
            withText=Space.defaults.bool(forKey:"copy") && hasCaption && hasMedia
            let maxEdge=Space.defaults.integer(forKey:"video")
            videoIndex=VideoProfile.index(post.videos,limit:maxEdge) ?? 0
        }
        .fullScreenCover(isPresented:$viewer) {
            let snapshot=gallery.isEmpty ? post.images:gallery
            if !snapshot.isEmpty {
                PhotoViewer(items:snapshot.map{adjusted($0)},site:post.site,index:$position,picked:$picked,options:options,source:post.source,localFormats:localFormats,trace:post.id)
                    .task(id:position){if snapshot.indices.contains(position){await inspectVisible(snapshot[position])}}
            }
        }
        .sheet(item:$specifying){item in options(item)}
        .sheet(isPresented:$tracks){trackSheet}
        #if MAIN_APP
        .sheet(isPresented:$openStudio){YouTubeBrowser(page:.studio)}
        #endif
        .sheet(item:$playing){resource in MoviePreview(source:PreviewSource(resource,site:post.site,source:post.source)).presentationSizing(.page)}
    }
    var imagesSection:some View {
        let photos=visiblePhotos
        let marked=imageSource==nil ? picked.count:photos.reduce(0){n,photo in n+(picked.contains(photo.id) ? 1:0)}
        return VStack(alignment:.leading,spacing:12){
            HStack{
                Text("图片").font(.headline)
                Text("\(marked) / \(photos.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if post.webScan != nil && post.images.count>1 {
                    Menu {
                        Button {imageSource=nil} label:{
                            Label("全部图片",systemImage:imageSource==nil ? "checkmark":"photo.on.rectangle")
                        }
                        ForEach(WebOrigin.allCases,id:\.self){group in
                            let count=post.images.lazy.filter{$0.origin==group}.count
                            if count>0 {
                                Button {imageSource=group} label:{
                                    Label(group.label+" · \(count)",systemImage:imageSource==group ? "checkmark":"photo")
                                }
                            }
                        }
                    } label:{
                        Label(imageSource?.label ?? tr("筛选"),systemImage:"line.3.horizontal.decrease.circle")
                            .font(.subheadline).lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                if post.images.count==1,let pic=photos.first,
                   let u=adjusted(pic).urls.first {CopyLinkButton(url:u,trace:post.id)}
                Button(marked==photos.count ? tr("取消全选"):tr("全选")){
                    let ids=photos.map(\.id)
                    RequestTrace.action(marked==photos.count ? "image.deselect_all":"image.select_all",
                                        trace:post.id,values:["count":String(ids.count)])
                    if marked==photos.count {picked.subtract(ids)}else{picked.formUnion(ids)}
                }
            }.frame(minHeight:36)
            LazyVGrid(columns:photos.count==1 ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum:142,maximum:320),spacing:12)],spacing:12){
                ForEach(photos.enumerated(),id:\.element.id){i,pic in
                    imageCell(pic,number:i)
                }
            }
        }
    }
    private func showPhoto(_ offset:Int) {
        let items=visiblePhotos
        guard items.indices.contains(offset) else{return}
        RequestTrace.action("photo.open",trace:post.id,values:["index":String(offset),"total":String(items.count)])
        gallery=items
        position=offset
        viewer=true
    }
    @ViewBuilder private func imageCell(_ pic:Resource,number i:Int)->some View {
        let chosen=adjusted(pic)
        VStack(alignment:.leading,spacing:6){
        Color.clear.aspectRatio(post.images.count==1 ? 1.22:0.85,contentMode:.fit)
            .overlay{
                PhotoTile(source:PreviewSource(chosen,site:post.site,source:post.source),
                          postCover:pic.id == post.images.first?.id)
            }
            .overlay(alignment:.bottomLeading){
                HStack(spacing:3){
                    if !pic.motion.isEmpty {Image(systemName:"livephoto");Text(pic.motionMillis>0 ? String(format:"%.1fs",Double(pic.motionMillis)/1000):tr("实况"))}
                    Spacer(minLength:1)
                    Text(chosen.redLimited?.label ?? chosen.resolution)
                }.font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.white).padding(10).frame(maxWidth:.infinity,alignment:.leading).background(LinearGradient(colors:[.clear,.black.opacity(0.68)],startPoint:.top,endPoint:.bottom)).allowsHitTesting(false)
            }
            .clipShape(.rect(cornerRadius:17)).contentShape(.rect).onTapGesture{showPhoto(i)}
            .accessibilityElement(children:.ignore)
            .accessibilityLabel(tr("预览")+" "+String(i+1)+" · "+chosen.quality)
            .accessibilityAddTraits(.isButton).accessibilityAction{showPhoto(i)}
            .accessibilityIdentifier("photo.preview."+String(i))
            .overlay(alignment:.topTrailing){Button{toggle(pic)}label:{mark(picked.contains(pic.id))}.buttonStyle(.plain).accessibilityLabel("选择图片 \(i+1)").accessibilityAddTraits(picked.contains(pic.id) ? .isSelected:[])}
            .task(id:pic.id){await inspectVisible(pic)}
        HStack(spacing:3){
            Button {specifying=pic} label:{
                HStack(spacing:5){
                    Image(systemName:"slider.horizontal.3")
                    VStack(alignment:.leading,spacing:3){
                        Text(chosen.codec ?? localFormats[pic.id] ?? tr("图片规格")).fontWeight(.semibold)
                        PreviewFileSize(source:PreviewSource(chosen,site:post.site,source:post.source)){format in
                            if localFormats[pic.id] != format {localFormats[pic.id]=format}
                        }.foregroundStyle(.secondary)
                    }
                }.frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(.rect)
            }.buttonStyle(.plain).foregroundStyle(Color.tide)
                .accessibilityLabel("图片规格")
            if post.images.count>1,let link=chosen.urls.first {
                CopyLinkButton(url:link,compact:true,trace:post.id)
            }
        }.font(.caption).padding(.horizontal,4)
        }
    }
    func mark(_ on:Bool)->some View {
        Image(systemName:on ? "checkmark":"circle")
            .font(.system(size:20,weight:.semibold))
            .foregroundStyle(.white)
            .frame(width:36,height:36)
            .glassEffect(.regular.tint(on ? Color.switchTrack:Color.black.opacity(0.32)).interactive(),in:.circle)
            .overlay{Circle().strokeBorder(.white.opacity(0.35),lineWidth:0.75).allowsHitTesting(false)}
            .frame(width:52,height:52).contentShape(.rect)
    }
    func toggle(_ item:Resource) {
        if picked.contains(item.id){picked.remove(item.id)}else{picked.insert(item.id)}
        #if MAIN_APP
        if picked.contains(item.id) {ActivityArtwork.prime(item,site:post.site)}
        #endif
        RequestTrace.action(picked.contains(item.id) ? "image.select":"image.deselect",trace:post.id,values:RequestTrace.media(item))
    }
    @ViewBuilder private func videoSection(_ v:Resource)->some View {
        if usesClipGroups {
            WebMovies(groups:post.clipGroups,source:post.source,site:post.site,history:history != nil,selection:$clipSelection){video in
                RequestTrace.action("video.play",trace:post.id,values:RequestTrace.media(video))
                playing=video
            }
        }else{platformVideo(v)}
    }
    private func toggleVideo(_ v:Resource) {
        movie.toggle()
        #if MAIN_APP
        if movie {ActivityArtwork.prime(v,site:post.site)}
        #endif
        RequestTrace.action(movie ? "video.select":"video.deselect",trace:post.id,values:RequestTrace.media(v))
    }
    private func platformVideo(_ v:Resource)->some View {
        VStack(alignment:.leading,spacing:12) {
            HStack{Text("视频").font(.headline);Spacer();if let u=v.urls.first {CopyLinkButton(url:u,trace:post.id)};Button(movie ? tr("取消选择"):tr("选择视频")){toggleVideo(v)}}
            Color.clear.aspectRatio(1.65,contentMode:.fit)
                .overlay{
                    MediaThumbnail(source:PreviewSource(withAudio(v),site:post.site,source:post.source),
                                   postCover:post.images.isEmpty)
                }
                .clipShape(.rect(cornerRadius:21))
                .overlay{
                    Button("播放",systemImage:"play.fill"){
                        RequestTrace.action("video.play",trace:post.id,values:RequestTrace.media(v))
                        playing=withAudio(v)
                    }.labelStyle(.iconOnly).buttonStyle(PhotoControlStyle())
                }
                .overlay(alignment:.topTrailing){Button{toggleVideo(v)}label:{mark(movie)}.buttonStyle(.plain).accessibilityLabel(movie ? tr("取消选择"):tr("选择视频")).accessibilityAddTraits(movie ? .isSelected:[])}
            Button {tracks=true} label:{
                HStack(spacing:12) {
                    Image(systemName:"slider.horizontal.3")
                    VStack(alignment:.leading,spacing:5){
                        Text(v.quality.replacingOccurrences(of:" Mbps",with:"\u{00A0}Mbps"))
                            .font(.subheadline.bold()).foregroundStyle(.primary).minimumScaleFactor(0.9)
                        HStack{
                            if v.sounds.indices.contains(audioIndex){Text(v.sounds[audioIndex].title)}
                            PreviewFileSize(source:PreviewSource(withAudio(v),site:post.site,source:post.source))
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:0)
                    Image(systemName:"chevron.right").font(.caption)
                }.multilineTextAlignment(.leading).padding(15).background(Color.surface,in:.rect(cornerRadius:17))
            }.buttonStyle(.plain)
            if post.site == .red, !post.videos.contains(where: { $0.redVideoSource == .original }) {
                Text("此笔记未提供可用原片，播放版本可能含有水印。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id:v.id){
            guard history==nil else{return}
            let preview=PreviewSource(withAudio(v),site:post.site,source:post.source)
            if !(await preview.hasLocalMedia()) {await ForegroundPlan.prepare(v,site:post.site)}
        }
    }
    private func captionHeader(stacked:Bool)->some View {
        let layout=stacked ? AnyLayout(VStackLayout(alignment:.leading,spacing:6)):AnyLayout(HStackLayout(spacing:12))
        return layout {
            Text("文案").font(.headline).fixedSize(horizontal:!stacked,vertical:true)
            if !stacked {Spacer(minLength:0)}
            Menu {
                Button("标题和正文"){copy(post.caption)}
                if post.generatedTitle != true && CaptionExport.hasText(post.title) {Button("仅标题"){copy(post.title)}}
                if CaptionExport.hasText(post.text) {Button("仅正文"){copy(post.text)}}
            } label:{
                Label("复制",systemImage:"doc.on.doc")
                    .fixedSize(horizontal:!stacked,vertical:true)
                    .frame(minWidth:44,minHeight:44,alignment:.leading).contentShape(.rect)
            }.accessibilityIdentifier("detail.copyCaption")
            if hasMedia {
                Button {saveCaption()} label:{
                    Label("保存文案",systemImage:"arrow.down.doc")
                        .fixedSize(horizontal:!stacked,vertical:true)
                        .frame(minWidth:44,minHeight:44,alignment:.leading).contentShape(.rect)
                }.accessibilityIdentifier("detail.saveCaption")
                    .disabled(saving || pending != nil || captionExport != nil)
            }
        }
    }
    var caption:some View {
        VStack(alignment:.leading,spacing:12){
            if typeSize.isAccessibilitySize {
                captionHeader(stacked:true)
            } else {
                // Keep the full translated actions together or give each its own row.
                ViewThatFits(in:.horizontal) {
                    captionHeader(stacked:false)
                    captionHeader(stacked:true)
                }
            }
            if post.captionLimited == true {
                Label("正文过长，仅显示和导出已解析的部分。",systemImage:"info.circle")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if CaptionExport.hasText(post.text) {Text(post.text).font(.subheadline).lineSpacing(4).textSelection(.enabled)}
            if hasMedia {TideToggle("下载时复制文案",isOn:$withText).font(.subheadline)}
        }.frame(maxWidth:.infinity,alignment:.leading).panel()
    }
    private func saveCaption(){
        guard !saving,pending==nil,captionExport==nil,hasCaption else{return}
        do {
            let title=post.captionLimited==true ? tr("部分文案"):(post.generatedTitle==true ? tr("文案"):post.title)
            guard let file=try CaptionExport.checked(title:title,caption:post.caption) else{return}
            notice=""
            captionExport=file
        } catch {notice=error.localizedDescription}
    }
    private func copy(_ s:String){
        do {
            guard let file=try CaptionExport.checked(title:"",caption:s) else{return}
            RequestTrace.action("caption.copy",trace:post.id)
            UIPasteboard.general.string=file.text
            notice=tr("文案已复制")
        } catch {notice=error.localizedDescription}
    }
    var selectionCount:Int {picked.count+(usesClipGroups ? clipSelection.selected.count:(movie ? 1:0))}
    var dock:some View {
        let layout=typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:8)):AnyLayout(HStackLayout(spacing:12))
        return VStack(spacing:4){
            if !notice.isEmpty {
                Text(notice).font(.footnote).lineLimit(3).padding(.horizontal,12).padding(.vertical,5)
                    .background(.regularMaterial,in:Capsule())
            }
            if !hasMedia && hasCaption {
                Button {saveCaption()} label:{
                    Label("保存文案",systemImage:"arrow.down.doc")
                        .foregroundStyle(Color.onAction).frame(maxWidth:.infinity)
                }.buttonStyle(.glassProminent).tint(.action).controlSize(.large)
                    .disabled(captionExport != nil || saving || pending != nil)
                    .accessibilityIdentifier("detail.saveCaption")
            } else {
                mediaActions(layout)
            }
        }.padding(.top,4).padding(.horizontal,16).frame(maxWidth:620)
        .confirmationDialog(
            Text(pending?.needsLocalConsent == true ? tr("没有相册写入权限") : fmt("相册中已有 %ld 项",pending?.batch.duplicateCount ?? 0)),
            isPresented:Binding(get:{pending != nil},set:{if !$0 {pending=nil}}),
            titleVisibility:.visible,presenting:pending
        ){ request in
            if request.batch.duplicates.isEmpty {
                Button(ShareAccess.localAction){commit(request,keepDuplicates:true)}
            } else {
                Button(request.batch.newCount==0 ? tr("跳过全部"):fmt("仅下载非重复项（%ld）",request.batch.newCount)){
                    commit(request,keepDuplicates:false)
                }
                Button(fmt("保留重复项并下载全部（%ld）",request.batch.items.count)){
                    commit(request,keepDuplicates:true)
                }
            }
            Button("取消",role:.cancel){RequestTrace.action("download.cancel_confirmation",trace:post.id)}
        } message:{request in
            if request.needsLocalConsent {Text(ShareAccess.localNotice)}
        }
    }
    private func mediaActions(_ layout:AnyLayout)->some View {
        let count=selectionCount
        let copyOnly=count==0 && withText && hasCaption
        return layout {
            Button {
                guard downloadQueueReady else{return}
                picked=Set(visiblePhotos.map(\.id))
                if usesClipGroups {clipSelection.selected=imageSource==nil ? Set(post.clipGroups.map(\.id)):[]}
                else {movie=current != nil && imageSource==nil}
                submit()
            } label:{
                if downloadQueueReady {
                    Text(imageSource==nil ? (webScanning ? tr("下载当前"):tr("全部下载")):tr("下载此类")).frame(maxWidth:.infinity)
                } else {
                    Label("正在核对下载项目…",systemImage:"clock").frame(maxWidth:.infinity)
                }
            }.buttonStyle(.glass).disabled(!downloadQueueReady || (post.images.isEmpty && current==nil))
            if downloadQueueReady || copyOnly {
                Button {
                    if copyOnly {copy(post.caption)}
                    else {submit()}
                } label:{
                    HStack{if saving{ProgressView()}else{Image(systemName:copyOnly ? "doc.on.doc":"arrow.down.to.line")}
                        Text(copyOnly ? tr("复制文案"):(count==0 ? tr("请选择内容"):fmt("下载 %ld 项",count))).bold()}
                        .foregroundStyle(Color.onAction).frame(maxWidth:.infinity)
                }.buttonStyle(.glassProminent).tint(.action).disabled(count==0 && !copyOnly)
            }
        }.controlSize(.large).disabled(saving || webBusy || captionExport != nil)
    }
    func submit(){
        guard downloadQueueReady,!saving,pending==nil,limitedPhotos==nil,captionExport==nil,hasMedia else{return}
        let selection = selected
        if let prompt = RedPhoto.Prompt(selection) {
            let postID = post.id
            limitedPhotos = LimitedPhotoQuestion(prompt: prompt) { choice in
                guard post.id == postID else { return }
                submit(selection.compactMap { RedPhoto.approved($0, choice: choice) })
            }
            return
        }
        submit(selection)
    }
    private func submit(_ assets: [Resource]) {
        guard downloadQueueReady,!saving,pending==nil,captionExport==nil else{return}
        guard !assets.isEmpty else { notice = tr("已跳过这些图片"); return }
        #if MAIN_APP
        if let first=assets.first {ActivityArtwork.prime(first,site:post.site)}
        #endif
        let caption=withText && hasCaption ? post.caption:nil
        let toAlbum=album,attempts=retries,format=preference,work=post
        notice=""
        saving=true
        let start=ProcessInfo.processInfo.systemUptime
        DiagnosticLog.record(.prepare,count:assets.count,trace:work.id,fields:["album":String(toAlbum),"format":TracePrivacy.text(format,limit:12),"retry_limit":String(attempts)])
        if let video=assets.first(where:{$0.kind == .video}){
            Task {await ForegroundPlan.prepare(video,site:work.site)}
        }
        #if MAIN_APP
        let handoff=DownloadHandoff()
        #endif
        // Common path for single-source media and a new library. There is
        // no PhotoKit reference to check until the first index directory
        // exists. Do not bypass the permission or duplicate prompts.
        let permission=PHPhotoLibrary.authorizationStatus(for:.addOnly)
        let canWrite=permission == .authorized || permission == .limited
        if (!toAlbum || canWrite),
           assets.allSatisfy({$0.kind == .video || $0.photoSource != nil || $0.urls.count<=1}),
           !FileManager.default.fileExists(atPath:PhotoIndex.root.path) {
            let batch=DownloadBatch(items:assets,duplicates:[])
            let request=Submission(batch:batch,post:work,toAlbum:toAlbum,needsLocalConsent:false,retries:attempts,caption:caption)
            DiagnosticLog.record(.prepared,elapsedMS:Int((ProcessInfo.processInfo.systemUptime-start)*1000),count:assets.count,trace:work.id,fields:["path":"single_source"])
            saving=false
            commit(request,keepDuplicates:true)
            #if MAIN_APP
            handoff.end()
            #endif
            return
        }
        preparing=Task { @MainActor in
            #if MAIN_APP
            defer {handoff.end()}
            #endif
            let canAdd=toAlbum ? await Library.prepare():false
            guard !Task.isCancelled else{return}
            let prepared=await PhotoInspector.prepared(assets,site:work.site,preference:format)
            guard !Task.isCancelled else{return}
            let waiting=DownloadBatch.available(prepared,post:work,queue:center.rows)
            let batch=await DownloadBatch.checked(waiting,post:work)
            guard !Task.isCancelled else{return}
            DiagnosticLog.record(.prepared,elapsedMS:Int((ProcessInfo.processInfo.systemUptime-start)*1000),count:waiting.count,trace:work.id,fields:["duplicates":String(batch.duplicateCount),"album_allowed":String(canAdd),"active_skipped":String(prepared.count-waiting.count)])
            saving=false
            preparing=nil
            guard !waiting.isEmpty else {
                notice=tr("任务已在下载列表中")
                return
            }
            let request=Submission(batch:batch,post:work,toAlbum:canAdd,needsLocalConsent:toAlbum && !canAdd,retries:attempts,caption:caption)
            if batch.duplicates.isEmpty && !request.needsLocalConsent {commit(request,keepDuplicates:true)}
            else {pending=request}
        }
    }
    private func commit(_ request:Submission,keepDuplicates:Bool) {
        guard downloadQueueReady else{return}
        guard center.inventoryCurrent else{notice=tr("暂时无法读取下载记录，请重试。");return}
        let assets=request.batch.selected(keepDuplicates:keepDuplicates)
        RequestTrace.action("download.confirm",trace:request.post.id,values:["keep_duplicates":String(keepDuplicates),"selected":String(assets.count)])
        guard !assets.isEmpty else{
            notice=tr("全部已在相册中")
            return
        }
        let waiting=DownloadBatch.available(assets,post:request.post,queue:center.rows)
        guard !waiting.isEmpty else {
            notice=tr("任务已在下载列表中")
            return
        }
        let submitted=center.enqueue(waiting,post:request.post,album:request.toAlbum,retries:request.retries,forward:shareSubmission)
        guard !submitted.isEmpty else{notice=tr("任务已在下载列表中");return}
        if let caption=request.caption {copy(caption)}
        onSubmit(submitted)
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
                            DiagnosticLog.record(.selection,trace:post.id,fields:RequestTrace.media(v).merging(["operation":"video.variant"]){$1})
                            videoIndex=i
                            audioIndex=v.sounds.firstIndex(where:{$0.title==name}) ?? 0
                        }label:{
                            HStack(spacing:12) {
                                VStack(alignment:.leading,spacing:4){
                                    Text(v.resolution+(v.fpsLabel.isEmpty ? "":" · "+v.fpsLabel)).font(.body.weight(.semibold))
                                    let info=[v.codec ?? "",tr(v.tag)==v.resolution ? "":tr(v.tag),v.rate>0 ? String(format:"%.1f Mbps",Double(v.rate)/1e6):""].filter{!$0.isEmpty}
                                    if !info.isEmpty {Text(info.joined(separator:" · ")).font(.caption).foregroundStyle(.secondary)}
                                }
                                Spacer()
                                PreviewFileSize(source:PreviewSource(withAudio(v),site:post.site,source:post.source)).font(.subheadline)
                                Image(systemName:"checkmark").foregroundStyle(Color.tide).opacity(videoIndex==i ? 1:0)
                            }.contentShape(.rect).padding(.vertical,5)
                        }.buttonStyle(.plain)
                    }
                }
                if let v=current,!v.sounds.isEmpty {
                    Section("音轨"){
                        ForEach(v.sounds.indices,id:\.self){i in
                            Button {audioIndex=i;RequestTrace.action("audio.variant",trace:post.id,values:["index":String(i)])} label:{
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
