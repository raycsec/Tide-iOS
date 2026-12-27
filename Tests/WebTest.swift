import Foundation

enum WebTest {
    private static func publicDocuments(_ url: URL) {
        func parse(_ html: String) -> Post {
            ExpandedWeb.extract(.init(url: url, body: html), site: .web)
        }
        let stills = parse(#"""
            <img data-src="one.jpg" src="grey.gif"><img data-src="two.jpg" src="grey.gif">
            <img src="small.jpg" data-orig-file="large.jpg"><a href="asset?id=4" type="image/png">Image</a>
            """#)
        precondition(stills.images.compactMap { $0.urls.first?.lastPathComponent } == ["one.jpg","two.jpg","large.jpg","asset"])
        let clips = parse(#"""
            <video><source src="skip.pdf"><source src="a.mp4"><source src="a.webm"></video>
            <video><source src="skip.pdf"><source src="b.mp4"></video>
            <a href="download?id=1" type="video/mp4">Clip</a>
            """#)
        var catalog = WebCatalog(clips), script = WebCatalog(url:url)
        script.script("const clip='a.webm';",base:url)
        catalog.merge(script)
        precondition(catalog.post.clipGroups.map { $0.choices.count } == [2,1,1])
        let data = parse(#"""
            <script type="application/ld+json">{"@type":"VideoObject","encoding":[
             {"contentUrl":"a.mp4"},{"contentUrl":"b.webm"},{"contentUrl":"skip.mp4","drmType":1}
            ]}</script>
            """#)
        precondition(data.clipGroups.count == 1 && data.videos.count == 2)
        precondition(parse("<div itemprop='articleBody'><div>First</div>Last</div>").text == "First\nLast")
        precondition(parse("<meta itemprop='articleBody' content='Full'><meta name='description' content='Short'>").text == "Full")
        precondition(parse("<h1>Title</h1><p>One</p><p>Two</p>").caption == "Title\n\nOne\nTwo")
        precondition(!parse("<h1>Title</h1><form><p>Field</p></form>").hasCaption)
        let textURL = url.appendingPathExtension("txt")
        let text = ExpandedWeb.extract(.init(url:textURL,body:"A\n\nB",mime:"application/octet-stream"),site:.web)
        precondition(text.caption == "A\n\nB" && text.captionLimited == nil)
        let exact=String(repeating:"a",count:WebLimits.captionBytes-1)
        let atLimit=ExpandedWeb.extract(.init(url:textURL,body:exact+"a",mime:"text/plain"),site:.web)
        precondition(atLimit.text.utf8.count==WebLimits.captionBytes && atLimit.captionLimited == nil)
        let over=ExpandedWeb.extract(.init(url:textURL,body:exact+"🌊",mime:"text/plain"),site:.web)
        precondition(over.text==exact && over.captionLimited==true)
        let longArticle=parse("<article><p>"+exact+"🌊</p></article>")
        precondition(longArticle.captionLimited==true && longArticle.text==exact)
        let encoded=try? JSONEncoder().encode(longArticle)
        var restored=encoded.flatMap{try? JSONDecoder().decode(Post.self,from:$0)}
        precondition(restored?.captionLimited==true)
        restored?.replaceCaption(.init("Short"))
        precondition(restored?.captionLimited==nil && restored?.text=="Short")
        print("PASS: clipped text flagged without changing the UTF-8 prefix or old snapshots")
    }

    static func run()throws {
        try SourceChecks.run()
        let url=URL(string:"https://example.org/work/index.html")!
        publicDocuments(url)
        let root=Resolver.Page(url:url,body:#"""
        <title>Example Gallery</title>
        <link rel="icon" href="favicon.png"><link rel="stylesheet" href="css/page.css">
        <img src="main.jpg"><img data-src='lazy.webp' src='placeholder.png'>
        <a href="full.jpg"><img src="small.jpg"></a>
        <a data-mfp-src="clip1.mp4" href="clip1.mp4"><img src="clip1.jpg"></a>
        <a href="clip2.mp4"><img src="clip2.jpg"></a>
        <video poster="p.png"><source src="other.mp4" type="video/mp4"><source src="other.webm" type="video/webm"></video>
        <img src="main.jpg#x"><img src="data:image/png;base64,none">
        <img src="http://127.0.0.1/unsafe.jpg"><img src="http://host.local/x"><a href="file:///foo.jpg">ignore</a>
        <div style="background-image:url('page.png')"></div>
        <button data-mfp-src="popup/page.html"></button><iframe src="https://outside.example.org/frame"></iframe>
        <a href="more.html">more</a><a href="../index.html">other</a>
        <script src="js/app.js"></script>
        """#)
        var catalog=WebCatalog(url:url)
        catalog.scan(root)
        precondition(catalog.dependencies.count==3 && catalog.info.related.count==1)
        for dep in catalog.dependencies {
            let text:String
            switch dep.mode {
            case .css:text="@font-face {src:url('font.svg')} .a {background:url(../wall.png)}"
            case .script:text="const next = 'img/next.png';"
            case .embed:text="<img src=../popup.png><img src='../main.jpg'>"
            default:preconditionFailure()
            }
            catalog.scan(.init(url:dep.url,body:text),mode:dep.mode,depth:dep.depth)
        }
        let post=catalog.result()
        let names=post.images.compactMap{$0.urls.first?.lastPathComponent}
        let expected=["main.jpg","lazy.webp","full.jpg","small.jpg","clip1.jpg","clip2.jpg","p.png","page.png","wall.png","popup.png","next.png","favicon.png"]
        precondition(names.count==expected.count && Set(names)==Set(expected) && names.first=="main.jpg",String(describing:names))
        precondition(post.clipGroups.count==3 && post.videos.count==4 && post.videos[1].preview?.lastPathComponent=="clip2.jpg")
        let all=ShortcutMedia.select(post,kind:"all",videoLimit:0)
        precondition(all.count==expected.count+3)
        precondition(ShortcutMedia.select(post,kind:"video",videoLimit:0).count==3)
        let many=(0..<10000).map{"<img src=pic-\($0).jpg>"}.joined()
        let clips=(0..<512).map{"<a href='m\($0).mp4'>go</a>"}.joined()
        let frames=(0..<85).map{"<a href='local\($0).html'>link</a><iframe src='card\($0).html'></iframe>"}.joined()
        var large=WebCatalog(url:url)
        large.scan(.init(url:url,body:many+clips+frames))
        precondition(large.post.images.count==10000 && large.post.clipGroups.count==512 && large.dependencies.count==85 && large.info.related.count==85)
        let alternatives=(1...128).map{"/source-\($0).jpg \($0)w"}.joined(separator:", ")
        let detailed=ExpandedWeb.extract(.init(url:url,body:"<img srcset='\(alternatives)'>"),site:.web)
        precondition(detailed.images.count==1 && detailed.images.first?.urls.count==128)
        let attr=#"<base href='/photos/'><picture><source srcset="r2.webp 2000w, r1.webp 200w"><img src="small.jpg"></picture>"#
        let picture=ExpandedWeb.extract(.init(url:url,body:attr),site:.web)
        precondition(picture.images.count==1 && picture.images[0].urls.count==3 && picture.images[0].urls.first?.path=="/photos/r2.webp")
        let original=try JSONEncoder().encode(post)
        let old=try JSONDecoder().decode(Post.self,from:original)
        precondition(old.images.count==expected.count && old.clipGroups.count==3)
        print("PASS: gallery, CSS, popups, script URLs, responsive alternatives, 10000 images, 512 videos, 85 pages and 128 alternatives")
        func fixturePage(_ str:String)->Resolver.Page { .init(url:URL(string:"https://example.org/page/index.html")!,body:str) }
        let fpsMain=fixturePage("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="eng",NAME="en",DEFAULT=YES,URI="en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=128000,CODECS="avc1.42C00B,mp4a.40.2",RESOLUTION=360x240,FRAME-RATE=23.976
        sd.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3800000,CODECS="hvc1,mp4a.40.2",RESOLUTION=1920x1080,FRAME-RATE=59.94,AUDIO="eng"
        hi.m3u8?token=public
        """)
        let sample=Resource(kind:.video,urls:[fpsMain.url],videoGroup:"demo",stream:StreamRef(kind:.hls))
        let vv=try HLS.variants(fpsMain,seed:sample)
        precondition(vv.count==2 && vv.first?.w==1920 && vv.first?.fps==59.94 && vv.first?.stream?.audio?.lastPathComponent=="en.m3u8")
        let vod=fixturePage("""
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:257
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="2048@0"
        #EXT-X-KEY:METHOD=AES-128,URI="one.key"
        #EXTINF:1.1,
        #EXT-X-BYTERANGE:1024@2048
        parts.mp4
        #EXT-X-KEY:METHOD=AES-128,URI="two.key",IV=0xabc
        #EXTINF:1,
        #EXT-X-BYTERANGE:4096
        parts.mp4
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:4,
        last.m4s
        #EXT-X-ENDLIST
        """)
        let parts=try HLS.media(vod)
        precondition(parts.count==4 && parts[1].protection?.iv.suffix(2)==Data([1,1]) && parts[2].protection?.iv.suffix(2)==Data([10,188]) && parts[2].range?.offset==3072 && parts.last?.protection==nil)
        let mpd=fixturePage("""
        <MPD type="static" mediaPresentationDuration="PT7S"><BaseURL>../v/</BaseURL><Period>
        <AdaptationSet mimeType="video/mp4" frameRate="30000/1001"><SegmentTemplate timescale="100" initialization="init-$RepresentationID$.mp4" media="$Number%04d$-$Time$.m4s" startNumber="7"><SegmentTimeline><S t="0" d="200" r="-1"/><S t="600" d="100"/></SegmentTimeline></SegmentTemplate>
        <Representation id="one" width="1280" height="720" bandwidth="300000"/></AdaptationSet><AdaptationSet contentType="audio"><Representation id="two" bandwidth="96000"><BaseURL>song.m4a</BaseURL></Representation></AdaptationSet></Period></MPD>
        """)
        let chosenDASH=try DASH.variants(mpd,seed:sample)
        let mp=try DASH.plan(mpd,ref:chosenDASH[0].stream!)
        precondition(mp.count==6 && mp.video.last?.url.path=="/v/0010-600.m4s" && mp.sound[0].url.lastPathComponent=="song.m4a")
        print("Stream checks passed")
        for text in [
            "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://example\"\n#EXTINF:5,\none.ts\n#EXT-X-ENDLIST",
            "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"k\",KEYFORMAT=\"protected\"\n#EXTINF:5,\nclip.ts\n#EXT-X-ENDLIST",
            "#EXTM3U\n#EXTINF:5,\nhttp://127.0.0.1/p.ts\n#EXT-X-ENDLIST",
            "#EXTM3U\n#EXT-X-BYTERANGE:10\nsample.ts\n#EXT-X-ENDLIST",
            "#EXTM3U\n#EXTINF:1,\n1.ts"
        ] {precondition((try? HLS.media(fixturePage(text)))==nil)}
        let protectedMPD=fixturePage("<MPD><Period><AdaptationSet><ContentProtection/><Representation id='1'/></AdaptationSet></Period></MPD>")
        do{_=try DASH.variants(protectedMPD,seed:sample);preconditionFailure()}catch StreamIssue.protected{}
        let list=fixturePage("<MPD><Period><AdaptationSet contentType='video'><Representation id='1'><SegmentList><Initialization sourceURL='a.mp4' range='0-99'/><SegmentURL media='a.mp4' mediaRange='100-999'/></SegmentList></Representation></AdaptationSet></Period></MPD>")
        let clip=try DASH.variants(list,seed:sample)[0]
        let plan=try DASH.plan(list,ref:clip.stream!)
        precondition(plan.count==2 && plan.video[1].range?.count==900)
        print("PASS: HLS variants, audio, rotated AES-128 declarations, byte ranges, static DASH and protected-stream rejection")
        try StreamLimitChecks.run()
    }
}

