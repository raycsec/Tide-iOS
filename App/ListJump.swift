import SwiftUI

/// Only rows currently intersecting this list count. This also handles a
/// scrollbar jump, split-view resizing and variable Dynamic Type row heights.
@Observable final class ListDepth {
    static let threshold=60
    let space=UUID()
    @ObservationIgnored private var deep=Set<AnyHashable>()
    private(set) var show=false
    func update(_ id:AnyHashable,visible:Bool) {
        if visible {deep.insert(id)} else {deep.remove(id)}
        if show != !deep.isEmpty {show = !deep.isEmpty}
    }
}

extension View {
    func observeDepth<ID:Hashable>(_ depth:ListDepth,id:ID,offset:Int)->some View {
        let space=depth.space
        return onGeometryChange(for:Bool.self){geometry in
            guard offset>=ListDepth.threshold,
                  let viewport=geometry.bounds(of:.named(space)) else{return false}
            return viewport.contains(CGPoint(x:geometry.size.width/2,y:geometry.size.height/2))
        } action:{visible in depth.update(id,visible:visible)}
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
                .coordinateSpace(name:depth.space)
                .overlay(alignment:.bottomTrailing) {
                    if count>ListDepth.threshold && depth.show {
                        Button {jump(proxy)} label:{
                            Label("回到顶部",systemImage:"arrow.up").labelStyle(.iconOnly)
                                .font(.body.weight(.semibold)).frame(width:44,height:44)
                        }
                        .buttonStyle(.glass).buttonBorderShape(.circle)
                        .accessibilityIdentifier("list.jumpToTop")
                        .padding(.trailing,20).padding(.bottom,12)
                        .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil:.easeOut(duration:0.16),value:depth.show)
                #if DEBUG && targetEnvironment(simulator)
                .task(id:last){
                    let args=ProcessInfo.processInfo.arguments
                    guard args.contains("-TideUITest"),args.contains("-LongHistoryProbe"),
                          let last,count>ListDepth.threshold else{return}
                    try? await Task.sleep(for:.milliseconds(900))
                    guard !Task.isCancelled else{return}
                    proxy.scrollTo(last,anchor:.bottom)
                    if await SimulatorProbe.awaitSignal("jumpHistory"){jump(proxy)}
                }
                #endif
        }
    }
}
