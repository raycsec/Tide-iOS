import Foundation

enum YouTubePage:String,Identifiable {
    case home="https://www.youtube.com/"
    case studio="https://studio.youtube.com/"
    var id:String {rawValue}
    var title:String {self == .studio ? "YouTube Studio":"YouTube"}
    var address:URL {URL(string:rawValue)!}
    var accountAddress:URL {
        self == .studio ? address : URL(string:"https://www.youtube.com/account")!
    }
}

/// Navigate first-party pages in WebKit. Never forward credential fields,
/// redirect parameters or an arbitrary third-party URL to the account sheet.
enum YouTubeNavigation:Equatable {
    case website, account, reject

    static func destination(_ url:URL?) -> Self {
        guard let url,url.scheme?.lowercased()=="https",url.user==nil,url.password==nil,
              url.port==nil || url.port==443,let host=url.host?.lowercased() else{return .reject}
        if host=="accounts.google.com" || host=="accounts.youtube.com" {return .account}
        guard ["youtube.com","www.youtube.com","m.youtube.com","studio.youtube.com","consent.youtube.com","youtu.be"].contains(host) else{return .reject}
        let component=url.standardized.pathComponents.dropFirst().first?.lowercased()
        if component=="signin" || component=="login" || component=="account" {return .account}
        return .website
    }
}
