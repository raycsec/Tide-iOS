import SwiftUI

struct RecordBackupView: View {
    private enum Sheet: Identifiable {
        case pick(URL?)
        case share(ShareFiles)
        var id: String {
            switch self {
            case .pick: return "picker"
            case .share(let files): return files.id.uuidString
            }
        }
    }
    @State private var sheet: Sheet?
    @State private var preview: RecordArchive.Verified?
    @State private var result: RecordArchive.Totals?
    @State private var latest: URL?
    @State private var failure: String?
    @State private var progress: String?

    var body: some View {
        Form {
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
                    }
                } header: { Text(latest == nil ? tr("本次新增") : tr("已导出")) } footer: {
                    if latest == nil { Text("可在「下载」中查看导入的下载记录。已存在的记录不会重复添加。") }
                }
            }
            if let failure {
                Section { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityIdentifier("records.error") }
            }
            if preview == nil {
                Section {
                    Button(action: exportFile) { Label("导出记录", systemImage: "square.and.arrow.up") }
                    Button {
                        failure = nil
                        sheet = .pick(latest?.deletingLastPathComponent() ??
                            (StorageMaintenance.directory(LocalFiles.backups) ? LocalFiles.backups : nil))
                    } label: { Label("从文件导入", systemImage: "square.and.arrow.down") }
                    .accessibilityIdentifier("records.import")
                } header: { Text("历史、收藏与下载记录") } footer: {
                    Text("包含标题、来源链接、时间和下载状态。不会备份媒体文件、缩略图、离线详情、登录数据或续传分片。备份未加密，请妥善保管。")
                }
                Section {
                    Label("我的 iPhone 或 iPad › 拾流 › 记录备份", systemImage: "folder")
                    Text("拾流记录.tidebackup").font(.callout.monospaced()).foregroundStyle(.secondary)
                } header: { Text("在「文件」中查看") } footer: {
                    Text("再次导出会更新同名备份。卸载前请把备份复制到 iCloud 云盘或其他位置。缓存和日志可在同级文件夹查看。")
                }
            }
        }
        .disabled(progress != nil)
        .navigationTitle("记录备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $sheet) { route in
            switch route {
            case .share(let selection): SystemShare(selection: selection)
            case .pick(let directory):
                RecordImportPicker(suggestedDirectory: directory) { selection in
                    sheet = nil
                    if let selection { inspect(selection) }
                }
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

    private func inspect(_ url: URL) {
        perform("正在检查备份…") {
            preview = try await Task.detached(priority: .userInitiated) {
                try RecordFiles.load(url)
            }.value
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
            NotificationCenter.default.post(name: HistoryItem.historyUpdated, object: nil)
            NotificationCenter.default.post(name: RecordStore.changed, object: nil)
        }
    }

    private func report(_ error: Error) {
        switch error {
        case is CancellationError, CocoaError.userCancelled: return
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
        default: failure = tr("无法读写记录。请检查文件和可用空间后重试。")
        }
    }
}
