import SwiftUI

struct RecordShelfView: View {
    enum Source: Sendable {
        case local
        case selectedFolder(URL)
        var directory: URL {
            switch self {
            case .local: return LocalFiles.backups
            case .selectedFolder(let url): return url
            }
        }
        func access<T>(_ action: () throws -> T) rethrows -> T {
            if case let .selectedFolder(url) = self {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try action()
            }
            return try action()
        }
    }
    let source: Source
    let onSelect: (RecordBackupShelf.Row) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [RecordBackupShelf.Row] = []
    @State private var loading = true
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List {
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
            .navigationTitle("选择记录备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .task {
                do {
                    let source = source
                    let work = Task.detached(priority: .userInitiated) { () throws -> [RecordBackupShelf.Row] in
                        try source.access {
                            if case .local = source {
                                if !FileManager.default.fileExists(atPath: source.directory.path) { return [] }
                                guard LocalFiles.accessible(LocalFiles.backups) else { throw RecordBackupShelf.Failure.unavailable }
                            }
                            return try RecordBackupShelf.rows(in: source.directory)
                        }
                    }
                    let loaded = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                       onCancel: { work.cancel() })
                    if !Task.isCancelled { rows = loaded }
                } catch is CancellationError { return }
                catch RecordBackupShelf.Failure.tooManyEntries {
                    failure = tr("文件夹项目过多，请直接选择备份文件。")
                } catch { failure = tr("无法打开此文件夹，请重新选择。") }
                loading = false
            }
        }
    }
}
