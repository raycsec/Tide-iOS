#if TIDE_ACTIVITY || (MAIN_APP && DEBUG && targetEnvironment(simulator))
import SwiftUI
import Symbols
import UIKit

extension TransferAttributes.Phase {
    var tint: Color {
        switch self {
        case .running, .partial: return .tide
        case .complete: return .downloadComplete
        case .failed: return .downloadIssue
        case .paused, .cancelled: return .secondary
        }
    }
}

/// No drawn symbols or extra rounded tiles. The Island supplies its own surface.
struct IslandMark: View {
    let state: TransferAttributes.ContentState
    var minimal = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let quiet = reduceMotion || dimmed
        let phase = state.phase
        Image(systemName: phase.symbol)
            .font(.system(size: minimal ? 16 : 17, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(phase.tint)
            .contentTransition(quiet ? .identity : .symbolEffect(.replace))
            .animation(quiet ? nil : .smooth(duration: 0.45), value: phase)
            .accessibilityLabel(Text(phase.label))
            .accessibilityValue(Text(state.ended ? state.detail : state.compact))
    }
}

struct IslandValue: View {
    let state: TransferAttributes.ContentState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let quiet = reduceMotion || dimmed
        HStack(spacing: 0) {
            Text(verbatim: state.compact)
                .monospacedDigit().fontWeight(.semibold)
                .lineLimit(1).minimumScaleFactor(0.60)
                .contentTransition(quiet || state.ended ? .identity : .numericText(value: Double(state.percent)))
                .id(state.phase)
                .transition(quiet ? .identity : .push(from: .bottom))
        }
        .clipped()
        .animation(quiet ? nil : .easeOut(duration: 0.36), value: state.phase)
        .animation(quiet ? nil : .smooth(duration: 0.28), value: state.percent)
        .accessibilityLabel(Text(state.ended ? state.phase.label : state.compact))
    }
}

/// Rotate around a point just below the tile. Only the images move. The fixed
/// clipping mask, text and progress track keep the same layout during a swap.
private struct ActivityPage:ViewModifier {
    let degrees:Double
    func body(content:Content)->some View {
        content.rotationEffect(.degrees(degrees),anchor:UnitPoint(x:0.5,y:1.45))
    }
}
private extension AnyTransition {
    static var pageTurn: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: ActivityPage(degrees:12), identity:ActivityPage(degrees:0)).combined(with:.opacity),
            removal: .modifier(active: ActivityPage(degrees:-9), identity:ActivityPage(degrees:0)).combined(with:.opacity)
        )
    }
}

/// The 32 pt slot doesn't change identity when only the percentage updates.
struct ActivityThumbnail: View {
    let state: TransferAttributes.ContentState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    private static let images: NSCache<NSData, UIImage> = {
        let c = NSCache<NSData, UIImage>()
        c.countLimit = 8
        c.totalCostLimit = 768 * 1024
        return c
    }()

    private var bitmap: UIImage? {
        guard let data = state.picture, !data.isEmpty,
              data.count <= TransferAttributes.ContentState.thumbnailLimit else {return nil}
        if let cached = Self.images.object(forKey:data as NSData) {return cached}
        guard let image = UIImage(data:data, scale:3),
              let pixels=image.cgImage,pixels.width<=96,pixels.height<=96 else {return nil}
        Self.images.setObject(image,forKey:data as NSData,cost:128*128*4)
        return image
    }
    var body: some View {
        let quiet = reduceMotion || dimmed
        ZStack {
            if let bitmap {
                Image(uiImage:bitmap).resizable().scaledToFill()
                    .frame(width:32,height:32)
                    .privacySensitive()
                    .id(state.picture)
                    .transition(quiet ? .identity : (state.ended ? .opacity : .pageTurn))
            } else {
                Image(systemName:state.mediaSymbol).font(.system(size:24))
                    .symbolRenderingMode(.monochrome).foregroundStyle(Color.tide)
                    .contentTransition(quiet ? .identity : .symbolEffect(.replace))
                    .transition(quiet ? .identity : .opacity)
            }
        }
        .frame(width:32,height:32)
        .clipShape(.rect(cornerRadius:7))
        .overlay(RoundedRectangle(cornerRadius:7).strokeBorder(.primary.opacity(state.picture == nil ? 0 : 0.11),lineWidth:0.5))
        .animation(quiet ? nil : .easeInOut(duration:state.ended ? 0.24:0.32),value:state.picture)
        .accessibilityHidden(true)
    }
}

/// Three lines separate what the post contains from what was actually saved.
struct DownloadActivityView: View {
    let title: String
    let state: TransferAttributes.ContentState
    var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.dynamicTypeSize) private var type

    private var warning: Bool { (state.albumMisses ?? 0) > 0 }
    private var result: String {
        if state.phase == .failed || state.phase == .paused || state.phase == .cancelled {
            return state.total == 1 ? state.phase.label : state.detail
        }
        if warning && state.phase == .partial {
            return state.detail + " · " + fmt("%ld 项未存入相册",state.albumMisses ?? 0)
        }
        return state.detail
    }
    @ViewBuilder private var byline: some View {
        if let info = state.overview {
            HStack(alignment:.firstTextBaseline, spacing:8) {
                Text(verbatim:info.platform).fontWeight(.semibold)
                    .foregroundStyle(Color.tide).layoutPriority(1)
                if !info.contents.isEmpty {
                    Text(verbatim:info.contents).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .font(.caption).lineLimit(1).minimumScaleFactor(0.83)
        }
    }
    @ViewBuilder private var bottom: some View {
        if state.ended {
            HStack(alignment:.firstTextBaseline,spacing:5) {
                let ink = warning ? Color.downloadIssue : state.phase.tint
                Image(systemName:warning ? "exclamationmark.triangle" : state.phase.symbol)
                    .foregroundStyle(ink).font(.caption.weight(.semibold)).accessibilityHidden(true)
                Text(verbatim:result).font(.caption.weight(.medium))
                    .foregroundStyle(ink).monospacedDigit().lineLimit(2).layoutPriority(1)
                Spacer(minLength:1)
                if !expanded, !type.isAccessibilitySize, let date = state.finishedAt {
                    Text(date,style:.time).font(.caption2).foregroundStyle(.secondary)
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        } else {
            HStack(spacing:8) {
                if state.percent == 0 && state.byteLabel == nil {
                    Text(verbatim:state.detail).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                } else if state.total > 1 {
                    Text(verbatim:"\(state.completed ?? 0)/\(state.total)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                        .accessibilityLabel(Text(verbatim:state.detail))
                } else if let bytes = state.byteLabel {
                    Text(verbatim:bytes).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                ProgressView(value:state.progress).progressViewStyle(.linear)
                    .controlSize(.small).tint(Color.tide).frame(minWidth:44)
                if !expanded {
                    IslandValue(state:state).font(.caption).foregroundStyle(Color.tide)
                        .fixedSize().layoutPriority(1)
                }
            }
        }
    }
    var body: some View {
        let quiet = reduceMotion || dimmed
        HStack(alignment:.center,spacing:12) {
            if !type.isAccessibilitySize {ActivityThumbnail(state:state)}
            VStack(alignment:.leading,spacing:4) {
                byline
                Text(verbatim:state.overview?.groupTitle ?? title)
                    .font(.headline).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth:.infinity,alignment:.leading).privacySensitive()
                bottom
            }
            .animation(quiet ? nil : .smooth(duration:0.32),value:state.phase)
        }
        .accessibilityElement(children:.combine)
    }
}
#endif