/// Synthetic public metadata only. These fixtures never contact the sites.
private enum SourceChecks {
    static func run() throws {
        try redVideoSelection()
        try redPhotoSelection()
        try platformRows()
        try documents()
        limits()
        print("PASS: platform metadata, selected posts, Live Photos, multiple movies, article captions and bounded scans")
    }

    private static func redVideoSelection() throws {
        func json(_ value: Object) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        let link = URL(string: "https://www.xiaohongshu.com/discovery/item/test")!
        func parse(_ movie: Object) throws -> Post {
            let note: Object = ["title": "Clip", "desc": "Keep the caption", "video": movie,
                                "imageList": [["url": "https://cdn.example.org/cover.jpg"]]]
            let payload: Object = ["noteData": ["data": ["noteData": note]]]
            let page = Resolver.Page(url: link, body: "window.__INITIAL_STATE__=" + (try json(payload)))
            guard var post = Resolver.red(page) else { preconditionFailure("missing note") }
            post.videos = PlatformMedia.unique(post.videos).sorted(by: VideoProfile.higher)
            return post
        }

        let mini: Object = ["streamType": 259, "streamDesc": "MINI_APP_259", "videoBitrate": 5000000,
                            "masterUrl": "https://cdn.example.org/export.mp4", "width": 720, "height": 1280]
        let backup = "https://cdn.example.org/stream/1/110/309/export.mp4"
        let web: Object = ["stream_type": 537, "video_bitrate": 810000, "video_codec": "h265", "fps": 30,
                           "master_url": "https://cdn.example.org/play.mp4", "width": 720, "height": 1280,
                           "backup_urls": [backup, "https://cdn.example.org/play.mp4?wm=1",
                                           "https://cdn.example.org/other.mp4"]]
        let meta: Object = ["video": ["width": 1080, "height": 1920, "drm_type": 0], "stream": ["h265": [web]]]
        let streams: Object = ["stream": ["h264": [mini], "h265": [web]]]
        var movie: Object = ["consumer": ["originVideoKey": "spectrum/demo"], "media": streams,
                             "mediaV2": try json(meta)]
        let post = try parse(movie)
        precondition(post.videos.count == 2 && !post.needsRedMediaRefresh)
        let source = post.videos[0], player = post.videos[1]
        precondition(source.urls.map(\.absoluteString) == ["https://sns-video-bd.xhscdn.com/spectrum/demo"])
        precondition(source.redVideoSource == .original && source.w == 1080 && source.h == 1920)
        precondition(source.fps == nil && source.preview == post.images.first?.thumb)
        precondition(player.redVideoSource == .playback && player.codec == "HEVC" && player.rate == 810000)
        precondition(player.urls.map(\.lastPathComponent) == ["play.mp4", "other.mp4"])
        precondition(ShortcutMedia.select(post, kind: "video", videoLimit: 0) == [source])
        precondition(ShortcutMedia.select(post, kind: "video", videoLimit: 720) == [player])
        precondition(post.clipGroups.first?.preferred(limit: 0, manual: player.id) == player)
        let restored = try JSONDecoder().decode(Post.self, from: JSONEncoder().encode(post))
        precondition(!restored.needsRedMediaRefresh && restored.videos.first?.redVideoSource == .original)
        var legacy = post
        legacy.videos[0].tag = ""
        precondition(legacy.needsRedMediaRefresh)

        movie.removeValue(forKey: "mediaV2")
        let unknown = try parse(movie)
        precondition(unknown.videos[0].w == 0 && unknown.videos[0].redVideoSource == .original)
        precondition(unknown.clipGroups.first?.preferred(limit: 0)?.redVideoSource == .original)
        precondition(unknown.clipGroups.first?.preferred(limit: 720)?.redVideoSource == .playback)
        let signed = "https://sns-video-bd.xhscdn.com/file.mp4?a=1&b=2"
        let direct = try parse(["consumer": ["original_video_url": signed]])
        precondition(direct.videos.first?.urls.first?.absoluteString == signed)
        let cast: Object = ["hd_screencast_stream": ["master_url": "https://cdn.example.org/cast.mp4",
                                                       "width": 1920, "height": 1080]]
        let castOnly = try parse(["media_v2": ["video": ["opaque1": try json(cast)]]])
        precondition(castOnly.videos.first?.redVideoSource == .cast)

        let castURL = "http://sns-video-v2.xhscdn.com/stream/1/110/301/hd.mp4"
        movie["mediaV2"] = ["video": ["opaque1": ["hd_screencast_stream": castURL]]]
        movie.removeValue(forKey: "consumer")
        var noOriginal = try parse(movie)
        guard let castIndex = noOriginal.videos.firstIndex(where: { $0.redVideoSource == .cast }) else {
            preconditionFailure("missing cast variant")
        }
        precondition(noOriginal.clipGroups.first?.preferred(limit: 0)?.redVideoSource == .playback)
        noOriginal.videos[castIndex].w = 1080
        noOriginal.videos[castIndex].h = 1920
        precondition(noOriginal.clipGroups.first?.preferred(limit: 0)?.redVideoSource == .cast)
        precondition(noOriginal.clipGroups.first?.preferred(limit: 720)?.redVideoSource == .playback)
        let duplicate: Object = ["master_url": "https://cdn.example.org/export.mp4"]
        let mixed = try parse(["media": streams, "mediaV2": ["stream": ["h264": [duplicate]]]])
        precondition(mixed.videos.count == 1 && mixed.videos.first?.urls.first?.lastPathComponent == "play.mp4")

        let denied: Object = ["stream_type": "309", "master_url": "https://cdn.example.org/export2.mp4"]
        let flagged: Object = ["has_watermark": true, "master_url": "https://cdn.example.org/w.mp4"]
        let blocked = try parse(["stream": ["h264": [mini, denied, flagged]]])
        precondition(blocked.warning != nil && blocked.videos.isEmpty && !blocked.images.isEmpty && blocked.hasCaption)
        let unsafe = try parse(["origin_video_key": "../file", "originVideoUrl": "https://xhscdn.com.example.org/file"])
        precondition(unsafe.videos.isEmpty)
        movie["consumer"] = ["origin_video_key": "demo/file"]
        movie["mediaV2"] = ["video": ["drm_type": 1]]
        let protected = try parse(movie)
        precondition(protected.videos.isEmpty)
        print("PASS: RedNote original, capped playback, watermarked backups, v2, DRM and legacy snapshots")
    }

