//
//  PreferencesView.swift
//  Spotifly
//
//  The settings window: General, Playback and Shortcuts, with the version at its foot
//

import SwiftUI

/// The redesign's settings window (`plans/done/redesign-settings.md`): only what the app acts on.
struct PreferencesView: View {
    var body: some View {
        // Each tab its own height, so the window fits the tab shown, as a settings window does.
        TabView {
            Tab("preferences.general", systemImage: "gearshape") {
                GeneralSettingsView()
                    .settingsPage(height: 845)
            }

            Tab("preferences.playback", systemImage: "speaker.wave.3") {
                PlaybackSettingsView()
                    .settingsPage(height: 520)
            }

            Tab("preferences.lyrics", systemImage: "quote.bubble") {
                LyricsSettingsView()
                    .settingsPage(height: 700)
            }

            Tab("preferences.storage", systemImage: "internaldrive") {
                StorageSettingsView()
                    .settingsPage(height: 660)
            }

            Tab("preferences.shortcuts", systemImage: "command") {
                ShortcutsSettingsView()
                    .settingsPage(height: 540)
            }

            Tab("preferences.integrations", systemImage: "puzzlepiece.extension") {
                IntegrationsSettingsView()
                    .settingsPage(height: 500)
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
    @AppStorage(MenuBarPlayerBackdropStyle.storageKey) private var menuBarBackdropRaw = MenuBarPlayerBackdropStyle.tint.rawValue
    @AppStorage(CircularVisualizerColorMode.storageKey) private var visualizerColorModeRaw = CircularVisualizerColorMode.artworkEdge.rawValue
    @State private var accentState = AccentColorState.shared
    @State private var barAppearanceState = NowPlayingBarAppearanceState.shared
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

            Toggle("preferences.bar_tint.enabled", isOn: Bindable(barAppearanceState).isTintEnabled)

            Picker("preferences.bar_tint", selection: Bindable(barAppearanceState).tintStyle) {
                ForEach(NowPlayingBarTintStyle.allCases) { style in
                    Text(style.titleKey).tag(style)
                }
            }
            .pickerStyle(.segmented)
            .disabled(!barAppearanceState.isTintEnabled)

            Picker("preferences.visualizer_color", selection: Binding(
                get: { CircularVisualizerColorMode(rawValue: visualizerColorModeRaw) ?? .artworkEdge },
                set: { visualizerColorModeRaw = $0.rawValue },
            )) {
                ForEach(CircularVisualizerColorMode.allCases) { mode in
                    Text(mode.titleKey).tag(mode)
                }
            }
            .pickerStyle(.segmented)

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
                        get: { MenuBarPlayerBackdropStyle(rawValue: menuBarBackdropRaw) ?? .tint },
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
    private let audioPrefs = SmartAudioPreferences.shared

    var body: some View {
        Form {
            SoloistSection()
            Section {
                Toggle("preferences.playback.play_single_click", isOn: Bindable(audioPrefs).playOnSingleClick)
            } header: {
                Text("preferences.playback.controls_section")
            } footer: {
                Text("preferences.playback.play_single_click_footer")
            }
            SmartAudioSection()
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }
}

private struct SmartAudioSection: View {
    private let prefs = SmartAudioPreferences.shared
    private let manager = SmartAudioDeviceManager.shared

    var body: some View {
        Section {
            Toggle("preferences.audio.auto_pause", isOn: Bindable(prefs).autoPauseOnDisconnect)
            Toggle("preferences.audio.remember_volume", isOn: Bindable(prefs).rememberPerOutputVolume)
            if !prefs.savedVolumesByUID.isEmpty {
                LabeledContent("preferences.audio.saved_outputs") {
                    HStack(spacing: 10) {
                        Text(verbatim: "\(prefs.savedVolumesByUID.count)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button("preferences.audio.clear_volumes") {
                            prefs.clearSavedVolumes()
                        }
                        .controlSize(.small)
                    }
                }
            }
            if let activeName = manager.activeOutputName {
                LabeledContent("preferences.audio.current_output") {
                    Text(verbatim: activeName)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } header: {
            Text("preferences.audio.section")
        } footer: {
            Text("preferences.audio.footer")
        }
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
    @State private var selectedDictPairId = ""

    var body: some View {
        Form {
            Section {
                Picker("lyrics.settings.target_language", selection: Bindable(prefs).targetLanguageCode) {
                    Text(verbatim: LyricsLanguageCatalog.displayName(for: LyricsLanguageCatalog.autoCode))
                        .tag(LyricsLanguageCatalog.autoCode)
                    Divider()
                    ForEach(LyricsLanguageCatalog.supportedTargetCodes, id: \.self) { code in
                        Text(verbatim: LyricsLanguageCatalog.displayName(for: code))
                            .tag(code)
                    }
                }
                Toggle("lyrics.settings.dual_subtitles", isOn: Bindable(prefs).dualSubtitlesEnabled)
                Toggle("lyrics.settings.translate_genius", isOn: Bindable(prefs).translateGeniusAnnotations)
            } header: {
                Text("lyrics.settings.translation_section")
            }

            LyricsTimingSection(prefs: prefs)

            Section {
                offlineDictionarySection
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
            syncSelectedDictPairIfNeeded(forceTargetMatch: true)
        }
        .onChange(of: prefs.targetLanguageCode) { _, _ in
            syncSelectedDictPairIfNeeded(forceTargetMatch: true)
        }
        .onChange(of: dictionary.catalogPairs.count) { _, _ in
            syncSelectedDictPairIfNeeded(forceTargetMatch: false)
        }
    }

    private func syncSelectedDictPairIfNeeded(forceTargetMatch: Bool) {
        let targetPairs = dictionary.pairs(forTarget: prefs.effectiveTargetLanguage)
        if !forceTargetMatch,
           !selectedDictPairId.isEmpty,
           dictionary.catalogPairs.contains(where: { $0.id == selectedDictPairId })
        {
            return
        }
        if forceTargetMatch, targetPairs.contains(where: { $0.id == selectedDictPairId }) {
            return
        }
        if let installedForTarget = targetPairs.first(where: { dictionary.isInstalled(pairId: $0.id) }) {
            selectedDictPairId = installedForTarget.id
        } else if let first = targetPairs.first ?? dictionary.catalogPairs.first {
            selectedDictPairId = first.id
        }
    }

    private func isDictionaryPairActive(_ pairId: String) -> Bool {
        guard let pairTarget = dictionary.targetLanguageCode(forPairId: pairId) else { return false }
        let activeTarget = prefs.effectiveTargetLanguage
        if pairTarget == activeTarget { return true }
        guard let pairIso = FreeDictLanguageMap.bcpToIso3[pairTarget],
              let activeIso = FreeDictLanguageMap.bcpToIso3[activeTarget]
        else { return false }
        return pairIso == activeIso
    }

    private func activateDictionaryLanguage(pairId: String) {
        guard let target = dictionary.targetLanguageCode(forPairId: pairId) else { return }
        selectedDictPairId = pairId
        if !isDictionaryPairActive(pairId) {
            prefs.targetLanguageCode = target
        }
    }

    @ViewBuilder
    private var offlineDictionarySection: some View {
        let installed = dictionary.installedList()
        let activeDownloadIds = dictionary.pairStates.compactMap { id, st -> String? in
            if case .downloading = st { return id }
            if case .failed = st { return id }
            return nil
        }.sorted()
        let target3 = FreeDictLanguageMap.bcpToIso3[prefs.effectiveTargetLanguage]
        let targetPairs = dictionary.pairs(forTarget: prefs.effectiveTargetLanguage)
        let otherPairs = dictionary.catalogPairs.filter { $0.target3 != target3 }

        if !dictionary.catalogPairs.isEmpty {
            HStack(spacing: 8) {
                Picker("lyrics.settings.dictionary_pair", selection: $selectedDictPairId) {
                    if !targetPairs.isEmpty {
                        Section(LyricsLanguageCatalog.localizedName(for: prefs.effectiveTargetLanguage)) {
                            ForEach(targetPairs) { pair in
                                Text(verbatim: pairLabel(pair)).tag(pair.id)
                            }
                        }
                    }
                    if !otherPairs.isEmpty {
                        Section(String(localized: "lyrics.settings.dictionary_all_pairs")) {
                            ForEach(otherPairs) { pair in
                                Text(verbatim: pairLabel(pair)).tag(pair.id)
                            }
                        }
                    }
                }
                .labelsHidden()

                dictionaryActionControl(for: selectedDictPairId, includeUseToggle: true)
                    .layoutPriority(1)
            }
        }

        ForEach(activeDownloadIds.filter { id in !installed.contains(where: { $0.pairId == id }) && id != selectedDictPairId }, id: \.self) { pairId in
            offlinePairRow(pairId: pairId)
        }

        if !installed.isEmpty {
            ForEach(installed, id: \.pairId) { meta in
                offlinePairRow(pairId: meta.pairId)
            }
        } else {
            Text("lyrics.settings.dictionary_not_installed")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func pairLabel(_ pair: FreeDictPairInfo) -> String {
        let sizeStr = pair.sizeBytes > 0
            ? " · " + ByteCountFormatter.string(fromByteCount: pair.sizeBytes, countStyle: .file)
            : ""
        let installedMark = dictionary.isInstalled(pairId: pair.id) ? " ✓" : ""
        return "\(pair.displayName)\(sizeStr)\(installedMark)"
    }

    @ViewBuilder
    private func dictionaryActionControl(for pairId: String, includeUseToggle: Bool = false) -> some View {
        switch dictionary.state(for: pairId) {
        case .notInstalled:
            Button("lyrics.settings.dictionary_download") {
                dictionary.downloadDictionary(pairId: pairId)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

        case let .downloading(progress, _):
            HStack(spacing: 8) {
                ProgressView(value: progress, total: 1.0)
                    .frame(width: 72)
                Button("action.cancel", role: .cancel) {
                    dictionary.cancelDownload(pairId: pairId)
                }
                .controlSize(.small)
            }

        case .installed:
            HStack(spacing: 6) {
                if includeUseToggle {
                    if isDictionaryPairActive(pairId) {
                        Text("lyrics.settings.dictionary_active")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.08), in: .capsule)
                    } else {
                        Button("lyrics.settings.dictionary_use") {
                            activateDictionaryLanguage(pairId: pairId)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                Button("lyrics.settings.dictionary_redownload") {
                    dictionary.downloadDictionary(pairId: pairId)
                }
                .controlSize(.small)
                Button("lyrics.settings.dictionary_remove", role: .destructive) {
                    dictionary.deleteDictionary(pairId: pairId)
                }
                .controlSize(.small)
            }

        case .failed:
            Button("common.try_again") {
                dictionary.downloadDictionary(pairId: pairId)
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private func offlinePairRow(pairId: String) -> some View {
        let title = dictionary.displayName(forPairId: pairId)
        switch dictionary.state(for: pairId) {
        case .notInstalled:
            LabeledContent {
                dictionaryActionControl(for: pairId)
            } label: {
                Text(verbatim: title)
            }

        case let .downloading(progress, stage):
            LabeledContent {
                dictionaryActionControl(for: pairId)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                    HStack(spacing: 4) {
                        Text(dictionaryStageTitle(stage))
                        Text(verbatim: "\(Int((progress * 100).rounded()))%")
                    }
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }

        case let .installed(_, entryCount, sizeBytes):
            let formattedSize = ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
            LabeledContent {
                dictionaryActionControl(for: pairId, includeUseToggle: true)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                    Text("lyrics.settings.dictionary_installed \(entryCount) \(formattedSize)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case let .failed(message):
            LabeledContent {
                dictionaryActionControl(for: pairId)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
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

private struct LyricsTimingSection: View {
    @Bindable var prefs: LyricsPreferences
    private let playback = PlaybackViewModel.shared

    var body: some View {
        Section {
            LabeledContent("lyrics.settings.global_offset") {
                HStack(spacing: 8) {
                    Button("preferences.scale.reset") {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            prefs.globalOffsetMs = 0
                        }
                    }
                    .controlSize(.small)
                    .opacity(prefs.globalOffsetMs != 0 ? 1 : 0)
                    .allowsHitTesting(prefs.globalOffsetMs != 0)
                    .animation(.easeInOut(duration: 0.18), value: prefs.globalOffsetMs != 0)

                    Slider(
                        value: Binding(
                            get: { Double(prefs.globalOffsetMs) / 1000.0 },
                            set: { prefs.globalOffsetMs = Int(($0 * 10.0).rounded()) * 100 },
                        ),
                        in: -5.0 ... 5.0,
                    )
                    .frame(width: 150)

                    Text(verbatim: formatSeconds(prefs.globalOffsetMs))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .frame(width: 48, alignment: .trailing)
                }
            }

            if let track = playback.currentTrack {
                let perTrack = prefs.perTrackOffsetMs(for: track.id)
                LabeledContent {
                    HStack(spacing: 4) {
                        stepButton("-0.5", trackId: track.id, delta: -500)
                        stepButton("-0.1", trackId: track.id, delta: -100)
                        Button(formatSeconds(perTrack)) {
                            prefs.resetOffset(for: track.id)
                        }
                        .controlSize(.small)
                        .disabled(perTrack == 0)
                        stepButton("+0.1", trackId: track.id, delta: 100)
                        stepButton("+0.5", trackId: track.id, delta: 500)
                    }
                } label: {
                    Text(track.name)
                        .lineLimit(1)
                }
            }

            if !prefs.perTrackOffsetsMs.isEmpty {
                LabeledContent("lyrics.settings.saved_track_offsets") {
                    HStack(spacing: 8) {
                        Text(verbatim: "\(prefs.perTrackOffsetsMs.count)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button("lyrics.settings.clear_track_offsets", role: .destructive) {
                            prefs.clearAllPerTrackOffsets()
                        }
                        .controlSize(.small)
                    }
                }
            }
        } header: {
            Text("lyrics.settings.timing_section")
        } footer: {
            Text("lyrics.settings.timing_footer")
        }
    }

    private func stepButton(_ label: String, trackId: String, delta: Int) -> some View {
        Button(label) {
            prefs.adjustOffset(by: delta, for: trackId)
        }
        .controlSize(.small)
    }

    private func formatSeconds(_ ms: Int) -> String {
        if ms == 0 { return "0.0s" }
        return String(format: "%+.1fs", Double(ms) / 1000.0)
    }
}

// MARK: - Shortcuts

private struct ShortcutsSettingsView: View {
    private let store = AppShortcutStore.shared
    @State private var activeRecorder: RecorderTarget?
    @State private var conflictMessage: String?

    private enum RecorderTarget: Equatable {
        case app(AppShortcut)
        case global(GlobalShortcutAction)
    }

    var body: some View {
        Form {
            Section {
                Toggle("shortcut.global.enable", isOn: Bindable(store).isGlobalEnabled)

                ForEach(GlobalShortcutAction.allCases) { action in
                    let target = RecorderTarget.global(action)
                    let binding = store.globalBinding(for: action)
                    LabeledContent(action.title) {
                        HStack(spacing: 6) {
                            ShortcutRecorderButton(
                                label: binding?.glyphs ?? String(localized: "shortcut.unassigned"),
                                isPlaceholder: binding == nil,
                                isRecording: activeRecorder == target,
                                isDisabled: !store.isGlobalEnabled,
                                onStartRecording: {
                                    conflictMessage = nil
                                    activeRecorder = target
                                },
                                onCapture: { captured in
                                    if let conflict = store.setGlobalBinding(captured, for: action) {
                                        conflictMessage = String(localized: "shortcut.conflict \(conflict.titleText)")
                                    } else {
                                        conflictMessage = nil
                                        activeRecorder = nil
                                    }
                                },
                                onClear: {
                                    store.clearGlobalBinding(for: action)
                                    conflictMessage = nil
                                    activeRecorder = nil
                                },
                                onCancel: {
                                    conflictMessage = nil
                                    activeRecorder = nil
                                },
                            )
                            if store.isGlobalCustomized(action) {
                                Button {
                                    store.resetGlobal(action)
                                    conflictMessage = nil
                                } label: {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help("shortcut.reset_item")
                            }
                        }
                    }
                    .opacity(store.isGlobalEnabled ? 1.0 : 0.55)
                }

                HStack {
                    Spacer()
                    Button("shortcut.reset_all") {
                        activeRecorder = nil
                        conflictMessage = nil
                        store.resetAllGlobalShortcuts()
                    }
                    .controlSize(.small)
                    .disabled(store.globalOverrides.isEmpty && store.disabledGlobals.isEmpty)
                }
            } header: {
                Text("shortcut.global.section")
            } footer: {
                Text("shortcut.global.footer")
            }

            if let conflictMessage {
                Section {
                    Label(conflictMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                }
            }

            Section {
                ForEach(AppShortcut.allCases) { shortcut in
                    let target = RecorderTarget.app(shortcut)
                    let binding = store.binding(for: shortcut)
                    LabeledContent(shortcut.title) {
                        if shortcut.isCustomizable {
                            HStack(spacing: 6) {
                                ShortcutRecorderButton(
                                    label: binding.glyphs,
                                    isPlaceholder: false,
                                    isRecording: activeRecorder == target,
                                    isDisabled: false,
                                    onStartRecording: {
                                        conflictMessage = nil
                                        activeRecorder = target
                                    },
                                    onCapture: { captured in
                                        if let conflict = store.setBinding(captured, for: shortcut) {
                                            conflictMessage = String(localized: "shortcut.conflict \(conflict.titleText)")
                                        } else {
                                            conflictMessage = nil
                                            activeRecorder = nil
                                        }
                                    },
                                    onClear: {
                                        store.reset(shortcut)
                                        conflictMessage = nil
                                        activeRecorder = nil
                                    },
                                    onCancel: {
                                        conflictMessage = nil
                                        activeRecorder = nil
                                    },
                                )
                                if store.isCustomized(shortcut) {
                                    Button {
                                        store.reset(shortcut)
                                        conflictMessage = nil
                                    } label: {
                                        Image(systemName: "arrow.counterclockwise")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderless)
                                    .help("shortcut.reset_item")
                                }
                            }
                        } else {
                            Text(verbatim: binding.glyphs)
                                .foregroundStyle(.secondary)
                        }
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
                HStack {
                    Spacer()
                    Button("shortcut.reset_all") {
                        activeRecorder = nil
                        conflictMessage = nil
                        store.resetAllAppShortcuts()
                    }
                    .controlSize(.small)
                    .disabled(store.appOverrides.isEmpty)
                }
            } header: {
                Text("shortcut.app.section")
            }
        }
        .formStyle(.grouped)
        .onChange(of: activeRecorder) { _, newValue in
            store.isRecording = (newValue != nil)
        }
        .onDisappear {
            activeRecorder = nil
            store.isRecording = false
        }
    }
}

private struct ShortcutRecorderButton: View {
    let label: String
    let isPlaceholder: Bool
    let isRecording: Bool
    let isDisabled: Bool
    let onStartRecording: () -> Void
    let onCapture: (ShortcutBinding) -> Void
    let onClear: () -> Void
    let onCancel: () -> Void

    var body: some View {
        Button {
            if isRecording {
                onCancel()
            } else {
                onStartRecording()
            }
        } label: {
            Text(verbatim: isRecording ? String(localized: "shortcut.recording") : label)
                .font(.caption.weight(.medium))
                .foregroundStyle(isRecording ? Color.accentColor : (isPlaceholder ? .secondary : .primary))
                .frame(minWidth: 96)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isRecording ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.08)),
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isRecording ? Color.accentColor : Color.primary.opacity(0.16), lineWidth: 1),
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .background {
            if isRecording {
                ShortcutKeyCaptureView(
                    onCapture: onCapture,
                    onClear: onClear,
                    onCancel: onCancel,
                )
            }
        }
    }
}

private struct ShortcutKeyCaptureView: NSViewRepresentable {
    let onCapture: (ShortcutBinding) -> Void
    let onClear: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, onClear: onClear, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_: NSView, context: Context) {
        context.coordinator.onCapture = onCapture
        context.coordinator.onClear = onClear
        context.coordinator.onCancel = onCancel
    }

    static func dismantleNSView(_: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        var onCapture: (ShortcutBinding) -> Void
        var onClear: () -> Void
        var onCancel: () -> Void
        private var monitor: Any?

        init(
            onCapture: @escaping (ShortcutBinding) -> Void,
            onClear: @escaping () -> Void,
            onCancel: @escaping () -> Void,
        ) {
            self.onCapture = onCapture
            self.onClear = onClear
            self.onCancel = onCancel
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                if event.keyCode == 53 { // Escape
                    self.onCancel()
                    return nil
                }
                if (event.keyCode == 51 || event.keyCode == 117),
                   event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
                {
                    self.onClear()
                    return nil
                }
                if let binding = ShortcutBinding.from(event: event, requireModifierForLetters: true) {
                    self.onCapture(binding)
                    return nil
                }
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

// MARK: - Integrations (Discord Rich Presence)

private struct IntegrationsSettingsView: View {
    var body: some View {
        Form {
            DiscordRPCSettingsSection()
        }
        .formStyle(.grouped)
    }
}

private struct DiscordRPCSettingsSection: View {
    private let discord = DiscordRPCService.shared
    @State private var appIdInput = ""
    @State private var isEditingAppId = false

    var body: some View {
        Section {
            Toggle("discord.settings.enable", isOn: Bindable(discord).isEnabled)

            LabeledContent("discord.settings.status") {
                Text(statusText)
                    .foregroundStyle(statusColor)
            }

            if !discord.clientId.isEmpty && !isEditingAppId {
                LabeledContent("discord.settings.app_id") {
                    HStack {
                        Text("soloist.key_saved")
                            .foregroundStyle(.secondary)
                        Button("soloist.edit_key") {
                            appIdInput = ""
                            isEditingAppId = true
                        }
                        Button("action.remove", role: .destructive) {
                            discord.clientId = ""
                            appIdInput = ""
                            isEditingAppId = false
                        }
                    }
                }
            } else {
                SecureField("discord.settings.app_id", text: $appIdInput)
            }

            HStack {
                Link("discord.settings.portal_link", destination: URL(string: "https://discord.com/developers/applications")!)
                Spacer()
                if discord.isEnabled && !discord.clientId.isEmpty {
                    Button("discord.settings.reconnect") {
                        discord.reconnect()
                    }
                    .controlSize(.small)
                }
                if discord.clientId.isEmpty || isEditingAppId {
                    if isEditingAppId {
                        Button("action.cancel") {
                            appIdInput = ""
                            isEditingAppId = false
                        }
                    }
                    Button("playlist.edit_details.save") {
                        discord.clientId = appIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        appIdInput = ""
                        isEditingAppId = false
                    }
                    .disabled(appIdInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            Text(verbatim: "Discord Rich Presence")
        } footer: {
            Text("discord.settings.footer")
        }
    }

    private var statusText: String {
        switch discord.status {
        case .disabled: String(localized: "discord.status.disabled")
        case .missingClientId: String(localized: "discord.status.missing_app_id")
        case .waitingForDiscord: String(localized: "discord.status.waiting")
        case .connecting: String(localized: "discord.status.connecting")
        case .connected: String(localized: "discord.status.connected")
        case let .error(msg): msg
        }
    }

    private var statusColor: Color {
        switch discord.status {
        case .connected: .green
        case .error: .red
        case .missingClientId: .orange
        default: .secondary
        }
    }
}

// MARK: - Storage & Smart Cache

private struct StorageSettingsView: View {
    private let cachePrefs = CachePreferences.shared
    private let cacheManager = SmartCacheManager.shared
    private let localLibrary = LocalLibraryStore.shared
    @State private var didClearRecently = false
    @State private var soloistCacheBytes: Int64 = 0
    @State private var soloistLimitMB: Int = SoloistEngine.cacheSizeMB
    @State private var isClearingSoloist = false
    @State private var didClearSoloist = false

    private static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.includesUnit = true
        return f
    }()

    private func formatted(_ bytes: Int64) -> String {
        if bytes <= 0 {
            return String(localized: "preferences.cache.empty")
        }
        return Self.formatter.string(fromByteCount: bytes)
    }

    private func countSubtitle(bytes: Int64, count: Int) -> String {
        if bytes <= 0 && count == 0 {
            return String(localized: "preferences.cache.empty")
        }
        let size = Self.formatter.string(fromByteCount: bytes)
        return "\(count) · \(size)"
    }

    var body: some View {
        let usage = cacheManager.usage
        let limitBytes = max(1, cachePrefs.budget.totalBytes)
        let artworkTotal = usage.artworkBytes + usage.legacyURLCacheBytes

        Form {
            Section {
                Toggle("preferences.cache.enabled", isOn: Bindable(cachePrefs).isEnabled)

                Picker("preferences.cache.limit", selection: Bindable(cachePrefs).maxDiskMB) {
                    ForEach(CachePreferences.diskLimitPresetsMB, id: \.self) { mb in
                        Text(verbatim: "\(mb) MB").tag(mb)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!cachePrefs.isEnabled)

                Toggle("preferences.cache.restore_session", isOn: Bindable(cachePrefs).restoreLastSession)
                    .disabled(!cachePrefs.isEnabled)
            } header: {
                Text("preferences.cache.section")
            } footer: {
                Text("preferences.cache.footer")
            }

            Section {
                CacheUsageBar(
                    artworkBytes: artworkTotal,
                    lyricsBytes: usage.lyricsBytes,
                    translationsBytes: usage.translationsBytes,
                    geniusBytes: usage.geniusBytes,
                    sessionBytes: usage.sessionBytes,
                    limitBytes: limitBytes,
                )
                .padding(.vertical, 4)

                LabeledContent("preferences.cache.artwork") {
                    Text(verbatim: countSubtitle(bytes: artworkTotal, count: usage.artworkCount))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                LabeledContent("preferences.cache.lyrics") {
                    Text(verbatim: countSubtitle(bytes: usage.lyricsBytes, count: usage.lyricsCount))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                LabeledContent("preferences.cache.translations") {
                    Text(verbatim: formatted(usage.translationsBytes))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                LabeledContent("preferences.cache.genius") {
                    Text(verbatim: countSubtitle(bytes: usage.geniusBytes, count: usage.geniusCount))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                LabeledContent("preferences.cache.session") {
                    Text(verbatim: formatted(usage.sessionBytes))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                LabeledContent("preferences.cache.total") {
                    HStack(spacing: 10) {
                        if didClearRecently {
                            Text("preferences.cache.cleared")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .transition(.opacity)
                        }
                        Text(verbatim: "\(formatted(usage.totalBytes)) / \(cachePrefs.maxDiskMB) MB")
                            .fontWeight(.semibold)
                            .monospacedDigit()
                        Button("preferences.cache.clear", role: .destructive) {
                            Task {
                                await cacheManager.clearAll()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    didClearRecently = true
                                }
                                try? await Task.sleep(for: .seconds(2))
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    didClearRecently = false
                                }
                            }
                        }
                        .disabled(cacheManager.isClearing || usage.totalBytes == 0)
                    }
                }
            } header: {
                Text("preferences.cache.usage_section")
            }

            Section {
                Picker("preferences.soloist_cache.limit", selection: Binding(
                    get: { soloistLimitMB },
                    set: { newValue in
                        soloistLimitMB = newValue
                        Task {
                            await SoloistEngine.shared.updateCacheLimitMB(newValue)
                            await refreshSoloistCacheSize()
                        }
                    },
                )) {
                    ForEach(SoloistEngine.cacheSizePresetsMB, id: \.self) { mb in
                        Text(verbatim: mb == 0 ? String(localized: "preferences.soloist_cache.unlimited") : (mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"))
                            .tag(mb)
                    }
                }
                .pickerStyle(.segmented)

                LabeledContent("preferences.soloist_cache.usage") {
                    HStack(spacing: 10) {
                        if didClearSoloist {
                            Text("preferences.cache.cleared")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .transition(.opacity)
                        }
                        Text(verbatim: formatted(soloistCacheBytes))
                            .fontWeight(.semibold)
                            .monospacedDigit()
                        Button("preferences.cache.clear", role: .destructive) {
                            guard !isClearingSoloist else { return }
                            isClearingSoloist = true
                            Task {
                                await SoloistEngine.shared.clearAudioCache()
                                await refreshSoloistCacheSize()
                                isClearingSoloist = false
                                withAnimation(.easeInOut(duration: 0.2)) { didClearSoloist = true }
                                try? await Task.sleep(for: .seconds(2))
                                withAnimation(.easeInOut(duration: 0.25)) { didClearSoloist = false }
                            }
                        }
                        .disabled(isClearingSoloist || soloistCacheBytes == 0)
                    }
                }
            } header: {
                Text("preferences.soloist_cache.section")
            } footer: {
                Text("preferences.soloist_cache.footer")
            }

            Section {
                Toggle("local.settings.show_in_sidebar", isOn: Bindable(localLibrary).showInSidebar)

                if localLibrary.folders.isEmpty {
                    Text("local.settings.no_folders")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(localLibrary.folders) { folder in
                        LabeledContent {
                            HStack(spacing: 8) {
                                Text(verbatim: "\(localLibrary.trackCount(inFolder: folder.id)) · \(formatted(localLibrary.sizeBytes(inFolder: folder.id)))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Button {
                                    localLibrary.rescanFolder(id: folder.id)
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .buttonStyle(.borderless)
                                .disabled(localLibrary.isScanning)
                                Button(role: .destructive) {
                                    localLibrary.removeFolder(id: folder.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        } label: {
                            Text(verbatim: folder.displayName)
                                .lineLimit(1)
                        }
                    }
                }
                HStack {
                    Button("local.add_folder") {
                        localLibrary.presentAddFolderPanel()
                    }
                    if !localLibrary.folders.isEmpty {
                        Button("local.rescan") {
                            localLibrary.rescanAllFolders()
                        }
                        .disabled(localLibrary.isScanning)
                    }
                    Spacer()
                    Text(verbatim: formatted(localLibrary.totalSizeBytes))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } header: {
                Text("local.settings.section")
            } footer: {
                Text("local.settings.footer")
            }
        }
        .formStyle(.grouped)
        .task {
            await cacheManager.refreshUsage()
            await refreshSoloistCacheSize()
        }
    }

    private func refreshSoloistCacheSize() async {
        let bytes = await Task.detached(priority: .utility) {
            SoloistEngine.currentCacheUsageBytes()
        }.value
        soloistCacheBytes = bytes
    }
}

private struct CacheUsageBar: View {
    let artworkBytes: Int64
    let lyricsBytes: Int64
    let translationsBytes: Int64
    let geniusBytes: Int64
    let sessionBytes: Int64
    let limitBytes: Int64

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let segments: [(bytes: Int64, color: Color)] = [
                (artworkBytes, .accentColor),
                (lyricsBytes, .blue.opacity(0.75)),
                (translationsBytes, .green.opacity(0.75)),
                (geniusBytes, .orange.opacity(0.75)),
                (sessionBytes, .secondary.opacity(0.65)),
            ]
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                HStack(spacing: 1) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                        if seg.bytes > 0 {
                            let frac = min(1.0, max(0.008, Double(seg.bytes) / Double(limitBytes)))
                            Capsule()
                                .fill(seg.color)
                                .frame(width: max(3, w * frac))
                        }
                    }
                }
                .animation(.easeInOut(duration: 0.25), value: artworkBytes + lyricsBytes + translationsBytes + geniusBytes + sessionBytes)
            }
            .clipShape(Capsule())
        }
        .frame(height: 8)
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
