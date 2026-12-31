// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import FarsightRFB

/// A pointer-level action produced by interpreting touch gestures.
public enum PointerAction: Equatable, Sendable {
    case move(x: Int, y: Int)
    case buttons(UInt8)
    case scroll(RFBClient.ScrollDirection, steps: Int)
    case shortcut(RemoteShortcut)
}

/// Translates touch gestures (iPhone / iPad / Vision Pro) into remote pointer actions.
///
/// Platform-independent so it can be unit-tested; the UIKit layer feeds it points already
/// converted to remote framebuffer coordinates (for Touch mode) or view deltas (for Trackpad mode).
public struct GestureInterpreter: Sendable {
    public var mode: CursorMode
    public var platform: RemotePlatform
    public private(set) var cursorX: Double
    public private(set) var cursorY: Double
    public var bounds: RFBRect
    /// Trackpad mode speed multiplier.
    public var trackpadSpeed: Double = 1.6
    /// Points of two-finger travel per scroll step.
    public var scrollStepDistance: Double = 18

    private var scrollAccumulator = (x: 0.0, y: 0.0)
    private var dragButtons: UInt8 = 0

    public init(mode: CursorMode, platform: RemotePlatform, bounds: RFBRect) {
        self.mode = mode
        self.platform = platform
        self.bounds = bounds
        cursorX = Double(bounds.width) / 2
        cursorY = Double(bounds.height) / 2
    }

    public var cursor: (x: Int, y: Int) { (Int(cursorX.rounded()), Int(cursorY.rounded())) }

    private mutating func place(_ x: Double, _ y: Double) -> PointerAction {
        cursorX = min(max(x, Double(bounds.x)), Double(bounds.maxX - 1))
        cursorY = min(max(y, Double(bounds.y)), Double(bounds.maxY - 1))
        return .move(x: cursor.x, y: cursor.y)
    }

    static func button(forFingers n: Int) -> UInt8 {
        switch n { case 2: return 1 << 2; case 3: return 1 << 1; default: return 1 }
    }

    /// Tap with `fingers`; `point` is the remote coordinate under the touch (used in Touch mode).
    public mutating func tap(fingers: Int, at point: (x: Double, y: Double), count: Int = 1) -> [PointerAction] {
        var actions = [PointerAction]()
        if mode == .touch && fingers == 1 { actions.append(place(point.x, point.y)) }
        let b = Self.button(forFingers: fingers)
        for _ in 0..<max(1, count) { actions += [.buttons(b), .buttons(0)] }
        return actions
    }

    /// One-finger pan. In Touch mode `point` is absolute; in Trackpad mode `delta` (view points) moves relatively.
    public mutating func pan(at point: (x: Double, y: Double), delta: (dx: Double, dy: Double), scale: Double = 1) -> [PointerAction] {
        switch mode {
        case .touch: return [place(point.x, point.y)]
        case .trackpad:
            let speed = trackpadSpeed * (1 + min(hypot(delta.dx, delta.dy) / 40, 1.5))
            return [place(cursorX + delta.dx * speed / scale, cursorY + delta.dy * speed / scale)]
        }
    }

    /// Long-press then drag: `fingers` chooses left / right / middle button.
    public mutating func beginDrag(fingers: Int, at point: (x: Double, y: Double)) -> [PointerAction] {
        dragButtons = Self.button(forFingers: fingers)
        var a = [PointerAction]()
        if mode == .touch { a.append(place(point.x, point.y)) }
        a.append(.buttons(dragButtons))
        return a
    }

    public mutating func drag(at point: (x: Double, y: Double), delta: (dx: Double, dy: Double), scale: Double = 1) -> [PointerAction] {
        pan(at: point, delta: delta, scale: scale) + [.buttons(dragButtons)]
    }

    public mutating func endDrag() -> [PointerAction] {
        dragButtons = 0
        return [.buttons(0)]
    }

    /// Two-finger scroll; natural direction (content follows fingers).
    public mutating func scroll(delta: (dx: Double, dy: Double)) -> [PointerAction] {
        scrollAccumulator.x += delta.dx
        scrollAccumulator.y += delta.dy
        var actions = [PointerAction]()
        let vSteps = Int(scrollAccumulator.y / scrollStepDistance)
        if vSteps != 0 {
            actions.append(.scroll(vSteps > 0 ? .up : .down, steps: abs(vSteps)))
            scrollAccumulator.y -= Double(vSteps) * scrollStepDistance
        }
        let hSteps = Int(scrollAccumulator.x / scrollStepDistance)
        if hSteps != 0 {
            actions.append(.scroll(hSteps > 0 ? .left : .right, steps: abs(hSteps)))
            scrollAccumulator.x -= Double(hSteps) * scrollStepDistance
        }
        return actions
    }

    public enum SwipeDirection: Sendable { case up, down, left, right }

    /// Three-finger swipe → Mission Control / App Windows / Spaces on a Mac.
    public func threeFingerSwipe(_ d: SwipeDirection) -> [PointerAction] {
        guard platform == .mac else { return [] }
        switch d {
        case .up: return [.shortcut(.missionControl)]
        case .down: return [.shortcut(.appWindows)]
        case .left: return [.shortcut(.nextSpace)]
        case .right: return [.shortcut(.previousSpace)]
        }
    }

    public enum Edge: Sendable { case top, bottom, left, right }

    /// Swiping in from a screen edge pushes the cursor to that edge (reveals the Dock / menu bar).
    public mutating func edgeSwipe(_ e: Edge) -> [PointerAction] {
        switch e {
        case .top: return [place(cursorX, Double(bounds.y))]
        case .bottom: return [place(cursorX, Double(bounds.maxY - 1))]
        case .left: return [place(Double(bounds.x), cursorY)]
        case .right: return [place(Double(bounds.maxX - 1), cursorY)]
        }
    }

    public enum Corner: Sendable { case topLeft, topRight, bottomLeft, bottomRight }

    /// Swiping in from a corner triggers the remote Mac's Hot Corner.
    public mutating func hotCorner(_ c: Corner) -> [PointerAction] {
        let l = Double(bounds.x), r = Double(bounds.maxX - 1), t = Double(bounds.y), b = Double(bounds.maxY - 1)
        switch c {
        case .topLeft: return [place(l, t)]
        case .topRight: return [place(r, t)]
        case .bottomLeft: return [place(l, b)]
        case .bottomRight: return [place(r, b)]
        }
    }
}
