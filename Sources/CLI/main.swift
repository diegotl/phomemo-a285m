import Foundation
import Darwin

struct CLIOptions {
    var command = "print"

    var text: String?
    var file: String?
    var pdf: String?
    var image: String?

    var output: String?
    var preview: String?

    var widthMM: Double = 210
    var minBatteryPercent = 10
    var compress = true
    var officialDensity = false
    var imageWidthMM: Double?
    var imageHeightMM: Double?
    var density: UInt8 = 0
    var minDensity = 0
    var maxDensity = 15
    var sentence = "The quick brown fox jumps over the lazy dog."
    var paper: PaperMode = .roll
    var sheetHeightDots: Int = A285MProtocol.a4HeightDots
    var feedLines: UInt8 = 2
    var dither = false
    var dryRun = false

    var device = "A285M"
    var chunk = 180
    var writeWithResponse = true
    var waitAfterSend: Double = 30
    var timeout: Double = 600
    var scanDuration: Double = 5
    var verbose = false

    var fontSize: Double = 11
    var marginDots = 16

    var help = false
}

enum CLIError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self {
        case .message(let m): return m
        }
    }
}

func usage() -> String {
    """
    a285m — print to a Phomemo A285M thermal printer over Bluetooth LE

    USAGE
      a285m scan
      a285m status
      a285m density-test
      a285m print --text "Hello"
      a285m print --file notes.txt
      a285m print --pdf invoice.pdf
      a285m print --image photo.jpg
      a285m print -                       # read text from stdin
      a285m daemon                        # CUPS Bluetooth bridge

    OPTIONS
      --width-mm N        Paper width in mm (default 210, A4)
      --min-battery N     Refuse to print below N% battery (default 10; 0 disables)
      --image-width-mm N  Printed image width in mm (default: paper width)
      --image-height-mm N Printed image height in mm (default: preserve aspect)
      --density LEVEL     default, light, medium, heavy/strong, veryheavy,
                          special, or raw 0...15 (default 0)
      --no-compress       Disable LZO compressed raster (1F 11 35 01)
      --official          Density-test levels 0,1,2,3,4,13 (official SDK)
      --min-density N     First level for density-test (default 0)
      --max-density N     Last level for density-test (default 15)
      --sentence TEXT     Sentence repeated in density-test
      --paper MODE        roll or sheet (default roll)
      --sheet-height N    Sheet height in dots for sheet mode (default 2376 = A4)
      --feed N            Extra feed lines at end of roll job (default 2)
      --dither            Floyd–Steinberg dithering for images/PDFs
      --dry-run           Build the job but do not connect to the printer
      -o, --output PATH   Output file for --dry-run (default a285m-job.bin)
      --preview PATH      Write a PNG preview of the first page
      --device NAME       BLE name to match (default A285M)
      --chunk N           BLE bytes per write (default 180; max 182)
      --write-command     Use Write Command instead of Write Request
                          (faster, but can overflow large jobs; not recommended)
      --wait N            Seconds to wait for the motor-stop event after sending
                          (default 30)
      --timeout N         Overall BLE timeout in seconds (default 600)
      --scan-duration N   Seconds to scan in scan mode (default 5)
      --font-size N       Text font size in points (default 11)
      --margin N          Text margin in dots (default 16)
      -v, --verbose       Print BLE progress and status notifications
      -h, --help          Show this help

    NOTES
      The A285M is an A4-width printer. The default 210 mm fills the A4 print
      head; use a smaller --width-mm only for narrow media.

      For the CUPS driver, run `a285m daemon` in the user session (installed
      as a LaunchAgent) and add the queue with cups/install.sh.
    """
}

