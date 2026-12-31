// SPDX-License-Identifier: GPL-3.0-or-later
#if os(iOS) || os(visionOS)
import SwiftUI

/// The touch gestures for controlling a remote computer, shown once on first connect and from
/// the session toolbar.
struct TouchGesturesView: View {
    @Environment(\.dismiss) private var dismiss

    private struct Gesture: Identifiable {
        let id = UUID()
        let symbol: String, title: String, detail: String
    }

    private let gestures: [Gesture] = [
        .init(symbol: "hand.tap", title: "Click", detail: "Tap. Tap twice to double-click."),
        .init(symbol: "hand.tap.fill", title: "Right-click", detail: "Tap with two fingers."),
        .init(symbol: "hand.draw", title: "Drag", detail: "Touch and hold, then move. Hold with two fingers to drag with the right button."),
        .init(symbol: "arrow.up.and.down", title: "Scroll", detail: "Drag with two fingers."),
        .init(symbol: "arrow.up.left.and.arrow.down.right", title: "Zoom", detail: "Pinch, or double-tap with two fingers. Drag with two fingers to move around while zoomed."),
        .init(symbol: "rectangle.3.group", title: "Mission Control and Spaces", detail: "Swipe up or down with three fingers for Mission Control and App Exposé; left or right to change Spaces."),
        .init(symbol: "dock.rectangle", title: "Dock and menu bar", detail: "Swipe in from an edge of the screen to move the pointer there."),
        .init(symbol: "rectangle.and.hand.point.up.left", title: "Trackpad mode", detail: "Choose Trackpad in the toolbar to move the pointer like a laptop trackpad instead of where you touch."),
        .init(symbol: "keyboard", title: "Keyboard and shortcuts", detail: "Use the shortcut bar at the bottom for ⌘, ⌥, ⌃ and Esc, or connect a hardware keyboard."),
    ]

    var body: some View {
        NavigationStack {
            List(gestures) { g in
                Label {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(g.title).font(.headline)
                        Text(g.detail).font(.subheadline).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: g.symbol).foregroundStyle(Color.accentColor)
                }
                .accessibilityElement(children: .combine)
            }
            .navigationTitle("Touch Gestures")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
#endif
