import AuthenticationServices
import Security
import CryptoKit
import SwiftUI
import Combine

private struct GoogleGrant:Codable {
    let client:String
    let access:String
    let refresh:String?
    let expires:Date
    static let query:[String:Any]=[
        kSecClass as String:kSecClassGenericPassword,
        kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "Tide")+".youtube",
        kSecAttrAccount as String:"account"
    ]
    static func load()->Self? {
        var q=query
        q[kSecReturnData as String]=true
        var found:CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&found)==errSecSuccess,let data=found as? Data else{return nil}
        return try? JSONDecoder().decode(Self.self,from:data)
    }
    static func delete(){SecItemDelete(query as CFDictionary)}
    func save()throws {
        let values:[String:Any]=[kSecValueData as String:try JSONEncoder().encode(self),
                                 kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var code=SecItemUpdate(Self.query as CFDictionary,values as CFDictionary)
        if code==errSecItemNotFound {
            code=SecItemAdd(Self.query.merging(values){_,new in new} as CFDictionary,nil)
        }
        guard code==errSecSuccess else{throw Problem("无法保存授权，请检查签名。")}
    }
}

// A Safari card owns its web session. This state describes only the separate
// read-only OAuth grant, never an inference from opening or closing the card.
private enum ChannelResponse:Equatable {
    case channel(String), noChannel, unauthorized, unavailable, disabledAPI
    static func read(status:Int,body:Object)->Self {
        if status==401 {
            if body.obj("error").rows("errors").contains(where:{$0.str("reason")=="youtubeSignupRequired"}){
                return .noChannel
            }
            return .unauthorized
        }
        if status==403 {
            let error=body.obj("error")
            if error.rows("errors").contains(where:{$0.str("reason")=="accessNotConfigured"}) ||
                error.rows("details").contains(where:{$0.str("reason")=="SERVICE_DISABLED"}) {
                return .disabledAPI
            }
        }
        guard status==200 else{return .unavailable}
        guard let items=body["items"] as? [Object] else{
            return body.obj("pageInfo").str("totalResults")=="0" ? .noChannel:.unavailable
        }
        guard let item=items.first else{return .noChannel}
        let name=item.obj("snippet").str("title").trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty || !item.str("id").isEmpty else{return .unavailable}
        return .channel(name)
    }
}

@MainActor private final class SignInPresentation: NSObject, ASWebAuthenticationPresentationContextProviding {
    let anchor: UIWindow
    init(_ anchor: UIWindow) { self.anchor = anchor }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }
}

