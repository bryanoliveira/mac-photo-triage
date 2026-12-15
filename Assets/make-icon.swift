#!/usr/bin/env swift
// Renders the PhotoTriage app icon:
//   Assets/AppIcon.png, Assets/AppIcon.icns                    — macOS (rounded square with shadow)
//   iOS/Assets.xcassets/AppIcon.appiconset/AppIcon.png         — iPadOS (opaque, full-bleed; the
//                                                                 system applies its own mask)
// Usage: swift Assets/make-icon.swift   (run from the repo root)
//
// Design: a macOS-style rounded square with a dusk gradient, two stacked photo
// prints (the back one tilted, the front one showing a mountain landscape) and
// a green "keep" check badge — the app's core gesture of comparing and culling.

import AppKit
import CoreGraphics

let canvas: CGFloat = 1024

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

func linearGradient(_ ctx: CGContext, in path: CGPath, colors: [CGColor], from: CGPoint, to: CGPoint) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                       colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

/// Draws a photo print centred at the origin of the current CTM.
func drawPrint(_ ctx: CGContext, size: CGSize, landscape: Bool) {
    let border: CGFloat = 26
    let outer = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)

    // Paper with drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: color(0x000000, 0.35))
    ctx.addPath(CGPath(roundedRect: outer, cornerWidth: 18, cornerHeight: 18, transform: nil))
    ctx.setFillColor(color(0xFAF8F4))
    ctx.fillPath()
    ctx.restoreGState()

    let photo = outer.insetBy(dx: border, dy: border)
    let photoPath = CGPath(roundedRect: photo, cornerWidth: 8, cornerHeight: 8, transform: nil)

    if !landscape {
        linearGradient(ctx, in: photoPath, colors: [color(0x9FB6CF), color(0x6E87A6)],
                       from: CGPoint(x: 0, y: photo.maxY), to: CGPoint(x: 0, y: photo.minY))
        return
    }

    // Sky
    linearGradient(ctx, in: photoPath, colors: [color(0x2E3A87), color(0xE0607E), color(0xFFB36B)],
                   from: CGPoint(x: 0, y: photo.maxY), to: CGPoint(x: 0, y: photo.minY + photo.height * 0.3))

    ctx.saveGState()
    ctx.addPath(photoPath)
    ctx.clip()

    // Sun
    let sunR = photo.width * 0.13
    let sunC = CGPoint(x: photo.minX + photo.width * 0.68, y: photo.minY + photo.height * 0.52)
    ctx.setFillColor(color(0xFFE8A3))
    ctx.fillEllipse(in: CGRect(x: sunC.x - sunR, y: sunC.y - sunR, width: sunR * 2, height: sunR * 2))

    // Back mountains
    let back = CGMutablePath()
    back.move(to: CGPoint(x: photo.minX, y: photo.minY))
    back.addLine(to: CGPoint(x: photo.minX, y: photo.minY + photo.height * 0.38))
    back.addLine(to: CGPoint(x: photo.minX + photo.width * 0.30, y: photo.minY + photo.height * 0.62))
    back.addLine(to: CGPoint(x: photo.minX + photo.width * 0.55, y: photo.minY + photo.height * 0.36))
    back.addLine(to: CGPoint(x: photo.minX + photo.width * 0.80, y: photo.minY + photo.height * 0.55))
    back.addLine(to: CGPoint(x: photo.maxX, y: photo.minY + photo.height * 0.40))
    back.addLine(to: CGPoint(x: photo.maxX, y: photo.minY))
    back.closeSubpath()
    ctx.addPath(back)
    ctx.setFillColor(color(0x5B4B8A))
    ctx.fillPath()

    // Front hills
    let front = CGMutablePath()
    front.move(to: CGPoint(x: photo.minX, y: photo.minY))
    front.addLine(to: CGPoint(x: photo.minX, y: photo.minY + photo.height * 0.22))
    front.addQuadCurve(to: CGPoint(x: photo.maxX, y: photo.minY + photo.height * 0.28),
                       control: CGPoint(x: photo.midX, y: photo.minY + photo.height * 0.42))
    front.addLine(to: CGPoint(x: photo.maxX, y: photo.minY))
    front.closeSubpath()
    ctx.addPath(front)
    ctx.setFillColor(color(0x2B2350))
    ctx.fillPath()

    ctx.restoreGState()
}

