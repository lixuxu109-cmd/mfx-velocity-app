import Foundation
import CoreBluetooth

/// Known/rumored service UUIDs for the MFX device.
/// These are placeholders until reverse engineering confirms the real ones.
public enum MFXServiceUUIDs {
    /// Main data service — to be confirmed via nRF Connect sniffing.
    static let dataService: CBUUID = CBUUID(string: "0000FFF0-0000-1000-8000-00805F9B34FB")
    /// Velocity/distance data characteristic — to be confirmed.
    static let velocityCharacteristic: CBUUID = CBUUID(string: "0000FFF1-0000-1000-8000-00805F9B34FB")
}

/// Errors that can occur during BLE operations.
public enum MFXBLEError: Error, LocalizedError {
    case bluetoothUnavailable
    case scanningFailed(Error)
    case connectionFailed(Error)
    case serviceDiscoveryFailed
    case characteristicNotFound
    case notificationSetupFailed
    case deviceDisconnectedUnexpectedly

    public var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable: return "蓝牙不可用，请检查设备蓝牙开关。"
        case .scanningFailed(let e): return "扫描失败：\(e.localizedDescription)"
        case .connectionFailed(let e): return "连接失败：\(e.localizedDescription)"
        case .serviceDiscoveryFailed: return "服务发现失败。"
        case .characteristicNotFound: return "未找到数据特征。"
        case .notificationSetupFailed: return "订阅通知失败。"
        case .deviceDisconnectedUnexpectedly: return "设备意外断开。"
        }
    }
}

/// State of the BLE connection to the MFX device.
public enum MFXConnectionState: Equatable {
    case idle
    case scanning
    case connecting
    case discoveringServices
    case subscribed
    case disconnected
    case error(String)
}

/// Central manager wrapper: scan → connect → discover → subscribe.
/// Emits raw data packets via `onRawData` once subscribed.
public final class MFXBLEClient: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    @Published public private(set) var connectionState: MFXConnectionState = .idle

    /// Raw notification payloads from the device. Parsed downstream by `MFXDataParser`.
    public var onRawData: ((Data) -> Void)?

    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var dataCharacteristic: CBCharacteristic?

    private var pendingScanCompletion: ((CBPeripheral) -> Void)?
    /// First peripheral seen during the current scan — fallback when no name matches.
    private var firstDiscoveredPeripheral: CBPeripheral?

    public override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: - Scanning

    public func startScan(seconds: Double = 8) {
        guard centralManager.state == .poweredOn else {
            connectionState = .error(MFXBLEError.bluetoothUnavailable.localizedDescription)
            return
        }
        connectionState = .scanning
        pendingScanCompletion = nil
        firstDiscoveredPeripheral = nil
        centralManager.scanForPeripherals(withServices: nil, options: nil)
        // Auto-stop after the timeout; first matching device wins.
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            self.centralManager.stopScan()
            // No name match appeared — fall back to the first discovered peripheral.
            if let completion = self.pendingScanCompletion,
               let peripheral = self.firstDiscoveredPeripheral {
                self.pendingScanCompletion = nil
                completion(peripheral)
            }
        }
    }

    /// Scan and connect to the first peripheral whose name contains "MFX" (case-insensitive).
    /// Falls back to the first discovered peripheral if no name match appears.
    public func connectFirstDevice(timeout: Double = 10) {
        startScan(seconds: timeout)
        pendingScanCompletion = { [weak self] peripheral in
            self?.connect(peripheral)
        }
    }

    /// Stop scanning and connect to the given peripheral.
    public func connect(_ peripheral: CBPeripheral) {
        connectionState = .connecting
        centralManager.connect(peripheral, options: nil)
    }

    // MARK: - CoreBluetooth delegates

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            connectionState = .error(MFXBLEError.bluetoothUnavailable.localizedDescription)
        }
    }

    public func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        // Prefer devices advertising an MFX-ish name; otherwise take the first one.
        guard pendingScanCompletion != nil else { return }
        if firstDiscoveredPeripheral == nil {
            firstDiscoveredPeripheral = peripheral
        }
        let name = peripheral.name ?? ""
        if name.localizedCaseInsensitiveContains("MFX") ||
           name.localizedCaseInsensitiveContains("MoveFactor") {
            central.stopScan()
            pendingScanCompletion?(peripheral)
            pendingScanCompletion = nil
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectionState = .discoveringServices
        peripheral.delegate = self
        peripheral.discoverServices([MFXServiceUUIDs.dataService])
    }

    public func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        connectionState = .error(error?.localizedDescription
                                 ?? MFXBLEError.connectionFailed(
                                        NSError(domain: "MFXBLE", code: -1)).localizedDescription)
    }

    public func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        connectionState = .disconnected
        onRawData = nil
    }

    // MARK: - Peripheral delegates

    public func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverServices error: Error?) {
        if let error = error {
            connectionState = .error(error.localizedDescription)
            return
        }
        guard let services = peripheral.services,
              services.contains(where: { $0.uuid == MFXServiceUUIDs.dataService }) else {
            // Service not in the known list — dump discovered UUIDs for the
            // reverse-engineering step, then surface the error.
            let found = peripheral.services?.map(\.uuid.uuidString) ?? []
            connectionState = .error("服务发现异常，已见 UUID: \(found)")
            return
        }
        guard let dataService = services.first(where: { $0.uuid == MFXServiceUUIDs.dataService }) else {
            connectionState = .error(MFXBLEError.serviceDiscoveryFailed.localizedDescription)
            return
        }
        peripheral.discoverCharacteristics([MFXServiceUUIDs.velocityCharacteristic], for: dataService)
    }

    public func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error = error {
            connectionState = .error(error.localizedDescription)
            return
        }
        guard let characteristics = service.characteristics else {
            connectionState = .error(MFXBLEError.characteristicNotFound.localizedDescription)
            return
        }
        // Pick the first readable/notify characteristic as the data channel.
        guard let target = characteristics.first(where: { $0.properties.contains(.notify) }) else {
            connectionState = .error(MFXBLEError.characteristicNotFound.localizedDescription)
            return
        }
        dataCharacteristic = target
        peripheral.setNotifyValue(true, for: target)
    }

    public func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            connectionState = .error(error.localizedDescription)
            return
        }
        connectionState = .subscribed
    }

    public func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            connectionState = .error(error.localizedDescription)
            return
        }
        guard characteristic.uuid == dataCharacteristic?.uuid,
              let data = characteristic.value else { return }
        onRawData?(data)
    }
}
