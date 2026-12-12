import Foundation

@_silgen_name("a285m_lzo_init")
private func a285m_lzo_init() -> Int32

@_silgen_name("a285m_lzo_compress")
private func a285m_lzo_compress(
    _ src: UnsafePointer<UInt8>,
    _ srcLen: Int,
    _ dst: UnsafeMutablePointer<UInt8>,
    _ dstLen: UnsafeMutablePointer<Int>
) -> Int32

enum PaperMode: String {
    case roll
    case sheet
}

struct PrintOptions {
    var density: UInt8 = 0          // official UI level: 0, 1, 2, 3, 4, 13
    var paper: PaperMode = .roll
    var feedLines: UInt8 = 0x02
    var sheetHeightDots: Int = A285MProtocol.a4HeightDots
    var compress: Bool = true
}

struct RasterImage {
    let width: Int
    let height: Int
    let bytesPerLine: Int
    let data: Data

    static func stacked(_ images: [RasterImage]) -> RasterImage {
        guard let first = images.first else {
            return RasterImage(width: 1, height: 1, bytesPerLine: 1, data: Data([0]))
        }
        var data = Data()
        var height = 0
        for image in images {
            data.append(image.data)
            height += image.height
        }
        return RasterImage(
            width: first.width,
            height: height,
            bytesPerLine: first.bytesPerLine,
            data: data
        )
    }

    func padded(toHeight newHeight: Int) -> RasterImage {
        guard newHeight > height else { return self }
        let blank = Data(repeating: 0, count: bytesPerLine * (newHeight - height))
        return RasterImage(
            width: width,
            height: newHeight,
            bytesPerLine: bytesPerLine,
            data: data + blank
        )
    }
}

enum A285MProtocol {
    /// The print head places 8 dots per mm (203.2 DPI). The vendor spec says
    /// 300 DPI, but a calibration print measured 8 dots/mm on the tested unit.
    static let dpi = 203.2
    static let dotsPerMM = dpi / 25.4
    /// A4 height (297 mm) in dots.
    static let a4HeightDots = 2376
    private static let lzoReady: Bool = {
        a285m_lzo_init() == 0
    }()

    static func widthDots(mm: Double) -> Int {
        max(1, Int((mm * dotsPerMM).rounded()))
    }

    /// Official density sequence from the Android SDK's T0() command builder.
    /// - Levels 0,1,2,3,13 map directly; level 3 sends density 4.
    /// - Level 4 sends density 4 plus `1F 11 37 96` (150).
    /// - Other raw values are sent as-is with the standard `1F 11 37 100`.
    static func densityCommands(level: UInt8) -> Data {
        var d = Data()
        let value: UInt8
        let heat: UInt8
        switch level {
        case 0:
            value = 0
            heat = 100
        case 1:
            value = 1
            heat = 100
        case 2:
            value = 2
            heat = 100
        case 3:
            value = 4
            heat = 100
        case 4:
            value = 4
            heat = 150
        case 13:
            value = 13
            heat = 100
        default:
            value = level & 0x0F
            heat = 100
        }
        d.append(contentsOf: [0x1F, 0x11, 0x02, value])
        d.append(contentsOf: [0x1F, 0x11, 0x37, heat])
        return d
    }

    /// LZO1X-1 output in the format used by the official Android SDK:
    /// two-byte little-endian compressed length, a zero byte, then the data.
    private static func lzoBlock(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data([0, 0, 0]) }
        precondition(lzoReady, "LZO initialization failed")

        let maxOut = data.count + data.count / 16 + 64 + 3
        var output = [UInt8](repeating: 0, count: maxOut)
        var outputLength = maxOut

        let result = data.withUnsafeBytes { raw -> Int32 in
            output.withUnsafeMutableBufferPointer { dst in
                a285m_lzo_compress(
                    raw.bindMemory(to: UInt8.self).baseAddress!,
                    data.count,
                    dst.baseAddress!,
                    &outputLength
                )
            }
        }
        precondition(result == 0, "LZO compression failed with code \(result)")