func parseArguments(_ args: [String]) throws -> CLIOptions {
    var options = CLIOptions()
    var index = 0

    func requireValue(_ flag: String) throws -> String {
        index += 1
        guard index < args.count else {
            throw CLIError.message("Missing value for \(flag)")
        }
        return args[index]
    }

    while index < args.count {
        let arg = args[index]

        switch arg {
        case "scan":
            options.command = "scan"
        case "status":
            options.command = "status"
        case "print":
            options.command = "print"
        case "density-test":
            options.command = "density-test"
        case "-h", "--help":
            options.help = true
        case "--text":
            options.text = try requireValue(arg)
        case "--file":
            options.file = try requireValue(arg)
        case "--pdf":
            options.pdf = try requireValue(arg)
        case "--image":
            options.image = try requireValue(arg)
        case "-o", "--output":
            options.output = try requireValue(arg)
        case "--preview":
            options.preview = try requireValue(arg)
        case "--width-mm":
            let raw = try requireValue(arg)
            guard let value = Double(raw), value > 0 else {
                throw CLIError.message("Invalid --width-mm: \(raw)")
            }
            options.widthMM = value
        case "--min-battery":
            let raw = try requireValue(arg)
            guard let value = Int(raw), (0...100).contains(value) else {
                throw CLIError.message("Invalid --min-battery: \(raw) (expected 0...100)")
            }
            options.minBatteryPercent = value
        case "--image-width-mm":
            let raw = try requireValue(arg)
            guard let value = Double(raw), value > 0 else {
                throw CLIError.message("Invalid --image-width-mm: \(raw)")
            }
            options.imageWidthMM = value
        case "--image-height-mm":
            let raw = try requireValue(arg)
            guard let value = Double(raw), value > 0 else {
                throw CLIError.message("Invalid --image-height-mm: \(raw)")
            }
            options.imageHeightMM = value
        case "--official":
            options.officialDensity = true
        case "--min-density":
            let raw = try requireValue(arg)
            guard let value = Int(raw), (0...15).contains(value) else {
                throw CLIError.message("Invalid --min-density: \(raw) (expected 0...15)")
            }
            options.minDensity = value
        case "--max-density":
            let raw = try requireValue(arg)
            guard let value = Int(raw), (0...15).contains(value) else {
                throw CLIError.message("Invalid --max-density: \(raw) (expected 0...15)")
            }
            options.maxDensity = value
        case "--sentence":
            options.sentence = try requireValue(arg)
        case "--density":
            let raw = try requireValue(arg).lowercased()
            if let value = Int(raw), (0...15).contains(value) {
                options.density = UInt8(value)
            } else {
                switch raw {
                case "default", "normal":
                    options.density = 0
                case "light", "fine":
                    options.density = 1
                case "medium":
                    options.density = 2
                case "heavy", "strong", "dark", "thick":
                    options.density = 3
                case "veryheavy", "very-heavy", "max":
                    options.density = 4
                case "special", "specific":
                    options.density = 13
                default:
                    throw CLIError.message("Invalid --density: \(raw) (expected default, light, medium, heavy, veryheavy, special, or 0...15)")
                }
            }
        case "--paper":
            let raw = try requireValue(arg).lowercased()
            guard let mode = PaperMode(rawValue: raw) else {
                throw CLIError.message("Invalid --paper: \(raw) (expected roll or sheet)")
            }
            options.paper = mode
        case "--sheet-height":
            let raw = try requireValue(arg)
            guard let value = Int(raw), value > 0 else {
                throw CLIError.message("Invalid --sheet-height: \(raw)")
            }
            options.sheetHeightDots = value
        case "--feed":
            let raw = try requireValue(arg)
            guard let value = Int(raw), (0...255).contains(value) else {
                throw CLIError.message("Invalid --feed: \(raw)")
            }
            options.feedLines = UInt8(value)
        case "--write-command":
            options.writeWithResponse = false
        case "--no-compress":
            options.compress = false
        case "--dither":
            options.dither = true
        case "--dry-run":
            options.dryRun = true
        case "--device":
            options.device = try requireValue(arg)
        case "--chunk":
            let raw = try requireValue(arg)
            guard let value = Int(raw), value >= 0 else {
                throw CLIError.message("Invalid --chunk: \(raw)")
            }
            options.chunk = value
        case "--wait":
            let raw = try requireValue(arg)
            guard let value = Double(raw), value >= 0 else {
                throw CLIError.message("Invalid --wait: \(raw)")
            }
            options.waitAfterSend = value
        case "--timeout":
            let raw = try requireValue(arg)
            guard let value = Double(raw), value > 0 else {
                throw CLIError.message("Invalid --timeout: \(raw)")
            }
            options.timeout = value
        case "--scan-duration":
            let raw = try requireValue(arg)
            guard let value = Double(raw), value > 0 else {
                throw CLIError.message("Invalid --scan-duration: \(raw)")
            }
            options.scanDuration = value
        case "--font-size":
            let raw = try requireValue(arg)
            guard let value = Double(raw), value > 0 else {
                throw CLIError.message("Invalid --font-size: \(raw)")
            }
            options.fontSize = value
        case "--margin":
            let raw = try requireValue(arg)
            guard let value = Int(raw), value >= 0 else {
                throw CLIError.message("Invalid --margin: \(raw)")
            }
            options.marginDots = value
        case "-v", "--verbose":
            options.verbose = true
        case "-":
            options.file = "-"
        default:
            if arg.hasPrefix("-") {
                throw CLIError.message("Unknown option: \(arg)")
            }
            throw CLIError.message("Unknown command: \(arg)")
        }

        index += 1
    }

    let inputs = [options.text, options.file, options.pdf, options.image]
        .compactMap { $0 }
        .count
    if inputs > 1 {
        throw CLIError.message("Use only one of --text, --file, --pdf, --image.")
    }

    return options
}

