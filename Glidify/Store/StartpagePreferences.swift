//
//  StartpagePreferences.swift
//  Spotifly
//
//  User-configurable visibility toggles for optional personalized Startpage sections.
//

import Foundation
import Observation

@MainActor
@Observable
final class StartpagePreferences {
    static let shared = StartpagePreferences()

    private enum Keys {
        static let showGenreMixes = "startpageShowGenreMixes"
        static let showMadeForYou = "startpageShowMadeForYou"
        static let showRecommendedStations = "startpageShowRecommendedStations"
        static let compactRecentlyPlayed = "startpageCompactRecentlyPlayed"
        static let focusTabsEnabled = "startpageFocusTabsEnabled"
        static let combinedTopSection = "startpageCombinedTopSection"
        static let artworkSaturation = "startpageArtworkSaturation"
    }

    var showGenreMixes: Bool {
        didSet { UserDefaults.standard.set(showGenreMixes, forKey: Keys.showGenreMixes) }
    }

    var showMadeForYou: Bool {
        didSet { UserDefaults.standard.set(showMadeForYou, forKey: Keys.showMadeForYou) }
    }

    var showRecommendedStations: Bool {
        didSet { UserDefaults.standard.set(showRecommendedStations, forKey: Keys.showRecommendedStations) }
    }

    var compactRecentlyPlayed: Bool {
        didSet { UserDefaults.standard.set(compactRecentlyPlayed, forKey: Keys.compactRecentlyPlayed) }
    }

    var focusTabsEnabled: Bool {
        didSet { UserDefaults.standard.set(focusTabsEnabled, forKey: Keys.focusTabsEnabled) }
    }

    var combinedTopSection: Bool {
        didSet { UserDefaults.standard.set(combinedTopSection, forKey: Keys.combinedTopSection) }
    }

    /// Saturation applied to Startpage card/tile artwork at rest (`0.0` grayscale … `1.0` full color).
    var artworkSaturation: Double {
        didSet {
            let clamped = min(1.0, max(0.0, artworkSaturation))
            if clamped != artworkSaturation {
                artworkSaturation = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Keys.artworkSaturation)
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        showGenreMixes = defaults.object(forKey: Keys.showGenreMixes) as? Bool ?? true
        showMadeForYou = defaults.object(forKey: Keys.showMadeForYou) as? Bool ?? true
        showRecommendedStations = defaults.object(forKey: Keys.showRecommendedStations) as? Bool ?? true
        compactRecentlyPlayed = defaults.object(forKey: Keys.compactRecentlyPlayed) as? Bool ?? true
        focusTabsEnabled = defaults.object(forKey: Keys.focusTabsEnabled) as? Bool ?? true
        combinedTopSection = defaults.object(forKey: Keys.combinedTopSection) as? Bool ?? true
        if let savedSaturation = defaults.object(forKey: Keys.artworkSaturation) as? Double {
            artworkSaturation = min(1.0, max(0.0, savedSaturation))
        } else {
            artworkSaturation = 0.72
        }
    }
}
