//
//  ContainerMigration.swift
//  Spotifly
//
//  Brings the settings out of the old App Sandbox container, once, and deletes the stored login
//  there
//

import Foundation

/// Moves what the sandboxed app kept in its container to where the unsandboxed app looks.
///
/// Spotifly ran in the App Sandbox until it started Spotify's Soloist, which a sandboxed app
/// cannot run (`plans/done/soloist-playback.md`). Sandboxed, `UserDefaults` and Application
/// Support resolved into `~/Library/Containers/rvdh.Spotifly/Data`; now they resolve into the
/// user's own `~/Library`. Without this, an upgraded Mac would start with default settings and
/// a new Connect device id (`DeviceInfo`). Caches are left behind: they refill. The stored login
/// the built-in player kept there is deleted, not brought across: nothing reads it any more, and
/// it is a reusable login in plain text.
///
/// Runs once, first thing at launch, before anything reads a setting. Not in the unit-test
/// host, which writes this domain too (`copySettings` says why that matters). If the container
/// cannot be read, nothing is retried: the settings start from their defaults.
nonisolated enum ContainerMigration {
    static let doneKey = "migratedFromSandboxContainer"

    static func runOnce(
        defaults: UserDefaults = .standard,
        domain: String = Bundle.main.bundleIdentifier ?? "rvdh.Spotifly",
        container: URL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Containers/rvdh.Spotifly/Data"),
    ) {
        guard !defaults.bool(forKey: doneKey) else { return }
        defer { defaults.set(true, forKey: doneKey) }
        guard FileManager.default.fileExists(atPath: container.path) else { return }

        copySettings(
            from: container.appending(path: "Library/Preferences/\(domain).plist"),
            into: defaults,
            domain: domain,
        )
        deleteLogin(at: container.appending(path: "Library/Application Support/Spotifly/credentials.json"))
    }

    static let legacySpotiflyDoneKey = "migratedFromLegacySpotiflyV2"

    /// Migrates preferences, credentials, Soloist state, offline dictionary, and lyrics caches
    /// from previous `Spotifly` paths once so existing users keep their login and settings.
    static func migrateFromLegacySpotiflyOnce(
        defaults: UserDefaults = .standard,
    ) {
        guard !defaults.bool(forKey: legacySpotiflyDoneKey) else { return }
        defer { defaults.set(true, forKey: legacySpotiflyDoneKey) }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        var legacySettings = UserDefaults(suiteName: "rvdh.Spotifly")?.persistentDomain(forName: "rvdh.Spotifly")
        if legacySettings == nil || legacySettings?.isEmpty == true {
            let legacyPlist = home.appending(path: "Library/Preferences/rvdh.Spotifly.plist")
            if let data = try? Data(contentsOf: legacyPlist),
               let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            {
                legacySettings = parsed
            }
        }
        if let legacySettings {
            for (key, value) in legacySettings where !key.contains("SwiftUI.WindowGroup") {
                if defaults.object(forKey: key) == nil {
                    defaults.set(value, forKey: key)
                }
            }
        }

        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let oldDir = appSupport.appendingPathComponent("Spotifly", isDirectory: true)
            let newDir = appSupport.appendingPathComponent("Glidify", isDirectory: true)
            if fm.fileExists(atPath: oldDir.path) {
                try? fm.createDirectory(at: newDir, withIntermediateDirectories: true)
                copyDirectoryContentsIfMissing(from: oldDir, to: newDir, fileManager: fm)
                remapCredentialsKeys(in: newDir.appendingPathComponent(".credentials.json"))
            }
        }

        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let oldCache = caches.appendingPathComponent("Spotifly", isDirectory: true)
            let newCache = caches.appendingPathComponent("Glidify", isDirectory: true)
            if fm.fileExists(atPath: oldCache.path) {
                try? fm.createDirectory(at: newCache, withIntermediateDirectories: true)
                copyDirectoryContentsIfMissing(from: oldCache, to: newCache, fileManager: fm)
            }
        }
    }

    private static func copyDirectoryContentsIfMissing(
        from sourceDir: URL,
        to destDir: URL,
        fileManager fm: FileManager,
    ) {
        guard let items = try? fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil) else { return }
        for src in items {
            let dst = destDir.appendingPathComponent(src.lastPathComponent)
            guard !fm.fileExists(atPath: dst.path) else { continue }
            try? fm.copyItem(at: src, to: dst)
        }
    }

    private static func remapCredentialsKeys(in fileURL: URL) {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: fileURL),
              let oldMap = try? JSONDecoder().decode([String: String].self, from: data)
        else { return }
        var updated = oldMap
        var changed = false
        for (key, value) in oldMap where key.hasPrefix("com.spotifly.") {
            let remappedKey = "com.glidify." + key.dropFirst("com.spotifly.".count)
            if updated[remappedKey] == nil {
                updated[remappedKey] = value
                changed = true
            }
        }
        guard changed, let encoded = try? JSONEncoder().encode(updated) else { return }
        try? encoded.write(to: fileURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    /// Every setting the container has, over what this domain holds. The container wins because
    /// before this runs, only a Debug run or the unit-test host writes here, and their values,
    /// a fresh Connect device id among them, must not replace the user's. Launch arguments are
    /// a domain of their own, which this does not touch.
    private static func copySettings(from plist: URL, into defaults: UserDefaults, domain: String) {
        do {
            let data = try Data(contentsOf: plist)
            guard let old = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                debugLog("ContainerMigration", "Settings not copied: not a dictionary")
                return
            }
            let current = defaults.persistentDomain(forName: domain) ?? [:]
            defaults.setPersistentDomain(current.merging(old) { _, fromContainer in fromContainer }, forName: domain)
            debugLog("ContainerMigration", "Copied \(old.count) settings")
        } catch {
            debugLog("ContainerMigration", "Settings not copied: \(error)")
        }
    }

    /// Deleted, since it is a reusable login in plain text that nothing reads any more.
    private static func deleteLogin(at file: URL) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            try FileManager.default.removeItem(at: file)
            debugLog("ContainerMigration", "Deleted the stored login")
        } catch {
            debugLog("ContainerMigration", "Stored login not deleted: \(error)")
        }
    }
}
