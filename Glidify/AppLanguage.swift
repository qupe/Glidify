//
//  AppLanguage.swift
//  Glidify
//
//  Per-app interface language override backed by macOS `AppleLanguages`.
//  Supports System (Auto), English, Russian, German, and French with clean relaunch.
//

import AppKit
import Foundation
import Observation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case en
    case ru
    case de
    case fr

    var id: Self { self }

    var shortLabel: String {
        switch self {
        case .system: String(localized: "preferences.language.auto_short")
        case .en: "EN"
        case .ru: "RU"
        case .de: "DE"
        case .fr: "FR"
        }
    }

    var nativeName: String {
        switch self {
        case .system: String(localized: "preferences.language.system")
        case .en: "English"
        case .ru: "Русский"
        case .de: "Deutsch"
        case .fr: "Français"
        }
    }

    static func currentOverride(defaults: UserDefaults = .standard) -> AppLanguage {
        guard let list = defaults.array(forKey: "AppleLanguages") as? [String],
              let first = list.first?.lowercased()
        else {
            return .system
        }
        let code = first.split(separator: "-").first.map(String.init) ?? first
        return AppLanguage(rawValue: code) ?? .system
    }

    static func effectiveLanguage(defaults: UserDefaults = .standard) -> AppLanguage {
        let override = currentOverride(defaults: defaults)
        if override != .system { return override }
        let preferred = Bundle.main.preferredLocalizations.first?.lowercased() ?? "en"
        let code = preferred.split(separator: "-").first.map(String.init) ?? preferred
        return AppLanguage(rawValue: code) ?? .en
    }
}

@Observable
@MainActor
final class AppLanguageState {
    static let shared = AppLanguageState()

    static let reopenOnboardingKey = "pendingReopenOnboardingAfterLanguageChange"
    static let skipSplashOnceKey = "pendingSkipSplashAfterLanguageChange"

    let launchLanguage: AppLanguage
    var selection: AppLanguage {
        didSet {
            guard selection != oldValue else { return }
            persist(selection)
        }
    }

    var needsRestart: Bool {
        selection != launchLanguage
    }

    private init() {
        let current = AppLanguage.currentOverride()
        self.launchLanguage = current
        self.selection = current
    }

    private func persist(_ language: AppLanguage) {
        let defaults = UserDefaults.standard
        if language == .system {
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set([language.rawValue], forKey: "AppleLanguages")
        }
        defaults.synchronize()
    }

    func selectAndRestartImmediately(_ language: AppLanguage, reopenOnboarding: Bool) {
        let effectiveTarget = language == .system ? Self.systemPreferredSupportedLanguage() : language
        let effectiveCurrent = AppLanguage.effectiveLanguage()
        selection = language
        guard effectiveTarget != effectiveCurrent || needsRestart else { return }
        restartApp(reopenOnboarding: reopenOnboarding)
    }

    func restartApp(reopenOnboarding: Bool = false, reopenSettingsTab: String? = nil) {
        let defaults = UserDefaults.standard
        if reopenOnboarding {
            defaults.set(true, forKey: Self.reopenOnboardingKey)
        }
        defaults.set(true, forKey: Self.skipSplashOnceKey)
        if let reopenSettingsTab {
            defaults.set(reopenSettingsTab, forKey: "pendingSettingsTab")
        }
        defaults.synchronize()

        let appPath = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        PID="$1"
        APP="$2"
        for _ in $(seq 1 60); do
            if ! /bin/kill -0 "$PID" 2>/dev/null; then
                break
            fi
            /bin/sleep 0.1
        done
        /usr/bin/open -n "$APP"
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "glidify-restart", String(pid), appPath]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }

    private static func systemPreferredSupportedLanguage() -> AppLanguage {
        for raw in Locale.preferredLanguages {
            let code = raw.lowercased().split(separator: "-").first.map(String.init) ?? ""
            if let match = AppLanguage(rawValue: code), match != .system {
                return match
            }
        }
        return .en
    }
}
