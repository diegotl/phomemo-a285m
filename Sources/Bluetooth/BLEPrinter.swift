import Foundation
import CoreBluetooth

struct PrinterStatus {
    var serial: String?
    var firmware: String?
    var batteryPercent: Int?
    var batteryWarning = false
    var charging: Bool?
    var lidClosed: Bool?
    var paperPresent: Bool?
    var temperatureWarning = false
    var workStateIdle: Bool?
}

enum BLEError: Error, CustomStringConvertible {
    case bluetoothOff
    case bluetoothUnauthorized
    case bluetoothUnsupported
    case deviceNotFound(String)
    case serviceNotFound
    case characteristicNotFound
    case timeout
    case disconnected
    case writeFailed(String)
    case lidOpen
    case paperMissing
    case lowBattery(Int)
    case statusTimeout
    case printIncomplete(String)

    var description: String {
        switch self {
        case .bluetoothOff:
            return "Bluetooth is off. Turn it on and try again."
        case .bluetoothUnauthorized:
            return "Bluetooth permission denied. Allow a285m under System Settings > Privacy & Security > Bluetooth."
        case .bluetoothUnsupported:
            return "This Mac does not support Bluetooth LE."
        case .deviceNotFound(let name):
            return "Printer '\(name)' not found. Make sure it is on and nearby."
        case .serviceNotFound:
            return "Printer did not expose the FF00 service."
        case .characteristicNotFound:
            return "Printer did not expose FF02/FF03."
        case .timeout:
            return "Timed out waiting for the printer."
        case .disconnected:
            return "Printer disconnected before the job finished."
        case .writeFailed(let message):
            return "BLE write failed: \(message)"
        case .lidOpen:
            return "Printer lid is open. Close it fully until it clicks, then retry."
        case .paperMissing:
            return "Printer reports no paper. Load the paper until it is gripped by the roller, then retry."
        case .lowBattery(let level):
            return "Printer battery is at \(level)%. Connect the charger before printing."
        case .statusTimeout:
            return "Printer did not answer the lid/paper status queries. Power-cycle it and retry."
        case .printIncomplete(let message):
            return "Print did not complete: \(message)"
        }
    }
}

