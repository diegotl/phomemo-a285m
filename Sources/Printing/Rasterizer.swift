import Foundation
import AppKit
import CoreGraphics
import PDFKit

enum RasterError: Error, CustomStringConvertible {
    case cannotCreateContext
    case cannotLoadImage(String)
    case cannotLoadPDF(String)
    case emptyInput

    var description: String {
        switch self {
        case .cannotCreateContext: return "Could not create a bitmap context."
        case .cannotLoadImage(let p): return "Could not load image: \(p)"
        case .cannotLoadPDF(let p): return "Could not load PDF: \(p)"
        case .emptyInput: return "Input is empty."
        }
    }
}

enum Rasterizer {
    /// Printer resolution: one point (1/72 inch) is dpi/72 pixels.
    static let scale: CGFloat = CGFloat(A285MProtocol.dpi / 72.0)

    // MARK: - Public

    static func text(
        _ text: String,
        widthDots: Int,
        fontSize: CGFloat = 11,
        marginDots: Int = 16
    ) throws -> RasterImage {
        let usableWidthDots = max(1, widthDots - 2 * marginDots)
        let usableWidthPoints = CGFloat(usableWidthDots) / scale

        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)

        let bounding = attributed.boundingRect(
            with: NSSize(width: usableWidthPoints, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        let contentHeightDots = Int(ceil(bounding.height * scale))
        let heightDots = max(1, contentHeightDots + 2 * marginDots)

        let ctx = try makeContext(width: widthDots, height: heightDots)
        fillWhite(ctx, width: widthDots, height: heightDots)

        ctx.saveGState()
        // Flip to a top-left origin, then switch to point units.
        ctx.translateBy(x: 0, y: CGFloat(heightDots))
        ctx.scaleBy(x: 1, y: -1)
        ctx.scaleBy(x: scale, y: scale)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)

        let marginPoints = CGFloat(marginDots) / scale
        let drawRect = NSRect(
            x: marginPoints,
            y: marginPoints,
            width: usableWidthPoints,
            height: CGFloat(heightDots) / scale
        )
        attributed.draw(
            with: drawRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()

        return try monochrome(ctx, width: widthDots, height: heightDots, dither: false)
    }

    static func image(
        at url: URL,
        widthDots: Int,
        contentWidthDots: Int? = nil,
        contentHeightDots: Int? = nil,
        dither: Bool = false
    ) throws -> RasterImage {
        guard let image = NSImage(contentsOf: url) else {
            throw RasterError.cannotLoadImage(url.path)
        }

        var proposed = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            throw RasterError.cannotLoadImage(url.path)
        }

        // The printed content box. If no size was requested, fill the paper
        // width and preserve the source aspect ratio.
        let boxWidth = max(1, contentWidthDots ?? widthDots)
        let defaultHeight = Int(
            (CGFloat(cg.height) * CGFloat(boxWidth) / CGFloat(cg.width)).rounded()
        )
        let boxHeight = max(1, contentHeightDots ?? defaultHeight)

        // Fit the image inside the box, preserving aspect ratio.
        let scaleFactor = min(
            CGFloat(boxWidth) / CGFloat(cg.width),
            CGFloat(boxHeight) / CGFloat(cg.height)
        )
        let drawWidth = max(1, Int((CGFloat(cg.width) * scaleFactor).rounded()))
        let drawHeight = max(1, Int((CGFloat(cg.height) * scaleFactor).rounded()))

        let x = max(0, (widthDots - drawWidth) / 2)
        let y = max(0, (boxHeight - drawHeight) / 2)

        let ctx = try makeContext(width: widthDots, height: boxHeight)
        fillWhite(ctx, width: widthDots, height: boxHeight)

        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(boxHeight))
        ctx.scaleBy(x: 1, y: -1)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        image.draw(
            in: NSRect(x: x, y: y, width: drawWidth, height: drawHeight),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: nil
        )
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()

