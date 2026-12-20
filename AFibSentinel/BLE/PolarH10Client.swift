import CoreBluetooth
import Foundation
import Observation
import SentinelCore

/// CoreBluetooth client for the Polar H10: standard Heart Rate Service (R-R intervals),
/// battery, and Polar PMD streams (ECG 130 Hz, accelerometer).
///
/// Runs on the main queue. The `bluetooth-central` background mode keeps callbacks coming
/// while the phone is locked; a pending `connect` reconnects on its own when the strap returns,
/// and state restoration relaunches the app if iOS terminated it in the background.
@Observable
final class PolarH10Client: NSObject {
    struct Discovered: Identifiable, Hashable {
        let id: UUID
        var name: String
        var rssi: Int
    }

    enum Link: Equatable {
        case off            // Bluetooth off or not allowed
        case idle
        case connecting
        case connected
        case reconnecting   // lost the strap; iOS will reconnect when it's back
    }

    private(set) var bluetoothState: CBManagerState = .unknown
    private(set) var link: Link = .idle
    private(set) var isScanning = false
    private(set) var discovered: [Discovered] = []
    private(set) var deviceName: String?
    private(set) var batteryPercent: Int?
    private(set) var rssi: Int?
    private(set) var lastDataAt: Date?
    private(set) var ecgStreaming = false
    private(set) var accStreaming = false
    private(set) var statusMessage: String?
    private(set) var disconnectCount = 0

    /// Which PMD streams to start once connected.
    var wantECG = true
    var wantACC = true
    static let accSampleRate: UInt16 = 25

    @ObservationIgnored var onHeartRate: ((HeartRateMeasurement, Date) -> Void)?
    @ObservationIgnored var onECG: ((PolarPMD.ECGFrame, Date) -> Void)?
    @ObservationIgnored var onACC: ((PolarPMD.ACCFrame, Date) -> Void)?
    @ObservationIgnored var onLinkChange: ((Link) -> Void)?

    @ObservationIgnored private var central: CBCentralManager!
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var pmdControl: CBCharacteristic?
    @ObservationIgnored private var pmdData: CBCharacteristic?
    @ObservationIgnored private var commandQueue: [[UInt8]] = []
    @ObservationIgnored private var awaitingResponse = false
    @ObservationIgnored private var stayConnected = false
    @ObservationIgnored private var rssiTimer: Timer?

    private static let restoreID = "AFibSentinel.central"
    private static let pairedKey = "pairedPeripheralID"
    private static let pairedNameKey = "pairedPeripheralName"

    private let hrService = CBUUID(string: HeartRateMeasurement.serviceUUID)
    private let hrMeasurement = CBUUID(string: HeartRateMeasurement.characteristicUUID)
    private let batteryService = CBUUID(string: HeartRateMeasurement.batteryServiceUUID)
    private let batteryLevel = CBUUID(string: HeartRateMeasurement.batteryLevelUUID)
    private let pmdService = CBUUID(string: PolarPMD.serviceUUID)
    private let pmdControlUUID = CBUUID(string: PolarPMD.controlPointUUID)
    private let pmdDataUUID = CBUUID(string: PolarPMD.dataUUID)

    override init() {
        super.init()
        central = CBCentralManager(
            delegate: self, queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID,
                      CBCentralManagerOptionShowPowerAlertKey: true])
    }

    var pairedID: UUID? { UserDefaults.standard.string(forKey: Self.pairedKey).flatMap(UUID.init(uuidString:)) }
    var pairedName: String? { UserDefaults.standard.string(forKey: Self.pairedNameKey) }

    // MARK: - Commands

    func startScan() {
        guard central.state == .poweredOn else { return }
        discovered = []
        isScanning = true
        central.scanForPeripherals(withServices: [hrService], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func stopScan() {
        if isScanning { central.stopScan() }
        isScanning = false
    }

    /// Pair with a strap found by scanning and connect to it.
    func pair(_ id: UUID) {
        stopScan()
        let name = discovered.first { $0.id == id }?.name
        UserDefaults.standard.set(id.uuidString, forKey: Self.pairedKey)
        UserDefaults.standard.set(name, forKey: Self.pairedNameKey)
        if let p = peripheral, p.identifier != id { central.cancelPeripheralConnection(p) }
        peripheral = nil
        connectPaired()
    }

    func forget() {
        disconnect()
        UserDefaults.standard.removeObject(forKey: Self.pairedKey)
        UserDefaults.standard.removeObject(forKey: Self.pairedNameKey)
        deviceName = nil
        batteryPercent = nil
    }

    /// Connect (or keep reconnecting) to the paired strap.
    func connectPaired() {
        stayConnected = true
        guard central.state == .poweredOn, let id = pairedID else { return }
        if let p = peripheral, p.state == .connected {
            startStreams(on: p)
            return
        }
        let p = central.retrieveConnectedPeripherals(withServices: [hrService]).first { $0.identifier == id }
            ?? central.retrievePeripherals(withIdentifiers: [id]).first
        guard let p else {
            statusMessage = "Strap not found. Wet the electrodes, put it on, then scan again."
            return
        }
        peripheral = p
        p.delegate = self
        deviceName = p.name ?? pairedName
        setLink(.connecting)
        // No timeout: iOS completes this whenever the strap is in range, even in the background.
        central.connect(p, options: nil)
    }

    func disconnect() {
        stayConnected = false
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        stopStreams()
        setLink(.idle)
    }

    /// Start or stop PMD streams to match `wantECG`/`wantACC` on a live connection.
    func refreshStreams() {
        guard let p = peripheral, p.state == .connected else { return }
        startStreams(on: p)
    }

    // MARK: - Internals

    private func setLink(_ l: Link) {
        guard link != l else { return }
        link = l
        onLinkChange?(l)
        rssiTimer?.invalidate()
        if l == .connected {
            rssiTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.peripheral?.readRSSI() }
            }
        }
    }

    private func startStreams(on p: CBPeripheral) {
        guard pmdControl != nil, pmdData?.isNotifying == true, pmdControl?.isNotifying == true else { return }
        if wantECG, !ecgStreaming { enqueue(PolarPMD.startECGCommand()) }
        if !wantECG, ecgStreaming { enqueue(PolarPMD.stopCommand(.ecg)) }
        if wantACC, !accStreaming { enqueue(PolarPMD.startACCCommand(sampleRate: Self.accSampleRate, resolution: 16, rangeG: 8)) }
        if !wantACC, accStreaming { enqueue(PolarPMD.stopCommand(.acc)) }
    }

    private func stopStreams() {
        commandQueue = []
        awaitingResponse = false
        ecgStreaming = false
        accStreaming = false
    }

    private func enqueue(_ cmd: [UInt8]) {
        commandQueue.append(cmd)
        sendNextCommand()
    }

    private func sendNextCommand() {
        guard !awaitingResponse, !commandQueue.isEmpty, let p = peripheral, let c = pmdControl else { return }
        awaitingResponse = true
        p.writeValue(Data(commandQueue.removeFirst()), for: c, type: .withResponse)
    }
}

