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
/// The client is protocol-agnostic in the bytes it forwards, but not in how it
/// connects: the MFX firmware only streams once its live characteristics are
/// subscribed **and** the vendor app has written the start flag. That detail is
/// what `docs/MFX-PROTOCOL.md` documents and what this class implements:
///
/// 1. discover services (retry once if only Apple services appear — the vendor
///    services are sometimes exposed a second after the link is up),
/// 2. subscribe to the live-stream characteristics first (`9949EA03` / `EA04`),
///    one at a time, watching each confirmation,
/// 3. if no accelerometer frame arrives within a couple of seconds, write
///    `0x01` to the stream-enable flags (`9949EA01` / `EA02`) and try again.
///
/// Every raw payload goes to `onFrame` together with its characteristic UUID;
/// `MFXSessionRecorder` only feeds the accelerometer channel into the motion
/// engine. Per-characteristic counters are published for the GATT diagnostic.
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
    /// Raw frames received in this app run (all characteristics).
    @Published public private(set) var frameCount: Int = 0
    /// Timestamp of the most recent frame (nil before the first one).
    @Published public private(set) var lastFrameAt: Date?
    /// Frames per characteristic UUID (short form is enough for the UI).
    @Published public private(set) var frameCounts: [String: Int] = [:]
    /// Last payload per characteristic, as a short hex string (diagnostic feed).
    @Published public private(set) var lastFrameHex: [String: String] = [:]
    /// Characteristics that are actually subscribed right now.
    @Published public private(set) var subscribedCharacteristics: [String] = []
    /// How many times the "start streaming" command was written.
    @Published public private(set) var streamActivationAttempts: Int = 0
    /// True once the accelerometer channel has delivered at least one frame.
    @Published public private(set) var dataStreamIsLive = false
    /// Standard Device Information (0x180A) fields read from the peripheral.
    /// Cleared when a new link connects; the last value survives a disconnect
    /// so the session archive can still name the unit that produced the data.
    @Published public private(set) var deviceInfo: MFXDeviceInfo?

    /// Raw payload sink: `(characteristicUUID, payload)`.
    public var onFrame: ((String, Data) -> Void)?

    /// Name fragments used to pick the MFX device out of a crowded scan.
    public static let nameHints = ["mfx", "move factor", "movefactor", "mfx-sport", "vbt"]

    /// `UserDefaults` key remembering the last connected peripheral.
    public static let lastDeviceDefaultsKey = "com.mfx.lastConnectedDeviceID"

    private var central: CBCentralManager?
    private var activePeripheral: CBPeripheral?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var pendingServiceDiscoveries = 0
    /// Notify characteristics found while walking the GATT tree.
    private var discoveredNotifyCharacteristics: [CBCharacteristic] = []
    /// `9949EA01` / `EA02` — write `0x01` to ask the sensor to stream.
    private var controlCharacteristics: [CBCharacteristic] = []
    /// Characteristics still waiting for `setNotifyValue`.
    private var subscribeQueue: [CBCharacteristic] = []
    /// Characteristic whose subscription confirmation is outstanding.
    private var pendingSubscription: CBCharacteristic?
    /// Count of subscriptions the peripheral refused.
    private var subscriptionErrorCount = 0
    /// Subscriptions we tried to open (confirmations included).
    private var subscriptionAttemptCount = 0
    private var subscriptionWatchdog: DispatchWorkItem?
    private var activationTimer: DispatchWorkItem?
    private var serviceRetryCount = 0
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
        cancelSubscriptionWork()
        cancelActivationWork()
        autoConnectOnDiscovery = false
        pendingReconnect = nil
        if let peripheral = activePeripheral, peripheral.state != .disconnected {
            central?.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        discoveredNotifyCharacteristics.removeAll()
        subscribeQueue.removeAll()
        controlCharacteristics.removeAll()
        subscribedCharacteristics.removeAll()
        subscriptionErrorCount = 0
        subscriptionAttemptCount = 0
        pendingServiceDiscoveries = 0
        dataStreamIsLive = false
        state = .idle
    }

    // MARK: - Stream activation

    /// Ask the sensor to start pushing data. The vendor app does this by
    /// writing a single `0x01` to the stream-enable flags; without it the
    /// firmware stays silent on every notify characteristic.
    ///
    /// Safe to call repeatedly — the UI exposes it as "重新激活数据流".
    public func activateStream() {
        guard let peripheral = activePeripheral, peripheral.state == .connected else { return }
        guard !controlCharacteristics.isEmpty else {
            streamActivationAttempts += 1
            return
        }
        streamActivationAttempts += 1
        for characteristic in controlCharacteristics {
            let type: CBCharacteristicWriteType =
                characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
            peripheral.writeValue(Data([0x01]), for: characteristic, type: type)
        }
        scheduleActivationCheck()
    }

    private func cancelActivationWork() {
        activationTimer?.cancel()
        activationTimer = nil
    }

    /// Watch for the first accelerometer frame; if it does not arrive, write
    /// the start flag (up to two attempts) instead of leaving the user with a
    /// "connected but silent" screen.
    private func scheduleActivationCheck() {
        cancelActivationWork()
        guard streamActivationAttempts < 2 else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.state == .ready, !self.dataStreamIsLive else { return }
            self.activateStream()
        }
        activationTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    }

    // MARK: - Frame injection (demo playback / tests)

    /// Push an accelerometer packet through the same sink the BLE notifications
    /// use. Returns false when no consumer is attached.
    @discardableResult
    public func simulate(_ frame: Data) -> Bool {
        guard let sink = onFrame else { return false }
        let uuid = MFXProtocol.accelerometerCharacteristicUUID
        noteFrame(characteristic: uuid, data: frame)
        sink(uuid, frame)
        return true
    }

    private func noteFrame(characteristic uuid: String, data: Data) {
        let key = MFXProtocol.normalized(uuid)
        frameCount += 1
        lastFrameAt = Date()
        frameCounts[key, default: 0] += 1
        lastFrameHex[key] = data.prefix(6).map { String(format: "%02x", $0) }.joined(separator: " ")
        if MFXProtocol.isAccelerometer(key), !dataStreamIsLive {
            dataStreamIsLive = true
            cancelActivationWork()
        }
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

    // MARK: - Device Information (standard service 0x180A)

    private static let standardBaseSuffix = "-0000-1000-8000-00805F9B34FB"

    /// CoreBluetooth prints 16-bit UUIDs as `2A24` and 128-bit ones in full;
    /// reduce either form to the four hex digits of the Bluetooth base UUID.
    static func shortUUID(_ uuid: String) -> String? {
        let upper = MFXProtocol.normalized(uuid)
        if upper.count == 4 { return upper }
        if upper.count == 8 { return String(upper.suffix(4)) }
        guard upper.hasSuffix(standardBaseSuffix) else { return nil }
        let prefix = String(upper.dropLast(standardBaseSuffix.count))
        guard prefix.count == 8 else { return nil }
        return String(prefix.suffix(4))
    }

    static func isDeviceInformationService(_ uuid: String) -> Bool {
        shortUUID(uuid) == "180A"
    }

    /// `2A24` Model Number, `2A25` Serial Number, `2A26` Firmware Revision,
    /// `2A29` Manufacturer Name.
    static func deviceInfoField(for uuid: String) -> String? {
        guard let short = shortUUID(uuid) else { return nil }
        switch short {
        case "2A24", "2A25", "2A26", "2A29":
            return short
        default:
            return nil
        }
    }

    /// Pure parser shared with the unit tests (no CoreBluetooth required).
    /// Device Information strings are UTF-8 and may be NUL padded.
    @discardableResult
    static func parseDeviceInformation(
        uuid: String,
        data: Data,
        into info: inout MFXDeviceInfo
    ) -> Bool {
        guard let field = deviceInfoField(for: uuid),
              let raw = String(data: data, encoding: .utf8)
        else { return false }
        let value = raw.trimmingCharacters(
            in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines)
        )
        guard !value.isEmpty else { return true }
        switch field {
        case "2A24": info.model = value
        case "2A25": info.serial = value
        case "2A26": info.firmware = value
        case "2A29": info.manufacturer = value
        default: return false
        }
        return true
    }

    private func absorbDeviceInformation(uuid: String, data: Data) {
        var info = deviceInfo ?? MFXDeviceInfo()
        guard Self.parseDeviceInformation(uuid: uuid, data: data, into: &info) else { return }
        deviceInfo = info.isEmpty ? nil : info
    }

    private func requestDeviceInformation(
        _ characteristics: [CBCharacteristic],
        of service: CBService,
        on peripheral: CBPeripheral
    ) {
        guard Self.isDeviceInformationService(service.uuid.uuidString) else { return }
        for characteristic in characteristics
        where characteristic.properties.contains(.read)
            && Self.deviceInfoField(for: characteristic.uuid.uuidString) != nil {
            peripheral.readValue(for: characteristic)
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
        frameCounts.removeAll()
        lastFrameHex.removeAll()
        subscribedCharacteristics.removeAll()
        discoveredNotifyCharacteristics.removeAll()
        subscribeQueue.removeAll()
        controlCharacteristics.removeAll()
        pendingServiceDiscoveries = 0
        serviceRetryCount = 0
        streamActivationAttempts = 0
        dataStreamIsLive = false
        deviceInfo = nil
        lastConnectedDeviceName = peripheral.name
        UserDefaults.standard.set(
            peripheral.identifier.uuidString,
            forKey: Self.lastDeviceDefaultsKey
        )
        peripheral.delegate = self
        if let services = peripheral.services, !services.isEmpty {
            adoptServices(services, on: peripheral)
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
        cancelSubscriptionWork()
        cancelActivationWork()
        activePeripheral = nil
        discoveredNotifyCharacteristics.removeAll()
        subscribeQueue.removeAll()
        controlCharacteristics.removeAll()
        pendingServiceDiscoveries = 0
        dataStreamIsLive = false
        state = .disconnected
    }

    private func adoptServices(_ services: [CBService], on peripheral: CBPeripheral) {
        gattServices = services.map { MFXGATTService(uuid: $0.uuid.uuidString) }
        beginSubscribing(services, on: peripheral)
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
            state = .failed("设备没有暴露任何 GATT 服务。请重新上电后再试。")
            return
        }
        adoptServices(services, on: peripheral)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        pendingServiceDiscoveries -= 1

        let characteristics = service.characteristics ?? []
        let discovered = characteristics.map { characteristic -> MFXGATTCharacteristic in
            var properties: [String] = []
            let flags = characteristic.properties
            if flags.contains(.read) { properties.append("read") }
            if flags.contains(.write) { properties.append("write") }
            if flags.contains(.writeWithoutResponse) { properties.append("write-no-resp") }
            if flags.contains(.notify) { properties.append("notify") }
            if flags.contains(.indicate) { properties.append("indicate") }
            var model = MFXGATTCharacteristic(
                uuid: characteristic.uuid.uuidString,
                properties: properties
            )
            model.frameCount = frameCounts[MFXProtocol.normalized(characteristic.uuid.uuidString)] ?? 0
            return model
        }
        if let index = gattServices.firstIndex(where: { $0.uuid == service.uuid.uuidString }) {
            gattServices[index].characteristics = discovered
        }

        for characteristic in characteristics {
            let uuid = characteristic.uuid.uuidString
            if characteristic.properties.contains(.notify)
                || characteristic.properties.contains(.indicate) {
                if !discoveredNotifyCharacteristics.contains(where: { $0.uuid == characteristic.uuid }) {
                    discoveredNotifyCharacteristics.append(characteristic)
                }
            }
            if MFXProtocol.isStreamControl(uuid),
               !controlCharacteristics.contains(where: { $0.uuid == characteristic.uuid }) {
                controlCharacteristics.append(characteristic)
            }
        }

        // 0x180A is read-only and never notified: request the four identity
        // strings as soon as the standard service is enumerated. Failure of
        // one read just leaves that optional field nil.
        requestDeviceInformation(characteristics, of: service, on: peripheral)

        guard pendingServiceDiscoveries <= 0 else { return }
        startSubscriptions(on: peripheral)
    }

    /// Subscribe to the live-stream characteristics first, one at a time.
    ///
    /// Bursting a CCCD write for every notifiable characteristic (the old
    /// behaviour: 29 writes in a single run loop turn) leaves this firmware
    /// silent — the vendor app subscribes sequentially, and so do we.
    private func startSubscriptions(on peripheral: CBPeripheral) {
        cancelSubscriptionWork()

        // Some firmware revisions only expose the vendor services once the link
        // has settled: enumerate again before concluding they are absent. This
        // is deterministic — the retry happens here, before any CCCD write.
        if !gattServices.contains(where: \.isVendorService), serviceRetryCount < 2 {
            serviceRetryCount += 1
            state = .discoveringServices
            peripheral.discoverServices(nil)
            return
        }

        let liveStream = discoveredNotifyCharacteristics.filter {
            MFXProtocol.isLiveStream($0.uuid.uuidString)
        }
        // Prefer the accelerator, then the gyroscope; if this unit exposes no
        // vendor stream at all, fall back to every notifiable characteristic
        // (a different sensor backend may still work).
        let ordered: [CBCharacteristic]
        if liveStream.isEmpty {
            ordered = discoveredNotifyCharacteristics.sorted {
                $0.uuid.uuidString < $1.uuid.uuidString
            }
        } else {
            ordered = liveStream.sorted { lhs, rhs in
                let left = MFXProtocol.isAccelerometer(lhs.uuid.uuidString) ? 0 : 1
                let right = MFXProtocol.isAccelerometer(rhs.uuid.uuidString) ? 0 : 1
                return left < right
            }
        }

        guard !ordered.isEmpty else {
            state = .failed("没有可订阅的数据特征（设备未暴露 9949EA03）。请重新上电后再试。")
            return
        }

        state = .subscribing
        subscribeQueue = ordered
        subscribeNext(on: peripheral)
    }

    private func subscribeNext(on peripheral: CBPeripheral) {
        guard let characteristic = subscribeQueue.first else {
            finishSubscriptions()
            return
        }
        subscribeQueue.removeFirst()
        pendingSubscription = characteristic
        peripheral.setNotifyValue(true, for: characteristic)

        // Never stall the chain on a confirmation that never comes.
        let watchdog = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral else { return }
            guard self.pendingSubscription?.uuid == characteristic.uuid else { return }
            self.pendingSubscription = nil
            self.subscribeNext(on: peripheral)
        }
        subscriptionWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: watchdog)
    }

    private func finishSubscriptions() {
        cancelSubscriptionWork()
        guard !subscribedCharacteristics.isEmpty else {
            let detail = subscriptionErrorCount > 0
                ? "（设备拒绝了 \(subscriptionErrorCount) 个订阅）"
                : "（设备没有确认订阅）"
            state = .failed("订阅数据特征失败\(detail)，请断开后重连。")
            return
        }
        state = .ready
        scheduleActivationCheck()
    }

    private func cancelSubscriptionWork() {
        subscriptionWatchdog?.cancel()
        subscriptionWatchdog = nil
        pendingSubscription = nil
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        // A read response is not a stream frame: keep it out of frameCount /
        // lastFrameHex and out of the recorder's onFrame sink.
        if Self.deviceInfoField(for: characteristic.uuid.uuidString) != nil {
            guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
            absorbDeviceInformation(uuid: characteristic.uuid.uuidString, data: data)
            return
        }
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        let uuid = characteristic.uuid.uuidString
        noteFrame(characteristic: uuid, data: data)
        onFrame?(MFXProtocol.normalized(uuid), data)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let uuid = MFXProtocol.normalized(characteristic.uuid.uuidString)
        subscriptionAttemptCount += 1
        if error == nil, characteristic.isNotifying,
           !subscribedCharacteristics.contains(uuid) {
            subscribedCharacteristics.append(uuid)
        } else if error != nil {
            subscriptionErrorCount += 1
        }

        guard pendingSubscription?.uuid == characteristic.uuid else { return }
        cancelSubscriptionWork()
        subscribeNext(on: peripheral)
    }
}
