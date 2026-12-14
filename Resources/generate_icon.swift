#!/usr/bin/env swift
import Foundation
import AppKit
import CoreGraphics

/// Generates a native macOS squircle AppIcon.icns (Excel emerald gradient + spreadsheet grid + live reload badge).
/// Renders every resolution natively in vector CoreGraphics and packages a standard Apple multi-resolution ICNS container.

func makeSquirclePath(in rect: CGRect, cornerRadius r: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let minX = rect.minX, maxX = rect.maxX
    let minY = rect.minY, maxY = rect.maxY
    let k: CGFloat = r * 1.28
    let c: CGFloat = r * 0.45

    path.move(to: CGPoint(x: minX + k, y: minY))
    path.addLine(to: CGPoint(x: maxX - k, y: minY))
    path.addCurve(
        to: CGPoint(x: maxX, y: minY + k),
        control1: CGPoint(x: maxX - c, y: minY),
        control2: CGPoint(x: maxX, y: minY + c)
    )
    path.addLine(to: CGPoint(x: maxX, y: maxY - k))
    path.addCurve(
        to: CGPoint(x: maxX - k, y: maxY),
        control1: CGPoint(x: maxX, y: maxY - c),
        control2: CGPoint(x: maxX - c, y: maxY)
    )
    path.addLine(to: CGPoint(x: minX + k, y: maxY))
    path.addCurve(
        to: CGPoint(x: minX, y: maxY - k),
        control1: CGPoint(x: minX + c, y: maxY),
        control2: CGPoint(x: minX, y: maxY - c)
    )
    path.addLine(to: CGPoint(x: minX, y: minY + k))
    path.addCurve(
        to: CGPoint(x: minX + k, y: minY),
        control1: CGPoint(x: minX, y: minY + c),
        control2: CGPoint(x: minX + c, y: minY)
    )
    path.closeSubpath()
    return path
}

