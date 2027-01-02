import SwiftUI

struct RecordShelfView: View {
    enum Source: Sendable {
        case local
        case selectedFolder(RecordImportFolder)

        func rows() throws -> [RecordBackupShelf.Row] {
            switch self {
            case .local:
                if !FileManager.default.fileExists(atPath: LocalFiles.backups.path) { return [] }
                guard LocalFiles.accessible(LocalFiles.backups) else { throw RecordBackupShelf.Failure.unavailable }
                return try RecordBackupShelf.rows(in: LocalFiles.backups)
            case .selectedFolder(let folder):
                return try folder.rows()
            }
        }

        func verified(_ row: RecordBackupShelf.Row) throws -> RecordArchive.Verified {
            switch self {
            case .local: return try RecordFiles.loadLocal(row)
            case .selectedFolder(let folder): return try folder.verified(row)
            }
        }
    }
    let source: Source
    let onSelect: (RecordBackupShelf.Row) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List { RecordShelfRows(source: source, onSelect: onSelect) }
                .navigationTitle("选择记录备份")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}

/// Renders the same selectable, verified file rows in a local sheet or in
/// the backup screen itself. No directory grant depends on a sheet transition.
struct RecordShelfRows: View {
    let source: RecordShelfView.Source
    let onSelect: (RecordBackupShelf.Row) -> Void
    @State private var rows: [RecordBackupShelf.Row] = []
    @State private var loading = true
    @State private var failure: String?

    var body: some View {
        Group {
            if loading { ProgressView() }
            else if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
            } else if rows.isEmpty {
                Text("此文件夹中没有记录备份。").foregroundStyle(.secondary)
            } else {
                ForEach(rows) { row in
                    Button {
                        onSelect(row)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: row.name).foregroundStyle(.primary)
                            Text(verbatim: "\(row.modified.formatted(date: .numeric, time: .shortened)) · \(DiskReport.bytes(row.size))")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("records.local.file")
                }
            }
        }
        .task {
            do {
                let source = source
                let work = Task.detached(priority: .userInitiated) { () throws -> [RecordBackupShelf.Row] in
                    try source.rows()
                }
                let loaded = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                   onCancel: { work.cancel() })
                if !Task.isCancelled {
                    rows = loaded
                    if case .selectedFolder = source { RecordImportTrace.mark("folder-rows-ready", code: loaded.count) }
                }
            } catch is CancellationError { return }
            catch RecordBackupShelf.Failure.tooManyEntries {
                failure = tr("文件夹项目过多，请直接选择备份文件。")
            } catch {
                if case .selectedFolder = source { RecordImportTrace.mark("folder-rows-failed", code: (error as NSError).code) }
                failure = tr("无法打开此文件夹，请重新选择。")
            }
            loading = false
        }
    }
}
