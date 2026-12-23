//
//  GlidifyCLI.swift
//  Glidify
//
//  Lightweight headless CLI entrypoint (`Glidify --cli ...`) for zero-token-overhead
//  diagnostics, safe allowlisted settings changes, and opening specific setup screens.
//  Never prints, accepts, or reads raw secrets into stdout or command arguments.
//

import AppKit
import Foundation

nonisolated enum GlidifyCLIConstants {
    static let configChangedNotification = Notification.Name("com.qupe.Glidify.cliConfigChanged")
    static let openSectionNotification = Notification.Name("com.qupe.Glidify.cliOpenSection")
    static let localSettingsTabNotification = Notification.Name("com.qupe.Glidify.localSelectSettingsTab")
    static let localPreviewOnboardingNotification = Notification.Name("com.qupe.Glidify.localPreviewOnboarding")
    static let defaultBundleId = "com.qupe.Glidify"
    static let appPath = "/Applications/Glidify.app"
    static let cliVersion = "1"
}

enum GlidifyCLI {
    static var shouldRun: Bool {
        CommandLine.arguments.count > 1 && CommandLine.arguments[1] == "--cli"
    }

    static func run() -> Int32 {
        let args = Array(CommandLine.arguments.dropFirst(2))
        guard let command = args.first else {
            printUsage()
            return 0
        }

        switch command {
        case "help", "-h", "--help":
            printUsage()
            return 0
        case "doctor":
            return runDoctor(args: Array(args.dropFirst()))
        case "config":
            return runConfig(args: Array(args.dropFirst()))
        case "open":
            return runOpen(args: Array(args.dropFirst()))
        case "player":
            return runPlayer(args: Array(args.dropFirst()))
        case "status", "play", "pause", "toggle", "next", "prev", "previous", "seek", "volume", "shuffle", "repeat":
            return runPlayer(args: args)
        default:
            writeError("Unknown command '\(command)'. Run 'glidify help' for usage.")
            return 2
        }
    }

    // MARK: - Allowlisted Settings

    enum ValueKind {
        case bool
        case enumValues([String])
        case doubleRange(Double, Double, step: Double)
        case intRange(Int, Int)
        case cacheMB
    }

    struct ConfigSpec {
        let key: String
        let defaultsKey: String
        let kind: ValueKind
        let defaultDisplay: String
        let description: String
        var legacyDefaultsKey: String? = nil
    }

