// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import FarsightCore
import ImageIO
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Farsight's design tokens. Direction "Horizon": far things rising into view.
/// Colours come from the app's asset catalog (AccentColor) with code fallbacks so the package
/// also renders correctly when run unbundled.
enum Space {
    static let xxs: CGFloat = 2, xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12
    static let l: CGFloat = 16, xl: CGFloat = 24, xxl: CGFloat = 32
}

enum Radius {
    static let sm: CGFloat = 6, md: CGFloat = 10, lg: CGFloat = 16
    /// Outer radius for a container that insets a `inner`-radius child by `padding`, so the
    /// corners stay concentric.
    static func concentric(inner: CGFloat, padding: CGFloat) -> CGFloat { inner + padding }
}

enum Motion {
    static let hover = Animation.easeOut(duration: 0.15)
    static let overlay = Animation.spring(response: 0.3, dampingFraction: 0.85)
    /// Content rising into view (connecting → connected).
    static let rise = Animation.spring(response: 0.45, dampingFraction: 0.85)
    /// With Reduce Motion on, movement becomes a short cross-fade.
    static func resolved(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.12) : animation
    }
}

extension View {
    /// `.animation(_:value:)` that honours Reduce Motion.
    func motion<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(MotionModifier(animation: animation, value: value))
    }

    /// A solid surface instead of a material when Reduce Transparency is on.
    func hudBackground<S: InsettableShape>(in shape: S) -> some View {
        modifier(HUDBackground(shape: shape))
    }
}

private struct MotionModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: V
    func body(content: Content) -> some View {
        content.animation(Motion.resolved(animation, reduceMotion: reduceMotion), value: value)
    }
}

private struct HUDBackground<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let shape: S
    func body(content: Content) -> some View {
        content
            .background {
                if reduceTransparency { shape.fill(Color.solidSurface) } else { shape.fill(.regularMaterial) }
            }
            .overlay {
                if contrast == .increased { shape.strokeBorder(Color.primary.opacity(0.6), lineWidth: 1) }
            }
    }
}

/// A gentle opacity pulse for "working" states; still under Reduce Motion.
struct Pulsing: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false
    func body(content: Content) -> some View {
        content
            .opacity(dim && !reduceMotion ? 0.45 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { dim = true }
            }
    }
}

extension Color {
    /// Letterbox / session stage: Deep Field, never pure black.
    static let stage = Color(red: 0x0E / 255, green: 0x10 / 255, blue: 0x20 / 255)
    static let duskIndigo = Color(red: 0x2A / 255, green: 0x2F / 255, blue: 0x6B / 255)
    /// Horizon coral, for accents on dark surfaces (the stage, the touch cursor).
    static let horizon = Color(red: 0xFF / 255, green: 0x8A / 255, blue: 0x5B / 255)
    static let zenith = Color(red: 0x7F / 255, green: 0xD1 / 255, blue: 0xFF / 255)
    /// Favourite star: legible on light and dark cards (systemYellow is ~1.5:1 on white).
    static let favorite = Color.orange
    static let online = Color.green

    /// Warning and error text that stays ≥4.5:1 on light and dark backgrounds
    /// (system orange/red on white are ~2.2:1 and ~3.6:1).
    static let warningText = adaptive(light: (0xA3, 0x47, 0x00), dark: (0xFF, 0xA9, 0x4D))
    static let dangerText = adaptive(light: (0xB4, 0x1C, 0x1C), dark: (0xFF, 0x6B, 0x6B))

    /// An opaque surface for overlays when Reduce Transparency is on.
    static var solidSurface: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #elseif canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color.gray
        #endif
    }

    private static func adaptive(light: (Int, Int, Int), dark: (Int, Int, Int)) -> Color {
        func c(_ t: (Int, Int, Int)) -> (CGFloat, CGFloat, CGFloat) { (CGFloat(t.0) / 255, CGFloat(t.1) / 255, CGFloat(t.2) / 255) }
        let l = c(light), d = c(dark)
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: d.0, green: d.1, blue: d.2, alpha: 1) : NSColor(srgbRed: l.0, green: l.1, blue: l.2, alpha: 1)
        })
        #elseif canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: d.0, green: d.1, blue: d.2, alpha: 1) : UIColor(red: l.0, green: l.1, blue: l.2, alpha: 1)
        })
        #else
        return Color(red: l.0, green: l.1, blue: l.2)
        #endif
    }
}