        return try monochrome(ctx, width: widthDots, height: boxHeight, dither: dither)
    }

    static func pdfPages(
        at url: URL,
        widthDots: Int,
        dither: Bool = false
    ) throws -> [RasterImage] {
        guard let document = PDFDocument(url: url) else {
            throw RasterError.cannotLoadPDF(url.path)
        }
        guard document.pageCount > 0 else {
            throw RasterError.emptyInput
        }

        var pages: [RasterImage] = []
        pages.reserveCapacity(document.pageCount)

        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let pageWidth = max(1.0, bounds.width)
            let scaleFactor = CGFloat(widthDots) / pageWidth
            let heightDots = max(1, Int((bounds.height * scaleFactor).rounded()))

            let ctx = try makeContext(width: widthDots, height: heightDots)
            fillWhite(ctx, width: widthDots, height: heightDots)

            let thumbnail = page.thumbnail(
                of: NSSize(width: widthDots, height: heightDots),
                for: .mediaBox
            )

            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(heightDots))
            ctx.scaleBy(x: 1, y: -1)

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            thumbnail.draw(
                in: NSRect(x: 0, y: 0, width: widthDots, height: heightDots),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()

            pages.append(try monochrome(ctx, width: widthDots, height: heightDots, dither: dither))
        }

        if pages.isEmpty {
            throw RasterError.emptyInput
        }
        return pages
    }

    // MARK: - Bitmap helpers

    private static func makeContext(width: Int, height: Int) throws -> CGContext {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw RasterError.cannotCreateContext
        }
        ctx.interpolationQuality = .high
        return ctx
    }

    private static func fillWhite(_ ctx: CGContext, width: Int, height: Int) {
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func monochrome(
        _ ctx: CGContext,
        width: Int,
        height: Int,
        dither: Bool
    ) throws -> RasterImage {
        guard let base = ctx.data else {
            throw RasterError.cannotCreateContext
        }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let rowBytes = ctx.bytesPerRow
        let bpl = (width + 7) / 8
        var bytes = [UInt8](repeating: 0, count: bpl * height)

        if dither {
            var gray = [Float](repeating: 255, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    let p = pixels + y * rowBytes + x * 4
                    let r = Float(p[0])
                    let g = Float(p[1])
                    let b = Float(p[2])
                    let a = Float(p[3]) / 255.0
                    let lum = (0.299 * r + 0.587 * g + 0.114 * b) * a + 255.0 * (1.0 - a)
                    gray[y * width + x] = lum
                }
            }

            // Floyd–Steinberg.
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * width + x
                    let old = gray[i]
                    let new: Float = old < 128 ? 0 : 255
                    let err = old - new
                    gray[i] = new
                    if new < 128 {
                        bytes[y * bpl + x / 8] |= 0x80 >> (x % 8)
                    }
                    if x + 1 < width { gray[i + 1] += err * 7 / 16 }
                    if y + 1 < height {
                        if x > 0 { gray[i + width - 1] += err * 3 / 16 }
                        gray[i + width] += err * 5 / 16
                        if x + 1 < width { gray[i + width + 1] += err * 1 / 16 }
                    }
                }
            }
        } else {
            for y in 0..<height {
                for x in 0..<width {
                    let p = pixels + y * rowBytes + x * 4
                    let r = Float(p[0])
                    let g = Float(p[1])
                    let b = Float(p[2])
                    let a = Float(p[3]) / 255.0
                    let lum = (0.299 * r + 0.587 * g + 0.114 * b) * a + 255.0 * (1.0 - a)
                    if lum < 128 {
                        bytes[y * bpl + x / 8] |= 0x80 >> (x % 8)
                    }
                }
            }
        }

        return RasterImage(
            width: width,
            height: height,
            bytesPerLine: bpl,
            data: Data(bytes)
        )
    }

    // MARK: - Preview / debugging

    /// Writes a 1-bit PNG of the raster. Useful to check orientation before
    /// wasting paper.
    static func writePreview(_ image: RasterImage, to url: URL) throws {
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let base = ctx.data else {
            throw RasterError.cannotCreateContext
        }
        let pixels = base.assumingMemoryBound(to: UInt8.self)

        for y in 0..<image.height {
            for x in 0..<image.width {
                let byte = image.data[y * image.bytesPerLine + x / 8]
                let isBlack = (byte & (0x80 >> (x % 8))) != 0
                pixels[y * image.width + x] = isBlack ? 0 : 255
            }
        }

        guard let cgImage = ctx.makeImage() else {
            throw RasterError.cannotCreateContext
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw RasterError.cannotCreateContext
        }
        try png.write(to: url)
    }
}
