import Foundation
import WebKit

/// The website store owns the login. Never erase a usable session because WebKit
/// hasn't finished writing, or because a status endpoint timed out.
@MainActor final class WebSessions:NSObject,WKHTTPCookieStoreObserver {
    static let shared=WebSessions()
    private lazy var web=WKWebsiteDataStore.default().httpCookieStore
    private let native=HTTPCookieStorage.shared
    private let preferences=UserDefaults.standard
    private var paused=Set<Site>()
    private var task:Task<Void,Never>?
    private var revisions=[Site:Int]()
    private var observing=false
    private func key(_ site:Site)->String {"login.sync."+site.rawValue}
    private func enabled(_ site:Site)->Bool {
        if let active=preferences.object(forKey:key(site)) as? Bool{return active}
        return (native.cookies ?? []).contains{Self.belongs($0,to:site) && AccountCheck.names(site).contains($0.name)}
    }
    func mayValidate(_ site:Site)->Bool {enabled(site) && !paused.contains(site)}
    func redSynced(at address:URL)async->Bool {
        guard RedSite.accepts(address) else{return false}
        let all=await web.allCookies()
        let local=native.cookies(for:address) ?? []
        return all.contains { cookie in
            Self.redSession(cookie,at:address) && local.contains {
                $0.name==cookie.name && $0.domain==cookie.domain && $0.path==cookie.path && $0.value==cookie.value
            }
        }
    }
    private static func redSession(_ cookie:HTTPCookie,at address:URL)->Bool {
        let host=cookie.domain.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:"."))
        guard let family=RedSite.family(address.host ?? "") else{return false}
        return cookie.name=="web_session" && !cookie.value.isEmpty &&
            (host==family || host==address.host?.lowercased()) && (cookie.expiresDate ?? .distantFuture)>Date()
    }
    func acceptRed(at address:URL)async->AccountState {
        guard RedSite.accepts(address) else{return .foreignHost}
        revisions[.red,default:0]+=1
        let revision=revisions[.red]
        for i in 0..<5 {
            let all=await web.allCookies()
            guard revision==revisions[.red],!Task.isCancelled else{return .syncPending}
            let scoped=all.filter{RedSite.family($0.domain)==RedSite.family(address.host ?? "")}
            if scoped.contains(where:{Self.redSession($0,at:address)}) {
                merge(scoped,site:.red,manual:true)
                if await redSynced(at:address),revision==revisions[.red],!Task.isCancelled {
                    return .signedIn
                }
            }
            if i<4 {try? await Task.sleep(for:.milliseconds(400))}
        }
        return .webOnly
    }
    func confirmRed(at url:URL){
        guard RedSite.accepts(url) else{return}
        RedSite.record(url)
        preferences.set(true,forKey:key(.red))
        resume(.red)
    }
    private static func belongs(_ cookie:HTTPCookie,to site:Site)->Bool {
        let name=cookie.domain.trimmingCharacters(in:CharacterSet(charactersIn:"."))
        if site == .red {return RedSite.family(name) != nil}
        guard let origin=URL(string:"https://"+name) else{return false}
        return Site.detect(origin)==site
    }
    // A clean install and a background wake need no WebKit data store.
    // Observe only once a session is in use, including a manual login.
    private func observe() {
        guard !observing else{return}
        web.add(self)
        observing=true
    }
    func begin(){ schedule() }
    nonisolated func cookiesDidChange(in cookieStore:WKHTTPCookieStore){
        Task{@MainActor in WebSessions.shared.schedule()}
    }
    private func schedule(){
        task?.cancel()
        task=Task{
            try? await Task.sleep(for:.milliseconds(350))
            if !Task.isCancelled {await synchronize()}
        }
    }
    func pause(_ site:Site){paused.insert(site)}
    func resume(_ site:Site){
        paused.remove(site)
        if enabled(site) {observe();schedule()}
    }
    func synchronize(_ filter:Site?=nil)async{
        let candidates=AccountCheck.sites.filter{(filter==nil || filter==$0) && enabled($0) && !paused.contains($0)}
        guard !Task.isCancelled,!candidates.isEmpty else{return}
        observe()
        let version=revisions
        let all=await web.allCookies()
        guard !Task.isCancelled else{return}
        for site in candidates where enabled(site) && !paused.contains(site) && version[site]==revisions[site] {
            let scoped=site == .red ? all.filter{RedSite.family($0.domain)==RedSite.family(RedSite.entry.host ?? "")}:all
            merge(scoped,site:site,manual:false)
        }
    }
    private func merge(_ list:[HTTPCookie],site:Site,manual:Bool){
        let scoped=list.filter{Self.belongs($0,to:site) && !$0.value.isEmpty && ($0.expiresDate ?? .distantFuture)>Date()}
        let keys=AccountCheck.names(site)
        guard scoped.contains(where:{keys.contains($0.name)}) else{return}
        let existing=(native.cookies ?? []).filter{Self.belongs($0,to:site)}
        for cookie in scoped {
            if let local=existing.first(where:{$0.name==cookie.name && $0.domain==cookie.domain && $0.path==cookie.path}){
                if local.value==cookie.value && local.expiresDate==cookie.expiresDate {continue}
                if site != .red,!manual,let later=local.expiresDate,let earlier=cookie.expiresDate,later>earlier {continue}
            }
            native.setCookie(cookie)
        }
        preferences.set(true,forKey:key(site))
    }
    @discardableResult func accept(_ site:Site)async->Bool{
        revisions[site,default:0]+=1
        let revision=revisions[site]
        let names=AccountCheck.names(site)
        for i in 0..<3 {
            let list=await web.allCookies()
            guard revision==revisions[site],paused.contains(site),!Task.isCancelled else{return false}
            let sessions=list.filter{
                Self.belongs($0,to:site) && names.contains($0.name) &&
                !$0.value.isEmpty && ($0.expiresDate ?? .distantFuture)>Date()
            }
            if !sessions.isEmpty {
                merge(list,site:site,manual:true)
                let stored=native.cookies ?? []
                if sessions.contains(where:{ session in
                    stored.contains{
                        $0.name==session.name && $0.domain==session.domain &&
                        $0.path==session.path && $0.value==session.value
                    }
                }) {return true}
            }
            if i<2 {try? await Task.sleep(for:.milliseconds(500))}
        }
        // Keep automatic sync paused until the sheet is actually dismissed.
        return false
    }
    func signOut(_ site:Site)async{
        revisions[site,default:0]+=1
        if site == .red {preferences.removeObject(forKey:RedSite.key)}
        preferences.set(false,forKey:key(site))
        paused.insert(site)
        for c in native.cookies ?? [] where Self.belongs(c,to:site) {native.deleteCookie(c)}
        for c in await web.allCookies() where Self.belongs(c,to:site){await web.deleteCookie(c)}
        let store=WKWebsiteDataStore.default()
        let types=WKWebsiteDataStore.allWebsiteDataTypes()
        let records=await store.dataRecords(ofTypes:types)
        let matches=records.filter{URL(string:"https://"+$0.displayName).map(Site.detect)==site}
        await store.removeData(ofTypes:types,for:matches)
        resume(site)
    }
}
