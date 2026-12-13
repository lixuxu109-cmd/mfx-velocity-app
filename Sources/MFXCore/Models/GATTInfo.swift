import Foundation

/// One characteristic of a discovered GATT service.
public struct MFXGATTCharacteristic: Identifiable, Equatable, Sendable {
    public let id: String
    /// UUID as printed by CoreBluetooth (128-bit form).
    public let uuid: String
    /// Human readable property flags, e.g. `["read", "notify"]`.
    public let properties: [String]

    public init(uuid: String, properties: [String]) {
        self.id = uuid
        self.uuid = uuid
        self.properties = properties
    }

    public var isNotifiable: Bool {
        properties.contains("notify") || properties.contains("indicate")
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

    /// True for Apple's standard services (`0x1800` family) — the MFX data
    /// service, when the device exposes one, shows up as a vendor UUID here.
    public var isStandardAppleService: Bool {
        let lower = uuid.lowercased()
        return lower.hasSuffix("00001800-0000-1000-8000-00805f9b34fb")
            || lower.hasSuffix("00001801-0000-1000-8000-00805f9b34fb")
            || lower.hasSuffix("0000180a-0000-1000-8000-00805f9b34fb")
            || lower.hasSuffix("0000180f-0000-1000-8000-00805f9b34fb")
    }
}