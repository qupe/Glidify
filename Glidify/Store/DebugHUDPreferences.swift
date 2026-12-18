//
//  DebugHUDPreferences.swift
//  Glidify
//
//  User-configurable settings for the floating performance debug HUD overlay.
//

import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class DebugHUDPreferences {
    static let shared = DebugHUDPreferences()

    enum Side: String, CaseIterable, Identifiable {
        case trailing
        case leading

        var id: String { rawValue }

        var titleKey: LocalizedStringKey {
            switch self {
            case .trailing: "preferences.debug.side.right"
            case .leading: "preferences.debug.side.left"
            }
        }
    }

    private enum Keys {
        static let perfHUDEnabled = "debugPerformanceHUDEnabled"
        static let perfHUDSide = "debugPerformanceHUDSide"
        static let perfHUDCollapsed = "debugPerformanceHUDCollapsed"
    }

    var isPerformanceHUDEnabled: Bool {
        didSet {
            guard !GlidifyApp.hostsUnitTests else { return }
            UserDefaults.standard.set(isPerformanceHUDEnabled, forKey: Keys.perfHUDEnabled)
        }
    }

    var side: Side {
        didSet {
            guard !GlidifyApp.hostsUnitTests else { return }
            UserDefaults.standard.set(side.rawValue, forKey: Keys.perfHUDSide)
        }
    }

    var isCollapsed: Bool {
        didSet {
            guard !GlidifyApp.hostsUnitTests else { return }
            UserDefaults.standard.set(isCollapsed, forKey: Keys.perfHUDCollapsed)
        }
    }

    private init() {
        let hostsTests = GlidifyApp.hostsUnitTests
        let defaults = UserDefaults.standard
        isPerformanceHUDEnabled = hostsTests ? false : defaults.bool(forKey: Keys.perfHUDEnabled)
        if !hostsTests,
           let raw = defaults.string(forKey: Keys.perfHUDSide),
           let parsed = Side(rawValue: raw)
        {
            side = parsed
        } else {
            side = .trailing
        }
        isCollapsed = hostsTests ? false : defaults.bool(forKey: Keys.perfHUDCollapsed)
    }
}
