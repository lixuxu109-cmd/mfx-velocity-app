import Foundation

/// The MFX (Move FactorX) wire protocol, as confirmed against real captures
/// (see `docs/MFX-PROTOCOL.md`).
///
/// The sensor exposes three vendor services on top of the standard Battery /
/// Device Information ones:
///
/// | service | purpose |
/// | --- | --- |
/// | `9949E900-…` | identity (serial, firmware state) — read only |
/// | `9949EB00-…` | configuration / IMU register map — read + write |
/// | `9949EA00-…` | **live stream** — `EA03` accelerometer, `EA04` gyroscope, `EA01`/`EA02` control flags |
///
/// The data characteristics are *notify* characteristics. The vendor app opens
/// the stream by writing a single `0x01` byte to the control flags; afterwards
/// `EA03` pushes 20-byte packets at roughly 22–33 Hz.
///
/// Packet layout (`EA03`, 20 bytes):
///
/// ```
/// offset 0..1   UInt16 LE   packet counter (wraps at 16 bit)
/// offset 2..19  Int16 LE×9  three (X, Y, Z) readings — averaged for noise
///                            reduction; the effective rate is the packet rate
/// ```
///
/// Resolution is **0.1 mg per LSB** — a resting sensor reports |g| ≈ 9000–14000
/// LSB depending on mounting angle and unit tolerance.
public enum MFXProtocol {

    /// Shared 128-bit base UUID used by the vendor services.
    public static let baseUUID = "2199-11E5-B753-0002A5D5C51B"

    public static let identityServiceUUID = "9949E900-2199-11E5-B753-0002A5D5C51B"
    public static let dataServiceUUID = "9949EA00-2199-11E5-B753-0002A5D5C51B"
    public static let configurationServiceUUID = "9949EB00-2199-11E5-B753-0002A5D5C51B"

    /// Accelerometer stream — the channel motion capture is built on.
    public static let accelerometerCharacteristicUUID = "9949EA03-2199-11E5-B753-0002A5D5C51B"
    /// Gyroscope stream (same 20-byte layout, same rate). Fed into the
    /// engine's gravity propagation; disabled by default until its scale is
    /// calibrated with a controlled rotation.
    public static let gyroscopeCharacteristicUUID = "9949EA04-2199-11E5-B753-0002A5D5C51B"

    /// Write a single `0x01` byte here to let the sensor start streaming.
    public static let streamEnableCharacteristicUUIDs = [
        "9949EA01-2199-11E5-B753-0002A5D5C51B",
        "9949EA02-2199-11E5-B753-0002A5D5C51B"
    ]

    /// One LSB is 0.1 mg, so 1 g ≈ 10000 LSB.
    public static let lsbPerG: Double = 10000

    /// Byte length of one accelerometer / gyroscope packet.
    public static let packetLength = 20

    /// Accelerometer samples carried by one packet.
    public static let samplesPerPacket = 3

    // MARK: - UUID matching

    public static func normalized(_ uuid: String) -> String {
        uuid.uppercased()
    }

    public static func isAccelerometer(_ uuid: String) -> Bool {
        normalized(uuid) == accelerometerCharacteristicUUID
    }

    public static func isGyroscope(_ uuid: String) -> Bool {
        normalized(uuid) == gyroscopeCharacteristicUUID
    }

    public static func isStreamControl(_ uuid: String) -> Bool {
        streamEnableCharacteristicUUIDs.contains(normalized(uuid))
    }

    /// True for the live-stream characteristics the app subscribes eagerly.
    public static func isLiveStream(_ uuid: String) -> Bool {
        isAccelerometer(uuid) || isGyroscope(uuid)
    }

    /// True for any service of the vendor family (`9949…`). Used by the GATT
    /// diagnostic to tell "MFX present" from "Apple standard only".
    public static func isVendorService(_ uuid: String) -> Bool {
        normalized(uuid).hasPrefix("9949")
    }

    // MARK: - Accelerometer packets

    /// One decoded accelerometer packet: the packet counter plus the average of
    /// the three samples the packet carries, in raw LSB (0.1 mg).
    public struct AccelerometerPacket: Equatable, Sendable {
        public let counter: UInt16
        public let x: Double
        public let y: Double
        public let z: Double
        public let sampleCount: Int

        public init(counter: UInt16, x: Double, y: Double, z: Double, sampleCount: Int = 3) {
            self.counter = counter
            self.x = x
            self.y = y
            self.z = z
            self.sampleCount = sampleCount
        }

        /// Magnitude in LSB — ≈ 10000 at rest on an ideal sensor.
        public var magnitude: Double {
            (x * x + y * y + z * z).squareRoot()
        }

        /// The three axis values as an array, in the order the engine expects.
        public var axes: [Double] { [x, y, z] }
    }

    /// Decode a 20-byte accelerometer packet into the **three individual
    /// samples** it carries (oldest first). Averaging them (what the app used
    /// to do) throws away two thirds of the information: the sensor samples at
    /// roughly 66–100 Hz, so the motion engine integrates at that rate instead
    /// of the 22–33 Hz packet rate.
    public static func decodeAccelerometerSamples(_ data: Data) -> [AccelerometerPacket] {
        guard data.count >= packetLength else { return [] }
        let bytes = [UInt8](data.prefix(packetLength))
        let counter = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        return (0..<3).map { group in
            func value(_ axis: Int) -> Double {
                let offset = 2 + group * 6 + axis * 2
                let raw = Int16(bitPattern: UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8))
                return Double(raw)
            }
            return AccelerometerPacket(
                counter: counter,
                x: value(0),
                y: value(1),
                z: value(2),
                sampleCount: 1
            )
        }
    }

    /// Decode a 20-byte accelerometer packet. Returns nil for short or
    /// truncated payloads (headers, keep-alives, MTU-truncated fragments).
    public static func decodeAccelerometer(_ data: Data) -> AccelerometerPacket? {
        guard data.count >= packetLength else { return nil }
        let bytes = [UInt8](data.prefix(packetLength))
        let counter = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)

        var sums = [Double](repeating: 0, count: 3)
        for group in 0..<3 {
            for axis in 0..<3 {
                let offset = 2 + group * 6 + axis * 2
                let raw = Int16(bitPattern: UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8))
                sums[axis] += Double(raw)
            }
        }
        return AccelerometerPacket(
            counter: counter,
            x: sums[0] / 3,
            y: sums[1] / 3,
            z: sums[2] / 3
        )
    }

    /// Encode a packet the way the sensor does (3 identical samples). Used by
    /// the demo playback and the tests so they travel the production path.
    public static func encodeAccelerometer(
        counter: UInt16,
        x: Double,
        y: Double,
        z: Double
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: packetLength)
        bytes[0] = UInt8(counter & 0xff)
        bytes[1] = UInt8((counter >> 8) & 0xff)
        for group in 0..<3 {
            for (axis, value) in [x, y, z].enumerated() {
                let clamped = Int16(clamping: Int(value.rounded()))
                let offset = 2 + group * 6 + axis * 2
                bytes[offset] = UInt8(UInt16(bitPattern: clamped) & 0xff)
                bytes[offset + 1] = UInt8((UInt16(bitPattern: clamped) >> 8) & 0xff)
            }
        }
        return Data(bytes)
    }
}