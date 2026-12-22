import Foundation
let url=URL(string:"https://www.xiaohongshu.com/explore/test")!
func page(_ s:String)->Resolver.Page { .init(url:url,body:s) }
precondition(Resolver.link("这一篇 https://xhslink.com/o/AbcX13 复制后打开")?.lastPathComponent=="AbcX13")
precondition(Resolver.link("这篇 xhslink.cn/o/AaBb09 复制文字")?.absoluteString=="https://xhslink.cn/o/AaBb09")
precondition(Site.detect(URL(string:"https://xhslink.cn/o/AaBb09")!) == .red)
precondition(Site.detect(URL(string:"https://xhslink.cn.invalid/o/AaBb09")!) == .web)
precondition(Resolver.link("https://127.0.0.1/a") == nil)
precondition(Site.detect(URL(string:"https://xhslink.com.invalid/test")!) == .web)
let red=Resolver.red(page(#"""
window.__INITIAL_STATE__={"noteData":{"data":{"noteData":{"desc":"文本}","title":"示例","x":undefined,"imageList":[{"fileId":"demo/abc","width":2500,"height":1395}],"video":{"media":{"stream":{"h264":[{"masterUrl":"https://media.example.com/v.mp4","width":720,"height":1280}]}}}}}}};
"""#))!
precondition(red.images.count==1 && red.videos.count==1)
let live=Resolver.red(page(#"__INITIAL_STATE__={"noteData":{"data":{"noteData":{"desc":"实况","imageList":[{"fileId":"live/example","livePhoto":true,"stream":{"h264":[{"masterUrl":"https://media.example.com/live.mp4","height":1080,"width":1920}]}}]}}}}"#))!
precondition(live.images[0].motion.first?.lastPathComponent=="live.mp4" && live.videos.isEmpty)
precondition(red.images[0].urls.map(\.absoluteString)==["https://sns-img-bd.xhscdn.com/demo/abc"])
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
print("PASS: share text, byte-preserving source selection, XHS, Douyin, Bilibili DASH, Weibo, HTML video and image")
let actionLive=ShortcutMedia.select(live,kind:"live",videoLimit:0)
precondition(actionLive.count==1 && actionLive.first?.kind == .live && actionLive[0].motion.first?.lastPathComponent=="live.mp4")
precondition(ShortcutMedia.select(live,kind:"images",videoLimit:0).isEmpty)
precondition(ShortcutMedia.select(red,kind:"all",videoLimit:0).count==2)
let actionCaption=try ShortcutMedia.text(red,field:"caption")
let actionData=try ShortcutMedia.text(live,field:"json")
precondition(actionCaption.contains("示例") && actionData.contains("live.mp4"))
print("PASS: native shortcut outputs, independent still, movie and Live Photo selection")
func checkParts() throws {
    precondition(SegmentPlan.isCompleteRange("bytes 0-15/16",length:16))
    precondition(SegmentPlan.isCompleteRange("Bytes 0-0/1",length:1))
    let invalid:[String?]=[nil,"","bytes 1-15/16","bytes 0-8/16","bytes 0-15/32","bytes 0-15/*","items 0-15/16","bytes 0-15/16,0-15/16"]
    for header in invalid {precondition(!SegmentPlan.isCompleteRange(header,length:16))}
    precondition(!SegmentPlan.isCompleteRange("bytes 0-15/16",length:0))
    print("PASS: reject truncated or unverifiable non-segmented HTTP 206 responses")
    let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:dir)}
    precondition(SegmentPlan.layout(8*1024*1024+143,lanes:1,validator:"strong")==nil)
    for lanes in 2...8 {
        var plan=SegmentPlan.layout(8*1024*1024+143,lanes:lanes,validator:"strong")!
        var source=Data()
        for i in plan.pieces.indices {
            let data=Data(repeating:UInt8(i+11),count:Int(plan.pieces[i].count))
            try data.write(to:dir.appendingPathComponent("part-\(i)"))
            source.append(data)
            plan.pieces[i].done=true
        }
        var paused=plan
        paused.pieces[1].done=false
        paused.pieces[1].bytes=47
        let recovered=paused.validatedForResume(at:dir)
        precondition(recovered?.remaining==[1] && recovered?.pieces[1].bytes==0)
        precondition(recovered?.savedBytes==plan.total-plan.pieces[1].count)
        var malformed=paused
        malformed.validator=""
        precondition(malformed.validatedForResume(at:dir)==nil)
        let out=dir.appendingPathComponent("completed.mp4")
        try plan.concatenate(at:dir,output:out)
        let merged=try Data(contentsOf:out)
        precondition(source==merged && Int64(merged.count)==plan.total)
        let first=dir.appendingPathComponent("part-0")
        try Data([0]).write(to:first)
        precondition(paused.validatedForResume(at:dir)==nil)
        try FileManager.default.removeItem(at:first)
        precondition(paused.validatedForResume(at:dir)==nil)
    }
    print("PASS: segment restart reuses verified parts, rejects missing or truncated parts")
}
try checkParts()
func checkForegroundRanges()throws {
    let url=URL(string:"https://media.example.org/ranges/v1.mp4")!
    let length=Int64(8*1024*1024+143)
    func response(_ code:Int=206,tag:String="\"revision-9\"",length:String="1",encoding:String="identity")->HTTPURLResponse {
        HTTPURLResponse(url:url,statusCode:code,httpVersion:nil,headerFields:[
            "Content-Range":"bytes 0-0/8388751","Content-Length":length,"Content-Encoding":encoding,"ETag":tag])!
    }
    precondition(!SizeHeader.recordRange(response(200),for:url))
    precondition(!SizeHeader.recordRange(response(206,tag:"W/\"weak\""),for:url))
    precondition(!SizeHeader.recordRange(response(206,length:"2"),for:url))
    precondition(!SizeHeader.recordRange(response(206,encoding:"gzip"),for:url))
    precondition(SizeHeader.rangeProof(url)==nil)
    precondition(SizeHeader.recordRange(response(),for:url))
    guard let proof=SizeHeader.rangeProof(url),proof.length==length,proof.validator=="\"revision-9\"" else{fatalError("No confirmed version")}
    SizeHeader.invalidateRange(url)
    precondition(SizeHeader.rangeProof(url)==nil)
    let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:dir)}
    for n in 2...8 {
        guard var plan=SegmentPlan.foreground(length,lanes:n,validator:proof.validator) else{fatalError("Missing ranges")}
        precondition(plan.lanes==n && plan.savedBytes==0 && plan.remaining==Array(0..<n))
        var payload=Data()
        for i in plan.pieces.indices.reversed(){
            let data=Data(repeating:UInt8(i+13),count:Int(plan.pieces[i].count))
            try data.write(to:dir.appendingPathComponent("part-\(i)"))
            payload.insert(contentsOf:data,at:0)
            if i==0 {
                let restored=try JSONDecoder().decode(SegmentPlan.self,from:JSONEncoder().encode(plan))
                precondition(restored.validatedForResume(at:dir)?.remaining==[0])
            }
            plan.pieces[i].done=true
        }
        let out=dir.appendingPathComponent("full.mp4")
        try plan.concatenate(at:dir,output:out)
        let result=try Data(contentsOf:out)
        precondition(payload==result && result.count==Int(length))
    }
    print("PASS: preflight validates one-byte responses, preserves out-of-order foreground segments and reassembles 2-8 lanes")
}
try checkForegroundRanges()
print("PASS: single lane, 2 through 8-way segment recombination")
let yt=URL(string:"https://youtu.be/aaaaaaaaaaa")!
precondition(YouTubeSource.canonical(yt)?.absoluteString=="https://www.youtube.com/watch?v=aaaaaaaaaaa")
let testVideo=try YouTubeSource.extract(.init(url:yt,body:#"ytInitialPlayerResponse = {"playabilityStatus":{"status":"OK"},"videoDetails":{"title":"Demo"},"streamingData":{"formats":[{"url":"https://r1.googlevideo.com/sample","mimeType":"video/mp4","fps":30,"width":1280,"height":720},{"signatureCipher":"unused","mimeType":"video/mp4","fps":120}],"adaptiveFormats":[{"url":"https://r1.googlevideo.com/picture","mimeType":"video/mp4","fps":60,"width":1920,"height":1080},{"url":"https://r1.googlevideo.com/sound","mimeType":"audio/mp4"}]}}"#))
precondition(testVideo.videos.count==2 && testVideo.videos.last?.fps==60 && testVideo.videos.last?.audio.count==1)
let formats:[Object]=["30000/1001","60","120"].map{["width":1920,"height":1080,"frameRate":$0,"baseUrl":"https://media.example.com/movie.mp4","codecs":"avc1"]}
let allTracks=Resolver.biliPost(url:url,info:[:],play:["dash":["video":formats]])
precondition(allTracks.videos.count==3 && allTracks.videos.contains{$0.fpsLabel=="29.97 fps"})
let rangeHTTP=HTTPURLResponse(url:url,statusCode:206,httpVersion:nil,headerFields:["Content-Range":"bytes 0-0/8712345","Content-Length":"1"])!
precondition(SizeHeader.length(rangeHTTP)==8712345)
let jsonSource=ExpandedWeb.extract(page(#"<script type="application/ld+json">{"@type":"VideoObject","contentUrl":"https://media.example.com/film.mp4","name":"Test","fps":24}</script><img srcset="/first.jpg 360w, /second.jpg 2000w">"#),site:.web)
precondition(jsonSource.videos.count==1 && jsonSource.videos.first?.fps==24 && jsonSource.images.first?.urls.first?.lastPathComponent=="second.jpg")
print("PASS: direct YouTube, DASH, format identity, frame rates, byte ranges and generic web media")
let pictures=ExpandedWeb.extract(page(#"<picture><source type="image/webp" srcset="/wide.webp 2200w, /small.webp 480w"><img src="/original.png" srcset="/large.jpg 2048w, /small.jpg 720w"></picture>"#),site:.web)
precondition(pictures.images.count==1 && pictures.images[0].urls.count==5)
let redSizes=Resolver.red(page(#"__INITIAL_STATE__={"noteData":{"data":{"noteData":{"desc":"示例","imageList":[{"fileId":"demo/123","url":"https://example.org/image.jpg","infoList":[{"url":"https://example.org/image.jpg"},{"url":"https://example.org/image.webp"}]}]}}}}"#))
precondition(redSizes?.images.count==1 && redSizes?.images.first?.urls.count==3)
print("PASS: native image alternatives grouped by photo")
let shortened=Resolver.link("短链接 youtu.be/aaaaaaaaaaa?si=test 分享")
precondition(shortened?.host=="youtu.be")
precondition(Resolver.link("https://example.com/?x=youtu.be/aaaaaaaaaaa")?.host=="example.com")
let restricted=try YouTubeSource.extract(.init(url:yt,body:#"ytInitialPlayerResponse = {"playabilityStatus":{"status":"LOGIN_REQUIRED"}}"#))
precondition(restricted.videos.isEmpty && restricted.warning != nil)
let sizeURL=URL(string:"https://media.example.com/size.mp4")!
SizeHeader.record(sizeURL,metadata:["contentLength":"8475832"])
precondition(SizeHeader.declared(sizeURL)==8475832)
let badRange=HTTPURLResponse(url:url,statusCode:206,httpVersion:nil,headerFields:["Content-Range":"bytes 0-0/*","Content-Length":"1"])!
precondition(SizeHeader.length(badRange)==nil)
let errorHTML=HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"text/html","Content-Length":"312"])!
precondition(SizeHeader.length(errorHTML)==nil)
print("PASS: short links, declared length, incomplete headers, restricted pages")
try verifyJPEGPair()
precondition(AccountCheck.read(.bili,["data":["isLogin":true]]) == .signedIn)
precondition(AccountCheck.read(.bili,["code":-101]) == .expired)
precondition(RedSite.result("member",at:RedSite.entry) == .signedIn)
precondition(RedSite.result("guest",at:RedSite.entry) == .guest)
precondition(RedSite.result("challenge",at:RedSite.entry) == .challenge)
precondition(RedSite.result("unknown",at:RedSite.entry) == .confirmWeb)
for site in ["http://www.xiaohongshu.com","https://xiaohongshu.com.invalid","https://www.rednote.com.invalid","https://www.xiaohongshu.com.cn","https://www.xiaohongshu.com:1234","https://xhslink.com/"] {
    precondition(RedSite.result("member",at:URL(string:site)!) == .foreignHost)
}
precondition(RedSite.result("member",at:RedSite.international) == .signedIn)
precondition(Site.detect(RedSite.international) == .red && Site.detect(RedSite.domestic) == .red)
precondition(RedSite.family(".rednote.com") != RedSite.family(".xiaohongshu.com"))
precondition(Resolver.link("文字 www.rednote.com/explore/post")?.host=="www.rednote.com")
print("PASS: domestic and international website origins and login states")
precondition(AccountCheck.read(.douyin,["status_code":0,"user":["uid":"123"]]) == .signedIn)
precondition(AccountCheck.read(.weibo,[:]) == .uncertain)
print("PASS: account validation states")

let sixteenk=Resource(kind:.video,urls:[url],w:15360,h:8640,fps:50)
let lower=Resource(kind:.video,urls:[url],w:1080,h:1920,fps:24000.0/1001)
let faster=Resource(kind:.video,urls:[url],w:1080,h:1920,fps:60000.0/1001)
let tracks=[lower,Resource(kind:.video,urls:[url]),sixteenk,faster]
precondition(VideoProfile.index(tracks,limit:0)==2 && VideoProfile.index(tracks,limit:8640)==2)
precondition(VideoProfile.index(tracks,limit:2160)==3 && VideoProfile.index(tracks,limit:480)==3)
precondition(lower.fpsLabel=="23.976 fps" && faster.fpsLabel=="59.94 fps" && sixteenk.fpsLabel=="50 fps")
let ratio:Object=["frameRateNum":60000,"frameRateDen":1001]
let odd:Object=["fps":"47.952 fps"]
precondition(ratio.frames==faster.fps && odd.frames==47.952)
precondition(RetryPolicy.count(16)==9 && RetryPolicy.count(-1)==0 && RetryPolicy.count(2)==2)
print("PASS: AUTO, 16K, portrait fallback, fractional frame rates and up to nine retries")

try WebTest.run()
try LogChecks.run()

testLinkList()
