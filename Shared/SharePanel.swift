#if !MAIN_APP || (DEBUG && targetEnvironment(simulator))
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Shared by the extension and the simulator preview. The batch only contains
/// this invocation's transfer IDs. Earlier downloads never affect the result.
struct SharePanel: View {
    let items: [Transfer]
    let center: Transfers
    let close: () -> Void
    @State private var saving: UUID?
    @State private var live: Resource?
    @State private var confirmExit = false
    @State private var explanation = false
    @State private var copied = false
    @State private var error = ""

    private var pending: Bool { items.contains { $0.active || $0.canResume } }
    private var localOnly: Bool { items.contains { $0.phase == .finished && !$0.saved } }
    private var single: Bool { items.count == 1 }
    private var busy: Bool { saving != nil || live != nil }
    private var exitTitle: String {
        tr(pending ? "关闭会中断未完成的下载" : "还有文件未存入相册")
    }

    // Only copy original post links on an explicit tap. Resolved assets can
    // contain signed query parameters; never put the selection on the board.
    private var sourceLinks: [String] {
        var seen = Set<URL>()
        return items.compactMap { item in
            guard item.phase != .finished, let url = item.source,
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  url.host != nil, url.user == nil, url.password == nil,
                  seen.insert(url).inserted else { return nil }
            return url.absoluteString
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if !single { batchSummary }
                ForEach(items) { item in
                    card(item)
                }
                if pending || localOnly {
                    Label(pending ? tr("请保持窗口打开，直到下载完成。") : tr("未存入相册的文件请在关闭前分享或导出。"),
                          systemImage: pending ? "rectangle.on.rectangle" : "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
                }
            }
            .padding(18)
            .frame(maxWidth: single ? 500 : 680)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(single ? .center : .top, for: .alignment)
        .background(TideBackground())
        .navigationTitle("拾流").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("前台下载说明", systemImage: "info.circle") { copied = false; explanation = true }
                    .popover(isPresented: $explanation) {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("前台下载", systemImage: "rectangle.on.rectangle").font(.headline)
                            if Space.shared == nil {
                                Text("分享扩展无法访问共享容器。要在后台下载，请把链接粘贴到拾流。")
                                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                                let links = sourceLinks
                                if !links.isEmpty {
                                    Button(copied ? tr("已复制") : tr("复制原链接"),
                                           systemImage: copied ? "checkmark" : "doc.on.doc") {
                                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: links.joined(separator: "\n")]],
                                            options: [.localOnly: true, .expirationDate: Date(timeIntervalSinceNow: 300)])
                                        copied = true
                                    }.buttonStyle(.glass)
                                }
                            } else {
                                Text("请保持窗口打开，直到下载完成。")
                                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                            }
                            Text(verbatim: Space.group).font(.footnote.monospaced()).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(20).frame(idealWidth: 300, maxWidth: 340)
                        .presentationCompactAdaptation(.popover)
                    }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(pending || localOnly ? tr("关闭") : tr("完成"),
                       systemImage: pending || localOnly ? "xmark" : "checkmark") {
                    if pending || localOnly { confirmExit = true } else { close() }
                }
                .accessibilityIdentifier("share.close")
                .disabled(busy)
                .confirmationDialog(exitTitle, isPresented: $confirmExit, titleVisibility: .visible) {
                    Button("仍要关闭", role: .destructive) {
                        for item in items where item.active || item.canResume { center.cancel(item) }
                        close()
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    if localOnly { Text("未存入相册的文件请在关闭前分享或导出。") }
                }
            }
        }
        .interactiveDismissDisabled(pending || localOnly || busy)
        .liveShare($live)
        .alert(error, isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("完成", role: .cancel) {}
        }
    }

    private var batchSummary: some View {
        let finished = items.filter { $0.phase == .finished }.count
        let saved = items.filter(\.saved).count
        let failed = items.filter { $0.phase == .failed || $0.phase == .cancelled }.count
        let title = pending ? fmt("已完成 %ld / %ld 项", finished, items.count) :
            (failed == 0 ? tr("下载完成") : finished == 0 ? tr("下载失败") : tr("部分完成"))
        let detail = [saved > 0 ? fmt("已存入相册 %ld 项", saved) : "",
                      finished > saved ? fmt("待保存 %ld 项", finished - saved) : "",
                      failed > 0 ? fmt("失败 %ld 项", failed) : ""].filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.title3.bold()).monospacedDigit()
            if !detail.isEmpty {
                Text(detail.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4).accessibilityElement(children: .combine)
    }

    private func card(_ item: Transfer) -> some View {
        VStack(alignment: .leading, spacing: single ? 16 : 12) {
            if single {
                cover(item)
                    .aspectRatio(1.78, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipShape(.rect(cornerRadius: 18))
                description(item)
            } else {
                HStack(spacing: 12) {
                    cover(item).frame(width: 66, height: 66).clipShape(.rect(cornerRadius: 14))
                    description(item)
                }
            }
            if item.active || item.canResume {
                TransferReadout(item: item)
                if item.canResume {
                    Button("继续下载", systemImage: "play.fill") { center.resume(item) }
                        .buttonStyle(.glass).controlSize(.large)
                }
            } else {
                if item.phase == .failed, !item.message.isEmpty {
                    Text(item.message).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                actions(item)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel()
    }
    private func cover(_ item: Transfer) -> some View {
        let source = item.phase == .finished ? PreviewSource(item) :
            PreviewSource(item.asset, site: item.site, source: item.source)
        return MediaThumbnail(source: source)
            .accessibilityHidden(true)
    }

    private func description(_ item: Transfer) -> some View {
        let kind = tr(item.asset.kind == .image ? "图片" : item.asset.kind == .video ? "视频" : "实况照片")
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = [item.site.label, title.isEmpty ? "" : kind, item.asset.resolution]
        return VStack(alignment: .leading, spacing: 6) {
            if !item.active && !item.canResume { badge(item) }
            Text(verbatim: title.isEmpty ? kind : title)
                .font(single ? .title3.weight(.semibold) : .headline)
                .lineLimit(2).multilineTextAlignment(.leading)
            Text(verbatim: parts.filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func badge(_ item: Transfer) -> some View {
        if item.phase == .finished {
            if item.saved {
                DownloadStatusBadge(symbol: "checkmark", title: tr("已存入相册"), ink: .downloadComplete)
            } else {
                DownloadStatusBadge(symbol: "exclamationmark.circle",
                                    title: tr("未存入相册"), ink: .tide)
            }
        } else {
            DownloadStatusBadge(symbol: "exclamationmark.triangle",
                                title: tr(item.phase == .cancelled ? "已取消" : "下载失败"), ink: .downloadIssue)
        }
    }

    @ViewBuilder private func actions(_ item: Transfer) -> some View {
        let complete = item.phase == .finished
        let originals = item.dual && (!complete || item.asset.kind == .video) ?
            item.exportFiles.filter { $0 == item.primary || $0 == item.secondary } : []
        let waiting = saving == item.id
        HStack(spacing: 10) {
            if complete {
                if !item.saved {
                    Button {
                        save(item)
                    } label: {
                        HStack {
                            if waiting { ProgressView().controlSize(.small) }
                            Label(waiting ? tr("保存中") : tr("存入相册"), systemImage: "square.and.arrow.down")
                                .font(.body.weight(.semibold)).labelStyle(.titleAndIcon)
                        }
                        .frame(maxWidth: .infinity, minHeight: 24).foregroundStyle(Color.onAction)
                    }
                    .buttonStyle(.glassProminent).tint(.action)
                    .disabled(saving != nil)
                }
                if item.asset.kind == .live {
                    Button { live = item.localPreview } label: {
                        shareLabel(item, title: tr("分享实况照片"))
                    }
                    .buttonStyle(.glass).accessibilityLabel(Text("分享实况照片"))
                } else {
                    let text = tr(item.asset.kind == .video ? "分享视频" : "分享图片")
                    ShareLink(item: item.resultURL) { shareLabel(item, title: text) }
                        .buttonStyle(.glass).accessibilityLabel(Text(text))
                }
            } else {
                Button {
                    center.retry(item)
                } label: {
                    Label("重试", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                }.buttonStyle(.glass)
            }
            if !originals.isEmpty {
                Menu {
                    ForEach(originals, id: \.self) { url in
                        let main = url == item.primary
                        let part = item.asset.kind == .live ?
                            (main ? tr("导出静态图") : tr("导出实况视频")) :
                            (main ? tr("导出视频轨道") : tr("导出音轨"))
                        let icon = item.asset.kind == .live ? (main ? "photo" : "video") : (main ? "film" : "waveform")
                        ShareLink(item: url) { Label(part, systemImage: icon) }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(minWidth: 24, minHeight: 24)
                        .contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel(Text("导出原件"))
            }
        }
        .controlSize(.large)
        .disabled(waiting || live != nil)
    }

    @ViewBuilder private func shareLabel(_ item: Transfer, title: String) -> some View {
        if item.saved {
            Label(title, systemImage: "square.and.arrow.up")
                .font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 24)
        } else {
            Image(systemName: "square.and.arrow.up").frame(minWidth: 24, minHeight: 24)
        }
    }

    private func save(_ item: Transfer) {
        guard saving == nil else { return }
        saving = item.id
        Task { @MainActor in
            defer { saving = nil }
            do {
                guard await Library.prepare() else {
                    error = tr("请允许添加到相册，或使用分享按钮导出文件。")
                    return
                }
                try await center.saveExisting(item)
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
#endif
