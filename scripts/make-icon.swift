#!/usr/bin/env swift
// Draws the Farsight "Horizon" app icon with CoreGraphics and writes it with ImageIO.
//
// Usage:
//   swift scripts/make-icon.swift <output-dir>            # renders only
//   swift scripts/make-icon.swift <output-dir> --install  # renders, then lays out the
//                                                         # asset catalog, AppIcon.icns and
//                                                         # docs/images (run from repo root)
//
// Renders written to <output-dir>:
//   icon-1024.png                 full-bleed master (opaque, no alpha)
//   icon-fullbleed-<N>.png        full-bleed square variants
//   icon-macos-<N>.png            pre-masked macOS rendering (824/1024 body, shadow, transparent)
//   mark-<N>.png                  white-on-transparent arc + screen glyph (512 master)
//
// No third-party dependencies: CoreGraphics, ImageIO and Foundation only.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Palette

struct RGB {
    let r: CGFloat, g: CGFloat, b: CGFloat
    init(_ hex: UInt32) {
        r = CGFloat((hex >> 16) & 0xFF) / 255
        g = CGFloat((hex >> 8) & 0xFF) / 255
        b = CGFloat(hex & 0xFF) / 255
    }
    func cg(_ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

let duskIndigo = RGB(0x2A2F6B)
let deepField = RGB(0x0E1020)
let coral = RGB(0xFF8A5B)
let coralCrest = RGB(0xFFD9C7)
let mist = RGB(0xEDEBF5)
let zenith = RGB(0x7FD1FF)
let planetTop = RGB(0x0B0C1A)
let planetBottom = RGB(0x06070F)
let glassBase = RGB(0x1B2052)

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func gradient(_ stops: [(CGColor, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: srgb,
               colors: stops.map { $0.0 } as CFArray,
               locations: stops.map { $0.1 })!
}

// MARK: - Geometry (design space is 1024 x 1024, y grows downward)

let unit: CGFloat = 1024

// Horizon: a large circle whose crest sits in the lower third of the canvas.
let crestY: CGFloat = 690
let arcHalfChord: CGFloat = 448
let arcSagitta: CGFloat = 118
let planetRadius = (arcHalfChord * arcHalfChord + arcSagitta * arcSagitta) / (2 * arcSagitta)
let planetCenter = CGPoint(x: unit / 2, y: crestY + planetRadius)

// Screen: centered, half-risen above the horizon.
let screenRect = CGRect(x: 222, y: 352, width: 580, height: 420)
let screenCorner: CGFloat = 70

/// Units of design space per output pixel, so hairlines can be kept legible at tiny sizes.
struct Detail {
    let unitsPerPixel: CGFloat
    var tiny: Bool { unitsPerPixel >= 16 }      // <= 64 px of artwork
    var micro: Bool { unitsPerPixel >= 32 }     // <= 32 px of artwork
    /// The 16 px Mac icon (~13 px of artwork): thin strokes, no glow, more glass showing.
    var nano: Bool { unitsPerPixel >= 48 }
}

func planetPath(expandedBy e: CGFloat = 0) -> CGPath {
    CGPath(ellipseIn: CGRect(x: planetCenter.x - planetRadius - e,
                             y: planetCenter.y - planetRadius - e,
                             width: 2 * (planetRadius + e),
                             height: 2 * (planetRadius + e)),
           transform: nil)
}

/// The visible horizon rim, as an open arc spanning most of the width.
func rimPath(margin: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let half = asin(min(1, (unit / 2 - margin) / planetRadius))
    // Angles measured in y-down space: crest is straight "up" (-pi/2).
    p.addArc(center: planetCenter, radius: planetRadius,
             startAngle: -.pi / 2 - half, endAngle: -.pi / 2 + half, clockwise: false)
    return p
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// MARK: - Layers

func drawBackground(_ c: CGContext, _ d: Detail) {
    c.drawLinearGradient(gradient([(duskIndigo.cg(), 0), (deepField.cg(), 1)]),
                         start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: unit), options: [])
    guard !d.tiny else { return }
    // Sparse, deterministic star field (LCG with a fixed seed).
    var seed: UInt32 = 0x46_41_52_53 // "FARS"
    func next() -> CGFloat {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return CGFloat(seed >> 8) / CGFloat(1 << 24)
    }
    var placed = 0
    while placed < 16 {
        let x = 40 + next() * (unit - 80)
        let y = 40 + next() * 560
        let r = 2.2 + next() * 2.6
        let a = 0.22 + next() * 0.38
        // Keep stars off the screen so the frame reads cleanly.
        if screenRect.insetBy(dx: -28, dy: -28).contains(CGPoint(x: x, y: y)) { continue }
        c.setFillColor(mist.cg(a))
        c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        placed += 1
    }
}

func drawAtmosphere(_ c: CGContext) {
    // Dawn glow rising off the horizon crest.
    c.saveGState()
    c.translateBy(x: unit / 2, y: crestY)
    c.scaleBy(x: 1.55, y: 1)
    c.drawRadialGradient(gradient([(coral.cg(0.42), 0), (coral.cg(0.12), 0.45), (coral.cg(0), 1)]),
                         startCenter: .zero, startRadius: 0,
                         endCenter: .zero, endRadius: 360, options: [])
    c.restoreGState()
}

func drawScreen(_ c: CGContext, _ d: Detail) {
    let frame = d.nano ? 1.0 * d.unitsPerPixel : max(36, 1.5 * d.unitsPerPixel)
    let outer = roundedRect(screenRect, screenCorner)
    let innerRect = screenRect.insetBy(dx: frame, dy: frame)
    let inner = roundedRect(innerRect, max(8, screenCorner - frame))

    // Soft halo behind the screen so it separates from the sky.
    c.saveGState()
    c.setShadow(offset: .zero, blur: 60, color: zenith.cg(0.28))
    c.addPath(outer); c.setFillColor(mist.cg()); c.fillPath()
    c.restoreGState()

    // Mist frame with a faint vertical sheen.
    c.saveGState()
    c.addPath(outer); c.clip()
    c.drawLinearGradient(gradient([(RGB(0xFAF9FD).cg(), 0), (mist.cg(), 0.5), (RGB(0xD9D6E8).cg(), 1)]),
                         start: CGPoint(x: 0, y: screenRect.minY), end: CGPoint(x: 0, y: screenRect.maxY),
                         options: [])
    c.restoreGState()

    // Glass: deep base, Zenith tint, a warm dawn reflection low on the glass.
    c.saveGState()
    c.addPath(inner); c.clip()
    c.setFillColor(glassBase.cg()); c.fill(innerRect)
    c.drawLinearGradient(gradient([(zenith.cg(0.55), 0), (zenith.cg(0.22), 0.6), (zenith.cg(0.10), 1)]),
                         start: CGPoint(x: 0, y: innerRect.minY), end: CGPoint(x: 0, y: innerRect.maxY),
                         options: [])
    c.drawLinearGradient(gradient([(coral.cg(0), 0.45), (coral.cg(0.38), 1)]),
                         start: CGPoint(x: 0, y: innerRect.minY), end: CGPoint(x: 0, y: crestY),
                         options: [.drawsAfterEndLocation])
    if !d.micro {
        // Diagonal glass highlight.
        let band = CGMutablePath()
        band.move(to: CGPoint(x: innerRect.minX + innerRect.width * 0.18, y: innerRect.minY))
        band.addLine(to: CGPoint(x: innerRect.minX + innerRect.width * 0.46, y: innerRect.minY))
        band.addLine(to: CGPoint(x: innerRect.minX + innerRect.width * 0.12, y: innerRect.maxY))
        band.addLine(to: CGPoint(x: innerRect.minX - innerRect.width * 0.16, y: innerRect.maxY))
        band.closeSubpath()
        c.addPath(band); c.setFillColor(CGColor(gray: 1, alpha: 0.10)); c.fillPath()
    }
    c.restoreGState()
}

func drawPlanet(_ c: CGContext) {
    c.saveGState()
    c.addPath(planetPath()); c.clip()
    c.drawLinearGradient(gradient([(planetTop.cg(), 0), (planetBottom.cg(), 1)]),
                         start: CGPoint(x: 0, y: crestY), end: CGPoint(x: 0, y: unit), options: [])
    // Faint coral light scattered just inside the rim.
    c.drawLinearGradient(gradient([(coral.cg(0.16), 0), (coral.cg(0), 1)]),
                         start: CGPoint(x: 0, y: crestY), end: CGPoint(x: 0, y: crestY + 90), options: [])
    c.restoreGState()
}

/// Strokes the horizon rim with a gradient that fades at the ends and peaks at the crest.
func drawRim(_ c: CGContext, _ d: Detail, baseWidth: CGFloat = 14,
             color: (CGFloat, CGFloat) -> CGColor, glow: Bool) {
    let width = d.nano ? 1.0 * d.unitsPerPixel : max(baseWidth, 1.25 * d.unitsPerPixel)
    let margin: CGFloat = d.tiny ? 40 : 56
    let stroked = rimPath(margin: margin).copy(strokingWithWidth: width, lineCap: .round,
                                               lineJoin: .round, miterLimit: 1)
    // tuple: (position 0...1 across width, intensity 0...1)
    let stops: [(CGFloat, CGFloat)] = [(0, 0), (0.12, 0.55), (0.34, 0.9), (0.5, 1), (0.66, 0.9), (0.88, 0.55), (1, 0)]
    let g = gradient(stops.map { (color($0.1, $0.0), $0.0) })
    if glow && !d.nano {
        c.saveGState()
        c.setShadow(offset: .zero, blur: max(28, 2 * d.unitsPerPixel), color: coral.cg(0.9))
        c.beginTransparencyLayer(auxiliaryInfo: nil)
        c.addPath(stroked); c.clip()
        c.drawLinearGradient(g, start: CGPoint(x: margin, y: 0), end: CGPoint(x: unit - margin, y: 0), options: [])
        c.endTransparencyLayer()
        c.restoreGState()
    } else {
        c.saveGState()
        c.addPath(stroked); c.clip()
        c.drawLinearGradient(g, start: CGPoint(x: margin, y: 0), end: CGPoint(x: unit - margin, y: 0), options: [])
        c.restoreGState()
    }
}

func rimColor(intensity t: CGFloat, position _: CGFloat) -> CGColor {
    // Coral toward the ends, a hot near-white crest.
    let k = max(0, (t - 0.7) / 0.3)
    return CGColor(srgbRed: coral.r + (coralCrest.r - coral.r) * k,
                   green: coral.g + (coralCrest.g - coral.g) * k,
                   blue: coral.b + (coralCrest.b - coral.b) * k,
                   alpha: t)
}

/// The full-bleed artwork in 1024 design space.
func drawArtwork(_ c: CGContext, _ d: Detail) {
    drawBackground(c, d)
    drawAtmosphere(c)
    // At 16 px, lift the screen so more glass shows above the planet.
    c.saveGState()
    if d.nano { c.translateBy(x: 0, y: -40) }
    drawScreen(c, d)
    c.restoreGState()
    drawPlanet(c)
    drawRim(c, d, color: rimColor, glow: true)
}

/// The glyph: arc plus screen, white on transparent, fitted into the square canvas.
func drawMark(_ c: CGContext, _ d: Detail) {
    let white = CGColor(gray: 1, alpha: 1)
    let frame: CGFloat = 38
    let outer = roundedRect(screenRect, screenCorner)
    let inner = roundedRect(screenRect.insetBy(dx: frame, dy: frame), screenCorner - frame)

    c.beginTransparencyLayer(auxiliaryInfo: nil)
    c.addPath(outer); c.addPath(inner); c.setFillColor(white); c.fillPath(using: .evenOdd)
    // Knock the screen out below the horizon, leaving a clean gap above the rim.
    c.setBlendMode(.clear)
    c.addPath(planetPath(expandedBy: 34)); c.fillPath()
    c.setBlendMode(.normal)
    drawRim(c, d, baseWidth: 38,
            color: { t, _ in CGColor(gray: 1, alpha: min(1, t * 1.4)) }, glow: false)
    c.endTransparencyLayer()
}

// MARK: - macOS mask (continuous-corner approximation)

/// Rounded rect with Apple-style continuous ("squircle") corners. Uses the widely
/// published cubic approximation in which each corner blends over ~1.53 r of edge.
func continuousRectPath(in rect: CGRect, radius r: CGFloat) -> CGPath {
    // One corner, expressed for the top-right in a local frame where (0,0) is the
    // corner point, u runs back along the top edge (left) and v down the right edge.
    let k: [(CGFloat, CGFloat)] = [
        (1.52866471, 0),                                  // start on top edge
        (1.08849323, 0), (0.86840689, 0), (0.63149399, 0.07491100),
        (0.37282392, 0.16905370), (0.16905370, 0.37282392), (0.07491100, 0.63149399),
        (0, 0.86840689), (0, 1.08849323), (0, 1.52866471), // end on right edge
    ]
    // Corner origins and axis directions, clockwise in y-down space.
    let corners: [(CGPoint, CGVector, CGVector)] = [
        (CGPoint(x: rect.maxX, y: rect.minY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: 1)),
        (CGPoint(x: rect.maxX, y: rect.maxY), CGVector(dx: 0, dy: -1), CGVector(dx: -1, dy: 0)),
        (CGPoint(x: rect.minX, y: rect.maxY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1)),
        (CGPoint(x: rect.minX, y: rect.minY), CGVector(dx: 0, dy: 1), CGVector(dx: 1, dy: 0)),
    ]
    let p = CGMutablePath()
    for (i, (o, u, v)) in corners.enumerated() {
        func pt(_ q: (CGFloat, CGFloat)) -> CGPoint {
            CGPoint(x: o.x + (u.dx * q.0 + v.dx * q.1) * r, y: o.y + (u.dy * q.0 + v.dy * q.1) * r)
        }
        i == 0 ? p.move(to: pt(k[0])) : p.addLine(to: pt(k[0]))
        p.addCurve(to: pt(k[3]), control1: pt(k[1]), control2: pt(k[2]))
        p.addCurve(to: pt(k[6]), control1: pt(k[4]), control2: pt(k[5]))
        p.addCurve(to: pt(k[9]), control1: pt(k[7]), control2: pt(k[8]))
    }
    p.closeSubpath()
    return p
}

// MARK: - Rendering

enum Variant {
    case fullBleed, macOS, mark
    /// iOS 18+ dark appearance: the artwork without its sky, on transparency (the system
    /// supplies the dark backdrop), so the coral rim and screen stay crisp on dark Home Screens.
    case darkFullBleed
    /// iOS 18+ tinted appearance: the white glyph on black; the system maps luminance to tint.
    case tinted
}

func render(_ variant: Variant, size px: Int) -> CGImage {
    let opaque = variant == .fullBleed || variant == .tinted
    let info: UInt32 = opaque ? CGImageAlphaInfo.noneSkipLast.rawValue
                              : CGImageAlphaInfo.premultipliedLast.rawValue
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                      space: srgb, bitmapInfo: info)!
    c.interpolationQuality = .high
    c.setShouldAntialias(true)
    let s = CGFloat(px) / unit
    // Flip to a y-down design space.
    c.translateBy(x: 0, y: CGFloat(px))
    c.scaleBy(x: 1, y: -1)
    c.scaleBy(x: s, y: s)

    switch variant {
    case .fullBleed:
        drawArtwork(c, Detail(unitsPerPixel: 1 / s))

    case .darkFullBleed:
        let d = Detail(unitsPerPixel: 1 / s)
        drawAtmosphere(c)
        drawScreen(c, d)
        // Calm the mist bezel so it isn't the brightest thing on a dark Home Screen.
        c.saveGState()
        c.addPath(roundedRect(screenRect, screenCorner)); c.setFillColor(CGColor(gray: 0, alpha: 0.15)); c.fillPath()
        c.restoreGState()
        drawPlanet(c)
        // Let the planet melt into the system's dark backdrop instead of a navy dome.
        c.saveGState()
        c.setBlendMode(.destinationOut)
        c.drawLinearGradient(gradient([(CGColor(gray: 0, alpha: 0), 0), (CGColor(gray: 0, alpha: 1), 1)]),
                             start: CGPoint(x: 0, y: crestY + (unit - crestY) * 0.6), end: CGPoint(x: 0, y: unit), options: [])
        c.restoreGState()
        drawRim(c, d, color: rimColor, glow: true)

    case .tinted:
        c.setFillColor(CGColor(gray: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: unit, height: unit))
        let inset: CGFloat = 0.76 // the glyph sits in the icon's safe area
        // Slightly above centre: the optical centre of an icon.
        c.translateBy(x: unit * (1 - inset) / 2, y: unit * (1 - inset) / 2 - unit * 0.015)
        c.scaleBy(x: inset, y: inset)
        let bounds = CGRect(x: 50, y: screenRect.minY - 6,
                            width: unit - 100, height: (crestY + arcSagitta + 14) - (screenRect.minY - 6))
        let fit = (unit * 0.94) / max(bounds.width, bounds.height)
        c.translateBy(x: unit / 2, y: unit / 2)
        c.scaleBy(x: fit, y: fit)
        c.translateBy(x: -bounds.midX, y: -bounds.midY)
        // Three tonal planes for the system tint: glass, planet, and the white glyph.
        c.saveGState()
        c.addPath(roundedRect(screenRect.insetBy(dx: 38, dy: 38), screenCorner - 38)); c.clip()
        c.addPath(planetPath(expandedBy: 34)); c.addRect(CGRect(x: 0, y: 0, width: unit, height: unit)); c.clip(using: .evenOdd)
        c.setFillColor(CGColor(gray: 0.35, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: unit, height: unit))
        c.restoreGState()
        c.saveGState()
        c.addPath(planetPath()); c.clip()
        c.drawLinearGradient(gradient([(CGColor(gray: 0.12, alpha: 1), 0), (CGColor(gray: 0, alpha: 1), 1)]),
                             start: CGPoint(x: 0, y: crestY), end: CGPoint(x: 0, y: crestY + 220), options: [])
        c.restoreGState()
        drawMark(c, Detail(unitsPerPixel: 1 / (s * fit * inset)))

    case .macOS:
        // macOS grid: 824 body centered on 1024, nudged up to leave room for the shadow.
        let body = CGRect(x: 100, y: 92, width: 824, height: 824)
        let shape = continuousRectPath(in: body, radius: 0.2237 * body.width)
        let k = body.width / unit
        c.saveGState()
        // Shadow is in device space; CG's y is up there, so negative y offset moves it down.
        c.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 26 * s, color: CGColor(gray: 0, alpha: 0.38))
        c.addPath(shape); c.setFillColor(deepField.cg()); c.fillPath()
        c.restoreGState()
        c.saveGState()
        c.addPath(shape); c.clip()
        c.translateBy(x: body.minX, y: body.minY)
        c.scaleBy(x: k, y: k)
        drawArtwork(c, Detail(unitsPerPixel: 1 / (s * k)))
        c.restoreGState()
        // Hairline inner edge for definition on dark Docks.
        c.addPath(shape)
        c.setStrokeColor(CGColor(gray: 1, alpha: 0.10))
        c.setLineWidth(max(2, 1 / s))
        c.strokePath()

    case .mark:
        // Fit the glyph's bounds into the canvas with a small margin.
        let bounds = CGRect(x: 50, y: screenRect.minY - 6,
                            width: unit - 100, height: (crestY + arcSagitta + 14) - (screenRect.minY - 6))
        let fit = (unit * 0.94) / max(bounds.width, bounds.height)
        c.translateBy(x: unit / 2, y: unit / 2)
        c.scaleBy(x: fit, y: fit)
        c.translateBy(x: -bounds.midX, y: -bounds.midY)
        drawMark(c, Detail(unitsPerPixel: 1 / (s * fit)))
    }
    return c.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    let props: [CFString: Any] = [kCGImagePropertyDPIWidth: 72, kCGImagePropertyDPIHeight: 72]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fatalError("Could not write \(url.path)") }
}

