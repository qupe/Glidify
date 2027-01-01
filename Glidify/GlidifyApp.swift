//
//  GlidifyApp.swift
//  Glidify
//
//  Created by Ralph von der Heyden on 30.12.25.
//

import AppKit
import SwiftUI

// MARK: - Focused Values for Menu Commands

struct FocusedNavigationCoordinator: FocusedValueKey {
    typealias Value = NavigationCoordinator
}

struct FocusedHomeService: FocusedValueKey {
    typealias Value = HomeService
}

struct FocusedSectionRefreshAction: FocusedValueKey {
    typealias Value = @MainActor () async -> Void
}

extension FocusedValues {
    /// The key window's navigation, for the Navigate menu's sections and history.
    var navigationCoordinator: NavigationCoordinator? {
        get { self[FocusedNavigationCoordinator.self] }
        set { self[FocusedNavigationCoordinator.self] = newValue }
    }

    var homeService: HomeService? {
        get { self[FocusedHomeService.self] }
        set { self[FocusedHomeService.self] = newValue }
    }

    var sectionRefreshAction: (@MainActor () async -> Void)? {
        get { self[FocusedSectionRefreshAction.self] }
        set { self[FocusedSectionRefreshAction.self] = newValue }
    }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var allowedTermination = false

    func applicationDidFinishLaunching(_: Notification) {
        CursorSetCoalescer.install()
        if !GlidifyApp.hostsUnitTests {
            SmartCacheManager.shared.configureOnLaunch()
            SmartAudioDeviceManager.shared.start()
            MenuBarPlayerController.shared.install()
            AudioSettingsController.shared.pushToEngine()
            AppShortcutStore.shared.start()
            PrivateSessionController.shared.start()
            DiscordRPCService.shared.startIfEnabled()
            if CommandLine.arguments.contains("--verify-menubar") || CommandLine.arguments.contains("--verify-menubar-expanded") || CommandLine.arguments.contains("--verify-menubar-glass") {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3.5))
                    MenuBarPlayerController.shared.showPopover()
                }
            }
            installCLIObservers()
            GlidifyCLIControlServer.shared.start()
            AppUpdater.shared.startAutomaticChecks()
        }
        _ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            endSearchEditing(onClickOf: event)
            return event
        }
        _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            Self.handlePriorityPlaybackKey(event)
        }
    }

    func applicationWillTerminate(_: Notification) {
        GlidifyCLIControlServer.shared.stop()
    }

    @MainActor
    private func installCLIObservers() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            forName: GlidifyCLIConstants.configChangedNotification,
            object: nil,
            queue: .main,
        ) { note in
            let key = (note.userInfo?["key"] as? String) ?? (note.object as? String)
            let value = note.userInfo?["value"] as? String
            guard let key, let value else { return }
            MainActor.assumeIsolated {
                Self.applyLiveCLIConfig(key: key, value: value)
            }
        }
        dnc.addObserver(
            forName: GlidifyCLIConstants.openSectionNotification,
            object: nil,
            queue: .main,
        ) { note in
            let target = (note.userInfo?["target"] as? String) ?? (note.object as? String) ?? "app"
            MainActor.assumeIsolated {
                NSApp.activate()
                if target == "onboarding" {
                    NotificationCenter.default.post(name: GlidifyCLIConstants.localPreviewOnboardingNotification, object: nil)
                } else if target != "app" {
                    NotificationCenter.default.post(name: GlidifyCLIConstants.localSettingsTabNotification, object: target)
                }
            }
        }
    }

    @MainActor
    private static func applyLiveCLIConfig(key: String, value: String) {
        let defaults = UserDefaults.standard
        switch key {
        case "appearance":
            if let mode = AppearanceMode(rawValue: value) {
                defaults.set(mode.rawValue, forKey: AppearanceMode.storageKey)
                mode.apply()
            }
        case "accent":
            if let opt = AccentColorOption(rawValue: value) {
                AccentColorState.shared.option = opt
            }
        case "ui.scale":
            if let scale = Double(value) {
                UIScaleState.shared.scale = CGFloat(scale)
            }
        case "bar.tint.enabled":
            NowPlayingBarAppearanceState.shared.isTintEnabled = (value == "true")
        case "bar.tint.style":
            if let style = NowPlayingBarTintStyle(rawValue: value) {
                NowPlayingBarAppearanceState.shared.tintStyle = style
            }
        case "lyrics.language":
            LyricsPreferences.shared.targetLanguageCode = value
        case "lyrics.dual_subtitles":
            LyricsPreferences.shared.dualSubtitlesEnabled = (value == "true")
        case "lyrics.translate_genius":
            LyricsPreferences.shared.translateGeniusAnnotations = (value == "true")
        case "lyrics.offset_ms":
            if let ms = Int(value) {
                LyricsPreferences.shared.globalOffsetMs = ms
            }
        case "discord.enabled":
            DiscordRPCService.shared.isEnabled = (value == "true")
        case "menubar.enabled":
            MenuBarPlayerController.shared.isEnabled = (value == "true")
        case "menubar.layout":
            if let layout = MenuBarPlayerLayoutMode(rawValue: value) {
                MenuBarPlayerController.shared.layoutMode = layout
            }
        case "menubar.backdrop":
            if let style = MenuBarPlayerBackdropStyle(rawValue: value) {
                MenuBarPlayerController.shared.backdropStyle = style
            }
        case "shortcuts.global_enabled":
            AppShortcutStore.shared.isGlobalEnabled = (value == "true")
        case "soloist.cache_mb":
            if let mb = Int(value) {
                Task { await SoloistEngine.shared.updateCacheLimitMB(mb) }
            }
        default:
            break
        }
    }

    @MainActor
    private static func handlePriorityPlaybackKey(_ event: NSEvent) -> NSEvent? {
        guard !GlidifyApp.hostsUnitTests,
              NSApp.isActive,
              event.window != nil
        else { return event }

        // Let active shortcut recorder capture raw keystrokes without interception.
        if AppShortcutStore.shared.isRecording {
            return event
        }

        // Keep Space and Left/Right working normally whenever typing or navigating inside a text input.
        let firstResponder = event.window?.firstResponder
        if firstResponder is NSText {
            return event
        }
        if let textField = firstResponder as? NSTextField, textField.isEditable {
            return event
        }

        let playback = PlaybackViewModel.shared
        guard playback.isInitialized || SoloistEngine.isSetUp || playback.currentTrackUri != nil || playback.isPlaying else {
            return event
        }

        let playPauseBinding = AppShortcutStore.shared.binding(for: .playPause)
        if playPauseBinding.modifiersRaw == 0, playPauseBinding.matches(event: event) {
            if !event.isARepeat {
                if playback.isPlaying {
                    playback.pause()
                } else {
                    playback.resume()
                }
            }
            return nil
        }

        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard event.modifierFlags.intersection(disallowedModifiers).isEmpty else {
            return event
        }

        switch event.keyCode {
        case 123: // Left Arrow: rewind 5 seconds (unless reassigned)
            guard playback.currentTrackUri != nil else { return event }
            playback.seekBy(seconds: -5)
            return nil

        case 124: // Right Arrow: fast-forward 5 seconds (unless reassigned)
            guard playback.currentTrackUri != nil else { return event }
            playback.seekBy(seconds: 5)
            return nil

        default:
            return event
        }
    }

    /// Holds the quit until the session has shut down, whose disconnect takes its device off
    /// Spotify Connect, and Soloist, which plays for this Mac, has left it too: its process
    /// ends with the app's. Two seconds at most, since a PutState on a dead network waits
    /// fifteen.
    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        SessionSnapshotStore.shared.flushNow()
        SessionSnapshotStore.shared.detach()
        AppShortcutStore.shared.stop()
        DiscordRPCService.shared.shutdown()
        AudioFXEngine.shared.shutdown()
        Task {
            async let soloist: Void = SoloistEngine.shared.stop()
            await LibrespotClient.shared.shutdown()
            await soloist
            allowTermination()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated {
                self?.allowTermination()
            }
        }
        return .terminateLater
    }

    private func allowTermination() {
        guard !allowedTermination else { return }
        allowedTermination = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}

