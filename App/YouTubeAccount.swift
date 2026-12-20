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

@MainActor final class YouTubeAccount:NSObject,ObservableObject,ASWebAuthenticationPresentationContextProviding {
    static let shared=YouTubeAccount()
    @Published private(set) var state:AccountState = .offline
    @Published private(set) var channel=""
    @Published private(set) var status=""
    @Published private(set) var busy=false
    private var auth:ASWebAuthenticationSession?
    private var window:UIWindow?
    private var generation=UUID()
    private let network=URLSession(configuration:.ephemeral)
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
        let session=ASWebAuthenticationSession(url:address,callbackURLScheme:scheme){[weak self] url,_ in
            Task{@MainActor in
                guard let self=self,self.generation==ticket else{return}
                defer {self.busy=false;self.auth=nil;self.window=nil}
                guard let url=url,url.scheme==scheme,url.path=="/oauthredirect",
                      let items=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,
                      items.first(where:{$0.name=="state"})?.value==nonce,
                      let code=items.first(where:{$0.name=="code"})?.value else{
                    self.status=tr("授权未完成。");return
                }
                do {
                    let grant=try await self.exchange(clientID,["grant_type":"authorization_code","code":code,"code_verifier":verifier,"redirect_uri":redirect],existing:nil)
                    guard self.generation==ticket else{return}
                    try grant.save()
                    UserDefaults.standard.set(clientID,forKey:"youtube.client")
                    self.channel=""
                    try await self.verify(grant,ticket:ticket)
                }catch {
                    self.state = .uncertain;self.status=error.localizedDescription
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
        if result.str("error")=="invalid_grant" {throw Problem("登录已失效")}
        let token=result.str("access_token")
        guard (response as? HTTPURLResponse)?.statusCode==200,!token.isEmpty else{throw Problem("授权未完成。")}
        return GoogleGrant(client:id,access:token,refresh:result["refresh_token"] as? String ?? existing,
                           expires:Date(timeIntervalSinceNow:Double(result.num("expires_in"))))
    }
    private func verify(_ grant:GoogleGrant,ticket:UUID) async throws {
        var r=URLRequest(url:URL(string:"https://www.googleapis.com/youtube/v3/channels?part=snippet&mine=true&maxResults=1")!)
        r.setValue("Bearer "+grant.access,forHTTPHeaderField:"Authorization")
        let (data,response)=try await network.data(for:r)
        guard generation==ticket else{return}
        let code=(response as? HTTPURLResponse)?.statusCode
        if code==401 {state = .expired;return}
        guard code==200,let body=try JSONSerialization.jsonObject(with:data) as? Object else{throw Problem("无法验证频道，请检查 YouTube Data API 是否已启用。")}
        channel=body.rows("items").first?.obj("snippet").str("title") ?? ""
        state = .signedIn;status=""
    }
    func check()async{
        guard !busy else{return}
        guard var grant=GoogleGrant.load() else{state = .offline;return}
        let ticket=generation
        busy=true;state = .checking
        defer {busy=false}
        do{
            if grant.expires.timeIntervalSinceNow<90 {
                guard let token=grant.refresh else{state = .expired;return}
                grant=try await exchange(grant.client,["grant_type":"refresh_token","refresh_token":token],existing:token)
                guard generation==ticket else{return}
                try grant.save()
            }
            try await verify(grant,ticket:ticket)
        }catch{
            guard generation==ticket else{return}
            state=(error as? Problem)?.message=="登录已失效" ? .expired:.uncertain
            status=error.localizedDescription
        }
    }
    func signOut(){
        generation=UUID()
        auth?.cancel();auth=nil;window=nil
        GoogleGrant.delete()
        state = .offline;busy=false;status="";channel=""
    }
}

private struct YouTubeLoginSheet:UIViewControllerRepresentable {
    @Binding var presented:Bool
    final class Coordinator:NSObject,SFSafariViewControllerDelegate {
        let presented:Binding<Bool>
        init(_ presented:Binding<Bool>){self.presented=presented}
        func safariViewControllerDidFinish(_ controller:SFSafariViewController){presented.wrappedValue=false}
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
        let url=URL(string:"https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fwww.youtube.com%2F")!
        let browser=SFSafariViewController(url:url)
        browser.dismissButtonStyle = .done
        browser.delegate=context.coordinator
        return browser
    }
    func updateUIViewController(_ controller:SFSafariViewController,context:Context){}
}

struct YouTubeAccountView:View {
    @ObservedObject private var account=YouTubeAccount.shared
    @State private var clientID=YouTubeAccount.shared.client
    @State private var showLogin=false
    var body:some View {
        Form{
            Section {
                Button {showLogin=true} label:{
                    Label("登录 YouTube",systemImage:"person.crop.circle")
                }
                Link("YouTube Studio",destination:URL(string:"https://studio.youtube.com/")!)
            } footer:{Text("在官方网页登录，无需配置。网页登录状态仅供浏览器使用。")}
            Section {
                if account.state != .offline {
                    LabeledContent("账号状态",value:account.state.text)
                    if !account.channel.isEmpty {Text(account.channel)}
                    Button("退出登录",role:.destructive){account.signOut()}
                }
                DisclosureGroup("授权拾流读取频道"){
                    TextField("iOS OAuth Client ID",text:$clientID).textInputAutocapitalization(.never).autocorrectionDisabled()
                    LabeledContent("Bundle ID",value:Bundle.main.bundleIdentifier ?? "").textSelection(.enabled)
                    Button("使用 Google 账号登录"){account.signIn(clientID)}.disabled(account.busy || clientID.isEmpty)
                    if !account.status.isEmpty {Text(account.status).font(.footnote).foregroundStyle(.secondary)}
                    Text("使用与当前包名匹配的 iOS 客户端 ID，并启用 YouTube Data API。授权仅用于读取频道，不会解除下载限制。").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }.navigationTitle("YouTube").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented:$showLogin){
            YouTubeLoginSheet(presented:$showLogin).ignoresSafeArea()
                .presentationDetents([.large]).presentationDragIndicator(.visible)
        }
        #if DEBUG && targetEnvironment(simulator)
        .task {
            if ProcessInfo.processInfo.arguments.contains("-YouTubeProbe"){
                try? await Task.sleep(for:.milliseconds(650))
                showLogin=true
            }
        }
        #endif
    }
}
