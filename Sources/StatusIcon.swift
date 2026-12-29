import AppKit

enum BarIconState: Equatable {
    case stopped
    case idle
    case loaded
    case busy
}

enum StatusIcon {
    static func makeImage(for state: BarIconState) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let symbolName: String
            let symbolAlpha: CGFloat
            let dotColor: NSColor?

            switch state {
            case .stopped:
                symbolName = "cpu"
                symbolAlpha = 0.42
                dotColor = .systemRed.withAlphaComponent(0.9)
            case .idle:
                symbolName = "cpu"
                symbolAlpha = 0.95
                dotColor = nil
            case .loaded:
                symbolName = "cpu.fill"
                symbolAlpha = 0.95
                dotColor = .systemGreen
            case .busy:
                symbolName = "cpu"
                symbolAlpha = 0.9
                dotColor = .systemOrange
            }

            let config = NSImage.SymbolConfiguration(pointSize: 14.5, weight: .medium)
            guard let baseSymbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Ollama")?
                .withSymbolConfiguration(config)
            else {
                return false
            }

            // Draw tinted monochrome glyph matching current menu bar appearance.
            let tinted = NSImage(size: baseSymbol.size, flipped: false) { glyphRect in
                baseSymbol.draw(in: glyphRect)
                NSColor.labelColor.withAlphaComponent(symbolAlpha).set()
                glyphRect.fill(using: .sourceAtop)
                return true
            }

            let glyphSize = tinted.size
            let glyphOrigin = NSPoint(
                x: floor((rect.width - glyphSize.width) / 2.0) - 1.0,
                y: floor((rect.height - glyphSize.height) / 2.0)
            )
            tinted.draw(in: NSRect(origin: glyphOrigin, size: glyphSize))

            if let dotColor {
                let dotDiameter: CGFloat = 6.0
                let haloDiameter: CGFloat = dotDiameter + 2.5
                let dotCenter = NSPoint(x: rect.maxX - 4.0, y: 4.5)

                if let ctx = NSGraphicsContext.current?.cgContext {
                    ctx.saveGState()
                    ctx.setBlendMode(.clear)
                    let haloRect = NSRect(
                        x: dotCenter.x - haloDiameter / 2.0,
                        y: dotCenter.y - haloDiameter / 2.0,
                        width: haloDiameter,
                        height: haloDiameter
                    )
                    ctx.fillEllipse(in: haloRect)
                    ctx.restoreGState()
                }

                let dotRect = NSRect(
                    x: dotCenter.x - dotDiameter / 2.0,
                    y: dotCenter.y - dotDiameter / 2.0,
                    width: dotDiameter,
                    height: dotDiameter
                )
                dotColor.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }

            return true
        }
        image.isTemplate = false
        return image
    }
}
