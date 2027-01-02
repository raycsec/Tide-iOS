import SwiftUI

struct RecordShelfView: View {
    enum Source: Sendable {
        case local
        case owned([String])
        case selectedFolder(RecordImportFolder)

        func rows() throws -> [RecordBackupShelf.Row] {
            switch self {
            case .local:
                if !FileManager.default.fileExists(atPath: LocalFiles.backups.path) { return [] }
                guard LocalFiles.accessible(LocalFiles.backups) else { throw RecordBackupShelf.Failure.unavailable }
                return try RecordBackupShelf.rows(in: LocalFiles.backups)
            case .owned(let path):
                return try RecordBackupShelf.localContents(root: LocalFiles.documents, path: path).files
            case .selectedFolder(let folder):
                return try folder.rows()
            }
        }

        func verified(_ row: RecordBackupShelf.Row) throws -> RecordArchive.Verified {
            switch self {
            case .local: return try RecordFiles.loadLocal(row)
            case .owned(let path):
                let data = try RecordBackupShelf.localBytes(named: row.name, root: LocalFiles.documents,
                                                           path: path, limit: RecordArchive.limit)
                return try RecordArchive.Verified(data)
            case .selectedFolder(let folder): return try folder.verified(row)
            }
        }
    }
    let onSelect: (Source, RecordBackupShelf.Row) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("记录备份") { RecordShelfRows(source: .local) { onSelect(.local, $0) } }
                Section {
                    NavigationLink(value: [String]()) {
                        Label("浏览拾流文件夹", systemImage: "folder")
                    }.accessibilityIdentifier("records.owned.browse")
                } footer: {
                    Text("备份在拾流的其他文件夹？无需移动或复制，直接选择即可。")
                }
            }
                .navigationDestination(for: [String].self) { path in
                    OwnedBackupFolder(path: path) { onSelect(.owned(path), $0) }
                }
                .navigationTitle("选择记录备份")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}

// Only the directory opened by the user is inspected. The content is read
// off the main thread only after a person chooses a backup, for normal verification.
private struct OwnedBackupFolder: View {
    let path: [String]
    let onSelect: (RecordBackupShelf.Row) -> Void
    @State private var contents: RecordBackupShelf.Contents?
    @State private var failure: String?

    var body: some View {
        List {
            if let failure { Label(failure, systemImage: "exclamationmark.triangle") }
            else if let contents {
                if contents.folders.isEmpty && contents.files.isEmpty {
                    Text("此文件夹中没有记录备份。").foregroundStyle(.secondary)
                }
                ForEach(contents.folders, id: \.self) { name in
                    NavigationLink(value: path + [name]) {
                        Label { Text(verbatim: name) } icon: { Image(systemName: "folder") }
                    }.accessibilityIdentifier("records.owned.folder")
                }
                ForEach(contents.files) { row in
                    Button { onSelect(row) } label: { RecordFileLabel(row: row) }
                        .accessibilityIdentifier("records.owned.file")
                }
            } else { ProgressView() }
        }
        .navigationTitle(path.last ?? tr("拾流文件夹"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: path) {
            contents = nil; failure = nil
            let p = path
            let worker = Task.detached(priority: .userInitiated) {
                try RecordBackupShelf.localContents(root: LocalFiles.documents, path: p)
            }
            do {
                let loaded = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                  onCancel: { worker.cancel() })
                if !Task.isCancelled { contents = loaded }
            } catch is CancellationError { return }
            catch RecordBackupShelf.Failure.tooManyEntries {
                if !Task.isCancelled { failure = tr("文件夹项目过多，请直接选择备份文件。") }
            } catch {
                if !Task.isCancelled { failure = tr("无法打开此文件夹，请重新选择。") }
            }
        }
    }
}

private struct RecordFileLabel: View {
    let row: RecordBackupShelf.Row
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: row.name).foregroundStyle(.primary)
            Text(verbatim: "\(row.modified.formatted(date: .numeric, time: .shortened)) · \(DiskReport.bytes(row.size))")
                .font(.footnote).foregroundStyle(.secondary)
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
                        RecordFileLabel(row: row)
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
