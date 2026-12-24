import AppKit

@MainActor
enum DevicePairIcon {
    private static let idle = makeImage(isRunning: false)
    private static let running = makeImage(isRunning: true)

    static func image(isRunning: Bool) -> NSImage {
        isRunning ? running : idle
    }

    /// Monochrome counterpart to Resources/AirSync.svg at menu-bar scale.
    /// Use a solid speaker for active playback and an outline while idle.
    private static func makeImage(isRunning: Bool) -> NSImage {
        let size = NSSize(width: 24, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.setStrokeColor(CGColor(gray: 0, alpha: 1))

            // Round only the upper corners. The screen meets the hinge at right angles.
            let lid = CGMutablePath()
            lid.move(to: CGPoint(x: 1.5, y: 5))
            lid.addLine(to: CGPoint(x: 1.5, y: 14.5))
            lid.addQuadCurve(to: CGPoint(x: 3, y: 16), control: CGPoint(x: 1.5, y: 16))
            lid.addLine(to: CGPoint(x: 16.5, y: 16))
            lid.addQuadCurve(to: CGPoint(x: 18, y: 14.5), control: CGPoint(x: 18, y: 16))
            lid.addLine(to: CGPoint(x: 18, y: 5))
            lid.closeSubpath()
            context.addPath(lid)
            context.addRect(CGRect(x: 2.75, y: 5.5, width: 14, height: 9.25))
            context.fillPath(using: .evenOdd)
            context.move(to: CGPoint(x: 0, y: 5.5))
            context.addLine(to: CGPoint(x: 19.5, y: 5.5))
            context.addQuadCurve(to: CGPoint(x: 17.5, y: 4), control: CGPoint(x: 19.5, y: 4))
            context.addLine(to: CGPoint(x: 2, y: 4))
            context.addQuadCurve(to: CGPoint(x: 0, y: 5.5), control: CGPoint(x: 0, y: 4))
            context.fillPath()

            let pod = CGPath(roundedRect: CGRect(x: 14.5, y: 1.75, width: 8.5, height: 10.5),
                             cornerWidth: 3.25, cornerHeight: 3, transform: nil)
            // Knock out the overlap so the template stays legible on either menu bar tint.
            context.setBlendMode(.clear)
            context.setLineWidth(3.5)
            context.addPath(pod)
            context.drawPath(using: .fillStroke)
            context.setBlendMode(.normal)
            context.setLineWidth(1.25)
            context.addPath(pod)
            context.drawPath(using: isRunning ? .fillStroke : .stroke)
            context.setLineCap(.round)
            context.setLineWidth(1)
            if isRunning { context.setBlendMode(.clear) }
            context.move(to: CGPoint(x: 17, y: 10.25))
            context.addLine(to: CGPoint(x: 20.5, y: 10.25))
            context.strokePath()
            return true
        }
        image.isTemplate = true
        return image
    }
}
