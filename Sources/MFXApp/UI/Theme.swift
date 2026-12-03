import SwiftUI

/// Visual identity: dark "training floor" palette with an electric-lime accent.
/// Velocity = energy, so the live readout carries the accent color; everything
/// else stays quiet so the number is the only thing shouting.
extension Color {
    /// Electric lime — the accent for live velocity and primary actions.
    static let accent = Color(red: 0.706, green: 0.890, blue: 0.239) // #B4E33D

    /// Deep charcoal floor color.
    static let trainingFloor = Color(red: 0.07, green: 0.08, blue: 0.09)
}
