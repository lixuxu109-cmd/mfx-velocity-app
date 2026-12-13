import Foundation
import CoreBluetooth
import Combine

/// A peripheral seen during a scan.
public struct MFXDiscoveredDevice: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let rssi: Int

    public init(id: UUID, name: String, rssi: Int) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}

/// CoreBluetooth link to the Move FactorX sensor.
///
/// The client is protocol-agnostic: it scans, connects, walks the GATT tree,
/// subscribes to every notify characteristic and forwards raw payloads to
/// `onRawData`. Byte-level interpretation lives in `MFXDataParser`.
///
/// The central manager is created lazily on the first scan: building one at
/// launch parks on the Bluetooth stack (very slow on the simulator, wasteful
/// on device), so the app starts instantly and only pays that cost when the
/// user actually connects.
///
/// All `@Published` state is mutated on the main queue (delegate queue), so
/// SwiftUI observers are safe.
public final class MFXBLEClient: NSObject, ObservableObject {

    /// Current link state, published for the UI.
    @Published public private(set) var state: MFXConnectionState = .idle
    /// Peripherals discovered during the latest scan.
    @Published public private(set) var devices: [MFXDiscoveredDevice] = []
    /// GATT tree of the connected peripheral (empty until services are found).
    @Published public private(set) var gattServices: [MFXGATTService] = []
    /// Name of the peripheral that is (or was last) connected.
    @Published public private(set) var lastConnectedDeviceName: String?
    /// Raw notification frames received in this app run.
    @Published public private(set) var frameCount: Int = 0
    /// Timestamp of the most recent frame (nil before the first one).
    @Published public private(set) var lastFrameAt: Date?

    /// Raw notification payload sink. `MFXSessionRecorder` installs itself here.
    public var onRawData: ((Data) -> Void)?

    /// Name fragments used to pick the MFX device out of a crowded scan.
    public static let nameHints = ["mfx", "move factor", "movefactor", "mfx-sport", "vbt"]

    /// `UserDefaults` key remembering the last connected peripheral.
    public static let lastDeviceDefaultsKey = "com.mfx.lastConnectedDeviceID"

    private var central: CBCentralManager?
    private var activePeripheral: CBPeripheral?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var notifyCharacteristics: [CBCharacteristic] = []
    private var pendingServiceDiscoveries = 0
    /// Set by `connectFirstDevice()` so the first device found in a scan is
    /// connected automatically (one-tap connect flow).
    private var autoConnectOnDiscovery = false
    private var scanTimeoutWorkItem: DispatchWorkItem?
    private var pendingScan = false
    private var pendingScanTimeout: TimeInterval = 8
    /// Peripheral to reconnect once the Bluetooth stack reports poweredOn.
    private var pendingReconnect: UUID?

    public override init() {
        super.init()
    }

    // MARK: - Lazy central manager

    private func ensureCentral() -> CBCentralManager {
        if let central { return central }
        let central = CBCentralManager(delegate: self, queue: .main)
        self.central = central
        return central
    }

    // MARK: - Scanning

    /// Start a scan for nearby peripherals. Stops itself after `timeout`.
    public func startScan(timeout: TimeInterval = 8) {
        pendingScanTimeout = timeout
        let central = ensureCentral()
        switch central.state {
        case .poweredOn:
            beginScan(on: central)
        case .unknown, .resetting:
            // Wait for `centralManagerDidUpdateState` to report poweredOn.
            pendingScan = true
            state = .scanning
        default:
            pendingScan = false
            state = .failed(Self.describe(central.state))
        }
    }