func writeJSON(_ object: Any, to url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    let data = try! JSONSerialization.data(withJSONObject: object,
                                           options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try! (data + Data("\n".utf8)).write(to: url)
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
guard let outArg = args.first(where: { !$0.hasPrefix("--") }) else {
    FileHandle.standardError.write(Data("usage: swift scripts/make-icon.swift <output-dir> [--install]\n".utf8))
    exit(64)
}
let install = args.contains("--install")
let out = URL(fileURLWithPath: outArg, isDirectory: true)
let fm = FileManager.default
try fm.createDirectory(at: out, withIntermediateDirectories: true)

let fullBleedSizes = [16, 32, 64, 128, 180, 256, 512, 1024]
let macPixelSizes = [16, 32, 64, 128, 256, 512, 1024]

let master = render(.fullBleed, size: 1024)
writePNG(master, to: out.appendingPathComponent("icon-1024.png"))
for n in fullBleedSizes {
    writePNG(n == 1024 ? master : render(.fullBleed, size: n), to: out.appendingPathComponent("icon-fullbleed-\(n).png"))
}
var macImages: [Int: CGImage] = [:]
for n in macPixelSizes {
    let img = render(.macOS, size: n)
    macImages[n] = img
    writePNG(img, to: out.appendingPathComponent("icon-macos-\(n).png"))
}
let mark512 = render(.mark, size: 512)
let mark256 = render(.mark, size: 256)
writePNG(mark512, to: out.appendingPathComponent("mark-512.png"))
writePNG(mark256, to: out.appendingPathComponent("mark-256.png"))
print("Rendered icons to \(out.path)")

guard install else { exit(0) }

// Lay out the repo assets. Must be run from the repository root.
let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
guard fm.fileExists(atPath: root.appendingPathComponent("Apps").path) else {
    FileHandle.standardError.write(Data("--install must be run from the repository root\n".utf8))
    exit(1)
}
let xcassets = root.appendingPathComponent("Apps/Shared/Assets.xcassets")
let info: [String: Any] = ["author": "xcode", "version": 1]
writeJSON(["info": info], to: xcassets.appendingPathComponent("Contents.json"))

// AppIcon: single-size iOS entry plus every macOS slot.
let appicon = xcassets.appendingPathComponent("AppIcon.appiconset")
writePNG(master, to: appicon.appendingPathComponent("AppIcon-iOS-1024.png"))
writePNG(render(.darkFullBleed, size: 1024), to: appicon.appendingPathComponent("AppIcon-iOS-1024-dark.png"))
writePNG(render(.tinted, size: 1024), to: appicon.appendingPathComponent("AppIcon-iOS-1024-tinted.png"))
var images: [[String: Any]] = [
    ["filename": "AppIcon-iOS-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"],
    ["filename": "AppIcon-iOS-1024-dark.png", "idiom": "universal", "platform": "ios", "size": "1024x1024",
     "appearances": [["appearance": "luminosity", "value": "dark"]]],
    ["filename": "AppIcon-iOS-1024-tinted.png", "idiom": "universal", "platform": "ios", "size": "1024x1024",
     "appearances": [["appearance": "luminosity", "value": "tinted"]]],
]
let iconset = out.appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "AppIcon-mac-\(pt)\(scale == 2 ? "@2x" : "").png"
        let img = macImages[pt * scale]!
        writePNG(img, to: appicon.appendingPathComponent(name))
        writePNG(img, to: iconset.appendingPathComponent("icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
        images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(pt)x\(pt)"])
    }
}
writeJSON(["images": images, "info": info], to: appicon.appendingPathComponent("Contents.json"))

// Colors.
func colorEntry(_ hex: UInt32, dark: Bool) -> [String: Any] {
    let c = RGB(hex)
    func h(_ v: CGFloat) -> String { String(format: "0x%02X", Int((v * 255).rounded())) }
    var e: [String: Any] = [
        "color": ["color-space": "srgb",
                  "components": ["alpha": "1.000", "red": h(c.r), "green": h(c.g), "blue": h(c.b)]],
        "idiom": "universal",
    ]
    if dark { e["appearances"] = [["appearance": "luminosity", "value": "dark"]] }
    return e
}
writeJSON(["colors": [colorEntry(0xB8431F, dark: false), colorEntry(0xFF8A5B, dark: true)], "info": info],
          to: xcassets.appendingPathComponent("AccentColor.colorset/Contents.json"))
writeJSON(["colors": [colorEntry(0x0E1020, dark: false), colorEntry(0x0E1020, dark: true)], "info": info],
          to: xcassets.appendingPathComponent("LaunchBackground.colorset/Contents.json"))

// Brand mark (template image for in-app empty states).
let markset = xcassets.appendingPathComponent("BrandMark.imageset")
writePNG(mark256, to: markset.appendingPathComponent("BrandMark.png"))
writePNG(mark512, to: markset.appendingPathComponent("BrandMark@2x.png"))
writeJSON([
    "images": [
        ["filename": "BrandMark.png", "idiom": "universal", "scale": "1x"],
        ["filename": "BrandMark@2x.png", "idiom": "universal", "scale": "2x"],
        ["idiom": "universal", "scale": "3x"],
    ],
    "info": info,
    "properties": ["template-rendering-intent": "template", "preserves-vector-representation": false],
], to: markset.appendingPathComponent("Contents.json"))

// AppIcon.icns via iconutil.
let icns = root.appendingPathComponent("Apps/macOS/AppIcon.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try p.run(); p.waitUntilExit()
guard p.terminationStatus == 0 else { fatalError("iconutil failed (\(p.terminationStatus))") }

// README image: the macOS-masked master.
writePNG(macImages[1024]!, to: root.appendingPathComponent("docs/images/icon-1024.png"))
print("Installed asset catalog, \(icns.path) and docs/images/icon-1024.png")
