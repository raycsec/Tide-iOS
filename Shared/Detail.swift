import SwiftUI
import Photos
import AVKit
import ImageIO

extension Color {
    static let tide=Color(red:0.015,green:0.55,blue:0.52)
}
struct TideBackground:View {
    var body:some View {
        ZStack {
            Color(.systemGroupedBackground)
            LinearGradient(colors:[Color.mint.opacity(0.18),Color.cyan.opacity(0.055),.clear],startPoint:.topLeading,endPoint:.center)
        }.ignoresSafeArea()
    }
}
extension View {
    func panel()->some View { self.padding(18).background(Color(.secondarySystemGroupedBackground),in:.rect(cornerRadius:26)).overlay{RoundedRectangle(cornerRadius:26).strokeBorder(.primary.opacity(0.04))} }
}
struct SiteBadge:View {
    var site:Site
    var glyph:String {
        switch site{case .red:return "book.closed.fill";case .bili:return "play.tv.fill";case .douyin:return "music.note";case .weibo:return "antenna.radiowaves.left.and.right";case .web:return "globe"}
    }
    var tint:Color {
        switch site {case .red:return .red;case .bili:return .blue;case .douyin:return .primary;case .weibo:return .orange;case .web:return .tide}
    }
    var body:some View {
        Image(systemName:glyph).font(.title3.weight(.medium)).foregroundStyle(tint).frame(width:43,height:43).background(tint.opacity(0.10),in:.rect(cornerRadius:15))
    }
}
struct Thumb:View {
    let url:URL?
    let site:Site
    var fallback:URL?=nil
    var fit=false
    @State private var image:UIImage?
    @State private var failed=false
    @State private var nonce=0
    var body:some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image=image {Image(uiImage:image).resizable().aspectRatio(contentMode:fit ? .fit:.fill)}
            else if failed || url==nil {SiteBadge(site:site)}
            else {ProgressView()}
        }.frame(maxWidth:.infinity,maxHeight:.infinity).clipped()
        .task(id:"\(url?.absoluteString ?? "")\(nonce)"){
            image=nil;failed=false
            for u in [url,fallback].compactMap({$0}) {
                for _ in 0...min(3,Space.defaults.object(forKey:"retries") as? Int ?? 2){
                    if Task.isCancelled {return}
                    let data:Data?
                    if u.isFileURL {data=try? Data(contentsOf:u,options:.mappedIfSafe)}
                    else {data=try? await URLSession.shared.data(for:Resolver.request(u,site:site)).0}
                    if let data=data,
                       let src=CGImageSourceCreateWithData(data as CFData,nil),
                       let thumb=CGImageSourceCreateThumbnailAtIndex(src,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:fit ? 3000:700] as CFDictionary) {
                        image=UIImage(cgImage:thumb);return
                    }
                    try? await Task.sleep(nanoseconds:350_000_000)
                }
            }
            failed=true
        }
    }
}
struct Detail:View {
    let post:Post
    @ObservedObject var center:Transfers
    var shareClose:(()->Void)?=nil
    var onSubmit:([UUID])->Void
    @Environment(\.dismiss) var dismiss
    @AppStorage("album",store:Space.defaults) var album=true
    @AppStorage("retries",store:Space.defaults) var retries=2
    @State var picked=Set<UUID>()
    @State var movie=false
    @State var withText=false
    @State var videoIndex=0
    @State var audioIndex=0
    @State var edge=0
    @State var quality=95
    @State var position=0
    @State var viewer=false
    @State var playing:URL?
    @State var notice=""
    @State var saving=false
    @State var qualities=false
    @State var ready=false
    @State var actual:[UUID:CGSize]=[:]
    func adjusted(_ source:Resource)->Resource {
        var item=source
        if let s=actual[item.id] {item.w=Int(s.width);item.h=Int(s.height)}
        return item
    }
    func measure(_ item:Resource) async {
        guard !item.key.isEmpty,actual[item.id]==nil,let url=item.urls.first else{return}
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
            var item=adjusted(v).formatted(edge:edge,q:quality)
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
                    HStack{SiteBadge(site:post.site);Text(post.author.isEmpty ? post.site.rawValue:post.author).font(.subheadline.bold());Spacer();Text(post.summary).font(.caption).foregroundStyle(.secondary)}
                    Text(post.title).font(.title2.bold()).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }
                if let v=current {videoSection(v)}
                if !post.images.isEmpty {imagesSection}
                if !post.caption.isEmpty {caption}
            }.padding(18)
        }.background(TideBackground())
        .navigationTitle("预览").navigationBarTitleDisplayMode(.inline)
        .toolbar{
            ToolbarItem(placement:.topBarLeading){ShareLink(item:post.source)}
            ToolbarItem(placement:.topBarTrailing){Button("关闭",systemImage:"xmark"){if let close=shareClose {close()} else {dismiss()}}}
        }
        .safeAreaInset(edge:.bottom){dock}
        .onAppear{
            guard !ready else{return};ready=true
            HistoryItem.record(post)
            edge=Space.defaults.integer(forKey:"edge")
            quality=Space.defaults.object(forKey:"quality") as? Int ?? 95
            withText=Space.defaults.bool(forKey:"copy") && !post.caption.isEmpty
            let maxEdge=Space.defaults.integer(forKey:"video")
            if maxEdge>0 {videoIndex=post.videos.firstIndex(where:{min($0.w,$0.h)<=maxEdge}) ?? max(0,post.videos.count-1)}
        }
        .fullScreenCover(isPresented:$viewer){gallery}
        .sheet(isPresented:$qualities){qualitySheet}
        .sheet(isPresented:Binding(get:{playing != nil && !viewer},set:{if !$0 && !viewer {playing=nil}})){
            if let u=playing {MoviePreview(url:u)}
        }
    }
    var imagesSection:some View {
        VStack(alignment:.leading,spacing:12){
            HStack{
                Text("图片").font(.headline)
                Text("\(picked.count) / \(post.images.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button(picked.count==post.images.count ? "取消全选":"全选"){picked=picked.count==post.images.count ? []:Set(post.images.map(\.id))}
            }
            if post.images.contains(where:{!$0.key.isEmpty}) {
                Button {qualities=true} label:{
                    HStack {
                        Text(edge==0 ? "AUTO · 优先源文件":(edge<0 ? "原尺寸":"长边 \(edge)")+" · JPEG Q\(quality)")
                        Spacer();Image(systemName:"slider.horizontal.3")
                    }.font(.subheadline).padding(.vertical,4)
                }
            }
            LazyVGrid(columns:[GridItem(.flexible(),spacing:10),GridItem(.flexible())],spacing:10){
                ForEach(Array(post.images.enumerated()),id:\.element.id){i,pic in
                    Color.clear.aspectRatio(0.85,contentMode:.fit)
                        .overlay{Thumb(url:pic.thumb,site:post.site,fallback:pic.urls.first).allowsHitTesting(false)}
                        .overlay(alignment:.bottomLeading){
                            HStack(spacing:3){
                                if !pic.motion.isEmpty {Image(systemName:"livephoto");Text(pic.motionMillis>0 ? String(format:"%.1fs",Double(pic.motionMillis)/1000):"实况")}
                                Spacer(minLength:1)
                                Text(adjusted(pic).formatted(edge:edge,q:quality).resolution)
                            }.font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.white).padding(10).frame(maxWidth:.infinity,alignment:.leading).background(LinearGradient(colors:[.clear,.black.opacity(0.68)],startPoint:.top,endPoint:.bottom))
                        }
                        .clipShape(.rect(cornerRadius:17)).contentShape(.rect).onTapGesture{position=i;viewer=true}
                        .overlay(alignment:.topTrailing){Button{toggle(pic)}label:{mark(picked.contains(pic.id))}.accessibilityLabel("选择图片 \(i+1)")}
                        .task{await measure(pic)}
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
            HStack{Text("视频").font(.headline);Spacer();Button(movie ? "取消选择":"选择视频"){movie.toggle()}}
            Color.clear.aspectRatio(1.65,contentMode:.fit)
                .overlay{Thumb(url:v.preview,site:post.site)}
                .clipShape(.rect(cornerRadius:21))
                .overlay{Button("播放",systemImage:"play.fill"){playing=v.urls.first}.labelStyle(.iconOnly).controlSize(.large).buttonStyle(.glass)}
                .overlay(alignment:.topTrailing){Button{movie.toggle()}label:{mark(movie)}}
            Picker("画质",selection:$videoIndex){ForEach(post.videos.indices,id:\.self){i in Text(post.videos[i].quality).tag(i)}}
                .onChange(of:videoIndex){_,_ in audioIndex=0}
            if v.sounds.count>1 {
                Picker("音轨",selection:$audioIndex){ForEach(v.sounds.indices,id:\.self){i in Text(v.sounds[i].title).tag(i)}}
            }
            if !v.audio.isEmpty {Text("分轨视频预览不含声音，保存时合并音轨。").font(.caption).foregroundStyle(.secondary)}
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
    func copy(_ s:String){UIPasteboard.general.string=s;notice="文案已复制"}
    var dock:some View {
        VStack(spacing:8){
            if !notice.isEmpty {Text(notice).font(.footnote).foregroundStyle(.secondary).lineLimit(3)}
            HStack {
                Button("全部下载"){
                    picked=Set(post.images.map(\.id));movie=current != nil;submit()
                }.buttonStyle(.glass).disabled(post.images.isEmpty && current==nil)
                Button {submit()} label:{
                    HStack{if saving{ProgressView()}else{Image(systemName:selected.isEmpty && withText ? "doc.on.doc":"arrow.down.to.line")}
                        Text(selected.isEmpty ? (withText ? "复制文案":"请选择内容"):"下载 \(selected.count) 项").bold()}
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.glassProminent).disabled(selected.isEmpty && !withText)
            }.controlSize(.large).disabled(saving)
        }.padding(12).glassEffect(.regular,in:.rect(cornerRadius:32)).padding(.horizontal,12).padding(.bottom,4)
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
    var gallery:some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection:$position){
                ForEach(Array(post.images.enumerated()),id:\.element.id){i,p in
                    Thumb(url:p.formatted(edge:edge,q:quality).urls.first,site:post.site,fallback:p.urls.dropFirst().first,fit:true).tag(i)
                }
            }.tabViewStyle(.page(indexDisplayMode:.never))
            VStack{
                HStack{
                    Button(picked.contains(post.images[position].id) ? "已选":"选择"){toggle(post.images[position])}.fixedSize()
                    Spacer()
                    Button("关闭",systemImage:"xmark"){viewer=false}.labelStyle(.iconOnly)
                }.overlay{Text("\(position+1) / \(post.images.count)").monospacedDigit()}.buttonStyle(.glass)
                Spacer()
                let item=post.images[position]
                if let motion=item.motion.first {Button("实况预览",systemImage:"livephoto"){playing=motion}.buttonStyle(.glass)}
                Text(adjusted(item).formatted(edge:edge,q:quality).quality).font(.subheadline)
            }.padding()
        }.preferredColorScheme(.dark)
        .sheet(isPresented:Binding(get:{playing != nil},set:{if !$0 {playing=nil}})){if let u=playing{MoviePreview(url:u)}}
    }
    var qualitySheet:some View {
        let sample=adjusted(post.images.first{picked.contains($0.id)} ?? post.images[0])
        return NavigationStack {
            List {
                Section("分辨率"){
                    ForEach([0,-1,2160,1440,1080,720],id:\.self){n in
                        Button {edge=n} label:{
                            HStack{
                                VStack(alignment:.leading){Text(n==0 ? "AUTO":n<0 ? "原尺寸 JPEG":"长边 ≤ \(n)");Text(n==0 ? "优先源文件":"JPEG · Q\(quality)").font(.caption).foregroundStyle(.secondary)}
                                Spacer();Text(sample.formatted(edge:n,q:quality).resolution).font(.subheadline.monospacedDigit())
                                Image(systemName:"checkmark").opacity(n==edge ? 1:0)
                            }
                        }
                    }
                }
                Section("JPEG 质量"){
                    Picker("JPEG 质量",selection:$quality){ForEach([95,90,85,75],id:\.self){Text("Q\($0)").tag($0)}}.pickerStyle(.segmented).onChange(of:quality){_,_ in if edge==0 {edge = -1}}
                }
            }.navigationTitle("图片画质").navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.confirmationAction){Button("完成"){qualities=false}}}
        }.presentationDetents([.large])
    }
}
struct MoviePreview:View {
    let url:URL
    @State private var player=AVPlayer()
    @Environment(\.dismiss) var dismiss
    var body:some View {
        VideoPlayer(player:player).background(.black)
            .onAppear{player.replaceCurrentItem(with:AVPlayerItem(url:url));player.play()}
            .onDisappear{player.pause();player.replaceCurrentItem(with:nil)}
            .overlay(alignment:.topTrailing){Button("关闭",systemImage:"xmark"){dismiss()}.labelStyle(.iconOnly).buttonStyle(.glass).padding()}
    }
}
