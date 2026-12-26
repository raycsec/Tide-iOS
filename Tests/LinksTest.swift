import Foundation

func testLinkList() {
    let shortClipURL=URL(string:"https://example.org/clip?id=1")!
    let longClipURL=URL(string:"https://example.org/clip?id=12")!
    let clipParts=ShareLinks.clipboardParts([],urls:[longClipURL,shortClipURL,shortClipURL])
    precondition(clipParts==[longClipURL.absoluteString,shortClipURL.absoluteString])
    let sharedText="Watch "+longClipURL.absoluteString
    precondition(ShareLinks.clipboardParts([sharedText],urls:[longClipURL])==[sharedText])
    let mixedClip=ShareLinks(parts:[sharedText],representations:[longClipURL,shortClipURL])
    precondition(mixedClip.urls==[longClipURL,shortClipURL] && mixedClip.repeats==0)
    precondition(ShareLinks.clipboardParts([sharedText],urls:[shortClipURL])==[sharedText,shortClipURL.absoluteString])
    let input="""
    1. 一段文字 https://xhslink.com/o/A9Bcd 复制后打开
    2. http://XHSLINK.com/o/A9Bcd
    3. xhslink.cn/o/a9Bcd复制后打开
    4. https://www.bilibili.com/video/BVexample/?p=1，https://www.bilibili.com/video/BVexample/?p=2
    5. (https://example.com/cover(1).jpg)
    6. https://example.org/movie.mp4?a=2&amp;b=4#start
    7. https://example.org/movie.mp4?a=2&b=4
    """
    let all=ShareLinks(input)
    precondition(all.repeats==2 && all.urls.map(\.absoluteString)==[
        "https://xhslink.com/o/A9Bcd","https://xhslink.cn/o/a9Bcd",
        "https://www.bilibili.com/video/BVexample/?p=1","https://www.bilibili.com/video/BVexample/?p=2",
        "https://example.com/cover(1).jpg","https://example.org/movie.mp4?a=2&b=4#start"
    ])
    let joined=ShareLinks("https://a.example/a,https://b.example/b;https://xhslink.com/o/c")
    precondition(joined.urls.count==3 && joined.preferred==joined.urls.last)
    let multi=ShareLinks(parts:["🌤️ https://youtu.be/ABCDEF12345","B23.tv/AaB09", "https://b23.tv/AaB09","https://b23.tv/aab09"])
    precondition(multi.urls.count==3 && multi.repeats==1)
    let nested=ShareLinks("https://example.org/?to=https://xhslink.com/o/ABC&v=1 https://example.com/?x=youtu.be/abc")
    precondition(nested.urls.count==2 && nested.urls.allSatisfy{Site.detect($0) == .web})
    let page=ShareLinks("HTTPS://EXAMPLE.COM:443/i.JPG?x=a,b;c https://example.com/i.JPG?x=a,b;c")
    precondition(page.urls.count==1 && page.repeats==1 && page.first?.query=="x=a,b;c")
    let rejected=ShareLinks("file:///tmp/foo https://localhost/secret https://127.0.0.1/a https://test.lan/p https://name:pw@example.com/a https://user.name@example.com/a https://host.example:65536/f")
    precondition(rejected.urls.isEmpty)
    let long=ShareLinks(String(repeating:"普通文字 ",count:17000)+"xhslink.com/o/xyz \(input)")
    precondition(long.urls.count==7 && long.first?.lastPathComponent=="xyz")
    precondition(ShareLinks("无链接").urls.isEmpty)
    precondition(ShareLinks("ftp://bad.example/https://other.example/a file:///xhslink.com/o/xyz").urls.isEmpty)
    precondition(ShareLinks("1.https://xhslink.com/o/Abc\n-https://b23.tv/DEf").urls.count==2)
    let list=ShareLinks((0..<1200).map{"https://example.org/post/\($0)"}.joined(separator:"\n"))
    precondition(list.urls.count==1200 && list.urls.last?.lastPathComponent=="1199")
    print("PASS: multi-link order, case-sensitive short links, mixed domains, duplicates, nested queries, Markdown, Unicode, long input and local address rejection")
}