// MARK: - App

struct GlidifyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var windowState: WindowState
    /// Sign-in, and with it the signed-in account's store and services, which a closed window
    /// does not take with it (`LoggedInSession`). None in the unit-test host, where its grant
    /// would sign the developer in, and a test's revocation could sign them out.
    @State private var auth: AuthViewModel?
    @AppStorage(AppearanceMode.storageKey) private var appearanceMode: AppearanceMode = .system
    @AppStorage(AccentColorOption.storageKey) private var accentRaw = AccentColorOption.white.rawValue

    private var accentColorOption: AccentColorOption {
        AccentColorOption(rawValue: accentRaw) ?? .white
    }

    init() {
        // Before anything reads what the first launch outside the App Sandbox finds in the old
        // container. `auth` is built after it for that reason. The keychain copy of the
        // built-in player's stored login goes with it, once. Not when hosting the tests,
        // which must not move or delete the developer's data.
        if !Self.hostsUnitTests {
            ContainerMigration.runOnce()
            ContainerMigration.migrateFromLegacySpotiflyOnce()
            KeychainManager.clearStoredLoginOnce()
        }
        _windowState = State(initialValue: WindowState())
        _auth = State(initialValue: Self.hostsUnitTests ? nil : AuthViewModel())

        // Set activation policy to regular to support media keys
        NSApplication.shared.setActivationPolicy(.regular)

        // Nothing reads the dashboard grant any more; this is where the last copy of it on an
        // upgraded machine gets thrown away.
        KeychainManager.purgeDashboardGrant()
    }

    /// Hosting the unit tests (`TEST_HOST`), the app finds the developer's grant and Connect
    /// device id, so its content would sign in and register as the Debug app the
    /// developer has open. The tests need the app's code, not its window, nor the wake's rebuild
    /// in `PlaybackViewModel`, which a test that reaches the shared instance would set up.
    static let hostsUnitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var body: some Scene {
        WindowGroup {
            if let auth {
                mainWindow(auth: auth)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 840)
        .windowResizability(windowState.isMiniPlayerMode ? .contentSize : .automatic)
        .commands {
            CommandGroup(replacing: .sidebar) {
                Button("sidebar.toggle") {
                    windowState.toggleSidebar()
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(windowState.isMiniPlayerMode || windowState.isFullScreenPlayer)
            }
            GlidifyCommands(sessions: auth?.sessions, windowState: windowState)
        }

        Settings {
            PreferencesView()
                .preferredColorScheme(appearanceMode.colorScheme)
                .tint(accentColorOption.resolvedColor(for: appearanceMode.colorScheme ?? .dark))
                .textCase(LowercaseUIState.shared.isEnabled ? .lowercase : nil)
        }
    }

    private func mainWindow(auth: AuthViewModel) -> some View {
        ContentView()
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { notification in
                windowState.exitMiniPlayerMode(window: notification.object as? NSWindow)
                windowState.isNativeFullScreen = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
                windowState.isNativeFullScreen = false
            }
            .environment(windowState)
            // Speakers and the play alert offer the grant again, and it is this view model that
            // runs it.
            .environment(auth)
            .environment(PlayerModel.shared)
            // Here rather than in `LoggedInView`, which reads it itself and so cannot be the one
            // to inject it. It lives as long as the process, like the player model.
            .environment(PlaybackViewModel.shared)
            .preferredColorScheme(appearanceMode.colorScheme)
            .tint(accentColorOption.resolvedColor(for: appearanceMode.colorScheme ?? .dark))
            .environment(\.dynamicTypeSize, UIScaleState.shared.dynamicTypeSize)
            .textCase(LowercaseUIState.shared.isEnabled ? .lowercase : nil)
            .onChange(of: appearanceMode, initial: true) { _, mode in
                mode.apply()
            }
            // The window that is open takes any `glidify://` URL, such as the
            // sign-in page's link back to the app. Unclaimed, each one opened a second
            // main window with its own services.
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .onOpenURL { url in
                guard url.scheme?.lowercased() == "glidify",
                      url.host?.lowercased() == "jam",
                      let jam = auth.sessions.current?.jamService
                else { return }
                Task { @MainActor in
                    await jam.openInvite(from: url.absoluteString)
                }
            }
    }
}

// MARK: - Menu Commands

struct GlidifyCommands: Commands {
    /// Nil in the unit-test host.
    let sessions: LoggedInSessions?
    let windowState: WindowState
    @FocusedValue(\.navigationCoordinator) var navigationCoordinator
    @FocusedValue(\.homeService) var homeService
    @FocusedValue(\.sectionRefreshAction) var sectionRefreshAction

    private var playbackViewModel: PlaybackViewModel {
        PlaybackViewModel.shared
    }

    var body: some Commands {
        // Observe overrides so macOS menus update glyphs/bindings immediately after recording.
        let _ = AppShortcutStore.shared.appOverrides
        // App menu: Check for Updates…
        CommandGroup(after: .appInfo) {
            Button("updates.menu_check") {
                Task { @MainActor in
                    let updater = AppUpdater.shared
                    await updater.checkForUpdates(manual: true)
                    if updater.availableRelease != nil {
                        updater.presentUpdatePrompt()
                    } else if let err = updater.lastError {
                        GlidifyDialogCenter.shared.presentConfirm(
                            title: String(localized: "updates.check_failed"),
                            message: err,
                            actionTitle: String(localized: "action.ok"),
                            onConfirm: {},
                        )
                    } else {
                        GlidifyDialogCenter.shared.presentConfirm(
                            title: String(localized: "updates.up_to_date"),
                            message: String(localized: "updates.up_to_date_message \(AppUpdater.currentVersion)"),
                            actionTitle: String(localized: "action.ok"),
                            onConfirm: {},
                        )
                    }
                }
            }
            Divider()
        }

        // Replace default New Window command
        CommandGroup(replacing: .newItem) {}

        // The View menu, as in Music. Only a signed-in window has a player to shrink to.
        CommandGroup(after: .sidebar) {
            Toggle("mini_player.menu", isOn: Binding(
                get: { windowState.isMiniPlayerMode },
                set: { _ in windowState.toggleMiniPlayerMode() },
            ))
            .keyboardShortcut(AppShortcut.miniPlayer)
            .disabled(navigationCoordinator == nil && !windowState.isMiniPlayerMode)

            Toggle("full_screen_player.menu", isOn: Binding(
                get: { windowState.isFullScreenPlayer },
                set: { _ in windowState.toggleFullScreenPlayer() },
            ))
            .keyboardShortcut(AppShortcut.fullScreenPlayer)
            .disabled(navigationCoordinator == nil && !windowState.isFullScreenPlayer)

            Toggle(
                "inspector.title",
                isOn: Binding(
                    get: { windowState.effectiveInspectorPresented },
                    set: { _ in windowState.toggleInspector() },
                ),
            )
                .keyboardShortcut(AppShortcut.inspector)
                .disabled(navigationCoordinator == nil || windowState.isMiniPlayerMode || windowState.isFullScreenPlayer)

            Divider()

            Toggle(
                "floating_lyrics.menu",
                isOn: Binding(
                    get: { FloatingLyricsController.shared.isVisible },
                    set: { _ in FloatingLyricsController.shared.toggle() },
                ),
            )
                .keyboardShortcut(AppShortcut.floatingLyrics)

            Toggle(
                "floating_lyrics.click_through",
                isOn: Binding(
                    get: { FloatingLyricsController.shared.isClickThrough },
                    set: { FloatingLyricsController.shared.setClickThrough($0) },
                ),
            )
                .keyboardShortcut(AppShortcut.floatingLyricsClickThrough)
                .disabled(!FloatingLyricsController.shared.isVisible)
        }

        // Playback menu
        CommandMenu("menu.playback") {
            Button("menu.play_pause") {
                if playbackViewModel.isPlaying {
                    playbackViewModel.pause()
                } else {
                    playbackViewModel.resume()
                }
            }
            .keyboardShortcut(AppShortcut.playPause)

            Button("menu.next_track") {
                playbackViewModel.next()
            }
            .keyboardShortcut(AppShortcut.nextTrack)

            Button("menu.previous_track") {
                playbackViewModel.previous()
            }
            .keyboardShortcut(AppShortcut.previousTrack)

            Divider()

            VolumeMenuItems(playbackViewModel: playbackViewModel)

            SleepTimerMenuItems()

            Divider()

            Button("menu.like_track") {
                Task {
                    await playbackViewModel.toggleCurrentTrackFavorite()
                }
            }
            .keyboardShortcut(AppShortcut.likeTrack)
        }

        // Navigation menu
        CommandMenu("menu.navigate") {
            NavigationHistoryMenuItems(coordinator: navigationCoordinator)

            Divider()

            Button("nav.startpage") {
                navigationCoordinator?.selectNavigationItem(.startpage)
            }
            .keyboardShortcut(AppShortcut.home)
            .disabled(navigationCoordinator == nil)

            Button("menu.favorites") {
                navigationCoordinator?.selectNavigationItem(.favorites)
            }
            .keyboardShortcut(AppShortcut.favorites)
            .disabled(navigationCoordinator == nil)

            Button("menu.playlists") {
                navigationCoordinator?.selectNavigationItem(.playlists)
            }
            .keyboardShortcut(AppShortcut.playlists)
            .disabled(navigationCoordinator == nil)

            Button("menu.albums") {
                navigationCoordinator?.selectNavigationItem(.albums)
            }
            .keyboardShortcut(AppShortcut.albums)
            .disabled(navigationCoordinator == nil)

            Button("menu.artists") {
                navigationCoordinator?.selectNavigationItem(.artists)
            }
            .keyboardShortcut(AppShortcut.artists)
            .disabled(navigationCoordinator == nil)

            Divider()

            Button("menu.search") {
                focusToolbarSearchField()
            }
            .keyboardShortcut(AppShortcut.search)

            Button("menu.command_palette") {
                windowState.toggleCommandPalette()
            }
            .keyboardShortcut(AppShortcut.commandPalette)
            .disabled(navigationCoordinator == nil || windowState.isMiniPlayerMode)

            Button("menu.refresh") {
                if let sectionRefreshAction {
                    Task { await sectionRefreshAction() }
                } else if let homeService {
                    Task { await homeService.refresh() }
                }
            }
            .keyboardShortcut(AppShortcut.refresh)
            .disabled(sectionRefreshAction == nil && homeService == nil)
        }

        #if DEBUG
            // Developer tools, in English only: titles passed as `String` are not looked up as
            // localization keys.
            CommandMenu("Debug" as String) {
                Button("Dump Store to Clipboard" as String) {
                    sessions?.current?.store.debugDumpJSON()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                // The grant's own token, which is what every request now carries. Paste it
                // into a curl and you are the app.
                Button("Copy Access Token" as String) {
                    Task {
                        guard let token = try? await KeymasterSession.shared.accessToken() else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(token, forType: .string)
                    }
                }
            }
        #endif
    }
}

/// ⌘↑ and ⌘↓, ten points of the volume the bar's slider moves, greyed as the slider is while the
/// device playing controls its own. A view of its own, for the reason the history items below
/// are: so it follows the device as it changes.
private struct VolumeMenuItems: View {
    let playbackViewModel: PlaybackViewModel

    var body: some View {
        let _ = AppShortcutStore.shared.appOverrides
        Button("menu.volume_up") {
            playbackViewModel.stepVolume(by: 0.1)
        }
        .keyboardShortcut(AppShortcut.volumeUp)
        .disabled(playbackViewModel.sliderRefused)

        Button("menu.volume_down") {
            playbackViewModel.stepVolume(by: -0.1)
        }
        .keyboardShortcut(AppShortcut.volumeDown)
        .disabled(playbackViewModel.sliderRefused)
    }
}

/// The history the toolbar's arrows step through, under the shortcuts Safari, Finder and Music
/// use for it; ⌘← and ⌘→ are Previous and Next track.
///
/// A view of its own, so its body follows the coordinator as it moves: the menu's own body is
/// drawn again only when a focused value changes, and the coordinator stays the same object.
private struct SleepTimerMenuItems: View {
    private let sleepTimer = SleepTimerController.shared

    var body: some View {
        Menu(sleepTimer.isActive ? sleepTimer.statusLabel : String(localized: "sleep_timer.title")) {
            if sleepTimer.isActive {
                Text(sleepTimer.statusLabel)
                Divider()
            }
            ForEach(SleepTimerController.minutePresets, id: \.self) { minutes in
                Button(String(localized: "sleep_timer.minutes \(minutes)")) {
                    sleepTimer.start(minutes: minutes)
                }
            }
            Button {
                sleepTimer.startEndOfTrack()
            } label: {
                if sleepTimer.isEndOfTrack {
                    Label(String(localized: "sleep_timer.end_of_track"), systemImage: "checkmark")
                } else {
                    Text(String(localized: "sleep_timer.end_of_track"))
                }
            }
            if sleepTimer.isActive {
                Divider()
                if !sleepTimer.isEndOfTrack {
                    Button(String(localized: "sleep_timer.add_five")) {
                        sleepTimer.addMinutes(5)
                    }
                }
                Button(String(localized: "sleep_timer.cancel")) {
                    sleepTimer.cancel()
                }
            }
        }
    }
}

private struct NavigationHistoryMenuItems: View {
    let coordinator: NavigationCoordinator?

    var body: some View {
        let _ = AppShortcutStore.shared.appOverrides
        Button("nav.back") {
            coordinator?.navigateBackward()
        }
        .keyboardShortcut(AppShortcut.back)
        .disabled(coordinator?.canNavigateBackward != true)

        Button("nav.forward") {
            coordinator?.navigateForward()
        }
        .keyboardShortcut(AppShortcut.forward)
        .disabled(coordinator?.canNavigateForward != true)
    }
}

// MARK: - Search Field Focus

/// Borderless AppKit text field subclass used inside `TopBarSearchPill` so ⌘F and click-outside
/// resignation locate it cleanly without AppKit `NSSearchFieldCell` icon/text overlap bugs.
class GlidifyBaseSearchTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            if let editor = currentEditor() as? NSTextView {
                editor.insertionPointColor = .labelColor
            }
            onFocusChange?(true)
        }
        return accepted
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChange?(false)
    }
}

