import SwiftUI
import Photos

private extension CacheKind {
    var title: String {
        switch self {
        case .web: return tr("网页缓存")
        case .network: return tr("网络缓存")
        case .thumbnails: return tr("图片与视频缩略图")
        case .livePhotos: return tr("实况照片预览")
        case .previews: return tr("播放与预览临时文件")
        case .exports: return tr("分享与导出临时文件")
        case .fragments: return tr("废弃分片与任务残留")
        case .logs: return tr("日志缓存")
        case .stalePhotoIndex: return tr("失效相册索引")
        }
    }

    var icon: String {
        switch self {
        case .web: return "safari"
        case .network: return "network"
        case .thumbnails: return "photo.on.rectangle"
        case .livePhotos: return "livephoto"
        case .previews: return "play.rectangle"
        case .exports: return "square.and.arrow.up"
        case .fragments: return "square.stack.3d.up"
        case .logs: return "doc.zipper"
        case .stalePhotoIndex: return "photo.badge.exclamationmark"
        }
    }
}

struct StorageView: View {
    private struct CleanupRequest {
        let selection: Set<CacheKind>
        let message: String
    }

    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var snapshot: DiskReport?
    @State private var library: PhotoIndex.Totals?
    @State private var chosen = Set<CacheKind>()
    @State private var pendingCleanup: CleanupRequest?
    @State private var working = false
    @State private var result = ""
    @State private var refreshID = UUID()
    @State private var diskScan: Task<DiskReport,Never>?
    @State private var photoScan: Task<PhotoIndex.Totals,Never>?