/// - Parameter fullBleed: false draws the macOS shape (824pt rounded body with a shadow on a
///   transparent canvas); true fills the whole opaque canvas, as iOS / iPadOS icons require.
func renderIcon(fullBleed: Bool = false) -> CGImage {
    let alpha: CGImageAlphaInfo = fullBleed ? .noneSkipLast : .premultipliedLast
    let ctx = CGContext(data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: alpha.rawValue)!

    // macOS Big Sur+ icon grid: 824pt body inset 100pt, with a soft shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    var bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    if fullBleed {
        // Scale the artwork so the body covers the canvas, and square off its corners
        let scale = canvas / body.width
        ctx.translateBy(x: canvas / 2, y: canvas / 2)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -canvas / 2, y: -canvas / 2)
        bodyPath = CGPath(rect: body, transform: nil)
    } else {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.3))
        ctx.addPath(bodyPath)
        ctx.setFillColor(color(0x1B1F3B))
        ctx.fillPath()
        ctx.restoreGState()
    }

    linearGradient(ctx, in: bodyPath, colors: [color(0x3A4FB8), color(0x1A1D45)],
                   from: CGPoint(x: body.minX, y: body.maxY), to: CGPoint(x: body.maxX, y: body.minY))

    // Subtle top sheen
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    linearGradient(ctx, in: bodyPath, colors: [color(0xFFFFFF, 0.12), color(0xFFFFFF, 0)],
                   from: CGPoint(x: 0, y: body.maxY), to: CGPoint(x: 0, y: body.midY))
    ctx.restoreGState()

    let printSize = CGSize(width: 500, height: 390)

    // Back print, tilted
    ctx.saveGState()
    ctx.translateBy(x: 470, y: 560)
    ctx.rotate(by: 12 * .pi / 180)
    drawPrint(ctx, size: printSize, landscape: false)
    ctx.restoreGState()

    // Front print, slight counter-tilt
    ctx.saveGState()
    ctx.translateBy(x: 500, y: 470)
    ctx.rotate(by: -5 * .pi / 180)
    drawPrint(ctx, size: printSize, landscape: true)
    ctx.restoreGState()

    // Keep badge
    let badgeR: CGFloat = 105
    let badgeC = CGPoint(x: 735, y: 285)
    let badgeRect = CGRect(x: badgeC.x - badgeR, y: badgeC.y - badgeR, width: badgeR * 2, height: badgeR * 2)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.4))
    ctx.setFillColor(color(0xFFFFFF))
    ctx.fillEllipse(in: badgeRect.insetBy(dx: -12, dy: -12))
    ctx.restoreGState()
    linearGradient(ctx, in: CGPath(ellipseIn: badgeRect, transform: nil),
                   colors: [color(0x4ADE80), color(0x16A34A)],
                   from: CGPoint(x: 0, y: badgeRect.maxY), to: CGPoint(x: 0, y: badgeRect.minY))

    let check = CGMutablePath()
    check.move(to: CGPoint(x: badgeC.x - 48, y: badgeC.y + 2))
    check.addLine(to: CGPoint(x: badgeC.x - 14, y: badgeC.y - 34))
    check.addLine(to: CGPoint(x: badgeC.x + 50, y: badgeC.y + 40))
    ctx.addPath(check)
    ctx.setStrokeColor(color(0xFFFFFF))
    ctx.setLineWidth(30)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, size: Int, to url: URL, opaque: Bool = false) {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: alpha.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

let fm = FileManager.default
let assets = URL(fileURLWithPath: "Assets")
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)

let master = renderIcon()
writePNG(master, size: 1024, to: assets.appendingPathComponent("AppIcon.png"))
for base in [16, 32, 128, 256, 512] {
    writePNG(master, size: base, to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    writePNG(master, size: base * 2, to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", assets.appendingPathComponent("AppIcon.icns").path]
try! p.run()
p.waitUntilExit()
precondition(p.terminationStatus == 0, "iconutil failed")
print("Wrote Assets/AppIcon.png and Assets/AppIcon.icns")

// iPadOS
let iosIconset = URL(fileURLWithPath: "iOS/Assets.xcassets/AppIcon.appiconset")
try! fm.createDirectory(at: iosIconset, withIntermediateDirectories: true)
writePNG(renderIcon(fullBleed: true), size: 1024, to: iosIconset.appendingPathComponent("AppIcon.png"), opaque: true)
print("Wrote iOS/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
