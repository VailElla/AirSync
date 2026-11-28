#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderIcon(size px: Int) -> NSImage {
    let image = NSImage(size: NSSize(width: px, height: px))
    image.lockFocus()
    guard let ctx = NSGraphicsContext.current?.cgContext else {
        image.unlockFocus()
        return image
    }

    let s = CGFloat(px)
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225

    // macOS squircle-like rounded background with subtle depth
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let colors = [
        CGColor(red: 0.08, green: 0.13, blue: 0.24, alpha: 1.0),
        CGColor(red: 0.05, green: 0.30, blue: 0.45, alpha: 1.0),
        CGColor(red: 0.09, green: 0.56, blue: 0.62, alpha: 1.0),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // Soft radial acoustic glow in center
    let glowColors = [
        CGColor(red: 0.35, green: 0.95, blue: 0.90, alpha: 0.32),
        CGColor(red: 0.35, green: 0.95, blue: 0.90, alpha: 0.0),
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        let center = CGPoint(x: s * 0.5, y: s * 0.52)
        ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: s * 0.44, options: [])
    }
    ctx.restoreGState()

    // Subtle crisp glass rim
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    // Synchronized concentric arcs behind speakers
    ctx.saveGState()
    let arcCenter = CGPoint(x: s * 0.5, y: s * 0.50)
    for (idx, frac) in [0.16, 0.25, 0.34].enumerated() {
        let r = s * CGFloat(frac)
        let alpha = 0.72 - CGFloat(idx) * 0.18
        ctx.setStrokeColor(CGColor(red: 0.68, green: 0.98, blue: 0.95, alpha: alpha))
        ctx.setLineWidth(max(1.0, s * 0.022))
        ctx.setLineCap(.round)
        // Top arc
        ctx.addArc(center: arcCenter, radius: r, startAngle: .pi * 0.26, endAngle: .pi * 0.74, clockwise: false)
        ctx.strokePath()
        // Bottom arc
        ctx.addArc(center: arcCenter, radius: r, startAngle: -.pi * 0.74, endAngle: -.pi * 0.26, clockwise: false)
        ctx.strokePath()
    }
    ctx.restoreGState()

    // Left speaker (Mac) & Right speaker (HomePod silhouette)
    let leftRect = CGRect(x: s * 0.21, y: s * 0.32, width: s * 0.21, height: s * 0.36)
    let rightRect = CGRect(x: s * 0.58, y: s * 0.30, width: s * 0.22, height: s * 0.40)

    // Left Mac speaker card
    ctx.saveGState()
    let leftPath = CGPath(roundedRect: leftRect, cornerWidth: s * 0.055, cornerHeight: s * 0.055, transform: nil)
    ctx.setFillColor(CGColor(red: 0.96, green: 0.99, blue: 1.0, alpha: 0.95))
    ctx.addPath(leftPath)
    ctx.fillPath()
    // Tweeter & woofer
    ctx.setFillColor(CGColor(red: 0.07, green: 0.22, blue: 0.34, alpha: 1.0))
    ctx.fillEllipse(in: CGRect(x: leftRect.midX - s * 0.028, y: leftRect.maxY - s * 0.115, width: s * 0.056, height: s * 0.056))
    ctx.fillEllipse(in: CGRect(x: leftRect.midX - s * 0.055, y: leftRect.minY + s * 0.055, width: s * 0.11, height: s * 0.11))
    ctx.setFillColor(CGColor(red: 0.14, green: 0.72, blue: 0.76, alpha: 1.0))
    ctx.fillEllipse(in: CGRect(x: leftRect.midX - s * 0.022, y: leftRect.minY + s * 0.088, width: s * 0.044, height: s * 0.044))
    ctx.restoreGState()

    // Right HomePod pill silhouette
    ctx.saveGState()
    let rightPath = CGPath(roundedRect: rightRect, cornerWidth: s * 0.10, cornerHeight: s * 0.10, transform: nil)
    ctx.setFillColor(CGColor(red: 0.96, green: 0.99, blue: 1.0, alpha: 0.95))
    ctx.addPath(rightPath)
    ctx.fillPath()
    // HomePod top illuminated ring
    ctx.setStrokeColor(CGColor(red: 0.14, green: 0.76, blue: 0.80, alpha: 1.0))
    ctx.setLineWidth(max(1.0, s * 0.024))
    ctx.strokeEllipse(in: CGRect(x: rightRect.midX - s * 0.046, y: rightRect.maxY - s * 0.125, width: s * 0.092, height: s * 0.064))
    // Subtle mesh ribs
    ctx.setStrokeColor(CGColor(red: 0.08, green: 0.25, blue: 0.37, alpha: 0.22))
    ctx.setLineWidth(max(1.0, s * 0.012))
    for i in 0..<4 {
        let y = rightRect.minY + s * (0.07 + CGFloat(i) * 0.045)
        ctx.move(to: CGPoint(x: rightRect.minX + s * 0.035, y: y))
        ctx.addLine(to: CGPoint(x: rightRect.maxX - s * 0.035, y: y))
        ctx.strokePath()
    }
    ctx.restoreGState()

    image.unlockFocus()
    return image
}

let specs: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]

for (px, filename) in specs {
    let img = renderIcon(size: px)
    guard let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        fputs("Failed to render \(filename)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetURL.appendingPathComponent(filename))
}
