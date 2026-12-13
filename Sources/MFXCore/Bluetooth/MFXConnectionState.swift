import Foundation

/// Lifecycle of the link to the MFX sensor, in the order the app walks it:
/// scan → connect → discover services → subscribe → live stream.
public enum MFXConnectionState: Equatable, Sendable {
    /// No central manager activity yet (or the user disconnected).
    case idle
    /// Scanning for nearby peripherals.
    case scanning
    /// Connecting to a named peripheral.
    case connecting(name: String)
    /// Connected; enumerating the GATT tree.
    case discoveringServices
    /// Services found; subscribing to the notification characteristics.
    case subscribing
    /// Subscribed — frames should be flowing.
    case ready
    /// The peripheral went away (out of range, power cycle, user action).
    case disconnected
    /// A recoverable failure with a human-readable reason.
    case failed(String)

    /// True while a connection attempt is in flight (used to disable buttons).
    public var isBusy: Bool {
        switch self {
        case .scanning, .connecting, .discoveringServices, .subscribing:
            return true
        case .idle, .ready, .disconnected, .failed:
            return false
        }
    }

    /// True when the app is receiving (or is about to receive) frames.
    public var isLive: Bool { self == .ready }
}