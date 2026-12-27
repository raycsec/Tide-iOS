import SwiftUI

/// Choices apply to the selection that opened the alert and are never stored
/// as preferences. Cancelling the alert cancels the entire submission.
struct LimitedPhotoQuestion {
    let prompt: RedPhoto.Prompt
    let answer: (RedPhoto.Choice) -> Void
}

extension View {
    func limitedPhotoAlert(_ question: Binding<LimitedPhotoQuestion?>) -> some View {
        alert("部分图片没有可用原图或高清版本", isPresented: Binding(
            get: { question.wrappedValue != nil },
            set: { if !$0 { question.wrappedValue = nil } }
        ), presenting: question.wrappedValue) { request in
            Button("跳过这些图片") { request.answer(.skip) }
            if request.prompt.previews > 0 {
                Button(fmt("保存预览图（%ld 张）", request.prompt.previews)) { request.answer(.preview) }
            }
            if request.prompt.watermarked > 0 {
                Button(fmt("保存带水印图（%ld 张）", request.prompt.watermarked)) { request.answer(.watermarked) }
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text(fmt("有 %ld 张图片需要选择。只保存所选版本，缺少该版本的图片将跳过。其他项目照常下载。", request.prompt.total))
        }
    }
}

struct PhotoOptions:View {
    let image:Resource
    let site:Site
    let source:URL
    let preference:String
    let choices:[PhotoVersion]
    @Binding var choice:URL?
    var loaded:(([PhotoVersion])->Void)?=nil
    @State private var refreshed:[PhotoVersion]?
    @State private var localSize:String?
    @State private var loading=false
    @State private var attempt=0
    private struct Request:Equatable {let id:UUID;let attempt:Int}
    private var available:[PhotoVersion]{refreshed ?? choices}
    private var incomplete:Bool {
        !Set(image.urls).isSubset(of:Set(available.map(\.url)))
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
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
                    if let limited = image.redLimited {
                        Text(limited.label + " · " + tr("下载时选择是否保存"))
                    } else {
                        Text(live ? tr("实况优先使用可配对的 JPEG 原件。"):tr("只影响这张图片，文件按源站格式保存。"))
                    }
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
                                    if let limited = image.redLimited {
                                        Text(limited.label).font(.caption).foregroundStyle(.secondary)
                                    } else if let count = image.redOriginalCount, image.urls.prefix(count).contains(v.url) {
                                        Text("平台原图").font(.caption).foregroundStyle(.secondary)
                                    } else if site == .red && (v.url.host ?? "").hasPrefix("sns-webpic-"){
                                        Text("网页版本").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Group {
                                    if let localSize {Text(localSize).monospacedDigit()}
                                    else if !live,let bytes=v.bytes,bytes>0 {
                                        Text(ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)).monospacedDigit()
                                    } else {
                                        FileSizeText(sources:[v.url,image.motion.first].compactMap{$0},site:site)
                                    }
                                }.font(.subheadline).foregroundStyle(.secondary)
                                Image(systemName:"checkmark").foregroundStyle(Color.tide).opacity(choice==v.url ? 1:0)
                            }.contentShape(.rect)
                        }.buttonStyle(.plain).disabled(!enabled)
                            .accessibilityIdentifier("photo.version."+v.format+"."+String(v.w))
                    }
                    if loading && incomplete {
                        PreviewWait().frame(maxWidth:.infinity,minHeight:44)
                    } else if incomplete {
                        if displayed.isEmpty {
                            Text(image.urls.count>1 ? tr("未读取到其他规格，保留源文件。"):tr("保留源文件"))
                                .foregroundStyle(.secondary)
                        }
                        Button("重新加载",systemImage:"arrow.clockwise"){attempt+=1}
                    }
                }
            }.navigationTitle("图片规格").navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.confirmationAction){Button("完成"){dismiss()}.accessibilityIdentifier("photo.options.done")}}
        }
        .task(id:Request(id:image.id,attempt:attempt)) {
            guard incomplete else{return}
            loading=true
            let preview=PreviewSource(image,site:site,source:source)
            if let local=await preview.soleSavedPhoto(),!Task.isCancelled {
                localSize=local.size
                refreshed=[local.version]
                loading=false
                return
            }
            guard !Task.isCancelled else{return}
            let result=await PhotoInspector.complete(image,site:site,known:available)
            guard !Task.isCancelled else{return}
            refreshed=result;loading=false
            loaded?(result)
        }
        // Let all common versions appear together without a second drag.
        .presentationDetents(image.urls.count>1 || typeSize.isAccessibilitySize ? [.large]:[.medium,.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor:.systemGroupedBackground))
    }
}
