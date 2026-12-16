import AppKit
import MacRestCore
import SwiftUI

/// Catppuccin, matching the terminal and MacStatus: Latte in light mode,
/// Mocha in dark. Colour is reserved for something going wrong; a healthy
/// reading is drawn in the system's own primary and secondary.
enum Theme {
    /// Latte's peach is 3:1 on white, too faint for text: the light variant
    /// is a darker orange (5.2:1). Increase Contrast darkens or lightens both.
    static let warning = dynamic(light: 0xC2410C, dark: 0xFAB387, lightHigh: 0x9A3412, darkHigh: 0xFDD0A8)
    static let error = dynamic(light: 0xD20F39, dark: 0xF38BA8, lightHigh: 0xA00B2B, darkHigh: 0xF8B4C6)
    /// Empty bar and tile fills: stronger under Increase Contrast, where the
    /// usual 9% all but disappears.
    static let track = adaptive(light: .labelColor.withAlphaComponent(0.09), dark: .labelColor.withAlphaComponent(0.09),
                                lightHigh: .labelColor.withAlphaComponent(0.22), darkHigh: .labelColor.withAlphaComponent(0.22))

    static func color(_ severity: Severity) -> Color {
        switch severity {
        case .ok: .primary
        case .warning, .unknown: warning
        case .error: error
        }
    }

    /// For icons and secondary text: healthy is secondary, not primary.
    static func tint(_ severity: Severity) -> Color {
        severity == .ok ? .secondary : color(severity)
    }

    private static func dynamic(light: UInt32, dark: UInt32, lightHigh: UInt32, darkHigh: UInt32) -> Color {
        adaptive(light: NSColor(hex: light), dark: NSColor(hex: dark), lightHigh: NSColor(hex: lightHigh), darkHigh: NSColor(hex: darkHigh))
    }

    /// The one place that tells light, dark and their Increase Contrast forms
    /// apart. The four colours are built once; resolving only picks one.
    private static func adaptive(light: NSColor, dark: NSColor, lightHigh: NSColor, darkHigh: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                               .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: dark
            case .accessibilityHighContrastDarkAqua: darkHigh
            case .accessibilityHighContrastAqua: lightHigh
            default: light
            }
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// On the macOS 27 SDK `@State` resolves to a macro whose implementation ships
/// only with the full Xcode, so the Command Line Tools cannot build a view
/// that uses it. The property wrapper it expands to is still public, and a
/// typealias reaches it without the macro. Use `@ViewState` for `@State`.
typealias ViewState<Value> = SwiftUI.State<Value>

extension Overview {
    /// The menu bar glyph: the state is carried by the silhouette, so it reads
    /// in the menu bar's monochrome.
    var menuSymbol: String {
        if running { return "arrow.triangle.2.circlepath" }
        switch severity {
        case .ok: return "clock.arrow.circlepath"
        case .warning: return "clock.badge.exclamationmark"
        case .error: return "exclamationmark.arrow.circlepath"
        case .unknown: return "clock.badge.questionmark"
        }
    }

    var symbol: String {
        switch severity {
        case .ok: running ? "arrow.triangle.2.circlepath" : "checkmark.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .unknown: "questionmark.circle.fill"
        }
    }
}

