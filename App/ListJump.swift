import SwiftUI

/// Track displayed list rows rather than a scroll offset. A row can be
/// taller than the viewport in accessibility sizes or split-view layouts.
@Observable final class ListDepth {
    static let threshold=60
    @ObservationIgnored private var deep=Set<AnyHashable>()
    private(set) var show=false
    func update(_ id:AnyHashable,visible:Bool) {
        if visible {deep.insert(id)} else {deep.remove(id)}
        if show != !deep.isEmpty {show = !deep.isEmpty}
    }
}

extension View {
    func observeDepth<ID:Hashable>(_ depth:ListDepth,id:ID,offset:Int)->some View {
        let beyond=offset>=ListDepth.threshold
        return onAppear{depth.update(id,visible:beyond)}
            .onChange(of:beyond){_,value in depth.update(id,visible:value)}
            .onDisappear{depth.update(id,visible:false)}
    }
    func jumpToTop<ID:Hashable>(_ depth:ListDepth,first:ID?,last:ID?,count:Int)->some View {
        modifier(ListJump(depth:depth,first:first,last:last,count:count))
    }
}

private struct ListJump<ID:Hashable>:ViewModifier {
    let depth:ListDepth
    let first:ID?
    let last:ID?
    let count:Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func jump(_ proxy:ScrollViewProxy){
        guard let first else{return}
        withAnimation(reduceMotion ? nil:.snappy){proxy.scrollTo(first,anchor:.top)}
    }
    func body(content:Content)->some View {
        ScrollViewReader {proxy in
            content
                .overlay(alignment:.bottomTrailing) {
                    if count>ListDepth.threshold && depth.show {
                        Button {jump(proxy)} label:{
                            Label("回到顶部",systemImage:"arrow.up").labelStyle(.iconOnly)
                                .font(.body.weight(.semibold)).frame(width:32,height:32).contentShape(.rect)
                        }
                        .buttonStyle(.glass).buttonBorderShape(.circle)
                        .accessibilityIdentifier("list.jumpToTop")
                        .controlSize(.large)
                        .padding(.trailing,20).padding(.bottom,16)
                        .transition(.opacity)
                        #if DEBUG && targetEnvironment(simulator)
                        .onAppear{
                            guard ProcessInfo.processInfo.arguments.contains("-LongHistoryProbe") else{return}
                            try? Data().write(to:URL.documentsDirectory.appendingPathComponent("arrowReady"))
                        }
                        #endif
                    }
                }
                .animation(reduceMotion ? nil:.easeOut(duration:0.16),value:depth.show)
                #if DEBUG && targetEnvironment(simulator)
                .task(id:last){
                    let args=ProcessInfo.processInfo.arguments
                    guard args.contains("-TideUITest"),args.contains("-LongHistoryProbe"),
                          let last,count>ListDepth.threshold else{return}
                    for _ in 0..<6 {
                        try? await Task.sleep(for:.milliseconds(850))
                        guard !Task.isCancelled else{return}
                        if depth.show {break}
                        proxy.scrollTo(last,anchor:.bottom)
                    }
                    if await SimulatorProbe.awaitSignal("jumpHistory"){jump(proxy)}
                }
                #endif
        }
    }
}
