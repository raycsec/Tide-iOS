#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import UserNotifications

@MainActor struct ShareProbe: View {
    @State private var items: [Transfer] = []
    var body: some View {
        NavigationStack {
            if !items.isEmpty { SharePanel(items: items,center:Transfers.shared,close:{}) }
        }
        .tint(.tide)
        .task {
            let post=SimulatorProbe.example()
            let video=Resource(kind:.video,urls:[URL(string:"https://example.org/file.mp4")!],
                audio:[URL(string:"https://example.org/sound.m4a")!],preview:post.cover,w:1920,h:1080,fps:29.97)
            var task=Transfer(title:"山间日落 · Sunset",site:.bili,asset:video,album:true,retries:2,source:post.source)
            task.asset.preview=nil
            let packet=ShareDelivery(title:task.title,plans:[task])
            do {
                let content=UNMutableNotificationContent()
                content.userInfo=["tide.selection":try packet.payload()]
                let request=UNNotificationRequest(identifier:packet.identifier,content:content,trigger:nil)
                let other=UNNotificationRequest(identifier:"other",content:content,trigger:nil)
                guard let decoded=ShareDelivery.read(request), ShareDelivery.read(other)==nil,
                      let restored=decoded.selection.first?.transfer(retries:2),
                      restored.id==task.id, restored.session==Space.mainID, restored.asset==task.asset,
                      restored.album, restored.phase == .waiting else { return }
                let batch=UUID()
                var results=DownloadResults()
                results.begin(task.id,in:batch)
                guard let result=results.finish(task.id,in:batch,as:.saved)?.request,
                      result.trigger==nil,result.content.userInfo.isEmpty,
                      let route=ShareDelivery.read(result),route.id==batch,route.selection.isEmpty else {return}
                let mixed=UNNotificationRequest(identifier:result.identifier,content:content,trigger:nil)
                let scheduled=UNNotificationRequest(identifier:result.identifier,content:content,
                    trigger:UNTimeIntervalNotificationTrigger(timeInterval:1,repeats:false))
                guard ShareDelivery.read(mixed)?.selection.isEmpty == true,
                      ShareDelivery.read(scheduled)==nil else {return}
                task.asset=video
                guard (try? ShareDelivery(title:"",plans:[task]).payload())==nil else { return }
                var saved=task
                saved.phase = .finished;saved.progress=1;saved.saved=true
                if ProcessInfo.processInfo.arguments.contains("-ShareBatchProbe") {
                    var active=task
                    active.id=UUID();active.phase = .running;active.progress=0.61
                    var local=saved
                    local.id=UUID();local.saved=false;local.asset=post.images[0]
                    var failed=task
                    failed.id=UUID();failed.phase = .failed;failed.message=tr("无法连接服务器")
                    items=[active,saved,local,failed]
                } else {
                    try FileManager.default.createDirectory(at:saved.folder,withIntermediateDirectories:true)
                    for file in [saved.primary,saved.secondary] {try Data([0]).write(to:file)}
                    items=[saved]
                }
                try Data("PASS".utf8).write(to:URL.documentsDirectory.appendingPathComponent("share-ready"))
            } catch { print("Share probe: \(error)") }
        }
    }
}
#endif
