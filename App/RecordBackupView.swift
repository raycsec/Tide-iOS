import SwiftUI

struct RecordBackupView: View {
    private enum Sheet: Identifiable {
        case localShelf
        case share(ShareFiles)
        var id: String {
            switch self {
            case .localShelf: return "shelf"
            case .share(let files): return files.id.uuidString
            }
        }
    }
    let externalSelection: RecordFiles.Selection?
    init(externalSelection: RecordFiles.Selection? = nil) { self.externalSelection = externalSelection }
    @State private var waitingForPicker = false
    @State private var consumedExternal = false
    @StateObject private var filePicker = RecordFilePickerPresenter()
    @State private var sheet: Sheet?
    @State private var pendingLocalRow: (RecordShelfView.Source, RecordBackupShelf.Row)?
    @State private var selectedFolder: RecordImportFolder?
    @State private var preview: RecordArchive.Verified?
    @State private var result: RecordArchive.Totals?
    @State private var latest: URL?
    @State private var failure: String?
    @State private var progress: String?

    var body: some View {
        Form {
            if let folder = selectedFolder {
                Section {
                    RecordShelfRows(source: .selectedFolder(folder)) { row in
                        selectedFolder = nil
                        inspectRow(.selectedFolder(folder), row)
                    }
                    .id(ObjectIdentifier(folder))
                    Button("取消", role: .cancel) { selectedFolder = nil }
                        .accessibilityIdentifier("records.folder.cancel")
                } header: { Text("选择记录备份") }
            } else {
                backupSections
            }
        }
        .background(RecordFilePickerAnchor(presenter: filePicker).allowsHitTesting(false).accessibilityHidden(true))
        .disabled(progress != nil)
        .onAppear {
            guard !consumedExternal, let externalSelection else { return }
            consumedExternal = true
            inspect(externalSelection)
        }
        .navigationTitle("记录备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $sheet, onDismiss: finishLocalSelection) { route in
            switch route {
            case .share(let selection): SystemShare(selection: selection)
            case .localShelf:
                RecordShelfView { source, row in
                    pendingLocalRow = (source, row)
                    sheet = nil
                }
            }
        }
    }

