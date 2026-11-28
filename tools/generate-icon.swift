#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: generate-icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        red: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha
    )
}

func rounded(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fill(_ context: CGContext, path: CGPath, color: CGColor) {
    context.setFillColor(color)
    context.addPath(path)
    context.fillPath()
}

func shade(_ context: CGContext, path: CGPath, colors: [CGColor], from start: CGPoint, to end: CGPoint) {
    guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: nil) else { return }
    context.saveGState()
    context.addPath(path)
    context.clip()
    context.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
}

// All artwork uses a 100 × 100 canvas. The same outlines render at every icon size.
func drawMacBook(_ context: CGContext) {
    let lid = rounded(CGRect(x: 16.5, y: 34, width: 42.8, height: 30.5), radius: 3.6)
    shade(context, path: lid, colors: [color(0xf4faff), color(0x859ab0)],
          from: CGPoint(x: 18, y: 64), to: CGPoint(x: 58, y: 34))

    let bezel = rounded(CGRect(x: 18.25, y: 35.3, width: 39.3, height: 27.45), radius: 2.25)
    fill(context, path: bezel, color: color(0x091322))

    let display = rounded(CGRect(x: 19.4, y: 36.6, width: 37, height: 24.9), radius: 1.25)
    shade(context, path: display, colors: [color(0x355897), color(0x173055), color(0x101d3d)],
          from: CGPoint(x: 24, y: 62), to: CGPoint(x: 54, y: 36))

    let reflection = CGMutablePath()
    reflection.move(to: CGPoint(x: 19, y: 43))
    reflection.addCurve(to: CGPoint(x: 57, y: 54), control1: CGPoint(x: 31, y: 40), control2: CGPoint(x: 43, y: 53))
    reflection.addLine(to: CGPoint(x: 57, y: 36))
    reflection.addLine(to: CGPoint(x: 19, y: 36))
    reflection.closeSubpath()
    context.saveGState()
    context.addPath(display)
    context.clip()
    fill(context, path: reflection, color: color(0x53cfe7, alpha: 0.23))
    context.restoreGState()

    let cameraNotch = rounded(CGRect(x: 34.55, y: 59.15, width: 6.7, height: 3.2), radius: 1.0)
    fill(context, path: cameraNotch, color: color(0x091322))

    let base = CGMutablePath()
    base.move(to: CGPoint(x: 12.7, y: 34.5))
    base.addLine(to: CGPoint(x: 63.1, y: 34.5))
    base.addQuadCurve(to: CGPoint(x: 57.5, y: 29.3), control: CGPoint(x: 62.8, y: 29.3))
    base.addLine(to: CGPoint(x: 18.3, y: 29.3))
    base.addQuadCurve(to: CGPoint(x: 12.7, y: 34.5), control: CGPoint(x: 13, y: 29.3))
    base.closeSubpath()
    shade(context, path: base, colors: [color(0xeaf9ff), color(0x8da5bc)],
          from: CGPoint(x: 37.9, y: 34.5), to: CGPoint(x: 37.9, y: 29.3))
    fill(context, path: rounded(CGRect(x: 33.8, y: 32.9, width: 8.2, height: 1.6), radius: 0.8),
         color: color(0x627c95, alpha: 0.72))
}

func drawHomePod(_ context: CGContext, showMesh: Bool) {
    let bounds = CGRect(x: 67.1, y: 28.8, width: 20.1, height: 35.1)
    let outline = rounded(bounds.insetBy(dx: -0.8, dy: -0.7), radius: 8.7)
    fill(context, path: outline, color: color(0x0c1a30, alpha: 0.65))
    let body = rounded(bounds, radius: 8)
    shade(context, path: body, colors: [color(0xf5fcff), color(0xcbdce8), color(0x859db4)],
          from: CGPoint(x: 67.1, y: 57), to: CGPoint(x: 89, y: 34))

    if showMesh {
        context.saveGState()
        context.addPath(body)
        context.clip()
        context.setFillColor(color(0x284463, alpha: 0.16))
        for row in 0..<19 {
            let y = 31 + CGFloat(row) * 1.35
            let offset: CGFloat = row.isMultiple(of: 2) ? 0 : 0.72
            for column in 0..<15 {
                let x = 66.8 + offset + CGFloat(column) * 1.44
                context.fillEllipse(in: CGRect(x: x, y: y, width: 0.57, height: 0.42))
            }
        }
        context.restoreGState()
    }

    let top = CGPath(ellipseIn: CGRect(x: 68.5, y: 54.5, width: 17.3, height: 9.0), transform: nil)
    shade(context, path: top, colors: [color(0xffffff), color(0xbdcfe0)],
          from: CGPoint(x: 74, y: 64), to: CGPoint(x: 84, y: 54))
    let touchSurface = CGPath(ellipseIn: CGRect(x: 69.7, y: 55.55, width: 14.9, height: 6.8), transform: nil)
    shade(context, path: touchSurface, colors: [color(0x26334f), color(0x0e182b)],
          from: CGPoint(x: 74, y: 62), to: CGPoint(x: 80, y: 55))
    let indicator = CGPath(ellipseIn: CGRect(x: 74.15, y: 57.85, width: 5.9, height: 2.3), transform: nil)
    shade(context, path: indicator, colors: [color(0x8c79ff), color(0x5ce9f1)],
          from: CGPoint(x: 74.2, y: 59), to: CGPoint(x: 80, y: 59))
}

func renderIcon(size: Int) -> CGImage? {
    guard let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    let scale = CGFloat(size) / 100
    context.scaleBy(x: scale, y: scale)
    context.setShouldAntialias(true)

    let background = rounded(CGRect(x: 8, y: 8, width: 84, height: 84), radius: 19)
    shade(context, path: background, colors: [color(0x131b35), color(0x183c5e), color(0x17666e)],
          from: CGPoint(x: 12, y: 89), to: CGPoint(x: 89, y: 12))

    let rim = rounded(CGRect(x: 8.45, y: 8.45, width: 83.1, height: 83.1), radius: 18.55)
    context.addPath(rim)
    context.setStrokeColor(color(0xdbf9ff, alpha: 0.24))
    context.setLineWidth(0.9)
    context.strokePath()

    context.saveGState()
    context.translateBy(x: 50, y: 47)
    context.scaleBy(x: 1.12, y: 1.12)
    context.translateBy(x: -50, y: -47)
    context.setFillColor(color(0x071827, alpha: 0.22))
    context.fillEllipse(in: CGRect(x: 18, y: 23, width: 64, height: 8.1))

    // The speaker sits in front of the laptop's lower-right corner.
    context.saveGState()
    context.translateBy(x: 6, y: 4)
    drawMacBook(context)
    context.restoreGState()

    context.translateBy(x: -7.5, y: -3.5)
    drawHomePod(context, showMesh: size >= 128)
    context.restoreGState()
    return context.makeImage()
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

for (size, filename) in specs {
    let outputURL = iconsetURL.appendingPathComponent(filename)
    guard let icon = renderIcon(size: size),
          let output = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fputs("Failed to render \(filename)\n", stderr)
        exit(1)
    }
    CGImageDestinationAddImage(output, icon, nil)
    guard CGImageDestinationFinalize(output) else {
        fputs("Failed to write \(filename)\n", stderr)
        exit(1)
    }
}
