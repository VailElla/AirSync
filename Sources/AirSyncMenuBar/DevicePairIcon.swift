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

        let image = NSImage(size: NSSize(width: 26, height: 18), flipped: false) { _ in
            if let mac {
                draw(mac, in: NSRect(x: 0, y: 2, width: 16.5, height: 14))
            }
            if let homePod {
                draw(homePod, in: NSRect(x: 18, y: 2, width: 8, height: 14))
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func draw(_ image: NSImage, in bounds: NSRect) {
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                              width: size.width, height: size.height))
    }
}
