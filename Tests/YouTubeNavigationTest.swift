import Foundation

@main struct YouTubeNavigationTest {
    static func main(){
        let tests:[(String,YouTubeNavigation)]=[
            (YouTubePage.home.rawValue,.website),
            (YouTubePage.studio.rawValue,.website),
            ("https://m.youtube.com/shorts/123",.website),
            ("https://www.youtube.com/watch?v=aaaaaaaaaaa",.website),
            ("https://www.youtube.com:443/",.website),
            ("https://youtu.be/aaaaaaaaaaa",.website),
            ("https://consent.youtube.com/",.website),
            ("https://www.youtube.com/account",.account),
            ("https://www.youtube.com/signin?next=/",.account),
            ("https://accounts.youtube.com/",.account),
            ("https://accounts.google.com/",.account),
            ("https://www.youtube.com.example.org/",.reject),
            ("https://example.org@www.youtube.com/",.reject),
            ("https://www.youtube.com:444/",.reject),
            ("http://www.youtube.com/",.reject),
            ("javascript:void(0)",.reject),
            ("tide://downloads",.reject),
            ("https://accounts.google.com.example.org/",.reject)
        ]
        for (link,policy) in tests {
            precondition(YouTubeNavigation.destination(URL(string:link))==policy,link)
        }
        precondition(YouTubeNavigation.destination(nil) == .reject)
        print("PASS: \(tests.count+1) YouTube website, account and invalid navigation cases")
    }
}
