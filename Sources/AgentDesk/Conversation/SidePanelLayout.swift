import SwiftUI

/// Puts a resizable panel to the right of the content.
///
/// SwiftUI's `inspector` insists on its ideal width: in a window of ordinary size it pushes the
/// sidebar and itself out of view. This one takes what is available, and covers the content when
/// there is no room for both.
struct SidePanelLayout<Content: View, Panel: View>: View {
    let isPresented: Bool
    @ViewBuilder let content: Content
    @ViewBuilder let panel: Panel

    @AppStorage("sidePanelWidth") private var preferredWidth = 420.0
    @State private var widthBeforeDrag: CGFloat?

    private static var minimumPanelWidth: CGFloat { 300 }
    private static var minimumContentWidth: CGFloat { 420 }

    var body: some View {
        GeometryReader { geometry in
            let available = geometry.size.width
            let maximum = available - Self.minimumContentWidth
            let isCovering = maximum < Self.minimumPanelWidth
            let width = isCovering ? available : min(max(preferredWidth, Self.minimumPanelWidth), maximum)
            ZStack(alignment: .trailing) {
                content
                    .frame(width: isPresented && !isCovering ? available - width : available)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isPresented {
                    panel
                        .frame(width: width)
                        .overlay(alignment: .leading) { if !isCovering { handle(width: width, maximum: maximum) } }
                        .transition(.move(edge: .trailing))
                }
            }
            .animation(.snappy(duration: 0.22), value: isPresented)
        }
        .clipped()
    }

    private func handle(width: CGFloat, maximum: CGFloat) -> some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(.rect)
                    .pointerStyle(.columnResize)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = widthBeforeDrag ?? width
                                widthBeforeDrag = start
                                preferredWidth = min(max(start - value.translation.width, Self.minimumPanelWidth), maximum)
                            }
                            .onEnded { _ in widthBeforeDrag = nil }
                    )
            }
    }
}
