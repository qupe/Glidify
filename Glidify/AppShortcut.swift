//
//  AppShortcut.swift
//  Glidify
//
//  Customizable in-app keyboard shortcuts (menu bindings + recorder store) and
//  system-wide Carbon global hotkeys (zero Accessibility permission required).
//

import AppKit
import Carbon.HIToolbox
import SwiftUI

// MARK: - Serializable Key Binding

struct ShortcutBinding: Codable, Equatable, Sendable {
    /// macOS virtual key code (layout-independent across EN/RU/DE/FR keyboards).
    let keyCode: UInt16
    /// Lowercase ASCII/display character fallback for SwiftUI `KeyEquivalent` & display.
    let character: String
    /// Bitmask using Carbon modifier flags (`controlKey`, `optionKey`, `shiftKey`, `cmdKey`).
    let modifiersRaw: UInt32

    static let controlMask = UInt32(controlKey)
    static let optionMask = UInt32(optionKey)
    static let shiftMask = UInt32(shiftKey)
    static let commandMask = UInt32(cmdKey)
    private static let allModifiersMask = controlMask | optionMask | shiftMask | commandMask

    init(keyCode: UInt16, character: String, modifiersRaw: UInt32) {
        self.keyCode = keyCode
        self.character = character
        self.modifiersRaw = modifiersRaw & Self.allModifiersMask
    }

    init(keyCode: UInt16, character: String, modifiers: SwiftUI.EventModifiers) {
        var raw: UInt32 = 0
        if modifiers.contains(.control) { raw |= Self.controlMask }
        if modifiers.contains(.option) { raw |= Self.optionMask }
        if modifiers.contains(.shift) { raw |= Self.shiftMask }
        if modifiers.contains(.command) { raw |= Self.commandMask }
        self.init(keyCode: keyCode, character: character, modifiersRaw: raw)
    }

    var eventModifiers: SwiftUI.EventModifiers {
        var mods: SwiftUI.EventModifiers = []
        if modifiersRaw & Self.controlMask != 0 { mods.insert(.control) }
        if modifiersRaw & Self.optionMask != 0 { mods.insert(.option) }
        if modifiersRaw & Self.shiftMask != 0 { mods.insert(.shift) }
        if modifiersRaw & Self.commandMask != 0 { mods.insert(.command) }
        return mods
    }