    private static func redPhotoSelection() throws {
        let original = "https://sns-img-bd.xhscdn.com/spectrum/demo"
        let full = "https://sns-webpic-qc.xhscdn.com/123456/sign/spectrum/demo!h5_1080jpg"
        let thumb = "https://cdn.example.org/preview.jpg"
        let marked = "https://cdn.example.org/picture.jpg?watermark=1"
        let info: [Object] = [
            ["imageScene": "H5_PRV", "url": thumb], ["imageScene": "H5_DTL", "url": full],
            ["url": marked], ["url": "https://cdn.example.org/mark.jpg", "hasWatermark": true]
        ]
        let source: Object = ["url": thumb, "infoList": info]
        guard let picture = RedPhoto.collect(source) else { preconditionFailure("missing original") }
        precondition(picture.redLimited == nil && picture.redOriginalCount == 1)
        precondition(picture.urls.map(\.absoluteString) == [original, full])
        precondition(RedPhoto.ranked(picture, measured: [URL(string: full)!]) == picture.urls)
        precondition(RedPhoto.transferURLs(picture).map(\.absoluteString) ==
            [original, "https://sns-img-qc.xhscdn.com/spectrum/demo", full])
        let small = "https://cdn.example.org/small.jpg", large = "https://cdn.example.org/large.jpg"
        let fallback = RedPhoto.collect(["url": small, "urlDefault": large, "urlPre": thumb])!
        precondition(RedPhoto.ranked(fallback, measured: [URL(string: large)!, URL(string: small)!]).first?.absoluteString == large)
        precondition(!fallback.urls.contains(URL(string: thumb)!))
        let image = RedPhoto.collect(["urlPre": thumb, "url": thumb, "urlDefault": marked])!
        let onlyMarked = RedPhoto.collect(["url": small, "has_watermark": 1])!
        let onlyPreview = RedPhoto.collect(["url_pre": thumb])!
        let selection = [picture, image, onlyMarked, onlyPreview]
        let question = RedPhoto.Prompt(selection)
        precondition(question?.total == 3 && question?.previews == 2 && question?.watermarked == 2)
        precondition(RedPhoto.Prompt(selection, kind: "video") == nil)
        precondition(RedPhoto.transferURLs(image).isEmpty && RedPhoto.approved(image, choice: .skip) == nil)
        precondition(RedPhoto.approved(onlyMarked, choice: .preview) == nil)
        precondition(RedPhoto.approved(onlyPreview, choice: .watermarked) == nil)
        let p = Post(source: URL(string: "https://www.rednote.com/explore/test")!, site: .red,
                     title: "Example", images: [picture, image])
        precondition(ShortcutMedia.select(p, kind: "all", videoLimit: 0) == [picture])
        let preview = ShortcutMedia.select(p, kind: "images", videoLimit: 0, photoChoice: .preview)
        let wm = ShortcutMedia.select(p, kind: "images", videoLimit: 0, photoChoice: .watermarked)
        precondition(preview.count == 2 && preview[1].urls.map(\.absoluteString) == [thumb])
        precondition(wm.count == 2 && wm[1].urls.map(\.absoluteString) == [marked])
        precondition(wm[1].redLimited == nil && RedPhoto.transferURLs(wm[1]) == wm[1].urls)
        let restored = try JSONDecoder().decode(Post.self, from: JSONEncoder().encode(p))
        precondition(ShortcutMedia.select(restored, kind: "all", videoLimit: 0) == [picture])
        var old = p
        old.images[0].redOriginalCount = nil
        precondition(old.needsRedMediaRefresh)
        old.removeUnclassifiedRedMedia()
        precondition(old.images == [image])
        precondition(MediaWatermark.flagged(URL(string: large + "?imageView2/2/w/1080%7Cwatermark/2/test")!))
        precondition(!MediaWatermark.flagged(URL(string: large + "?watermark=0")!))
        print("PASS: original image and mirror, full-size fallback, restricted variants and per-download consent")
    }