@MainActor final class YouTubeAccount:NSObject,ObservableObject {
    static let shared=YouTubeAccount()
    private enum GrantState {
        case none,checking,linked,noChannel,expired,unavailable
    }
    private struct ExpiredGrant:LocalizedError {
        var errorDescription:String? {tr("频道授权已失效")}
    }
    @Published private var state:GrantState = .none
    @Published private var channel=""
    @Published private(set) var status=""
    @Published private(set) var busy=false
    var settingsStatus:String {
        switch state {
        case .none:return tr("网页版")
        case .checking:return tr("验证中")
        case .linked:return tr("频道已授权")
        case .noChannel:return tr("账号无频道")
        case .expired:return tr("频道授权已失效")
        case .unavailable:return tr("频道待验证")
        }
    }
    var showGrant:Bool {state != .none}
    var channelTitle:String {state == .linked ? channel:""}
    var needsAttention:Bool {state == .expired || state == .unavailable}
    private var auth:ASWebAuthenticationSession?
    private var presentation:SignInPresentation?
    private var generation=UUID()
    private var pendingRequest:Task<(Data,HTTPURLResponse),Error>?
    private let network:URLSession = {
        let config=URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies=false
        config.httpCookieStorage=nil
        config.urlCache=nil
        config.timeoutIntervalForRequest=12
        config.timeoutIntervalForResource=24
        return URLSession(configuration:config)
    }()
    var client:String {
        UserDefaults.standard.string(forKey:"youtube.client") ?? Bundle.main.object(forInfoDictionaryKey:"GIDClientID") as? String ?? ""
    }
    private func encode(_ data:Data)->String {
        data.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
    }
    private func random()throws->String {
        var octets=[UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault,32,&octets)==errSecSuccess else{throw Problem("无法开始授权。")}
        return encode(Data(octets))
    }
    func signIn(_ value:String){
        guard !busy else{return}
        let clientID=value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard clientID.range(of:#"^[0-9]+-[a-zA-Z0-9_-]+\.apps\.googleusercontent\.com$"#,options:.regularExpression) != nil else{
            status=tr("请填写 iOS 客户端 ID。");return
        }
        guard let anchor=UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first(where:{$0.activationState == .foregroundActive})?.keyWindow,
              let verifier=try? random(),let nonce=try? random() else{status=tr("无法开始授权。");return}
        let challenge=encode(Data(SHA256.hash(data:Data(verifier.utf8))))
        let scheme=clientID.split(separator:".").reversed().joined(separator:".")
        let redirect=scheme+":/oauthredirect"
        let params=["client_id":clientID,"redirect_uri":redirect,"response_type":"code","state":nonce,
                    "scope":"https://www.googleapis.com/auth/youtube.readonly",
                    "code_challenge_method":"S256","code_challenge":challenge,"access_type":"offline","prompt":"consent"]
        var parts=URLComponents(string:"https://accounts.google.com/o/oauth2/v2/auth")!
        parts.queryItems=params.map{URLQueryItem(name:$0.key,value:$0.value)}
        guard let address=parts.url else{return}
        status="";busy=true;presentation=SignInPresentation(anchor)
        let ticket=UUID();generation=ticket
        let session=ASWebAuthenticationSession(url:address,callbackURLScheme:scheme){[weak self] url,error in
            Task{@MainActor in
                guard let self=self,self.generation==ticket else{return}
                defer {if self.generation==ticket {self.busy=false;self.auth=nil;self.presentation=nil}}
                if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {return}
                guard error==nil,let url=url,url.scheme==scheme,url.host==nil,url.path=="/oauthredirect",
                      let items=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,
                      !items.contains(where:{$0.name=="error"}),items.first(where:{$0.name=="state"})?.value==nonce,
                      let code=items.first(where:{$0.name=="code"})?.value,!code.isEmpty else{
                    self.status=tr("授权未完成。");return
                }
                do {
                    let grant=try await self.exchange(clientID,["grant_type":"authorization_code","code":code,"code_verifier":verifier,"redirect_uri":redirect],existing:nil)
                    guard self.generation==ticket else{return}
                    try grant.save()
                    UserDefaults.standard.set(clientID,forKey:"youtube.client")
                    self.channel=""
                    self.state = .checking
                    try await self.verify(grant,ticket:ticket,mayRefresh:false)
                }catch {
                    guard self.generation==ticket else{return}
                    if self.state == .checking {self.verificationFailed(error)}
                    else {self.status=error.localizedDescription}
                }
            }
        }
        session.presentationContextProvider=presentation
        auth=session
        if !session.start(){auth=nil;presentation=nil;busy=false;status=tr("无法开始授权。")}
    }
    // A sign-out can interrupt either the token request or the channel lookup.
    // The old generation must never clear a newer request after cancellation.
    private func receive(_ request:URLRequest,limit:Int)async throws->(Data,HTTPURLResponse) {
        try Task.checkCancellation()
        let ticket=generation
        let worker=Task.detached(priority:.userInitiated) { [network] in
            try await AccountResponse.read(request,using:network,limit:limit)
        }
        pendingRequest=worker
        defer {if generation==ticket {pendingRequest=nil}}
        let result=try await withTaskCancellationHandler {
            try await worker.value
        } onCancel:{worker.cancel()}
        try Task.checkCancellation()
        guard generation==ticket else{throw CancellationError()}
        return result
    }
    private func exchange(_ id:String,_ params:[String:String],existing:String?)async throws->GoogleGrant{
        var request=URLRequest(url:URL(string:"https://oauth2.googleapis.com/token")!)
        request.httpMethod="POST"
        request.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        var parts=URLComponents()
        parts.queryItems=(params.merging(["client_id":id]){$1}).map{URLQueryItem(name:$0.key,value:$0.value)}
        request.httpBody=parts.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B").data(using:.utf8)
        let (data,response)=try await receive(request,limit:64*1024)
        let result=try JSONSerialization.jsonObject(with:data) as? Object ?? [:]
        if result.str("error")=="invalid_grant",existing != nil {throw ExpiredGrant()}
        let token=result.str("access_token")
        guard response.statusCode==200,!token.isEmpty else{throw Problem("授权未完成。")}
        return GoogleGrant(client:id,access:token,refresh:result["refresh_token"] as? String ?? existing,
                           expires:Date(timeIntervalSinceNow:Double(result.num("expires_in"))))
    }
    private func lookup(_ grant:GoogleGrant)async throws->ChannelResponse {
        var r=URLRequest(url:URL(string:"https://youtube.googleapis.com/youtube/v3/channels?part=snippet&mine=true&maxResults=1")!)
        r.setValue("Bearer "+grant.access,forHTTPHeaderField:"Authorization")
        let (data,response)=try await receive(r,limit:256*1024)
        let body=(try? JSONSerialization.jsonObject(with:data) as? Object) ?? [:]
        return ChannelResponse.read(status:response.statusCode,body:body)
    }
    private func verify(_ grant:GoogleGrant,ticket:UUID,mayRefresh:Bool) async throws {
        // A valid, unexpired access token may have been rejected early. Refresh
        // at most once, and keep transient failures separate from revocation.
        let result:ChannelResponse
        if mayRefresh && grant.expires.timeIntervalSinceNow<90 && grant.refresh != nil {
            result = .unauthorized
        } else {
            result=try await lookup(grant)
        }
        guard generation==ticket else{return}
        status=""
        switch result {
        case .channel(let title):
            channel=title
            state = .linked
        case .noChannel:
            channel=""
            state = .noChannel
        case .unauthorized:
            guard mayRefresh,let token=grant.refresh,!token.isEmpty else{state = .expired;return}
            let updated=try await exchange(grant.client,["grant_type":"refresh_token","refresh_token":token],existing:token)
            guard generation==ticket else{return}
            try updated.save()
            try await verify(updated,ticket:ticket,mayRefresh:false)
        case .disabledAPI:
            state = .unavailable
            status=tr("请检查 YouTube Data API。")
        case .unavailable:
            state = .unavailable
            status=tr("暂无法验证")
        }
    }
    private func verificationFailed(_ error:Error){
        if error is ExpiredGrant {
            state = .expired
            status=""
        }else{
            state = .unavailable
            status=error is URLError ? tr("网络异常"):error.localizedDescription
        }
    }
    func check()async{
        guard !busy else{return}
        guard let grant=GoogleGrant.load() else{state = .none;channel="";status="";return}
        let ticket=generation
        busy=true;state = .checking
        defer {if generation==ticket {busy=false}}
        do{
            try await verify(grant,ticket:ticket,mayRefresh:true)
        }catch{
            guard generation==ticket else{return}
            verificationFailed(error)
        }
    }
    func clientEdited(){
        guard !busy else{return}
        status=""
    }
    func signOut(){
        generation=UUID()
        pendingRequest?.cancel();pendingRequest=nil
        auth?.cancel();auth=nil;presentation=nil
        GoogleGrant.delete()
        state = .none;busy=false;status="";channel=""
    }
}

