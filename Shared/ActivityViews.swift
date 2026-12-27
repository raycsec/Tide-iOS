#if TIDE_ACTIVITY || (MAIN_APP && DEBUG && targetEnvironment(simulator))
import ImageIO
import SwiftUI
import Symbols
import UIKit
import WidgetKit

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

extension TransferAttributes.ContentState {
    var statusTint: Color { ended && (warning || (failed ?? 0) > 0) ? .downloadIssue : phase.tint }
    var statusSymbol: String {
        if !ended { return current?.step?.symbol ?? phase.symbol }
        return warning ? "exclamationmark.triangle" : phase.symbol
    }
    fileprivate var platform: String { overview?.platform ?? tr("拾流") }
}

/// Only the bitmap turns. The filename and progress track remain still
/// when an interrupted transfer gives way to the next one.
private struct PictureTurn: ViewModifier {
    let angle: Double

    func body(content: Content) -> some View {
        content.rotationEffect(.degrees(angle), anchor: UnitPoint(x: 0.5, y: 1.45))
    }
}

private extension AnyTransition {
    static var nextPicture: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: PictureTurn(angle: 12), identity: PictureTurn(angle: 0)),
            removal: .modifier(active: PictureTurn(angle: -9), identity: PictureTurn(angle: 0))
        ).combined(with: .opacity)
    }
}

// The lock screen, leading and minimal regions can ask for the same image
// at different scales. Decode once per pixel size, never on each percentage.
struct ActivityThumbnail: View {
    let state: TransferAttributes.ContentState
    var side: CGFloat = 32
    var circular = false
    @Environment(\.displayScale) private var scale
    @Environment(\.redactionReasons) private var redaction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    private static let images: NSCache<NSData, UIImage> = {
        let cache = NSCache<NSData, UIImage>()
        cache.countLimit = 12
        cache.totalCostLimit = 384 * 1024
        return cache
    }()

    private var bitmap: UIImage? {
        guard !redaction.contains(.privacy), let data = state.picture, !data.isEmpty,
              data.count <= TransferAttributes.ContentState.thumbnailLimit else { return nil }
        let pixels = min(96, max(1, Int((side * scale).rounded(.up))))
        var key = data
        key.append(UInt8(pixels))
        if let cached = Self.images.object(forKey: key as NSData) { return cached }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, (1...96).contains(width),
              let height = info[kCGImagePropertyPixelHeight] as? Int, (1...96).contains(height),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width <= pixels, image.height <= pixels else { return nil }
        let result = UIImage(cgImage: image, scale: scale, orientation: .up)
        Self.images.setObject(result, forKey: key as NSData, cost: image.bytesPerRow * image.height)
        return result
    }

    var body: some View {
        let image = bitmap
        let quiet = reduceMotion || dimmed || image == nil
        let mask = RoundedRectangle(cornerRadius: circular ? side / 2 : side * 0.22,
                                    style: circular ? .circular : .continuous)
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: side, height: side)
                    .privacySensitive()
                    .id(state.picture)
                    .transition(quiet ? .identity : (state.ended || circular ? .opacity : .nextPicture))
            } else {
                Image(systemName: state.mediaSymbol).resizable().scaledToFit()
                    .symbolRenderingMode(.monochrome).foregroundStyle(Color.tide)
                    .frame(width: side * 0.78, height: side * 0.78)
                    .contentTransition(quiet ? .identity : .symbolEffect(.replace))
            }
        }
        .frame(width: side, height: side)
        .clipShape(mask)
        .overlay(mask.strokeBorder(.primary.opacity(image == nil ? 0 : 0.15), lineWidth: 0.5))
        .animation(quiet ? nil : .easeInOut(duration: state.ended ? 0.24 : 0.32), value: state.picture)
        .accessibilityHidden(true)
    }
}

/// A compact pair already has its thumbnail in the leading region. A
/// detached minimal presentation must keep the subject through completion.
private enum IslandReadout: Equatable {
    case progress(Double)
    case bytes(String)
    case status(String)

