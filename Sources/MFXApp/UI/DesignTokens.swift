import SwiftUI

// MARK: - Direction A · 仪器盘

/// Dark instrument palette used by the live training screen.
enum Instrument {
    static let bg = Color(red: 0.043, green: 0.051, blue: 0.059)       // #0B0D0F
    static let surface = Color(red: 0.078, green: 0.094, blue: 0.106)  // #14181B
    static let surface2 = Color(red: 0.102, green: 0.122, blue: 0.137) // #1A1F23
    static let line = Color.white.opacity(0.10)
    static let lineStrong = Color.white.opacity(0.16)

    static let ink = Color(red: 0.949, green: 0.957, blue: 0.933)     // #F2F4EE
    static let dim = Color.white.opacity(0.58)
    static let dim2 = Color.white.opacity(0.34)

    static let accent = Color(red: 0.706, green: 0.890, blue: 0.239)  // #B4E33D
    static let ecc = Color(red: 0.369, green: 0.498, blue: 0.557)     // #5E7F8E
}

// MARK: - Direction B · 训练日志

/// Warm paper palette used by the session log screen.
enum Paper {
    static let bg = Color(red: 0.965, green: 0.945, blue: 0.902)       // #F6F1E6
    static let bg2 = Color(red: 0.937, green: 0.910, blue: 0.847)      // #EFE8D8

    static let ink = Color(red: 0.090, green: 0.082, blue: 0.059)      // #17150F
    static let ink2 = Color(red: 0.231, green: 0.216, blue: 0.169)     // #3B372B
    static let dim = Color(red: 0.447, green: 0.420, blue: 0.345)      // #726B58
    static let dim2 = Color(red: 0.608, green: 0.573, blue: 0.486)     // #9B927C

    static let line = Color(red: 0.839, green: 0.796, blue: 0.706)     // #D6CBB4
    static let rule = Color(red: 0.169, green: 0.149, blue: 0.098)     // #2B2619
    static let red = Color(red: 0.702, green: 0.208, blue: 0.118)      // #B3351E
}

// MARK: - Type

enum Typeface {
    /// Giant live velocity (SF Pro Display, heavy).
    static func instrumentNumber(_ size: CGFloat) -> Font {
        .system(size: size, weight: .heavy, design: .default)
    }

    /// Tabular numbers in tables and secondary readouts.
    static func instrumentMono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    /// Editorial numerals — Georgia ships with iOS.
    static func paperNumber(_ size: CGFloat) -> Font {
        .custom("Georgia", size: size).weight(.bold)
    }

    /// Chinese editorial text — Songti SC ships with iOS.
    static func paperChinese(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .custom("Songti SC", size: size).weight(weight)
    }
}