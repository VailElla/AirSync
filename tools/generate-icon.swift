#!/usr/bin/env swift
import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: generate-icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}
let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
let artwork = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../Resources/AirSync.svg").standardizedFileURL
guard let image = NSImage(contentsOf: artwork), image.size.width > 0, image.size.width == image.size.height else {
    fputs("Cannot read square SVG at \(artwork.path)\n", stderr)
    exit(1)
}
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func bitmap(_ size: Int) -> CGContext? {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
              space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
}

// Render the fine knit once at 3×, then low-pass for the small Dock and Finder variants.
let scale = 3072
guard let large = bitmap(scale) else { fatalError("Cannot allocate AppIcon bitmap") }
image.cacheMode = .never
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(cgContext: large, flipped: false)
image.draw(in: CGRect(x: 0, y: 0, width: scale, height: scale), from: .zero, operation: .copy, fraction: 1)
NSGraphicsContext.restoreGraphicsState()
guard let original = large.makeImage() else { fatalError("Unable to draw AppIcon SVG") }

func renderIcon(size: Int) -> CGImage? {
    guard let c = bitmap(size) else { return nil }
    c.interpolationQuality = .high
    c.draw(original, in: CGRect(x: 0, y: 0, width: size, height: size))
    return c.makeImage()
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