final class BLEPrinter: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Mode {
        case print
        case scan
        case status
    }

    private enum Phase {
        case connecting
        case preflight
        case printing
        case waitingPrintDone
    }

    private let mode: Mode
    private let deviceName: String
    private let blocks: [Data]
    private let chunkSize: Int
    private let writeWithResponse: Bool
    private let waitAfterSend: TimeInterval
    private let scanDuration: TimeInterval
    private let timeout: TimeInterval
    private let verbose: Bool
    private let quiet: Bool
    private let minBatteryPercent: Int
    private let statusLogging: Bool
    private let fallbackBatteryPercent: Int?
    private let fallbackBatteryCharging: Bool?

    private(set) var printerStatus = PrinterStatus()

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?

    private var phase: Phase = .connecting
    private var blockIndex = 0
    private var blockOffset = 0
    private var sentBytes = 0
    private var maxPacketLength = 182
    private var preflightSent = false
    private var sentDone = false
    private var sawMotorStop = false
    private var finished = false
    private var failure: Error?
    private var startedAt = Date()
    private var scanDeadline = Date()
    private var preflightTimer: DispatchWorkItem?
    private var printDoneTimer: DispatchWorkItem?
    private var eventBuffer: [UInt8] = []

    private var discovered: [(name: String, id: UUID, rssi: Int)] = []
    private var seenIDs = Set<UUID>()

    private var totalBytes: Int {
        blocks.reduce(0) { $0 + $1.count }
    }

    init(
        mode: Mode,
        deviceName: String,
        payloads: [Data],
        chunkSize: Int,
        writeWithResponse: Bool,
        waitAfterSend: TimeInterval,
        scanDuration: TimeInterval,
        timeout: TimeInterval,
        verbose: Bool,
        minBatteryPercent: Int = 0,
        statusLogging: Bool = false,
        fallbackBatteryPercent: Int? = nil,
        fallbackBatteryCharging: Bool? = nil,
        quiet: Bool = false
    ) {
        self.mode = mode
        self.deviceName = deviceName
        self.blocks = payloads
        self.chunkSize = chunkSize
        self.writeWithResponse = writeWithResponse
        self.waitAfterSend = waitAfterSend
        self.scanDuration = scanDuration
        self.timeout = timeout
        self.verbose = verbose
        self.minBatteryPercent = max(0, min(minBatteryPercent, 100))
        self.statusLogging = statusLogging
        self.fallbackBatteryPercent = fallbackBatteryPercent
        self.fallbackBatteryCharging = fallbackBatteryCharging
        self.quiet = quiet
    }

    func run() throws {
        startedAt = Date()
        scanDeadline = startedAt.addingTimeInterval(scanDuration)
        central = CBCentralManager(delegate: self, queue: nil)

        let deadline = startedAt.addingTimeInterval(timeout)
        while !finished && Date() < deadline {
            checkScanDeadline()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        if !finished {
            central.stopScan()
            throw BLEError.timeout
        }
        if let failure {
            throw failure
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            central.scanForPeripherals(withServices: nil, options: [
                CBCentralManagerScanOptionAllowDuplicatesKey: false
            ])
            if verbose { fputs("Scanning for BLE devices...\n", stderr) }
        case .poweredOff:
            fail(.bluetoothOff)
        case .unauthorized:
            fail(.bluetoothUnauthorized)
        case .unsupported:
            fail(.bluetoothUnsupported)
        case .unknown, .resetting:
            break
        @unknown default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisedName ?? ""
        let rssi = RSSI.intValue

        switch mode {
        case .scan:
            guard !seenIDs.contains(peripheral.identifier) else { return }
            seenIDs.insert(peripheral.identifier)
            discovered.append((name.isEmpty ? "(unnamed)" : name, peripheral.identifier, rssi))

        case .print, .status:
            guard matches(name) else { return }
            if verbose {
                fputs("Found \(name) (\(peripheral.identifier.uuidString), RSSI \(rssi))\n", stderr)
            }
            central.stopScan()
            self.peripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if verbose { fputs("Connected.\n", stderr) }
        peripheral.delegate = self
        peripheral.discoverServices([CBUUID(string: "FF00")])
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        fail(.disconnected)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        if !finished && !sentDone {
            fail(.disconnected)
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else {
            fail(.serviceNotFound)
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: "FF00") }) else {
            fail(.serviceNotFound)
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil else {
            fail(.characteristicNotFound)
            return
        }

        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == CBUUID(string: "FF02") {
                writeCharacteristic = characteristic
            } else if characteristic.uuid == CBUUID(string: "FF03") {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }

        guard writeCharacteristic != nil else {
            fail(.characteristicNotFound)
            return
        }

        // Query lid and paper state before sending any print data. This is the
        // sequence used by the M08F-family driver and confirmed on this unit.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.sendPreflight()
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            fail(.writeFailed("notify subscription: \(error.localizedDescription)"))
        } else if verbose {
            fputs("Subscribed to \(characteristic.uuid).\n", stderr)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let value = characteristic.value else { return }
        let bytes = [UInt8](value)
        if verbose {
            fputs("event: \(bytes.map { String(format: "%02x", $0) }.joined())\n", stderr)
        }
        parseEvents(bytes)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            fail(.writeFailed(error.localizedDescription))
            return
        }
        if phase == .printing {
            sendNext()
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        if phase == .printing && !writeWithResponse {
            sendNext()
        }
    }

    // MARK: - Preflight

    private func sendPreflight() {
        guard !finished, writeCharacteristic != nil else { return }
        phase = .preflight
        preflightSent = true

        // Query the status fields used by the official app. The printer answers
        // on FF03 with 1A packets:
        //   1A 05 lid, 1A 06 paper, 1A 04 battery,
        //   1A 07 firmware (major/minor/patch), 1A 08 serial (15 bytes).
        // Queries are paced like the official SDK (about 100 ms apart).
        let queries: [(String, Data)] = [
            ("lid", Data([0x1F, 0x11, 0x12])),
            ("paper", Data([0x1F, 0x11, 0x11])),
            ("firmware", Data([0x1F, 0x11, 0x07])),
            ("serial", Data([0x1F, 0x11, 0x09]))
        ]

        for (index, entry) in queries.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 + Double(index) * 0.25) {
                guard !self.finished, self.phase == .preflight,
                      let peripheral = self.peripheral,
                      let characteristic = self.writeCharacteristic else { return }
                peripheral.writeValue(entry.1, for: characteristic, type: .withResponse)
                if self.verbose {
                    fputs("preflight: \(entry.0) query\n", stderr)
                }
            }
        }
        let timer = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, self.phase == .preflight else { return }
            if self.mode == .status {
                self.finish()
                return
            }
            if self.printerStatus.lidClosed == nil || self.printerStatus.paperPresent == nil {
                self.fail(.statusTimeout)
                return
            }
            self.evaluatePreflight()
        }
        preflightTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: timer)
    }

    private func evaluatePreflight() {
        guard phase == .preflight, preflightSent else { return }
        guard let lidClosed = printerStatus.lidClosed,
              let paperPresent = printerStatus.paperPresent else { return }
        preflightTimer?.cancel()
        preflightTimer = nil

        if mode == .status {
            finish()
            return
        }

        if !lidClosed {
            fail(.lidOpen)
            return
        }
        if !paperPresent {
            fail(.paperMissing)
            return
        }

        let battery = printerStatus.batteryPercent ?? fallbackBatteryPercent
        let charging = printerStatus.charging ?? fallbackBatteryCharging
        let usingCachedBattery = printerStatus.batteryPercent == nil && fallbackBatteryPercent != nil

        if let battery {
            if battery <= 3 {
                fail(.lowBattery(battery))
                return
            }
            if usingCachedBattery && battery <= 10 && charging != true {
                fail(.lowBattery(battery))
                return
            }
            if minBatteryPercent > 0 && charging != true {
                if battery < minBatteryPercent ||
                    (printerStatus.batteryWarning && battery <= 10) {
                    fail(.lowBattery(battery))
                    return
                }
            }
            if usingCachedBattery && (statusLogging || verbose) {
                fputs("battery: using cached \(battery)%\n", stderr)
            }
        } else if minBatteryPercent > 0 && (statusLogging || verbose) {
            fputs("warning: battery level was not reported; proceeding\n", stderr)
        }

        if statusLogging || verbose {
            let firmware = printerStatus.firmware ?? "unknown"
            let serial = printerStatus.serial ?? "unknown"
            let batteryText = battery.map { "\($0)%" } ?? "unknown"
            let chargingText = charging.map { $0 ? "charging" : "not charging" } ?? "unknown"
            fputs("printer: firmware \(firmware), serial \(serial), battery \(batteryText), \(chargingText)\n", stderr)
            if let firmware = printerStatus.firmware,
               let major = Int(firmware.split(separator: ".").first ?? ""),
               major < 2 {
                fputs("warning: firmware \(firmware) is older than the tested 2.0.0\n", stderr)
            }
        }

        if verbose {
            fputs("preflight: lid closed, paper present; printing \(totalBytes) bytes\n", stderr)
        }
        phase = .printing
        blockIndex = 0
        blockOffset = 0
        sentBytes = 0
        sendNext()
    }

    // MARK: - Events

    private func parseEvents(_ bytes: [UInt8]) {
        eventBuffer.append(contentsOf: bytes)
        var index = 0
        var waitingForMore = false

        while index < eventBuffer.count {
            let byte = eventBuffer[index]

            if byte == 0x01 {
                // FF03 write echo. Not a credit signal.
                if verbose { fputs("ack echo\n", stderr) }
                index += 1
                continue
            }

            if byte == 0x02 {
                guard index + 2 < eventBuffer.count else {
                    waitingForMore = true
                    break
                }
                let limit = Int(eventBuffer[index + 1]) | (Int(eventBuffer[index + 2]) << 8)
                if limit > 0 && limit <= 4096 {
                    maxPacketLength = limit
                    if verbose { fputs("packet limit: \(limit)\n", stderr) }
                }
                index += 3
                continue
            }

            if byte == 0x1A {
                guard index + 1 < eventBuffer.count else {
                    waitingForMore = true
                    break
                }
                let subtype = eventBuffer[index + 1]
                let length = eventLength(subtype: subtype, offset: index)
                if length == 0 {
                    waitingForMore = true
                    break
                }
                guard index + length <= eventBuffer.count else {
                    waitingForMore = true
                    break
                }
                let packet = Array(eventBuffer[index..<(index + length)])
                handleEvent(packet)
                index += length
                continue
            }

            index += 1
        }

        if index > 0 {
            eventBuffer.removeFirst(index)
        }
        if waitingForMore && eventBuffer.count > 4096 {
            eventBuffer.removeAll(keepingCapacity: true)
        }
    }

    private func eventLength(subtype: UInt8, offset: Int) -> Int {
        switch subtype {
        case 0x07:
            return 5   // firmware major.minor.patch
        case 0x08:
            return 17  // serial: 15 ASCII bytes
        case 0x15:
            return 5   // RFID consumable
        case 0x3B:
            return 7   // print parameters
        case 0x49:
            guard offset + 2 < eventBuffer.count else { return 0 }
            return eventBuffer[offset + 2] == 1 ? 4 : 3
        case 0x33, 0x37:
            guard offset + 2 < eventBuffer.count else { return 0 }
            return 3 + Int(eventBuffer[offset + 2])
        case 0x6D:
            return 8
        case 0x6E:
            return 4
        case 0x1C:
            // WiFi SSID, terminated by CR.
            guard offset + 2 < eventBuffer.count else { return 0 }
            for i in (offset + 2)..<eventBuffer.count {
                if eventBuffer[i] == 0x0D {
                    return i - offset + 1
                }
            }
            return 0
        default:
            return 3
        }
    }

    private func handleEvent(_ packet: [UInt8]) {
        guard packet.count >= 3, packet[0] == 0x1A else { return }
        let subtype = packet[1]
        let value = packet[2]

        switch subtype {
        case 0x03:
            printerStatus.temperatureWarning = value == 0xA9
            if verbose {
                fputs("temperature: \(value == 0xA9 ? "overheated" : "normal")\n", stderr)
            }

        case 0x04:
            var level = Int(value)
            var warning = false
            switch value {
            case 0xA1, 0xA2:
                level = 10
                warning = true
            case 0xA3:
                level = 3
                warning = true
            default:
                break
            }
            if level >= 0 && level <= 100 {
                printerStatus.batteryPercent = level
                printerStatus.batteryWarning = warning
                if verbose {
                    fputs("battery: \(level)%\(warning ? " (warning)" : "")\n", stderr)
                }
            }

        case 0x05:
            let closed = (value & 0x01) == 0
            printerStatus.lidClosed = closed
            if verbose { fputs("lid: \(closed ? "closed" : "open")\n", stderr) }
            if phase == .printing || phase == .waitingPrintDone {
                if !closed { fail(.lidOpen) }
            }

        case 0x06:
            let present = (value & 0x01) == 1
            printerStatus.paperPresent = present
            if verbose { fputs("paper: \(present ? "present" : "absent")\n", stderr) }
            if phase == .printing || phase == .waitingPrintDone {
                if !present { fail(.paperMissing) }
            }

        case 0x07:
            guard packet.count >= 5 else { break }
            let firmware = "\(packet[2]).\(packet[3]).\(packet[4])"
            printerStatus.firmware = firmware
            if verbose { fputs("firmware: \(firmware)\n", stderr) }

        case 0x08:
            guard packet.count >= 17 else { break }
            let raw = String(decoding: packet[2..<17], as: UTF8.self)
            let serial = raw.trimmingCharacters(
                in: CharacterSet(charactersIn: "\0 ").union(.whitespacesAndNewlines)
            )
            if !serial.isEmpty {
                printerStatus.serial = serial
                if verbose { fputs("serial: \(serial)\n", stderr) }
            }

        case 0x0F:
            if verbose { fputs("motor stopped (print complete)\n", stderr) }
            sawMotorStop = true
            if sentDone {
                finish()
            }

        case 0x1D:
            let idle = value == 0
            printerStatus.workStateIdle = idle
            if verbose { fputs("work state: \(idle ? "idle" : "busy")\n", stderr) }

        case 0x35:
            let charging = value == 2
            printerStatus.charging = charging
            if verbose { fputs("charge: \(charging ? "charging" : "complete")\n", stderr) }

        default:
            break
        }
    }

    // MARK: - Sending

    private func sendNext() {
        guard !finished, !sentDone, phase == .printing, let peripheral else {
            return
        }

        while blockIndex < blocks.count {
            let block = blocks[blockIndex]

            while blockOffset < block.count {
                guard let characteristic = writeCharacteristic else { return }

                let maxChunk: Int
                if writeWithResponse {
                    maxChunk = min(
                        peripheral.maximumWriteValueLength(for: .withResponse),
                        maxPacketLength
                    )
                } else {
                    guard peripheral.canSendWriteWithoutResponse else { return }
                    maxChunk = min(
                        peripheral.maximumWriteValueLength(for: .withoutResponse),
                        maxPacketLength
                    )
                }

                let limit = chunkSize > 0 ? min(chunkSize, maxChunk) : maxChunk
                let count = min(limit, block.count - blockOffset)
                let chunk = block.subdata(in: blockOffset..<(blockOffset + count))
                let type: CBCharacteristicWriteType = writeWithResponse ? .withResponse : .withoutResponse

                peripheral.writeValue(chunk, for: characteristic, type: type)
                blockOffset += count
                sentBytes += count

                if verbose {
                    fputs("sent \(sentBytes)/\(totalBytes)\n", stderr)
                }

                if writeWithResponse {
                    // didWriteValueFor drives the next chunk.
                    return
                }
            }

            blockIndex += 1
            blockOffset = 0
        }

        finishSending()
    }

    private func finishSending() {
        guard !sentDone else { return }
        sentDone = true
        phase = .waitingPrintDone

        if sawMotorStop {
            finish()
            return
        }

        if verbose {
            fputs("All \(totalBytes) bytes sent; waiting for motor-stop event.\n", stderr)
        }

        let timer = DispatchWorkItem { [weak self] in
            guard let self, !self.finished, self.phase == .waitingPrintDone else { return }
            self.fail(.printIncomplete("no 1a 0f 0c from the printer within \(Int(self.waitAfterSend))s"))
        }
        printDoneTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + waitAfterSend, execute: timer)
    }

    // MARK: - Completion

    private func fail(_ error: BLEError) {
        guard !finished else { return }
        failure = error
        finished = true
        preflightTimer?.cancel()
        printDoneTimer?.cancel()
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        preflightTimer?.cancel()
        printDoneTimer?.cancel()
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
    }

    private func matches(_ name: String) -> Bool {
        if deviceName.isEmpty { return true }
        return name.localizedCaseInsensitiveContains(deviceName)
    }

    private func reportScan() {
        guard !quiet else { return }
        let sorted = discovered.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let visible = verbose ? sorted : sorted.filter { $0.name != "(unnamed)" }
        if visible.isEmpty {
            if sorted.isEmpty {
                print("No BLE devices found.")
            } else {
                print("No named BLE devices found. Use --verbose to show unnamed devices.")
            }
        } else {
            for device in visible {
                print("\(device.name)\t\(device.rssi) dBm\t\(device.id.uuidString)")
            }
        }
    }

    private func checkScanDeadline() {
        guard !finished, Date() >= scanDeadline else { return }
        switch mode {
        case .scan:
            central.stopScan()
            reportScan()
            finish()
        case .print, .status:
            // In print/status mode, only enforce the scan deadline until a
            // device is found. Once connected, the overall timeout applies.
            guard peripheral == nil else { return }
            central.stopScan()
            fail(.deviceNotFound(deviceName))
        }
    }
}