    static let allowedConfigs: [ConfigSpec] = [
        .init(
            key: "appearance",
            defaultsKey: AppearanceMode.storageKey,
            kind: .enumValues(["system", "light", "dark"]),
            defaultDisplay: "system",
            description: "App color theme",
        ),
        .init(
            key: "accent",
            defaultsKey: AccentColorOption.storageKey,
            kind: .enumValues(["white", "coral", "green", "blue", "purple", "amber"]),
            defaultDisplay: "white",
            description: "UI accent color",
        ),
        .init(
            key: "ui.scale",
            defaultsKey: UIScaleState.storageKey,
            kind: .doubleRange(0.85, 1.45, step: 0.05),
            defaultDisplay: "1.0",
            description: "Interface scale factor (0.85..1.45, step 0.05)",
        ),
        .init(
            key: "bar.tint.enabled",
            defaultsKey: NowPlayingBarTintStyle.enabledStorageKey,
            kind: .bool,
            defaultDisplay: "true",
            description: "Enable tinted bottom player bar",
        ),
        .init(
            key: "bar.tint.style",
            defaultsKey: NowPlayingBarTintStyle.storageKey,
            kind: .enumValues(["prism", "aura", "horizon", "liquidGlass"]),
            defaultDisplay: "prism",
            description: "Bottom player bar tint style",
        ),
        .init(
            key: "lyrics.language",
            defaultsKey: "lyricsTargetLanguageCode.v1",
            kind: .enumValues(["auto"] + LyricsLanguageCatalog.supportedTargetCodes),
            defaultDisplay: "auto",
            description: "Target language for lyrics translation",
        ),
        .init(
            key: "lyrics.dual_subtitles",
            defaultsKey: "lyricsDualSubtitlesEnabled",
            kind: .bool,
            defaultDisplay: "false",
            description: "Show translated subtitles beneath lyrics",
        ),
        .init(
            key: "lyrics.translate_genius",
            defaultsKey: "lyricsTranslateGeniusAnnotations.v1",
            kind: .bool,
            defaultDisplay: "false",
            description: "Translate Genius annotations to target language",
            legacyDefaultsKey: "lyricsGeniusTranslateToRussian",
        ),
        .init(
            key: "lyrics.offset_ms",
            defaultsKey: "lyricsGlobalOffsetMs.v1",
            kind: .intRange(-5000, 5000),
            defaultDisplay: "0",
            description: "Global lyrics timing offset in milliseconds (-5000..5000)",
        ),
        .init(
            key: "discord.enabled",
            defaultsKey: "discordRPC.enabled",
            kind: .bool,
            defaultDisplay: "false",
            description: "Enable Discord Rich Presence (requires App ID set in Settings)",
        ),
        .init(
            key: "menubar.enabled",
            defaultsKey: "showMenuBarPlayer",
            kind: .bool,
            defaultDisplay: "true",
            description: "Show mini player icon in macOS menu bar",
        ),
        .init(
            key: "menubar.layout",
            defaultsKey: "menuBarPlayerLayoutMode",
            kind: .enumValues(["compact", "expanded"]),
            defaultDisplay: "compact",
            description: "Menu bar popover layout size",
        ),
        .init(
            key: "menubar.backdrop",
            defaultsKey: "menuBarPlayerBackdropStyle",
            kind: .enumValues(["tint", "gradient", "liquidGlass"]),
            defaultDisplay: "tint",
            description: "Menu bar popover background style",
        ),
        .init(
            key: "shortcuts.global_enabled",
            defaultsKey: "globalHotKeysEnabled.v1",
            kind: .bool,
            defaultDisplay: "false",
            description: "Enable background global Carbon shortcuts",
        ),
        .init(
            key: "soloist.cache_mb",
            defaultsKey: "soloistCacheSizeMB",
            kind: .cacheMB,
            defaultDisplay: "512",
            description: "Soloist audio cache limit in MB (0 = unlimited, or 100..16384)",
        ),
    ]

    // MARK: - doctor

    private static func runDoctor(args: [String]) -> Int32 {
        let pretty = args.contains("--pretty")
        let defaults = UserDefaults.standard
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osString = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"

        #if arch(arm64)
            let arch = "arm64"
        #elseif arch(x86_64)
            let arch = "x86_64"
        #else
            let arch = "unknown"
        #endif

        let appInstalled = FileManager.default.fileExists(atPath: GlidifyCLIConstants.appPath)
        let appRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: GlidifyCLIConstants.defaultBundleId).isEmpty
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"

