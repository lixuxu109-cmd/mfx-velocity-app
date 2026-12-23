import Foundation

/// Standard Bluetooth Device Information (service 0x180A) fields.
///
/// All fields are optional because older MFX firmware (or a link that dropped
/// before the read completed) may not expose a characteristic. The client
/// clears this structure on a new connection and keeps the last value across a
/// disconnect so the session archive can still record which unit produced it.
public struct MFXDeviceInfo: Codable, Equatable, Sendable {
    /// Model Number String (0x2A24).
    public var model: String?
    /// Firmware Revision String (0x2A26).
    public var firmware: String?
    /// Serial Number String (0x2A25).
    public var serial: String?
    /// Manufacturer Name String (0x2A29).
    public var manufacturer: String?

    public init(
        model: String? = nil,
        firmware: String? = nil,
        serial: String? = nil,
        manufacturer: String? = nil
    ) {
        self.model = model
        self.firmware = firmware
        self.serial = serial
        self.manufacturer = manufacturer
    }

    public var isEmpty: Bool {
        (model ?? "").isEmpty && (firmware ?? "").isEmpty
            && (serial ?? "").isEmpty && (manufacturer ?? "").isEmpty
    }
}