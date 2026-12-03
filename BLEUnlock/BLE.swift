import Foundation
import CoreBluetooth
import Accelerate
import OSLog

let proximityLog = OSLog(subsystem: "jp.sone.BLEUnlock", category: "Proximity")

let DeviceInformation = CBUUID(string:"180A")
let ManufacturerName = CBUUID(string:"2A29")
let ModelName = CBUUID(string:"2A24")
let SerialNumber = CBUUID(string:"2A25")
let FirmwareRevision = CBUUID(string:"2A26")
let SoftwareRevision = CBUUID(string:"2A28")
let ExposureNotification = CBUUID(string:"FD6F")

func getMACFromUUID(_ uuid: String) -> String? {
    guard let plist = NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.Bluetooth.plist") else { return nil }
    guard let cbcache = plist["CoreBluetoothCache"] as? NSDictionary else { return nil }
    guard let device = cbcache[uuid] as? NSDictionary else { return nil }
    return device["DeviceAddress"] as? String
}

func getNameFromMAC(_ mac: String) -> String? {
    guard let plist = NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.Bluetooth.plist") else { return nil }
    guard let devcache = plist["DeviceCache"] as? NSDictionary else { return nil }
    guard let device = devcache[mac] as? NSDictionary else { return nil }
    if let name = device["Name"] as? String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed == "" { return nil }
        return trimmed
    }
    return nil
}

class Device: NSObject {
    let uuid : UUID!
    var peripheral : CBPeripheral?
    var manufacture : String?
    var model : String?
    var serialNumber: String?
    var firmwareVersion: String?
    var softwareVersion: String?
    var advData: Data?
    var rssi: Int = 0
    var scanTimer: Timer?
    var macAddr: String?
    var blName: String?

    var displayModel: String? {
        if let mod = model {
            if let appleName = appleDeviceNames[mod] {
                return appleName
            }
            if let manu = manufacture, manu != "Apple Inc." {
                return "\(manu)/\(mod)"
            }
            return mod
        }
        return manufacture
    }

    var displayOSVersion: String? {
        if let sw = softwareVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !sw.isEmpty {
            let lower = sw.lowercased()
            if lower.hasPrefix("ios") || lower.hasPrefix("watchos") || lower.hasPrefix("ipados") || lower.hasPrefix("macos") || lower.hasPrefix("v") {
                return sw
            }
            if let mod = model {
                if mod.hasPrefix("iPhone") { return "iOS \(sw)" }
                if mod.hasPrefix("Watch") { return "watchOS \(sw)" }
                if mod.hasPrefix("iPad") { return "iPadOS \(sw)" }
            }
            return "v\(sw)"
        }
        if let fw = firmwareVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !fw.isEmpty {
            let lower = fw.lowercased()
            if lower.hasPrefix("fw") || lower.hasPrefix("v") {
                return fw
            }
            return "FW \(fw)"
        }
        return nil
    }

    var serialSuffix6: String? {
        guard let sn = serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines), !sn.isEmpty else {
            return nil
        }
        return String(sn.suffix(6)).uppercased()
    }

    var shortIdentifierSuffix6: String {
        _ = description
        if let mac = macAddr {
            let cleaned = mac
                .replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: "-", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            if cleaned.count >= 6 {
                return String(cleaned.suffix(6))
            }
        }
        let cleanedUUID = uuid.uuidString.replacingOccurrences(of: "-", with: "").uppercased()
        return String(cleanedUUID.suffix(6))
    }

    override var description: String {
        get {
            if macAddr == nil || blName == nil {
                if let info = getLEDeviceInfoFromUUID(uuid.description) {
                    blName = info.name
                    macAddr = info.macAddr
                }
            }
            if macAddr == nil {
                macAddr = getMACFromUUID(uuid.description)
            }
            if let mac = macAddr {
                if blName == nil {
                    blName = getNameFromMAC(mac)
                }
                if let name = blName {
                    // If it's just "iPhone" or "iPad", there's a chance we can get the model name in the following code
                    if name != "iPhone" && name != "iPad" {
                        return name
                    }
                }
            }
            if let manu = manufacture {
                if let mod = model {
                    if manu == "Apple Inc." && appleDeviceNames[mod] != nil {
                        return appleDeviceNames[mod]!
                    }
                    return String(format: "%@/%@", manu, mod)
                } else {
                    return manu
                }
            }
            if let name = peripheral?.name {
                if name.trimmingCharacters(in: .whitespaces).count != 0 {
                    return name
                }
            }
            if let mod = model {
                return mod
            }
            // iBeacon
            if let adv = advData {
                if adv.count >= 25 {
                    var iBeaconPrefix : [uint16] = [0x004c, 0x01502]
                    if adv[0...3] == Data(bytes: &iBeaconPrefix, count: 4) {
                        let major = uint16(adv[20]) << 8 | uint16(adv[21])
                        let minor = uint16(adv[22]) << 8 | uint16(adv[23])
                        let tx = Int8(bitPattern: adv[24])
                        let distance = pow(10, Double(Int(tx) - rssi)/20.0)
                        let d = String(format:"%.1f", distance)
                        return "iBeacon [\(major), \(minor)] \(d)m"
                    }
                }
            }
            if let name = blName {
                return name
            }
            if let mac = macAddr {
                return mac // better than uuid
            }
            return uuid.description
        }
    }

    init(uuid _uuid: UUID) {
        uuid = _uuid
    }
}