    private static func platformRows() throws {
        func page(_ url: String, _ body: String) -> Resolver.Page { .init(url: URL(string:url)!, body:body) }
        let xhs = page("https://www.rednote.com/explore/selected", #"""
        <script>window.__INITIAL_STATE__={"note":{"noteDetailMap":{
          "different":{"note":{"desc":"Other post","imageList":[{"url":"https://cdn.example.org/other.jpg"}]}},
          "selected":{"note":{"title":"Note","desc":"Key:undefined, [话题]#","missing":undefined,"user":{"nickName":"Author"},
          "image_list":[null,{"url_original":"https://cdn.example.org/one.jpg","live_photo":{"media":{"stream":{
          "h264":[{"master_url":"https://cdn.example.org/live.mp4","duration":2600}]}}}},
          {"url":"https://cdn.example.org/one.jpg"},{"url":"https://cdn.example.org/wrong.mp4"}],
          "video":{"media":{"stream":{"hevc":[{"master_url":"https://cdn.example.org/main.mp4",
            "backup_urls":["https://cdn.example.org/main.mp4","https://cdn.example.org/backup.mp4"]},
            {"master_url":"https://cdn.example.org/private.mp4","is_drm":true}]}}}}}
        }}};</script>
        """#)
        guard let note = Resolver.red(xhs) else { preconditionFailure("Expected RedNote data") }
        precondition(note.images.count == 1 && note.images[0].motionMillis == 2600)
        precondition(note.videos.count == 1 && note.videos[0].urls.count == 2)
        precondition(note.author == "Author" && note.caption == "Note\n\nKey:undefined, #")
        precondition(Resolver.red(page("https://www.rednote.com/explore/missing",xhs.body)) == nil)

        let douyin = page("https://www.douyin.com/note/123456789012", #"""
        _ROUTER_DATA={"loaderData":{"detail":{"itemList":[
          {"awemeId":"999999999999","desc":"Other post","images":[]},
          {"awemeId":"123456789012","desc":"A post","author":{"nickName":"Writer"},
           "imagePostInfo":{"images":[{"displayImage":{"urlList":["https://cdn.example.org/d.png"]},
           "video":{"playAddr":{"urlList":["https://cdn.example.org/motion.mov"]}}}]},
           "video":{"bitRate":[{"gearName":"HD","playAddr":{"urlList":["https://cdn.example.org/movie.mp4"]}},
               {"playAddr":{"urlList":["https://cdn.example.org/block.mp4"],"isEncrypted":1}}],
             "playAddr":{"urlList":["https://cdn.example.org/movie.mp4"]}}}
        ]}}}
        """#)
        guard let clip = Resolver.douyin(douyin) else { preconditionFailure("Expected Douyin data") }
        precondition(clip.images.first?.motion.first?.lastPathComponent == "motion.mov")
        precondition(clip.videos.count == 1 && clip.videos.first?.tag == "HD")
        precondition(clip.caption == "A post" && clip.author == "Writer")

        let weibo = page("https://m.weibo.cn/detail/1234567890", #"""
        $render_data=[{"status":{"idstr":"1234567890","text":"short","user":{"screen_name":"Author"},
        "longText":{"longTextContent":"First<br>Second &amp; &#x4E09;"},
        "pic_ids":["b","a"],"pic_infos":{"a":{"large":{"url":"https://img.example.org/a.jpg"}},
        "b":{"largest":{"url":"https://img.example.org/b.jpg"}}},
        "mix_media_info":{"items":[{"type":"video","data":{"media_info":{"playback_list":[
          {"play_info":{"url":"https://media.example.org/v1.mp4","width":1920}},
          {"play_info":{"url":"https://media.example.org/v1-alt.mp4","width":960}}]}}},
          {"type":"video","data":{"media_info":{"stream_url":"https://media.example.org/v2.mp4"}}}]}}}]
        """#)
        guard let status = Resolver.weiboPage(weibo) else { preconditionFailure("Expected Weibo status") }
        precondition(status.images.map { $0.urls[0].lastPathComponent } == ["b.jpg","a.jpg"])
        precondition(status.videos.count == 3 && status.clipGroups.count == 2)
        precondition(status.caption == "First\nSecond & 三" && status.author == "Author")

        let part = URL(string:"https://www.bilibili.com/video/BV1234567890?p=2")!
        let video: Object = ["title":"Series","desc":"Body","pages":[["part":"First"],
            ["part":"Second","dimension":["width":640,"height":360],"first_frame":"https://img.example.org/p2.jpg"]]]
        let direct: Object = ["durl":[["url":"https://cdn.example.org/clear.mp4"]]]
        let selected = Resolver.biliPost(url:part,info:video,play:direct)
        precondition(selected.title == "Series · Second" && selected.videos.first?.w == 640)
        precondition(selected.cover?.lastPathComponent == "p2.jpg")
        let restricted = Resolver.biliPost(url:part,info:video,play:direct.merging(["is_drm":1]) { $1 })
        precondition(restricted.videos.isEmpty && restricted.warning != nil)
        let dynamic: Object = ["modules":["module_author":["name":"Host"],"module_dynamic":["desc":["text":"Look"],
            "major":["draw":["items":[["src":"https://img.example.org/art.jpg"]]]]]]]
        precondition(Resolver.biliDynamic(dynamic,url:part)?.images.first?.urls.first?.lastPathComponent == "art.jpg")

        let youtube = page("https://www.youtube.com/watch?v=AAAAAAAAAAA", #"""
        ytInitialPlayerResponse = {"playabilityStatus":{"status":"OK"},"microformat":{"playerMicroformatRenderer":{
          "title":{"simpleText":"Title"},"description":{"runs":[{"text":"Scene "},{"text":"notes"}]},
          "ownerChannelName":"Presenter","thumbnail":{"thumbnails":[{"url":"https://img.example.org/large.jpg","width":1920,"height":1080},
          {"url":"https://img.example.org/small.jpg","width":480,"height":270}]}}},
          "streamingData":{"formats":[{"mimeType":"video/mp4","url":"https://v.googlevideo.com/play","isEncrypted":true},
            {"mimeType":"video/mp4","url":"https://example.org/wrong-host.mp4"},
            {"mimeType":"video/mp4","url":"https://v.googlevideo.com/clear.mp4"}]}}
        """#)
        let movie = try YouTubeSource.extract(youtube)
        precondition(movie.caption == "Title\n\nScene notes" && movie.author == "Presenter")
        precondition(movie.videos.count == 1 && movie.cover?.lastPathComponent == "large.jpg" && movie.images[0].urls.count == 2)
    }

    private static func documents() throws {
        let source = URL(string: "https://example.org/feature/")!
        let html = #"""
          <meta property="og:description" content="Teaser">
          <script type="application/ld+json">
          {"@graph":[{"@type":["NewsArticle","Article"],"headline":"A &amp; B","author":[{"name":"Editor"}],
           "articleBody":"First\nSecond &#x1F30A;","image":["photo.jpg",{"@type":"ImageObject","contentUrl":"raw?id=2"}],
           "video":{"@type":"VideoObject","contentUrl":"video?id=1","encodingFormat":"video/mp4","width":720},
           "publisher":{"logo":{"contentUrl":"ignore.jpg"}}},
           {"@type":"VideoObject","contentUrl":"protected.mp4","drmType":1}]}
          </script>
          <main><article>Fallback</article></main>
          <img src="photo.jpg#anchor"><img src="wrong.pdf"><video src="ignore.png"></video>
          <video><source type="text/html" src="bad.mp4"></video>
        """#
        let post = ExpandedWeb.extract(.init(url:source,body:html),site:.web)
        precondition(post.caption == "A & B\n\nFirst\nSecond 🌊" && post.author == "Editor")
        precondition(post.images.count == 2 && post.videos.count == 1 && post.videos[0].w == 720)
        let meta = ExpandedWeb.extract(.init(url:source,body:#"""
            <meta property="og:video" content="/movie?id=1"><meta property="og:video:type" content="video/mp4">
            <meta property="og:video:width" content="1080"><meta property="og:video" content="/movie?id=2">
            <meta property="og:video:type" content="video/mp4"><meta property="og:video:width" content="720">
            <meta property="og:video" content="invalid.mp4"><meta property="og:video:type" content="text/html">
            """#),site:.web)
        precondition(meta.videos.map { $0.w } == [1080,720])
        precondition(PageText.html("Visible<script>hidden") == "Visible")
        let fallback = ExpandedWeb.extract(.init(url:source,body:"<title>Headline</title><article><nav>Nav</nav><p>One</p><p>Two &lt; 3</p></article>"),site:.web)
        precondition(fallback.caption == "Headline\n\nOne\nTwo < 3")
        let text = ExpandedWeb.extract(.init(url:source,body:"  Plain\n\nText  ",mime:"text/plain"),site:.web)
        precondition(text.hasCaption && text.caption == "Plain\n\nText")
        let json = ExpandedWeb.extract(.init(url:source,body:#"{"@type":"Article","headline":"Title only"}"#,mime:"application/ld+json"),site:.web)
        precondition(json.hasCaption && json.caption == "Title only")
        let placeholder = Post(source:source,site:.web,title:"Example",generatedTitle:true)
        precondition(!placeholder.hasCaption && !Post(source:source,site:.web,title:"\u{200B}",text:"\u{FEFF} \n").hasCaption)
        let legacy = try JSONDecoder().decode(Post.self,from:JSONEncoder().encode(text))
        precondition(legacy.hasCaption && legacy.caption == text.caption)
    }

    private static func limits() {
        precondition(PageText.limit("a🌊b",bytes:4) == "a")
        precondition(PageJSON.decode(String(repeating:"[",count:64)+"0"+String(repeating:"]",count:64)) == nil)
        precondition(PageJSON.decode(String(repeating:" ",count:WebLimits.metadataBytes+1)) == nil)
        precondition(WebNetwork.permitsDocument("application/ld+json") && !WebNetwork.permitsDocument("application/pdf"))
        let source = URL(string:"https://example.org/")!
        let links = (0..<(WebLimits.alternatives+12)).map { source.appendingPathComponent("\($0).jpg") }
        var catalog = WebCatalog(url:source)
        catalog.image(links,origin:.page)
        catalog.image([links.first!, links.last!], origin:.dynamic)
        precondition(catalog.post.images.count == 1 && catalog.post.images[0].urls.count == WebLimits.alternatives)
        for index in 0...WebLimits.dependencies {
            catalog.dependency(source.appendingPathComponent("\(index).css"),mode:.css,depth:1)
        }
        precondition(catalog.dependencies.count == WebLimits.dependencies && catalog.info.omitted > 0)
        for index in 0...WebLimits.manifests {
            catalog.video(source.appendingPathComponent("\(index).m3u8"),origin:.page)
        }
        precondition(catalog.post.videos.count == WebLimits.manifests)
        let budget = WebReadBudget(consumed: WebLimits.supplementalBudget - 5)
        precondition(budget.charge(5) && !budget.charge(1) && !budget.charge(-1) && budget.remaining == 0)
        precondition(WebLink.target("https://127.0.0.1/unsafe",at:source) == nil)
        precondition(WebLink.target("https://user@example.org/hide",at:source) == nil)
        precondition(WebLink.target(String(repeating:"a",count:WebLimits.urlBytes+1),at:source) == nil)
        precondition(Object(dictionaryLiteral:("fps","1e309")).frames == nil)
    }
}

private enum StreamLimitChecks {
    static func run() throws {
        let base=URL(string:"https://media.example.org/path/source.mpd")!
        let direct=StreamSlice(url:base.appendingPathExtension("mp4"))
        func part(_ start:Int64,_ length:Int64)->StreamSlice {
            StreamSlice(url:direct.url,range:StreamSlice.Interval(start,length)!)
        }
        let ordered=StreamPlan(video:[part(300,10),part(100,100)],sound:[part(200,100)])
        let restored=try JSONDecoder().decode(StreamPlan.self,from:JSONEncoder().encode(ordered)).validated()
        precondition(restored[0].range?.offset==300 && restored.count==3)
        for plan in [
            StreamPlan(video:[direct,direct]),
            StreamPlan(video:[direct,part(10,20)]),
            StreamPlan(video:[part(100,100),part(199,20)]),
            StreamPlan(video:[part(100,30)],sound:[part(120,20)]),
            StreamPlan(video:Array(repeating:direct,count:StreamLimits.slices+1))
        ] {precondition((try? plan.validated())==nil)}
        precondition(StreamSlice.Interval(Int64.max,1)==nil)
        let repeated="#EXTM3U\n#EXT-X-BYTERANGE:10@0\n#EXT-X-BYTERANGE:10@10\nclip.ts\n#EXT-X-ENDLIST"
        precondition((try? HLS.media(.init(url:base,body:repeated)))==nil)
        let recursive="#EXTM3U\nsource.mpd\n#EXT-X-ENDLIST"
        precondition((try? HLS.media(.init(url:base,body:recursive)))==nil)
        for template in [
            #"<SegmentTemplate media="c-$Number$.m4s" duration="1" endNumber="9223372036854775807"/>"#,
            #"<SegmentTemplate media="c-$Time$.m4s"><SegmentTimeline><S d="1" r="9223372036854775807"/></SegmentTimeline></SegmentTemplate>"#,
            #"<SegmentTemplate media="c-$Time$.m4s"><SegmentTimeline><S d="1" r="-1"/><S t="9223372036854775807" d="1"/></SegmentTimeline></SegmentTemplate>"#
        ] {
            let document="<MPD><Period><AdaptationSet contentType='video'>"+template+"<Representation id='v'/></AdaptationSet></Period></MPD>"
            do {
                _=try DASH.plan(.init(url:base,body:document),ref:StreamRef(kind:.dash,videoID:"0/v"))
                preconditionFailure("unbounded DASH template")
            }catch StreamIssue.tooLarge {}
        }

        let fm=FileManager.default,folder=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:folder)}
        let original=Data("still intact".utf8),out=folder.appendingPathComponent("video.mp4")
        try original.write(to:out)
        let staged=folder.appendingPathComponent("received.bin")
        try Data([1,2,3]).write(to:staged)
        for length:Int64 in [2,4] {
            do {
                try StreamOutput.copyAcrossVolumes(staged,at:out,size:length,capacity:{_,_ in true})
                preconditionFailure("published changed source")
            }catch let failure as CocoaError {precondition(failure.code == .fileReadCorruptFile)}
            precondition((try? Data(contentsOf:out))==original)
            precondition(!fm.fileExists(atPath:out.appendingPathExtension("incoming").path))
        }
        try StreamOutput.copyAcrossVolumes(staged,at:out,size:3,capacity:{_,_ in true})
        precondition((try? Data(contentsOf:out))==Data([1,2,3]) && !fm.fileExists(atPath:staged.path))
        try original.write(to:out)
        var plan=SegmentPlan.foreground(8*SegmentPlan.first,lanes:2,validator:"\"a\"")!
        for i in plan.pieces.indices {
            let bytes=Data(repeating:UInt8(i),count:Int(plan.pieces[i].count))
            try bytes.write(to:folder.appendingPathComponent("part-\(i)"))
            plan.pieces[i].done=true
        }
        do {
            _=try plan.stage(at:folder){_ in throw CocoaError(.fileWriteOutOfSpace)}
            preconditionFailure("ignored capacity check")
        }catch let failure as CocoaError {precondition(failure.code == .fileWriteOutOfSpace)}
        let bad=folder.appendingPathComponent("part-1")
        try Data().write(to:bad)
        precondition((try? StreamOutput.install(bad,at:out))==nil)
        precondition((try? plan.concatenate(at:folder,output:out))==nil)
        precondition((try? Data(contentsOf:out))==original)
        precondition(!fm.fileExists(atPath:folder.appendingPathComponent("assembled.tmp").path))
        precondition((try? StreamOutput.length(folder.appendingPathComponent("part-0")))==plan.pieces[0].count)
        let malformed=Segment(start:Int64.min,end:Int64.max,done:true)
        precondition(malformed.count==0)
        print("PASS: bounded HLS and DASH expansion, disjoint ranges, interrupted assembly preserves previous output and verified pieces")
    }
}
