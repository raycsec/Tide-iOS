import SwiftUI

struct PhotoOptions:View {
    let image:Resource
    let site:Site
    let preference:String
    let choices:[PhotoVersion]
    @Binding var choice:URL?
    var loaded:(([PhotoVersion])->Void)?=nil
    @State private var refreshed:[PhotoVersion]?
    @State private var loading=false
    private var available:[PhotoVersion]{refreshed ?? choices}
    @Environment(\.dismiss) private var dismiss
    private var live:Bool { !image.motion.isEmpty || image.kind == .live }
    private var displayed:[PhotoVersion] {
        var seen=Set<String>()
        let sorted=PhotoVersion.ranked(available,preference:"AUTO",live:live)
        return sorted.filter{v in
            let key=v.format+"|"+v.resolution+"|"+String(v.bytes ?? 0)
            return seen.insert(key).inserted
        }
    }
    private var follow:Resource {
        PhotoVersion.resolve(image,versions:available,preference:preference,manual:nil)
    }
    var body:some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        choice=nil;dismiss()
                    }label:{
                        HStack {
                            VStack(alignment:.leading,spacing:5){
                                Text(tr("跟随偏好")+" · "+preference).font(.headline).foregroundStyle(.primary)
                                Text(follow.quality).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if choice==nil {Image(systemName:"checkmark").foregroundStyle(Color.tide)}
                        }.contentShape(.rect)
                    }.buttonStyle(.plain)
                } footer:{
                    Text(live ? tr("实况优先使用可配对的 JPEG 原件。"):tr("只影响这张图片，文件按源站格式保存。"))
                }
                Section("可用版本"){
                    ForEach(displayed){v in
                        let enabled = !live || v.format=="JPEG" || v.url==follow.urls.first
                        Button {
                            choice=v.url;dismiss()
                        }label:{
                            HStack(spacing:12) {
                                VStack(alignment:.leading,spacing:4){
                                    Text(v.format).font(.headline).foregroundStyle(.primary)
                                    Text(v.resolution).font(.subheadline).foregroundStyle(.secondary)
                                    if site == .red && (v.url.host ?? "").hasPrefix("sns-webpic-"){
                                        Text("网页版本").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                FileSizeText(sources:[v.url,image.motion.first].compactMap{$0},site:site)
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Image(systemName:"checkmark").foregroundStyle(Color.tide).opacity(choice==v.url ? 1:0)
                            }.contentShape(.rect)
                        }.buttonStyle(.plain).disabled(!enabled)
                            .accessibilityIdentifier("photo.version."+v.format+"."+String(v.w))
                    }
                    if displayed.isEmpty {
                        if loading {PreviewWait()}
                        else if available.isEmpty && image.urls.count>1 {Text("未读取到其他规格，保留源文件。").foregroundStyle(.secondary)}
                        else {Text("保留源文件").foregroundStyle(.secondary)}
                    }
                }
            }.navigationTitle("图片规格").navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.confirmationAction){Button("完成"){dismiss()}.accessibilityIdentifier("photo.options.done")}}
        }
        .task(id:image.id) {
            guard choices.isEmpty else{return}
            loading=true
            let result=await PhotoInspector.inspect(image,site:site)
            guard !Task.isCancelled else{return}
            refreshed=result;loading=false
            loaded?(result)
        }
        .presentationDetents([.medium,.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor:.systemGroupedBackground))
    }
}
