// SPDX-License-Identifier: GPL-3.0-or-later
#if os(macOS)
import AppKit
import SwiftUI
import FarsightCore
import FarsightRFB

struct RemoteDisplay: NSViewRepresentable {
    let session: RemoteSession

    func makeNSView(context: Context) -> RemoteDisplayNSView {
        let v = RemoteDisplayNSView()
        v.session = session
        return v
    }

    func updateNSView(_ v: RemoteDisplayNSView, context: Context) {
        v.session = session
        v.render(image: session.image, visible: session.visibleRect, frameCount: session.frameCount)
        v.updateCursor(session.cursorImage, cursor: session.cursor)
    }
}

/// Renders the remote framebuffer and forwards keyboard, mouse and scroll input.
final class RemoteDisplayNSView: NSView {
    weak var session: RemoteSession?
    private var imageSize = CGSize.zero
    private var visible = RFBRect(x: 0, y: 0, width: 0, height: 0)
    private var buttons: UInt8 = 0
    private var pressedKeys: [UInt16: UInt32] = [:]
    private var modifierState: NSEvent.ModifierFlags = []
    private var scrollAccumulator = CGPoint.zero
    private var remoteCursor: NSCursor?
    private var resizeWork: DispatchWorkItem?
    private var lastRenderedFrame = -1

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
        layer?.minificationFilter = .trilinear
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        window?.acceptsMouseMovedEvents = true
    }

    func render(image: CGImage?, visible: RFBRect, frameCount: Int) {
        guard let image else { return }
        guard frameCount != lastRenderedFrame || visible != self.visible else { return }
        lastRenderedFrame = frameCount
        self.visible = visible
        let shown = visible == RFBRect(x: 0, y: 0, width: image.width, height: image.height)
            ? image
            : image.cropping(to: CGRect(x: visible.x, y: visible.y, width: visible.width, height: visible.height)) ?? image
        imageSize = CGSize(width: shown.width, height: shown.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = shown
        CATransaction.commit()
    }

    func updateCursor(_ image: CGImage?, cursor: RemoteCursor?) {
        guard let image, let cursor else { return }
        let scale = displayScale
        let size = NSSize(width: CGFloat(cursor.width) * scale, height: CGFloat(cursor.height) * scale)
        let ns = NSImage(cgImage: image, size: size)
        remoteCursor = NSCursor(image: ns, hotSpot: NSPoint(x: CGFloat(cursor.hotspotX) * scale, y: CGFloat(cursor.hotspotY) * scale))
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: remoteCursor ?? .arrow)
    }

    /// The aspect-fit rect the image occupies in the view, and points-per-remote-pixel.
    private var contentRect: CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return bounds }
        let s = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * s, h = imageSize.height * s
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    private var displayScale: CGFloat {
        imageSize.width > 0 ? contentRect.width / imageSize.width : 1
    }

    private func remotePoint(_ event: NSEvent) -> (Int, Int) {
        let p = convert(event.locationInWindow, from: nil)
        let r = contentRect
        let x = (p.x - r.minX) / r.width * imageSize.width
        let y = (p.y - r.minY) / r.height * imageSize.height
        return (Int(min(max(x, 0), imageSize.width - 1)), Int(min(max(y, 0), imageSize.height - 1)))
    }

    // MARK: Resize remote to fit

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard let session, session.screen.resizeRemoteToFit else { return }
        resizeWork?.cancel()
        let scale = window?.backingScaleFactor ?? 2
        let work = DispatchWorkItem { [weak session] in
            session?.requestRemoteSize(width: Int(newSize.width * scale), height: Int(newSize.height * scale))
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // MARK: Mouse

    private func sendPointer(_ e: NSEvent) {
        let (x, y) = remotePoint(e)
        session?.pointer(x: x, y: y, buttons: buttons)
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        // Control-click acts as right click, like on a Mac.
        buttons |= e.modifierFlags.contains(.control) ? 4 : 1
        sendPointer(e)
    }
    override func mouseUp(with e: NSEvent) { buttons &= ~5; sendPointer(e) }
    override func rightMouseDown(with e: NSEvent) { buttons |= 4; sendPointer(e) }
    override func rightMouseUp(with e: NSEvent) { buttons &= ~4; sendPointer(e) }
    override func otherMouseDown(with e: NSEvent) { buttons |= 2; sendPointer(e) }
    override func otherMouseUp(with e: NSEvent) { buttons &= ~2; sendPointer(e) }
    override func mouseMoved(with e: NSEvent) { sendPointer(e) }
    override func mouseDragged(with e: NSEvent) { sendPointer(e) }
    override func rightMouseDragged(with e: NSEvent) { sendPointer(e) }
    override func otherMouseDragged(with e: NSEvent) { sendPointer(e) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self))
    }

    override func scrollWheel(with e: NSEvent) {
        let factor: CGFloat = e.hasPreciseScrollingDeltas ? 0.1 : 1
        scrollAccumulator.x += e.scrollingDeltaX * factor
        scrollAccumulator.y += e.scrollingDeltaY * factor
        let (x, y) = remotePoint(e)
        let v = Int(scrollAccumulator.y)
        if v != 0 {
            session?.scroll(v > 0 ? .up : .down, x: x, y: y, steps: abs(v))
            scrollAccumulator.y -= CGFloat(v)
        }
        let h = Int(scrollAccumulator.x)
        if h != 0 {
            session?.scroll(h > 0 ? .left : .right, x: x, y: y, steps: abs(h))
            scrollAccumulator.x -= CGFloat(h)
        }
    }

    // MARK: Keyboard

    static func specialKeysym(_ keyCode: UInt16) -> UInt32? {
        switch keyCode {
        case 36: return KeySym.returnKey
        case 76: return KeySym.keypadEnter
        case 48: return KeySym.tab
        case 51: return KeySym.backSpace
        case 117: return KeySym.delete
        case 53: return KeySym.escape
        case 123: return KeySym.left
        case 124: return KeySym.right
        case 125: return KeySym.down
        case 126: return KeySym.up
        case 115: return KeySym.home
        case 119: return KeySym.end
        case 116: return KeySym.pageUp
        case 121: return KeySym.pageDown
        case 114: return KeySym.insert
        case 49: return KeySym.space
        case 122: return KeySym.function(1)
        case 120: return KeySym.function(2)
        case 99: return KeySym.function(3)
        case 118: return KeySym.function(4)
        case 96: return KeySym.function(5)
        case 97: return KeySym.function(6)
        case 98: return KeySym.function(7)
        case 100: return KeySym.function(8)
        case 101: return KeySym.function(9)
        case 109: return KeySym.function(10)
        case 103: return KeySym.function(11)
        case 111: return KeySym.function(12)
        default: return nil
        }
    }

    private func keysym(for e: NSEvent) -> UInt32? {
        if let k = Self.specialKeysym(e.keyCode) { return k }
        // With ⌥ held macOS composes characters (⌥e → ´); servers expect the base key plus Alt.
        let chars = e.modifierFlags.contains(.option) || e.modifierFlags.contains(.control) || e.modifierFlags.contains(.command)
            ? e.charactersIgnoringModifiers : e.characters
        guard let scalar = chars?.unicodeScalars.first else { return nil }
        return KeySym.forScalar(scalar)
    }

    override func keyDown(with e: NSEvent) {
        if let existing = pressedKeys[e.keyCode], e.isARepeat {
            session?.key(existing, down: true)
            return
        }
        guard let k = keysym(for: e) else { return }
        pressedKeys[e.keyCode] = k
        session?.key(k, down: true)
    }

    override func keyUp(with e: NSEvent) {
        guard let k = pressedKeys.removeValue(forKey: e.keyCode) ?? keysym(for: e) else { return }
        session?.key(k, down: false)
    }

    /// ⌘-combinations never reach keyDown; forward them to the remote, except a few window shortcuts.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return false }
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command && ["w", "q", "`"].contains(key) { return false }
        if mods.contains(.control) && mods.contains(.shift) && Int(key) != nil { return false }
        if mods == [.command, .shift] && ["o", "r"].contains(key) { return false }
        guard let k = keysym(for: e) else { return false }
        session?.key(k, down: true)
        session?.key(k, down: false)
        return true
    }

    override func flagsChanged(with e: NSEvent) {
        let new = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let commandKey = session?.screen.effectiveCommandKey ?? .meta
        let map: [(NSEvent.ModifierFlags, UInt32)] = [
            (.shift, KeySym.shiftL), (.control, KeySym.controlL), (.option, KeySym.altL),
            (.command, commandKey.leftKeysym), (.capsLock, KeySym.capsLock),
        ]
        for (flag, sym) in map where new.contains(flag) != modifierState.contains(flag) {
            if flag == .capsLock {
                session?.key(sym, down: true); session?.key(sym, down: false)
            } else {
                session?.key(sym, down: new.contains(flag))
            }
        }
        modifierState = new
    }

    /// Release held modifiers when focus leaves, so the remote never gets a stuck key.
    override func resignFirstResponder() -> Bool {
        let commandKey = session?.screen.effectiveCommandKey ?? .meta
        for sym in [KeySym.shiftL, KeySym.controlL, KeySym.altL, commandKey.leftKeysym] { session?.key(sym, down: false) }
        for (_, sym) in pressedKeys { session?.key(sym, down: false) }
        pressedKeys.removeAll()
        modifierState = []
        return super.resignFirstResponder()
    }

    // MARK: File drop (upload over SSH)

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        session?.screen.ssh.enabled == true ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let session, session.screen.ssh.enabled,
              let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty else { return false }
        Task { await session.upload(files: urls) }
        return true
    }
}
#endif