func renderIcon(pixelSize: Int) -> Data? {
    let s = CGFloat(pixelSize)
    let scale = s / 1024.0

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
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    ctx.scaleBy(x: scale, y: scale)
    let cs = CGColorSpaceCreateDeviceRGB()

    // 1. Main macOS squircle tile (Apple HIG 824x824 inset inside 1024x1024)
    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = makeSquirclePath(in: tileRect, cornerRadius: 185)

    // Subtle outer ambient drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -20),
        blur: 36,
        color: CGColor(colorSpace: cs, components: [0.0, 0.0, 0.0, 0.30])!
    )
    ctx.addPath(tilePath)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [0.08, 0.50, 0.27, 1.0])!)
    ctx.fillPath()
    ctx.restoreGState()

    // Interior emerald gradient + soft radial sheen
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    let bgColors: [CGColor] = [
        CGColor(colorSpace: cs, components: [0.22, 0.80, 0.46, 1.0])!,
        CGColor(colorSpace: cs, components: [0.09, 0.56, 0.30, 1.0])!,
        CGColor(colorSpace: cs, components: [0.04, 0.34, 0.18, 1.0])!,
    ]
    if let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors as CFArray, locations: [0.0, 0.52, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: 180, y: 924),
            end: CGPoint(x: 860, y: 100),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    let glowColors: [CGColor] = [
        CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.20])!,
        CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.0])!,
    ]
    if let glow = CGGradient(colorsSpace: cs, colors: glowColors as CFArray, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: 340, y: 860),
            startRadius: 0,
            endCenter: CGPoint(x: 340, y: 860),
            endRadius: 560,
            options: [.drawsAfterEndLocation]
        )
    }

    // Subtle inner rim highlight
    ctx.addPath(tilePath)
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.28])!)
    ctx.setLineWidth(8)
    ctx.strokePath()
    ctx.restoreGState()

    // 2. Elevated crisp spreadsheet card
    let cardRect = CGRect(x: 204, y: 278, width: 512, height: 520)
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 54, cornerHeight: 54, transform: nil)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 30,
        color: CGColor(colorSpace: cs, components: [0.01, 0.16, 0.08, 0.36])!
    )
    ctx.addPath(cardPath)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [0.98, 0.995, 0.985, 0.99])!)
    ctx.fillPath()
    ctx.restoreGState()

    // Header strip & 3x3 spreadsheet cells
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let headerRect = CGRect(x: cardRect.minX, y: cardRect.maxY - 118, width: cardRect.width, height: 118)
    let hdrColors: [CGColor] = [
        CGColor(colorSpace: cs, components: [0.14, 0.65, 0.36, 1.0])!,
        CGColor(colorSpace: cs, components: [0.09, 0.50, 0.27, 1.0])!,
    ]
    if let hdrGrad = CGGradient(colorsSpace: cs, colors: hdrColors as CFArray, locations: [0.0, 1.0]) {
        ctx.saveGState()
        ctx.clip(to: headerRect)
        ctx.drawLinearGradient(
            hdrGrad,
            start: CGPoint(x: headerRect.minX, y: headerRect.maxY),
            end: CGPoint(x: headerRect.maxX, y: headerRect.minY),
            options: []
        )
        ctx.restoreGState()
    }

    // Header bar column pills
    ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.88])!)
    let hdrPillY = cardRect.maxY - 74
    let colXs: [CGFloat] = [cardRect.minX + 38, cardRect.minX + 190, cardRect.minX + 350]
    let colWs: [CGFloat] = [114, 122, 114]
    for i in 0..<3 {
        let p = CGPath(roundedRect: CGRect(x: colXs[i], y: hdrPillY, width: colWs[i], height: 28), cornerWidth: 14, cornerHeight: 14, transform: nil)
        ctx.addPath(p)
        ctx.fillPath()
    }

    // 3x3 clean data cells with crisp optical contrast
    let gridTop = headerRect.minY - 28
    let rowH: CGFloat = 94
    let rowGap: CGFloat = 24
    for r in 0..<3 {
        let y = gridTop - CGFloat(r + 1) * rowH - CGFloat(r) * rowGap
        for cIdx in 0..<3 {
            let cellRect = CGRect(x: colXs[cIdx] - 6, y: y, width: colWs[cIdx] + 16, height: rowH)
            let cellPath = CGPath(roundedRect: cellRect, cornerWidth: 20, cornerHeight: 20, transform: nil)
            let fill: CGColor
            if cIdx == 0 {
                fill = CGColor(colorSpace: cs, components: [0.74, 0.90, 0.81, 1.0])!
            } else if r % 2 == 0 {
                fill = CGColor(colorSpace: cs, components: [0.85, 0.95, 0.89, 1.0])!
            } else {
                fill = CGColor(colorSpace: cs, components: [0.90, 0.96, 0.93, 1.0])!
            }
            ctx.addPath(cellPath)
            ctx.setFillColor(fill)
            ctx.fillPath()
        }
    }
    ctx.restoreGState()

    // 3. Circular Auto-Reload badge nestled cleanly in bottom-right of squircle
    let badgeCenter = CGPoint(x: 674, y: 340)
    let badgeRadius: CGFloat = 178

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14),
        blur: 26,
        color: CGColor(colorSpace: cs, components: [0.0, 0.14, 0.07, 0.42])!
    )
    ctx.addArc(center: badgeCenter, radius: badgeRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!)
    ctx.fillPath()
    ctx.restoreGState()

    // Inner bright emerald badge disc
    let innerRadius: CGFloat = badgeRadius - 22
    ctx.saveGState()
    ctx.addArc(center: badgeCenter, radius: innerRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.clip()
    let badgeColors: [CGColor] = [
        CGColor(colorSpace: cs, components: [0.18, 0.82, 0.45, 1.0])!,
        CGColor(colorSpace: cs, components: [0.06, 0.52, 0.28, 1.0])!,
    ]
    if let badgeGrad = CGGradient(colorsSpace: cs, colors: badgeColors as CFArray, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            badgeGrad,
            start: CGPoint(x: badgeCenter.x - innerRadius, y: badgeCenter.y + innerRadius),
            end: CGPoint(x: badgeCenter.x + innerRadius, y: badgeCenter.y - innerRadius),
            options: []
        )
    }
    ctx.restoreGState()

    // Dual bold clockwise refresh arrows
    let arrowRadius: CGFloat = 84
    let strokeW: CGFloat = 32
    let headLen: CGFloat = 46
    let headHalfW: CGFloat = 34

    func drawCurvedArrow(startDeg: CGFloat, endDeg: CGFloat) {
        let startRad = startDeg * .pi / 180.0
        let endRad = endDeg * .pi / 180.0

        ctx.saveGState()
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!)
        ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!)
        ctx.setLineWidth(strokeW)
        ctx.setLineCap(.round)

        ctx.addArc(center: badgeCenter, radius: arrowRadius, startAngle: startRad, endAngle: endRad, clockwise: true)
        ctx.strokePath()

        // Place equilateral-style rounded arrowhead aligned along clockwise tangent at endRad
        let tipBase = CGPoint(
            x: badgeCenter.x + cos(endRad) * arrowRadius,
            y: badgeCenter.y + sin(endRad) * arrowRadius
        )
        let tangentAngle = atan2(-cos(endRad), sin(endRad)) - 0.14

        ctx.translateBy(x: tipBase.x, y: tipBase.y)
        ctx.rotate(by: tangentAngle)

        let head = CGMutablePath()
        head.move(to: CGPoint(x: headLen * 0.72, y: 0))
        head.addLine(to: CGPoint(x: -headLen * 0.36, y: headHalfW))
        head.addLine(to: CGPoint(x: -headLen * 0.36, y: -headHalfW))
        head.closeSubpath()
        ctx.addPath(head)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(10)
        ctx.drawPath(using: .fillStroke)
        ctx.restoreGState()
    }

    drawCurvedArrow(startDeg: 155, endDeg: 35)
    drawCurvedArrow(startDeg: -25, endDeg: -145)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

