import SwiftUI
import ActivityKit
import Photos
import UserNotifications

/// The foreground scene and a foreground clipboard intent can launch together.
/// Use one system request. The OS stores the choice, including a denial.
@MainActor enum LaunchAccess {
    private static var pending:Task<Void,Never>?

    static func request()async {
        if let pending {await pending.value;return}
        let task=Task { @MainActor in
            #if !targetEnvironment(simulator)
            let center=UNUserNotificationCenter.current()
            let status=await center.notificationSettings()
            if status.authorizationStatus == .notDetermined {
                _=try? await center.requestAuthorization(options:[.alert])
            }
            #endif
            guard PHPhotoLibrary.authorizationStatus(for:.readWrite) == .notDetermined else{return}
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
    @State private var notices=false
    @State private var lastShare=ShareAccess.lastVisit
    @State private var report=BackgroundStatus.latest()
    @State private var lowPower=ProcessInfo.processInfo.isLowPowerModeEnabled
    @ObservedObject private var continued=ContinuedDownloads.shared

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
        Task {
            let settings=await UNUserNotificationCenter.current().notificationSettings()
            notices=settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
        }
        lastShare=ShareAccess.lastVisit
        report=BackgroundStatus.latest()
        lowPower=ProcessInfo.processInfo.isLowPowerModeEnabled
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
                Text("仅预览和核对拾流保存且允许访问的项目。")
            }
            Section {
                LabeledContent("剪贴板识别",value:clipboard ? tr("由系统确认"):tr("已关闭"))
                LabeledContent("实时活动",value:!activity ? tr("已关闭"):allowed ? tr("可用"):tr("未允许"))
                LabeledContent("下载结果通知",value:notices ? tr("已开启"):tr("已关闭"))
            } footer:{
                Text("实时活动显示进度。每批仅在完成或出错时通知一次，轻点查看本次下载。粘贴提示由系统显示。")
            }
            Section {
                LabeledContent("传输方式",value:continued.mode)
                LabeledContent("后台刷新",value:refresh == .available ? tr("可用"):refresh == .restricted ? tr("受限制"):tr("已关闭"))
                LabeledContent("低电量模式",value:lowPower ? tr("已开启"):tr("已关闭"))
                if let report {LabeledContent("上次后台下载",value:report.label)}
            } header:{
                Text("后台下载")
            } footer:{
                Text("进度可能延后更新。请勿从多任务界面划掉拾流。")
            }
            Section {
                LabeledContent("主应用共享容器",value:Space.shared == nil ? tr("不可用"):tr("可用"))
                if let lastShare {
                    LabeledContent("分享扩展上次访问") {
                        Text(lastShare,format:.dateTime.month().day().hour().minute())
                    }
                }
                LabeledContent("App 群组") {
                    Text(verbatim:Space.group).font(.footnote.monospaced()).textSelection(.enabled)
                }
            } header:{Text("分享扩展")} footer:{
                if Space.shared == nil {
                    Text("分享扩展无法访问共享容器。要在后台下载，请把链接粘贴到拾流。")
                } else if lastShare == nil {
                    Text("从其他应用分享链接后，可在这里查看扩展访问时间。")
                } else {
                    Text("主应用和分享扩展需使用同一 App 群组。")
                }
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
