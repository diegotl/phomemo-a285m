import Foundation
import Darwin

enum CupsBridgeError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self {
        case .message(let text): return text
        }
    }
}

private let defaultDaemonPort: UInt16 = 9100

private func bridgeLog(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    fputs("[\(stamp)] \(message)\n", stderr)
    fflush(stderr)
}

private func socketError(_ operation: String) -> CupsBridgeError {
    let code = errno
    return .message("\(operation): \(String(cString: strerror(code)))")
}

private func makeListenSocket(host: String, port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw socketError("socket") }

    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
        close(fd)
        throw CupsBridgeError.message("invalid listen address: \(host)")
    }

    let bound = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else {
        let error = socketError("bind \(host):\(port)")
        close(fd)
        throw error
    }
    guard listen(fd, 8) == 0 else {
        let error = socketError("listen")
        close(fd)
        throw error
    }
    return fd
}

private func activateDaemonSocket() throws -> Int32 {
    var count = 0
    let descriptors = try withUnsafeTemporaryAllocation(
        of: UnsafeMutablePointer<Int32>.self, capacity: 1
    ) { output in
        let result = launch_activate_socket("CUPS", output.baseAddress!, &count)
        guard result == 0 else {
            throw CupsBridgeError.message("activate CUPS socket: \(String(cString: strerror(result)))")
        }
        return output[0]
    }
    defer { free(descriptors) }
    guard count == 1 else {
        for fd in UnsafeBufferPointer(start: descriptors, count: count) {
            close(fd)
        }
        throw CupsBridgeError.message("expected one launchd CUPS listener, got \(count)")
    }
    return descriptors[0]
}

private func connectToDaemon(host: String, port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw socketError("socket") }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
        close(fd)
        throw CupsBridgeError.message("invalid daemon address: \(host)")
    }

    let connected = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else {
        let error = socketError("connect \(host):\(port)")
        close(fd)
        throw error
    }

    // Printing a full page can take minutes. Keep the read side alive while
    // the daemon waits for the printer's motor-stop event.
    var timeout = timeval()
    timeout.tv_sec = 1800
    timeout.tv_usec = 0
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
               socklen_t(MemoryLayout<timeval>.size))
    return fd
}

private func writeAll(fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let written = write(fd, base + offset, raw.count - offset)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                throw socketError("write to daemon")
            }
        }
    }
}

private func setReceiveTimeout(fd: Int32, seconds: Int) {
    var timeout = timeval()
    timeout.tv_sec = seconds
    timeout.tv_usec = 0
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
               socklen_t(MemoryLayout<timeval>.size))
}

private func readJob(fd: Int32, limit: Int) throws -> Data {
    var job = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)

    while true {
        let count = buffer.withUnsafeMutableBytes { raw in
            read(fd, raw.baseAddress, raw.count)
        }
        if count > 0 {
            job.append(contentsOf: buffer[0..<count])
            if job.count > limit {
                throw CupsBridgeError.message("job exceeds \(limit) bytes")
            }
        } else if count == 0 {
            break
        } else if errno == EINTR {
            continue
        } else {
            throw socketError("read from CUPS backend")
        }
    }
    return job
}

private func readResponse(fd: Int32) -> String {
    var bytes: [UInt8] = []
    var byte: UInt8 = 0
    while true {
        let count = read(fd, &byte, 1)
        if count == 1 {
            if byte == 0x0A { break }
            bytes.append(byte)
            if bytes.count > 8192 { break }
        } else if count == 0 {
            break
        } else if errno == EINTR {
            continue
        } else {
            break
        }
    }
    return String(decoding: bytes, as: UTF8.self)
}

private func respond(fd: Int32, _ line: String) {
    var data = Data(line.utf8)
    if data.last != 0x0A { data.append(0x0A) }
    do {
        try writeAll(fd: fd, data)
    } catch {
        bridgeLog("could not send response: \(error)")
    }
}

// MARK: - Daemon

private func daemonUsage() -> String {
    """
    a285m daemon — Bluetooth bridge for the CUPS driver

    Keeps the A285M's BLE connection in the user session (where Bluetooth
    permission is available) and accepts print jobs from the CUPS backend on
    localhost.

    USAGE
      a285m daemon [options]

    OPTIONS
      --port N            Listen port in standalone mode (default 9100)
      --launchd           Use the launchd CUPS socket and exit after 60s idle
      --device NAME       BLE name to match (default A285M)
      --wait N            Seconds to wait for motor-stop after sending (default 180)
      --timeout N         Overall BLE timeout per job (default 600)
      --scan-duration N   Seconds to scan for the printer (default 10)
      --chunk N           BLE bytes per write (default 182)
      --min-battery N     Hold jobs below N% battery (default 10; 0 disables)
      --once              Handle one connection, then exit (for testing)
      --dry-run           Accept jobs without printing (for install testing)
      -v, --verbose       Log BLE events
      -h, --help          Show this help
    """
}