struct YouTubeAccountView:View {
    @ObservedObject private var account=YouTubeAccount.shared
    @State private var clientID=YouTubeAccount.shared.client
    @State private var page:YouTubePage?
    var body:some View {
        Form{
            Section {
                Button {page = .home} label:{
                    Label("浏览 YouTube",systemImage:"play.rectangle")
                }
                Button {page = .studio} label:{
                    Label("YouTube Studio",systemImage:"chart.bar")
                }
            } footer:{Text("点网页左上角头像，在系统卡片中登录。")}
            Section {
                if account.showGrant {
                    LabeledContent("频道授权",value:account.settingsStatus)
                    if !account.channelTitle.isEmpty {Text(verbatim:account.channelTitle)}
                    if account.needsAttention {
                        Button("重新验证"){Task{await account.check()}}.disabled(account.busy)
                    }
                }
                DisclosureGroup(account.showGrant ? tr("更新频道授权"):tr("授权拾流读取频道")){
                    TextField("iOS OAuth Client ID",text:$clientID).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(account.busy)
                        .onChange(of:clientID){_,_ in account.clientEdited()}
                    LabeledContent("Bundle ID",value:Bundle.main.bundleIdentifier ?? "").textSelection(.enabled)
                    Button("使用 Google 账号登录"){account.signIn(clientID)}
                        .disabled(account.busy || clientID.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    Text("客户端 ID 须匹配包名，并启用 YouTube Data API。").font(.footnote).foregroundStyle(.secondary)
                }
                if !account.status.isEmpty {Text(account.status).font(.footnote).foregroundStyle(.secondary)}
                if account.showGrant {Button("移除本机授权",role:.destructive){account.signOut()}}
            } footer:{Text("网页登录与频道授权相互独立。")}
        }.navigationTitle("YouTube").navigationBarTitleDisplayMode(.inline)
        .onAppear{if !account.showGrant {account.clientEdited()}}
        .refreshable{await account.check()}
        .sheet(item:$page,onDismiss:{Task{await account.check()}}){site in
            YouTubeBrowser(page:site)
                .presentationDetents([.large]).presentationDragIndicator(.visible)
        }
        #if DEBUG && targetEnvironment(simulator)
        .task {
            if ProcessInfo.processInfo.arguments.contains("-YouTubeProbe"){
                assert(ChannelResponse.read(status:200,body:["items":[["snippet":["title":"Sample"]]]]) == .channel("Sample"))
                assert(ChannelResponse.read(status:200,body:["items":[Object]()]) == .noChannel)
                assert(ChannelResponse.read(status:200,body:["pageInfo":["totalResults":0]]) == .noChannel)
                assert(ChannelResponse.read(status:401,body:["error":["errors":[["reason":"youtubeSignupRequired"]]]]) == .noChannel)
                assert(ChannelResponse.read(status:401,body:[:]) == .unauthorized)
                assert(ChannelResponse.read(status:403,body:[:]) == .unavailable)
                assert(ChannelResponse.read(status:429,body:[:]) == .unavailable)
                assert(ChannelResponse.read(status:403,body:["error":["details":[["reason":"SERVICE_DISABLED"]]]]) == .disabledAPI)
                assert(YouTubeNavigation.destination(YouTubePage.home.address) == .website)
                assert(YouTubeNavigation.destination(YouTubePage.studio.address) == .website)
                assert(YouTubeNavigation.destination(YouTubePage.home.accountAddress) == .account)
                assert(YouTubeNavigation.destination(URL(string:"https://accounts.google.com/")) == .account)
                assert(YouTubeNavigation.destination(URL(string:"https://www.youtube.com.example.org/")) == .reject)
                assert(ChannelResponse.read(status:200,body:[:]) == .unavailable)
                try? await Task.sleep(for:.milliseconds(650))
                page = .home
            }
        }
        #endif
    }
}
