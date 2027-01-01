// SPDX-License-Identifier: GPL-3.0-or-later
#if os(macOS)
import AppKit
import SwiftUI
import FarsightCore
import FarsightRFB

struct RemoteDisplay: NSViewRepresentable {
    let session: RemoteSession
    @Binding var captureKeyboard: Bool
    /// Asked when the user closes the window; returns false to let the window close normally.
    var onCloseRequest: () -> Bool = { false }

    func makeNSView(context: Context) -> RemoteDisplayNSView {
        let v = RemoteDisplayNSView()
        v.session = session
        return v
    }

    func updateNSView(_ v: RemoteDisplayNSView, context: Context) {
        v.session = session
        v.captureAll = captureKeyboard
        v.onCaptureChange = { captureKeyboard = $0 }
        v.onCloseRequest = onCloseRequest
        v.render(image: session.image, visible: session.visibleRect, frameCount: session.frameCount)
        v.updateCursor(session.cursorImage, cursor: session.cursor, generation: session.cursorGeneration)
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
    private var cursorGeneration = -1
    /// Send every shortcut to the remote computer (explicit "keyboard capture").
    var captureAll = false
    var onCaptureChange: (Bool) -> Void = { _ in }
    /// Returns true when it took over the close (e.g. to confirm Disconnect).
    var onCloseRequest: () -> Bool = { false }
    private var resignObserver: NSObjectProtocol?
    /// The remote button the primary mouse button is currently pressing (1, or 4 for ⌃-click).
    private var primaryBit: UInt8 = 0
    /// The window's close button, routed through `onCloseRequest` while the session is shown.
    private weak var closeButton: NSButton?
    private weak var originalCloseTarget: AnyObject?
    private var originalCloseAction: Selector?

    /// Shortcuts that belong to Farsight unless the user captures the keyboard.
    static let appShortcuts: Set<String> = ["q", "w", "`", "h", "m", ",", "n", "k"]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(red: 0x0E / 255, green: 0x10 / 255, blue: 0x20 / 255, alpha: 1).cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
        layer?.minificationFilter = .trilinear
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        // Hand the close button back before leaving the window, but only if it is still ours
        // (another display view may have taken it over in the meantime).
        if let closeButton, closeButton.target === self {
            closeButton.target = originalCloseTarget
            closeButton.action = originalCloseAction
        }
        closeButton = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        // The red close button goes through the same Disconnect confirmation as ⌘W.
        if let button = window?.standardWindowButton(.closeButton), button.target !== self {
            // If another display view still holds the button (SwiftUI can insert the new view
            // before removing the old one), inherit its saved original rather than the view.
            if let other = button.target as? RemoteDisplayNSView {
                originalCloseTarget = other.originalCloseTarget
                originalCloseAction = other.originalCloseAction
                other.closeButton = nil
            } else {
                originalCloseTarget = button.target
                originalCloseAction = button.action
            }
            button.target = self
            button.action = #selector(closeButtonPressed(_:))
            closeButton = button
        }
        window?.acceptsMouseMovedEvents = true
        // Removed (and nil-ed) whenever the view leaves its window, so no deinit cleanup needed.
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        // ⌘Tab and clicking another window never deliver the key-ups: release everything.
        resignObserver = window.map {
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: $0, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseEverything() }
            }
        }
    }


    /// `performClose` (which SwiftUI's `dismiss()` and File ▸ Close use) clicks this button
    /// too, so a close that is already confirmed must go through to the window unchanged.
    @objc private func closeButtonPressed(_ sender: Any?) {
        guard !onCloseRequest() else { return }
        if let action = originalCloseAction {
            NSApp.sendAction(action, to: originalCloseTarget, from: sender)
        } else {
            window?.close()
        }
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

    func updateCursor(_ image: CGImage?, cursor: RemoteCursor?, generation: Int) {
        // Rebuild only when the shape changes, not on every frame.
        guard generation != cursorGeneration, let image, let cursor else { return }
        cursorGeneration = generation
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
        releaseChordArmed = false
        window?.makeFirstResponder(self)
        // Control-click acts as right click, like on a Mac.
        primaryBit = e.modifierFlags.contains(.control) ? 4 : 1
        buttons |= primaryBit
        sendPointer(e)
    }
    override func mouseUp(with e: NSEvent) {
        // Release only what this button pressed, so a held right button stays down.
        buttons &= ~primaryBit
        primaryBit = 0
        sendPointer(e)
    }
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
        releaseChordArmed = false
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

    /// ⌘-combinations never reach keyDown. Unless the keyboard is captured, Farsight keeps its
    /// own window/app shortcuts (⌘W ⌘Q ⌘H ⌘M ⌘, ⌘N ⌘K ⌘` ⌃⌘F and the Session menu) and
    /// forwards everything else. ⌘W asks before closing the session.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return false }
        let mods = e.modifierFlags.intersection([.command, .shift, .control, .option])
        let key = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if !captureAll {
            // Not taken over: leave ⌘W to File ▸ Close rather than sending it to the remote.
            if mods == .command && key == "w" { return onCloseRequest() }
            if mods == .command && Self.appShortcuts.contains(key) { return false }
            if mods == [.command, .control] && key == "f" { return false }
            if mods == [.control, .shift] && Int(key) != nil { return false }
            if mods == [.command, .shift] && ["o", "r"].contains(key) { return false }
        }
        guard let k = keysym(for: e) else { return false }
        releaseChordArmed = false
        // ⌘V pastes on the remote side: send the local clipboard first, so it is what gets
        // pasted even if it was copied before this window was in front.
        if mods == .command && key == "v", let session {
            session.onClipboardCommand?(.willPaste)
            if session.pasteOnRemote() { return true }
        }
        session?.key(k, down: true)
        session?.key(k, down: false)
        return true
    }
    private var releaseChordArmed = false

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
        // ⌃⌥⌘ pressed together and let go, with no other key in between, releases keyboard
        // capture. Acting on release (not press) keeps ⌃⌥⌘-something shortcuts working.
        let held = new.intersection([.command, .control, .option, .shift])
        modifierState = new
        guard captureAll else { releaseChordArmed = false; return }
        if held == [.command, .control, .option] && pressedKeys.isEmpty { releaseChordArmed = true }
        else if !held.isSubset(of: [.command, .control, .option]) { releaseChordArmed = false }
        if held.isEmpty && releaseChordArmed {
            releaseChordArmed = false
            releaseEverything()
            onCaptureChange(false)
        }
    }

    /// Releases held modifiers, keys and buttons, so the remote never gets a stuck key.
    private func releaseEverything() {
        releaseChordArmed = false
        let commandKey = session?.screen.effectiveCommandKey ?? .meta
        var keys = [KeySym.shiftL, KeySym.controlL, KeySym.altL, commandKey.leftKeysym]
        keys += pressedKeys.values
        session?.releaseAll(keys: keys)
        pressedKeys.removeAll()
        modifierState = []
        buttons = 0
    }

    override func resignFirstResponder() -> Bool {
        releaseEverything()
        return super.resignFirstResponder()
    }

    // MARK: File drop (upload over SSH)

    // Drops are always accepted so the session can explain what uploads need, instead of
    // showing a bare "not allowed" cursor.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        session == nil || session?.viewOnly == true ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let session, !session.viewOnly,
              let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty else { return false }
        Task { await session.upload(files: urls) }
        return true
    }
}
#endif