    @ViewBuilder private var backupSections: some View {
        if let pending = progress {
            Section { ProgressView { Text(pending) } }
        } else if let backup = preview {
            Section {
                counts(backup.totals)
                LabeledContent("备份大小", value: DiskReport.bytes(Int64(backup.size)))
                Button("合并导入") { merge(backup) }.accessibilityIdentifier("records.merge")
                Button("取消", role: .cancel) { preview = nil }.accessibilityIdentifier("records.discard")
            } header: { Text("待导入") } footer: {
                Text("保留本机记录，合并收藏，跳过重复项。导入的下载仅供查阅，不会重启任务或写入相册。")
            }
        } else if let result {
            Section {
                counts(result)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("records.result")
                if let latest {
                    Button { sheet = .share(ShareFiles(files: [latest])) } label: {
                        Label("分享备份文件", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("records.exportShare")
                }
            } header: { Text(latest == nil ? tr("本次新增") : tr("已导出")) } footer: {
                if latest == nil { Text("可在「下载」中查看导入的下载记录。已存在的记录不会重复添加。") }
            }
        }
        if waitingForPicker && progress == nil && failure == nil {
            Section {
                Label("尚未收到所选文件。如果刚返回且没有预览，可改用另一种打开方式。", systemImage: "doc.badge.clock")
            }
        }
        if let failure {
            Section { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityIdentifier("records.error") }
        }
        if preview == nil {
            Section {
                Button(action: exportFile) { Label("导出记录", systemImage: "square.and.arrow.up") }
                    .accessibilityIdentifier("records.export")
                Button {
                    failure = nil
                    sheet = .localShelf
                } label: { Label("从本机备份导入", systemImage: "internaldrive") }
                .accessibilityIdentifier("records.localBrowse")
                Button { showFiles(asCopy: true) } label: {
                    Label("从文件导入", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("records.import")
                Button { showFiles(asCopy: false) } label: {
                    Label("只读打开原件", systemImage: "doc")
                }
                .accessibilityIdentifier("records.importOriginal")
                Button {
                    showFolder()
                } label: { Label("选择备份所在文件夹", systemImage: "folder") }
                .accessibilityIdentifier("records.pickFolder")
            } header: { Text("历史、收藏与下载记录") } footer: {
                Text("包含标题、来源链接、时间和下载状态。不会备份媒体文件、缩略图、离线详情、登录数据或续传分片。备份未加密，请妥善保管。")
            }
            Section {
                Text("从文件导入：点「浏览」，进入保存备份的位置，然后点 .tidebackup 文件。若文件变灰，请用「选择备份所在文件夹」，在系统界面选中父文件夹，返回后再点文件。")
                Label("我的 iPhone 或 iPad › 拾流 › 记录备份", systemImage: "folder")
                Text("拾流记录.tidebackup").font(.callout.monospaced()).foregroundStyle(.secondary)
            } header: { Text("在「文件」中查看") } footer: {
                Text("再次导出会更新同名备份。卸载前请把备份复制到 iCloud 云盘或其他位置。缓存和日志可在同级文件夹查看。")
            }
        }
    }

    // The local-only shelf is a SwiftUI sheet. The directory picker is not:
    // its delegate delivers directly, and the folder rows have no modal dependency.
    private func finishLocalSelection() {
        guard let (source, row) = pendingLocalRow else { return }
        pendingLocalRow = nil
        inspectRow(source, row)
    }

    private func inspectRow(_ source: RecordShelfView.Source, _ row: RecordBackupShelf.Row) {
        perform("正在检查备份…") {
            preview = try await Task.detached(priority: .userInitiated) { try source.verified(row) }.value
        }
    }

    private func showFolder() {
        failure = nil
        waitingForPicker = true
        filePicker.showDirectory { event in
            waitingForPicker = false
            switch event {
            case .picked(let folder):
                RecordImportTrace.mark("folder-delivered")
                selectedFolder = folder
            case .failed(let error): report(error)
            case .cancelled: break
            }
        }
    }

    @ViewBuilder private func counts(_ totals: RecordArchive.Totals) -> some View {
        LabeledContent("历史记录", value: totals.history.formatted()).accessibilityIdentifier("records.history")
        LabeledContent("收藏", value: totals.favorites.formatted())
        LabeledContent("下载记录", value: totals.downloads.formatted())
    }

    private func perform(_ status: String, _ task: @escaping @MainActor () async throws -> Void) {
        guard progress == nil else { return }
        progress = tr(status)
        failure = nil
        latest = nil
        result = nil
        Task { @MainActor in
            defer { progress = nil }
            do { try await task() } catch { report(error) }
        }
    }

    private func exportFile() {
        perform("正在导出记录…") {
            let rows = try await Transfers.shared.recordsForBackup()
            await HistoryItem.waitForIndex()
            let outcome = try await Task.detached(priority: .userInitiated) {
                let (bytes, totals) = try RecordStore.export(rows)
                return (try RecordFiles.save(bytes), totals)
            }.value
            latest = outcome.0
            result = outcome.1
        }
    }

    private func showFiles(asCopy: Bool) {
        failure = nil
        // The presenter may offer the existing backup directory on first
        // use. Once a file was chosen, Files keeps its native location.
        waitingForPicker = true
        filePicker.show(asCopy: asCopy) { event in
            waitingForPicker = false
            switch event {
            case .picked(let file): inspect(file)
            case .failed(let error):
                RecordImportTrace.mark("selection-failed", code: (error as NSError).code)
                report(error)
            case .cancelled: break
            }
        }
    }

    private func inspect(_ selection: RecordFiles.Selection) {
        perform("正在检查备份…") {
            do {
                preview = try await Task.detached(priority: .userInitiated) {
                    try selection.verified()
                }.value
                RecordImportTrace.mark("preview-ready")
            } catch {
                RecordImportTrace.mark("read-failed", code: (error as NSError).code)
                // A read interrupted AFTER didPick is not a user cancelling
                // the original chooser. Show how to retry instead of silence.
                if error is CancellationError || (error as NSError).domain == NSCocoaErrorDomain &&
                    (error as NSError).code == NSUserCancelledError {
                    failure = tr("文件提供者中断了读取。请重新选择，或改用另一种导入方式。")
                } else { throw error }
            }
        }
    }

    private func merge(_ backup: RecordArchive.Verified) {
        perform("正在合并记录…") {
            let rows = try await Transfers.shared.recordsForBackup()
            await HistoryItem.waitForIndex()
            result = try await Task.detached(priority: .userInitiated) {
                try RecordStore.merge(backup, localIDs: Set(rows.map(\.id)))
            }.value
            preview = nil
            RecordImportTrace.mark("merge-finished")
            NotificationCenter.default.post(name: HistoryItem.historyUpdated, object: nil)
            NotificationCenter.default.post(name: RecordStore.changed, object: nil)
        }
    }

    private func report(_ error: Error) {
        switch error {
        case is CancellationError, CocoaError.userCancelled: return
        case RecordFilePickerPresenter.Failure.unavailable:
            failure = tr("暂时无法打开文件选择器，请稍后重试。")
        case RecordFilePickerPresenter.Failure.noSelection:
            failure = tr("文件提供者没有返回可读取的文件，请重新选择。")
        case RecordBackupShelf.Failure.fileChanged, RecordBackupShelf.Failure.unavailable:
            failure = tr("备份已移动或不可读，请重新选择。")
        case RecordImportReader.Failure.wrongType:
            failure = tr("请选择 .tidebackup 记录备份文件。")
        case RecordImportReader.Failure.invalid, RecordArchive.Failure.invalid, is DecodingError:
            failure = tr("记录格式无效、版本不兼容或备份已损坏。")
        case RecordImportReader.Failure.tooLarge, RecordArchive.Failure.tooLarge:
            failure = tr("备份超出安全上限，未写入任何记录。")
        case RecordArchive.Failure.empty:
            failure = tr("没有可备份或导入的记录。")
        case RecordArchive.Failure.occupied:
            failure = tr("已有同名文件无法安全替换，请先在「文件」中将它改名。")
        case RecordArchive.Failure.space, HistorySQLite.Failure.space, CocoaError.fileWriteOutOfSpace:
            failure = tr("设备空间不足，请清理后重试。")
        case let problem as Problem: failure = problem.localizedDescription
        default:
            let detail = error as NSError
            failure = tr("无法读写记录。请检查文件和可用空间后重试。") + " (" + detail.domain + " " + String(detail.code) + ")"

        }
    }
}
