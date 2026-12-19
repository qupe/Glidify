//
//  PreferencesView.swift
//  Spotifly
//
//  The settings window: General, Playback and Shortcuts, with the version at its foot
//

import SwiftUI

/// The redesign's settings window (`plans/done/redesign-settings.md`): only what the app acts on.
/// The handoff's offline cache, Dock and notification switches, volume levelling and Autoplay
/// have nothing behind them here, so they are not offered.
struct PreferencesView: View {
    var body: some View {
        // Each tab its own height, so the window fits the tab shown, as a settings window does.
        TabView {
            Tab("preferences.general", systemImage: "gearshape") {
                GeneralSettingsView()
                    .settingsPage(height: 730)
            }

            Tab("preferences.playback", systemImage: "speaker.wave.3") {
                PlaybackSettingsView()
                    .settingsPage(height: 280)
            }

            Tab("preferences.lyrics", systemImage: "quote.bubble") {
                LyricsSettingsView()
                    .settingsPage(height: 440)
            }

            Tab("preferences.shortcuts", systemImage: "command") {
                ShortcutsSettingsView()
                    .settingsPage(height: 420)
            }
        }
    }
}

private extension View {
    /// A tab of the window: 600 pt wide, the height given, and the version at its foot.
    func settingsPage(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            frame(height: height)
            VersionFooter()
        }
        .frame(width: 600)
    }
}

// MARK: - General

private struct GeneralSettingsView: View {
    @AppStorage(AppearanceMode.storageKey) private var appearanceMode: AppearanceMode = .system
    @AppStorage(MenuBarPlayerController.enabledStorageKey) private var showMenuBarPlayer = true
    @AppStorage(MenuBarPlayerLayoutMode.storageKey) private var menuBarLayoutRaw = MenuBarPlayerLayoutMode.compact.rawValue
    @AppStorage(MenuBarPlayerBackdropStyle.storageKey) private var menuBarBackdropRaw = MenuBarPlayerBackdropStyle.gradient.rawValue
    @State private var accentState = AccentColorState.shared
    @State private var scaleState = UIScaleState.shared
    private let startpagePrefs = StartpagePreferences.shared
    private let debugPrefs = DebugHUDPreferences.shared

    var body: some View {
        Form {
            Picker("preferences.appearance", selection: Binding(
                get: { appearanceMode },
                set: { newValue in
                    appearanceMode = newValue
                    newValue.apply()
                },
            )) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.titleKey).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            LabeledContent("preferences.accent") {
                HStack(spacing: 10) {
                    ForEach(AccentColorOption.allCases) { option in
                        let isSelected = accentState.option == option
                        Button {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                                accentState.option = option
                            }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(option.swatchColor)
                                    .frame(width: 20, height: 20)
                                    .overlay {
                                        Circle()
                                            .stroke(Color.primary.opacity(0.22), lineWidth: 1)
                                    }

                                if isSelected {
                                    Circle()
                                        .stroke(Color.primary, lineWidth: 2)
                                        .frame(width: 26, height: 26)
                                }
                            }
                            .frame(width: 28, height: 28)
                            .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .help(option.titleKey)
                        .accessibilityLabel(option.titleKey)
                    }
                }
            }

