import Foundation

struct HistoryItem:Codable,Identifiable {
    var url:URL
    var title:String
    var site:Site
    var summary:String
    var thumb:URL?
    var date=Date()
    var id:String {url.absoluteString}
    init(_ post:Post) {
        url=post.source;title=post.title;site=post.site;summary=post.summary;thumb=post.cover
    }
    init(_ t:Transfer) {
        url=t.source ?? t.resultURL
        title=t.title;site=t.site;date=t.created
        thumb=t.asset.kind == .video ? t.asset.preview:t.resultURL
        summary=t.asset.kind == .live ? tr("实况照片"):t.asset.kind == .video ? tr("视频"):tr("图片")
        summary += " · "+t.asset.resolution
    }
    static var path:URL {Space.root.appendingPathComponent("history.json")}
    static func load()->[HistoryItem] {
        guard let bytes=try? Data(contentsOf:path) else{return []}
        return (try? JSONDecoder().decode([HistoryItem].self,from:bytes)) ?? []
    }
    static func write(_ items:[HistoryItem]){
        try? JSONEncoder().encode(Array(items.prefix(60))).write(to:path,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
    }
    static func record(_ post:Post){
        let item=HistoryItem(post)
        write([item]+load().filter{$0.url != item.url})
    }
    static func remove(_ item:HistoryItem){write(load().filter{$0.id != item.id})}
}
