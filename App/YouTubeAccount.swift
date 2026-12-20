import AuthenticationServices
import Security
import CryptoKit
import SwiftUI
import Combine
import SafariServices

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
    case channel(String), noChannel, unauthorized, unavailable
    static func read(status:Int,body:Object)->Self {
        if status==401 {
            if body.obj("error").rows("errors").contains(where:{$0.str("reason")=="youtubeSignupRequired"}){
                return .noChannel
            }
            return .unauthorized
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

@MainActor final class YouTubeAccount:NSObject,ObservableObject,ASWebAuthenticationPresentationContextProviding {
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
    private var window:UIWindow?
    private var generation=UUID()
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
    func presentationAnchor(for session:ASWebAuthenticationSession)->ASPresentationAnchor {
        window ?? UIWindow(frame:.zero)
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
        status="";busy=true;window=anchor
        let ticket=UUID();generation=ticket
        let session=ASWebAuthenticationSession(url:address,callbackURLScheme:scheme){[weak self] url,error in
            Task{@MainActor in
                guard let self=self,self.generation==ticket else{return}
                defer {if self.generation==ticket {self.busy=false;self.auth=nil;self.window=nil}}
                if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {return}
                guard let url=url,url.scheme==scheme,url.host==nil,url.path=="/oauthredirect",
                      let items=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,
                      items.first(where:{$0.name=="state"})?.value==nonce,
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
        session.presentationContextProvider=self
        auth=session
        if !session.start(){auth=nil;window=nil;busy=false;status=tr("无法开始授权。")}
    }
    private func exchange(_ id:String,_ params:[String:String],existing:String?)async throws->GoogleGrant{
        var request=URLRequest(url:URL(string:"https://oauth2.googleapis.com/token")!)
        request.httpMethod="POST"
        request.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        var parts=URLComponents()
        parts.queryItems=(params.merging(["client_id":id]){$1}).map{URLQueryItem(name:$0.key,value:$0.value)}
        request.httpBody=parts.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B").data(using:.utf8)
        let (data,response)=try await network.data(for:request)
        let result=try JSONSerialization.jsonObject(with:data) as? Object ?? [:]
        if result.str("error")=="invalid_grant",existing != nil {throw ExpiredGrant()}
        let token=result.str("access_token")
        guard (response as? HTTPURLResponse)?.statusCode==200,!token.isEmpty else{throw Problem("授权未完成。")}
        return GoogleGrant(client:id,access:token,refresh:result["refresh_token"] as? String ?? existing,
                           expires:Date(timeIntervalSinceNow:Double(result.num("expires_in"))))
    }
    private func lookup(_ grant:GoogleGrant)async throws->ChannelResponse {
        var r=URLRequest(url:URL(string:"https://youtube.googleapis.com/youtube/v3/channels?part=snippet&mine=true&maxResults=1")!)
        r.setValue("Bearer "+grant.access,forHTTPHeaderField:"Authorization")
        let (data,response)=try await network.data(for:r)
        let body=(try? JSONSerialization.jsonObject(with:data) as? Object) ?? [:]
        return ChannelResponse.read(status:(response as? HTTPURLResponse)?.statusCode ?? 0,body:body)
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
        case .unavailable:
            state = .unavailable
            status=tr("请检查 YouTube Data API。")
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
        auth?.cancel();auth=nil;window=nil
        GoogleGrant.delete()
        state = .none;busy=false;status="";channel=""
    }
}

private enum YouTubePage:String,Identifiable {
    case account="https://www.youtube.com/account"
    case studio="https://studio.youtube.com/"
    var id:String {rawValue}
}

private struct YouTubeLoginSheet:UIViewControllerRepresentable {
    let page:YouTubePage
    @Binding var presented:YouTubePage?
    final class Coordinator:NSObject,SFSafariViewControllerDelegate {
        let presented:Binding<YouTubePage?>
        init(_ presented:Binding<YouTubePage?>){self.presented=presented}
        func safariViewControllerDidFinish(_ controller:SFSafariViewController){presented.wrappedValue=nil}
        #if DEBUG && targetEnvironment(simulator)
        func safariViewController(_ controller:SFSafariViewController,didCompleteInitialLoad didLoadSuccessfully:Bool){
            guard ProcessInfo.processInfo.arguments.contains("-YouTubeProbe") else{return}
            let state=didLoadSuccessfully ? "loaded":"network unavailable"
            try? ("Safari sheet: "+state+"\n").write(to:URL.documentsDirectory.appendingPathComponent("safari.txt"),atomically:true,encoding:.utf8)
        }
        #endif
    }
    func makeCoordinator()->Coordinator {Coordinator($presented)}
    func makeUIViewController(context:Context)->SFSafariViewController {
        let browser=SFSafariViewController(url:URL(string:page.rawValue)!)
        browser.dismissButtonStyle = .done
        browser.delegate=context.coordinator
        return browser
    }
    func updateUIViewController(_ controller:SFSafariViewController,context:Context){}
}

struct YouTubeAccountView:View {
    @ObservedObject private var account=YouTubeAccount.shared
    @State private var clientID=YouTubeAccount.shared.client
    @State private var page:YouTubePage?
    var body:some View {
        Form{
            Section {
                Button {page = .account} label:{
                    Label("YouTube 账号",systemImage:"person.crop.circle")
                }
                Button {page = .studio} label:{
                    Label("YouTube Studio",systemImage:"play.rectangle")
                }
            } footer:{Text("网页登录状态请在 YouTube 账号中查看。")}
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
            } footer:{Text("频道授权独立于网页登录。")}
        }.navigationTitle("YouTube").navigationBarTitleDisplayMode(.inline)
        .onAppear{if !account.showGrant {account.clientEdited()}}
        .refreshable{await account.check()}
        .sheet(item:$page,onDismiss:{Task{await account.check()}}){site in
            YouTubeLoginSheet(page:site,presented:$page).ignoresSafeArea()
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
                assert(ChannelResponse.read(status:200,body:[:]) == .unavailable)
                try? await Task.sleep(for:.milliseconds(650))
                page = .account
            }
        }
        #endif
    }
}