    var body: some View {
        List {
            if let report = snapshot {
                summary(report)
                choices(report)
                if report.available.contains(.stalePhotoIndex) {
                    Section {
                        option(.stalePhotoIndex,report)
                    } header: { Text("索引维护") } footer: {
                        Text("仅清理超过一天且复查后仍找不到原件的索引。不会删除照片，日后恢复原件时可能无法识别重复。")
                    }
                }
                retained(report)
                gallery
            } else {
                ProgressView("正在统计…")
            }
        }
        .navigationTitle("储存空间")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaBar(edge:.bottom,spacing:0) {
            if let report = snapshot { actions(report) }
        }
        .task { await reload() }
        .onChange(of:phase) { _,next in
            if next == .active && !working && snapshot != nil && diskScan == nil && photoScan == nil {
                Task { await reload() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:WebCacheReclaimer.didClear)) { _ in
            guard !working, phase == .active, pendingCleanup == nil else { return }
            Task { await reload() }
        }
        .onDisappear {
            if !working { cancelScans() }
        }
        .refreshable { await reload() }
        .alert("清理所选项目？", isPresented: Binding(
            get: { pendingCleanup != nil },
            set: { if !$0 { pendingCleanup = nil } }
        ), presenting: pendingCleanup) { request in
            Button("取消", role: .cancel) {}
            Button("清理所选", role: .destructive) { clearChosen(request.selection) }
        } message: { request in
            Text(request.message)
        }
    }

    private func summary(_ report: DiskReport) -> some View {
        Section {
            VStack(alignment:.leading,spacing:10) {
                Text("应用占用").font(.subheadline).foregroundStyle(.secondary)
                Text(DiskReport.bytes(report.total)).font(.largeTitle.bold()).monospacedDigit()
                if report.total > 0 {
                    ProgressView(value:Double(report.cache),total:Double(report.total))
                        .tint(.tide)
                        .accessibilityLabel("可清理缓存")
                        .accessibilityValue(DiskReport.bytes(report.cache))
                }
                ViewThatFits(in:.horizontal) {
                    HStack { cleanable(report); Spacer(minLength:10); capacity(report) }
                    VStack(alignment:.leading,spacing:4) { cleanable(report); capacity(report) }
                }.font(.footnote)
                if report.incomplete {
                    Label("部分文件暂时无法统计，显示已核实的用量。",systemImage:"exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }.padding(.vertical,6)
        }
    }

    private func cleanable(_ report: DiskReport) -> some View {
        Text(fmt("预计可清理 %@",DiskReport.bytes(report.cache))).foregroundStyle(Color.tide)
    }

    private func capacity(_ report: DiskReport) -> some View {
        Text(fmt("设备可用空间 %@",DiskReport.bytes(report.deviceFree))).foregroundStyle(.secondary)
    }

    private func choices(_ report: DiskReport) -> some View {
        let available = report.available.intersection(CacheKind.standard)
        let all = available.isSubset(of:chosen)
        return Section {
            ForEach(CacheKind.allCases.filter { $0 != .stalePhotoIndex }) { kind in
                option(kind,report)
            }
        } header: {
            HStack {
                Text("可清理缓存")
                Spacer()
                Button {
                    if all { chosen.subtract(available) } else { chosen.formUnion(available) }
                    result = ""
                } label: {
                    Text(all ? tr("取消全选") : tr("全选"))
                        .font(.subheadline.weight(.medium)).frame(minHeight:38)
                }
                .disabled(working || available.isEmpty)
                .accessibilityIdentifier("storage.toggleAll")
            }.textCase(nil)
        } footer: {
            Text("下载完成且队列空闲后，自动回收来源网站的缓存。勾选网页缓存可清理全部网站，保留登录信息与本地存储。大小为估算值，未知时仍可清理。")
        }
    }

    private func option(_ kind: CacheKind, _ report: DiskReport) -> some View {
        let selected = chosen.contains(kind)
        let size = report[.cache(kind)]
        let value = kind == .web ? (size > 0 ? "≈ " + DiskReport.bytes(size) : tr("大小未知"))
            : (kind == .network && size == 0 && report.networkInMemory ? tr("仅内存") : DiskReport.bytes(size))
        let enabled = report.available.contains(kind)
        return Button {
            if selected { chosen.remove(kind) } else { chosen.insert(kind) }
            result = ""
        } label: {
            HStack(spacing:12) {
                Image(systemName:selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(selected ? Color.tide : Color.secondary)
                    .accessibilityHidden(true)
                if !typeSize.isAccessibilitySize {
                    Image(systemName:kind.icon).frame(width:21).foregroundStyle(Color.tide)
                        .accessibilityHidden(true)
                }
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:8) {
                        Text(kind.title).fixedSize(horizontal:true,vertical:false)
                        Spacer(minLength:2)
                        Text(value).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    }
                    VStack(alignment:.leading,spacing:3) {
                        Text(kind.title)
                        Text(value).monospacedDigit().font(.subheadline).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
            }.frame(minHeight:36).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled || working)
        .opacity(enabled ? 1 : 0.55)
        .accessibilityLabel(kind.title)
        .accessibilityValue(value)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("storage.cache." + kind.rawValue)
    }

    @ViewBuilder private func retained(_ r: DiskReport) -> some View {
        Section {
            amount("应用程序","app",r[.bundle])
            amount("本机下载文件","arrow.down.circle",r[.downloads])
            amount("下载任务配置","list.bullet.rectangle",r[.taskRecords])
            amount("续传分片与未完成文件","pause.circle",r[.checkpoints])
            amount("相册索引与去重记录","photo.stack",r[.photoIndex])
            if r[.busyThumbnails] > 0 { amount("使用中的缩略图","photo",r[.busyThumbnails]) }
            if r[.busyFiles] > 0 { amount("使用中或待回收的临时文件","hourglass",r[.busyFiles]) }
        } header: { Text("应用与下载") } footer: {
            Text("下载完成后自动回收废弃分片、合并临时文件和对应的实况预览。使用中的文件会等到释放后再回收。保留可续传数据与可导出的原件。")
        }
        Section {
            amount("记录与收藏","clock",r[.history])
            amount("离线详情与文案","doc.text",r[.details])
            NavigationLink(value: SettingsPage.records) { Label("记录备份与恢复", systemImage: "arrow.up.arrow.down.circle") }
            if r[.legacy] > 0 { amount("旧版历史文件","archivebox",r[.legacy]) }
        } header: { Text("历史") } footer: {
            if r[.legacy] > 0 { Text("旧版文件迁移成功满 7 天后，校验通过才会自动回收。") }
        }
        Section {
            amount("登录与网站数据","person.crop.circle",r[.websiteData])
            amount("设置与应用支持文件","gearshape",r[.settings])
            if r[.managedCaches] > 0 { amount("系统管理的缓存","rectangle.stack",r[.managedCaches]) }
            if r[.systemTransfers] > 0 { amount("系统后台传输","arrow.down.doc",r[.systemTransfers]) }
            if r[.temporary] > 0 { amount("其他临时文件","doc.badge.clock",r[.temporary]) }
            if r[.backups] > 0 { amount("记录备份","externaldrive",r[.backups]) }
            if r[.documents] > 0 { amount("文件中的其他文档","folder",r[.documents]) }
            if r[.legacyLogs] > 0 { amount("扩展与旧版日志","doc.text",r[.legacyLogs]) }
            if r[.legacyPreviews] > 0 { amount("旧版预览文件","photo.on.rectangle",r[.legacyPreviews]) }
            if r[.unknown] > 0 {
                NavigationLink {
                    UnclassifiedFiles(report:r)
                } label: {
                    amount("未识别的文件","doc.questionmark",r[.unknown])
                }
            }
        } header: { Text("网站与应用数据") } footer: {
            Text("系统管理的文件和无法确认用途的文件不会被批量删除。")
        }
    }

    private func actions(_ report: DiskReport) -> some View {
        let bytes = report.bytes(in:chosen)
        let detail = chosen.isEmpty ? tr("选择要清理的项目") :
            (bytes > 0 ? fmt("已选 %ld 项，约 %@",chosen.count,DiskReport.bytes(bytes)) : fmt("已选 %ld 项",chosen.count))
        return VStack(spacing:7) {
            if !result.isEmpty {
                Text(result).font(.footnote).multilineTextAlignment(.center).accessibilityIdentifier("storage.result")
            }
            Button {
                guard !chosen.isEmpty, !working, pendingCleanup == nil else { return }
                let names = CacheKind.allCases.filter { chosen.contains($0) }.map(\.title)
                let note = chosen.contains(.stalePhotoIndex)
                    ? tr("会移除复查后仍失效的索引，不删除照片。恢复原件后可能无法识别重复。")
                    : tr("不会删除下载文件、相册原件、历史或账号。")
                let list = names.joined(separator: " · ")
                let summary = names.count == 1
                    ? (bytes > 0 ? list + " · " + DiskReport.bytes(bytes) : list)
                    : detail + "\n" + list
                pendingCleanup = CleanupRequest(selection: chosen, message: summary + "\n\n" + note)
            } label: {
                HStack(spacing:8) {
                    if working { ProgressView().tint(Color.onAction) }
                    else { Image(systemName:"trash") }
                    Text(working ? tr("正在清理…") : chosen.isEmpty ? detail : tr("清理所选"))
                        .fontWeight(.semibold)
                    if !working && !chosen.isEmpty {
                        Text(detail).font(.footnote).monospacedDigit()
                    }
                }.frame(maxWidth:.infinity).foregroundStyle(Color.onAction)
            }
            .buttonStyle(.glassProminent).tint(.action).controlSize(.large)
            .disabled(chosen.isEmpty || working || diskScan != nil ||
                      (chosen.contains(.stalePhotoIndex) && photoScan != nil))
            .accessibilityIdentifier("storage.clearSelection")
        }
        .frame(maxWidth:600).padding(.horizontal,18).padding(.vertical,8)
    }

    private func clearChosen(_ selection: Set<CacheKind>) {
        guard !working, let previous = snapshot else { return }
        let selected = selection.intersection(previous.available)
        guard !selected.isEmpty else { return }
        let unused = selected.contains(.stalePhotoIndex) ? (library?.unused ?? []) : []
        working = true
        cancelScans()
        Task {
            let failed = await LocalStorage.clear(selected:selected,unused:unused)
            await reload(finishingClear:true)
            defer { working = false }
            guard let current = snapshot else { result = tr("清理失败，请重试。"); return }
            chosen = failed.intersection(current.available)
            let released = current.decrease(from:previous,selected:selected)
            let remaining = current.bytes(in:selected)
            if !failed.isEmpty {
                let names = CacheKind.allCases.filter { failed.contains($0) }.map(\.title)
                result = fmt("部分项目未能清理，请重试。%@",names.joined(separator:" · "))
            } else if previous.incomplete || current.incomplete {
                result = tr("已处理所选项目，部分文件暂时无法统计。")
            } else if remaining > 0 {
                result = fmt("所选项目减少 %@，仍占用 %@。",DiskReport.bytes(released),DiskReport.bytes(remaining))
            } else if released > 0 {
                result = fmt("所选项目已减少 %@",DiskReport.bytes(released))
            } else {
                result = tr("已清理所选缓存，未测到磁盘占用变化。")
            }
        }
    }

    @ViewBuilder var gallery:some View {
        Section {
            if let library=library {
                if library.access == .authorized || library.access == .limited {
                    LabeledContent("图库中仍存在",value:fmt("%ld 项",library.visible))
                    LabeledContent("已核实的文件大小",value:library.unknownSize>0 && library.bytes==0 ? tr("未知"):DiskReport.bytes(library.bytes))
                    let unavailable=library.uncertain+library.old
                    if unavailable>0 {LabeledContent("无法核实",value:fmt("%ld 项",unavailable))}
                    if library.unknownSize>0 {LabeledContent("大小未知",value:fmt("%ld 项",library.unknownSize))}
                    if library.access == .limited {
                        Button("管理相册权限"){
                            if let u=URL(string:UIApplication.openSettingsURLString){openURL(u)}
                        }
                    }
                }else{
                    LabeledContent("相册下载内容",value:tr("无法核实"))
                    Button("允许核对相册"){
                        Task{
                            if library.access == .notDetermined {_ = await PHPhotoLibrary.requestAuthorization(for:.readWrite);await reload()}
                            else if let u=URL(string:UIApplication.openSettingsURLString){openURL(u)}
                        }
                    }
                }
            }else{ProgressView()}
        }header:{Text("系统相册")}footer:{
            if library?.access == .limited {
                Text("仅核对允许访问的项目，下载时提醒重复内容。")
            } else {
                Text("核对后，下载时会提醒相册中已有的项目。")
            }
        }
    }

    private func cancelScans() {
        refreshID = UUID()
        diskScan?.cancel()
        photoScan?.cancel()
        diskScan = nil
        photoScan = nil
    }

    private func reload(finishingClear: Bool = false) async {
        guard finishingClear || (!working && pendingCleanup == nil) else { return }
        cancelScans()
        let id = refreshID
        let cached = finishingClear && !chosen.contains(.stalePhotoIndex) ? library : nil
        let disk = Task.detached(priority:.utility) { await LocalStorage.report() }
        var photos = Task.detached(priority:.utility) { cached ?? PhotoIndex.inspect() }
        diskScan = disk
        photoScan = photos
        let initial = photos
        let files = await withTaskCancellationHandler {
            await disk.value
        } onCancel: {
            disk.cancel()
            initial.cancel()
        }
        guard id == refreshID, !Task.isCancelled else { return }
        diskScan = nil
        if !finishingClear {
            snapshot = files
            library = nil
        }
        while !Task.isCancelled {
            let pending = photos
            let data = await withTaskCancellationHandler {
                await pending.value
            } onCancel: { pending.cancel() }
            guard id == refreshID, !Task.isCancelled else { return }
            if data.access != PHPhotoLibrary.authorizationStatus(for:.readWrite) {
                photos = Task.detached(priority:.utility) { PhotoIndex.inspect() }
                photoScan = photos
                continue
            }
            photoScan = nil
            var current = files
            current.assign(data.unusedBytes,from:.photoIndex,to:.stalePhotoIndex)
            library = data
            snapshot = current
            chosen.formIntersection(current.available)
            return
        }
    }

    private func amount(_ title: LocalizedStringKey, _ symbol: String, _ size: Int64) -> some View {
        LabeledContent {
            Text(DiskReport.bytes(size)).monospacedDigit()
        } label: {
            Label(title,systemImage:symbol)
        }
    }
}

private struct UnclassifiedFiles: View {
    let report: DiskReport
    var body: some View {
        List {
            Section {
                LabeledContent("文件数量",value:String(report.unknownFiles))
                LabeledContent("占用空间",value:DiskReport.bytes(report[.unknown]))
            }
            Section {
                ForEach(report.largest) { file in
                    VStack(alignment:.leading,spacing:6) {
                        Text(file.path).font(.subheadline).textSelection(.enabled)
                        Text(DiskReport.bytes(file.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }.padding(.vertical,4)
                }
            } header: { Text("占用最大的文件") } footer: {
                Text("按大小列出最多 32 个文件。仅显示相对路径，不会自动删除。")
            }
        }.navigationTitle("未识别的文件").navigationBarTitleDisplayMode(.inline)
    }
}