        var block = Data()
        block.append(UInt8(outputLength & 0xFF))
        block.append(UInt8((outputLength >> 8) & 0xFF))
        block.append(0)
        block.append(contentsOf: output[0..<outputLength])
        return block
    }

    /// Header sent once per page before the raster data.
    static func header(options: PrintOptions) -> Data {
        var d = Data()

        // ESC @ — reset the printer.
        d.append(contentsOf: [0x1B, 0x40])

        // App's model init (does not change the 203 DPI resolution). Observed in the official app's command table.
        d.append(contentsOf: [0x1F, 0x11, 0x8C, 0x04])

        // Continuous media. Sheets also use this in the reference M832 driver;
        // the difference is padding and feed, not the media command.
        d.append(contentsOf: [0x1F, 0x11, 0x0B])

        // Official density sequence (1F 11 02 xx + 1F 11 37 xx).
        d.append(densityCommands(level: options.density))

        // 1F 11 35 01 = compressed raster, 1F 11 35 00 = raw.
        d.append(contentsOf: [0x1F, 0x11, 0x35, options.compress ? 0x01 : 0x00])

        return d
    }

    /// Raw raster in 256-row bands.
    static func rawRasterCommands(_ image: RasterImage) -> Data {
        var d = Data()
        let bpl = image.bytesPerLine
        var line = 0

        while line < image.height {
            let lines = min(256, image.height - line)

            d.append(contentsOf: [0x1D, 0x76, 0x30, 0x00]) // GS v 0, normal
            d.append(UInt8(bpl & 0xFF))
            d.append(UInt8((bpl >> 8) & 0xFF))
            d.append(UInt8(lines & 0xFF))
            d.append(UInt8((lines >> 8) & 0xFF))

            let start = line * bpl
            let end = start + lines * bpl
            d.append(image.data.subdata(in: start..<end))

            line += lines
        }

        return d
    }

    /// Compressed raster: one GS v 0 header for the whole page, then
    /// 4096-byte raster chunks compressed with LZO1X-1.
    static func compressedRasterCommands(_ image: RasterImage) -> Data {
        var d = Data()
        let bpl = image.bytesPerLine

        d.append(contentsOf: [0x1D, 0x76, 0x30, 0x00])
        d.append(UInt8(bpl & 0xFF))
        d.append(UInt8((bpl >> 8) & 0xFF))
        d.append(UInt8(image.height & 0xFF))
        d.append(UInt8((image.height >> 8) & 0xFF))

        var offset = 0
        while offset < image.data.count {
            let end = min(offset + 4096, image.data.count)
            d.append(lzoBlock(image.data.subdata(in: offset..<end)))
            offset = end
        }

        return d
    }

    static func rasterCommands(_ image: RasterImage, compress: Bool) -> Data {
        compress ? compressedRasterCommands(image) : rawRasterCommands(image)
    }

    /// A calibration strip split into a header, one block per density level, and a tail.
    static func densityTestBlocks(
        header: RasterImage,
        lines: [(UInt8, RasterImage)],
        options: PrintOptions
    ) -> [Data] {
        var blocks: [Data] = []

        var head = Data()
        head.append(self.header(options: options))
        head.append(rawRasterCommands(header))
        blocks.append(head)

        for (level, image) in lines {
            var block = Data()
            block.append(densityCommands(level: level))
            block.append(rawRasterCommands(image))
            blocks.append(block)
        }

        var tail = Data()
        tail.append(contentsOf: [0x1B, 0x64, 0x02])
        tail.append(contentsOf: [0x1F, 0x11, 0x11])
        blocks.append(tail)

        return blocks
    }

    /// Full print job for one or more pages. The job header is sent once;
    /// subsequent pages only add a raster block and feed. Sending ESC @ before
    /// every page would reset the printer mid-job on multi-page documents.
    static func job(pages: [RasterImage], options: PrintOptions) -> Data {
        var d = Data()
        d.append(header(options: options))

        for page in pages {
            var image = page
            if options.paper == .sheet {
                image = image.padded(toHeight: max(options.sheetHeightDots, image.height))
            }

            d.append(rasterCommands(image, compress: options.compress))

            if options.paper == .roll {
                d.append(contentsOf: [0x1B, 0x64, 0x01])
            }
        }

        if options.paper == .roll {
            d.append(contentsOf: [0x1B, 0x64, options.feedLines])
        }

        // Status query. The printer replies on FF03.
        d.append(contentsOf: [0x1F, 0x11, 0x11])

        return d
    }
}