/// The Farsight horizon mark (from the asset catalog), with a system-symbol fallback.
struct BrandMark: View {
    var size: CGFloat = 56
    var body: some View {
        Group {
            if Self.hasAsset {
                Image("BrandMark").renderingMode(.template).resizable().scaledToFit()
            } else {
                Image(systemName: "sun.horizon").resizable().scaledToFit().fontWeight(.light)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    static let hasAsset: Bool = {
        #if os(macOS)
        return NSImage(named: "BrandMark") != nil
        #elseif canImport(UIKit)
        return UIImage(named: "BrandMark") != nil
        #else
        return false
        #endif
    }()
}

/// The one overlay style for transient session status (observing, transfers, reconnecting).
struct HUDCapsule<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: Space.s) { content }
            .font(.caption.weight(.semibold))
            .padding(.vertical, 6)
            .padding(.horizontal, Space.m)
            .hudBackground(in: Capsule())
            .shadow(color: .black.opacity(0.2), radius: 12, y: 2)
    }
}

/// A key on the touch shortcut bar.
struct Keycap: View {
    let title: String
    let accessibilityName: String
    var isHeld = false
    let action: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.callout.monospaced().weight(.medium))
                .textCase(.uppercase)
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, Space.xs)
                // Deep Field on Horizon coral is ~8:1 (white on coral was 2.3:1).
                .foregroundStyle(isHeld ? Color.stage : Color.primary)
                .background(isHeld ? Color.horizon : Color.secondary.opacity(contrast == .increased ? 0.35 : 0.15),
                            in: RoundedRectangle(cornerRadius: Radius.sm, style: .continuous))
                .overlay {
                    if contrast == .increased {
                        RoundedRectangle(cornerRadius: Radius.sm, style: .continuous).strokeBorder(Color.primary.opacity(0.7))
                    }
                }
                .overlay(alignment: .bottom) {
                    // Non-colour cue for "held" (for colour-blind users and Increase Contrast).
                    if isHeld { Capsule().fill(Color.stage).frame(width: 14, height: 2).padding(.bottom, 6) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isHeld ? "\(accessibilityName), held" : accessibilityName)
        .accessibilityAddTraits(isHeld ? .isSelected : [])
    }
}

/// Platform tile used by cards and rows when there is no thumbnail.
struct PlatformTile: View {
    let platform: RemotePlatform
    var glyphSize: CGFloat = 32
    var body: some View {
        ZStack {
            LinearGradient(colors: [.duskIndigo, .stage], startPoint: .top, endPoint: .bottom)
            Image(systemName: platform.symbolName)
                .font(.system(size: glyphSize, weight: .light))
                .foregroundStyle(.white.opacity(0.85))
        }
    }
}

/// Last-seen screen images for library cards, stored per computer.
///
/// Previews can contain sensitive content, so they are written with complete file
/// protection, kept out of iCloud, removed with the computer, and can be turned off.
@MainActor @Observable
final class ThumbnailStore {
    static let shared = ThumbnailStore()
    private(set) var revision = 0
    private var cache: [UUID: CGImage] = [:]

    private var directory: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)) ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("FarsightVNC/Previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir
    }

    func image(for id: UUID) -> CGImage? {
        if let c = cache[id] { return c }
        let url = directory.appendingPathComponent("\(id.uuidString).png")
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        cache[id] = img
        return img
    }

    func store(_ image: CGImage, for id: UUID) {
        guard UserDefaults.standard.object(forKey: SettingsKey.showPreviews) as? Bool ?? true else { return }
        let scale = min(1, 480 / CGFloat(max(image.width, 1)))
        let w = max(1, Int(CGFloat(image.width) * scale)), h = max(1, Int(CGFloat(image.height) * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let small = ctx.makeImage() else { return }
        cache[id] = small
        revision += 1
        let url = directory.appendingPathComponent("\(id.uuidString).png")
        // Encode in memory, then create the file 0600 (and fully protected on iOS) in one step,
        // so the preview is never readable by others, even briefly.
        let encoded = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(encoded as CFMutableData, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, small, nil)
        guard CGImageDestinationFinalize(dest) else { return }
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #if !os(macOS)
        attributes[.protectionKey] = FileProtectionType.complete
        #endif
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: encoded as Data, attributes: attributes) else { return }
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var u = url; try? u.setResourceValues(values)
    }

    func remove(_ id: UUID) {
        cache[id] = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id.uuidString).png"))
        revision += 1
    }

    func removeAll() {
        cache.removeAll()
        try? FileManager.default.removeItem(at: directory)
        revision += 1
    }
}

extension SettingsKey {
    public static let showPreviews = "showScreenPreviews"
}
