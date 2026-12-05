import SwiftUI
import UIKit

/// One of the themes from StrawWaffle's Glorp (its `Theme.kt` and
/// userscript), by the name Glorp syncs it under, as `look.mobile.theme`.
/// With none, the app looks as it always has.
struct GlorpTheme: Equatable {
    let id: String
    let light: Bool
    /// The page.
    let bg: UIColor
    /// Settings rows and sheets.
    let surface: UIColor
    /// Pills, cards and fields.
    let raised: UIColor
    /// Buttons, links and everything the app tints.
    let action: UIColor
    let text: UIColor
    let dim: UIColor
    let green: UIColor
    let mention: UIColor
    /// A bar down the left of a line that mentions you.
    let mentionBar: UIColor

    static let all: [GlorpTheme] = [
        GlorpTheme(id: "Glorp", light: false, bg: hex(0x0a0f08), surface: hex(0x131b10), raised: hex(0x1b2716),
                   action: hex(0xb7fa44), text: hex(0xeef6e4), dim: hex(0x9eb38c), green: hex(0x8bd450),
                   mention: hex(0x1f2b0f), mentionBar: hex(0xb7fa44)),
        GlorpTheme(id: "GlorpLight", light: true, bg: hex(0xfbfef5), surface: hex(0xeef6e2), raised: hex(0xd3e5bb),
                   action: hex(0x3f7d12), text: hex(0x1c2a12), dim: hex(0x5d7249), green: hex(0x4e8f1a),
                   mention: hex(0xeaf7d0), mentionBar: hex(0x78b52a)),
        GlorpTheme(id: "DestinyClassic", light: false, bg: hex(0x111111), surface: hex(0x181818), raised: hex(0x2b2b2b),
                   action: hex(0x12a0cb), text: hex(0xdbdbdb), dim: hex(0x8c8c8c), green: hex(0x6ca528),
                   mention: hex(0x1c2733), mentionBar: hex(0x839cb3)),
        GlorpTheme(id: "AerithLight", light: true, bg: hex(0xfaf8e8), surface: hex(0xefecd8), raised: hex(0xdcd6b8),
                   action: hex(0x308fd6), text: hex(0x5a4a38), dim: hex(0x918168), green: hex(0x55a637),
                   mention: hex(0xe4f6f0), mentionBar: hex(0x6de1c1)),
        GlorpTheme(id: "AerithDark", light: false, bg: hex(0x2b3444), surface: hex(0x1f2a3c), raised: hex(0x3b444e),
                   action: hex(0x7bc3e9), text: hex(0xf1ecda), dim: hex(0xb6ae98), green: hex(0x85d28b),
                   mention: hex(0x27463f), mentionBar: hex(0x6de1c1)),
    ]

    /// What Settings offers, by Glorp's names. "Destiny" is Glorp's name for
    /// the site as it is, which is this app's own look.
    static let choices: [(id: String, label: String)] = [
        ("Destiny", "Default"), ("Glorp", "Glorp dark"), ("GlorpLight", "Glorp light"),
        ("DestinyClassic", "destiny.gg classic"), ("AerithLight", "Aerith light"), ("AerithDark", "Aerith dark"),
    ]

    /// Nil for no theme, "Destiny" (the site as it is) or one this app doesn't know.
    static func named(_ id: String?) -> GlorpTheme? { all.first { $0.id == id } }

    private static func hex(_ v: UInt32) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

/// The theme in use, read wherever a colour is drawn. Set by `GlorpSync`.
/// Observed, so any view that drew with it draws again when it changes.
enum Look {
    nonisolated(unsafe) static let state = LookState()
    static var theme: GlorpTheme? {
        get { state.theme }
        set { state.theme = newValue }
    }

    /// The app's own blue, from the icon, deeper on a light page.
    static let appTint = UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.36, green: 0.68, blue: 0.95, alpha: 1)
        : UIColor(red: 0.05, green: 0.42, blue: 0.78, alpha: 1) }

    /// The windows' own tint, which alerts and other UIKit pieces take
    /// instead of SwiftUI's.
    @MainActor static func paintWindows() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.tintColor = theme?.action ?? appTint }
        }
    }
}

extension View {
    /// The theme's mode and tint over everything, sheets included.
    func glorpLook(_ theme: GlorpTheme?) -> some View {
        preferredColorScheme(theme.map { $0.light ? .light : .dark })
            .tint(Color(uiColor: theme?.action ?? Look.appTint))
    }

    /// A settings form on the theme's page. One view either way, with only its colours changing, so picking a
    /// theme doesn't rebuild the form and throw it back to the top.
    func themedForm(_ theme: GlorpTheme?) -> some View {
        scrollContentBackground(theme == nil ? .automatic : .hidden)
            .background((theme.map { Color(uiColor: $0.bg) } ?? .clear).ignoresSafeArea())
    }
}

@Observable final class LookState {
    var theme: GlorpTheme?
}
