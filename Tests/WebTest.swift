import Foundation

enum WebTest {
    static func run()throws {
        let url=URL(string:"https://example.org/work/index.html")!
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
    }
}
