import SwiftUI
import UIKit

extension Color {
    static func adaptive(_ day:UInt32,_ night:UInt32)->Color {
        Color(uiColor:UIColor { traits in
            let c=traits.userInterfaceStyle == .dark ? night:day
            return UIColor(red:CGFloat(c>>16)/255,green:CGFloat((c>>8)&255)/255,blue:CGFloat(c&255)/255,alpha:1)
        })
    }
    static let tide=adaptive(0x37677F,0xACCDDC)
    // Accent text sits on a card, while the switch track sits under a white thumb.
    static let switchTrack=adaptive(0x007DBA,0x008FC5)
    static let strongSwitchTrack=adaptive(0x006899,0x007DBA)
    static let canvas=adaptive(0xF4F6F9,0x0F131A)
    static let surface=adaptive(0xFFFFFF,0x1C232C)
    static let well=adaptive(0xF0F4F7,0x29323D)
    static let action=adaptive(0xDDEBF2,0x354957)
    static let onAction=adaptive(0x21495F,0xD4EFFA)
    // Muted on grouped list backgrounds. Keep the confirmation sheet native.
    static let cacheAction=adaptive(0x9B4245,0xCA6969)
    static let strongCacheAction=adaptive(0x843339,0xE39696)
    static let downloadIssue=adaptive(0x92404B,0xF3AFAD)
    static let downloadComplete=adaptive(0x1D684F,0x8ADCB7)
}

/// One badge design for the history list and the Lock Screen result.
struct DownloadStatusBadge:View {
    let symbol:String
    let title:String
    let ink:Color
    @ScaledMetric(relativeTo:.caption) private var symbolSize:CGFloat=12

    var body:some View {
        HStack(alignment:.center,spacing:4) {
            Image(systemName:symbol)
                .symbolRenderingMode(.monochrome)
                .font(.system(size:symbolSize,weight:symbol == "checkmark" ? .bold:.medium))
                .frame(width:symbolSize+1,height:symbolSize+1)
                .accessibilityHidden(true)
            Text(verbatim:title)
                .font(.caption.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(ink)
        .padding(.horizontal,9).padding(.vertical,4)
        .background(ink.opacity(0.13),in:Capsule())
        .accessibilityElement(children:.combine)
    }
}
