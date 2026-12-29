import SwiftUI

/// Restored metadata is intentionally separate from the live queue. Opening
/// a record never checks Photos or attempts to resume a missing local file.
struct ImportedDownloads: View {
    private typealias Row = RecordArchive.Download
    private static let batch = 60
    @State private var rows: [Row] = []
    @State private var search = ""
    @State private var swipe = RecordSwipeState()
    @State private var sharing: ShareFiles?
    @State private var more = false
    @State private var loading = true
    @State private var hasError = false
    @State private var revision = 0
    @State private var removing: UUID?

    var body: some View {
        List {
            Section {
                ForEach(rows) { item in row(item) }
                if more && !hasError {
                    ProgressView().frame(maxWidth: .infinity)
                        .task(id: rows.last?.id) { await read(after: rows.last) }
                }
            } header: { Text("仅记录") } footer: {
                Text("状态为备份时的记录，不代表原件仍在本机或相册中。删除这里只会移除这条下载记录。")
            }
            if hasError {
                Button("重试") { revision &+= 1 }
            }
        }
        .navigationTitle("导入的下载记录")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "搜索标题或平台")
        .overlay {
            if rows.isEmpty && !hasError {
                if loading { ProgressView() }
                else if !search.isEmpty { ContentUnavailableView.search(text: search) }
                else { ContentUnavailableView("暂无下载", systemImage: "tray") }
            }
        }
        .task(id: search) { await reload(debounce: !search.isEmpty) }
        .onChange(of: revision) { _, _ in Task { await reload(debounce: false) } }
        .onScrollPhaseChange { _, phase in if phase == .interacting { swipe.close() } }
        .sheet(item: $sharing) { SystemShare(selection: $0) }
    }

    private func row(_ item: Row) -> some View {
        let icon = item.kind == .video ? "film" : item.kind == .live ? "livephoto" : "photo"
        let share = item.source.map { url in
            RecordAction(tr("分享"), "square.and.arrow.up") { sharing = ShareFiles(files: [url]) }
        }
        return RecordSwipeRow(key: item.id.uuidString, state: $swipe, secondary: share,
                              hint: tr("只删除导入的下载记录"), remove: { remove(item) }) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title2).foregroundStyle(Color.tide).frame(width: 34)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(item.site.label)
                        Spacer()
                        Text(item.date, style: .date)
                    }.font(.caption).foregroundStyle(.secondary)
                    Text(item.title).font(.headline).lineLimit(2)
                    Text(detail(item)).font(.footnote).foregroundStyle(.secondary)
                    if let source = item.source {
                        Link(tr("打开原链接"), destination: source).font(.caption).buttonStyle(.borderless)
                    }
                }
            }.frame(minHeight: 76).padding(.vertical, 5)
        }
        .disabled(removing != nil)
    }

    private func detail(_ item: Row) -> String {
        var labels = [tr(item.status.rawValue)]
        if item.saved { labels.append(tr("已存入相册")) }
        if item.width > 0 && item.height > 0 { labels.append("\(item.width) × \(item.height)") }
        if let bytes = item.bytes, bytes > 0 { labels.append(DiskReport.bytes(bytes)) }
        return labels.joined(separator: " · ")
    }

    private func reload(debounce: Bool) async {
        swipe.close()
        loading = true
        more = false
        rows = []
        if debounce {
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
        }
        await read(after: nil)
    }

    private func read(after cursor: Row?) async {
        let query = search, stamp = revision, limit = Self.batch
        let task = Task.detached(priority: .userInitiated) {
            try RecordStore.page(before: cursor, search: query, limit: limit)
        }
        let outcome = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        guard !Task.isCancelled, query == search, stamp == revision else { return }
        loading = false
        guard rows.last?.id == cursor?.id else { return }
        switch outcome {
        case .success(let page):
            rows.append(contentsOf: page)
            more = page.count == Self.batch
            hasError = false
        case .failure: hasError = true
        }
    }

    private func remove(_ item: Row) {
        guard removing == nil else { return }
        removing = item.id
        Task { @MainActor in
            defer { removing = nil }
            do {
                try await Task.detached(priority: .userInitiated) { try RecordStore.delete(item.id) }.value
                withAnimation { rows.removeAll { $0.id == item.id } }
                NotificationCenter.default.post(name: RecordStore.changed, object: nil)
            } catch { hasError = true }
        }
    }
}
