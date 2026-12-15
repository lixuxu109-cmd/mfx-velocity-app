import Foundation

/// One characteristic of a discovered GATT service.
public struct MFXGATTCharacteristic: Identifiable, Equatable, Sendable {
    public let id: String
    /// UUID as printed by CoreBluetooth (128-bit form).
    public let uuid: String
    /// Human readable property flags, e.g. `["read", "notify"]`.
    public let properties: [String]
    /// Frames received on this characteristic since the link came up.
    public var frameCount: Int

    public init(uuid: String, properties: [String], frameCount: Int = 0) {
        self.id = uuid
        self.uuid = uuid
        self.properties = properties
        self.frameCount = frameCount
    }

    public var isNotifiable: Bool {
        properties.contains("notify") || properties.contains("indicate")
    }

    /// True for the accelerometer stream motion capture is built on.
    public var isLiveStream: Bool {
        MFXProtocol.isLiveStream(uuid)
    }

    public var summary: String {
        properties.isEmpty ? "—" : properties.joined(separator: ", ")
    }
}

/// One service of the discovered GATT tree.
public struct MFXGATTService: Identifiable, Equatable, Sendable {
    public let id: String
    public let uuid: String
    public var characteristics: [MFXGATTCharacteristic]

    public init(uuid: String, characteristics: [MFXGATTCharacteristic] = []) {
        self.id = uuid
        self.uuid = uuid
        self.characteristics = characteristics
    }

    public var notifiableCount: Int {
        characteristics.filter(\.isNotifiable).count
    }

    /// True for the MFX vendor services (`9949E900` / `EA00` / `EB00`).
    public var isVendorService: Bool {
        MFXProtocol.isVendorService(uuid)
    }

    /// True for Apple's standard services (`0x1800` family).
    public var isStandardAppleService: Bool {
        let lower = uuid.lowercased()
        return lower.hasSuffix("00001800-0000-1000-8000-00805f9b34fb")
            || lower.hasSuffix("00001801-0000-1000-8000-00805f9b34fb")
            || lower.hasSuffix("0000180a-0000-1000-8000-00805f9b34fb")
            || lower.hasSuffix("0000180f-0000-1000-8000-00805f9b34fb")
    }
}