// SPDX-License-Identifier: GPL-3.0-or-later
#if os(iOS) || os(visionOS)
import UIKit
import SwiftUI
import FarsightCore
import FarsightRFB

struct RemoteDisplay: UIViewRepresentable {
    let session: RemoteSession
    /// On touch devices: whether the on-screen keyboard is shown. A hardware keyboard always
    /// works; the software keyboard only appears when the user asks for it.
    @Binding var captureKeyboard: Bool
    var onCloseRequest: () -> Bool = { false }
    @AppStorage(SettingsKey.trackpadSpeed) private var trackpadSpeed = 1.6

    func makeUIView(context: Context) -> TouchDisplayView {
        let v = TouchDisplayView()
        v.session = session
        return v
    }

    func updateUIView(_ v: TouchDisplayView, context: Context) {
        v.session = session
        v.trackpadSpeed = trackpadSpeed
        v.cursorMode = session.cursorMode
        v.showsSoftwareKeyboard = captureKeyboard
        v.render(image: session.image, visible: session.visibleRect, frameCount: session.frameCount)
    }
}

/// Touch-driven remote display: Touch / Trackpad cursor modes, multi-finger taps and drags,
/// two-finger scroll, pinch to zoom, three-finger swipes, edge swipes, hardware keyboard and pointer.
final class TouchDisplayView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    weak var session: RemoteSession? {
        didSet { if oldValue !== session { resetInterpreter() } }
    }
    var trackpadSpeed: Double = 1.6 { didSet { interpreter.trackpadSpeed = trackpadSpeed } }
    var cursorMode: CursorMode = .touch {
        didSet { if oldValue != cursorMode { interpreter.mode = cursorMode; updateCursorLayer() } }
    }
    /// The view stays first responder (for hardware keyboards); an empty input view keeps the
    /// software keyboard away until the user taps the keyboard button.
    var showsSoftwareKeyboard = false {
        didSet {
            guard oldValue != showsSoftwareKeyboard else { return }
            if !isFirstResponder { becomeFirstResponder() }
            reloadInputViews()
        }
    }
    private let noKeyboard = UIView(frame: .zero)
    override var inputView: UIView? { showsSoftwareKeyboard ? nil : noKeyboard }

    private let imageLayer = CALayer()
    private let cursorLayer = CALayer()
    private var imageSize = CGSize.zero
    private var visible = RFBRect(x: 0, y: 0, width: 0, height: 0)
    private var lastFrame = -1
    private var interpreter = GestureInterpreter(mode: .touch, platform: .mac, bounds: RFBRect(x: 0, y: 0, width: 1, height: 1))
    private var zoom: CGFloat = 1
    private var pan = CGPoint.zero
    private var lastPanPoint = CGPoint.zero
    private var hoverButtons: UInt8 = 0
    private let hotspotLayer = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0x0E / 255, green: 0x10 / 255, blue: 0x20 / 255, alpha: 1)
        layer.addSublayer(imageLayer)
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        // Trackpad-mode cursor: a 20 pt ring that reads on light and dark content, with a
        // dot marking the exact hotspot.
        let horizon = UIColor(red: 1, green: 0x8A / 255, blue: 0x5B / 255, alpha: 1)
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
        cursorLayer.cornerRadius = 10
        cursorLayer.borderColor = UIColor.white.cgColor
        cursorLayer.borderWidth = 2
        cursorLayer.backgroundColor = horizon.withAlphaComponent(0.35).cgColor
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOpacity = 0.6
        cursorLayer.shadowRadius = 1.5
        cursorLayer.shadowOffset = .zero
        hotspotLayer.bounds = CGRect(x: 0, y: 0, width: 4, height: 4)
        hotspotLayer.cornerRadius = 2
        hotspotLayer.backgroundColor = horizon.cgColor
        hotspotLayer.position = CGPoint(x: 10, y: 10)
        cursorLayer.addSublayer(hotspotLayer)
        layer.addSublayer(cursorLayer)
        isAccessibilityElement = true
        accessibilityTraits = .allowsDirectInteraction
        isMultipleTouchEnabled = true
        installGestures()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() } else { releaseEverything() }
    }

    private func resetInterpreter() {
        guard let session else { return }
        interpreter = GestureInterpreter(mode: session.cursorMode, platform: session.screen.platform,
                                         bounds: RFBRect(x: 0, y: 0, width: max(1, visible.width), height: max(1, visible.height)))
        interpreter.trackpadSpeed = trackpadSpeed
    }

    func render(image: CGImage?, visible: RFBRect, frameCount: Int) {
        guard let image, frameCount != lastFrame || visible != self.visible else { return }
        lastFrame = frameCount
        if visible != self.visible {
            self.visible = visible
            interpreter.bounds = RFBRect(x: 0, y: 0, width: max(1, visible.width), height: max(1, visible.height))
        }
        let shown = visible.x == 0 && visible.y == 0 && visible.width == image.width && visible.height == image.height
            ? image : image.cropping(to: CGRect(x: visible.x, y: visible.y, width: visible.width, height: visible.height)) ?? image
        imageSize = CGSize(width: shown.width, height: shown.height)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        imageLayer.contents = shown
        layoutImage()
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutImage()
    }

    private var fitScale: CGFloat {
        guard imageSize.width > 0 else { return 1 }
        return min(bounds.width / imageSize.width, bounds.height / imageSize.height)
    }

    private func layoutImage() {
        let s = fitScale * zoom
        let size = CGSize(width: imageSize.width * s, height: imageSize.height * s)
        var origin = CGPoint(x: (bounds.width - size.width) / 2 + pan.x, y: (bounds.height - size.height) / 2 + pan.y)
        if size.width > bounds.width { origin.x = min(0, max(bounds.width - size.width, origin.x)) }
        if size.height > bounds.height { origin.y = min(0, max(bounds.height - size.height, origin.y)) }
        imageLayer.frame = CGRect(origin: origin, size: size)
        updateCursorLayer()
    }

    /// When zoomed in, scroll the view so the remote cursor stays on screen.
    private func followCursor() {
        guard zoom > 1, imageSize.width > 0 else { return }
        let f = imageLayer.frame
        let c = interpreter.cursor
        let p = CGPoint(x: f.minX + CGFloat(c.x) / imageSize.width * f.width, y: f.minY + CGFloat(c.y) / imageSize.height * f.height)
        let inset: CGFloat = 60
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < inset { dx = inset - p.x } else if p.x > bounds.width - inset { dx = bounds.width - inset - p.x }
        if p.y < inset { dy = inset - p.y } else if p.y > bounds.height - inset { dy = bounds.height - inset - p.y }
        guard dx != 0 || dy != 0 else { return }
        pan.x += dx; pan.y += dy
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layoutImage()
        CATransaction.commit()
    }

    private func remote(_ p: CGPoint) -> (x: Double, y: Double) {
        let f = imageLayer.frame
        guard f.width > 0, f.height > 0 else { return (0, 0) }
        return (Double((p.x - f.minX) / f.width * imageSize.width), Double((p.y - f.minY) / f.height * imageSize.height))
    }

    private func updateCursorLayer() {
        let f = imageLayer.frame
        guard imageSize.width > 0 else { return }
        let c = interpreter.cursor
        CATransaction.begin(); CATransaction.setDisableActions(true)
        cursorLayer.position = CGPoint(x: f.minX + CGFloat(c.x) / imageSize.width * f.width,
                                       y: f.minY + CGFloat(c.y) / imageSize.height * f.height)
        cursorLayer.isHidden = interpreter.mode == .touch
        CATransaction.commit()
    }

    private func perform(_ actions: [PointerAction]) {
        guard let session else { return }
        for a in actions {
            switch a {
            case .move:
                let c = interpreter.cursor
                session.pointer(x: c.x, y: c.y, buttons: hoverButtons)
            case .buttons(let b):
                hoverButtons = b
                let c = interpreter.cursor
                session.pointer(x: c.x, y: c.y, buttons: b)
            case .scroll(let d, let steps):
                let c = interpreter.cursor
                session.scroll(d, x: c.x, y: c.y, steps: steps)
            case .shortcut(let s):
                session.send(s)
            }
        }
        followCursor()
        updateCursorLayer()
    }

    // MARK: Gestures

    private func installGestures() {
        for fingers in 1...3 {
            let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
            double.numberOfTouchesRequired = fingers
            double.numberOfTapsRequired = 2
            let single = UITapGestureRecognizer(target: self, action: #selector(tap(_:)))
            single.numberOfTouchesRequired = fingers
            // One-finger taps click immediately (two quick taps reach the server as a double
            // click); multi-finger taps wait so a double tap can mean something else.
            if fingers > 1 { single.require(toFail: double) }
            if fingers == 2 { double.addTarget(self, action: #selector(toggleZoom(_:))) }
            addGestureRecognizer(double)
            addGestureRecognizer(single)

            let press = UILongPressGestureRecognizer(target: self, action: #selector(longPress(_:)))
            press.numberOfTouchesRequired = fingers
            press.minimumPressDuration = 0.35
            press.delegate = self
            addGestureRecognizer(press)
        }

        let onePan = UIPanGestureRecognizer(target: self, action: #selector(onePan(_:)))
        onePan.minimumNumberOfTouches = 1; onePan.maximumNumberOfTouches = 1
        #if os(iOS)
        onePan.allowedScrollTypesMask = []
        #endif
        addGestureRecognizer(onePan)

        let twoPan = UIPanGestureRecognizer(target: self, action: #selector(twoPan(_:)))
        twoPan.minimumNumberOfTouches = 2; twoPan.maximumNumberOfTouches = 2
        #if os(iOS)
        twoPan.allowedScrollTypesMask = .all  // trackpad / mouse wheel scrolling
        #endif
        twoPan.delegate = self
        addGestureRecognizer(twoPan)

        for dir in [UISwipeGestureRecognizer.Direction.up, .down, .left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(threeSwipe(_:)))
            swipe.numberOfTouchesRequired = 3
            swipe.direction = dir
            addGestureRecognizer(swipe)
        }

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        #if os(iOS)
        for edge in [UIRectEdge.top, .bottom, .left, .right] {
            let e = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(edgePan(_:)))
            e.edges = edge
            addGestureRecognizer(e)
        }
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hover(_:)))
        addGestureRecognizer(hover)
        #endif
    }

    /// Two fingers either pinch or scroll, never both: whichever starts first owns the gesture.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    @objc private func tap(_ g: UITapGestureRecognizer) {
        perform(interpreter.tap(fingers: g.numberOfTouches, at: remote(g.location(in: self))))
    }

    /// One-finger double taps are already delivered as two clicks by `tap`.
    @objc private func doubleTap(_ g: UITapGestureRecognizer) {}

    @objc private func toggleZoom(_ g: UITapGestureRecognizer) {
        zoom = zoom > 1 ? 1 : 2
        pan = .zero
        UIView.animate(withDuration: 0.2) { self.layoutImage() }
    }

    @objc private func longPress(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            lastPanPoint = p
            perform(interpreter.beginDrag(fingers: g.numberOfTouchesRequired, at: remote(p)))
        case .changed:
            let d = (Double(p.x - lastPanPoint.x), Double(p.y - lastPanPoint.y))
            lastPanPoint = p
            perform(interpreter.drag(at: remote(p), delta: d, scale: Double(fitScale * zoom)))
        default:
            perform(interpreter.endDrag())
        }
    }

    @objc private func onePan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        perform(interpreter.pan(at: remote(g.location(in: self)), delta: (Double(t.x), Double(t.y)), scale: Double(fitScale * zoom)))
    }

    @objc private func twoPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        perform(interpreter.scroll(delta: (Double(t.x), Double(t.y))))
    }

    /// Zooms around the pinch centroid, so the point under the fingers stays put.
    @objc private func pinch(_ g: UIPinchGestureRecognizer) {
        let c = g.location(in: self)
        let before = imageLayer.frame
        zoom = min(max(zoom * g.scale, 1), 5)
        g.scale = 1
        if zoom == 1 {
            pan = .zero
        } else if before.width > 0, before.height > 0 {
            let u = (c.x - before.minX) / before.width, v = (c.y - before.minY) / before.height
            let s = fitScale * zoom
            let size = CGSize(width: imageSize.width * s, height: imageSize.height * s)
            pan = CGPoint(x: c.x - u * size.width - (bounds.width - size.width) / 2,
                          y: c.y - v * size.height - (bounds.height - size.height) / 2)
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layoutImage()
        CATransaction.commit()
    }

    @objc private func threeSwipe(_ g: UISwipeGestureRecognizer) {
        let d: GestureInterpreter.SwipeDirection
        switch g.direction {
        case .up: d = .up
        case .down: d = .down
        case .left: d = .left
        default: d = .right
        }
        perform(interpreter.threeFingerSwipe(d))
    }

    #if os(iOS)
    @objc private func edgePan(_ g: UIScreenEdgePanGestureRecognizer) {
        guard g.state == .began else { return }
        let p = g.location(in: self)
        let corner: CGFloat = 60
        let nearLeft = p.x < corner, nearRight = p.x > bounds.width - corner
        let nearTop = p.y < corner, nearBottom = p.y > bounds.height - corner
        switch (nearTop, nearBottom, nearLeft, nearRight) {
        case (true, _, true, _): perform(interpreter.hotCorner(.topLeft))
        case (true, _, _, true): perform(interpreter.hotCorner(.topRight))
        case (_, true, true, _): perform(interpreter.hotCorner(.bottomLeft))
        case (_, true, _, true): perform(interpreter.hotCorner(.bottomRight))
        default:
            switch g.edges {
            case .top: perform(interpreter.edgeSwipe(.top))
            case .bottom: perform(interpreter.edgeSwipe(.bottom))
            case .left: perform(interpreter.edgeSwipe(.left))
            default: perform(interpreter.edgeSwipe(.right))
            }
        }
    }

    /// Mouse / trackpad / Apple Pencil hover moves the remote cursor directly.
    @objc private func hover(_ g: UIHoverGestureRecognizer) {
        guard g.state == .changed || g.state == .began, let session else { return }
        let r = remote(g.location(in: self))
        session.pointer(x: Int(r.x), y: Int(r.y), buttons: hoverButtons)
    }
    #endif

    // MARK: Software keyboard

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }

    func insertText(_ text: String) {
        guard let session else { return }
        for scalar in text.unicodeScalars {
            let k = KeySym.forScalar(scalar)
            session.key(k, down: true)
            session.key(k, down: false)
        }
    }

    func deleteBackward() {
        session?.key(KeySym.backSpace, down: true)
        session?.key(KeySym.backSpace, down: false)
    }

    // MARK: Hardware keyboard

    private var pressed: [UIKeyboardHIDUsage: UInt32] = [:]

    private func keysym(for key: UIKey) -> UInt32? {
        let cmd = session?.screen.effectiveCommandKey ?? .meta
        switch key.keyCode {
        case .keyboardReturnOrEnter: return KeySym.returnKey
        case .keyboardTab: return KeySym.tab
        case .keyboardDeleteOrBackspace: return KeySym.backSpace
        case .keyboardDeleteForward: return KeySym.delete
        case .keyboardEscape: return KeySym.escape
        case .keyboardLeftArrow: return KeySym.left
        case .keyboardRightArrow: return KeySym.right
        case .keyboardUpArrow: return KeySym.up
        case .keyboardDownArrow: return KeySym.down
        case .keyboardHome: return KeySym.home
        case .keyboardEnd: return KeySym.end
        case .keyboardPageUp: return KeySym.pageUp
        case .keyboardPageDown: return KeySym.pageDown
        case .keyboardLeftShift: return KeySym.shiftL
        case .keyboardRightShift: return KeySym.shiftR
        case .keyboardLeftControl: return KeySym.controlL
        case .keyboardRightControl: return KeySym.controlR
        case .keyboardLeftAlt: return KeySym.altL
        case .keyboardRightAlt: return KeySym.altR
        case .keyboardLeftGUI: return cmd.leftKeysym
        case .keyboardRightGUI: return cmd.rightKeysym
        case .keyboardCapsLock: return KeySym.capsLock
        case .keyboardSpacebar: return KeySym.space
        default:
            let raw = key.keyCode.rawValue
            if raw >= UIKeyboardHIDUsage.keyboardF1.rawValue && raw <= UIKeyboardHIDUsage.keyboardF12.rawValue {
                return KeySym.function(raw - UIKeyboardHIDUsage.keyboardF1.rawValue + 1)
            }
            return key.charactersIgnoringModifiers.unicodeScalars.first.map(KeySym.forScalar)
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for p in presses {
            guard let key = p.key, let k = keysym(for: key) else { continue }
            pressed[key.keyCode] = k
            session?.key(k, down: true)
            handled = true
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for p in presses {
            guard let key = p.key, let k = pressed.removeValue(forKey: key.keyCode) else { continue }
            session?.key(k, down: false)
            handled = true
        }
        if !handled { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseEverything()
        super.pressesCancelled(presses, with: event)
    }

    /// App switch, window loss or cancelled presses: never leave a key or button stuck down.
    private func releaseEverything() {
        let cmd = session?.screen.effectiveCommandKey ?? .meta
        session?.releaseAll(keys: Array(pressed.values) + [KeySym.shiftL, KeySym.controlL, KeySym.altL, cmd.leftKeysym])
        pressed.removeAll()
        hoverButtons = 0
    }

    override func resignFirstResponder() -> Bool {
        releaseEverything()
        return super.resignFirstResponder()
    }
}

/// Frequently used keys and remote shortcuts above the software keyboard.
struct ShortcutBar: View {
    let session: RemoteSession
    @Binding var keyboardShown: Bool
    @State private var held: Set<UInt32> = []

    private var isMac: Bool { session.screen.platform == .mac }

    var body: some View {
        HStack(spacing: Space.s) {
            Keycap(title: "", accessibilityName: keyboardShown ? "Hide keyboard" : "Show keyboard", isHeld: keyboardShown) {
                keyboardShown.toggle()
            }
            .overlay { Image(systemName: keyboardShown ? "keyboard.chevron.compact.down" : "keyboard").allowsHitTesting(false) }
            Divider().frame(height: 22)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Space.s) {
                    modifier("⇧", "Shift", KeySym.shiftL)
                    modifier("⌃", "Control", KeySym.controlL)
                    modifier(isMac ? "⌥" : "Alt", isMac ? "Option" : "Alt", KeySym.altL)
                    modifier(isMac ? "⌘" : "Win", isMac ? "Command" : "Windows", session.commandKey.leftKeysym)
                    Divider().frame(height: 22)
                    key("esc", "Escape", KeySym.escape)
                    key("⇥", "Tab", KeySym.tab)
                    key("←", "Left arrow", KeySym.left); key("↑", "Up arrow", KeySym.up)
                    key("↓", "Down arrow", KeySym.down); key("→", "Right arrow", KeySym.right)
                    ForEach(1...12, id: \.self) { n in key("F\(n)", "F\(n)", KeySym.function(n)) }
                    Divider().frame(height: 22)
                    ForEach(RemoteShortcut.defaults(for: session.screen.platform)) { s in
                        Button(s.title) { session.send(s); releaseHeld() }.buttonStyle(.bordered)
                    }
                }
                .padding(.trailing, Space.l)
            }
        }
        .padding(.leading, Space.l).padding(.vertical, 6)
        .background(.bar)
    }

    private func modifier(_ title: String, _ name: String, _ sym: UInt32) -> some View {
        Keycap(title: title, accessibilityName: name, isHeld: held.contains(sym)) {
            if held.contains(sym) { held.remove(sym); session.key(sym, down: false) }
            else { held.insert(sym); session.key(sym, down: true) }
        }
    }

    private func key(_ title: String, _ name: String, _ sym: UInt32) -> some View {
        Keycap(title: title, accessibilityName: name) {
            session.key(sym, down: true)
            session.key(sym, down: false)
            releaseHeld()
        }
    }

    private func releaseHeld() {
        for m in held { session.key(m, down: false) }
        held.removeAll()
    }
}
#endif