private func warmUpBluetooth(
    verbose: Bool,
    device: String,
    scanDuration: TimeInterval
) -> PrinterStatus? {
    // A status connection both triggers the macOS Bluetooth prompt and gives
    // the daemon the printer's firmware/serial (and battery, if the printer
    // reports it in this window) for its cache.
    let probe = BLEPrinter(
        mode: .status,
        deviceName: device,
        payloads: [],
        chunkSize: 0,
        writeWithResponse: true,
        waitAfterSend: 0,
        scanDuration: scanDuration,
        timeout: scanDuration + 15,
        verbose: verbose,
        minBatteryPercent: 0,
        statusLogging: false,
        quiet: true
    )
    do {
        try probe.run()
        bridgeLog("Bluetooth ready")
        return probe.printerStatus
    } catch {
        bridgeLog("Bluetooth warm-up failed: \(error)")
        return nil
    }
}

private func printErrorResponse(_ error: Error) -> (kind: String, message: String) {
    if let ble = error as? BLEError {
        switch ble {
        case .lidOpen:
            return ("lid", ble.description)
        case .paperMissing:
            return ("paper", ble.description)
        case .lowBattery:
            return ("battery", ble.description)
        case .bluetoothOff, .bluetoothUnauthorized, .bluetoothUnsupported:
            return ("bluetooth", ble.description)
        case .deviceNotFound:
            return ("notfound", ble.description)
        case .statusTimeout:
            return ("status", ble.description)
        case .printIncomplete:
            return ("incomplete", ble.description)
        case .timeout:
            return ("timeout", ble.description)
        case .disconnected, .writeFailed:
            return ("io", ble.description)
        case .serviceNotFound, .characteristicNotFound:
            return ("protocol", ble.description)
        }
    }
    return ("error", "\(error)")
}

private struct DaemonStatusCache {
    var batteryPercent: Int?
    var charging: Bool?
    var batteryDate: Date?
    var firmware: String?
    var serial: String?

    mutating func update(from status: PrinterStatus) {
        if let battery = status.batteryPercent {
            batteryPercent = battery
            charging = status.charging
            batteryDate = Date()
        } else if status.charging != nil {
            charging = status.charging
        }
        if let firmware = status.firmware { self.firmware = firmware }
        if let serial = status.serial { self.serial = serial }
    }

    func freshBattery(maxAge: TimeInterval) -> (level: Int, charging: Bool?)? {
        guard let batteryPercent, let batteryDate,
              Date().timeIntervalSince(batteryDate) <= maxAge else {
            return nil
        }
        return (batteryPercent, charging)
    }
}

private func countPages(in job: Data) -> Int {
    let bytes = [UInt8](job)
    let pattern: [UInt8] = [0x1D, 0x76, 0x30, 0x00]
    var count = 0
    var index = 0
    while index + pattern.count <= bytes.count {
        if Array(bytes[index..<(index + pattern.count)]) == pattern {
            count += 1
            index += pattern.count
        } else {
            index += 1
        }
    }
    return count
}

private func handleClient(
    _ client: Int32,
    device: String,
    chunk: Int,
    waitAfterSend: TimeInterval,
    timeout: TimeInterval,
    scanDuration: TimeInterval,
    minBattery: Int,
    verbose: Bool,
    dryRun: Bool,
    cache: inout DaemonStatusCache
) {
    defer { close(client) }
    setReceiveTimeout(fd: client, seconds: 120)

    let job: Data
    do {
        job = try readJob(fd: client, limit: 64 * 1024 * 1024)
    } catch {
        bridgeLog("job read failed: \(error)")
        respond(fd: client, "ERR io \(error)")
        return
    }

    guard !job.isEmpty else {
        bridgeLog("rejected empty job")
        respond(fd: client, "ERR empty no print data")
        return
    }

    // The CUPS filter always ends a job with the paper status query. This
    // catches truncated spool data before the printer starts moving.
    let tail = [UInt8](job.suffix(3))
    guard tail == [0x1F, 0x11, 0x11] else {
        bridgeLog("rejected truncated job (\(job.count) bytes)")
        respond(fd: client, "ERR truncated job is missing the final status query")
        return
    }

    if dryRun {
        bridgeLog("dry-run accepted \(job.count) bytes")
        respond(fd: client, "OK \(job.count)")
        return
    }

    let pages = countPages(in: job)
    let batteryThreshold: Int
    if minBattery == 0 {
        batteryThreshold = 0
    } else {
        let pageThreshold = pages > 15 ? 30 : (pages > 5 ? 20 : 10)
        batteryThreshold = max(minBattery, pageThreshold)
    }
    let cachedBattery = cache.freshBattery(maxAge: 300)

    bridgeLog("printing \(job.count) bytes, \(pages) page(s), battery guard \(batteryThreshold)%")
    if let cachedBattery {
        bridgeLog("cached battery: \(cachedBattery.level)%")
    }
    if let firmware = cache.firmware {
        bridgeLog("last firmware: \(firmware), serial: \(cache.serial ?? "unknown")")
    }

    let started = Date()
    let printer = BLEPrinter(
        mode: .print,
        deviceName: device,
        payloads: [job],
        chunkSize: chunk,
        writeWithResponse: true,
        waitAfterSend: waitAfterSend,
        scanDuration: scanDuration,
        timeout: timeout,
        verbose: verbose,
        minBatteryPercent: batteryThreshold,
        statusLogging: true,
        fallbackBatteryPercent: cachedBattery?.level,
        fallbackBatteryCharging: cachedBattery?.charging
    )

    do {
        try printer.run()
        cache.update(from: printer.printerStatus)
        let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
        bridgeLog("job complete in \(elapsed)s")
        respond(fd: client, "OK \(job.count)")
    } catch {
        cache.update(from: printer.printerStatus)
        let mapped = printErrorResponse(error)
        bridgeLog("job failed (\(mapped.kind)): \(mapped.message)")
        respond(fd: client, "ERR \(mapped.kind) \(mapped.message)")
    }
}

