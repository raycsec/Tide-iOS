import SwiftUI

/// Metadata in the ordinary Downloads chronology, never a runnable Transfer.
struct DownloadSnapshotRow: View {
    let item: RecordArchive.Download
    @Binding var swipe: RecordSwipeState
    let share: (URL) -> Void
    let remove: () -> Void

    var body: some View {
        let icon = item.kind == .video ? "film" : item.kind == .live ? "livephoto" : "photo"
        let key = "snapshot:" + item.id.uuidString
        let action = item.source.map { url in
            RecordAction(tr("分享"), "square.and.arrow.up") { share(url) }
        }
        RecordSwipeRow(key: key, state: $swipe, secondary: action,
                       hint: tr("只删除导入的下载记录"), remove: remove) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title2).foregroundStyle(Color.tide)
                    .frame(width: 34).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(item.site.label)
                        Spacer()
                        Text(item.date.formatted(date: .abbreviated, time: .shortened))
                    }.font(.caption).foregroundStyle(.secondary)
                    Text(item.title).font(.headline).lineLimit(2)
                        .accessibilityIdentifier("queue.snapshot.title." + item.id.uuidString)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                    if let source = item.source {
                        Link(tr("打开原链接"), destination: source).font(.caption).buttonStyle(.borderless)
                    }
                }
            }
            .frame(minHeight: 76).padding(.vertical, 5)
            .contextMenu {
                if let action {
                    Button(action.title, systemImage: action.icon, action: action.perform)
                }
                Button("删除记录", systemImage: "trash", role: .destructive) { swipe.arm(key) }
            }
        }
    }

    private var detail: String {
        var status = [tr(item.status.rawValue)]
        if item.saved { status.append(tr("已存入相册")) }
        var labels = [tr("仅记录"), fmt("备份时：%@", status.joined(separator: " · "))]
        if item.width > 0 && item.height > 0 { labels.append("\(item.width) × \(item.height)") }
        if let bytes = item.bytes, bytes > 0 { labels.append(DiskReport.bytes(bytes)) }
        return labels.joined(separator: " · ")
    }
}
