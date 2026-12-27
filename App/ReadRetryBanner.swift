import SwiftUI

/// Both data sources can fail independently while the previous page is visible.
struct ReadRetryBanner: View {
    enum Source {
        case downloads, history

        var message: LocalizedStringKey {
            switch self {
            case .downloads: return "暂时无法读取下载记录，请重试。"
            case .history: return "无法读取历史记录，请重试。"
            }
        }

        var retryTitle: LocalizedStringKey {
            switch self {
            case .downloads: return "重新读取下载记录"
            case .history: return "重新读取历史记录"
            }
        }
    }

    let source: Source
    var detail: LocalizedStringKey? = nil
    let retry: () -> Void

    var button: some View {
        Button(action: retry) {
            Text("重试")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(source.retryTitle))
        .accessibilityIdentifier(source == .downloads ? "queue.retry" : "history.retry")
    }

    var body: some View {
        HStack(spacing: 8) {
            Label(detail ?? source.message, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            button
        }.padding(.horizontal)
    }
}
