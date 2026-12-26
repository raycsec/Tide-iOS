import SwiftUI

/// Show a fraction only after we actually know the amount transferred.
/// A response without a total length still reports real bytes as they arrive.
struct TransferReadout:View {
    let item:Transfer

    static func amount(_ item:Transfer)->String? {
        amount(item, fraction: item.visibleProgress)
    }

    private static func amount(_ item: Transfer, fraction: Double?) -> String? {
        let bytes=item.receivedBytes ?? 0
        if let fraction, fraction >= 0.01 {
            return "\(TransferAttributes.percent(fraction, complete: item.phase == .finished))%"
        }
        if bytes>0 {
            let size=ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)
            return fmt("已接收 %@",size)
        }
        return nil
    }

    private var stage:String {
        if item.pendingAdmission { return tr("正在排队") }
        if item.canResume {return item.message.isEmpty ? tr("已暂停"):item.message}
        if !item.message.isEmpty {return item.message}
        if item.phase == .waiting {return tr("正在排队")}
        if (item.receivedBytes ?? 0)==0 && item.progress==0 {return tr("正在连接")}
        return tr("正在下载")
    }

    var body:some View {
        let fraction=item.visibleProgress
        let amount=Self.amount(item, fraction: fraction)
        let waiting=(amount==nil || fraction==nil) && item.active
        VStack(alignment:.leading,spacing:4) {
            if item.active || item.canResume {
                if !waiting,let fraction {ProgressView(value:fraction)}
                HStack(spacing:6) {
                    if waiting {ProgressView().controlSize(.mini)}
                    if let amount {Text(amount).monospacedDigit().layoutPriority(1)}
                    Text(stage).lineLimit(2)
                }
            }else{
                Text(item.message).foregroundStyle(item.phase == .failed ? Color.orange:Color.secondary)
            }
            if !item.pendingAdmission, let detail=item.diagnostic,!detail.isEmpty,!item.message.contains(detail),
               item.phase == .failed || item.canResume || (item.active && item.attempt>0 && (item.receivedBytes ?? 0)==0) {
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}