    var nsEventModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiersRaw & Self.controlMask != 0 { flags.insert(.control) }
        if modifiersRaw & Self.optionMask != 0 { flags.insert(.option) }
        if modifiersRaw & Self.shiftMask != 0 { flags.insert(.shift) }
        if modifiersRaw & Self.commandMask != 0 { flags.insert(.command) }
        return flags
    }

    var carbonModifiers: UInt32 {
        modifiersRaw & Self.allModifiersMask
    }

    var keyEquivalent: KeyEquivalent {
        switch Int(keyCode) {
        case kVK_Space: return .space
        case kVK_RightArrow: return .rightArrow
        case kVK_LeftArrow: return .leftArrow
        case kVK_UpArrow: return .upArrow
        case kVK_DownArrow: return .downArrow
        case kVK_Return: return .return
        case kVK_Tab: return .tab
        case kVK_Escape: return .escape
        case kVK_Delete: return .delete
        case kVK_Home: return .home
        case kVK_End: return .end
        case kVK_PageUp: return .pageUp
        case kVK_PageDown: return .pageDown
        default:
            if let ch = character.lowercased().first {
                return KeyEquivalent(ch)
            }
            return .space
        }
    }

    var keyboardShortcut: KeyboardShortcut {
        KeyboardShortcut(keyEquivalent, modifiers: eventModifiers)
    }

    var glyphs: String {
        var prefix = ""
        if modifiersRaw & Self.controlMask != 0 { prefix += "⌃" }
        if modifiersRaw & Self.optionMask != 0 { prefix += "⌥" }
        if modifiersRaw & Self.shiftMask != 0 { prefix += "⇧" }
        if modifiersRaw & Self.commandMask != 0 { prefix += "⌘" }
        return prefix + Self.keyLabel(keyCode: keyCode, character: character)
    }

    func matches(event: NSEvent) -> Bool {
        let relevant: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
        return event.keyCode == keyCode && event.modifierFlags.intersection(relevant) == nsEventModifiers
    }

    static func from(event: NSEvent, requireModifierForLetters: Bool) -> ShortcutBinding? {
        let code = event.keyCode
        // Reject bare modifier presses.
        let modifierKeyCodes: Set<UInt16> = [
            UInt16(kVK_Command), UInt16(kVK_RightCommand),
            UInt16(kVK_Shift), UInt16(kVK_RightShift),
            UInt16(kVK_Option), UInt16(kVK_RightOption),
            UInt16(kVK_Control), UInt16(kVK_RightControl),
            UInt16(kVK_CapsLock), UInt16(kVK_Function),
        ]
        if modifierKeyCodes.contains(code) { return nil }

        let flags = event.modifierFlags
        var raw: UInt32 = 0
        if flags.contains(.control) { raw |= controlMask }
        if flags.contains(.option) { raw |= optionMask }
        if flags.contains(.shift) { raw |= shiftMask }
        if flags.contains(.command) { raw |= commandMask }

        let isFunctionKey = functionKeyNames[Int(code)] != nil
        let isSpecialAllowed = code == UInt16(kVK_Space)
            || code == UInt16(kVK_LeftArrow)
            || code == UInt16(kVK_RightArrow)
            || code == UInt16(kVK_UpArrow)
            || code == UInt16(kVK_DownArrow)
            || isFunctionKey

        if requireModifierForLetters && raw == 0 && !isSpecialAllowed {
            return nil
        }

        let char = Self.canonicalCharacter(for: code, fallback: event.charactersIgnoringModifiers ?? "")
        return ShortcutBinding(keyCode: code, character: char, modifiersRaw: raw)
    }

    private static let fixedCharacters: [Int: String] = [
        kVK_ANSI_A: "a", kVK_ANSI_B: "b", kVK_ANSI_C: "c", kVK_ANSI_D: "d",
        kVK_ANSI_E: "e", kVK_ANSI_F: "f", kVK_ANSI_G: "g", kVK_ANSI_H: "h",
        kVK_ANSI_I: "i", kVK_ANSI_J: "j", kVK_ANSI_K: "k", kVK_ANSI_L: "l",
        kVK_ANSI_M: "m", kVK_ANSI_N: "n", kVK_ANSI_O: "o", kVK_ANSI_P: "p",
        kVK_ANSI_Q: "q", kVK_ANSI_R: "r", kVK_ANSI_S: "s", kVK_ANSI_T: "t",
        kVK_ANSI_U: "u", kVK_ANSI_V: "v", kVK_ANSI_W: "w", kVK_ANSI_X: "x",
        kVK_ANSI_Y: "y", kVK_ANSI_Z: "z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
        kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/",
        kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_Grave: "`",
        kVK_ANSI_Backslash: "\\",
    ]

    private static let functionKeyNames: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
        kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16",
        kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    private static func canonicalCharacter(for keyCode: UInt16, fallback: String) -> String {
        let code = Int(keyCode)
        if let fixed = fixedCharacters[code] { return fixed }
        if let fn = functionKeyNames[code] { return fn }
        switch code {
        case kVK_Space: return " "
        case kVK_RightArrow: return "→"
        case kVK_LeftArrow: return "←"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        default:
            return fallback.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func keyLabel(keyCode: UInt16, character: String) -> String {
        let code = Int(keyCode)
        if let fn = functionKeyNames[code] { return fn }
        switch code {
        case kVK_Space: return String(localized: "preferences.shortcut.space")
        case kVK_RightArrow: return "→"
        case kVK_LeftArrow: return "←"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        default:
            return character.uppercased()
        }
    }
}

// MARK: - In-App Shortcuts

enum AppShortcut: String, CaseIterable, Identifiable {
    case playPause
    case nextTrack
    case previousTrack
    case volumeUp
    case volumeDown
    case likeTrack
    case search
    case commandPalette
    case sidebar
    case inspector
    case miniPlayer
    case fullScreenPlayer
    case floatingLyrics
    case floatingLyricsClickThrough
    case back
    case forward
    case home
    case favorites
    case playlists
    case albums
    case artists
    case refresh
    case settings

    var id: String { rawValue }

    /// Settings (`⌘,`) stays system-managed so preferences are never locked out.
    var isCustomizable: Bool {
        self != .settings
    }

    var title: LocalizedStringKey {
        switch self {
        case .playPause: "menu.play_pause"
        case .nextTrack: "menu.next_track"
        case .previousTrack: "menu.previous_track"
        case .volumeUp: "menu.volume_up"
        case .volumeDown: "menu.volume_down"
        case .likeTrack: "menu.like_track"
        case .search: "menu.search"
        case .commandPalette: "menu.command_palette"
        case .sidebar: "preferences.shortcut.sidebar"
        case .inspector: "inspector.title"
        case .miniPlayer: "mini_player.menu"
        case .fullScreenPlayer: "full_screen_player.menu"
        case .floatingLyrics: "floating_lyrics.menu"
        case .floatingLyricsClickThrough: "floating_lyrics.click_through"
        case .back: "nav.back"
        case .forward: "nav.forward"
        case .home: "nav.startpage"
        case .favorites: "menu.favorites"
        case .playlists: "menu.playlists"
        case .albums: "menu.albums"
        case .artists: "menu.artists"
        case .refresh: "menu.refresh"
        case .settings: "nav.settings"
        }
    }

    var titleText: String {
        switch self {
        case .playPause: String(localized: "menu.play_pause")
        case .nextTrack: String(localized: "menu.next_track")
        case .previousTrack: String(localized: "menu.previous_track")
        case .volumeUp: String(localized: "menu.volume_up")
        case .volumeDown: String(localized: "menu.volume_down")
        case .likeTrack: String(localized: "menu.like_track")
        case .search: String(localized: "menu.search")
        case .commandPalette: String(localized: "menu.command_palette")
        case .sidebar: String(localized: "preferences.shortcut.sidebar")
        case .inspector: String(localized: "inspector.title")
        case .miniPlayer: String(localized: "mini_player.menu")
        case .fullScreenPlayer: String(localized: "full_screen_player.menu")
        case .floatingLyrics: String(localized: "floating_lyrics.menu")
        case .floatingLyricsClickThrough: String(localized: "floating_lyrics.click_through")
        case .back: String(localized: "nav.back")
        case .forward: String(localized: "nav.forward")
        case .home: String(localized: "nav.startpage")
        case .favorites: String(localized: "menu.favorites")
        case .playlists: String(localized: "menu.playlists")
        case .albums: String(localized: "menu.albums")
        case .artists: String(localized: "menu.artists")
        case .refresh: String(localized: "menu.refresh")
        case .settings: String(localized: "nav.settings")
        }
    }

    var defaultBinding: ShortcutBinding {
        switch self {
        case .playPause: ShortcutBinding(keyCode: UInt16(kVK_Space), character: " ", modifiers: [])
        case .nextTrack: ShortcutBinding(keyCode: UInt16(kVK_RightArrow), character: "→", modifiers: .command)
        case .previousTrack: ShortcutBinding(keyCode: UInt16(kVK_LeftArrow), character: "←", modifiers: .command)
        case .volumeUp: ShortcutBinding(keyCode: UInt16(kVK_UpArrow), character: "↑", modifiers: .command)
        case .volumeDown: ShortcutBinding(keyCode: UInt16(kVK_DownArrow), character: "↓", modifiers: .command)
        case .likeTrack: ShortcutBinding(keyCode: UInt16(kVK_ANSI_L), character: "l", modifiers: .command)
        case .search: ShortcutBinding(keyCode: UInt16(kVK_ANSI_F), character: "f", modifiers: .command)
        case .commandPalette: ShortcutBinding(keyCode: UInt16(kVK_ANSI_K), character: "k", modifiers: .command)
        case .sidebar: ShortcutBinding(keyCode: UInt16(kVK_ANSI_S), character: "s", modifiers: [.control, .command])
        case .inspector: ShortcutBinding(keyCode: UInt16(kVK_ANSI_I), character: "i", modifiers: [.option, .command])
        case .miniPlayer: ShortcutBinding(keyCode: UInt16(kVK_ANSI_M), character: "m", modifiers: [.option, .command])
        case .fullScreenPlayer: ShortcutBinding(keyCode: UInt16(kVK_ANSI_F), character: "f", modifiers: [.shift, .command])
        case .floatingLyrics: ShortcutBinding(keyCode: UInt16(kVK_ANSI_L), character: "l", modifiers: [.option, .command])
        case .floatingLyricsClickThrough: ShortcutBinding(keyCode: UInt16(kVK_ANSI_L), character: "l", modifiers: [.shift, .option, .command])
        case .back: ShortcutBinding(keyCode: UInt16(kVK_ANSI_LeftBracket), character: "[", modifiers: .command)
        case .forward: ShortcutBinding(keyCode: UInt16(kVK_ANSI_RightBracket), character: "]", modifiers: .command)
        case .home: ShortcutBinding(keyCode: UInt16(kVK_ANSI_0), character: "0", modifiers: .command)
        case .favorites: ShortcutBinding(keyCode: UInt16(kVK_ANSI_1), character: "1", modifiers: .command)
        case .playlists: ShortcutBinding(keyCode: UInt16(kVK_ANSI_2), character: "2", modifiers: .command)
        case .albums: ShortcutBinding(keyCode: UInt16(kVK_ANSI_3), character: "3", modifiers: .command)
        case .artists: ShortcutBinding(keyCode: UInt16(kVK_ANSI_4), character: "4", modifiers: .command)
        case .refresh: ShortcutBinding(keyCode: UInt16(kVK_ANSI_R), character: "r", modifiers: .command)
        case .settings: ShortcutBinding(keyCode: UInt16(kVK_ANSI_Comma), character: ",", modifiers: .command)
        }
    }

    @MainActor
    var binding: ShortcutBinding {
        AppShortcutStore.shared.binding(for: self)
    }

    @MainActor
    var shortcut: KeyboardShortcut {
        binding.keyboardShortcut
    }

    @MainActor
    var glyphs: String {
        binding.glyphs
    }
}

// MARK: - Global System-Wide Hotkeys (Carbon RegisterEventHotKey)

enum GlobalShortcutAction: String, CaseIterable, Identifiable {
    case playPause
    case nextTrack
    case previousTrack
    case likeTrack
    case showWindow
    case switchOutputDevice
    case cycleAudioOutput

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .playPause: "shortcut.global.play_pause"
        case .nextTrack: "shortcut.global.next_track"
        case .previousTrack: "shortcut.global.previous_track"
        case .likeTrack: "shortcut.global.like_track"
        case .showWindow: "shortcut.global.show_window"
        case .switchOutputDevice: "shortcut.global.switch_device"
        case .cycleAudioOutput: "shortcut.global.cycle_audio_output"
        }
    }

    var titleText: String {
        switch self {
        case .playPause: String(localized: "shortcut.global.play_pause")
        case .nextTrack: String(localized: "shortcut.global.next_track")
        case .previousTrack: String(localized: "shortcut.global.previous_track")
        case .likeTrack: String(localized: "shortcut.global.like_track")
        case .showWindow: String(localized: "shortcut.global.show_window")
        case .switchOutputDevice: String(localized: "shortcut.global.switch_device")
        case .cycleAudioOutput: String(localized: "shortcut.global.cycle_audio_output")
        }
    }

    var hotKeyId: UInt32 {
        switch self {
        case .playPause: 1
        case .nextTrack: 2
        case .previousTrack: 3
        case .likeTrack: 4
        case .showWindow: 5
        case .switchOutputDevice: 6
        case .cycleAudioOutput: 7
        }
    }

    var defaultBinding: ShortcutBinding {
        switch self {
        case .playPause: ShortcutBinding(keyCode: UInt16(kVK_Space), character: " ", modifiers: [.control, .option])
        case .nextTrack: ShortcutBinding(keyCode: UInt16(kVK_RightArrow), character: "→", modifiers: [.control, .option])
        case .previousTrack: ShortcutBinding(keyCode: UInt16(kVK_LeftArrow), character: "←", modifiers: [.control, .option])
        case .likeTrack: ShortcutBinding(keyCode: UInt16(kVK_ANSI_L), character: "l", modifiers: [.control, .option])
        case .showWindow: ShortcutBinding(keyCode: UInt16(kVK_ANSI_G), character: "g", modifiers: [.control, .option])
        case .switchOutputDevice: ShortcutBinding(keyCode: UInt16(kVK_ANSI_D), character: "d", modifiers: [.control, .option])
        case .cycleAudioOutput: ShortcutBinding(keyCode: UInt16(kVK_ANSI_O), character: "o", modifiers: [.control, .option])
        }
    }
}

