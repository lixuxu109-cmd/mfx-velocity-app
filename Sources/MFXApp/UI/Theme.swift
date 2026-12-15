import SwiftUI

/// Visual identity: dark "training floor" palette with an electric-lime accent.
/// Velocity is the hero number, so it is the only thing allowed to shout;
/// everything else stays quiet and low-contrast.
enum Theme {
    /// Electric lime — live velocity and primary actions.
    static let accent = Color(red: 0.706, green: 0.890, blue: 0.239) // #B4E33D
    /// Eccentric (lowering) phase, deliberately quieter than the accent.
    static let eccentric = Color(red: 0.49, green: 0.60, blue: 0.68)
    /// Deep charcoal floor.
    static let floor = Color(red: 0.055, green: 0.062, blue: 0.071)
    /// Raised surface for cards and chips.
    static let surface = Color.white.opacity(0.055)
    /// Hairline separators.
    static let hairline = Color.white.opacity(0.10)

    static let monospaced = Font.system(size: 15, weight: .semibold, design: .monospaced)
}

extension Color {
    /// Backwards-compatible alias used by the first UI pass.
    static let accentLime = Theme.accent
    static let trainingFloor = Theme.floor
}