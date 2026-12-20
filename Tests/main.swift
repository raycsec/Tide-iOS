import Foundation
let url=URL(string:"https://www.xiaohongshu.com/explore/test")!
func page(_ s:String)->Resolver.Page { .init(url:url,body:s) }
precondition(Resolver.link("这一篇 https://xhslink.com/o/AbcX13 复制后打开")?.lastPathComponent=="AbcX13")
precondition(Resolver.link("https://127.0.0.1/a") == nil)
precondition(Site.detect(URL(string:"https://xhslink.com.invalid/test")!) == .web)
let red=Resolver.red(page(#"""
window.__INITIAL_STATE__={"noteData":{"data":{"noteData":{"desc":"文本}","title":"示例","x":undefined,"imageList":[{"fileId":"demo/abc","width":2500,"height":1395}],"video":{"media":{"stream":{"h264":[{"masterUrl":"https://media.example.com/v.mp4","width":720,"height":1280}]}}}}}}};
"""#))!
precondition(red.images.count==1 && red.videos.count==1)
let live=Resolver.red(page(#"__INITIAL_STATE__={"noteData":{"data":{"noteData":{"desc":"实况","imageList":[{"fileId":"live/example","livePhoto":true,"stream":{"h264":[{"masterUrl":"https://media.example.com/live.mp4","height":1080,"width":1920}]}}]}}}}"#))!
precondition(live.images[0].motion.first?.lastPathComponent=="live.mp4" && live.videos.isEmpty)
let small=red.images[0].formatted(edge:1080,q:90)
precondition(small.w==1080 && small.h==603 && small.urls[0].absoluteString.hasSuffix("/q/90"))
let dy=Resolver.douyin(page(#"_ROUTER_DATA = {"loaderData":{"foo":{"videoInfoRes":{"item_list":[{"desc":"分享内容","aweme_id":"102","video":{"play_addr":{"url_list":["https://example.com/v.mp4"]},"width":720,"height":1280}}]}}}}"#))!
precondition(dy.videos[0].w==720)
let bili=Resolver.biliPost(url:url,info:["title":"测试"],play:["dash":["video":[["baseUrl":"https://media.example.com/clip.m4s","width":1920,"height":1080,"codecs":"avc1"]],"audio":[["base_url":"https://media.example.com/sound.m4s","codecs":"mp4a"]]]])
precondition(bili.videos.first?.audio.count==1 && bili.videos[0].w==1920)
let high=Resolver.biliPost(url:url,info:[:],play:["dash":["video":[["id":126,"codecs":"dvh1","width":3840,"height":2160,"baseUrl":"https://media.example.com/dolby.m4s"]],"flac":["audio":["id":30251,"baseUrl":"https://media.example.com/hires.m4s"]]]])
precondition(high.videos[0].quality.contains("杜比视界") && high.videos[0].sounds[0].title.contains("Hi-Res"))
let weibo=Resolver.weibo(["pics":[["large":["url":"https://img.example.com/photo.jpg"]]]],url:url)
precondition(weibo?.images.count==1)
let gallery=Resolver.weiboPage(page(#"<script>["{\"pics\":[{\"url\":\"https://wx1.sinaimg.cn/cmw960/example.jpg\"}]}"]</script>"#))
precondition(gallery?.images.first?.urls.first?.absoluteString=="https://wx1.sinaimg.cn/large/example.jpg")
let duration=Resolver.red(page(#"__INITIAL_STATE__={"noteData":{"data":{"noteData":{"desc":"多张实况","imageList":[{"fileId":"live/001","stream":{"h264":[{"masterUrl":"https://media.example.com/first.mp4","duration":6000}]}},{"fileId":"live/002","stream":{"h264":[{"masterUrl":"https://media.example.com/second.mp4","duration":2207}]}}]}}}}"#))
precondition(duration?.images.map(\.motionMillis)==[6000,2207] && duration?.images.last?.motion.first?.lastPathComponent=="second.mp4")
let post=Resolver.generic(page(#"<meta content="Title" property="og:title"><meta property="og:image" content="/test.png"><video src="https://media.example.com/clip.mp4"></video>"#),site:.web)
precondition(post.title=="Title" && post.images.count==1 && post.videos.count==1)
print("PASS: share text, image resize, XHS, Douyin, Bilibili DASH, Weibo, HTML video and image")
func linkTask(_ host:String)->String {
    let raw:[String:Any]=["version":1,"title":"配对测试","retries":2,"items":[["index":2,"kind":"live","url":"https://ci.xiaohongshu.com/demo","motion":["https://"+host+"/demo.mp4"],"duration":6000]]]
    return try! JSONSerialization.data(withJSONObject:raw).base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
}
let bridge=try! LiveImport.parse(linkTask("sns-video-v3.xhscdn.com")).assets()
precondition(bridge.count==1 && bridge[0].kind == .live && bridge[0].motionMillis==6000)
precondition((try? LiveImport.parse(linkTask("sns-video-v3.xhscdn.com.invalid"))) == nil)
print("PASS: native Live Photo handoff validation")
func checkParts() throws {
    let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:dir)}
    for lanes in [2,4,6,8] {
        var plan=SegmentPlan.layout(8*1024*1024+143,lanes:lanes,validator:"strong")!
        var source=Data()
        for i in plan.pieces.indices {
            let data=Data(repeating:UInt8(i+11),count:Int(plan.pieces[i].count))
            try data.write(to:dir.appendingPathComponent("part-\(i)"))
            source.append(data)
            plan.pieces[i].done=true
        }
        let out=dir.appendingPathComponent("completed.mp4")
        try plan.concatenate(at:dir,output:out)
        let merged=try Data(contentsOf:out)
        precondition(source==merged && Int64(merged.count)==plan.total)
    }
}
try checkParts()
print("PASS: 2/4/6/8-way segment recombination")