    private func beginScan(on central: CBCentralManager) {
        pendingScan = false
        cancelScanTimeout()
        devices.removeAll()
        discoveredPeripherals.removeAll()
        state = .scanning
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        let timeout = pendingScanTimeout
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stopScanning()
            if self.devices.isEmpty {
                self.state = .failed("没有扫描到设备，请确认传感器已开机并靠近手机。")
            }
        }
        scanTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: item)
    }

    /// Stop scanning without changing an active connection.
    public func stopScanning() {
        cancelScanTimeout()
        central?.stopScan()
        if state == .scanning {
            state = devices.isEmpty ? .idle : .disconnected
        }
    }

    /// One-tap flow: scan, then connect to the first device found.
    public func connectFirstDevice() {
        // Prefer a peripheral whose name looks like an MFX sensor; fall back to
        // the first device in range so a mis-named unit can still be reached.
        let ranked = devices.sorted { lhs, rhs in
            let lhsScore = Self.looksLikeMFX(lhs.name) ? 0 : 1
            let rhsScore = Self.looksLikeMFX(rhs.name) ? 0 : 1
            if lhsScore != rhsScore { return lhsScore < rhsScore }
            return lhs.rssi > rhs.rssi
        }
        if let device = ranked.first {
            connect(device)
            return
        }
        autoConnectOnDiscovery = true
        startScan()
    }

    // MARK: - Known-device reconnect

    /// Last peripheral identifier this app connected to (persisted).
    public static var lastDeviceID: UUID? {
        guard let raw = UserDefaults.standard.string(forKey: lastDeviceDefaultsKey) else {
            return nil
        }
        return UUID(uuidString: raw)
    }

    /// True when a previous connection is remembered and could be retried.
    public var canReconnectLastDevice: Bool {
        Self.lastDeviceID != nil
    }

    /// Retry the last connected peripheral without scanning (much faster than
    /// a full scan when the sensor simply went to sleep).
    /// Returns false when there is no remembered device or it is not nearby.
    @discardableResult
    public func reconnectLastDevice() -> Bool {
        guard let id = Self.lastDeviceID else { return false }
        let central = ensureCentral()
        guard central.state == .poweredOn else {
            pendingReconnect = id
            return true
        }
        return connectKnown(id, on: central)
    }

    private func connectKnown(_ id: UUID, on central: CBCentralManager) -> Bool {
        guard let peripheral = central.retrievePeripherals(withIdentifiers: [id]).first else {
            return false
        }
        cancelScanTimeout()
        central.stopScan()
        activePeripheral = peripheral
        peripheral.delegate = self
        state = .connecting(name: peripheral.name ?? "上次连接的设备")
        central.connect(peripheral, options: nil)
        return true
    }

    /// Loose match of a peripheral name against the known MFX name fragments.
    public static func looksLikeMFX(_ name: String) -> Bool {
        let lower = name.lowercased()
        return nameHints.contains { lower.contains($0) }
    }

    /// Connect to a specific peripheral from the scan list.
    public func connect(_ device: MFXDiscoveredDevice) {
        guard let peripheral = discoveredPeripherals[device.id] else { return }
        cancelScanTimeout()
        central?.stopScan()
        activePeripheral = peripheral
        peripheral.delegate = self
        state = .connecting(name: device.name)
        central?.connect(peripheral, options: nil)
    }

    /// Tear the link down and go back to idle.
    public func disconnect() {
        cancelScanTimeout()
        autoConnectOnDiscovery = false
        pendingReconnect = nil
        if let peripheral = activePeripheral, peripheral.state != .disconnected {
            central?.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        notifyCharacteristics.removeAll()
        pendingServiceDiscoveries = 0
        state = .idle
    }

    // MARK: - Frame injection (demo playback / tests)

    /// Push a raw frame through the same sink the BLE notifications use.
    /// Returns false when no recorder is attached.
    @discardableResult
    public func simulate(_ frame: Data) -> Bool {
        guard let sink = onRawData else { return false }
        frameCount += 1
        lastFrameAt = Date()
        sink(frame)
        return true
    }

    // MARK: - Helpers

    private func cancelScanTimeout() {
        scanTimeoutWorkItem?.cancel()
        scanTimeoutWorkItem = nil
    }

    private func upsert(device: MFXDiscoveredDevice) {
        if let index = devices.firstIndex(where: { $0.id == device.id }) {
            devices[index] = device
        } else {
            devices.append(device)
        }
    }

    static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return ""
        case .poweredOff: return "蓝牙未开启，请在系统设置中打开蓝牙。"
        case .unauthorized: return "蓝牙权限被拒绝，请在系统设置中允许 MFX 使用蓝牙。"
        case .unsupported: return "此设备不支持蓝牙低功耗。"
        case .resetting: return "蓝牙正在重置，请稍后重试。"
        case .unknown: return "蓝牙状态未知，请稍后重试。"
        @unknown default: return "蓝牙不可用。"
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension MFXBLEClient: CBCentralManagerDelegate {

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            if pendingScan || state.isBusy {
                state = .failed(Self.describe(central.state))
            }
            pendingScan = false
            return
        }
        if let id = pendingReconnect {
            pendingReconnect = nil
            if connectKnown(id, on: central) { return }
        }
        if pendingScan {
            beginScan(on: central)
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        // 127 is CoreBluetooth's "RSSI unavailable" marker.
        guard RSSI.intValue != 127 else { return }

        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisedName ?? "未命名设备"
        let device = MFXDiscoveredDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue)

        discoveredPeripherals[peripheral.identifier] = peripheral
        upsert(device: device)

        // Auto-connect only to something that looks like an MFX unit; anything
        // else waits for the user to pick it in the device list.
        if autoConnectOnDiscovery, Self.looksLikeMFX(name) {
            autoConnectOnDiscovery = false
            connect(device)
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        state = .discoveringServices
        gattServices.removeAll()
        lastConnectedDeviceName = peripheral.name
        UserDefaults.standard.set(
            peripheral.identifier.uuidString,
            forKey: Self.lastDeviceDefaultsKey
        )
        peripheral.delegate = self
        if let services = peripheral.services, !services.isEmpty {
            beginSubscribing(services, on: peripheral)
        } else {
            peripheral.discoverServices(nil)
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        activePeripheral = nil
        state = .failed("连接失败：\(error?.localizedDescription ?? "未知原因")")
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        activePeripheral = nil
        notifyCharacteristics.removeAll()
        pendingServiceDiscoveries = 0
        state = .disconnected
    }

    private func beginSubscribing(_ services: [CBService], on peripheral: CBPeripheral) {
        state = .subscribing
        pendingServiceDiscoveries = services.count
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension MFXBLEClient: CBPeripheralDelegate {

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services, !services.isEmpty else {
            state = .failed("设备没有暴露任何 GATT 服务。请在传感器上开始一次测量后重试。")
            return
        }
        gattServices = services.map { MFXGATTService(uuid: $0.uuid.uuidString) }
        beginSubscribing(services, on: peripheral)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        pendingServiceDiscoveries -= 1

        let discovered = (service.characteristics ?? []).map { characteristic -> MFXGATTCharacteristic in
            var properties: [String] = []
            let flags = characteristic.properties
            if flags.contains(.read) { properties.append("read") }
            if flags.contains(.write) { properties.append("write") }
            if flags.contains(.writeWithoutResponse) { properties.append("write-no-resp") }
            if flags.contains(.notify) { properties.append("notify") }
            if flags.contains(.indicate) { properties.append("indicate") }
            return MFXGATTCharacteristic(
                uuid: characteristic.uuid.uuidString,
                properties: properties
            )
        }
        if let index = gattServices.firstIndex(where: { $0.uuid == service.uuid.uuidString }) {
            gattServices[index].characteristics = discovered
        }

        if let characteristics = service.characteristics {
            for characteristic in characteristics
            where characteristic.properties.contains(.notify)
                || characteristic.properties.contains(.indicate) {
                notifyCharacteristics.append(characteristic)
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }

        guard pendingServiceDiscoveries <= 0 else { return }

        if notifyCharacteristics.isEmpty {
            state = .failed("没有可订阅的数据特征。请在传感器上开始一次测量后重试。")
        } else {
            state = .ready
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        frameCount += 1
        lastFrameAt = Date()
        onRawData?(data)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            state = .failed("订阅数据特征失败：\(error.localizedDescription)")
        }
    }
}
