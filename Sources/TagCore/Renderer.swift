import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Draws cards and fits pictures to the tag's 240 × 280 screen.
public enum Renderer {
    public static let width = 240
    public static let height = 280
    /// The tag plays GIFs up to 1 MB.
    public static let maxGIF = 1_000_000

    // MARK: cards

    public static func png(for card: Card) -> Data {
        let rep = canvas()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        defer { NSGraphicsContext.restoreGraphicsState() }

        let W = CGFloat(width), H = CGFloat(height)
        color(card.background).setFill()
        NSRect(x: 0, y: 0, width: W, height: H).fill()
        let fg = color(card.foreground ?? Hex.contrasting(card.background))

        if let p = card.progress {
            let center = NSPoint(x: W / 2, y: H / 2), r: CGFloat = 112
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: r, startAngle: 0, endAngle: 360)
            track.lineWidth = 6
            fg.withAlphaComponent(0.18).setStroke()
            track.stroke()
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: r, startAngle: 90,
                          endAngle: 90 - 360 * CGFloat(max(0, min(1, p))), clockwise: true)
            arc.lineWidth = 8
            arc.lineCapStyle = .round
            fg.setStroke()
            arc.stroke()
        }

        // Lay the blocks out top to bottom, then centre the stack vertically.
        let inset: CGFloat = card.progress == nil ? 14 : 44
        let maxW = W - inset * 2
        var blocks: [NSAttributedString] = []
        if let s = card.symbol, !s.isEmpty {
            blocks.append(text(s, size: card.title.isEmpty ? 130 : 84, weight: .regular, color: fg))
        }
        if !card.title.isEmpty {
            blocks.append(fitted(card.title, maxWidth: maxW, maxHeight: H * 0.45, start: 46, min: 16, weight: .heavy, color: fg))
        }
        if let s = card.subtitle, !s.isEmpty {
            blocks.append(fitted(s, maxWidth: maxW, maxHeight: H * 0.22, start: 24, min: 12, weight: .semibold,
                                 color: fg.withAlphaComponent(0.78)))
        }
        let gap: CGFloat = 8
        let sizes = blocks.map { $0.boundingRect(with: NSSize(width: maxW, height: H), options: [.usesLineFragmentOrigin, .usesFontLeading]).size }
        let total = sizes.reduce(0) { $0 + ceil($1.height) } + gap * CGFloat(max(0, blocks.count - 1))
        var y = (H + total) / 2
        for (b, s) in zip(blocks, sizes) {
            y -= ceil(s.height)
            b.draw(with: NSRect(x: inset, y: y, width: maxW, height: ceil(s.height)),
                   options: [.usesLineFragmentOrigin, .usesFontLeading])
            y -= gap
        }
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    private static func text(_ s: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineBreakMode = .byWordWrapping
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let rounded = font.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? font
        return NSAttributedString(string: s, attributes: [.font: rounded, .foregroundColor: color, .paragraphStyle: p])
    }

    /// The largest size at which the text fits, without breaking a word across lines.
    private static func fitted(_ s: String, maxWidth: CGFloat, maxHeight: CGFloat, start: CGFloat, min: CGFloat,
                               weight: NSFont.Weight, color: NSColor) -> NSAttributedString {
        var size = start
        while true {
            let a = text(s, size: size, weight: weight, color: color)
            let longestWord = s.split(whereSeparator: { $0 == " " || $0 == "\n" })
                .map { text(String($0), size: size, weight: weight, color: color).size().width }.max() ?? 0
            let h = a.boundingRect(with: NSSize(width: maxWidth, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading]).height
            if (longestWord <= maxWidth && h <= maxHeight) || size <= min { return a }
            size -= 2
        }
    }

    // MARK: pictures

    public struct Prepared { public let data: Data; public let ext: String }

    /// A picture file made ready for the tag: GIFs stay animated (scaled to fit when needed),
    /// everything else becomes a 240 × 280 PNG, cropped to fill.
    public static func prepare(imageAt url: URL) throws -> Prepared {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw TagError.io("can't read \(url.lastPathComponent)")
        }
        let frames = CGImageSourceGetCount(src)
        let isGIF = (CGImageSourceGetType(src) as String?) == UTType.gif.identifier
        if isGIF && frames > 1 {
            let raw = try Data(contentsOf: url)
            if let (w, h) = pixelSize(src), w == width, h == height, raw.count <= maxGIF {
                return Prepared(data: raw, ext: "gif")
            }
            if let gif = rescaleGIF(src, frames: frames), gif.count <= maxGIF {
                return Prepared(data: gif, ext: "gif")
            }
        }
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw TagError.io("can't decode \(url.lastPathComponent)")
        }
        return Prepared(data: pngFill(cg), ext: "png")
    }

    private static func pixelSize(_ src: CGImageSource) -> (Int, Int)? {
        guard let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    private static func fillContext() -> CGContext {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    }

    private static func drawFill(_ img: CGImage, in ctx: CGContext) {
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let s = max(CGFloat(width) / CGFloat(img.width), CGFloat(height) / CGFloat(img.height))
        let w = CGFloat(img.width) * s, h = CGFloat(img.height) * s
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
    }

    static func pngFill(_ img: CGImage) -> Data {
        let ctx = fillContext()
        drawFill(img, in: ctx)
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    private static func rescaleGIF(_ src: CGImageSource, frames: Int) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frames, nil) else { return nil }
        if let props = CGImageSourceCopyProperties(src, nil) {
            CGImageDestinationSetProperties(dest, props)
        }
        for i in 0..<frames {
            guard let frame = CGImageSourceCreateImageAtIndex(src, i, nil) else { continue }
            let ctx = fillContext()
            drawFill(frame, in: ctx)
            CGImageDestinationAddImage(dest, ctx.makeImage()!, CGImageSourceCopyPropertiesAtIndex(src, i, nil))
        }
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: helpers

    private static func canvas() -> NSBitmapImageRep {
        NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                         bytesPerRow: 0, bitsPerPixel: 0)!
    }

    public static func color(_ hex: String) -> NSColor {
        let (r, g, b) = Hex.rgb(hex)
        return NSColor(deviceRed: r, green: g, blue: b, alpha: 1)
    }
}
