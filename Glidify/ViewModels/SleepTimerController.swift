//
//  SleepTimerController.swift
//  Glidify
//
//  App-wide sleep timer supporting minute presets, end-of-track stop,
//  smooth volume fade-out, and automatic volume restore after pause.
//

import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class SleepTimerController {
    static let shared = SleepTimerController()
    static let minutePresets = [15, 30, 45, 60]

    enum FadeMode: String, CaseIterable, Identifiable {
        case none
        case last10Seconds
        case wholeTimer

        static let storageKey = "sleepTimerFadeMode"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: "None"
            case .last10Seconds: "Last 10 Seconds"
            case .wholeTimer: "Whole Timer"
            }
        }

        var caption: String {
            switch self {
            case .none: "stops immediately when the timer ends"
            case .last10Seconds: "track fades out at the last 10 seconds"
            case .wholeTimer: "volume fades out over the whole timer"
            }
        }
    }

    enum Mode: Equatable {
        case off
        case countdown(endDate: Date, totalDuration: TimeInterval, fadeMode: FadeMode)
        case endOfTrack(armedTrackId: String?)
    }

    private static let lastSecondsFadeDuration: TimeInterval = 10.0
    private static let endOfTrackFadeDuration: TimeInterval = 8.0

    private(set) var mode: Mode = .off
    private(set) var remainingSeconds: Int = 0

    // Shared draft selection synced across fullscreen overlay and bottom bar popover.
    var draftHours: Int = 0
    var draftMinutes: Int = 30
    var fadeMode: FadeMode = {
        let raw = UserDefaults.standard.string(forKey: FadeMode.storageKey)
        return raw.flatMap(FadeMode.init(rawValue:)) ?? .last10Seconds
    }() {
        didSet {
            UserDefaults.standard.set(fadeMode.rawValue, forKey: FadeMode.storageKey)
        }
    }

    private var tickTask: Task<Void, Never>?
    private var restoreVolumeTask: Task<Void, Never>?
    private var savedVolume: Double?
    private var pendingRestoreVolume: Double?
    private(set) var isFadingOut = false

    private init() {}

    var draftTotalMinutes: Int {
        draftHours * 60 + draftMinutes
    }

    var isActive: Bool {
        mode != .off
    }

    var isEndOfTrack: Bool {
        if case .endOfTrack = mode { return true }
        return false
    }

    var activeFadeMode: FadeMode {
        switch mode {
        case let .countdown(_, _, fm): fm
        case .off, .endOfTrack: fadeMode
        }
    }

    var activeMinutesPreset: Int? {
        guard case let .countdown(endDate, _, _) = mode else { return nil }
        let secs = endDate.timeIntervalSinceNow
        return Self.minutePresets.first { abs(secs - TimeInterval($0 * 60)) < 1 }
    }

    var formattedRemaining: String? {
        switch mode {
        case .off:
            return nil
        case .endOfTrack:
            return String(localized: "sleep_timer.end_of_track_short")
        case .countdown:
            let total = max(0, remainingSeconds)
            let hours = total / 3600
            let mins = (total % 3600) / 60
            let secs = total % 60
            if hours > 0 {
                return String(format: "%d:%02d:%02d", hours, mins, secs)
            }
            return String(format: "%d:%02d", mins, secs)
        }
    }

    var statusLabel: String {
        switch mode {
        case .off:
            return String(localized: "sleep_timer.title")
        case .endOfTrack:
            return String(localized: "sleep_timer.status_end_of_track")
        case .countdown:
            return String(localized: "sleep_timer.status_remaining \(formattedRemaining ?? "0:00")")
        }
    }

    func start(minutes: Int, fadeMode overrideFade: FadeMode? = nil) {
        let clamped = max(1, minutes)
        let selectedFade = overrideFade ?? fadeMode
        fadeMode = selectedFade
        cancelFadeAndRestoreIfNeeded()
        restoreVolumeTask?.cancel()
        pendingRestoreVolume = nil
        let duration = TimeInterval(clamped * 60)
        let endDate = Date().addingTimeInterval(duration)
        mode = .countdown(endDate: endDate, totalDuration: duration, fadeMode: selectedFade)
        remainingSeconds = clamped * 60
        startTickLoop()
    }

    func startFromDraft() {
        let total = draftTotalMinutes
        guard total > 0 else { return }
        start(minutes: total, fadeMode: fadeMode)
    }

    func startEndOfTrack() {
        cancelFadeAndRestoreIfNeeded()
        restoreVolumeTask?.cancel()
        pendingRestoreVolume = nil
        mode = .endOfTrack(armedTrackId: PlaybackViewModel.shared.currentTrackId)
        remainingSeconds = 0
        startTickLoop()
    }

    func addMinutes(_ extra: Int) {
        let delta = TimeInterval(max(1, extra) * 60)
        switch mode {
        case let .countdown(endDate, totalDuration, fm):
            cancelFadeAndRestoreIfNeeded()
            let nextEnd = max(Date(), endDate).addingTimeInterval(delta)
            mode = .countdown(endDate: nextEnd, totalDuration: totalDuration + delta, fadeMode: fm)
            remainingSeconds = max(0, Int(ceil(nextEnd.timeIntervalSinceNow)))
            startTickLoop()
        case .off, .endOfTrack:
            start(minutes: extra)
        }
    }

    func cancel() {
        tickTask?.cancel()
        tickTask = nil
        cancelFadeAndRestoreIfNeeded()
        mode = .off
        remainingSeconds = 0
    }

    func clearPendingVolumeRestore() {
        pendingRestoreVolume = nil
    }

    func restoreVolumeBeforePlaybackIfNeeded() {
        restoreVolumeTask?.cancel()
        restoreVolumeTask = nil
        guard let restore = pendingRestoreVolume else { return }
        pendingRestoreVolume = nil
        let vm = PlaybackViewModel.shared
        if !vm.sliderRefused {
            vm.setVolumeFromSlider(restore, force: true, remoteSync: true)
        }
    }

    // MARK: - AppKit Menu Builder

    func buildAppKitMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "sleep_timer.title"))
        menu.autoenablesItems = false

        if isActive {
            let status = NSMenuItem(title: statusLabel, action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            menu.addItem(.separator())
        }

        for minutes in Self.minutePresets {
            let item = SleepTimerClosureMenuItem(title: String(localized: "sleep_timer.minutes \(minutes)")) { [weak self] in
                self?.start(minutes: minutes)
            }
            item.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
            menu.addItem(item)
        }

        let endItem = SleepTimerClosureMenuItem(title: String(localized: "sleep_timer.end_of_track")) { [weak self] in
            self?.startEndOfTrack()
        }
        endItem.image = NSImage(systemSymbolName: "stop.circle", accessibilityDescription: nil)
        endItem.state = isEndOfTrack ? .on : .off
        menu.addItem(endItem)

        if isActive {
            menu.addItem(.separator())
            if case .countdown = mode {
                let plusFive = SleepTimerClosureMenuItem(title: String(localized: "sleep_timer.add_five")) { [weak self] in
                    self?.addMinutes(5)
                }
                plusFive.image = NSImage(systemSymbolName: "plus.circle", accessibilityDescription: nil)
                menu.addItem(plusFive)
            }
            let cancelItem = SleepTimerClosureMenuItem(title: String(localized: "sleep_timer.cancel")) { [weak self] in
                self?.cancel()
            }
            cancelItem.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: nil)
            menu.addItem(cancelItem)
        }

        return menu
    }

    // MARK: - Tick & Fade-Out Engine

    private func startTickLoop() {
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.mode != .off {
                self.tick()
                // Run faster (60ms) only while actively fading out so the ramp is buttery smooth.
                let intervalMs = self.isFadingOut ? 60 : 200
                try? await Task.sleep(for: .milliseconds(intervalMs))
            }
        }
    }

    private func tick() {
        let vm = PlaybackViewModel.shared
        switch mode {
        case .off:
            return

        case let .countdown(endDate, totalDuration, fadeMode):
            let remaining = endDate.timeIntervalSinceNow
            let nextWhole = max(0, Int(ceil(remaining)))
            if remainingSeconds != nextWhole {
                remainingSeconds = nextWhole
            }
            if remaining <= 0 {
                firePauseAndReset()
            } else {
                switch fadeMode {
                case .none:
                    break
                case .last10Seconds:
                    if remaining <= Self.lastSecondsFadeDuration {
                        applyFade(remaining: remaining, fadeDuration: Self.lastSecondsFadeDuration, exponent: 1.6, vm: vm)
                    }
                case .wholeTimer:
                    applyFade(remaining: remaining, fadeDuration: max(1.0, totalDuration), exponent: 1.3, vm: vm)
                }
            }

        case let .endOfTrack(armedTrackId):
            let currentId = vm.currentTrackId
            if armedTrackId == nil, let currentId {
                mode = .endOfTrack(armedTrackId: currentId)
                return
            }
            if let armedTrackId, currentId != armedTrackId {
                firePauseAndReset()
                return
            }
            if vm.isPlaying, let durationMs = vm.displayedDurationMs, durationMs > 0 {
                let posMs = Double(vm.interpolatedPositionMs)
                let remSec = max(0, (Double(durationMs) - posMs) / 1000.0)
                if remSec <= Self.endOfTrackFadeDuration {
                    applyFade(remaining: remSec, fadeDuration: Self.endOfTrackFadeDuration, exponent: 1.6, vm: vm)
                }
            }
        }
    }

    private func applyFade(remaining: TimeInterval, fadeDuration: TimeInterval, exponent: Double, vm: PlaybackViewModel) {
        guard vm.isPlaying, !vm.sliderRefused else { return }
        if savedVolume == nil {
            let current = vm.sliderVolume
            guard current > 0.01 else { return }
            savedVolume = current
        }
        guard let base = savedVolume else { return }
        isFadingOut = true
        let ratio = min(1.0, max(0.0, remaining / fadeDuration))
        let factor = pow(ratio, exponent)
        // Drive local Soloist smoothly at 60ms without firing stale cloud PUTs that could clobber restore;
        // remote Connect devices still receive debounced updates via volumeSubject.
        vm.setVolumeFromSlider(base * factor, force: false, remoteSync: false, isSleepFade: true)
    }

    private func cancelFadeAndRestoreIfNeeded() {
        guard isFadingOut, let restore = savedVolume else {
            savedVolume = nil
            isFadingOut = false
            return
        }
        savedVolume = nil
        isFadingOut = false
        pendingRestoreVolume = nil
        let vm = PlaybackViewModel.shared
        if !vm.sliderRefused {
            vm.setVolumeFromSlider(restore, force: true, remoteSync: true)
        }
    }

    private func firePauseAndReset() {
        tickTask?.cancel()
        tickTask = nil
        let restore = savedVolume
        savedVolume = nil
        isFadingOut = false
        mode = .off
        remainingSeconds = 0

        let vm = PlaybackViewModel.shared
        if vm.isPlaying {
            vm.pause()
        }

        if let restore, !vm.sliderRefused {
            pendingRestoreVolume = restore
            restoreVolumeTask?.cancel()
            restoreVolumeTask = Task { @MainActor [weak self] in
                // Wait until playback settles to paused (up to 1.5s), then force-restore volume
                // over both Soloist loopback WS and Spotify cloud so the next track plays loud.
                for _ in 0 ..< 12 {
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                    if !PlaybackViewModel.shared.isPlaying { break }
                }
                guard !Task.isCancelled else { return }
                let target = self?.pendingRestoreVolume ?? restore
                self?.pendingRestoreVolume = nil
                if !PlaybackViewModel.shared.sliderRefused {
                    PlaybackViewModel.shared.setVolumeFromSlider(target, force: true, remoteSync: true)
                }
                // Re-send once more after cloud echo window in case an older fade PUT landed late.
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled, !PlaybackViewModel.shared.sliderRefused else { return }
                let live = PlaybackViewModel.shared.sliderVolume
                if live < target * 0.5 && !PlaybackViewModel.shared.isPlaying {
                    PlaybackViewModel.shared.setVolumeFromSlider(target, force: true, remoteSync: true)
                }
            }
        }
    }
}

private final class SleepTimerClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(trigger), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func trigger() {
        handler()
    }
}
