import SwiftUI
import UIKit
import PhotosUI
import Photos

/// Apply the material to the button label so its entire hit box has the
/// same geometry as the visible control. The rim never intercepts a tap.
struct PhotoControlStyle: ButtonStyle {
    var selected = false
    var size: CGFloat = 52
    var inset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(.white)
            .padding(.horizontal, inset)
            .frame(minWidth: size, minHeight: size)
            // Keep the rim in the foreground content. Applying it after the
            // material can hide the side edges under the system specular pass.
            .overlay {
                Capsule().inset(by:0.5)
                    .stroke(.white.opacity(contrast == .increased ? 0.64 : 0.33),
                            lineWidth: contrast == .increased ? 1.5 : 0.85)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .glassEffect(.regular.tint(selected ? Color.switchTrack.opacity(0.8) : Color(white:0.38).opacity(0.20))
                .interactive(), in: .capsule)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: configuration.isPressed)
            .contentShape(.interaction, Rectangle())
    }
}

struct CopyLinkButton:View {
    let url:URL
    var compact=false
    var glass=false
    var trace:UUID?=nil
    @State private var copied=false
    @State private var reset:Task<Void,Never>?
    private var title:String {copied ? tr("已复制"):tr("复制链接")}
    private var copy:some View {
        Button {
            RequestTrace.action("link.copy",trace:trace,values:TracePrivacy.endpoint(url))
            UIPasteboard.general.string=url.absoluteString
            copied=true
            reset?.cancel()
            reset=Task {
                try? await Task.sleep(for:.seconds(1.5))
                if !Task.isCancelled {copied=false}
            }
        }label:{
            HStack(spacing:5) {
                Image(systemName:copied ? "checkmark":"link")
                    .contentTransition(.symbolEffect(.replace))
                if !compact {Text(title).lineLimit(1).minimumScaleFactor(0.75)}
            }
            .font(glass ? .body.weight(.semibold):.subheadline.weight(.semibold))
            .frame(minWidth:44,minHeight:44)
            .contentShape(.rect)
        }.accessibilityLabel(title)
    }
    var body:some View {
        Group {
            if glass {
                copy.buttonStyle(PhotoControlStyle(selected:copied))
                    .accessibilityIdentifier("viewer.copy")
            }
            else {copy.buttonStyle(.plain).foregroundStyle(Color.tide)}
        }
        .onDisappear{reset?.cancel();copied=false}
        .onChange(of:url){_,_ in reset?.cancel();copied=false}
    }
}

struct PhotoViewer:View {
    let items:[Resource]
    let site:Site
    @Binding var index:Int
    @Binding var picked:Set<UUID>
    var readOnly=false
    var options:((Resource)->PhotoOptions)?=nil
    var source:URL?=nil
    var files:[Transfer]=[]
    var localFormats:[UUID:String]=[:]
    var trace:UUID?=nil
    private var activeTrace:UUID? {files.indices.contains(position) ? files[position].traceID:trace}
    private var detail:String {
        var copy=current
        if copy.codec==nil {
            if let format=localFormats[copy.id] {copy.codec=format}
            else if readOnly,let file=copy.urls.first,file.isFileURL {
                copy.codec=PhotoVersion.format(file.pathExtension)
            }
        }
        return copy.quality
    }
    @State private var liveShare:Resource?
    @State private var showOptions=false
    @Environment(\.dismiss) private var dismiss
    @State private var fill=false
    @State private var chrome=true
    private var position:Int {items.indices.contains(index) ? index:0}
    private var current:Resource {items[position]}
    private var chosen:Bool {picked.contains(current.id)}
    private var selectionTitle:String {chosen ? tr("已选"):tr("选择")}

    private func preview(_ item:Resource,at offset:Int)->PreviewSource {
        if files.indices.contains(offset) {return PreviewSource(files[offset])}
        return PreviewSource(item,site:site,source:source)
    }

    var body:some View {
        if !items.isEmpty {
            gallery
        } else {
            Color.black.ignoresSafeArea().onAppear{dismiss()}
        }
    }