    init(_ state: TransferAttributes.ContentState, stale: Bool) {
        if stale { self = .status("clock") }
        else if state.ended { self = .status(state.statusSymbol) }
        else if state.showsBytes, let amount = state.amountBytes { self = .bytes(amount) }
        else if let fraction = state.fraction { self = .progress(fraction) }
        else { self = .status(state.statusSymbol) }
    }
}

private struct IslandGauge: View {
    let state: TransferAttributes.ContentState
    let artwork: Bool
    let stale: Bool
    @Environment(\.redactionReasons) private var redaction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    private func symbol(_ name: String, size: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(state.statusTint)
            .contentTransition(reduceMotion || dimmed ? .identity : .symbolEffect(.replace))
    }

    var body: some View {
        let picture = artwork && !redaction.contains(.privacy) && state.picture?.isEmpty == false
        ZStack {
            switch IslandReadout(state, stale: stale) {
            case .progress(let value):
                Circle().strokeBorder(.primary.opacity(0.2), lineWidth: 2.5)
                Circle().inset(by: 1.25).trim(from: 0, to: CGFloat(value))
                    .stroke(Color.tide, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion || dimmed ? nil : .smooth(duration: 0.28), value: value)
                if artwork {
                    ActivityThumbnail(state: state, side: 18, circular: true)
                } else {
                    symbol(state.statusSymbol, size: 12)
                }
            case .bytes(let bytes):
                if picture {
                    ActivityThumbnail(state: state, side: 24, circular: true)
                    Text(verbatim: bytes.filter { !$0.isWhitespace })
                        .font(.system(size: 9, weight: .bold).monospacedDigit()).fontWidth(.compressed)
                        .lineLimit(1).minimumScaleFactor(0.82)
                        .frame(width: 22, height: 10)
                        .foregroundStyle(.white).background(.black, in: Capsule())
                        .offset(y: 5)
                } else {
                    Text(verbatim: bytes.split(whereSeparator: \.isWhitespace).joined(separator: "\n"))
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .lineLimit(2).minimumScaleFactor(0.75).multilineTextAlignment(.center)
                        .frame(width: 22, height: 22)
                }
            case .status(let name):
                if picture {
                    ActivityThumbnail(state: state, side: 21, circular: true)
                        .offset(x: -1.5, y: -1.5)
                    symbol(name, size: 8)
                        .frame(width: 12, height: 12)
                        .background(.black, in: Circle())
                        .offset(x: 4.75, y: 4.75)
                } else {
                    symbol(name, size: 16)
                }
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: stale ? tr("等待更新") : state.spokenLabel))
        .accessibilityValue(Text(verbatim: stale ? "" : state.spokenValue))
    }
}

struct IslandMark: View {
    let state: TransferAttributes.ContentState
    var minimal = false
    var stale = false
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited

    var body: some View {
        if minimal {
            IslandGauge(state: state, artwork: true, stale: stale)
        } else {
            ActivityThumbnail(state: state, side: 25, circular: limited)
        }
    }
}

private struct ActivityAmount: View {
    let state: TransferAttributes.ContentState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let quiet = reduceMotion || dimmed || state.ended || state.percent == 0
        Text(verbatim: state.compact)
            .monospacedDigit().fontWeight(.semibold)
            .lineLimit(1).minimumScaleFactor(0.72)
            .contentTransition(quiet ? .identity : .numericText(value: Double(state.percent)))
            .animation(quiet ? nil : .smooth(duration: 0.28), value: state.percent)
    }
}

struct IslandValue: View {
    let state: TransferAttributes.ContentState
    var limited = false
    var stale = false
    @Environment(\.isDynamicIslandLimitedInWidth) private var narrow

    var body: some View {
        if limited || narrow || stale || (state.phase == .complete && state.warning) {
            IslandGauge(state: state, artwork: false, stale: stale)
        } else {
            ViewThatFits(in: .horizontal) {
                ActivityAmount(state: state)
                if state.showsBytes {
                    IslandGauge(state: state, artwork: false, stale: false)
                } else {
                    Image(systemName: state.statusSymbol)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(state.ended ? state.statusTint : Color.primary)
            .frame(maxWidth: 42)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: state.spokenLabel))
            .accessibilityValue(Text(verbatim: state.spokenValue))
        }
    }
}

