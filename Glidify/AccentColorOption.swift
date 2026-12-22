//
//  AccentColorOption.swift
//  Spotifly
//
//  User-selectable app accent color, defaulting to crisp monochrome white
//

import SwiftUI

enum AccentColorOption: String, CaseIterable, Identifiable {
    case white
    case coral
    case green
    case blue
    case purple
    case amber

    static let storageKey = "accentColorOption"

    var id: Self {
        self
    }

    var titleKey: LocalizedStringKey {
        switch self {
        case .white: "preferences.accent.white"
        case .coral: "preferences.accent.coral"
        case .green: "preferences.accent.green"
        case .blue: "preferences.accent.blue"
        case .purple: "preferences.accent.purple"
        case .amber: "preferences.accent.amber"
        }
    }

    var swatchColor: Color {
        switch self {
        case .white: .white
        case .coral: Color(red: 0.941, green: 0.318, blue: 0.220)
        case .green: Color(red: 0.114, green: 0.725, blue: 0.329)
        case .blue: Color(red: 0.231, green: 0.510, blue: 0.965)
        case .purple: Color(red: 0.659, green: 0.333, blue: 0.969)
        case .amber: Color(red: 0.961, green: 0.620, blue: 0.043)
        }
    }

    func resolvedColor(for colorScheme: ColorScheme) -> Color {
        if self == .white {
            return colorScheme == .dark ? .white : Color(red: 0.12, green: 0.12, blue: 0.14)
        }
        return swatchColor
    }

    /// Foreground color that stays legible on top of `resolvedColor` (e.g. prominent buttons).
    func contrastingForeground(for colorScheme: ColorScheme) -> Color {
        if self == .white {
            return colorScheme == .dark ? Color(white: 0.24) : .white
        }
        return .white
    }
}

@MainActor
@Observable
final class AccentColorState {
    static let shared = AccentColorState()

    var option: AccentColorOption {
        didSet {
            UserDefaults.standard.set(option.rawValue, forKey: AccentColorOption.storageKey)
        }
    }

    private init() {
        let raw = UserDefaults.standard.string(forKey: AccentColorOption.storageKey)
        option = raw.flatMap(AccentColorOption.init(rawValue:)) ?? .white
    }
}

enum NowPlayingBarTintStyle: String, CaseIterable, Identifiable {
    case standard
    case horizon
    case aura
    case liquidGlass
    case prism

    static let storageKey = "nowPlayingBarTintStyle"

    var id: Self { self }

    var titleKey: LocalizedStringKey {
        switch self {
        case .standard: "preferences.bar_tint.standard"
        case .horizon: "preferences.bar_tint.horizon"
        case .aura: "preferences.bar_tint.aura"
        case .liquidGlass: "preferences.bar_tint.liquid_glass"
        case .prism: "preferences.bar_tint.prism"
        }
    }
}

@MainActor
@Observable
final class NowPlayingBarAppearanceState {
    static let shared = NowPlayingBarAppearanceState()

    var tintStyle: NowPlayingBarTintStyle {
        didSet {
            UserDefaults.standard.set(tintStyle.rawValue, forKey: NowPlayingBarTintStyle.storageKey)
        }
    }

    private init() {
        let raw = UserDefaults.standard.string(forKey: NowPlayingBarTintStyle.storageKey)
        tintStyle = raw.flatMap(NowPlayingBarTintStyle.init(rawValue:)) ?? .liquidGlass
    }
}