    private var page:Binding<Int?> {
        Binding(get:{position},set:{ value in
            if let value,items.indices.contains(value),value != index {index=value}
        })
    }

    // The page is always sized to the display. A native page-style TabView
    // can clip the trailing half of an asymmetric status area until rotation.
    // Only the toolbar layer below needs the display's safe area.
    @ViewBuilder private func pages(in size:CGSize)->some View {
        if items.count == 1 {
            ZoomPage(source:preview(items[0],at:0),fill:fill,active:true,chrome:$chrome,trace:activeTrace)
                .frame(width:size.width,height:size.height)
        }else{
            ScrollView(.horizontal) {
                LazyHStack(spacing:0) {
                    ForEach(items.indices,id:\.self){offset in
                        Group {
                            if abs(offset-position)<=1 {
                                ZoomPage(source:preview(items[offset],at:offset),fill:fill,active:offset==position,chrome:$chrome,trace:activeTrace)
                            }else{Color.black}
                        }
                        .frame(width:size.width,height:size.height)
                        .id(offset)
                    }
                }.scrollTargetLayout()
            }
            .contentMargins(0,for:.scrollContent)
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id:page,anchor:.center)
            .scrollClipDisabled()
            .frame(width:size.width,height:size.height)
        }
    }

    private var gallery:some View {
        ZStack {
            GeometryReader { viewport in
                pages(in:viewport.size)
            }.ignoresSafeArea()
            if chrome {
                LinearGradient(stops:[
                    .init(color:.black.opacity(0.42),location:0),
                    .init(color:.clear,location:0.22),
                    .init(color:.clear,location:0.76),
                    .init(color:.black.opacity(0.52),location:1)],startPoint:.top,endPoint:.bottom)
                    .ignoresSafeArea().allowsHitTesting(false)
                VStack(spacing:0) {
                    header
                    Spacer(minLength:0)
                    actions
                }
                .padding(.horizontal,16).padding(.vertical,10)
                .zIndex(2)
                .transition(.opacity)
            }
        }
        .background(.black,ignoresSafeAreaEdges:.all)
        .statusBarHidden(!chrome).preferredColorScheme(.dark)
        .onChange(of:index){_,value in fill=false;RequestTrace.action("photo.page",trace:activeTrace,values:["index":String(value)])}
        .onChange(of:fill){_,flag in RequestTrace.action(flag ? "photo.fill":"photo.fit",trace:activeTrace)}
        .onChange(of:showOptions){_,flag in if flag {RequestTrace.action("photo.specifications",trace:activeTrace)}}
        .liveShare($liveShare)
        .sheet(isPresented:$showOptions){
            if let options {options(current)}
            else {SavedPhotoInfo(resource:current,preview:preview(current,at:position))}
        }
        .accessibilityAction(.escape){dismiss()}
    }

    private var header:some View {
        GlassEffectContainer(spacing:6) {
            HStack(spacing:6) {
                HStack(spacing:0) {
                    if !readOnly {
                        Button {
                            if chosen {picked.remove(current.id)} else {picked.insert(current.id)}
                            RequestTrace.action(chosen ? "photo.select":"photo.deselect",trace:activeTrace,values:["index":String(position)])
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label:{
                            ViewThatFits(in:.horizontal) {
                                HStack(spacing:7) {
                                    Image(systemName:chosen ? "checkmark.circle.fill":"circle")
                                    Text(selectionTitle).font(.subheadline.weight(.semibold))
                                }.fixedSize().padding(.horizontal,15)
                                Image(systemName:chosen ? "checkmark.circle.fill":"circle")
                            }
                        }
                        .buttonStyle(PhotoControlStyle(selected:chosen))
                        .accessibilityLabel(selectionTitle)
                        .accessibilityAddTraits(chosen ? .isSelected:[])
                        .accessibilityIdentifier("viewer.select")
                    }
                    Spacer(minLength:0)
                }.frame(minWidth:52,maxWidth:.infinity)
                Text("\(position+1) / \(items.count)")
                    .font(.subheadline.bold()).monospacedDigit().foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.65).shadow(radius:3)
                    .allowsHitTesting(false)
                HStack(spacing:0) {
                    Spacer(minLength:0)
                    Button {RequestTrace.action("photo.close",trace:activeTrace);dismiss()} label:{Image(systemName:"xmark").font(.title3.weight(.semibold))}
                        .buttonStyle(PhotoControlStyle())
                        .keyboardShortcut(.cancelAction)
                        .accessibilityLabel("关闭")
                        .accessibilityIdentifier("viewer.close")
                }.frame(minWidth:52,maxWidth:.infinity)
            }
        }
    }

    private var actions:some View {
        VStack(spacing:10) {
            if !current.motion.isEmpty {
                Label("长按播放",systemImage:"livephoto").font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white).shadow(radius:3).allowsHitTesting(false)
            }
            GlassEffectContainer(spacing:6) {
                HStack(spacing:12) {
                    Button {fill.toggle()}label:{
                        Image(systemName:fill ? "arrow.down.right.and.arrow.up.left":"arrow.up.left.and.arrow.down.right")
                    }.buttonStyle(PhotoControlStyle())
                        .accessibilityLabel(fill ? tr("完整显示"):tr("铺满屏幕"))
                        .accessibilityIdentifier("viewer.fit")
                    Button {showOptions=true} label:{
                        HStack(spacing:8) {
                            Image(systemName:options==nil ? "info.circle":"slider.horizontal.3")
                            quality
                        }.padding(.horizontal,15).padding(.vertical,5)
                    }.buttonStyle(PhotoControlStyle())
                        .accessibilityLabel(tr("图片规格")+" · "+detail)
                        .accessibilityIdentifier("viewer.quality")
                    if let url=current.urls.first {
                        if url.isFileURL && (current.kind == .live || !current.motion.isEmpty) {
                            Button {RequestTrace.action("photo.share_live",trace:activeTrace);liveShare=current} label:{Image(systemName:"square.and.arrow.up")}
                                .buttonStyle(PhotoControlStyle()).accessibilityLabel("分享实况照片").accessibilityIdentifier("viewer.share")
                        } else if url.isFileURL {
                            ShareLink(item:url){Image(systemName:"square.and.arrow.up")}
                                .buttonStyle(PhotoControlStyle()).accessibilityLabel("分享").accessibilityIdentifier("viewer.share")
                        } else {
                            CopyLinkButton(url:url,compact:true,glass:true,trace:activeTrace)
                        }
                    }
                }.frame(maxWidth:560)
            }
        }
    }

    private var quality:some View {
        Text(detail).font(.footnote.weight(.semibold).monospacedDigit())
            .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.75)
    }
}