func runDaemon(arguments: [String]) throws {
    var port = defaultDaemonPort
    var device = "A285M"
    var waitAfterSend: TimeInterval = 180
    var timeout: TimeInterval = 600
    var scanDuration: TimeInterval = 10
    var chunk = 182
    var socketActivated = false
    var once = false
    var dryRun = false
    var verbose = false
    var minBattery = 10
    var cache = DaemonStatusCache()

    var index = 0
    func value(_ flag: String) throws -> String {
        index += 1
        guard index < arguments.count else {
            throw CupsBridgeError.message("missing value for \(flag)")
        }
        return arguments[index]
    }

    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "-h", "--help":
            print(daemonUsage())
            return
        case "--port":
            let raw = try value(argument)
            guard let parsed = UInt16(raw), parsed > 0 else {
                throw CupsBridgeError.message("invalid --port: \(raw)")
            }
            port = parsed
        case "--device":
            device = try value(argument)
        case "--wait":
            let raw = try value(argument)
            guard let parsed = Double(raw), parsed >= 0 else {
                throw CupsBridgeError.message("invalid --wait: \(raw)")
            }
            waitAfterSend = parsed
        case "--timeout":
            let raw = try value(argument)
            guard let parsed = Double(raw), parsed > 0 else {
                throw CupsBridgeError.message("invalid --timeout: \(raw)")
            }
            timeout = parsed
        case "--scan-duration":
            let raw = try value(argument)
            guard let parsed = Double(raw), parsed > 0 else {
                throw CupsBridgeError.message("invalid --scan-duration: \(raw)")
            }
            scanDuration = parsed
        case "--chunk":
            let raw = try value(argument)
            guard let parsed = Int(raw), parsed > 0, parsed <= 182 else {
                throw CupsBridgeError.message("invalid --chunk: \(raw) (expected 1...182)")
            }
            chunk = parsed
        case "--min-battery":
            let raw = try value(argument)
            guard let parsed = Int(raw), (0...100).contains(parsed) else {
                throw CupsBridgeError.message("invalid --min-battery: \(raw) (expected 0...100)")
            }
            minBattery = parsed
        case "--launchd":
            socketActivated = true
        case "--once":
            once = true
        case "--dry-run":
            dryRun = true
        case "-v", "--verbose":
            verbose = true
        default:
            throw CupsBridgeError.message("unknown daemon option: \(argument)")
        }
        index += 1
    }

    signal(SIGPIPE, SIG_IGN)

    if !dryRun && !socketActivated {
        // The standalone daemon can probe before the first CUPS job.
        if let warmStatus = warmUpBluetooth(
            verbose: verbose,
            device: device,
            scanDuration: min(scanDuration, 5)
        ) {
            cache.update(from: warmStatus)
            let firmware = cache.firmware ?? "unknown"
            let serial = cache.serial ?? "unknown"
            let battery = cache.batteryPercent.map { "\($0)%" } ?? "unknown"
            bridgeLog("printer: firmware \(firmware), serial \(serial), battery \(battery)")
        }
    }

    let listener = try socketActivated
        ? activateDaemonSocket()
        : makeListenSocket(host: "127.0.0.1", port: port)
    defer { close(listener) }
    if socketActivated {
        bridgeLog("activated launchd CUPS socket")
    } else {
        bridgeLog("listening on 127.0.0.1:\(port)")
    }

    var readiness = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    while true {
        if socketActivated {
            // Wait between jobs only. launchd retains the listener and can
            // start another worker if a connection arrives as this one exits.
            let ready = poll(&readiness, 1, 60_000)
            if ready == 0 {
                bridgeLog("idle for 60s, exiting")
                break
            }
            if ready < 0 {
                if errno == EINTR { continue }
                throw socketError("poll CUPS listener")
            }
            guard readiness.revents & Int16(POLLIN) != 0 else {
                throw CupsBridgeError.message("CUPS listener is no longer readable")
            }
        }

        let client = accept(listener, nil, nil)
        if client < 0 {
            if errno == EINTR { continue }
            throw socketError("accept CUPS connection")
        }
        bridgeLog("backend connected")
        handleClient(
            client,
            device: device,
            chunk: chunk,
            waitAfterSend: waitAfterSend,
            timeout: timeout,
            scanDuration: scanDuration,
            minBattery: minBattery,
            verbose: verbose,
            dryRun: dryRun,
            cache: &cache
        )
        if once { break }
    }
}

