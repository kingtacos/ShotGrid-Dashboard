import SwiftUI

/// Zoom and pan for the viewer, Quick Look and note images (Daniel, 2026-10-22: pinch to
/// zoom on playblasts and images). Scale 1 is fit; the offset is in points of the view.
struct ZoomPan: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero
    static let maxScale: CGFloat = 8

    var isZoomed: Bool { scale > 1.001 }

    /// Keeps the content covering the view: no panning past its edges.
    mutating func clamp(in size: CGSize) {
        scale = min(Self.maxScale, max(1, scale))
        let limitX = (scale - 1) * size.width / 2, limitY = (scale - 1) * size.height / 2
        offset = CGSize(width: min(limitX, max(-limitX, offset.width)), height: min(limitY, max(-limitY, offset.height)))
    }
}

extension View {
    /// The content, zoomed and panned (put .clipped() on its container).
    func zoomed(_ zoom: ZoomPan) -> some View {
        scaleEffect(zoom.scale).offset(zoom.offset)
    }

    /// Pinch to zoom toward the fingers, drag to pan while zoomed, double-click to fit
    /// (unless the view uses double-click itself). Attach it outside any overlays that
    /// take clicks, so the gestures still reach it.
    func zoomGestures(_ zoom: Binding<ZoomPan>, doubleClickResets: Bool = true, place: String) -> some View {
        modifier(ZoomGestures(zoom: zoom, doubleClickResets: doubleClickResets, place: place))
    }
}

/// Scroll-wheel input for a zoomable view: a two-finger scroll pans while zoomed,
/// ⌘-scroll zooms toward the pointer (a mouse has no pinch). Only over the view.
@MainActor
private final class ScrollZoom {
    var hovering = false
    var location: CGPoint = .zero
    var size: CGSize = .zero
    var zoom: Binding<ZoomPan>?
    nonisolated(unsafe) private var monitor: Any?

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { (self?.handle(event) ?? false) ? nil : event }
        }
    }

    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// True when the event was used (zoomed or panned), so nothing else scrolls with it.
    private func handle(_ event: NSEvent) -> Bool {
        guard hovering, let zoom else { return false }
        let lines: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
        var next = zoom.wrappedValue
        if event.modifierFlags.contains(.command) {
            let start = next
            next.scale = min(ZoomPan.maxScale, max(1, start.scale * exp(event.scrollingDeltaY * lines * 0.01)))
            let anchor = CGSize(width: location.x - size.width / 2, height: location.y - size.height / 2)
            let ratio = next.scale / start.scale
            next.offset = CGSize(width: anchor.width - (anchor.width - start.offset.width) * ratio,
                                 height: anchor.height - (anchor.height - start.offset.height) * ratio)
        } else {
            guard next.isZoomed else { return false }
            next.offset.width += event.scrollingDeltaX * lines
            next.offset.height += event.scrollingDeltaY * lines
        }
        next.clamp(in: size)
        zoom.wrappedValue = next
        return true
    }
}

private struct ZoomGestures: ViewModifier {
    @Binding var zoom: ZoomPan
    let doubleClickResets: Bool
    let place: String
    @State private var size: CGSize = .zero
    @State private var pinchStart: ZoomPan?
    @State private var dragStart: CGSize?
    @State private var scroll = ScrollZoom()

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { proxy in
                Color.clear.onAppear { size = proxy.size; scroll.size = proxy.size }
                    .onChange(of: proxy.size) { _, new in size = new; scroll.size = new }
            })
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let point): scroll.hovering = true; scroll.location = point
                case .ended: scroll.hovering = false
                }
            }
            .onAppear { scroll.zoom = $zoom; scroll.install() }
            .onDisappear { scroll.remove() }
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        let start = pinchStart ?? zoom
                        if pinchStart == nil { pinchStart = start }
                        // The point under the fingers stays put: p = (L - o0) / s0, o1 = L - p * s1.
                        let anchor = CGSize(width: value.startLocation.x - size.width / 2,
                                            height: value.startLocation.y - size.height / 2)
                        var next = ZoomPan(scale: min(ZoomPan.maxScale, max(1, start.scale * value.magnification)))
                        let ratio = next.scale / start.scale
                        next.offset = CGSize(width: anchor.width - (anchor.width - start.offset.width) * ratio,
                                             height: anchor.height - (anchor.height - start.offset.height) * ratio)
                        next.clamp(in: size)
                        zoom = next
                    }
                    .onEnded { _ in
                        pinchStart = nil
                        Metrics.shared.event("zoom", ["where": place, "scale": Double(zoom.scale)])
                    })
            .simultaneousGesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { value in
                        guard zoom.isZoomed else { return }
                        let start = dragStart ?? zoom.offset
                        if dragStart == nil { dragStart = start }
                        var next = zoom
                        next.offset = CGSize(width: start.width + value.translation.width,
                                             height: start.height + value.translation.height)
                        next.clamp(in: size)
                        zoom = next
                    }
                    .onEnded { _ in dragStart = nil })
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    guard doubleClickResets, zoom.isZoomed else { return }
                    withAnimation(.easeOut(duration: 0.18)) { zoom = ZoomPan() }
                },
                including: doubleClickResets ? .all : .subviews)
    }
}