// Opaque text stays independent of the surrounding success/error tint,
// including the timestamp inside a colored result row.
private struct ActivityDetailInk: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    private static let standard = Color.adaptive(0x646972, 0x9DA5AE)
    private static let strong = Color.adaptive(0x343B44, 0xD1D7DE)

    func body(content: Content) -> some View {
        content.foregroundStyle(contrast == .increased ? Self.strong : Self.standard)
    }
}

// MARK: Expanded island

struct IslandHeaderLeading: View {
    let state: TransferAttributes.ContentState

    var body: some View {
        HStack(spacing: 7) {
            ActivityThumbnail(state: state).fixedSize()
            Text(verbatim: state.platform).font(.subheadline.weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.76)
        }
        .foregroundStyle(Color.tide)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

struct IslandHeaderTrailing: View {
    let state: TransferAttributes.ContentState
    var stale = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if stale {
                Image(systemName: "clock").accessibilityHidden(true)
                Text(verbatim: tr("等待更新")).font(.subheadline.weight(.semibold))
            } else if state.ended {
                Image(systemName: state.statusSymbol).accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: state.resultTitle).fixedSize()
                    Text(verbatim: state.compact)
                }
                .font(.subheadline.weight(.semibold))
                .accessibilityLabel(Text(verbatim: state.resultTitle))
            } else if !state.hasAmount {
                Image(systemName: state.statusSymbol).font(.headline).accessibilityHidden(true)
            } else {
                if state.total > 1 || state.showsBytes {
                    Text(verbatim: state.showsBytes ? tr("已接收") : tr("总进度"))
                        .font(.caption).modifier(ActivityDetailInk())
                }
                ActivityAmount(state: state).font(.title3).layoutPriority(1)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.75)
        .foregroundStyle(state.ended ? state.statusTint : Color.primary)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .combine)
    }
}

private struct CurrentStage: View {
    let item: TransferAttributes.Current

    var body: some View {
        let stage = item.unknownSize ? item.stage + " · " + tr("大小未知") : item.stage
        ViewThatFits(in: .horizontal) {
            Text(verbatim: item.media.label + " · " + stage).fixedSize()
            Text(verbatim: stage).fixedSize()
            Text(verbatim: item.unknownSize ? tr("大小未知") : item.stage)
        }
        .accessibilityLabel(Text(verbatim: item.media.label + " · " + stage))
    }
}

/// The camera leaves less width in the center than along the bottom. Keep
/// the filename in the full-width region so its suffix remains readable.
struct IslandHeaderCenter: View {
    let state: TransferAttributes.ContentState
    var lockScreen = false
    var stale = false

    var body: some View {
        Group {
            if state.ended {
                // The expanded header already announces the outcome. On the
                // Lock Screen reserve the byline for any otherwise hidden issue.
                if lockScreen && (state.warning || state.phase == .failed) {
                    Text(verbatim: state.resultTitle)
                } else if let selected = state.selection ?? state.overview?.contents, !selected.isEmpty {
                    Text(verbatim: selected)
                }
            } else if state.total > 1 {
                if let failed = state.failed, failed > 0 {
                    let full = state.doneCount + " · " + fmt("失败 %ld 项", failed)
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: full).fixedSize()
                        Text(verbatim: "\(state.completed ?? 0)/\(state.total) · " + fmt("失败 %ld 项", failed))
                    }
                    .accessibilityLabel(Text(verbatim: full))
                } else {
                    Text(verbatim: state.doneCount)
                }
            } else if stale {
                Text(verbatim: state.current?.media.label ?? tr("下载"))
            } else if let current = state.current {
                CurrentStage(item: current)
            } else {
                Text(verbatim: state.detail)
            }
        }
        .font(.caption.monospacedDigit()).modifier(ActivityDetailInk())
        .lineLimit(1).minimumScaleFactor(0.78)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

// MARK: Full width details

struct DownloadActivityView: View {
    let title: String
    let state: TransferAttributes.ContentState
    var expanded = false
    var stale = false
    @Environment(\.redactionReasons) private var redaction

