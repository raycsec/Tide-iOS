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

private extension TransferAttributes.ContentState {
    var warning: Bool { (albumMisses ?? 0) > 0 }
    var statusTint: Color { warning ? .downloadIssue : phase.tint }
    var statusSymbol: String { warning ? "exclamationmark.triangle" : phase.symbol }
    var platform: String { overview?.platform ?? tr("拾流") }
    var doneCount: String { fmt("已完成 %ld / %ld 项", completed ?? 0, total) }

    // Byte-only streams have no meaningful percentage. In a batch we can
    // still show the contribution of completed and measurable transfers.
    var fraction: Double? {
        guard !ended, progress.isFinite, progress > 0,
              total > 1 || current == nil || current?.progress != nil else { return nil }
        return min(progress, 0.99)
    }

    var resultLabel: String {
        if total == 1 && (phase == .failed || phase == .paused || phase == .cancelled) {
            return phase.label
        }
        if phase == .partial, let misses = albumMisses, misses > 0 {
            return detail + " · " + fmt("%ld 项未存入相册", misses)
        }
        return detail
    }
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    private static let images: NSCache<NSData, UIImage> = {
        let cache = NSCache<NSData, UIImage>()
        cache.countLimit = 12
        cache.totalCostLimit = 384 * 1024
        return cache
    }()

    private var bitmap: UIImage? {
        guard let data = state.picture, !data.isEmpty,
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
        let quiet = reduceMotion || dimmed
        let image = bitmap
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

/// Both the detached minimal island and the limited-width trailing region
/// fit inside a 28 pt circle. Only the detached view needs its own artwork.
private struct IslandGauge: View {
    let state: TransferAttributes.ContentState
    let artwork: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let quiet = reduceMotion || dimmed
        let bytes = !state.ended && state.fraction == nil ? state.byteLabel : nil
        ZStack {
            if let value = state.fraction {
                Circle().strokeBorder(.primary.opacity(0.2), lineWidth: 2.5)
                Circle().inset(by: 1.25).trim(from: 0, to: CGFloat(value))
                    .stroke(Color.tide, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(quiet ? nil : .smooth(duration: 0.28), value: value)
            }
            if artwork && !state.ended {
                ActivityThumbnail(state: state, side: state.fraction == nil ? 24 : 18, circular: true)
                    .opacity(bytes == nil ? 1 : 0.28)
            }
            if let bytes {
                Text(verbatim: bytes.split(whereSeparator: \.isWhitespace).joined(separator: "\n"))
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .lineLimit(2).minimumScaleFactor(0.75).multilineTextAlignment(.center)
                    .frame(width: 22, height: 22)
            } else if !artwork || state.ended {
                Image(systemName: state.statusSymbol)
                    .font(.system(size: state.fraction == nil ? 16 : 12, weight: .semibold))
                    .foregroundStyle(state.statusTint)
                    .contentTransition(quiet ? .identity : .symbolEffect(.replace))
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: state.phase.label))
        .accessibilityValue(Text(verbatim: state.ended ? state.resultLabel : state.compact))
    }
}

struct IslandMark: View {
    let state: TransferAttributes.ContentState
    var minimal = false
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited

    var body: some View {
        if minimal {
            IslandGauge(state: state, artwork: true)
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
    @Environment(\.isDynamicIslandLimitedInWidth) private var narrow

    var body: some View {
        if limited || narrow {
            IslandGauge(state: state, artwork: false)
        } else {
            ActivityAmount(state: state)
                .font(.system(size: 13))
                .foregroundStyle(state.ended ? state.statusTint : Color.primary)
                .frame(maxWidth: 42)
                .accessibilityLabel(Text(verbatim: state.phase.label))
                .accessibilityValue(Text(verbatim: state.ended ? state.resultLabel : state.compact))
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

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if state.ended {
                Image(systemName: state.statusSymbol).accessibilityHidden(true)
                Text(verbatim: state.phase.label).font(.subheadline.weight(.semibold))
            } else {
                if state.total > 1 {
                    Text(verbatim: tr("总进度")).font(.caption).modifier(ActivityDetailInk())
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
        ViewThatFits(in: .horizontal) {
            Text(verbatim: item.media.label + " · " + item.stage).fixedSize()
            Text(verbatim: item.stage)
        }
    }
}

/// The camera leaves less width in the center than along the bottom. Keep
/// the filename in the full-width region so its suffix remains readable.
struct IslandHeaderCenter: View {
    let state: TransferAttributes.ContentState

    var body: some View {
        Group {
            if state.ended {
                if let info = state.overview, !info.contents.isEmpty {
                    Text(verbatim: info.contents)
                }
            } else if state.total > 1 {
                Text(verbatim: state.doneCount)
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

    private var name: some View {
        Text(verbatim: state.current?.name ?? state.overview?.groupTitle ?? title)
            .font(.headline).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .privacySensitive()
    }

    private var lockHeader: some View {
        HStack(spacing: 11) {
            ActivityThumbnail(state: state).fixedSize()
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(verbatim: state.platform)
                        .font(.caption.weight(.semibold)).foregroundStyle(Color.tide)
                    IslandHeaderCenter(state: state).layoutPriority(1)
                }
                .lineLimit(1).minimumScaleFactor(0.78)
                name
            }
            if !state.ended {
                IslandHeaderTrailing(state: state).layoutPriority(1)
            }
        }
    }

    private var outcome: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: state.statusSymbol).accessibilityHidden(true)
            Text(verbatim: state.resultLabel).lineLimit(2).layoutPriority(1)
            Spacer(minLength: 1)
            if let date = state.finishedAt {
                Text(date, style: .time).font(.caption2).modifier(ActivityDetailInk())
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(state.statusTint)
    }

    @ViewBuilder private var currentDetail: some View {
        if let current = state.current, state.total > 1 {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(verbatim: fmt("第 %ld 项", current.index)).layoutPriority(1)
                CurrentStage(item: current)
                Spacer(minLength: 0)
                if let bytes = current.byteLabel {
                    Text(verbatim: bytes).layoutPriority(1)
                }
                if let percent = current.percent, percent > 0 || current.received == nil {
                    Text(verbatim: "\(percent)%")
                        .fontWeight(.semibold).foregroundStyle(Color.tide).layoutPriority(2)
                        .accessibilityLabel(Text(verbatim: tr("当前进度")))
                        .accessibilityValue(Text(verbatim: "\(percent)%"))
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
        } else if state.fraction != nil, state.percent > 0, let bytes = state.byteLabel {
            Text(verbatim: fmt("已接收 %@", bytes))
                .lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !expanded { lockHeader }
            if let value = state.fraction {
                ProgressView(value: value).progressViewStyle(.linear)
                    .controlSize(.small).tint(Color.tide)
                    .accessibilityHidden(true)
            }
            if expanded { name }
            if state.ended {
                outcome
            } else {
                currentDetail
                    .font(.caption.monospacedDigit()).modifier(ActivityDetailInk())
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .combine)
    }
}
#endif