func readStdin() throws -> String {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    if let string = String(data: data, encoding: .utf8) {
        return string
    }
    if let string = String(data: data, encoding: .isoLatin1) {
        return string
    }
    throw CLIError.message("Could not decode stdin as text.")
}

func loadPages(options: CLIOptions) throws -> [RasterImage] {
    let widthDots = A285MProtocol.widthDots(mm: options.widthMM)

    if let pdf = options.pdf {
        return try Rasterizer.pdfPages(
            at: URL(fileURLWithPath: pdf),
            widthDots: widthDots,
            dither: options.dither
        )
    }

    if let image = options.image {
        let contentWidth = options.imageWidthMM.map { A285MProtocol.widthDots(mm: $0) }
        let contentHeight = options.imageHeightMM.map { A285MProtocol.widthDots(mm: $0) }
        return [
            try Rasterizer.image(
                at: URL(fileURLWithPath: image),
                widthDots: widthDots,
                contentWidthDots: contentWidth,
                contentHeightDots: contentHeight,
                dither: options.dither
            )
        ]
    }

    let text: String
    if let direct = options.text {
        text = direct
    } else if let file = options.file {
        if file == "-" {
            text = try readStdin()
        } else {
            text = try String(contentsOfFile: file, encoding: .utf8)
        }
    } else if isatty(STDIN_FILENO) == 0 {
        text = try readStdin()
    } else {
        throw CLIError.message("No input. Use --text, --file, --pdf, --image, or pipe text on stdin.")
    }

    return [
        try Rasterizer.text(
            text,
            widthDots: widthDots,
            fontSize: CGFloat(options.fontSize),
            marginDots: options.marginDots
        )
    ]
}

func run() throws {
    let rawArguments = Array(CommandLine.arguments.dropFirst())

    // These commands are invoked before normal CLI parsing: the CUPS backend
    // receives positional arguments from the scheduler, not flags.
    if rawArguments.first == "cups" {
        try runCupsBackend(arguments: Array(rawArguments.dropFirst()))
        return
    }
    if rawArguments.first == "daemon" {
        try runDaemon(arguments: Array(rawArguments.dropFirst()))
        return
    }

    let options = try parseArguments(rawArguments)

    if options.help {
        print(usage())
        return
    }

    if options.command == "scan" {
        let scanner = BLEPrinter(
            mode: .scan,
            deviceName: "",
            payloads: [],
            chunkSize: 0,
            writeWithResponse: true,
            waitAfterSend: 0,
            scanDuration: options.scanDuration,
            timeout: options.scanDuration + 5,
            verbose: options.verbose
        )
        try scanner.run()
        return
    }

    if options.command == "status" {
        try runStatus(options: options)
        return
    }

    if options.command == "density-test" {
        try runDensityTest(options: options)
        return
    }

    let pages = try loadPages(options: options)

    let printOptions = PrintOptions(
        density: options.density,
        paper: options.paper,
        feedLines: options.feedLines,
        sheetHeightDots: options.sheetHeightDots,
        compress: options.compress
    )

    let job = A285MProtocol.job(pages: pages, options: printOptions)
    let totalPixels = pages.reduce(0) { $0 + $1.width * $1.height }

    try sendJob(
        [job],
        options: options,
        preview: pages[0],
        pageCount: pages.count,
        rasterDots: totalPixels
    )
}

func sendJob(
    _ blocks: [Data],
    options: CLIOptions,
    preview: RasterImage?,
    pageCount: Int,
    rasterDots: Int
) throws {
    let job = blocks.reduce(into: Data()) { $0.append($1) }
    let widthDots = preview?.width ?? A285MProtocol.widthDots(mm: options.widthMM)

    print("Pages: \(pageCount)")
    print("Width: \(widthDots) dots (\(String(format: "%.1f", options.widthMM)) mm)")
    print("Raster: \(rasterDots) dots, job \(job.count) bytes")

    if options.writeWithResponse {
        print("Pacing: write request (ATT flow control)")
    } else {
        print("Pacing: write command (no flow control)")
    }
    fflush(stdout)

    if let previewPath = options.preview, let preview {
        try Rasterizer.writePreview(preview, to: URL(fileURLWithPath: previewPath))
        print("Preview: \(previewPath)")
    }

    if options.dryRun {
        let path = options.output ?? "a285m-job.bin"
        try job.write(to: URL(fileURLWithPath: path))
        print("Dry run: wrote \(path)")
        return
    }

    let batteryThreshold: Int
    if options.minBatteryPercent == 0 {
        batteryThreshold = 0
    } else {
        let pageThreshold = pageCount > 15 ? 30 : (pageCount > 5 ? 20 : 10)
        batteryThreshold = max(options.minBatteryPercent, pageThreshold)
    }

    let printer = BLEPrinter(
        mode: .print,
        deviceName: options.device,
        payloads: blocks,
        chunkSize: options.chunk,
        writeWithResponse: options.writeWithResponse,
        waitAfterSend: options.waitAfterSend,
        scanDuration: options.scanDuration,
        timeout: options.timeout,
        verbose: options.verbose,
        minBatteryPercent: batteryThreshold,
        statusLogging: options.verbose
    )

    try printer.run()
    print("Done.")
    fflush(stdout)
}