    private var name: some View {
        Text(verbatim: state.current?.name ?? state.overview?.groupTitle ?? title)
            .font(.headline).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .privacySensitive()
            .accessibilityHidden(redaction.contains(.privacy))
    }

    private var lockHeader: some View {
        HStack(spacing: 11) {
            ActivityThumbnail(state: state).fixedSize()
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(verbatim: state.platform)
                        .font(.caption.weight(.semibold)).foregroundStyle(Color.tide)
                    IslandHeaderCenter(state: state, lockScreen: true, stale: stale).layoutPriority(1)
                }
                .lineLimit(1).minimumScaleFactor(0.78)
                name
            }
            if !state.ended {
                IslandHeaderTrailing(state: state, stale: stale).layoutPriority(1)
            }
        }
    }

    private var result: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if !expanded { Image(systemName: state.statusSymbol).accessibilityHidden(true) }
            Text(verbatim: state.detail).lineLimit(2)
        }
        .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(state.statusTint)
    }

    @ViewBuilder private var outcome: some View {
        if let action = state.resultAction {
            // Prefer the useful next step over a timestamp, but never trade
            // away counts or the actual failure reason to make room for it.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    result.fixedSize()
                    Spacer(minLength: 0)
                    Text(verbatim: action).font(.caption).modifier(ActivityDetailInk())
                        .fixedSize().accessibilityHidden(true)
                }
                result
            }
            .accessibilityHint(Text(verbatim: action))
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                result.layoutPriority(1)
                Spacer(minLength: 1)
                if let date = state.finishedAt {
                    Text(date, style: .time).font(.caption2).monospacedDigit()
                        .modifier(ActivityDetailInk()).lineLimit(1).minimumScaleFactor(0.8)
                }
            }
        }
    }

    @ViewBuilder private var currentDetail: some View {
        if let current = state.current, state.total > 1 {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(verbatim: fmt("第 %ld 项", current.index)).layoutPriority(1)
                CurrentStage(item: current)
                Spacer(minLength: 0)
                if let bytes = current.byteLabel {
                    if let expected = current.expectedLabel {
                        ViewThatFits(in: .horizontal) {
                            Text(verbatim: bytes + " / " + expected).fixedSize()
                            Text(verbatim: bytes)
                        }
                        .accessibilityLabel(Text(verbatim: fmt("已接收 %@", bytes)))
                        .accessibilityValue(Text(verbatim: tr("文件大小") + " " + expected))
                    } else {
                        Text(verbatim: bytes).layoutPriority(1)
                            .accessibilityLabel(Text(verbatim: fmt("已接收 %@", bytes)))
                    }
                }
                if let percent = current.percent, percent > 0 {
                    Text(verbatim: "\(percent)%")
                        .fontWeight(.semibold).foregroundStyle(Color.tide).layoutPriority(2)
                        .accessibilityLabel(Text(verbatim: tr("当前进度")))
                        .accessibilityValue(Text(verbatim: "\(percent)%"))
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
        } else if let current = state.current, let expected = current.expectedLabel {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if !state.showsBytes, let bytes = current.byteLabel {
                    Text(verbatim: fmt("已接收 %@", bytes))
                    Spacer(minLength: 0)
                }
                Text(verbatim: tr("文件大小") + " " + expected)
            }
            .lineLimit(1).minimumScaleFactor(0.8)
        } else if state.fraction != nil, state.percent > 0, let bytes = state.amountBytes {
            Text(verbatim: fmt("已接收 %@", bytes))
                .lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !expanded { lockHeader }
            if !stale, let value = state.fraction {
                ProgressView(value: value).progressViewStyle(.linear)
                    .controlSize(.small).tint(Color.tide)
                    .accessibilityHidden(true)
            }
            if expanded { name }
            if state.ended {
                if !expanded || state.detail != state.resultTitle {
                    outcome
                } else if let action = state.resultAction {
                    Text(verbatim: action).font(.caption).modifier(ActivityDetailInk()).lineLimit(2)
                }
            } else if !stale {
                currentDetail
                    .font(.caption.monospacedDigit()).modifier(ActivityDetailInk())
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .combine)
    }
}
#endif