final class GlidifyToolbarSearchTextField: GlidifyBaseSearchTextField {}

final class GlidifyLocalSearchTextField: GlidifyBaseSearchTextField {}

/// Focuses the toolbar's always-visible `.searchable` field. SwiftUI offers no API
/// to focus an always-visible search field, so we make the underlying text field
/// the window's first responder. No-op if the field can't be found.
@MainActor
func focusToolbarSearchField() {
    let windows = NSApp.windows.sorted { $0.isKeyWindow && !$1.isKeyWindow }
    for window in windows where window.isVisible {
        // The toolbar lives in the window frame view, above contentView.
        if let field = firstSearchField(in: window.contentView?.superview ?? window.contentView) {
            window.makeFirstResponder(field)
            return
        }
    }
}

/// Ends the search field's editing on a click anywhere else in its window.
///
/// SwiftUI's lists and grids take no focus when clicked, so once the toolbar's field had it, from
/// a click or ⌘F, it kept it: Space typed into the field and never reached the Playback menu's
/// Play/Pause. In an AppKit window, the list clicked on would have taken the focus.
func endSearchEditing(onClickOf event: NSEvent) {
    guard let window = event.window else { return }
    let activeField: NSTextField? = if let f = (window.firstResponder as? NSText)?.delegate as? GlidifyBaseSearchTextField {
        f
    } else if let f = (window.firstResponder as? NSText)?.delegate as? NSSearchField {
        f
    } else {
        nil
    }
    guard let field = activeField else { return }
    // Keep focus when clicking anywhere inside the surrounding glass search capsule (icon or clear button).
    let hitTarget = field.superview?.superview ?? field
    guard !hitTarget.bounds.contains(hitTarget.convert(event.locationInWindow, from: nil)) else { return }
    window.makeFirstResponder(nil)
    (field as? GlidifyBaseSearchTextField)?.onFocusChange?(false)
}

private func firstSearchField(in view: NSView?) -> NSTextField? {
    guard let view else { return nil }
    if let field = view as? GlidifyToolbarSearchTextField {
        return field
    }
    if let field = view as? NSSearchField {
        return field
    }
    for subview in view.subviews {
        if let field = firstSearchField(in: subview) {
            return field
        }
    }
    return nil
}