private struct SavedPhotoInfo:View {
    let resource:Resource
    let preview:PreviewSource
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        NavigationStack {
            List {
                LabeledContent("分辨率",value:resource.resolution)
                if let url=resource.urls.first {
                    let format=resource.codec ?? PhotoVersion.format(url.pathExtension)
                    LabeledContent("文件格式",value:format+(resource.motion.isEmpty ? "":" + MOV"))
                }
                if !resource.motion.isEmpty,resource.motionMillis>0 {
                    LabeledContent("实况时长",value:String(format:"%.1f s",Double(resource.motionMillis)/1000))
                }
                LabeledContent("文件大小"){
                    PreviewFileSize(source:preview)
                }
            }.navigationTitle("图片规格").navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.confirmationAction){Button("完成"){dismiss()}}}
        }.presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
    }
}

private struct ZoomPage:View {
    let source:PreviewSource
    let fill:Bool
    let active:Bool
    @Binding var chrome:Bool
    let trace:UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var playback: PHLivePhoto?
    @State private var attempt = 0
    @State private var failed = false
    private struct LiveKey: Equatable {
        let source: PreviewSource
        let active: Bool
        let attempt: Int
    }

    private func toggleChrome() {
        withAnimation(reduceMotion ? nil:.easeInOut(duration:0.16)){chrome.toggle()}
    }
    var body:some View {
        GeometryReader { geo in
            PreviewPicture(source:source,full:active,trace:trace){ image in
                ZStack {
                    Image(uiImage:image).resizable().scaledToFill()
                        .frame(width:geo.size.width,height:geo.size.height).clipped()
                        .scaleEffect(1.18).blur(radius:28,opaque:true).brightness(-0.13)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    ZoomImage(image:image,fill:fill,live:active ? playback:nil,tap:toggleChrome)
                        #if DEBUG && targetEnvironment(simulator)
                        .onAppear {
                            if active && ProcessInfo.processInfo.arguments.contains("-TideUITest"){
                                try? Data([1]).write(to:URL.documentsDirectory.appendingPathComponent("gallery-ready"))
                            }
                        }
                        #endif
                    if active && failed && chrome {
                        Button("重新加载",systemImage:"arrow.clockwise"){attempt+=1}
                            .buttonStyle(PhotoControlStyle(inset:18))
                    }
                }
            }.frame(width:geo.size.width,height:geo.size.height).clipped().tint(.white)
        }
        .task(id:LiveKey(source:source,active:active,attempt:attempt)){
            playback=nil
            failed=false
            guard active,source.isLive else{return}
            let start=RequestTrace.now
            let live=await source.livePhoto(full:true)
            guard !Task.isCancelled else{return}
            playback=live
            failed=live==nil
            DiagnosticLog.record(live==nil ? .decodingError:.lookup,elapsedMS:RequestTrace.elapsed(start),trace:trace,fields:["stage":"photo.motion","outcome":live==nil ? "unavailable":"ready"])
        }
        .onDisappear{playback=nil}
    }
}
private struct ZoomImage:UIViewRepresentable {
    let image:UIImage
    let fill:Bool
    let live:PHLivePhoto?
    var tap:()->Void
    func makeUIView(context:Context)->Canvas {
        let v=Canvas()
        v.action=tap
        return v
    }
    func updateUIView(_ v:Canvas,context:Context){
        if v.picture.image !== image || v.fill != fill {
            v.replace(image,fill:fill)
        }
        v.action=tap
        v.setLive(live)
    }
    static func dismantleUIView(_ view:Canvas,coordinator:()){
        view.setLive(nil)
        view.action=nil
    }
    final class Canvas:UIScrollView,UIScrollViewDelegate {
        let picture=UIImageView()
        private var liveView:PHLivePhotoView?
        // Keep the native long press on the photo and the pinch/double tap
        // on its scroll view. The poster and motion then share one transform.
        func setLive(_ value:PHLivePhoto?){
            guard let value else {
                guard let view=liveView else{return}
                view.stopPlayback()
                view.livePhoto=nil
                view.removeFromSuperview()
                liveView=nil
                return
            }
            if liveView?.livePhoto === value {return}
            let view=liveView ?? PHLivePhotoView(frame:picture.bounds)
            view.autoresizingMask=[.flexibleWidth,.flexibleHeight]
            view.contentMode = .scaleAspectFit
            view.backgroundColor = .clear
            view.isMuted=false
            view.clipsToBounds=true
            view.livePhoto=value
            if liveView==nil {
                picture.addSubview(view)
                liveView=view
                if !UIAccessibility.isReduceMotionEnabled {
                    view.alpha=0
                    UIView.animate(withDuration:0.16,delay:0,options:.allowUserInteraction){view.alpha=1}
                }
            }
        }
        var fill=false
        var previous=CGSize.zero
        var action:(()->Void)?
        // A nil magnification follows the current fit/fill mode. Keep the user's
        // focal point in image coordinates, even if a wide window clips the pan range.
        private var magnification:CGFloat?
        private var focus=CGPoint(x:0.5,y:0.5)
        private var resizing=false
        private var preserveZoom=false
        func replace(_ image:UIImage,fill:Bool) {
            // A higher resolution can arrive while the user is pinching.
            preserveZoom=picture.image != nil && self.fill==fill
            picture.image=image
            self.fill=fill
            previous = .zero
            setNeedsLayout()
        }
        override init(frame:CGRect){
            super.init(frame:frame)
            delegate=self
            backgroundColor = .clear
            showsHorizontalScrollIndicator=false;showsVerticalScrollIndicator=false
            contentInsetAdjustmentBehavior = .never
            alwaysBounceVertical=false;alwaysBounceHorizontal=false
            picture.isUserInteractionEnabled=true
            delaysContentTouches=false
            addSubview(picture)
            let one=UITapGestureRecognizer(target:self,action:#selector(single))
            let two=UITapGestureRecognizer(target:self,action:#selector(doubleTap(_:)))
            two.numberOfTapsRequired=2;one.require(toFail:two)
            addGestureRecognizer(one);addGestureRecognizer(two)
        }
        required init?(coder:NSCoder){nil}
        @objc func single(){action?()}
        @objc func doubleTap(_ r:UITapGestureRecognizer){
            if zoomScale>minimumZoomScale+0.001 {setZoomScale(minimumZoomScale,animated:true);return}
            let p=r.location(in:picture)
            let scale=min(maximumZoomScale,minimumZoomScale*2.5)
            let size=CGSize(width:bounds.width/scale,height:bounds.height/scale)
            zoom(to:CGRect(x:p.x-size.width/2,y:p.y-size.height/2,width:size.width,height:size.height),animated:true)
        }
        override func layoutSubviews(){
            super.layoutSubviews()
            guard !resizing,previous != bounds.size,bounds.width>0,bounds.height>0,
                  let size=picture.image?.size,size.width>0,size.height>0 else{return}
            resizing=true
            defer {resizing=false}
            let reset=previous == .zero
            previous=bounds.size
            let x=bounds.width/size.width,y=bounds.height/size.height
            if reset {
                if !preserveZoom {
                    magnification=nil
                    focus=CGPoint(x:0.5,y:0.5)
                }
                preserveZoom=false
                minimumZoomScale=0.0001
                zoomScale=1
                picture.frame=CGRect(origin:.zero,size:size)
                liveView?.frame=picture.bounds
                contentSize=size
            }
            minimumZoomScale=min(minimumZoomScale,min(x,y))
            maximumZoomScale=max(5,max(x,y)*5)
            minimumZoomScale=min(x,y)
            let target=magnification.map{$0*minimumZoomScale} ?? (fill ? max(x,y):minimumZoomScale)
            zoomScale=min(maximumZoomScale,max(minimumZoomScale,target))
            centerContent()
            func offset(_ fraction:CGFloat,_ length:CGFloat,_ viewport:CGFloat)->CGFloat {
                if length<=viewport {return (length-viewport)/2}
                return min(length-viewport,max(0,fraction*length-viewport/2))
            }
            contentOffset=CGPoint(x:offset(focus.x,contentSize.width,bounds.width),
                                  y:offset(focus.y,contentSize.height,bounds.height))
        }
        private func rememberFocus(){
            guard !resizing,previous==bounds.size,contentSize.width>0,contentSize.height>0 else{return}
            focus=CGPoint(x:min(1,max(0,bounds.midX/contentSize.width)),
                          y:min(1,max(0,bounds.midY/contentSize.height)))
        }
        func centerContent(){
            let x=max(0,(bounds.width-contentSize.width)/2),y=max(0,(bounds.height-contentSize.height)/2)
            contentInset=UIEdgeInsets(top:y,left:x,bottom:y,right:x)
        }
        func viewForZooming(in scrollView:UIScrollView)->UIView?{picture}
        func scrollViewDidScroll(_ scrollView:UIScrollView){
            if isDragging || isDecelerating || isZooming {rememberFocus()}
        }
        func scrollViewDidZoom(_ scrollView:UIScrollView){
            guard !resizing,previous==bounds.size,minimumZoomScale>0 else{return}
            centerContent()
            magnification=max(1,zoomScale/minimumZoomScale)
            rememberFocus()
        }
        func scrollViewDidEndZooming(_ scrollView:UIScrollView,with view:UIView?,atScale scale:CGFloat){
            rememberFocus()
        }
    }
}
