import SwiftUI

struct AboutView:View {
    private static func info(_ key:String)->String {
        Bundle.main.object(forInfoDictionaryKey:key) as? String ?? "–"
    }
    static var version:String {info("CFBundleShortVersionString")}
    private let repository=URL(string:"https://github.com/raycsec/Tide-iOS")!
    private static var icon:UIImage? {
        let icons=Bundle.main.object(forInfoDictionaryKey:"CFBundleIcons") as? [String:Any]
        let primary=icons?["CFBundlePrimaryIcon"] as? [String:Any]
        let files=primary?["CFBundleIconFiles"] as? [String]
        return UIImage(named:files?.last ?? "AppIcon60x60")
    }
    var body:some View {
        List {
            VStack(spacing:10) {
                if let icon=Self.icon {
                    Image(uiImage:icon).resizable().scaledToFit().frame(width:80,height:80)
                        .clipShape(.rect(cornerRadius:18,style:.continuous)).accessibilityHidden(true)
                }else{
                    Image(systemName:"arrow.down.square.fill").font(.system(size:66)).foregroundStyle(Color.tide)
                }
                Text(verbatim:Self.info("CFBundleDisplayName")).font(.title2.bold())
                Text("在本机解析并保存图片、视频和实况。")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }.padding(.vertical,12).frame(maxWidth:.infinity).listRowBackground(Color.clear)
            Section("应用信息"){
                LabeledContent("版本号",value:Self.version)
                LabeledContent("构建号",value:Self.info("CFBundleVersion"))
                LabeledContent("Bundle ID",value:Bundle.main.bundleIdentifier ?? "–").textSelection(.enabled)
            }
            Section {
                Link(destination:repository){
                    HStack {
                        VStack(alignment:.leading,spacing:4) {
                            Text("源码地址").foregroundStyle(.primary)
                            Text(verbatim:"github.com/raycsec/Tide-iOS").font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName:"arrow.up.right").font(.footnote)
                    }.contentShape(.rect)
                }
                NavigationLink {
                    ScrollView {
                        Text(verbatim:Self.license).font(.body).textSelection(.enabled)
                            .frame(maxWidth:680,alignment:.leading).padding(20)
                    }.navigationTitle("MIT License").navigationBarTitleDisplayMode(.inline)
                } label:{LabeledContent("开源协议",value:"MIT")}
            } header:{Text("源码与许可")} footer:{Text("私有仓库，仅限已授权账号访问。")}
        }.navigationTitle("关于拾流").navigationBarTitleDisplayMode(.inline)
    }
    private static let license:String={
        guard let url=Bundle.main.url(forResource:"LICENSE",withExtension:"md"),
              let text=try? String(contentsOf:url,encoding:.utf8)
        else{return "https://github.com/raycsec/Tide-iOS/blob/main/LICENSE.md"}
        return text
    }()
}
