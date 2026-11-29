#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Renders a crisp macOS Big Sur / Sonoma / Sequoia-style squircle AppIcon
// for ChainBar and writes a standard Apple .icns bundle directly (zero external tools).

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-AppIcon.icns>\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outputICNS.deletingLastPathComponent(), withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data {
    let size = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("Failed to create bitmap rep")
    }
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("Failed to create graphics context")
    }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let s = size / 1024.0
    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Apple HIG squircle geometry (~824x824 centered inside 1024x1024)
    let inset: CGFloat = 100.0 * s
    let box = CGRect(x: inset, y: inset, width: size - inset * 2.0, height: size - inset * 2.0)
    let cornerRadius: CGFloat = 185.0 * s
    let squircle = CGPath(roundedRect: box, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Subtle soft drop shadow beneath icon tile
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18.0 * s), blur: 36.0 * s, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.35))
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for tile interior
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Base rich midnight-navy -> deep indigo gradient
    let bgColors = [
        CGColor(red: 0.11, green: 0.17, blue: 0.30, alpha: 1.0),
        CGColor(red: 0.06, green: 0.09, blue: 0.17, alpha: 1.0),
        CGColor(red: 0.04, green: 0.06, blue: 0.12, alpha: 1.0)
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: size * 0.5, y: box.maxY),
            end: CGPoint(x: size * 0.5, y: box.minY),
            options: []
        )
    }

    // Soft teal-blue ambient radial glow behind emblem
    let glowColors = [
        CGColor(red: 0.18, green: 0.62, blue: 0.96, alpha: 0.34),
        CGColor(red: 0.12, green: 0.45, blue: 0.85, alpha: 0.12),
        CGColor(red: 0.05, green: 0.10, blue: 0.22, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 0.5, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: size * 0.48, y: size * 0.58),
            startRadius: 20.0 * s,
            endCenter: CGPoint(x: size * 0.5, y: size * 0.52),
            endRadius: 430.0 * s,
            options: []
        )
    }

    // Top glass rim highlight
    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
    ctx.setLineWidth(4.0 * s)
    ctx.strokePath()

    // Center faceted Ethereum/on-chain diamond emblem (clean, bold, legible at 16px)
    let cx = size * 0.50
    let cy = size * 0.50
    let topPt = CGPoint(x: cx, y: cy + 250.0 * s)
    let botPt = CGPoint(x: cx, y: cy - 250.0 * s)
    let leftPt = CGPoint(x: cx - 172.0 * s, y: cy + 16.0 * s)
    let rightPt = CGPoint(x: cx + 172.0 * s, y: cy + 16.0 * s)
    let midPt = CGPoint(x: cx, y: cy - 52.0 * s)
    let lowerMidPt = CGPoint(x: cx, y: cy - 90.0 * s)

    // Upper-left facet (bright ice-white)
    ctx.saveGState()
    let ul = CGMutablePath()
    ul.move(to: topPt)
    ul.addLine(to: leftPt)
    ul.addLine(to: midPt)
    ul.closeSubpath()
    ctx.addPath(ul)
    ctx.clip()
    let ulColors = [
        CGColor(red: 0.96, green: 0.99, blue: 1.00, alpha: 1.0),
        CGColor(red: 0.72, green: 0.89, blue: 1.00, alpha: 1.0)
    ] as CFArray
    if let g = CGGradient(colorsSpace: colorSpace, colors: ulColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(g, start: topPt, end: midPt, options: [])
    }
    ctx.restoreGState()

    // Upper-right facet (cool sky blue)
    ctx.saveGState()
    let ur = CGMutablePath()
    ur.move(to: topPt)
    ur.addLine(to: rightPt)
    ur.addLine(to: midPt)
    ur.closeSubpath()
    ctx.addPath(ur)
    ctx.clip()
    let urColors = [
        CGColor(red: 0.62, green: 0.86, blue: 1.00, alpha: 1.0),
        CGColor(red: 0.25, green: 0.63, blue: 0.98, alpha: 1.0)
    ] as CFArray
    if let g = CGGradient(colorsSpace: colorSpace, colors: urColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(g, start: topPt, end: midPt, options: [])
    }
    ctx.restoreGState()

    // Lower-left facet (medium cyan-blue)
    ctx.saveGState()
    let ll = CGMutablePath()
    ll.move(to: leftPt)
    ll.addLine(to: lowerMidPt)
    ll.addLine(to: botPt)
    ll.closeSubpath()
    ctx.addPath(ll)
    ctx.clip()
    let llColors = [
        CGColor(red: 0.78, green: 0.92, blue: 1.00, alpha: 0.95),
        CGColor(red: 0.36, green: 0.70, blue: 0.98, alpha: 0.95)
    ] as CFArray
    if let g = CGGradient(colorsSpace: colorSpace, colors: llColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(g, start: leftPt, end: botPt, options: [])
    }
    ctx.restoreGState()

    // Lower-right facet (deep vivid azure)
    ctx.saveGState()
    let lr = CGMutablePath()
    lr.move(to: rightPt)
    lr.addLine(to: lowerMidPt)
    lr.addLine(to: botPt)
    lr.closeSubpath()
    ctx.addPath(lr)
    ctx.clip()
    let lrColors = [
        CGColor(red: 0.34, green: 0.72, blue: 1.00, alpha: 0.95),
        CGColor(red: 0.14, green: 0.44, blue: 0.88, alpha: 0.98)
    ] as CFArray
    if let g = CGGradient(colorsSpace: colorSpace, colors: lrColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(g, start: rightPt, end: botPt, options: [])
    }
    ctx.restoreGState()

    // Live on-chain emerald pulse dot at upper-right corner of the tile
    let dotCenter = CGPoint(x: box.maxX - 148.0 * s, y: box.maxY - 148.0 * s)
    let dotRadius: CGFloat = 52.0 * s

    let haloColors = [
        CGColor(red: 0.20, green: 0.92, blue: 0.54, alpha: 0.55),
        CGColor(red: 0.20, green: 0.92, blue: 0.54, alpha: 0.0)
    ] as CFArray
    if let halo = CGGradient(colorsSpace: colorSpace, colors: haloColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(halo, startCenter: dotCenter, startRadius: dotRadius * 0.4, endCenter: dotCenter, endRadius: dotRadius * 2.4, options: [])
    }

    let dotRect = CGRect(x: dotCenter.x - dotRadius, y: dotCenter.y - dotRadius, width: dotRadius * 2.0, height: dotRadius * 2.0)
    ctx.setFillColor(CGColor(red: 0.22, green: 0.88, blue: 0.49, alpha: 1.0))
    ctx.fillEllipse(in: dotRect)

    let specRect = CGRect(x: dotCenter.x - dotRadius * 0.45, y: dotCenter.y + dotRadius * 0.1, width: dotRadius * 0.45, height: dotRadius * 0.45)
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.45))
    ctx.fillEllipse(in: specRect)

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("PNG encoding failed for \(pixelSize)px")
    }
    return png
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

// Standard Apple .icns PNG-based OSTypes (macOS 10.7 – macOS 27+)
let icnsEntries: [(osType: String, px: Int)] = [
    ("icp4", 16),   // 16x16 @1x
    ("ic11", 32),   // 16x16 @2x
    ("icp5", 32),   // 32x32 @1x
    ("ic12", 64),   // 32x32 @2x
    ("ic07", 128),  // 128x128 @1x
    ("ic13", 256),  // 128x128 @2x
    ("ic08", 256),  // 256x256 @1x
    ("ic14", 512),  // 256x256 @2x
    ("ic09", 512),  // 512x512 @1x
    ("ic10", 1024)  // 512x512 @2x
]

var pngCache: [Int: Data] = [:]
var body = Data()

for entry in icnsEntries {
    let png = pngCache[entry.px] ?? {
        let rendered = renderIcon(pixelSize: entry.px)
        pngCache[entry.px] = rendered
        return rendered
    }()
    body.append(contentsOf: entry.osType.utf8)
    appendUInt32BE(UInt32(8 + png.count), to: &body)
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)

try icns.write(to: outputICNS, options: .atomic)
print("Generated Apple .icns (\(icnsEntries.count) representations, \(icns.count) bytes) -> \(outputICNS.path)")