        // Boolean existence checks only — never emit raw tokens or keys.
        let spotifySignedIn = KeychainManager.loadKeymasterTokens() != nil
        let soloistKeySaved = !(KeychainManager.loadSoloistKey()?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let geniusTokenSaved = !(KeychainManager.loadGeniusToken()?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let discordAppIdSaved = !(defaults.string(forKey: "discordRPC.clientId")?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let discordEnabled = defaults.bool(forKey: "discordRPC.enabled")

        let soloistRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Glidify/Soloist")
        let build = SoloistInstaller.current(in: soloistRoot)
        let now = Date()
        let soloistInstalled: Bool
        let soloistVersion: String?
        let soloistDaysLeft: Int?
        let soloistExpired: Bool?
        if let build,
           FileManager.default.fileExists(atPath: SoloistInstaller.executable(of: build, in: soloistRoot).path)
        {
            soloistInstalled = true
            soloistVersion = build.version
            soloistDaysLeft = max(0, Calendar.current.dateComponents([.day], from: now, to: build.expires).day ?? 0)
            soloistExpired = !build.isUsable(at: now)
        } else {
            soloistInstalled = false
            soloistVersion = nil
            soloistDaysLeft = nil
            soloistExpired = nil
        }

        let report = DoctorReport(
            cli_version: GlidifyCLIConstants.cliVersion,
            os_version: osString,
            os_supported: os.majorVersion > 15 || (os.majorVersion == 15 && os.minorVersion >= 4),
            arch: arch,
            arch_supported: arch == "arm64",
            app_installed: appInstalled,
            app_running: appRunning,
            app_version: appVersion,
            build_number: buildNumber,
            defaults_domain: Bundle.main.bundleIdentifier ?? GlidifyCLIConstants.defaultBundleId,
            onboarding_completed: defaults.bool(forKey: "hasCompletedOnboarding"),
            spotify_signed_in: spotifySignedIn,
            soloist_setup: defaults.bool(forKey: "soloistEngine"),
            soloist_installed: soloistInstalled,
            soloist_version: soloistVersion,
            soloist_days_left: soloistDaysLeft,
            soloist_expired: soloistExpired,
            soloist_key_saved: soloistKeySaved,
            genius_token_saved: geniusTokenSaved,
            discord_enabled: discordEnabled,
            discord_app_id_saved: discordAppIdSaved,
            lyrics_language: defaults.string(forKey: "lyricsTargetLanguageCode.v1") ?? "auto",
            appearance: defaults.string(forKey: AppearanceMode.storageKey) ?? "system",
        )

        printJSON(report, pretty: pretty)
        return 0
    }

    private struct DoctorReport: Encodable {
        let cli_version: String
        let os_version: String
        let os_supported: Bool
        let arch: String
        let arch_supported: Bool
        let app_installed: Bool
        let app_running: Bool
        let app_version: String
        let build_number: String
        let defaults_domain: String
        let onboarding_completed: Bool
        let spotify_signed_in: Bool
        let soloist_setup: Bool
        let soloist_installed: Bool
        let soloist_version: String?
        let soloist_days_left: Int?
        let soloist_expired: Bool?
        let soloist_key_saved: Bool
        let genius_token_saved: Bool
        let discord_enabled: Bool
        let discord_app_id_saved: Bool
        let lyrics_language: String
        let appearance: String
    }

    // MARK: - config

    private static func runConfig(args: [String]) -> Int32 {
        guard let sub = args.first else {
            writeError("Usage: glidify config <list|get|set> ...")
            return 2
        }
        let defaults = UserDefaults.standard

        switch sub {
        case "list":
            let pretty = args.contains("--pretty")
            let items = allowedConfigs.map { spec in
                ConfigItem(
                    key: spec.key,
                    value: readStringValue(spec: spec, defaults: defaults),
                    allowed: allowedDescription(spec.kind),
                    description: spec.description,
                )
            }
            printJSON(items, pretty: pretty)
            return 0

        case "get":
            guard args.count >= 2 else {
                writeError("Usage: glidify config get <key>")
                return 2
            }
            let key = args[1]
            guard let spec = allowedConfigs.first(where: { $0.key == key }) else {
                writeError("Unsupported key '\(key)'. Run 'glidify config list' for allowed keys.")
                return 2
            }
            printJSON(["key": spec.key, "value": readStringValue(spec: spec, defaults: defaults)], pretty: false)
            return 0

        case "set":
            guard args.count >= 3 else {
                writeError("Usage: glidify config set <key> <value>")
                return 2
            }
            let key = args[1]
            let rawValue = args[2]
            guard let spec = allowedConfigs.first(where: { $0.key == key }) else {
                writeError("Unsupported key '\(key)'. Run 'glidify config list' for allowed keys.")
                return 2
            }
            guard let normalized = applyConfig(spec: spec, rawValue: rawValue, defaults: defaults) else {
                writeError("Invalid value '\(rawValue)' for '\(key)'. Allowed: \(allowedDescription(spec.kind)).")
                return 2
            }
            defaults.synchronize()
            DistributedNotificationCenter.default().postNotificationName(
                GlidifyCLIConstants.configChangedNotification,
                object: spec.key,
                userInfo: ["key": spec.key, "value": normalized],
                deliverImmediately: true,
            )
            printJSON(["ok": "true", "key": spec.key, "value": normalized], pretty: false)
            return 0

        default:
            writeError("Unknown config subcommand '\(sub)'. Expected list, get, or set.")
            return 2
        }
    }

    private struct ConfigItem: Encodable {
        let key: String
        let value: String
        let allowed: String
        let description: String
    }

    private static func readStringValue(spec: ConfigSpec, defaults: UserDefaults) -> String {
        guard defaults.object(forKey: spec.defaultsKey) != nil else {
            return spec.defaultDisplay
        }
        switch spec.kind {
        case .bool:
            return defaults.bool(forKey: spec.defaultsKey) ? "true" : "false"
        case .enumValues:
            return defaults.string(forKey: spec.defaultsKey) ?? spec.defaultDisplay
        case .doubleRange:
            return String(format: "%.2f", defaults.double(forKey: spec.defaultsKey))
        case .intRange, .cacheMB:
            return String(defaults.integer(forKey: spec.defaultsKey))
        }
    }

    private static func allowedDescription(_ kind: ValueKind) -> String {
        switch kind {
        case .bool:
            return "true|false"
        case let .enumValues(values):
            return values.joined(separator: "|")
        case let .doubleRange(lo, hi, step):
            return "\(lo)..\(hi) (step \(step))"
        case let .intRange(lo, hi):
            return "\(lo)..\(hi)"
        case .cacheMB:
            return "0 (unlimited) or 100..16384"
        }
    }

    private static func applyConfig(spec: ConfigSpec, rawValue: String, defaults: UserDefaults) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch spec.kind {
        case .bool:
            let lower = trimmed.lowercased()
            let boolVal: Bool
            if ["true", "1", "yes", "on"].contains(lower) {
                boolVal = true
            } else if ["false", "0", "no", "off"].contains(lower) {
                boolVal = false
            } else {
                return nil
            }
            defaults.set(boolVal, forKey: spec.defaultsKey)
            if let legacy = spec.legacyDefaultsKey {
                defaults.set(boolVal, forKey: legacy)
            }
            return boolVal ? "true" : "false"

        case let .enumValues(values):
            guard let matched = values.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
                return nil
            }
            defaults.set(matched, forKey: spec.defaultsKey)
            return matched

        case let .doubleRange(lo, hi, step):
            guard let val = Double(trimmed), val.isFinite else { return nil }
            let clamped = min(hi, max(lo, val))
            let snapped = (clamped / step).rounded() * step
            defaults.set(snapped, forKey: spec.defaultsKey)
            return String(format: "%.2f", snapped)

        case let .intRange(lo, hi):
            guard let val = Int(trimmed) else { return nil }
            let clamped = min(hi, max(lo, val))
            defaults.set(clamped, forKey: spec.defaultsKey)
            return String(clamped)

        case .cacheMB:
            guard let val = Int(trimmed), val == 0 || (100 ... 16_384).contains(val) else {
                return nil
            }
            defaults.set(val, forKey: spec.defaultsKey)
            return String(val)
        }
    }