protocol BLEDelegate {
    func deviceListDidChange()
    func updateRSSI(rssi: Int?, active: Bool)
    func updatePresence(presence: Bool, reason: String)
    func bluetoothPowerWarn()
}

struct WeakSignalDelay {
    private var startedAt: TimeInterval?

    mutating func update(rssi: Int, average: Int, threshold: Int, now: TimeInterval, delay: TimeInterval) -> Bool {
        guard rssi < threshold, average < threshold else {
            startedAt = nil
            return false
        }
        if let startedAt {
            return now - startedAt >= delay
        }
        startedAt = now
        return false
    }
}

class BLE: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var weakSignalDelay = WeakSignalDelay()
    let UNLOCK_DISABLED = 1
    let LOCK_DISABLED = -100
    var centralMgr : CBCentralManager!
    var devices : [UUID : Device] = [:]
    var delegate: BLEDelegate?
    var scanMode = false
    var monitoredUUID: UUID?
    var monitoredPeripheral: CBPeripheral?
    var signalTimer: Timer?
    var presence = false
    var lockRSSI = -80
    var unlockRSSI = -60
    var proximityTimeout = 5.0
    var signalTimeout = 60.0
    var lastReadAt = 0.0
    var lastObservedAt = 0.0
    var lastObservedRSSI: Int?
    var powerWarn = true
    var passiveMode = false
    var thresholdRSSI = -70
    var latestRSSIs: [Double] = []
    var latestN: Int = 5
    var activeModeTimer : Timer? = nil
    var connectionTimer : Timer? = nil

    func scanForPeripherals(restart: Bool = false) {
        guard centralMgr.state == .poweredOn else { return }
        if centralMgr.isScanning {
            guard restart else { return }
            centralMgr.stopScan()
        }
        centralMgr.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        //print("Start scanning")
    }

    func startScanning() {
        scanMode = true
        scanForPeripherals()
    }

    func stopScanning() {
        scanMode = false
        guard centralMgr.state == .poweredOn else { return }
        if activeModeTimer != nil {
            centralMgr.stopScan()
        }
        for device in devices.values {
            if let p = device.peripheral, p != monitoredPeripheral, device.uuid != monitoredUUID {
                centralMgr.cancelPeripheralConnection(p)
            }
        }
    }

    func setPassiveMode(_ mode: Bool) {
        passiveMode = mode
        if passiveMode {
            resumePassiveMonitoring()
            if let p = monitoredPeripheral {
                centralMgr.cancelPeripheralConnection(p)
            }
        }
        scanForPeripherals()
    }

    func startMonitor(uuid: UUID) {
        if centralMgr.state == .poweredOn, let p = monitoredPeripheral {
            centralMgr.cancelPeripheralConnection(p)
        }
        monitoredUUID = uuid
        lastObservedAt = 0
        lastObservedRSSI = nil
        resetSignalHistory()
        signalTimer?.invalidate()
        signalTimer = nil
        presence = true
        monitoredPeripheral = nil
        connectionTimer?.invalidate()
        connectionTimer = nil
        resumePassiveMonitoring()
        connectKnownMonitoredPeripheral()
    }

    private func resetSignalHistory() {
        weakSignalDelay = WeakSignalDelay()
        latestRSSIs.removeAll()
    }

    private func resumePassiveMonitoring() {
        if activeModeTimer != nil {
            resetSignalHistory()
        }
        activeModeTimer?.invalidate()
        activeModeTimer = nil
        scanForPeripherals()
    }

    private func resetSignalTimer() {
        signalTimer?.invalidate()
        signalTimer = Timer.scheduledTimer(withTimeInterval: signalTimeout, repeats: false, block: { _ in
            guard self.centralMgr.state == .poweredOn else { return }
            self.lastObservedAt = 0
            self.lastObservedRSSI = nil
            self.resetSignalHistory()
            self.delegate?.updateRSSI(rssi: nil, active: false)
            if self.presence {
                os_log("Device lost without valid RSSI", log: proximityLog)
                self.presence = false
                self.delegate?.updatePresence(presence: self.presence, reason: "lost")
            }
        })
        if let timer = signalTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            print("Bluetooth powered on")
            if activeModeTimer == nil {
                scanForPeripherals()
            }
            connectKnownMonitoredPeripheral()
            powerWarn = false
        case .poweredOff:
            print("Bluetooth powered off")
            presence = false
            fallthrough
        default:
            lastObservedAt = 0
            lastObservedRSSI = nil
            connectionTimer?.invalidate()
            connectionTimer = nil
            monitoredPeripheral = nil
            resetSignalHistory()
            resumePassiveMonitoring()
            signalTimer?.invalidate()
            signalTimer = nil
            delegate?.updateRSSI(rssi: nil, active: false)
            if central.state == .poweredOff, powerWarn {
                powerWarn = false
                delegate?.bluetoothPowerWarn()
            }
        }
    }
    
    func getEstimatedRSSI(rssi: Int) -> Int {
        if latestRSSIs.count >= latestN {
            latestRSSIs.removeFirst()
        }
        latestRSSIs.append(Double(rssi))
        var mean: Double = 0.0
        var sddev: Double = 0.0
        vDSP_normalizeD(latestRSSIs, 1, nil, 1, &mean, &sddev, vDSP_Length(latestRSSIs.count))
        return Int(mean)
    }

    private func updateMonitoredPeripheral(_ rssi: Int) {
        lastObservedAt = Date().timeIntervalSince1970
        lastObservedRSSI = rssi
        if rssi >= (unlockRSSI == UNLOCK_DISABLED ? lockRSSI : unlockRSSI) && !presence {
            os_log("Device close at %{public}ld dBm", log: proximityLog, rssi)
            presence = true
            resetSignalHistory()
            delegate?.updatePresence(presence: presence, reason: "close")
        }

        let estimatedRSSI = getEstimatedRSSI(rssi: rssi)
        delegate?.updateRSSI(rssi: estimatedRSSI, active: activeModeTimer != nil)
        resetSignalTimer()
        let threshold = lockRSSI == LOCK_DISABLED ? unlockRSSI : lockRSSI
        let active = activeModeTimer != nil
        os_log("RSSI %{public}ld dBm, average %{public}ld dBm, active %{public}d",
               log: proximityLog, type: .debug, rssi, estimatedRSSI, active ? 1 : 0)
        if presence, weakSignalDelay.update(rssi: rssi, average: estimatedRSSI, threshold: threshold,
                                             now: ProcessInfo.processInfo.systemUptime, delay: proximityTimeout) {
            os_log("Device away: RSSI %{public}ld dBm, average %{public}ld dBm, threshold %{public}ld dBm",
                   log: proximityLog, rssi, estimatedRSSI, threshold)
            presence = false
            delegate?.updatePresence(presence: false, reason: "away")
        }
    }

    func resetScanTimer(device: Device) {
        device.scanTimer?.invalidate()
        device.scanTimer = Timer.scheduledTimer(withTimeInterval: signalTimeout, repeats: false, block: { _ in
            if self.centralMgr.state == .poweredOn,
               let p = device.peripheral, p != self.monitoredPeripheral, device.uuid != self.monitoredUUID {
                self.centralMgr.cancelPeripheralConnection(p)
            }
            self.devices.removeValue(forKey: device.uuid)
            self.delegate?.deviceListDidChange()
        })
        if let timer = device.scanTimer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func connectKnownMonitoredPeripheral() {
        guard !passiveMode, centralMgr.state == .poweredOn,
              monitoredPeripheral == nil, let monitoredUUID else { return }
        monitoredPeripheral = centralMgr.retrievePeripherals(withIdentifiers: [monitoredUUID]).first
        connectMonitoredPeripheral()
    }

    private func connectMonitoredPeripheral() {
        guard centralMgr.state == .poweredOn, let p = monitoredPeripheral else { return }

        if p.state == .connected {
            // CoreBluetooth can publish the connected state before delivering didConnect.
            p.delegate = self
            p.readRSSI()
            return
        }

        guard p.state == .disconnected else { return }
        print("Connecting")
        centralMgr.connect(p, options: nil)
        connectionTimer?.invalidate()
        connectionTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false, block: { _ in
            if self.centralMgr.state == .poweredOn, p === self.monitoredPeripheral, p.state == .connecting {
                print("Connection timeout")
                self.centralMgr.cancelPeripheralConnection(p)
            }
        })
        RunLoop.main.add(connectionTimer!, forMode: .common)
    }

    //MARK:- CBCentralManagerDelegate start

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber)
    {
        let rssi = RSSI.intValue
        guard central.state == .poweredOn, (-127 ... -1).contains(rssi) else { return }
        if let uuid = monitoredUUID {
            if peripheral.identifier == uuid {
                if monitoredPeripheral == nil {
                    monitoredPeripheral = peripheral
                }
                if activeModeTimer == nil {
                    //print("Discover \(rssi)dBm")
                    updateMonitoredPeripheral(rssi)
                    if !passiveMode {
                        connectMonitoredPeripheral()
                    }
                }
            }
        }

        if (scanMode) {
            if let uuids = advertisementData["kCBAdvDataServiceUUIDs"] as? [CBUUID] {
                for uuid in uuids {
                    if uuid == ExposureNotification {
                        //print("Device \(peripheral.identifier) Exposure Notification")
                        return
                    }
                }
            }
            let dev = devices[peripheral.identifier]
            var device: Device
            if (dev == nil) {
                device = Device(uuid: peripheral.identifier)
                if (rssi >= thresholdRSSI) {
                    device.peripheral = peripheral
                    device.rssi = rssi
                    device.advData = advertisementData["kCBAdvDataManufacturerData"] as? Data
                    devices[peripheral.identifier] = device
                    if peripheral != monitoredPeripheral && peripheral.identifier != monitoredUUID {
                        central.connect(peripheral, options: nil)
                    }
                    delegate?.deviceListDidChange()
                }
            } else {
                device = dev!
                device.rssi = rssi
                delegate?.deviceListDidChange()
            }
            resetScanTimer(device: device)
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didConnect peripheral: CBPeripheral)
    {
        peripheral.delegate = self
        if scanMode {
            peripheral.discoverServices([DeviceInformation])
        }
        if peripheral === monitoredPeripheral && !passiveMode && peripheral.state == .connected {
            print("Connected")
            connectionTimer?.invalidate()
            connectionTimer = nil
            peripheral.readRSSI()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === monitoredPeripheral else { return }
        resumePassiveMonitoring()
    }

    //MARK:CBCentralManagerDelegate end -
    
    //MARK:- CBPeripheralDelegate start

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, centralMgr.state == .poweredOn, !passiveMode,
              peripheral === monitoredPeripheral, peripheral.state == .connected else { return }
        let rssi = RSSI.intValue
        guard (-127 ... -1).contains(rssi) else { return }
        lastReadAt = ProcessInfo.processInfo.systemUptime

        if activeModeTimer == nil {
            print("Entering active mode")
            resetSignalHistory()
            if !scanMode {
                centralMgr.stopScan()
            }
            activeModeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true, block: { _ in
                if self.centralMgr.state != .poweredOn || ProcessInfo.processInfo.systemUptime >= self.lastReadAt + 10 {
                    print("Falling back to passive mode")
                    if self.centralMgr.state == .poweredOn {
                        self.centralMgr.cancelPeripheralConnection(peripheral)
                    }
                    self.resumePassiveMonitoring()
                } else if peripheral.state == .connected {
                    peripheral.readRSSI()
                } else {
                    self.resumePassiveMonitoring()
                }
            })
            RunLoop.main.add(activeModeTimer!, forMode: .common)
        }
        updateMonitoredPeripheral(rssi)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverServices error: Error?) {
        if let services = peripheral.services {
            for service in services {
                if service.uuid == DeviceInformation {
                    peripheral.discoverCharacteristics([ManufacturerName, ModelName, SerialNumber, FirmwareRevision, SoftwareRevision], for: service)
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?)
    {
        if let chars = service.characteristics {
            for chara in chars {
                if chara.uuid == ManufacturerName || chara.uuid == ModelName || chara.uuid == SerialNumber || chara.uuid == FirmwareRevision || chara.uuid == SoftwareRevision {
                    peripheral.readValue(for:chara)
                }
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?)
    {
        if let value = characteristic.value {
            let str: String? = String(data: value, encoding: .utf8)
            if let s = str?.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))), !s.isEmpty {
                if let device = devices[peripheral.identifier] {
                    if characteristic.uuid == ManufacturerName {
                        device.manufacture = s
                        delegate?.deviceListDidChange()
                    }
                    if characteristic.uuid == ModelName {
                        device.model = s
                        delegate?.deviceListDidChange()
                    }
                    if characteristic.uuid == SerialNumber {
                        device.serialNumber = s
                        delegate?.deviceListDidChange()
                    }
                    if characteristic.uuid == FirmwareRevision {
                        device.firmwareVersion = s
                        delegate?.deviceListDidChange()
                    }
                    if characteristic.uuid == SoftwareRevision {
                        device.softwareVersion = s
                        delegate?.deviceListDidChange()
                    }
                    if device.model != nil && device.peripheral != monitoredPeripheral && device.uuid != monitoredUUID {
                        centralMgr.cancelPeripheralConnection(peripheral)
                    }
                }
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral,
                    didModifyServices invalidatedServices: [CBService])
    {
        peripheral.discoverServices([DeviceInformation])
    }
    //MARK:CBPeripheralDelegate end -

    override init() {
        super.init()
        centralMgr = CBCentralManager(delegate: self, queue: nil)
    }
}
