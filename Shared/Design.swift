import SwiftUI
import UIKit
import ImageIO

extension Color {
    static func adaptive(_ day:UInt32,_ night:UInt32)->Color {
        Color(uiColor:UIColor { traits in
            let c=traits.userInterfaceStyle == .dark ? night:day
            return UIColor(red:CGFloat(c>>16)/255,green:CGFloat((c>>8)&255)/255,blue:CGFloat(c&255)/255,alpha:1)
        })
    }
    static let tide=adaptive(0x37677F,0xACCDDC)
    // Accent text sits on a card, while the switch track sits under a white thumb.
    static let switchTrack=adaptive(0x007DBA,0x008FC5)
    static let strongSwitchTrack=adaptive(0x006899,0x007DBA)
    static let canvas=adaptive(0xF4F6F9,0x0F131A)
    static let surface=adaptive(0xFFFFFF,0x1C232C)
    static let well=adaptive(0xF0F4F7,0x29323D)
    static let action=adaptive(0xDDEBF2,0x354957)
    static let onAction=adaptive(0x21495F,0xD4EFFA)
    static let downloadComplete=adaptive(0x1D684F,0x8ADCB7)
}
struct TideToggle:View {
    let title:LocalizedStringKey
    @Binding var isOn:Bool
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    init(_ title:LocalizedStringKey,isOn:Binding<Bool>){
        self.title=title
        self._isOn=isOn
    }
    var body:some View {
        Toggle(isOn:$isOn) {
            HStack(spacing:8) {
                Text(title)
                if differentiate || contrast == .increased {
                    Spacer(minLength:0)
                    Text(isOn ? tr("已开启"):tr("已关闭"))
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .toggleStyle(.switch)
        .tint(contrast == .increased ? Color.strongSwitchTrack:Color.switchTrack)
    }
}
struct TideBackground:View {
    var body:some View { Color.canvas.ignoresSafeArea() }
}
extension View {
    func panel()->some View {
        padding(18).background(Color.surface,in:.rect(cornerRadius:24))
    }
}
struct SiteBadge:View {
    let site:Site
    var glyph:String {
        switch site {
        case .red:return "book.closed"
        case .bili:return "play.tv"
        case .douyin:return "music.note"
        case .weibo:return "antenna.radiowaves.left.and.right"
        case .youtube:return "play.rectangle"
        case .web:return "globe"
        }
    }
    var body:some View {
        Image(systemName:glyph).font(.title3.weight(.medium)).foregroundStyle(Color.tide)
            .frame(width:36,height:36).accessibilityHidden(true)
    }
}

actor ImagePipeline {
    static let shared=ImagePipeline()
    private let cache=NSCache<NSString,UIImage>()
    private var flights=[String:Task<UIImage?,Never>]()
    private let network:URLSession
    init(){
        #if MAIN_APP
        cache.totalCostLimit=64*1024*1024
        #else
        cache.totalCostLimit=16*1024*1024
        #endif
        let config=URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost=4
        config.timeoutIntervalForRequest=12
        network=URLSession(configuration:config)
    }
    func purge(){
        cache.removeAllObjects()
        for t in flights.values {t.cancel()}
        flights.removeAll()
    }
    func cached(_ url:URL,pixels:Int)->UIImage? {
        cache.object(forKey:(url.absoluteString+"#"+String(pixels)) as NSString)
    }
    func load(_ url:URL,site:Site,pixels:Int)async->UIImage? {
        let key=url.absoluteString+"#"+String(pixels)
        if let value=cache.object(forKey:key as NSString){return value}
        if let task=flights[key]{return await task.value}
        let connection=network
        let task=Task.detached(priority:.utility){() -> UIImage? in
            do {
                let source:CGImageSource?
                var temporary:URL?
                defer {if let url=temporary {try? FileManager.default.removeItem(at:url)}}
                if url.isFileURL {source=CGImageSourceCreateWithURL(url as CFURL,nil)}
                else {
                    let (file,response)=try await connection.download(for:Resolver.request(url,site:site))
                    temporary=file
                    guard let http=response as? HTTPURLResponse,(200...299).contains(http.statusCode) else{return nil}
                    source=CGImageSourceCreateWithURL(file as CFURL,nil)
                }
                guard let source=source else{return nil}
                if !url.isFileURL {PhotoInspector.remember(source,for:url)}
                let options:[CFString:Any]=[kCGImageSourceCreateThumbnailFromImageAlways:true,
                    kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceShouldCacheImmediately:true,
                    kCGImageSourceThumbnailMaxPixelSize:pixels]
                guard let thumb=CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary) else{return nil}
                return UIImage(cgImage:thumb)
            } catch {return nil}
        }
        flights[key]=task
        let img=await task.value
        flights[key]=nil
        if let img=img,let cg=img.cgImage{cache.setObject(img,forKey:key as NSString,cost:cg.bytesPerRow*cg.height)}
        return img
    }
    func fetch(_ urls:[URL],site:Site,full:Bool)async->UIImage? {
        var seen=Set<URL>()
        for url in urls where seen.insert(url).inserted {
            let retries=RetryPolicy.count(Space.defaults.object(forKey:"retries") as? Int ?? 2)
            for n in 0...retries {
                if Task.isCancelled {return nil}
                if let result=await load(url,site:site,pixels:full ? 2880:640){return result}
                if n<retries {try? await Task.sleep(for:.milliseconds(300*(n+1)))}
            }
        }
        return nil
    }
}
struct Thumb:View {
    let url:URL?
    let site:Site
    var fallback:URL?=nil
    @State private var image:UIImage?
    @State private var failed=false
    var body:some View {
        Color.well.overlay {
            if let image=image {Image(uiImage:image).resizable().scaledToFill()}
            else if failed || url==nil {SiteBadge(site:site)}
            else {ProgressView()}
        }.clipped().task(id:url) {
            image=nil;failed=false
            let img=await ImagePipeline.shared.fetch([url,fallback].compactMap{$0},site:site,full:false)
            guard !Task.isCancelled else{return}
            image=img;failed=img==nil
        }
    }
}
struct AuthorAvatar:View {
    let post:Post
    @State private var image:UIImage?
    var body:some View {
        ZStack {
            Circle().fill(Color.secondary.opacity(0.12))
            if let image=image {Image(uiImage:image).resizable().scaledToFill()}
            else {Image(systemName:"person.fill").foregroundStyle(.secondary)}
        }
        .frame(width:40,height:40).clipShape(.circle).accessibilityHidden(true)
        .task(id:post.id){
            image=nil
            var icons=[URL]()
            if let u=post.avatar {icons.append(u)}
            if let siteURL=post.site.ref?.address ?? post.source.absoluteString.address,
               let icon=URL(string:"/favicon.ico",relativeTo:siteURL)?.absoluteURL {icons.append(icon)}
            for u in icons {
                guard !Task.isCancelled else{return}
                if let result=await ImagePipeline.shared.load(u,site:post.site,pixels:120){
                    if !Task.isCancelled {image=result}
                    break
                }
            }
        }
    }
}