    // MARK: - open

    private static func runOpen(args: [String]) -> Int32 {
        let target = (args.first ?? "app").lowercased()
        let allowed = ["app", "onboarding", "settings", "general", "soloist", "playback", "lyrics", "storage", "shortcuts", "integrations"]
        guard allowed.contains(target) else {
            writeError("Unknown target '\(target)'. Allowed: \(allowed.joined(separator: "|")).")
            return 2
        }

        let appURL = URL(fileURLWithPath: GlidifyCLIConstants.appPath)
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            writeError("Glidify is not installed at \(GlidifyCLIConstants.appPath). Run scripts/install.sh first.")
            return 1
        }

        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: GlidifyCLIConstants.defaultBundleId).isEmpty
        if !running {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            var openArgs = ["-a", appURL.path]
            if target == "onboarding" {
                openArgs += ["--args", "--preview-onboarding"]
            } else if target != "app" {
                openArgs += ["--args", "--open-settings", target]
            }
            proc.arguments = openArgs
            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                writeError("Failed to launch Glidify: \(error.localizedDescription)")
                return 1
            }
            printJSON(["ok": "true", "action": "launched", "target": target], pretty: false)
            return 0
        }

        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: GlidifyCLIConstants.defaultBundleId).first {
            app.activate()
        }
        if target != "app" {
            DistributedNotificationCenter.default().postNotificationName(
                GlidifyCLIConstants.openSectionNotification,
                object: target,
                userInfo: ["target": target],
                deliverImmediately: true,
            )
        }
        printJSON(["ok": "true", "action": "focused", "target": target], pretty: false)
        return 0
    }

    // MARK: - player

    private static func runPlayer(args: [String]) -> Int32 {
        let filtered = args.filter { $0 != "--pretty" }
        let pretty = args.contains("--pretty")
        guard let sub = filtered.first?.lowercased() else {
            writeError("Usage: glidify player <status|play|pause|toggle|next|prev|seek|volume|shuffle|repeat> [arg]")
            return 2
        }
        let arg = filtered.count > 1 ? filtered[1] : nil
        let allowed = ["status", "play", "pause", "toggle", "next", "prev", "previous", "seek", "volume", "shuffle", "repeat"]
        guard allowed.contains(sub) else {
            writeError("Unknown player command '\(sub)'. Allowed: \(allowed.joined(separator: "|")).")
            return 2
        }

        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: GlidifyCLIConstants.defaultBundleId).isEmpty
        guard running else {
            writeError("Glidify is not running. Start it with 'glidify open app' first.")
            return 1
        }

        guard let response = GlidifyCLIIPC.send(.init(command: sub, arg: arg)) else {
            writeError("Could not reach running Glidify instance over local IPC socket.")
            return 1
        }

        if response.ok, let status = response.status {
            printJSON(status, pretty: pretty)
            return 0
        }
        writeError(response.error ?? "Player command failed.")
        return 2
    }

    // MARK: - Helpers

    private static func printJSON<T: Encodable>(_ value: T, pretty: Bool) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        if let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    private static func writeError(_ message: String) {
        fputs("error: \(message)\n", stderr)
    }

    private static func printUsage() {
        print("""
        glidify CLI (v\(GlidifyCLIConstants.cliVersion)) — safe headless control for Glidify

        Usage:
          glidify doctor [--pretty]            Show environment & setup booleans (never secrets)
          glidify config list [--pretty]       List allowlisted settings and current values
          glidify config get <key>             Read one setting
          glidify config set <key> <value>     Update one setting (live-applied if running)
          glidify status [--pretty]            Show current track, progress, volume, and modes
          glidify play | pause | toggle        Control playback
          glidify next | prev                  Skip to next or previous track
          glidify seek <sec|+N|-N>             Jump to position or shift by seconds
          glidify volume [0..100|+N|-N]        Read or change volume percent
          glidify shuffle | repeat             Toggle shuffle or cycle repeat mode
          glidify open <target>                Focus Glidify or open a setup screen:
                                               app | onboarding | settings | general |
                                               soloist | playback | lyrics | storage |
                                               shortcuts | integrations
        """)
    }
}
