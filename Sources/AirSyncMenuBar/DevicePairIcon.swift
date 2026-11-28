import AppKit

@MainActor
enum DevicePairIcon {
    private static let idle = makeImage(homePodSymbol: "homepod")
    private static let running = makeImage(homePodSymbol: "homepod.fill")

    static func image(isRunning: Bool) -> NSImage {
        isRunning ? running : idle
    }

    private static func makeImage(homePodSymbol: String) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let mac = NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        let homePod = NSImage(systemSymbolName: homePodSymbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)

        let size = NSSize(width: 24, height: 18)
        let homePodFrame = homePod.map { frame(for: $0, in: NSRect(x: 14.8, y: 1, width: 8.5, height: 13)) }
        let image = NSImage(size: size, flipped: false) { _ in
            if let mac {
                NSGraphicsContext.saveGraphicsState()
                if let homePodFrame {
                    // Clear the laptop behind the speaker so the two template shapes stay legible.
                    let clip = NSBezierPath(rect: NSRect(origin: .zero, size: size))
                    clip.append(NSBezierPath(roundedRect: homePodFrame.insetBy(dx: -0.6, dy: -0.5),
                                             xRadius: 3.2, yRadius: 2.8))
                    clip.windingRule = .evenOdd
                    clip.addClip()
                }
                mac.draw(in: frame(for: mac, in: NSRect(x: 0, y: 3, width: 19, height: 14)))
                NSGraphicsContext.restoreGraphicsState()
            }
            if let homePod, let homePodFrame {
                homePod.draw(in: homePodFrame)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func frame(for image: NSImage, in bounds: NSRect) -> NSRect {
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        return NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }
}
