import SwiftUI
import ActivityKit
import Photos

/// The foreground scene and a foreground clipboard intent can launch together.
/// Use one system request. The OS stores the choice, including a denial.
@MainActor enum LaunchAccess {
    private static var pending:Task<Void,Never>?

    static func request()async {
        if let pending {await pending.value;return}
        guard PHPhotoLibrary.authorizationStatus(for:.readWrite) == .notDetermined else{return}
        let task=Task { @MainActor in
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-LaunchProbe"){
                try? "PASS: first foreground requested Photos access\n".write(
                    to:URL.documentsDirectory.appendingPathComponent("launch.txt"),atomically:true,encoding:.utf8)
            }
            #endif
            _ = await PHPhotoLibrary.requestAuthorization(for:.readWrite)
        }
        pending=task
        await task.value
        pending=nil
    }
}

struct PermissionsView:View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @AppStorage("autoClip",store:Space.defaults) private var clipboard=true
    @AppStorage("activity",store:Space.defaults) private var activity=true
    @State private var photos=PHPhotoLibrary.authorizationStatus(for:.readWrite)
    @State private var add=PHPhotoLibrary.authorizationStatus(for:.addOnly)
    @State private var allowed=ActivityAuthorizationInfo().areActivitiesEnabled
    @State private var refresh=UIApplication.shared.backgroundRefreshStatus

    private func label(_ status:PHAuthorizationStatus)->String {
        switch status {
        case .authorized:return tr("已允许")
        case .limited:return tr("部分访问")
        case .restricted:return tr("受限制")
        case .denied:return tr("未允许")
        case .notDetermined:return tr("未询问")
        @unknown default:return tr("未知")
        }
    }
    private func update(){
        photos=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        add=PHPhotoLibrary.authorizationStatus(for:.addOnly)
        allowed=ActivityAuthorizationInfo().areActivitiesEnabled
        refresh=UIApplication.shared.backgroundRefreshStatus
    }
    var body:some View {
        Form {
            Section {
                LabeledContent("存入相册",value:label(add))
                LabeledContent("核对相册",value:label(photos))
                if photos == .notDetermined {
                    Button("允许核对相册"){Task{await LaunchAccess.request();update()}}
                }
            } header:{Text("系统相册")} footer:{
                Text("仅核对拾流保存且允许访问的项目。")
            }
            Section {
                LabeledContent("剪贴板识别",value:clipboard ? tr("由系统确认"):tr("已关闭"))
                LabeledContent("实时活动",value:!activity ? tr("已关闭"):allowed ? tr("可用"):tr("未允许"))
                LabeledContent("后台刷新",value:refresh == .available ? tr("可用"):refresh == .restricted ? tr("受限制"):tr("已关闭"))
            } footer:{
                Text("粘贴提示由系统在读取时显示。")
            }
            Section {
                Button {
                    if let url=URL(string:UIApplication.openSettingsURLString){openURL(url)}
                } label:{Label("打开系统设置",systemImage:"arrow.up.right.square")}
            }
        }.navigationTitle("权限管理").navigationBarTitleDisplayMode(.inline)
        .onChange(of:phase,initial:true){_,state in if state == .active {update()}}
        .refreshable{update()}
    }
}