/// Packs PNG representations directly into Apple's standard ICNS container format.
func buildICNS(entries: [(String, Data)]) -> Data {
    var body = Data()
    for (fourCC, pngData) in entries {
        guard let tagBytes = fourCC.data(using: .ascii), tagBytes.count == 4 else { continue }
        body.append(tagBytes)
        var chunkLen = UInt32(8 + pngData.count).bigEndian
        withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
        body.append(pngData)
    }

    var fileData = Data()
    fileData.append("icns".data(using: .ascii)!)
    var totalLen = UInt32(8 + body.count).bigEndian
    withUnsafeBytes(of: &totalLen) { fileData.append(contentsOf: $0) }
    fileData.append(body)
    return fileData
}

// MARK: - CLI Main

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: generate_icon.swift <output_icns_path> [preview_png_path]\n", stderr)
    exit(1)
}

let outputIcns = args[1]
let previewPng = args.count >= 3 ? args[2] : nil

// Standard modern macOS ICNS PNG chunk table (covers 16px through 512@2x = 1024px)
let icnsSpec: [(String, Int)] = [
    ("icp4", 16),   // 16x16
    ("icp5", 32),   // 32x32
    ("ic11", 32),   // 16x16@2x
    ("icp6", 64),   // 64x64
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),  // 128x128
    ("ic08", 256),  // 256x256
    ("ic13", 256),  // 128x128@2x
    ("ic09", 512),  // 512x512
    ("ic14", 512),  // 256x256@2x
    ("ic10", 1024), // 512x512@2x (1024x1024)
]

var renderedBySize: [Int: Data] = [:]
var entries: [(String, Data)] = []

for (fourCC, px) in icnsSpec {
    let pngData: Data
    if let cached = renderedBySize[px] {
        pngData = cached
    } else {
        guard let data = renderIcon(pixelSize: px) else {
            fputs("Failed to render \(px)x\(px)\n", stderr)
            exit(1)
        }
        renderedBySize[px] = data
        pngData = data
    }
    entries.append((fourCC, pngData))
    if px == 1024, let previewPath = previewPng {
        try pngData.write(to: URL(fileURLWithPath: previewPath))
    }
}

let icnsData = buildICNS(entries: entries)
try icnsData.write(to: URL(fileURLWithPath: outputIcns), options: .atomic)
print("Generated macOS icon: \(outputIcns) (\(icnsData.count) bytes)")