            LabeledContent("preferences.scale") {
                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 10) {
                        Slider(
                            value: Binding(
                                get: { Double(scaleState.scale) },
                                set: { newValue in
                                    scaleState.scale = CGFloat(newValue)
                                },
                            ),
                            in: Double(UIScaleState.minScale)...Double(UIScaleState.maxScale),
                            step: 0.05,
                        )
                        .frame(width: 190)

                        Text(verbatim: "\(scaleState.percentage)%")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .frame(width: 44, alignment: .trailing)

                        if abs(scaleState.scale - 1.0) > 0.01 {
                            Button("preferences.scale.reset") {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                    scaleState.scale = 1.0
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    HStack(spacing: 6) {
                        ForEach(UIScaleState.presets, id: \.self) { preset in
                            let pct = Int((preset * 100).rounded())
                            let isSelected = abs(scaleState.scale - preset) < 0.01
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                    scaleState.scale = preset
                                }
                            } label: {
                                Text(verbatim: "\(pct)%")
                                    .font(.caption.monospacedDigit().weight(isSelected ? .semibold : .regular))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule()
                                            .fill(isSelected ? Color.accentColor.opacity(0.24) : Color.primary.opacity(0.07)),
                                    )
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Section {
                Toggle("preferences.startpage.compact_recent", isOn: Bindable(startpagePrefs).compactRecentlyPlayed)
                Toggle("preferences.startpage.focus_tabs", isOn: Bindable(startpagePrefs).focusTabsEnabled)
                Toggle("preferences.startpage.combine_top", isOn: Bindable(startpagePrefs).combinedTopSection)
                LabeledContent("preferences.startpage.artwork_saturation") {
                    HStack(spacing: 10) {
                        Slider(
                            value: Bindable(startpagePrefs).artworkSaturation,
                            in: 0.0...1.0,
                            step: 0.05,
                        )
                        .frame(width: 170)

                        Text(verbatim: "\(Int((startpagePrefs.artworkSaturation * 100).rounded()))%")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .frame(width: 42, alignment: .trailing)
                    }
                }
                Toggle("preferences.startpage.genre_mixes", isOn: Bindable(startpagePrefs).showGenreMixes)
                Toggle("preferences.startpage.made_for_you", isOn: Bindable(startpagePrefs).showMadeForYou)
                Toggle("preferences.startpage.recommended_stations", isOn: Bindable(startpagePrefs).showRecommendedStations)
            } header: {
                Text("preferences.startpage.section")
            }

            Section {
                Toggle(
                    "Show mini player in menu bar",
                    isOn: Binding(
                        get: { showMenuBarPlayer },
                        set: { newValue in
                            showMenuBarPlayer = newValue
                            MenuBarPlayerController.shared.isEnabled = newValue
                        },
                    ),
                )
                Picker(
                    "Player size",
                    selection: Binding(
                        get: { MenuBarPlayerLayoutMode(rawValue: menuBarLayoutRaw) ?? .compact },
                        set: { newValue in
                            menuBarLayoutRaw = newValue.rawValue
                            MenuBarPlayerController.shared.layoutMode = newValue
                        },
                    ),
                ) {
                    ForEach(MenuBarPlayerLayoutMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!showMenuBarPlayer)

                Picker(
                    "Background",
                    selection: Binding(
                        get: { MenuBarPlayerBackdropStyle(rawValue: menuBarBackdropRaw) ?? .gradient },
                        set: { newValue in
                            menuBarBackdropRaw = newValue.rawValue
                            MenuBarPlayerController.shared.backdropStyle = newValue
                        },
                    ),
                ) {
                    ForEach(MenuBarPlayerBackdropStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!showMenuBarPlayer)
            } header: {
                Text("Menu Bar")
            }

            Section {
                Toggle("preferences.debug.perf_hud", isOn: Bindable(debugPrefs).isPerformanceHUDEnabled)
                Picker("preferences.debug.perf_hud_side", selection: Bindable(debugPrefs).side) {
                    ForEach(DebugHUDPreferences.Side.allCases) { side in
                        Text(side.titleKey).tag(side)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!debugPrefs.isPerformanceHUDEnabled)
            } header: {
                Text("preferences.debug.section")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Playback

/// What plays on this Mac: Spotify's Soloist, the only player, and its key.
private struct PlaybackSettingsView: View {
    var body: some View {
        Form {
            SoloistSection()
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}

/// Spotify's Soloist as this Mac's player: the key, the download, and where it stands
/// (`SoloistEngine`), with the build it runs and how long that has left. Once set up, the key
/// shows as saved, never as itself, and Change opens the field again: a new key restarts
/// Soloist with it.
private struct SoloistSection: View {
    @AppStorage(SoloistEngine.setUpKey) private var isSetUp = false
    @State private var key = ""
    @State private var isChangingKey = false
    private let engine = SoloistEngine.shared

    var body: some View {
        Section {
            if isSetUp {
                LabeledContent("soloist.status") {
                    Text(statusText)
                        .foregroundStyle(isFailed ? .red : .secondary)
                }
            }
            if !editsKey {
                LabeledContent("soloist.key") {
                    HStack {
                        Text("soloist.key_saved")
                            .foregroundStyle(.secondary)
                        Button("soloist.edit_key") { isChangingKey = true }
                    }
                }
            } else {
                SecureField("soloist.key", text: $key)
                HStack {
                    Link("soloist.get_key", destination: URL(string: "https://developer.spotify.com/dashboard/soloist")!)
                    Spacer()
                    if isChangingKey {
                        Button("action.cancel") {
                            key = ""
                            isChangingKey = false
                        }
                    }
                    Button(isSetUp ? "soloist.change_key" : "soloist.use") {
                        let entered = key
                        key = ""
                        isChangingKey = false
                        Task { await engine.choose(key: entered) }
                    }
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if isSetUp, let build = engine.build {
                LabeledContent("soloist.version") {
                    HStack {
                        if engine.isReinstalling {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(verbatim: build.version)
                            .foregroundStyle(.secondary)
                        Button("soloist.reinstall") {
                            Task { await engine.reinstall() }
                        }
                        .disabled(engine.isReinstalling || engine.status == .installing || engine.status == .starting)
                    }
                }
                if let reinstallError = engine.reinstallError {
                    Text(verbatim: reinstallError)
                        .foregroundStyle(.red)
                }
                LabeledContent("soloist.validity") {
                    Text("soloist.validity_value \(Self.daysLeft(until: build.expires)) \(build.expires.formatted(date: .abbreviated, time: .omitted))")
                        .foregroundStyle(.secondary)
                }
            }
            if let deviceId = engine.readyDeviceId {
                QualityPicker()
                    .task(id: deviceId) { await engine.loadAudioQuality() }
            }
        } header: {
            Text(verbatim: "Spotify Soloist")
        } footer: {
            Text("soloist.footer")
        }
    }

    /// "89 days": a build runs for 90 days, and Spotifly renews it in its last 30.
    private static func daysLeft(until expiry: Date) -> String {
        dayFormatter.string(from: Date(), to: max(expiry, Date())) ?? ""
    }

    private static let dayFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day]
        formatter.unitsStyle = .full
        return formatter
    }()

    /// The field shows until a key is set up, while the user changes it, and while Soloist has
    /// failed, since its errors ask for the key again.
    private var editsKey: Bool {
        !isSetUp || isChangingKey || isFailed
    }

    private var isFailed: Bool {
        if case .failed = engine.status {
            true
        } else {
            false
        }
    }

    private var statusText: String {
        switch engine.status {
        case .off: String(localized: "soloist.status.off")
        case .installing: String(localized: "soloist.status.installing")
        case .starting: String(localized: "soloist.status.starting")
        case .waitingForPairing: String(localized: "soloist.status.pairing")
        case .ready where PlayerModel.shared.isPlayingHere: String(localized: "soloist.status.playing")
        case .ready: String(localized: "soloist.status.ready")
        case let .failed(message): message
        }
    }
}

/// The quality Spotify streams to Soloist at. Spotify stores it for the device, as the phone's
/// Settings → Media quality does, and Soloist takes it from the next song on. Empty until read.
private struct QualityPicker: View {
    private let engine = SoloistEngine.shared

    var body: some View {
        Picker("soloist.quality", selection: Binding(
            get: { engine.audioQuality },
            set: { quality in
                guard let quality else { return }
                Task { await engine.setAudioQuality(quality) }
            },
        )) {
            ForEach(AudioQuality.allCases, id: \.self) { quality in
                Text(Self.title(quality)).tag(Optional(quality))
            }
        }
        .disabled(engine.audioQuality == nil)
        Text(verbatim: engine.audioQualityError ?? String(localized: "soloist.quality.next_song"))
            .font(.caption)
            .foregroundStyle(engine.audioQualityError == nil ? .secondary : Color.red)
    }

    private static func title(_ quality: AudioQuality) -> LocalizedStringKey {
        switch quality {
        case .automatic: "soloist.quality.automatic"
        case .low: "soloist.quality.low"
        case .normal: "soloist.quality.normal"
        case .high: "soloist.quality.high"
        case .veryHigh: "soloist.quality.very_high"
        case .lossless: "soloist.quality.lossless"
        }
    }
}

// MARK: - Lyrics & Genius

private struct LyricsSettingsView: View {
    private let prefs = LyricsPreferences.shared
    private let genius = GeniusStore.shared
    private let dictionary = OfflineDictionaryStore.shared

    @State private var tokenInput = ""
    @State private var isEditingToken = false
    @State private var saveError: String?

    var body: some View {
        Form {
            Section {
                Toggle("lyrics.settings.dual_subtitles", isOn: Bindable(prefs).dualSubtitlesEnabled)
                Toggle("lyrics.settings.translate_genius", isOn: Bindable(prefs).geniusTranslateToRussian)
            } header: {
                Text("lyrics.settings.translation_section")
            }

            Section {
                offlineDictionaryRow
            } header: {
                Text("lyrics.settings.dictionary_section")
            } footer: {
                Text("lyrics.settings.dictionary_footer")
            }

            Section {
                if genius.hasToken && !isEditingToken {
                    LabeledContent("lyrics.settings.genius_token") {
                        HStack {
                            Text("soloist.key_saved")
                                .foregroundStyle(.secondary)
                            Button("soloist.edit_key") {
                                isEditingToken = true
                                saveError = nil
                            }
                            Button("action.remove", role: .destructive) {
                                KeychainManager.clearGeniusToken()
                                genius.invalidateAll()
                            }
                        }
                    }
                } else {
                    SecureField("lyrics.settings.genius_token", text: $tokenInput)
                    HStack {
                        Link("lyrics.settings.get_genius_token", destination: URL(string: "https://genius.com/api-clients")!)
                        Spacer()
                        if isEditingToken {
                            Button("action.cancel") {
                                tokenInput = ""
                                isEditingToken = false
                                saveError = nil
                            }
                        }
                        Button("playlist.edit_details.save") {
                            let trimmed = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            do {
                                try KeychainManager.saveGeniusToken(trimmed)
                                tokenInput = ""
                                isEditingToken = false
                                saveError = nil
                                genius.invalidateAll()
                            } catch {
                                saveError = error.localizedDescription
                            }
                        }
                        .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if let saveError {
                    Text(verbatim: saveError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text(verbatim: "Genius")
            } footer: {
                Text("lyrics.settings.genius_footer")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            dictionary.refreshState()
        }
    }

    @ViewBuilder
    private var offlineDictionaryRow: some View {
        switch dictionary.state {
        case .notInstalled:
            LabeledContent {
                Button("lyrics.settings.dictionary_download") {
                    dictionary.downloadDictionary()
                }
                .buttonStyle(.borderedProminent)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("lyrics.settings.dictionary_title")
                    Text("lyrics.settings.dictionary_not_installed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case let .downloading(progress, stage):
            LabeledContent {
                HStack(spacing: 10) {
                    ProgressView(value: progress, total: 1.0)
                        .frame(width: 110)
                    Button("action.cancel", role: .cancel) {
                        dictionary.cancelDownload()
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(dictionaryStageTitle(stage))
                    Text(verbatim: "\(Int((progress * 100).rounded()))%")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

        case let .installed(_, entryCount, sizeBytes):
            let formattedSize = ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
            LabeledContent {
                HStack(spacing: 8) {
                    Button("lyrics.settings.dictionary_redownload") {
                        dictionary.downloadDictionary()
                    }
                    Button("lyrics.settings.dictionary_remove", role: .destructive) {
                        dictionary.deleteDictionary()
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("lyrics.settings.dictionary_title")
                    Text("lyrics.settings.dictionary_installed \(entryCount) \(formattedSize)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case let .failed(message):
            LabeledContent {
                Button("common.try_again") {
                    dictionary.downloadDictionary()
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("lyrics.settings.dictionary_title")
                    Text(verbatim: message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
        }
    }

    private func dictionaryStageTitle(_ stage: OfflineDictionaryStage) -> LocalizedStringKey {
        switch stage {
        case .fetchingCatalog: "lyrics.settings.dictionary_status_catalog"
        case .downloadingArchive: "lyrics.settings.dictionary_status_downloading"
        case .unpacking: "lyrics.settings.dictionary_status_unpacking"
        case .indexing: "lyrics.settings.dictionary_status_indexing"
        }
    }
}

// MARK: - Shortcuts

/// The app's shortcuts, read-only, from the table the menus bind (`AppShortcut`).
private struct ShortcutsSettingsView: View {
    var body: some View {
        Form {
            ForEach(AppShortcut.allCases, id: \.self) { shortcut in
                LabeledContent(shortcut.title) {
                    Text(verbatim: shortcut.glyphs)
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("preferences.shortcut.seek_forward") {
                Text(verbatim: "→")
                    .foregroundStyle(.secondary)
            }
            LabeledContent("preferences.shortcut.seek_backward") {
                Text(verbatim: "←")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Footer

/// The version and where the source lives, under every tab.
private struct VersionFooter: View {
    private var version: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(DeviceInfo.appVersion) (\(build))"
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: "\(String(localized: "app.name")) \(version)")
            Text("metadata.separator")
            Link(destination: URL(string: "https://github.com/qupe/Glidify")!) {
                Text(verbatim: "github.com/qupe/Glidify")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 10)
    }
}
