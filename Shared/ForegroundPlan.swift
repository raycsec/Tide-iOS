import Foundation

/// Warm only the selected rendition. The transfer never waits on this hint.
/// A preview task and a confirmation task can share one short-lived request.
actor ForegroundPlan {
    private static let shared=ForegroundPlan()
    private var inFlight=[URL:Task<Void,Never>]()
    private var attempted=[URL:ContinuousClock.Instant]()
    private let session:URLSession

    private init(){
        let configuration=URLSessionConfiguration.ephemeral
        configuration.urlCache=nil
        configuration.httpCookieStorage=HTTPCookieStorage.shared
        configuration.httpMaximumConnectionsPerHost=2
        configuration.timeoutIntervalForRequest=4
        configuration.timeoutIntervalForResource=6
        session=URLSession(configuration:configuration)
    }

    static func canProbe(_ url:URL)->Bool {
        guard url.scheme?.lowercased()=="https",let host=url.host?.lowercased(),
              !host.isEmpty,url.user==nil,url.password==nil else{return false}
        let name=host.trimmingCharacters(in:CharacterSet(charactersIn:"."))
        return !["example.org","example.com","example.net","invalid","localhost","test"].contains {
            name==$0 || name.hasSuffix("."+$0)
        }
    }

    static func prepare(_ item:Resource,site:Site) async {
        guard !Task.isCancelled,item.kind == .video,item.stream==nil,
              (Space.defaults.object(forKey:"lanes") as? Int ?? 4)>1,
              let url=item.urls.first,canProbe(url),SizeHeader.rangeProof(url)==nil else{return}
        if let length=SizeHeader.declared(url),!SegmentPlan.eligible(length) {return}
        await shared.probe(url,site:site)
    }

    private func probe(_ url:URL,site:Site) async {
        if let active=inFlight[url] {await active.value;return}
        let now=ContinuousClock.now
        attempted=attempted.filter{$0.value>now}
        guard attempted[url]==nil,attempted.count<32,SizeHeader.rangeProof(url)==nil else{return}
        attempted[url]=now.advanced(by:.seconds(20))
        let connection=session
        let task=Task(priority:.utility){
            var request=Resolver.request(url,site:site)
            request.timeoutInterval=4
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("bytes=0-0",forHTTPHeaderField:"Range")
            request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            do {
                let (stream,response)=try await connection.bytes(for:request)
                // Stop on headers even if a server ignores Range and sends 200.
                stream.task.cancel()
                guard let http=response as? HTTPURLResponse else{return}
                SizeHeader.recordRange(http,for:url)
            }catch { /* The normal download still has its own first-range path. */ }
        }
        inFlight[url]=task
        await task.value
        inFlight[url]=nil
    }
}
