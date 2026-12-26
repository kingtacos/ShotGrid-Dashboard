import AppKit
import ImageIO
import SwiftUI
import UserNotifications

/// The Details panel's cards (UI audit, approved mockup): white on the panel's grey,
/// a hairline edge and no shadow; the mockup's own colours in light and dark.
enum PanelStyle {
    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
    static let panel = dynamic(light: NSColor(srgbRed: 0.961, green: 0.965, blue: 0.973, alpha: 1),   // #f5f6f8
                               dark: NSColor(srgbRed: 0.137, green: 0.137, blue: 0.149, alpha: 1))    // #232326
    static let card = dynamic(light: .white,
                              dark: NSColor(srgbRed: 0.169, green: 0.169, blue: 0.184, alpha: 1))     // #2b2b2f
}

/// The mockup's selection and hover tints: a light blue whether or not the window is in
/// front (Daniel: "blue tint on selected shot"), and a faint grey under the pointer.
enum RowTint {
    static let selected = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.239, green: 0.608, blue: 1, alpha: 0.2)     // #3d9bff 20%
            : NSColor(srgbRed: 0.039, green: 0.447, blue: 0.91, alpha: 0.12) // #0a72e8 12%
    })
    static let hover = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.04) : NSColor(srgbRed: 0.463, green: 0.463, blue: 0.502, alpha: 0.07)
    })
}

/// The mockup's type scale, in points as its CSS pixels: what Daniel singled out
/// ("margins and space and font weight", 2026-10-16). Names semibold, steps medium,
/// body regular, secondary text grey.
enum Typo {
    static let name = Font.system(size: 13.5)
    static let namePrefix = Font.system(size: 12)
    static let step = Font.system(size: 13, weight: .medium)
    static let cardStep = Font.system(size: 14, weight: .medium)
    static let detail = Font.system(size: 11.5)
    static let pill = Font.system(size: 11, weight: .medium)
    static let progressPill = Font.system(size: 11.5, weight: .medium)
    static let note = Font.system(size: 12.5)
    static let small = Font.system(size: 11)
    static let due = Font.system(size: 12.5)
    static let group = Font.system(size: 12, weight: .semibold)
    static let groupCount = Font.system(size: 12, weight: .medium)
    static let episode = Font.system(size: 10.5, weight: .semibold)
    static let column = Font.system(size: 11, weight: .semibold)
    static let section = Font.system(size: 11, weight: .semibold)
    static let segment = Font.system(size: 12.5)
}

extension View {
    func panelCard(radius: CGFloat = 14, padding: CGFloat = 12) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelStyle.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
    }
}

/// Draggable divider for the Details panel. Dragging left widens the panel.
struct PanelDivider: View {
    @Binding var width: Double
    var range: ClosedRange<Double> = 240...560
    /// false: the panel is to the right (dragging left widens it);
    /// true: the panel is to the left (dragging right widens it).
    var growsRight = false
    @State private var startWidth: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .overlay {
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .resizeCursor()
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = startWidth ?? width
                                startWidth = start
                                let delta = growsRight ? value.translation.width : -value.translation.width
                                width = min(max(start + delta, range.lowerBound), range.upperBound)
                            }
                            .onEnded { _ in startWidth = nil }
                    )
            }
    }
}

/// Balances `NSCursor.resizeLeftRight.push()`/`pop()`, including when the view disappears while hovered.
private struct ResizeCursorModifier: ViewModifier {
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside && !pushed {
                    NSCursor.resizeLeftRight.push()
                    pushed = true
                } else if !inside && pushed {
                    NSCursor.pop()
                    pushed = false
                }
            }
            .onDisappear {
                if pushed {
                    NSCursor.pop()
                    pushed = false
                }
            }
    }
}

extension View {
    func resizeCursor() -> some View { modifier(ResizeCursorModifier()) }
}

/// Low-key debug info: who, how fresh, whether it's refreshing, and the
/// result of the last change. Bottom of the right-hand panel.
struct StatusLine: View {
    @Environment(DashboardStore.self) private var store

    var body: some View {
        // Runs show in the toolbar's activity pill now; this line keeps the notices.
        let running = false
        HStack(spacing: 6) {
            if let notice = store.notice {
                // Result of the last change (status, reply, Houdini shot); fades back to the usual line.
                Label(notice.text, systemImage: notice.isError ? "exclamationmark.triangle.fill"
                      : notice.isProgress ? "ellipsis.circle" : "checkmark.circle.fill")
                    .foregroundStyle(notice.isError ? Color.red : notice.isProgress ? Color.secondary : Color.green)
                    .help(notice.text)
                    .onTapGesture { store.notice = nil }
                    .task(id: notice.at) {
                        guard !notice.isProgress else { return }  // stays until the result replaces it
                        try? await Task.sleep(for: .seconds(notice.isError ? 12 : 6))
                        if store.notice == notice { withAnimation { store.notice = nil } }
                    }
            } else if store.isLoading {
                ProgressView().controlSize(.mini)
                Text("Refreshing…")
            } else if let updated = store.lastUpdated(for: store.currentScope) {
                Text("\(store.isFromCache ? "Saved" : "Updated") \(updated.formatted(date: .omitted, time: .shortened))")
                    .help(updated.formatted(date: .complete, time: .standard))
            }
            if !running, store.notice == nil, store.data != nil, let error = store.error {
                Text("· \(error)").foregroundStyle(.red.opacity(0.7)).lineLimit(1)
            }
            Group {
                Text("·")
                HoudiniConnectionMenu()
            }
            .houdiniOnly()
            Spacer(minLength: 12)
            // The keys, as the mockup's status bar lists them.
            Text(Build.hasHoudini ? "⌘K go to shot · Space Quick Look · ⌘↩ next step · ⌘. stop"
                                  : "⌘K go to shot · Space Quick Look · ⌘↩ next step")
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