// MARK: - Shortcut Store & Carbon HotKey Manager

@MainActor
@Observable
final class AppShortcutStore {
    static let shared = AppShortcutStore()

    private static let appBindingsKey = "appShortcutBindings.v1"
    private static let globalBindingsKey = "globalShortcutBindings.v1"
    private static let globalDisabledKey = "globalShortcutDisabled.v1"
    private static let globalEnabledKey = "globalHotKeysEnabled.v1"
    private static let hotKeySignature: OSType = 0x474C_4446 // 'GLDF'

    private(set) var appOverrides: [String: ShortcutBinding]
    private(set) var globalOverrides: [String: ShortcutBinding]
    private(set) var disabledGlobals: Set<String>
    var isGlobalEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isGlobalEnabled, forKey: Self.globalEnabledKey)
            reregisterGlobalHotKeys()
        }
    }

    /// Temporarily pauses Carbon hotkeys while recording a new shortcut so pressing an existing combo records cleanly.
    var isRecording = false {
        didSet {
            if isRecording != oldValue {
                reregisterGlobalHotKeys()
            }
        }
    }

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var dynamicClickThroughHotKey: EventHotKeyRef?
    private static let dynamicClickThroughHotKeyId: UInt32 = 100
    private var isStarted = false

    private init() {
        appOverrides = Self.loadMap(forKey: Self.appBindingsKey)
        globalOverrides = Self.loadMap(forKey: Self.globalBindingsKey)
        disabledGlobals = Set(UserDefaults.standard.stringArray(forKey: Self.globalDisabledKey) ?? [])
        isGlobalEnabled = UserDefaults.standard.bool(forKey: Self.globalEnabledKey)
    }

    func start() {
        guard !isStarted, !GlidifyApp.hostsUnitTests else { return }
        isStarted = true
        installCarbonHandlerIfNeeded()
        reregisterGlobalHotKeys()
    }

    func stop() {
        unregisterAllHotKeys()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        isStarted = false
    }

    // MARK: - App Shortcuts

    func binding(for shortcut: AppShortcut) -> ShortcutBinding {
        guard shortcut.isCustomizable, let custom = appOverrides[shortcut.rawValue] else {
            return shortcut.defaultBinding
        }
        return custom
    }

    func isCustomized(_ shortcut: AppShortcut) -> Bool {
        appOverrides[shortcut.rawValue] != nil && appOverrides[shortcut.rawValue] != shortcut.defaultBinding
    }

    func conflict(for shortcut: AppShortcut, binding: ShortcutBinding) -> AppShortcut? {
        for other in AppShortcut.allCases where other != shortcut {
            if self.binding(for: other) == binding {
                return other
            }
        }
        return nil
    }

    @discardableResult
    func setBinding(_ binding: ShortcutBinding, for shortcut: AppShortcut) -> AppShortcut? {
        guard shortcut.isCustomizable else { return nil }
        if let existing = conflict(for: shortcut, binding: binding) {
            return existing
        }
        if binding == shortcut.defaultBinding {
            appOverrides.removeValue(forKey: shortcut.rawValue)
        } else {
            appOverrides[shortcut.rawValue] = binding
        }
        Self.saveMap(appOverrides, forKey: Self.appBindingsKey)
        return nil
    }

    func reset(_ shortcut: AppShortcut) {
        appOverrides.removeValue(forKey: shortcut.rawValue)
        Self.saveMap(appOverrides, forKey: Self.appBindingsKey)
    }

    func resetAllAppShortcuts() {
        appOverrides.removeAll()
        Self.saveMap(appOverrides, forKey: Self.appBindingsKey)
    }

    // MARK: - Global Shortcuts

    func globalBinding(for action: GlobalShortcutAction) -> ShortcutBinding? {
        if disabledGlobals.contains(action.rawValue) { return nil }
        return globalOverrides[action.rawValue] ?? action.defaultBinding
    }

    func isGlobalCustomized(_ action: GlobalShortcutAction) -> Bool {
        if disabledGlobals.contains(action.rawValue) { return true }
        if let custom = globalOverrides[action.rawValue] {
            return custom != action.defaultBinding
        }
        return false
    }

    func globalConflict(for action: GlobalShortcutAction, binding: ShortcutBinding) -> GlobalShortcutAction? {
        for other in GlobalShortcutAction.allCases where other != action {
            if globalBinding(for: other) == binding {
                return other
            }
        }
        return nil
    }

    @discardableResult
    func setGlobalBinding(_ binding: ShortcutBinding, for action: GlobalShortcutAction) -> GlobalShortcutAction? {
        if let existing = globalConflict(for: action, binding: binding) {
            return existing
        }
        disabledGlobals.remove(action.rawValue)
        if binding == action.defaultBinding {
            globalOverrides.removeValue(forKey: action.rawValue)
        } else {
            globalOverrides[action.rawValue] = binding
        }
        persistGlobals()
        reregisterGlobalHotKeys()
        return nil
    }

    func clearGlobalBinding(for action: GlobalShortcutAction) {
        disabledGlobals.insert(action.rawValue)
        globalOverrides.removeValue(forKey: action.rawValue)
        persistGlobals()
        reregisterGlobalHotKeys()
    }

    func resetGlobal(_ action: GlobalShortcutAction) {
        disabledGlobals.remove(action.rawValue)
        globalOverrides.removeValue(forKey: action.rawValue)
        persistGlobals()
        reregisterGlobalHotKeys()
    }

    func resetAllGlobalShortcuts() {
        disabledGlobals.removeAll()
        globalOverrides.removeAll()
        persistGlobals()
        reregisterGlobalHotKeys()
    }

    // MARK: - Carbon Event Registration

    private func installCarbonHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed),
        )
        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID,
            )
            guard status == noErr, hotKeyID.signature == AppShortcutStore.hotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }
            let rawId = hotKeyID.id
            MainActor.assumeIsolated {
                AppShortcutStore.shared.performGlobalAction(hotKeyId: rawId)
            }
            return noErr
        }
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &handler,
        )
        if status == noErr {
            eventHandlerRef = handler
        }
    }

    private func unregisterAllHotKeys() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    private func reregisterGlobalHotKeys() {
        unregisterAllHotKeys()
        setFloatingLyricsHotKeyActive(FloatingLyricsController.shared.isVisible)
        guard isStarted, isGlobalEnabled, !isRecording, !GlidifyApp.hostsUnitTests else { return }
        installCarbonHandlerIfNeeded()

        for action in GlobalShortcutAction.allCases {
            guard let binding = globalBinding(for: action) else { continue }
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: action.hotKeyId)
            let status = RegisterEventHotKey(
                UInt32(binding.keyCode),
                binding.carbonModifiers,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref,
            )
            if status == noErr, let ref {
                hotKeyRefs[action.hotKeyId] = ref
            }
        }
    }

    /// Registers the Floating Lyrics click-through toggle hotkey system-wide only while the
    /// floating pill is open so `⇧⌥⌘L` works from any app (even when locked & unfocused).
    func setFloatingLyricsHotKeyActive(_ active: Bool) {
        if let ref = dynamicClickThroughHotKey {
            UnregisterEventHotKey(ref)
            dynamicClickThroughHotKey = nil
        }
        guard active, !isRecording, !GlidifyApp.hostsUnitTests else { return }
        installCarbonHandlerIfNeeded()
        let binding = self.binding(for: .floatingLyricsClickThrough)
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.dynamicClickThroughHotKeyId)
        if RegisterEventHotKey(
            UInt32(binding.keyCode),
            binding.carbonModifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &ref,
        ) == noErr, let ref {
            dynamicClickThroughHotKey = ref
        }
    }

    private func performGlobalAction(hotKeyId: UInt32) {
        if hotKeyId == Self.dynamicClickThroughHotKeyId {
            FloatingLyricsController.shared.toggleClickThrough()
            return
        }
        guard let action = GlobalShortcutAction.allCases.first(where: { $0.hotKeyId == hotKeyId }) else { return }
        let playback = PlaybackViewModel.shared
        switch action {
        case .playPause:
            if playback.isPlaying {
                playback.pause()
            } else {
                playback.resume()
            }
        case .nextTrack:
            playback.next()
        case .previousTrack:
            playback.previous()
        case .likeTrack:
            Task { await playback.toggleCurrentTrackFavorite() }
        case .showWindow:
            Self.toggleMainWindowVisibility()
        case .switchOutputDevice:
            Task { await playback.cycleOutputDevice() }
        case .cycleAudioOutput:
            Task { _ = await SmartAudioDeviceManager.shared.cycleLocalAudioOutput() }
        }
    }

    private static func toggleMainWindowVisibility() {
        let mainWindow = NSApp.windows.first { $0.canBecomeMain && !$0.className.contains("Popover") }
        if NSApp.isActive, let win = mainWindow, win.isVisible, !win.isMiniaturized {
            NSApp.hide(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            if let win = mainWindow {
                if win.isMiniaturized { win.deminiaturize(nil) }
                win.makeKeyAndOrderFront(nil)
            }
        }
    }

    // MARK: - Persistence

    private func persistGlobals() {
        Self.saveMap(globalOverrides, forKey: Self.globalBindingsKey)
        UserDefaults.standard.set(Array(disabledGlobals), forKey: Self.globalDisabledKey)
    }

    private static func loadMap(forKey key: String) -> [String: ShortcutBinding] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let map = try? JSONDecoder().decode([String: ShortcutBinding].self, from: data)
        else { return [:] }
        return map
    }

    private static func saveMap(_ map: [String: ShortcutBinding], forKey key: String) {
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

extension View {
    /// Binds one of the app's customizable shortcuts.
    @MainActor
    func keyboardShortcut(_ shortcut: AppShortcut) -> some View {
        keyboardShortcut(shortcut.shortcut)
    }
}
