import SwiftUI
import UIKit

struct CopyLinkButton:View {
    let url:URL
    var compact=false
    var plain=false
    @State private var copied=false
    @State private var reset:Task<Void,Never>?
    var body:some View {
        Button {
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
                if !compact {Text(copied ? tr("已复制"):tr("复制链接")).lineLimit(1).minimumScaleFactor(0.75)}
            }
            .font(.subheadline.weight(.semibold))
            .frame(minWidth:compact ? 44:0,minHeight:44)
            .foregroundStyle(plain ? Color.white:Color.tide)
            .contentShape(.rect)
        }.buttonStyle(.plain).accessibilityLabel(copied ? tr("已复制"):tr("复制链接"))
        .onDisappear{reset?.cancel();copied=false}
    }
}
struct PhotoViewer:View {
    let items:[Resource]
    let site:Site
    @Binding var index:Int
    @Binding var picked:Set<UUID>
    var readOnly=false
    var options:((Resource)->PhotoOptions)?=nil
    @State private var liveShare:Resource?
    @State private var showOptions=false
    @Environment(\.dismiss) private var dismiss
    @State private var fill=false
    @State private var chrome=true
    private var current:Resource {items[index]}
    private var chosen:Bool {picked.contains(current.id)}
    var body:some View {
        ZStack {
            TabView(selection:$index) {
                ForEach(Array(items.enumerated()),id:\.element.id){i,item in
                    ZoomPage(resource:item,site:site,fill:fill,chrome:$chrome).tag(i)
                }
            }.tabViewStyle(.page(indexDisplayMode:.never)).ignoresSafeArea()
            if chrome {
                LinearGradient(stops:[
                    .init(color:.black.opacity(0.5),location:0),
                    .init(color:.clear,location:0.22),
                    .init(color:.clear,location:0.76),
                    .init(color:.black.opacity(0.68),location:1)],startPoint:.top,endPoint:.bottom)
                    .ignoresSafeArea().allowsHitTesting(false)
                VStack(spacing:8) {
                    HStack {
                        if !readOnly {Button {
                            if chosen {picked.remove(current.id)}else{picked.insert(current.id)}
                        } label:{
                            Label(chosen ? tr("已选"):tr("选择"),systemImage:chosen ? "checkmark.circle.fill":"circle")
                                .font(.subheadline.weight(.semibold)).padding(.horizontal,12).frame(minHeight:44)
                        }.foregroundStyle(chosen ? Color.onAction:Color.white)
                        .background(chosen ? Color.action:Color.black.opacity(0.45),in:.capsule)}
                        Spacer()
                        Button {dismiss()}label:{Image(systemName:"xmark").font(.headline).frame(width:44,height:44)}
                            .background(.black.opacity(0.45),in:.circle).accessibilityLabel("关闭")
                    }.overlay{Text("\(index+1) / \(items.count)").font(.subheadline.bold()).monospacedDigit().shadow(radius:3)}
                    Spacer()
                    if options != nil {
                        Button {showOptions=true} label:{
                            Label(current.quality,systemImage:"slider.horizontal.3")
                                .lineLimit(1).minimumScaleFactor(0.7)
                                .padding(.horizontal,14).frame(minHeight:44)
                        }.font(.footnote.monospacedDigit()).background(.black.opacity(0.48),in:.capsule)
                    } else {
                        Text(current.quality).font(.footnote.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7).shadow(radius:3)
                    }
                    HStack(spacing:12) {
                        Button {fill.toggle()}label:{
                            Image(systemName:fill ? "arrow.down.right.and.arrow.up.left":"arrow.up.left.and.arrow.down.right").frame(width:44,height:44)
                        }.accessibilityLabel(fill ? tr("完整显示"):tr("铺满屏幕"))
                        if !current.motion.isEmpty {
                            Label("长按播放",systemImage:"livephoto").font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        if let u=current.urls.first {
                            if u.isFileURL && (current.kind == .live || !current.motion.isEmpty) {
                                Button {liveShare=current} label:{
                                    Image(systemName:"square.and.arrow.up").frame(width:44,height:44)
                                }.accessibilityLabel("分享实况照片")
                            }else if u.isFileURL {ShareLink(item:u){Image(systemName:"square.and.arrow.up").frame(width:44,height:44)}}
                            else {CopyLinkButton(url:u,compact:current.motion.first != nil,plain:true)}
                        }
                    }.padding(.horizontal,10).padding(.vertical,3).background(.black.opacity(0.48),in:.capsule)
                }.buttonStyle(.plain).foregroundStyle(.white).padding(.horizontal,16).padding(.vertical,9)
            }
        }
        .background(.black,ignoresSafeAreaEdges:.all)
        .statusBarHidden(!chrome).preferredColorScheme(.dark)
        .onChange(of:index){_,_ in fill=false}
        .liveShare($liveShare)
        .sheet(isPresented:$showOptions){if let options {options(current)}}
    }
}
private struct ZoomPage:View {
    let resource:Resource
    let site:Site
    let fill:Bool
    @Binding var chrome:Bool
    @State private var thumb:UIImage?
    @State private var photo:UIImage?
    @State private var failed=false
    @State private var revision=0
    var body:some View {
        GeometryReader { geo in
            ZStack {
                if let low=thumb ?? photo {
                    Image(uiImage:low).resizable().scaledToFill()
                        .frame(width:geo.size.width,height:geo.size.height).clipped()
                        .scaleEffect(1.18).blur(radius:28,opaque:true).brightness(-0.13)
                    ZoomImage(image:photo ?? low,fill:fill){withAnimation(.easeInOut(duration:0.16)){chrome.toggle()}}
                        .overlay{
                            if !resource.motion.isEmpty {
                                LiveLayer(item:resource,site:site,fill:fill,full:true)
                                    .simultaneousGesture(TapGesture().onEnded{withAnimation{chrome.toggle()}})
                            }
                        }
                }
                if failed {
                    Button("重新加载",systemImage:"arrow.clockwise"){revision+=1}.buttonStyle(.glass)
                }else if photo==nil {ProgressView().tint(.white).allowsHitTesting(false)}
            }.frame(width:geo.size.width,height:geo.size.height).clipped()
        }.ignoresSafeArea()
        .task(id:String(revision)+(resource.urls.first?.absoluteString ?? "")){
            failed=false
            async let large=ImagePipeline.shared.fetch(resource.urls,site:site,full:true)
            if let u=resource.preview,u != resource.urls.first {
                let t=await ImagePipeline.shared.load(u,site:site,pixels:640)
                if !Task.isCancelled {thumb=t}
            }
            let received=await large
            guard !Task.isCancelled else{return}
            photo=received;failed=received==nil
        }
    }
}
private struct ZoomImage:UIViewRepresentable {
    let image:UIImage
    let fill:Bool
    var tap:()->Void
    func makeUIView(context:Context)->Canvas {
        let v=Canvas()
        v.action=tap
        return v
    }
    func updateUIView(_ v:Canvas,context:Context){
        if v.picture.image !== image || v.fill != fill {
            v.picture.image=image;v.fill=fill;v.previous = .zero;v.setNeedsLayout()
        }
    }
    final class Canvas:UIScrollView,UIScrollViewDelegate {
        let picture=UIImageView()
        var fill=false
        var previous=CGSize.zero
        var action:(()->Void)?
        // A nil magnification follows the current fit/fill mode. Keep the user's
        // focal point in image coordinates, even if a wide window clips the pan range.
        private var magnification:CGFloat?
        private var focus=CGPoint(x:0.5,y:0.5)
        private var resizing=false
        override init(frame:CGRect){
            super.init(frame:frame)
            delegate=self
            backgroundColor = .clear
            showsHorizontalScrollIndicator=false;showsVerticalScrollIndicator=false
            contentInsetAdjustmentBehavior = .never
            alwaysBounceVertical=false;alwaysBounceHorizontal=false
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
                magnification=nil
                focus=CGPoint(x:0.5,y:0.5)
                minimumZoomScale=0.0001
                zoomScale=1
                picture.frame=CGRect(origin:.zero,size:size)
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
