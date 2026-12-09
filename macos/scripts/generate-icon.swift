#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Renders a crisp Apple HIG-proportioned macOS AppIcon (.icns) for TermBridge Herdr.
// Usage: swift generate-icon.swift <output-icns-path> [optional-preview-png-path]

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: swift generate-icon.swift <output.icns> [preview.png]\n", stderr)
    exit(1)
}

let outputIcns = URL(fileURLWithPath: args[1])
let previewPng: URL? = args.count >= 3 ? URL(fileURLWithPath: args[2]) : nil

func cgColor(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, alpha])!
}

func renderIcon(size px: Int) -> CGImage {
    let s = CGFloat(px)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Flip to top-left coordinate system for clean geometry
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: 1, y: -1)

    let scale = s / 1024.0

    // 1. Apple macOS squircle bounds (824x824 centered inside 1024x1024 canvas)
    let inset = 100.0 * scale
    let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2.0, height: s - inset * 2.0)
    let cornerR = 186.0 * scale
    let squircle = CGPath(roundedRect: cardRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

    // Soft Dock drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18.0 * scale), blur: 34.0 * scale, color: cgColor(0x000000, alpha: 0.45))
    ctx.addPath(squircle)
    ctx.setFillColor(cgColor(0x0B0F17))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for internal layers
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Background deep navy-slate gradient
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [cgColor(0x1B263B), cgColor(0x111722), cgColor(0x090D14)] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: s * 0.5, y: cardRect.minY),
        end: CGPoint(x: s * 0.5, y: cardRect.maxY),
        options: []
    )

    // Subtle top-left blue ambient glow + bottom-right green glow
    let blueGlow = CGGradient(
        colorsSpace: cs,
        colors: [cgColor(0x58A6FF, alpha: 0.24), cgColor(0x58A6FF, alpha: 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        blueGlow,
        startCenter: CGPoint(x: 270 * scale, y: 260 * scale),
        startRadius: 10 * scale,
        endCenter: CGPoint(x: 270 * scale, y: 260 * scale),
        endRadius: 430 * scale,
        options: []
    )

    let greenGlow = CGGradient(
        colorsSpace: cs,
        colors: [cgColor(0x3FB950, alpha: 0.18), cgColor(0x3FB950, alpha: 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        greenGlow,
        startCenter: CGPoint(x: 750 * scale, y: 740 * scale),
        startRadius: 10 * scale,
        endCenter: CGPoint(x: 750 * scale, y: 740 * scale),
        endRadius: 380 * scale,
        options: []
    )

    // 2. Inner floating terminal window panel
    let termRect = CGRect(x: 196 * scale, y: 242 * scale, width: 632 * scale, height: 540 * scale)
    let termPath = CGPath(roundedRect: termRect, cornerWidth: 68 * scale, cornerHeight: 68 * scale, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale, color: cgColor(0x000000, alpha: 0.50))
    ctx.addPath(termPath)
    ctx.setFillColor(cgColor(0x0F1520, alpha: 0.94))
    ctx.fillPath()
    ctx.restoreGState()

    // Terminal header bar subtle tint
    ctx.saveGState()
    ctx.addPath(termPath)
    ctx.clip()
    let headerRect = CGRect(x: termRect.minX, y: termRect.minY, width: termRect.width, height: 102 * scale)
    ctx.setFillColor(cgColor(0x1A2333, alpha: 0.90))
    ctx.fill(headerRect)

    // Hairline divider under terminal header
    ctx.setFillColor(cgColor(0xFFFFFF, alpha: 0.08))
    ctx.fill(CGRect(x: termRect.minX, y: headerRect.maxY, width: termRect.width, height: max(1.0, 2.0 * scale)))
    ctx.restoreGState()

    // Crisp rim around terminal window
    ctx.addPath(termPath)
    ctx.setStrokeColor(cgColor(0x8BB8FF, alpha: 0.22))
    ctx.setLineWidth(max(1.0, 3.0 * scale))
    ctx.strokePath()

    // 3. Minimalist macOS traffic light dots in terminal header
    let dotY = termRect.minY + 51 * scale
    let dotR = 13.5 * scale
    let dots: [(CGFloat, UInt32)] = [
        (termRect.minX + 56 * scale, 0xFF5F56),
        (termRect.minX + 100 * scale, 0xFFBD2E),
        (termRect.minX + 144 * scale, 0x27C93F),
    ]
    for (dx, hex) in dots {
        ctx.setFillColor(cgColor(hex, alpha: 0.92))
        ctx.fillEllipse(in: CGRect(x: dx - dotR, y: dotY - dotR, width: dotR * 2, height: dotR * 2))
    }

    // 4. Relay bridge signal arcs in top-right of terminal header
    let sigCenter = CGPoint(x: termRect.maxX - 56 * scale, y: dotY + 6 * scale)
    ctx.setLineCap(.round)
    for (r, alpha, col) in [(18.0, 0.95, 0x3FB950 as UInt32), (34.0, 0.72, 0x58A6FF as UInt32)] {
        ctx.beginPath()
        ctx.addArc(
            center: sigCenter,
            radius: CGFloat(r) * scale,
            startAngle: -.pi * 0.80,
            endAngle: -.pi * 0.20,
            clockwise: false
        )
        ctx.setStrokeColor(cgColor(col, alpha: alpha))
        ctx.setLineWidth(max(1.2, 6.5 * scale))
        ctx.strokePath()
    }
    ctx.setFillColor(cgColor(0x3FB950))
    let pulseR = 6.0 * scale
    ctx.fillEllipse(in: CGRect(x: sigCenter.x - pulseR, y: sigCenter.y - pulseR, width: pulseR * 2, height: pulseR * 2))

    // 5. Signature glowing `>` chevron (#58A6FF)
    let chevPath = CGMutablePath()
    chevPath.move(to: CGPoint(x: 292 * scale, y: 446 * scale))
    chevPath.addLine(to: CGPoint(x: 438 * scale, y: 556 * scale))
    chevPath.addLine(to: CGPoint(x: 292 * scale, y: 666 * scale))

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 24 * scale, color: cgColor(0x58A6FF, alpha: 0.65))
    ctx.addPath(chevPath)
    ctx.setStrokeColor(cgColor(0x58A6FF))
    ctx.setLineWidth(max(2.0, 52.0 * scale))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // Inner bright highlight on `>`
    ctx.addPath(chevPath)
    ctx.setStrokeColor(cgColor(0xA6D1FF, alpha: 0.55))
    ctx.setLineWidth(max(1.0, 14.0 * scale))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()

    // 6. Signature glowing `_` cursor bar (#3FB950)
    let barPath = CGMutablePath()
    barPath.move(to: CGPoint(x: 506 * scale, y: 664 * scale))
    barPath.addLine(to: CGPoint(x: 726 * scale, y: 664 * scale))

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 24 * scale, color: cgColor(0x3FB950, alpha: 0.65))
    ctx.addPath(barPath)
    ctx.setStrokeColor(cgColor(0x3FB950))
    ctx.setLineWidth(max(2.0, 52.0 * scale))
    ctx.setLineCap(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // Inner bright highlight on `_`
    ctx.addPath(barPath)
    ctx.setStrokeColor(cgColor(0x9AE6A7, alpha: 0.55))
    ctx.setLineWidth(max(1.0, 14.0 * scale))
    ctx.setLineCap(.round)
    ctx.strokePath()

    ctx.restoreGState() // end squircle clip

    // 7. Outer subtle glass specular border on squircle
    ctx.addPath(squircle)
    ctx.setStrokeColor(cgColor(0xFFFFFF, alpha: 0.16))
    ctx.setLineWidth(max(1.0, 4.0 * scale))
    ctx.strokePath()

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try data.write(to: url)
}

let fm = FileManager.default
let tmpDir = fm.temporaryDirectory.appendingPathComponent("TermBridgeIcon-\(UUID().uuidString).iconset")
try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmpDir) }

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

var img1024: CGImage?
for (name, px) in specs {
    let img = renderIcon(size: px)
    if px == 1024 { img1024 = img }
    try writePNG(img, to: tmpDir.appendingPathComponent(name))
}

if let preview = previewPng, let img = img1024 {
    try fm.createDirectory(at: preview.deletingLastPathComponent(), withIntermediateDirectories: true)
    try writePNG(img, to: preview)
}

try fm.createDirectory(at: outputIcns.deletingLastPathComponent(), withIntermediateDirectories: true)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", tmpDir.path, "-o", outputIcns.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed with exit code \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}
print("Generated \(outputIcns.path)")