// MARK: - CUPS backend

private func backendFail(code: Int32, state: String?, message: String) -> Never {
    if let state {
        fputs("STATE: \(state)\n", stderr)
    }
    fputs("a285m: \(message)\n", stderr)
    fflush(stderr)
    exit(code)
}

private func backendResponse(_ response: String) -> Never {
    if response.hasPrefix("OK") {
        exit(0)
    }

    let fields = response.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
    guard fields.count >= 2, fields[0] == "ERR" else {
        backendFail(code: 1, state: nil,
                    message: response.isEmpty ? "daemon closed the connection without a status" : response)
    }

    let kind = String(fields[1])
    let message = fields.count >= 3 ? String(fields[2]) : "print failed"

    switch kind {
    case "lid":
        backendFail(code: 6, state: "+cover-open", message: message)
    case "paper":
        backendFail(code: 6, state: "+media-empty", message: message)
    case "battery":
        backendFail(code: 6, state: "+offline", message: message)
    case "notfound", "busy":
        backendFail(code: 6, state: "+offline", message: message)
    case "bluetooth", "status", "protocol":
        backendFail(code: 1, state: "+offline", message: message)
    case "truncated", "io", "incomplete", "timeout":
        backendFail(code: 1, state: nil, message: message)
    default:
        backendFail(code: 1, state: nil, message: message)
    }
}

func runCupsBackend(arguments: [String]) throws {
    // Device discovery: `lpinfo -v`, the CUPS web UI, and printer setup all
    // run the backend with no arguments.
    if arguments.isEmpty {
        print("direct a285m:/ \"Phomemo A285M (Bluetooth LE)\" \"Phomemo A285M\" \"Bluetooth\"")
        return
    }

    // CUPS backend arguments: job-id user title copies options [file].
    guard arguments.count >= 5 else {
        backendFail(code: 1, state: nil,
                    message: "invalid CUPS backend arguments (expected job-id user title copies options [file])")
    }

    let host = ProcessInfo.processInfo.environment["A285M_DAEMON_HOST"] ?? "127.0.0.1"
    let portRaw = ProcessInfo.processInfo.environment["A285M_DAEMON_PORT"] ?? "\(defaultDaemonPort)"
    guard let port = UInt16(portRaw), port > 0 else {
        backendFail(code: 1, state: nil, message: "invalid A285M_DAEMON_PORT: \(portRaw)")
    }

    let daemon: Int32
    do {
        daemon = try connectToDaemon(host: host, port: port)
    } catch {
        backendFail(code: 6, state: "+offline",
                    message: "cannot reach the a285m BLE daemon: \(error). Run `launchctl kickstart -k gui/\(getuid())/com.phomemo.a285m.daemon` or see ~/Library/Logs/a285m-daemon.log")
    }
    defer { close(daemon) }

    var input = stdin
    var openedFile = false
    if arguments.count >= 6, arguments[5] != "-" {
        guard let file = fopen(arguments[5], "rb") else {
            let code = errno
            backendFail(code: 1, state: nil,
                        message: "cannot open spool file \(arguments[5]): \(String(cString: strerror(code)))")
        }
        input = file
        openedFile = true
    }
    defer {
        if openedFile { fclose(input) }
    }

    do {
        let inputFD = fileno(input)
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                read(inputFD, raw.baseAddress, raw.count)
            }
            if count > 0 {
                try writeAll(fd: daemon, Data(buffer[0..<count]))
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw socketError("read spool data")
            }
        }
        shutdown(daemon, SHUT_WR)
    } catch {
        backendFail(code: 1, state: nil, message: "could not send job to daemon: \(error)")
    }

    let response = readResponse(fd: daemon)
    backendResponse(response)
}