func runStatus(options: CLIOptions) throws {
    let reader = BLEPrinter(
        mode: .status,
        deviceName: options.device,
        payloads: [],
        chunkSize: 0,
        writeWithResponse: true,
        waitAfterSend: 0,
        scanDuration: options.scanDuration,
        timeout: max(20, options.scanDuration + 15),
        verbose: options.verbose,
        minBatteryPercent: 0,
        statusLogging: false
    )

    try reader.run()
    let status = reader.printerStatus

    print("Model:    \(options.device)")
    print("Serial:   \(status.serial ?? "unknown")")
    print("Firmware: \(status.firmware ?? "unknown")")

    if let battery = status.batteryPercent {
        var line = "Battery:  \(battery)%"
        if let charging = status.charging {
            line += charging ? " (charging)" : " (not charging)"
        }
        if status.batteryWarning {
            line += " (low battery warning)"
        }
        print(line)
    } else {
        print("Battery:  unknown")
    }

    print("Lid:      \(status.lidClosed.map { $0 ? "closed" : "open" } ?? "unknown")")
    print("Paper:    \(status.paperPresent.map { $0 ? "present" : "absent" } ?? "unknown")")
    if let idle = status.workStateIdle {
        print("Work:     \(idle ? "idle" : "busy")")
    }
    if status.temperatureWarning {
        print("Head:     overheated")
    }
    fflush(stdout)
}

func runDensityTest(options: CLIOptions) throws {
    guard options.minDensity <= options.maxDensity else {
        throw CLIError.message("--min-density must be less than or equal to --max-density")
    }

    let widthDots = A285MProtocol.widthDots(mm: options.widthMM)
    let fontSize: CGFloat = options.fontSize == 11
        ? 9
        : CGFloat(options.fontSize)

    let defaultSentence = "The quick brown fox jumps over the lazy dog."
    let sentence = options.sentence

    let levels: [UInt8] = options.officialDensity
        ? [0, 1, 2, 3, 4, 13]
        : Array(UInt8(options.minDensity)...UInt8(options.maxDensity))

    let headerText: String
    if options.officialDensity {
        headerText = """
        A285M official density
        0 default, 1 light, 2 medium
        3 heavy, 4 veryheavy, 13 special
        """
    } else {
        headerText = """
        A285M density test: raw values \(options.minDensity)...\(options.maxDensity)
        Each line below is printed at the Dxx value shown.
        Reference: D01 light, D02 medium, D04 heavy, D08 veryheavy
        """
    }

    let header = try Rasterizer.text(
        headerText,
        widthDots: widthDots,
        fontSize: fontSize,
        marginDots: 4
    )

    let densityNames: [UInt8: String] = [
        0: "default", 1: "light", 2: "medium",
        3: "heavy", 4: "veryheavy", 13: "special"
    ]
    let lineSentence = options.officialDensity && options.sentence == defaultSentence
        ? "Density test 0123456789"
        : sentence

    var lines: [(UInt8, RasterImage)] = []
    for level in levels {
        let text: String
        if options.officialDensity {
            text = String(format: "D%02d %@  %@", level, densityNames[level] ?? "", lineSentence)
        } else {
            text = String(format: "D%02d  %@", level, lineSentence)
        }
        let image = try Rasterizer.text(
            text,
            widthDots: widthDots,
            fontSize: fontSize,
            marginDots: 4
        )
        lines.append((level, image))
    }

    let printOptions = PrintOptions(
        density: options.density,
        paper: .roll,
        feedLines: 2,
        sheetHeightDots: options.sheetHeightDots,
        compress: false
    )

    let blocks = A285MProtocol.densityTestBlocks(header: header, lines: lines, options: printOptions)
    let preview = RasterImage.stacked([header] + lines.map { $0.1 })
    let rasterDots = preview.width * preview.height

    try sendJob(
        blocks,
        options: options,
        preview: preview,
        pageCount: 1,
        rasterDots: rasterDots
    )
}

do {
    try run()
} catch {
    fputs("error: \(error)\n", stderr)
    exit(1)
}