extension PolarH10Client: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        switch central.state {
        case .poweredOn:
            if link == .off { setLink(.idle) }
            if stayConnected || peripheral != nil { connectPaired() }
        case .unauthorized:
            statusMessage = "Bluetooth permission is off. Turn it on in Settings › AFib Sentinel."
            setLink(.off)
        case .poweredOff:
            statusMessage = "Bluetooth is off."
            stopStreams()
            setLink(.off)
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            peripheral = restored
            restored.delegate = self
            deviceName = restored.name
            stayConnected = true
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "Heart rate sensor"
        let item = Discovered(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
        if let i = discovered.firstIndex(where: { $0.id == item.id }) {
            discovered[i] = item
        } else {
            discovered.append(item)
            discovered.sort { ($0.name.contains("Polar") ? 0 : 1, -$0.rssi) < ($1.name.contains("Polar") ? 0 : 1, -$1.rssi) }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        statusMessage = nil
        deviceName = peripheral.name ?? pairedName
        setLink(.connected)
        peripheral.discoverServices([hrService, batteryService, pmdService])
        peripheral.readRSSI()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        statusMessage = "Couldn't connect: \(error?.localizedDescription ?? "unknown error"). Retrying."
        if stayConnected { central.connect(peripheral, options: nil) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        stopStreams()
        pmdControl = nil
        pmdData = nil
        disconnectCount += 1
        guard stayConnected else { setLink(.idle); return }
        statusMessage = "Strap disconnected\(error.map { ": \($0.localizedDescription)" } ?? ""). Reconnecting… If another app is using the strap, close it."
        setLink(.reconnecting)
        if !isReconnecting { central.connect(peripheral, options: nil) }
    }
}

extension PolarH10Client: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for s in peripheral.services ?? [] {
            switch s.uuid {
            case hrService: peripheral.discoverCharacteristics([hrMeasurement], for: s)
            case batteryService: peripheral.discoverCharacteristics([batteryLevel], for: s)
            case pmdService: peripheral.discoverCharacteristics([pmdControlUUID, pmdDataUUID], for: s)
            default: break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case hrMeasurement:
                peripheral.setNotifyValue(true, for: c)
            case batteryLevel:
                peripheral.readValue(for: c)
                peripheral.setNotifyValue(true, for: c)
            case pmdControlUUID:
                pmdControl = c
                peripheral.setNotifyValue(true, for: c)
            case pmdDataUUID:
                pmdData = c
                peripheral.setNotifyValue(true, for: c)
            default: break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error, characteristic.uuid == pmdDataUUID || characteristic.uuid == pmdControlUUID {
            statusMessage = "ECG stream unavailable: \(error.localizedDescription)"
            return
        }
        if characteristic.uuid == pmdDataUUID || characteristic.uuid == pmdControlUUID { startStreams(on: peripheral) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let now = Date()
        switch characteristic.uuid {
        case hrMeasurement:
            lastDataAt = now
            if let m = HeartRateMeasurement(data: data) { onHeartRate?(m, now) }
        case batteryLevel:
            batteryPercent = data.first.map(Int.init)
        case pmdControlUUID:
            awaitingResponse = false
            if let r = PolarPMD.ControlPointResponse(bytes: [UInt8](data)) {
                let started = r.opCode == PolarPMD.OpCode.start.rawValue
                if r.opCode == PolarPMD.OpCode.start.rawValue || r.opCode == PolarPMD.OpCode.stop.rawValue {
                    if r.measurement == PolarPMD.Measurement.ecg.rawValue { ecgStreaming = started && r.succeeded }
                    if r.measurement == PolarPMD.Measurement.acc.rawValue { accStreaming = started && r.succeeded }
                    if !r.succeeded { statusMessage = "Strap refused stream \(r.measurement) (error \(r.errorCode))" }
                }
            }
            sendNextCommand()
        case pmdDataUUID:
            switch PolarPMD.parseFrame([UInt8](data)) {
            case .ecg(let f): onECG?(f, now)
            case .acc(let f): onACC?(f, now)
            default: break
            }
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error, characteristic.uuid == pmdControlUUID {
            awaitingResponse = false
            statusMessage = "Stream command failed: \(error.localizedDescription)"
            sendNextCommand()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if error == nil { rssi = RSSI.intValue }
    }
}
