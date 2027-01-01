//
//  PlaybackViewModel.swift
//  Spotifly
//
//  Created by Ralph von der Heyden on 30.12.25.
//

import Combine
import MediaPlayer
import QuartzCore
import SwiftUI

// MARK: - Playback View Model

@MainActor
@Observable
final class PlaybackViewModel {
    /// Shared singleton instance - ensures only one timer runs
    static let shared = PlaybackViewModel()

    /// What the player last published.
    private let player = PlayerModel.shared

    /// The session's store, for reading the current track's metadata; see `attach`.
    private weak var store: AppStore?

    /// What ⌘L's favorite toggle goes through. Weak like the store, so a logout does not keep
    /// the old account's service and store alive in this process-wide model.
    private weak var trackService: TrackService?

    /// Set when a play request arrived with nowhere to serve it: Soloist, which plays for this
    /// Mac, is not set up, and no other device is active. The view presents the alert that
    /// opens Settings on this.
    var needsSoloist = false

    var isLoading = false
    private var pendingStartupPlaybackTask: Task<Void, Never>?
    private var playRequestGeneration: UInt64 = 0

    /// What the bar shows of the player's playback: its last report that had any, stopped if
    /// a later one had none. A nil report keeps the track, for a failed load or another device
    /// taking over, and with it the options it played with, which reading `player.playback`
    /// lost.
    ///
    /// A copy, deliberately, written in the same call as the position anchor
    /// (`handlePlaybackStateUpdate`) and cleared with it (`clearPlaybackState`): read from
    /// `player.playback` instead, it would change at the player model's `apply`, one
    /// `Observations` delivery before the anchor, and a frame drawn in between runs a paused
    /// anchor on or stops a playing one. It holds no position, so a report that only moves the
    /// position is an equal write, which the lists that mark the playing row do not hear; a
    /// pause, a change of shuffle or a length arriving still reach them, once each.
    private var shown: ShownPlayback?
    private var optimisticShuffle: Bool?
    private var optimisticShuffleGen: UInt64 = 0
    private var optimisticRepeatMode: RepeatMode?
    private var optimisticRepeatGen: UInt64 = 0

    private struct ShownPlayback: Equatable {
        var trackUri: String
        /// `trackUri`'s id, parsed once with the report rather than on each read.
        var trackId: String?
        /// Whether the active device plays, as the cluster reports it; Soloist is one like any
        /// other.
        var isPlaying: Bool
        /// Zero until the cluster reports this track's length, and never the previous track's:
        /// a report that names none keeps the one this track had, or none on a new track.
        /// `clampedToTrack` and `positionAnchor(forPosition:takenAt:)` rely on it.
        var durationMs: UInt32
        var shuffle: Bool
        var repeatMode: RepeatMode
        /// See `PlaybackState.canSkipNext`.
        var canSkipNext: Bool
        /// See `PlaybackState.canShuffle`.
        var canShuffle: Bool
        /// See `PlaybackState.canRepeat`.
        var canRepeat: Bool
    }

    /// Active playback source: remote/Soloist Spotify stream or offline local audio file.
    enum ActivePlaybackSource: Equatable {
        case spotify
        case local
    }

    private(set) var activeSource: ActivePlaybackSource = .spotify
    private(set) var localQueue: [LocalTrack] = []
    private(set) var localQueueIndex: Int = 0
    private(set) var localShuffle = false
    private(set) var localRepeatMode: RepeatMode = .off

    var isPlayingLocal: Bool {
        activeSource == .local
    }

    var currentLocalTrack: LocalTrack? {
        activeSource == .local ? LocalAudioEngine.shared.currentTrack : nil
    }

    struct ScreenshotTrackOverride {
        let track: Track
        let positionMs: UInt32
        let isPlaying: Bool
    }

    var screenshotOverride: ScreenshotTrackOverride? {
        didSet {
            positionRevision &+= 1
        }
    }

    var isPlaying: Bool {
        if let ov = screenshotOverride { return ov.isPlaying }
        return activeSource == .local ? LocalAudioEngine.shared.isPlaying : (shown?.isPlaying ?? false)
    }

    var currentTrackUri: String? {
        if let ov = screenshotOverride { return ov.track.uri }
        if activeSource == .local {
            return LocalAudioEngine.shared.currentTrack?.uri
        }
        return shown?.trackUri ?? SoloistEngine.shared.restoredTrack?.track.uri
    }

    /// The error the now-playing bar shows in place of the track's title. Views set it too,
    /// for favorite and playlist failures. It clears itself after five seconds, here rather
    /// than in the bar, because the bar is not always mounted: with the window closed, media
    /// keys and ⌘L still reach this model, and an error from then must not greet its reopening.
    var errorMessage: String? {
        didSet {
            guard let errorMessage, errorMessage != oldValue else { return }
            errorMessageExpired = false
            // A caption changing in place is not announced by itself.
            AccessibilityNotification.Announcement(errorMessage).post()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.errorMessage == errorMessage else { return }
                if isErrorMessageHeld {
                    errorMessageExpired = true
                } else {
                    self.errorMessage = nil
                }
            }
        }
    }

    /// Set by the bar while the pointer is on the error. The bar cuts off what does not fit,
    /// and the error is read in full by pointing at it, so it stays past its five seconds
    /// until the pointer leaves.
    var isErrorMessageHeld = false {
        didSet {
            if !isErrorMessageHeld, errorMessageExpired {
                errorMessage = nil
            }
        }
    }

    /// Whether the error's five seconds ran out while it was held.
    private var errorMessageExpired = false

    /// Length of the current track, as the cluster reports it; see `ShownPlayback.durationMs`.
    /// The position that goes with it is derived from the anchor rather than stored alongside;
    /// see `interpolatedPositionMs`.
    private var trackDurationMs: UInt32 {
        shown?.durationMs ?? 0
    }

    /// What the bar's slider shows: the active device's volume, or Soloist's while it stands
    /// ready for this Mac (even before playback starts). A user drag stays locked smoothly until
    /// released plus a brief settle window so stale cluster echoes never snap the thumb back.
    var sliderVolume: Double {
        if activeSource == .local {
            return LocalAudioEngine.shared.volume
        }
        let targetId = effectiveVolumeDeviceId
        if let dragged = draggedVolume,
           dragged.deviceId == targetId,
           isUserDraggingVolume || Date() < draggedVolumeLockUntil
        {
            return dragged.volume
        }
        if let device = effectiveVolumeDevice {
            if let dragged = draggedVolume,
               dragged.deviceId == device.id,
               dragged.reportedPercent == device.volumePercent
            {
                return dragged.volume
            }
            return device.volumePercent.map { Double($0) / 100 } ?? 0
        }
        if SoloistEngine.isSetUp, let cached = SoloistEngine.shared.currentVolumePercent {
            return Double(cached) / 100
        }
        return 0
    }

    /// Whether the slider moves nothing: no device is active and Soloist is unavailable/disabled.
    var sliderRefused: Bool {
        if activeSource == .local {
            return false
        }
        if let device = effectiveVolumeDevice {
            return device.disableVolume
        }
        return !(SoloistEngine.isSetUp && (SoloistEngine.shared.readyDeviceId != nil || SoloistEngine.shared.currentVolumePercent != nil))
    }

    private var effectiveVolumeDevice: Device? {
        if let active = player.activeDevice {
            return active
        }
        if let soloistId = SoloistEngine.shared.readyDeviceId ?? player.thisMacDeviceId {
            return player.devices.first { $0.id == soloistId }
        }
        return nil
    }

    private var effectiveVolumeDeviceId: String {
        effectiveVolumeDevice?.id
            ?? player.activeDeviceId
            ?? SoloistEngine.shared.readyDeviceId
            ?? (SoloistEngine.isSetUp ? "soloist-pending" : "")
    }

    func setVolumeDragging(_ dragging: Bool) {
        isUserDraggingVolume = dragging
        if dragging {
            draggedVolumeLockUntil = Date().addingTimeInterval(2.5)
        } else {
            draggedVolumeLockUntil = Date().addingTimeInterval(1.6)
        }
    }

    /// Moves the active device's volume, which is what the slider shows.
    /// Sudden jumps (slider clicks, shortcuts, mute toggles) ramp smoothly on both local Mac engines
    /// (Local / Soloist) and remote Connect devices (rate-limited serialized steps).
    /// Pass `force: true` when restoring after a sleep-timer fade so Soloist always receives the command.
    /// Pass `remoteSync: false` during smooth high-frequency local fade ticks to avoid flooding cloud PUTs.
    /// Pass `glideThumb: true` for non-slider button jumps (e.g. mute toggle) so sliders animate alongside the ramp.
    func setVolumeFromSlider(
        _ newVolume: Double,
        force: Bool = false,
        remoteSync: Bool = true,
        isSleepFade: Bool = false,
        glideThumb: Bool = false,
        glideFrom: Double? = nil,
    ) {
        if !isSleepFade && !force {
            SleepTimerController.shared.clearPendingVolumeRestore()
        }
        let clamped = min(1, max(0, newVolume))
        if activeSource == .local {
            cancelVolumeRamp()
            let targetRef = LocalAudioEngine.shared.volume
            let applied = LocalAudioEngine.shared.appliedVolume
            let delta = abs(clamped - applied)
            let rampDuration = (!isSleepFade && isPlaying && delta >= Self.volumeRampThreshold)
                ? Self.volumeRampDuration(for: delta, isRemote: false)
                : 0
            if glideThumb {
                let visualStart = glideFrom ?? volumeGlideEvent?.fraction(at: CACurrentMediaTime()) ?? targetRef
                if abs(clamped - visualStart) > 0.002 {
                    emitVolumeGlide(from: visualStart, to: clamped, duration: max(0.32, rampDuration))
                }
            }
            LocalAudioEngine.shared.setVolume(clamped, rampDuration: rampDuration)
            return
        }
        guard !sliderRefused else { return }
        let targetId = effectiveVolumeDeviceId
        guard !targetId.isEmpty else { return }

        let isLocalSoloist = (targetId == SoloistEngine.shared.readyDeviceId || targetId == "soloist-pending")
        let remoteId = effectiveVolumeDevice?.id ?? player.activeDeviceId

        if isSleepFade {
            cancelVolumeRamp()
        }

        // Ignore duplicate commit calls (e.g. slider mouse-up right after a click) while a ramp to the same target runs.
        if !isSleepFade, !force,
           let active = activeVolumeRamp,
           active.deviceId == targetId,
           abs(clamped - active.target) < 0.005
        {
            if glideThumb {
                let visualStart = glideFrom ?? volumeGlideEvent?.fraction(at: CACurrentMediaTime()) ?? sliderVolume
                if abs(clamped - visualStart) > 0.002 {
                    let isRemote = !isLocalSoloist
                    let est = isRemote ? Self.remoteRampEstimatedDuration(for: abs(clamped - visualStart)) : Self.volumeRampDuration(for: abs(clamped - visualStart), isRemote: false)
                    emitVolumeGlide(from: visualStart, to: clamped, duration: max(0.32, est))
                }
            }
            draggedVolumeLockUntil = max(draggedVolumeLockUntil, Date().addingTimeInterval(isUserDraggingVolume ? 2.5 : 1.6))
            return
        }

        let sameDeviceRamp = activeVolumeRamp.flatMap { $0.deviceId == targetId ? $0 : nil }
        let rampStart = sameDeviceRamp?.currentApplied ?? sliderVolume
        let delta = abs(clamped - rampStart)
        let shouldRamp = !isSleepFade
            && isPlaying
            && (sameDeviceRamp != nil || delta >= Self.volumeRampThreshold)
            && delta >= 0.01

        let isRemote = !isLocalSoloist
        let estimatedRampDuration = shouldRamp
            ? (isRemote ? Self.remoteRampEstimatedDuration(for: delta) : Self.volumeRampDuration(for: delta, isRemote: false))
            : 0

        if glideThumb {
            let visualStart = glideFrom ?? volumeGlideEvent?.fraction(at: CACurrentMediaTime()) ?? sliderVolume
            if abs(clamped - visualStart) > 0.002 {
                emitVolumeGlide(from: visualStart, to: clamped, duration: max(0.32, estimatedRampDuration))
            }
        }

        draggedVolume = DraggedVolume(
            deviceId: targetId,
            volume: clamped,
            reportedPercent: effectiveVolumeDevice?.volumePercent,
        )
        let baseLock: TimeInterval = isUserDraggingVolume ? 2.5 : 1.6
        draggedVolumeLockUntil = Date().addingTimeInterval(baseLock + estimatedRampDuration)

        if isLocalSoloist, !isSleepFade {
            SmartAudioDeviceManager.shared.recordVolumeIfApplicable(clamped, immediate: !isUserDraggingVolume)
        }

        if shouldRamp {
            // If the user nudges the slider slightly while a ramp to this same device is already running,
            // retarget in place so the running task keeps advancing smoothly instead of resetting elapsed time.
            if let active = sameDeviceRamp, volumeRampTask != nil, abs(clamped - active.target) < 0.15 {
                activeVolumeRamp?.target = clamped
                return
            }
            if isLocalSoloist {
                startSoloistVolumeRamp(
                    deviceId: targetId,
                    remoteId: remoteSync ? remoteId : nil,
                    from: rampStart,
                    to: clamped,
                    duration: estimatedRampDuration,
                    force: force,
                )
            } else if let remoteId, !remoteId.isEmpty {
                startRemoteVolumeRamp(
                    deviceId: remoteId,
                    from: rampStart,
                    to: clamped,
                )
            }
            return
        }

        cancelVolumeRamp()
        let percent = Int((clamped * 100).rounded())
        if isLocalSoloist {
            SoloistEngine.shared.setVolume(percent, force: force)
        }
        if let remoteId, !remoteId.isEmpty {
            if !remoteSync && isLocalSoloist {
                return
            }
            if isUserDraggingVolume || !remoteSync {
                volumeSubject.send((remoteId, clamped))
            } else {
                sendRemoteVolumeImmediately(deviceId: remoteId, volume: clamped)
            }
        }
    }

    /// Moves what the slider shows by `delta`, held to 0–1, as ⌘↑ and ⌘↓ do. A step at either
    /// end sends nothing.
    func stepVolume(by delta: Double) {
        let currentTarget = sliderVolume
        let stepped = min(1, max(0, currentTarget + delta))
        guard stepped != currentTarget else { return }
        let visualStart = volumeGlideEvent?.fraction(at: CACurrentMediaTime()) ?? currentTarget
        let targetId = effectiveVolumeDeviceId
        let isRemote = activeSource == .spotify
            && targetId != SoloistEngine.shared.readyDeviceId
            && targetId != "soloist-pending"
        let duration = Self.volumeRampDuration(for: abs(stepped - visualStart), isRemote: isRemote)
        emitVolumeGlide(from: visualStart, to: stepped, duration: duration)
        setVolumeFromSlider(stepped)
    }

    private struct ActiveVolumeRamp {
        let deviceId: String
        var target: Double
        var currentApplied: Double
    }

    private static let volumeRampThreshold: Double = 0.06
    private static let soloistRampStepMs: UInt64 = 22
    private static let remoteRampMinSpacing: TimeInterval = 0.085
    private static let remoteRampBudget: TimeInterval = 0.65

    private static func volumeRampDuration(for delta: Double, isRemote: Bool) -> TimeInterval {
        if isRemote {
            return remoteRampEstimatedDuration(for: delta)
        }
        return min(0.42, max(0.16, 0.14 + delta * 0.32))
    }

    private static func remoteRampEstimatedDuration(for delta: Double) -> TimeInterval {
        Double(remoteRampStepCount(for: delta)) * remoteRampMinSpacing
    }

    private static func remoteRampStepCount(for delta: Double) -> Int {
        if delta < 0.15 { return 2 }
        if delta < 0.35 { return 3 }
        if delta < 0.65 { return 4 }
        return 5
    }

    private static func remoteRampPercents(from start: Double, to target: Double) -> [Int] {
        let steps = remoteRampStepCount(for: abs(target - start))
        let targetPercent = Int((target * 100).rounded())
        var result: [Int] = []
        result.reserveCapacity(steps)
        for i in 1 ... steps {
            let t = Double(i) / Double(steps)
            let eased = t * t * (3.0 - 2.0 * t)
            let pct = i == steps ? targetPercent : Int((start + (target - start) * eased) * 100.0 + 0.5)
            let clampedPct = min(100, max(0, pct))
            if result.last != clampedPct {
                result.append(clampedPct)
            }
        }
        return result
    }

    private var activeVolumeRamp: ActiveVolumeRamp?
    private var volumeRampTask: Task<Void, Never>?

    private func cancelVolumeRamp() {
        volumeRampTask?.cancel()
        volumeRampTask = nil
        activeVolumeRamp = nil
    }

    private func startSoloistVolumeRamp(
        deviceId: String,
        remoteId: String?,
        from start: Double,
        to target: Double,
        duration: TimeInterval,
        force: Bool,
    ) {
        cancelVolumeRamp()
        volumeSyncTask?.cancel()
        activeVolumeRamp = ActiveVolumeRamp(deviceId: deviceId, target: target, currentApplied: start)
        let startedAt = CACurrentMediaTime()

        volumeRampTask = Task { @MainActor [weak self] in
            defer {
                if let self, !Task.isCancelled {
                    self.volumeRampTask = nil
                    self.activeVolumeRamp = nil
                }
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Self.soloistRampStepMs))
                guard !Task.isCancelled, let self else { return }
                let liveTarget = self.activeVolumeRamp?.target ?? target
                let elapsed = CACurrentMediaTime() - startedAt
                let t = min(1.0, max(0.0, elapsed / duration))
                let eased = t * t * (3.0 - 2.0 * t)
                let current = start + (liveTarget - start) * eased
                if t >= 1.0 {
                    break
                }
                self.activeVolumeRamp?.currentApplied = current
                SoloistEngine.shared.sendVolumeStep(Int((current * 100).rounded()))
            }
            guard !Task.isCancelled, let self else { return }
            let finalTarget = self.activeVolumeRamp?.target ?? target
            let finalPercent = Int((finalTarget * 100).rounded())
            self.activeVolumeRamp?.currentApplied = finalTarget
            SoloistEngine.shared.setVolume(finalPercent, force: force)
            // Send a single cloud PUT after Soloist reaches the target so a cloud echo never snaps mid-ramp.
            if let remoteId, !remoteId.isEmpty {
                self.sendRemoteVolumeImmediately(deviceId: remoteId, volume: finalTarget)
            }
        }
    }

    private func startRemoteVolumeRamp(deviceId: String, from start: Double, to target: Double) {
        cancelVolumeRamp()
        volumeSyncTask?.cancel()
        guard isInitialized, !deviceId.isEmpty, let fromSource = commandSource else { return }
        let steps = Self.remoteRampPercents(from: start, to: target)
        guard !steps.isEmpty else { return }

        activeVolumeRamp = ActiveVolumeRamp(deviceId: deviceId, target: target, currentApplied: start)
        let startedAt = CACurrentMediaTime()

        volumeRampTask = Task { @MainActor [weak self] in
            defer {
                if let self, !Task.isCancelled {
                    self.volumeRampTask = nil
                    self.activeVolumeRamp = nil
                }
            }
            var lastStepStarted: TimeInterval = 0
            var lastSentPercent = Int((start * 100).rounded())
            for (index, percent) in steps.enumerated() {
                guard !Task.isCancelled, let self else { return }
                let isLast = (index == steps.count - 1)
                if !isLast, CACurrentMediaTime() - startedAt >= Self.remoteRampBudget {
                    break
                }
                if index > 0 {
                    let wait = Self.remoteRampMinSpacing - (CACurrentMediaTime() - lastStepStarted)
                    if wait > 0.004 {
                        try? await Task.sleep(for: .milliseconds(Int((wait * 1000).rounded())))
                    }
                    guard !Task.isCancelled else { return }
                }
                let liveFinal = Int(((self.activeVolumeRamp?.target ?? target) * 100).rounded())
                let stepPercent = isLast ? liveFinal : percent
                lastStepStarted = CACurrentMediaTime()
                lastSentPercent = stepPercent
                self.activeVolumeRamp?.currentApplied = Double(stepPercent) / 100.0
                try? await SpclientAPI().setVolume(percent: stepPercent, from: fromSource, to: deviceId)
                if isLast { return }
            }
            guard !Task.isCancelled, let self else { return }
            let finalPercent = min(100, max(0, Int(((self.activeVolumeRamp?.target ?? target) * 100).rounded())))
            guard finalPercent != lastSentPercent else { return }
            self.activeVolumeRamp?.currentApplied = Double(finalPercent) / 100.0
            try? await SpclientAPI().setVolume(percent: finalPercent, from: fromSource, to: deviceId)
        }
    }

    private var volumeGlideSeq: UInt64 = 0
    /// Emitted when volume is stepped via keyboard shortcuts or changes across Connect devices so sliders animate smoothly.
    private(set) var volumeGlideEvent: SeekRewindEvent?
    private var lastDeviceSwitchAt: CFTimeInterval = 0
    private var lastObservedDeviceId: String?
    private var lastObservedVolume: Double?

    private func emitVolumeGlide(from: Double, to: Double, duration: CFTimeInterval = 0.30) {
        let clampedFrom = max(0, min(1, from))
        let clampedTo = max(0, min(1, to))
        guard abs(clampedTo - clampedFrom) > 0.002 else { return }
        volumeGlideSeq &+= 1
        volumeGlideEvent = SeekRewindEvent(
            id: volumeGlideSeq,
            fromFraction: clampedFrom,
            toFraction: clampedTo,
            startedAt: CACurrentMediaTime(),
            duration: duration,
        )
    }

    /// A drag of the active device's volume, which the slider shows ahead of the device's report.
    private struct DraggedVolume {
        let deviceId: String
        let volume: Double
        /// What the device reported when the drag moved.
        let reportedPercent: Int?
    }

    private var draggedVolume: DraggedVolume?
    private var isUserDraggingVolume = false
    private var draggedVolumeLockUntil: Date = .distantPast

    var isShuffleEnabled: Bool {
        activeSource == .local ? localShuffle : (optimisticShuffle ?? shown?.shuffle ?? false)
    }

    var repeatMode: RepeatMode {
        activeSource == .local ? localRepeatMode : (optimisticRepeatMode ?? shown?.repeatMode ?? .off)
    }

    /// Whether the client has completed at least one usable initialization: the session that
    /// controls playback, wherever it plays. This stays true through transient disconnects,
    /// because `LibrespotClient` recovers from those itself.
    private(set) var isInitialized = false

    /// Whether the session is up, and with it the cluster that reports the playback shown.
    private var isConnectionReady = false

    /// Whether the displayed position runs on. It arrives over the session, from whichever
    /// device plays, and holds while the session is down or while an optimistically started track
    /// is still waiting for confirmation from the cluster.
    private var positionRuns: Bool {
        isPlaying && isConnectionReady && pendingOptimisticTrackUri == nil
    }

    private var pendingOptimisticTrackUri: String?
    private var pendingOptimisticSetAt: Double = 0
    private var pendingOptimisticGeneration: UInt64 = 0
    private var optimisticWatchdogTask: Task<Void, Never>?

    private func scheduleOptimisticWatchdog(generation: UInt64, delaySeconds: Double = 3.0) {
        optimisticWatchdogTask?.cancel()
        optimisticWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(max(150, Int((delaySeconds * 1000).rounded()))))
            guard let self, !Task.isCancelled else { return }
            self.withdrawOptimisticTrackSwitch(generation: generation)
        }
    }

    private func clearPendingOptimisticTrack() {
        optimisticWatchdogTask?.cancel()
        optimisticWatchdogTask = nil
        pendingOptimisticTrackUri = nil
    }

    /// Reflects a user-initiated track switch immediately across the dock bar, FullScreen gradient,
    /// active row, and menu bar while the Connect command is still in flight.
    private func applyOptimisticTrackSwitch(trackUri: String, generation: UInt64) {
        guard let trackId = SpotifyURI.trackId(from: trackUri), !trackId.isEmpty else { return }
        let prevDur = Double(displayedDurationMs ?? trackDurationMs)
        let prevFrac = prevDur > 0 ? Double(interpolatedPositionMs) / prevDur : 0
        let storedDurMs = (store?.tracks[trackId]?.durationMs).flatMap { $0 > 0 ? UInt32($0) : nil } ?? 0

        pendingOptimisticTrackUri = trackUri
        pendingOptimisticSetAt = Self.positionClockNow()
        pendingOptimisticGeneration = generation
        scheduleOptimisticWatchdog(generation: generation, delaySeconds: 3.0)
        clearPendingSeek()
        clearAwaitingTrackSwitch()
        shown = ShownPlayback(
            trackUri: trackUri,
            trackId: trackId,
            isPlaying: true,
            durationMs: storedDurMs,
            shuffle: shown?.shuffle ?? false,
            repeatMode: shown?.repeatMode ?? .off,
            canSkipNext: shown?.canSkipNext ?? true,
            canShuffle: shown?.canShuffle ?? true,
            canRepeat: shown?.canRepeat ?? true,
        )
        emitSeekRewind(fromFraction: prevFrac, toFraction: 0)
        anchorPosition(0, optimistic: true)
        updateNowPlayingInfo()
    }

    private func withdrawOptimisticTrackSwitch(generation: UInt64? = nil) {
        guard pendingOptimisticTrackUri != nil else { return }
        if let generation, pendingOptimisticGeneration != generation { return }
        clearPendingOptimisticTrack()
        handlePlaybackStateUpdate(player.playback)
    }

    private var lastAlbumArtURL: String?
    /// The active device's volume changes, debounced on their way to it
    private let volumeSubject = PassthroughSubject<(deviceId: String, volume: Double), Never>()
    /// Subscription for the debounced volume
    private var volumeSubscription: AnyCancellable?
    private var volumeSyncTask: Task<Void, Never>?
    /// Subject for debouncing seek requests
    private let seekSubject = PassthroughSubject<(positionMs: UInt32, seq: UInt64), Never>()
    private var latestSeekSeq: UInt64 = 0
    /// Subscription for debounced seek operations
    private var seekSubscription: AnyCancellable?
    /// The in-flight initialization or restart, so concurrent callers coalesce onto one
    private var initializationTask: Task<Void, Never>?

    /// Bumped when a logout invalidates whatever the player lifecycle is doing. Mirrors
    /// the client's own lifecycle generation: an initialization already inside
    /// `SpotifyPlayer.initialize` is not cancelled, so it has to be caught on the way out
    /// instead.
    private var lifecycleGeneration: UInt64 = 0

    /// True while a logout teardown is running. Suppresses the readiness adoption below: a
    /// snapshot published before the client's connection state catches up would mark the player
    /// initialized again, and the disconnected snapshots that follow deliberately do not
    /// clear that flag — so the next account would skip initialization entirely.
    private var isLoggingOut = false

    /// The logout teardown in flight, if any. Later callers await it rather than starting a
    /// second one — two would each reset `isLoggingOut` on their own way out, so the first
    /// to finish would reopen the door while the other was still tearing down.
    private var logoutTask: Task<Void, Never>?

    private init() {
        observePlayer()
        setupVolumeSubscription()
        setupSeekSubscription()
        setupRemoteCommandCenter()
        observeSystemSleep()

        // Set initial Now Playing info to claim media controls
        var initialInfo: [String: Any] = [:]
        initialInfo[MPMediaItemPropertyTitle] = Self.unresolvedTrackTitle
        initialInfo[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = initialInfo
    }

    /// Tears down and rebuilds the player even if it is already initialized.
    /// Used by the manual connection retry and by the wake fallback when the client has no
    /// session to reconnect.
    func forceReinitialize() async {
        await runInitialization(force: true)
    }

    /// Initializes the player unless it is already up.
    func initializeIfNeeded() async {
        await runInitialization(force: false)
    }

    /// Tears the streaming session down on logout, and forgets what it played: every way out
    /// of the account comes through here (`AuthViewModel.logout`), a revoked grant as well as
    /// Log Out.
    ///
    /// Deliberately does not wait for an initialization that may be in flight. Waiting would
    /// hang the logout behind a stalled network setup, and it is not needed: `shutdown()`
    /// raises the teardown flag before it touches Spirc, and an initialization finishing
    /// afterwards sees that flag and clears what it built instead of publishing it.
    ///
    /// Ordering against a *replacement* session is the caller's job — it awaits this before
    /// clearing the auth state, so no login can start a rebuild until this has returned.
    func shutdownForLogout() async {
        // Invalidate an initialization in flight without waiting for it and without
        // cancelling it. Waiting would hang the logout behind a stalled network setup. The run
        // is left in place so a replacement login still serializes behind it — it just no
        // longer owns the outcome, and tears down whatever it built once it notices the
        // generation moved.
        if let existing = logoutTask {
            await existing.value
            return
        }

        let task = Task { @MainActor in
            lifecycleGeneration &+= 1
            isInitialized = false
            isLoggingOut = true
            defer { isLoggingOut = false }

            await endSession()
        }
        logoutTask = task
        await task.value
        logoutTask = nil
    }

    /// Serializes every initialization and restart through one in-flight task.
    ///
    /// `@MainActor` stops two of these running *simultaneously*, but not from
    /// *overlapping*: every `await` is a suspension point where another caller can enter,
    /// and `SpotifyPlayer.initialize` tears the session down before rebuilding it. Two
    /// overlapping calls can therefore interleave one call's teardown with the other's
    /// rebuild, which is how this view model ends up holding state belonging to a session
    /// that has already been replaced.
    ///
    /// Late callers await the in-flight run instead of starting a competing one. That also
    /// coalesces concurrent explicit rebuild requests, for which one rebuild is the correct
    /// response.
    private func runInitialization(force: Bool) async {
        // Nothing may build a player while one is being torn down. The view is still mounted
        // during a logout, so a playback action or a startup task can land here — and it
        // would capture the already-bumped lifecycle generation, so the stale-run check
        // would wave it through while `LibrespotClient.initialize` clears its own shutdown
        // flag on the way in, re-announcing the account that just logged out.
        guard !isLoggingOut else { return }

        // Wait out whatever is in flight, then decide again. Coalescing onto it and
        // returning is right when it was a healthy initialization — but it may equally have
        // been a run for an account that has since logged out, and that one leaves the work
        // undone. `isInitialized` distinguishes the two.
        let generationBeforeWaiting = lifecycleGeneration
        var waitedForAnother = false
        while let existing = initializationTask {
            await existing.value
            if initializationTask == existing {
                initializationTask = nil
            }
            waitedForAnother = true
        }

        // A run we waited for that left a healthy player has already served this caller,
        // forced or not: what a forced rebuild asks for is a working session, and tearing
        // the fresh one down to build another would be pure destruction.
        if waitedForAnother, isInitialized {
            return
        }

        // A logout can land while this caller is suspended above. Its access token belongs
        // to the account that just left, so building with it would put that account straight
        // back on Spotify Connect — and the lifecycle check inside `performInitialization`
        // would not catch it, because by then the bumped generation is the current one.
        guard generationBeforeWaiting == lifecycleGeneration, force || !isInitialized else { return }

        let task = Task { @MainActor in
            await performInitialization()
        }
        initializationTask = task
        await task.value
        // Only clear the slot while it is still ours: a logout drops the handle, and a
        // replacement login may already have installed its own by the time this resumes.
        if initializationTask == task {
            initializationTask = nil
        }
    }

    private func performInitialization() async {
        // We are about to tear the session down, so nothing is initialized until the
        // rebuild proves otherwise. Matters when initialize() throws on a restart.
        isInitialized = false
        isLoading = true
        // Cleared before the rebuild, not after: the new session can report a track while it
        // is being built, such as another device's paused one, and the player model passes on
        // changes only, so a later reset would erase it for good.
        clearPlaybackState()
        let generation = lifecycleGeneration
        do {
            try await SpotifyPlayer.initialize()

            // The client publishes the connected session before it returns, so this reads
            // what it built. A session that dropped since leaves the flag false, so the next
            // caller retries, and the client's recovery is adopted if it gets there first
            // (`adoptConnectedSession`).
            isInitialized = LibrespotClient.shared.currentConnectionState?.sessionConnected == true
            if isInitialized {
                errorMessage = nil
            } else {
                debugLog("PlaybackViewModel", "Session dropped before initialization returned")
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        // Checked on both paths on purpose. `LibrespotClient.initialize` clears its own
        // shutdown flag on the way in, so an initialization that overlapped a logout can
        // bring a session up for an account that is gone. The client notices that itself
        // only when its generation moved before it finished — and then it throws, which is
        // why the failure path has to be checked too. A logout landing after its last check
        // leaves a live session behind, and only this view model knows one happened.
        if generation != lifecycleGeneration {
            debugLog("PlaybackViewModel", "Initialization outlived a logout — tearing it back down")
            await endSession()
            isInitialized = false
            errorMessage = nil
        }
        isLoading = false
    }

    /// Takes this Mac off Spotify Connect and forgets what the session played, which belongs
    /// to an account that is leaving.
    ///
    /// Forgets after the teardown, whose last report has no playback: a report still on its
    /// way would otherwise put the track back, and one without playback keeps it.
    private func endSession() async {
        await LibrespotClient.shared.shutdownAndCleanup()
        clearPlaybackState()
    }

    /// Forgets the track: publishes the stopped rate before clearing the URI, then removes
    /// the old track's metadata.
    private func clearPlaybackState() {
        shown?.isPlaying = false
        updateNowPlayingPosition()
        shown = nil
        clearAwaitingTrackSwitch()
        updateNowPlayingInfo()
        anchorPosition(0)
    }

    /// The device a play goes to, or nil after saying why there is none.
    ///
    /// Respects any active Connect device: if playback is already on another device (phone,
    /// speaker, etc.), plays stay there instead of being pulled onto Glidify. Only when no
    /// device is active does playback fall back to a ready Soloist for this Mac.
    ///
    /// The cluster is the only source of the active device, and it needs the dealer socket the
    /// session holds: with no session there are no devices, and a play has nowhere to go but a
    /// ready Soloist, which needs the session too, to send from (`commandSource`).
    func playbackDevice(
        activeDeviceId: String?,
        soloistIsSetUp: Bool = SoloistEngine.isSetUp,
        soloistReadyId: String? = SoloistEngine.shared.readyDeviceId,
    ) -> String? {
        if let activeDeviceId, !activeDeviceId.isEmpty {
            return activeDeviceId
        }
        if soloistIsSetUp, let soloistReadyId {
            return soloistReadyId
        }
        if soloistIsSetUp {
            errorMessage = String(localized: "soloist.not_ready")
        } else {
            needsSoloist = true
        }
        return nil
    }

    /// Plays a track or a context, wherever `playbackDevice` says. A row in a list passes its
    /// index and its track, which the device starts at.
    func play(uri: String, trackIndex: Int? = nil, startingAtUri: String? = nil) async {
        SleepTimerController.shared.restoreVolumeBeforePlaybackIfNeeded()
        AudioSettingsController.shared.restoreVolumeBeforePlaybackIfNeeded()
        // A track or a context alike: `ConnectCommand.Context` tells them apart.
        let directFallback = (trackIndex == nil && startingAtUri == nil) ? uri : startingAtUri
        let optimisticTrackUri: String? = if let startingAtUri {
            startingAtUri
        } else if uri.hasPrefix("spotify:track:") {
            uri
        } else {
            nil
        }
        await start(
            .play(uri: uri, trackIndex: trackIndex, trackUri: startingAtUri),
            directFallbackUri: directFallback,
            optimisticTrackUri: optimisticTrackUri,
        )
    }

    /// Plays a context shuffled, as the pages' Zufällig buttons do: shuffle on, then the context
    /// from a random one of `trackUris`. A device keeps shuffle across a new context, so the two
    /// commands end the same in either order.
    func playShuffled(uri: String, trackUris: [String]) async {
        guard let index = trackUris.indices.randomElement() else { return }
        await play(uri: uri, trackIndex: index, startingAtUri: trackUris[index])
        // After the play, so the context that plays now is the one asked: one that refuses
        // shuffle, as a radio does, refused it while it still played. Set, not toggled: the
        // state shown may still be the old context's.
        setShuffle(true)
    }

    /// Starts song radio: the track's radio playlist, played wherever `play` plays, as Spotify's
    /// web player does. Its first song is the track; the `spotify:station:track:` context
    /// played before started on Soloist with another one (2026-12-06).
    @discardableResult
    func playRadio(trackUri: String) async -> String? {
        guard let trackId = SpotifyURI.trackId(from: trackUri) else { return nil }
        // A track Spotify will not play starts no radio either.
        if let message = store?.tracks[trackId]?.unplayableMessage {
            errorMessage = message
            return nil
        }
        do {
            let radioUri = try await SpclientAPI().radioPlaylist(seedTrackUri: "spotify:track:\(trackId)")
            await play(uri: radioUri)
            return radioUri
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Ensures the dealer/Connect session is connected and healthy before sending playback commands.
    private func ensureSessionReadyForPlayback() async {
        if !isInitialized {
            await initializeIfNeeded()
        }
        if !isConnectionReady || commandSource == nil {
            switch LibrespotClient.shared.forceReconnectSync() {
            case .noSession:
                await forceReinitialize()
            case .started, .alreadyRecovering:
                let deadline = Date().addingTimeInterval(3.5)
                while (!isConnectionReady || commandSource == nil), Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(80))
                }
                if !isConnectionReady || commandSource == nil {
                    await forceReinitialize()
                }
            }
        }
    }

    /// Starts content on the device `playbackDevice` names, once the session is up. The
    /// cluster reports what it plays, and the bar and the queue follow it through the player
    /// model.
    private func start(
        _ command: ConnectCommand,
        directFallbackUri: String? = nil,
        optimisticTrackUri: String? = nil,
    ) async {
        if activeSource == .local {
            LocalAudioEngine.shared.stop()
            activeSource = .spotify
        }
        pendingStartupPlaybackTask?.cancel()
        pendingStartupPlaybackTask = nil
        playRequestGeneration &+= 1
        let gen = playRequestGeneration
        isLoading = true
        errorMessage = nil
        if let optimisticTrackUri {
            applyOptimisticTrackSwitch(trackUri: optimisticTrackUri, generation: gen)
        }
        defer {
            if playRequestGeneration == gen {
                isLoading = false
            }
        }

        await ensureSessionReadyForPlayback()
        guard playRequestGeneration == gen, !Task.isCancelled else { return }

        var resolvedDeviceId: String?
        if let direct = playbackDevice(activeDeviceId: player.activeDeviceId) {
            resolvedDeviceId = direct
        } else if SoloistEngine.isSetUp {
            errorMessage = nil
            resolvedDeviceId = await SoloistEngine.shared.waitUntilReady()
            guard playRequestGeneration == gen, !Task.isCancelled else { return }
            await ensureSessionReadyForPlayback()
            if let nowActive = player.activeDeviceId, !nowActive.isEmpty {
                resolvedDeviceId = nowActive
            }
        }

        guard playRequestGeneration == gen, !Task.isCancelled else { return }
        guard let deviceId = resolvedDeviceId else {
            withdrawOptimisticTrackSwitch(generation: gen)
            return
        }
        guard commandSource != nil else {
            errorMessage = String(localized: "error.player_not_initialized")
            withdrawOptimisticTrackSwitch(generation: gen)
            return
        }

        let isSoloistTarget = deviceId == SoloistEngine.shared.readyDeviceId
        if isSoloistTarget {
            if player.activeDeviceId != deviceId || !SoloistEngine.shared.isActiveDevice {
                _ = await SoloistEngine.shared.waitUntilActive(timeoutSeconds: 2.0)
                guard playRequestGeneration == gen, !Task.isCancelled else { return }
            }
            if !player.devices.contains(where: { $0.id == deviceId }) && player.activeDeviceId != deviceId {
                let clusterDeadline = Date().addingTimeInterval(6.0)
                while !player.devices.contains(where: { $0.id == deviceId }),
                      player.activeDeviceId != deviceId,
                      Date() < clusterDeadline,
                      playRequestGeneration == gen,
                      !Task.isCancelled
                {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard playRequestGeneration == gen, !Task.isCancelled else { return }
            }
        }

        var lastError: Error?
        var sentDirectWSFallback = false
        let maxAttempts = isSoloistTarget ? 6 : 1
        let backoffMs = [250, 400, 600, 800, 1000]
        for attempt in 0 ..< maxAttempts {
            guard playRequestGeneration == gen, !Task.isCancelled else { return }
            guard let from = commandSource else {
                await ensureSessionReadyForPlayback()
                continue
            }
            do {
                try await SpclientAPI().sendCommand(command, from: from, to: deviceId)
                lastError = nil
                break
            } catch {
                lastError = error
                debugLog("PlaybackViewModel", "start() attempt \(attempt + 1)/\(maxAttempts) failed: \(error.localizedDescription)")
                if isSoloistTarget && attempt < maxAttempts - 1 {
                    if attempt < 2 {
                        _ = await SoloistEngine.shared.waitUntilActive(timeoutSeconds: 1.0)
                    }
                    let delayMs = backoffMs[min(attempt, backoffMs.count - 1)]
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    continue
                }
            }
        }
        guard playRequestGeneration == gen, !Task.isCancelled else { return }
        if lastError != nil, isSoloistTarget, let directFallbackUri, !sentDirectWSFallback {
            sentDirectWSFallback = true
            debugLog("PlaybackViewModel", "Falling back to direct Soloist WS play for \(directFallbackUri)")
            await SoloistEngine.shared.play(uri: directFallbackUri)
        }
        if let lastError, !sentDirectWSFallback {
            errorMessage = lastError.localizedDescription
            withdrawOptimisticTrackSwitch(generation: gen)
        }
    }

    func addToQueue(uri: String) async {
        await initializeIfNeeded()

        guard isInitialized else {
            errorMessage = String(localized: "error.player_not_initialized")
            return
        }

        errorMessage = nil

        // Queued where playback is: the queue on screen is the active device's, mirrored.
        // connect-state queues one track per command, so an album or playlist goes as its
        // tracks, in order.
        sendTransportCommand("addToQueue()", send: { from, to in
            for track in try await SpclientAPI().queueableTracks(for: uri, deviceId: from) {
                try await SpclientAPI().sendCommand(.addToQueue(trackUri: track), from: from, to: to)
            }
        })
    }

    /// Reorders an upcoming track within the active device's queue using Spotify Connect's
    /// `set_queue` command, with immediate optimistic UI update and rollback on failure.
    func reorderQueue(fromNextIndex: Int, toInsertionNextIndex: Int) {
        guard let previous = player.queue,
              previous.nextTracks.indices.contains(fromNextIndex)
        else { return }
        let clampedInsert = max(0, min(toInsertionNextIndex, previous.nextTracks.count))
        let destIndex = fromNextIndex < clampedInsert ? clampedInsert - 1 : clampedInsert
        guard destIndex != fromNextIndex,
              previous.nextTracks.indices.contains(destIndex)
        else { return }

        var reorderedNext = previous.nextTracks
        let moved = reorderedNext.remove(at: fromNextIndex)
        reorderedNext.insert(moved, at: destIndex)

        var reorderedRawNext = previous.rawNextTracks
        if !reorderedRawNext.isEmpty {
            let visibleSlots: [Int] = {
                var slots: [Int] = []
                slots.reserveCapacity(previous.nextTracks.count)
                var searchFrom = 0
                for target in previous.nextTracks {
                    if let hit = reorderedRawNext[searchFrom...].firstIndex(where: {
                        $0.uri == target.uri && $0.uid == target.uid && $0.provider == target.provider
                    }) {
                        slots.append(hit)
                        searchFrom = hit + 1
                    }
                }
                return slots
            }()
            if visibleSlots.count == reorderedNext.count {
                for (slotIdx, item) in zip(visibleSlots, reorderedNext) {
                    reorderedRawNext[slotIdx] = item
                }
            } else {
                reorderedRawNext = reorderedNext
            }
        } else {
            reorderedRawNext = reorderedNext
        }

        let updated = QueueState(
            contextUri: previous.contextUri,
            currentTrack: previous.currentTrack,
            nextTracks: reorderedNext,
            previousTracks: previous.previousTracks,
            contextName: previous.contextName,
            queueRevision: previous.queueRevision,
            rawNextTracks: reorderedRawNext,
            rawPreviousTracks: previous.rawPreviousTracks,
        )
        player.setQueueOptimistically(updated, previous: previous)

        guard let from = commandSource,
              let to = player.activeDeviceId, !to.isEmpty
        else {
            player.clearPendingQueueReorder(revertingTo: previous)
            errorMessage = String(localized: "error.no_active_device")
            return
        }

        let nextPayload = reorderedRawNext.map {
            ConnectCommand.QueueTrack(
                uri: $0.uri,
                uid: $0.uid,
                metadata: $0.metadata.isEmpty ? nil : $0.metadata,
                provider: $0.provider,
            )
        }
        let prevPayload = previous.rawPreviousTracks.map {
            ConnectCommand.QueueTrack(
                uri: $0.uri,
                uid: $0.uid,
                metadata: $0.metadata.isEmpty ? nil : $0.metadata,
                provider: $0.provider,
            )
        }
        let rev = previous.queueRevision.isEmpty ? nil : previous.queueRevision

        Task { [weak self] in
            do {
                try await SpclientAPI().sendCommand(
                    .setQueue(nextTracks: nextPayload, prevTracks: prevPayload, queueRevision: rev),
                    from: from,
                    to: to,
                )
                debugLog("PlaybackViewModel", "Reordered queue: \(fromNextIndex) -> \(destIndex) (rev=\(rev ?? "nil"))")
            } catch {
                let msg = error.localizedDescription
                // Retry once if the cluster pushed a fresh `queue_revision` while our command was in flight.
                if msg.contains("queue_revision_mismatch"),
                   let self,
                   let fresh = self.player.queue?.queueRevision,
                   !fresh.isEmpty,
                   fresh != rev
                {
                    do {
                        try await SpclientAPI().sendCommand(
                            .setQueue(nextTracks: nextPayload, prevTracks: prevPayload, queueRevision: fresh),
                            from: from,
                            to: to,
                        )
                        return
                    } catch {
                        self.player.clearPendingQueueReorder(revertingTo: previous)
                        self.errorMessage = error.localizedDescription
                        return
                    }
                }
                debugLog("PlaybackViewModel", "Failed to reorder queue: \(error)")
                self?.player.clearPendingQueueReorder(revertingTo: previous)
                self?.errorMessage = msg
            }
        }
    }

    // MARK: - Session

    /// Gives the model the session's store and track service (`LoggedInSession`), as the account
    /// signs in (`AuthViewModel.startSession`). Held weakly, so ending the session at a logout
    /// frees them.
    func attach(store: AppStore, trackService: TrackService) {
        self.store = store
        self.trackService = trackService
    }

    // MARK: - Playback Control (via connect-state)

    /// The session's own device, which every command is sent from; nil without a session, when
    /// nothing can be sent.
    ///
    /// The backend does not validate that segment — it derives the source from the session,
    /// which is why librespot's transfer passes its own id for both sides — so this is an
    /// identifier for their logs rather than a routing decision.
    private var commandSource: String? {
        guard let id = player.ownDeviceId, !id.isEmpty else { return nil }
        return id
    }

    /// Sends a transport command over connect-state to the active device, or with nobody
    /// active to Soloist, which plays for this Mac. Returns whether the command was issued at
    /// all.
    ///
    /// With nowhere to send it, nothing is issued, and the callers that move the UI
    /// optimistically must not do so for a command that never happened, hence the `Bool`
    /// rather than a plain dispatch. A failure is reported through `errorMessage`; the
    /// resulting playback state is left to what the cluster reports.
    ///
    /// The cluster names one active device or **nobody**, and nobody is reached routinely: a
    /// paused device drops out after a while, and Soloist starts out inactive. With nobody
    /// active, a command goes to Soloist, as a play does, and `idleSoloist` stands in for it
    /// where Soloist must first take the state over: Play hands it the last playback, which
    /// the bar mirrors, so it plays from there. While Soloist is not ready, or not set up, the
    /// command is explained as a play is (`playbackDevice`).
    ///
    /// Nobody active is checked here, before any request: connect-state addresses the target in
    /// the *url*, so with nobody active there is no url to build.
    ///
    /// `promisesPosition` marks the commands whose caller moves the display ahead of
    /// playback — skips and seeks — and so have a promise to withdraw if they fail. Any
    /// other command leaves a promise standing, including one a seek still in flight made.
    @discardableResult
    private func sendTransportCommand(
        _ command: ConnectCommand,
        promisesPosition: Bool = false,
        idleSoloist: ((_ from: String, _ soloist: String) async throws -> Void)? = nil,
        declined: @escaping (SpclientError) -> Void = { _ in },
    ) -> Bool {
        sendTransportCommand(
            command.endpoint.rawValue,
            promisesPosition: promisesPosition,
            send: { try await SpclientAPI().sendCommand(command, from: $0, to: $1) },
            idleSoloist: idleSoloist,
            declined: declined,
        )
    }

    /// `sendTransportCommand(_:)` for what is more than one command, as queueing an album is,
    /// one per track. `name` names it in the log.
    @discardableResult
    private func sendTransportCommand(
        _ name: String,
        promisesPosition: Bool = false,
        send remote: @escaping (_ from: String, _ to: String) async throws -> Void,
        idleSoloist: ((_ from: String, _ soloist: String) async throws -> Void)? = nil,
        declined: @escaping (SpclientError) -> Void = { _ in },
    ) -> Bool {
        let send: (_ from: String, _ to: String) async throws -> Void
        let to: String
        if let active = player.activeDeviceId, !active.isEmpty {
            send = remote
            to = active
        } else {
            guard let soloist = playbackDevice(activeDeviceId: nil) else {
                debugLog("PlaybackViewModel", "\(name) had no active device, and Soloist is not ready")
                return false
            }
            debugLog("PlaybackViewModel", "\(name) had no active device - sending it to Soloist")
            send = idleSoloist ?? remote
            to = soloist
        }
        guard let from = commandSource else {
            debugLog("PlaybackViewModel", "\(name) dropped - session not connected")
            return false
        }
        let command = { try await send(from, to) }

        Task {
            // Where the caller moved the display ahead of playback for this command.
            // Callers anchor after this returns, and this runs after them.
            let promise = promisesPosition ? optimisticAnchorTime : nil
            do {
                try await command()
            } catch is CancellationError {
                // A newer load took over, as a second skip does; it reports for itself.
            } catch {
                if let error = error as? SpclientError, error.isDeclined {
                    // Spotify refusing on its own terms — no track to go back to, or a device
                    // that will not take the command. The user pressed a control deliberately
                    // and nothing is broken, so this is a log line rather than an error banner.
                    debugLog("PlaybackViewModel", "\(name) declined: \(error.localizedDescription)")
                    declined(error)
                } else {
                    debugLog("PlaybackViewModel", "\(name) failed: \(error.localizedDescription)")
                    errorMessage = error.localizedDescription
                }
                withdraw(promise)
            }
        }
        return true
    }

    /// Puts the display back where playback is, after a command that moved it ahead failed.
    ///
    /// Nothing reports back a command that did not happen, so the display stayed where the
    /// command had promised. It used to be put back by chance, when the next cluster push
    /// re-sent the unchanged playback state; the player model passes on only what changed.
    /// Left alone once a newer command has moved the display, or a measurement has replaced
    /// the promise.
    private func withdraw(_ promise: Double?) {
        guard let promise, optimisticAnchorTime == promise else { return }
        debugLog("PlaybackViewModel", "Withdrawing the position a failed command promised")
        clearPendingSeek()
        clearPendingOptimisticTrack()
        handlePlaybackStateUpdate(player.playback)
    }

    // MARK: - Local Offline Playback

    func playLocal(track: LocalTrack, in list: [LocalTrack]? = nil, shuffled: Bool = false) {
        SleepTimerController.shared.restoreVolumeBeforePlaybackIfNeeded()
        AudioSettingsController.shared.restoreVolumeBeforePlaybackIfNeeded()
        pendingStartupPlaybackTask?.cancel()
        pendingStartupPlaybackTask = nil
        clearPendingOptimisticTrack()
        playRequestGeneration &+= 1
        isLoading = false
        errorMessage = nil

        if activeSource == .spotify, (shown?.isPlaying ?? false) {
            sendTransportCommand(.pause)
        }

        let baseList = (list?.isEmpty == false) ? list! : (localQueue.contains(track) ? localQueue : [track])
        localShuffle = shuffled
        if shuffled {
            var remaining = baseList.filter { $0.id != track.id }
            remaining.shuffle()
            localQueue = [track] + remaining
            localQueueIndex = 0
        } else {
            localQueue = baseList
            localQueueIndex = baseList.firstIndex(where: { $0.id == track.id }) ?? 0
        }

        let engine = LocalAudioEngine.shared
        engine.onTrackEnded = { [weak self] in
            self?.handleLocalTrackEnded()
        }

        do {
            let prevDur = Double(displayedDurationMs ?? trackDurationMs)
            let prevFrac = prevDur > 0 ? Double(interpolatedPositionMs) / prevDur : 0
            activeSource = .local
            _ = try engine.play(track: track)
            emitSeekRewind(fromFraction: prevFrac, toFraction: 0)
            updateNowPlayingInfo()
            updateNowPlayingPosition()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func playLocalShuffled(in list: [LocalTrack]) {
        guard let picked = list.randomElement() else { return }
        playLocal(track: picked, in: list, shuffled: true)
    }

    func playLocalNext(_ track: LocalTrack) {
        guard activeSource == .local, !localQueue.isEmpty else {
            playLocal(track: track)
            return
        }
        let insertIndex = min(localQueueIndex + 1, localQueue.count)
        localQueue.insert(track, at: insertIndex)
    }

    func enqueueLocal(_ track: LocalTrack) {
        guard activeSource == .local, !localQueue.isEmpty else {
            playLocal(track: track)
            return
        }
        localQueue.append(track)
    }

    func stopLocalAndSwitchToSpotify() {
        guard activeSource == .local else { return }
        LocalAudioEngine.shared.stop()
        activeSource = .spotify
        updateNowPlayingInfo()
        updateNowPlayingPosition()
    }

    private func handleLocalTrackEnded() {
        guard activeSource == .local else { return }
        if localRepeatMode == .track, let current = LocalAudioEngine.shared.currentTrack {
            playLocal(track: current, in: localQueue, shuffled: localShuffle)
            return
        }
        if localQueueIndex + 1 < localQueue.count {
            advanceLocal(by: 1)
        } else if localRepeatMode == .context, !localQueue.isEmpty {
            localQueueIndex = 0
            playCurrentLocalQueueIndex()
        } else {
            updateNowPlayingPosition()
        }
    }

    private func advanceLocal(by delta: Int) {
        guard !localQueue.isEmpty else { return }
        let nextIndex: Int
        if delta > 0 {
            if localQueueIndex + 1 < localQueue.count {
                nextIndex = localQueueIndex + 1
            } else if localRepeatMode == .context {
                nextIndex = 0
            } else {
                return
            }
        } else {
            if LocalAudioEngine.shared.currentPositionMs > 3000 {
                LocalAudioEngine.shared.seek(toMs: 0)
                updateNowPlayingPosition()
                return
            }
            if localQueueIndex > 0 {
                nextIndex = localQueueIndex - 1
            } else if localRepeatMode == .context {
                nextIndex = localQueue.count - 1
            } else {
                LocalAudioEngine.shared.seek(toMs: 0)
                updateNowPlayingPosition()
                return
            }
        }
        localQueueIndex = nextIndex
        playCurrentLocalQueueIndex()
    }

    private func playCurrentLocalQueueIndex() {
        guard localQueue.indices.contains(localQueueIndex) else { return }
        let track = localQueue[localQueueIndex]
        let prevDur = Double(LocalAudioEngine.shared.durationMs)
        let prevFrac = prevDur > 0 ? Double(LocalAudioEngine.shared.currentPositionMs) / prevDur : 0
        do {
            _ = try LocalAudioEngine.shared.play(track: track)
            emitSeekRewind(fromFraction: prevFrac, toFraction: 0)
            updateNowPlayingInfo()
            updateNowPlayingPosition()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func next() {
        SleepTimerController.shared.restoreVolumeBeforePlaybackIfNeeded()
        AudioSettingsController.shared.restoreVolumeBeforePlaybackIfNeeded()
        if activeSource == .local {
            advanceLocal(by: 1)
            return
        }
        skip(.next)
    }

    /// Previous track, or the start of this one, so the bar enables it whenever a track is loaded.
    ///
    /// With no earlier track, restarting is what pressing it means. A Connect device does not
    /// do that: `skip_prev` comes back `403 no_prev_track`, which left the button enabled and
    /// doing nothing while an error banner blamed Spotify. So the refusal is answered with the
    /// seek it stood for.
    func previous() {
        SleepTimerController.shared.restoreVolumeBeforePlaybackIfNeeded()
        AudioSettingsController.shared.restoreVolumeBeforePlaybackIfNeeded()
        if activeSource == .local {
            advanceLocal(by: -1)
            return
        }
        skip(.previous) { [weak self] error in
            guard error.isNoPreviousTrack else { return }
            self?.seek(to: 0)
        }
    }

    /// A row of the queue, as a double-click names it: which list, where in it, and its track.
    enum QueueRow {
        case previous(index: Int, trackUri: String)
        case current
        /// One of the next tracks, with its row's uid where it has one.
        case next(index: Int, trackUri: String, uid: String?)
    }

    /// Plays a row of the queue and keeps the queue. Another device gets the web player's
    /// `skip_next` naming the row. Connect has no way back to a named track, so there a
    /// previous row starts the context from it.
    func play(queueRow row: QueueRow) {
        SleepTimerController.shared.restoreVolumeBeforePlaybackIfNeeded()
        AudioSettingsController.shared.restoreVolumeBeforePlaybackIfNeeded()
        switch row {
        case .current:
            seek(to: 0)
            if !isPlaying {
                resume()
            }
        case let .next(_, uri, uid):
            skip(.skipNext(to: uri, uid: uid), optimisticTrackUri: uri)
        case let .previous(_, uri):
            skip(.play(uri: player.queue?.context ?? uri, trackUri: uri), optimisticTrackUri: uri)
        }
    }

    /// A command that moves to another track, whose start the display shows at once.
    private var seekRewindSeq: UInt64 = 0
    /// Emitted at the exact moment a track skips or switches backward so all UI sliders rewind smoothly from the old fraction.
    private(set) var seekRewindEvent: SeekRewindEvent?

    private func emitSeekRewind(fromFraction: Double, toFraction: Double, duration: CFTimeInterval = 0.36) {
        let from = max(0, min(1, fromFraction))
        let to = max(0, min(1, toFraction))
        guard from > 0.015, to < from - 0.015 else { return }
        seekRewindSeq &+= 1
        seekRewindEvent = SeekRewindEvent(
            id: seekRewindSeq,
            fromFraction: from,
            toFraction: to,
            startedAt: CACurrentMediaTime(),
            duration: duration,
        )
    }

    private func emitSeekTransition(
        fromFraction: Double,
        toFraction: Double,
        duration: CFTimeInterval = 0.22,
        tracksLiveFraction: Bool = false,
    ) {
        let from = max(0, min(1, fromFraction))
        let to = max(0, min(1, toFraction))
        guard abs(to - from) > 0.0015 else { return }
        seekRewindSeq &+= 1
        seekRewindEvent = SeekRewindEvent(
            id: seekRewindSeq,
            fromFraction: from,
            toFraction: to,
            startedAt: CACurrentMediaTime(),
            duration: duration,
            tracksLiveFraction: tracksLiveFraction,
        )
    }

    private func clearPendingSeek() {
        pendingSeekTargetMs = nil
        pendingSeekFromMs = nil
        pendingSeekTrackUri = nil
    }

    private func armAwaitingTrackSwitch() {
        awaitingTrackSwitchGeneration &+= 1
        let gen = awaitingTrackSwitchGeneration
        if !isAwaitingTrackSwitch {
            isAwaitingTrackSwitch = true
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, self.awaitingTrackSwitchGeneration == gen else { return }
            if self.isAwaitingTrackSwitch {
                self.isAwaitingTrackSwitch = false
            }
        }
    }

    private func clearAwaitingTrackSwitch() {
        awaitingTrackSwitchGeneration &+= 1
        if isAwaitingTrackSwitch {
            isAwaitingTrackSwitch = false
        }
    }

    private func skip(
        _ command: ConnectCommand,
        optimisticTrackUri: String? = nil,
        declined: @escaping (SpclientError) -> Void = { _ in },
    ) {
        guard sendTransportCommand(command, promisesPosition: true, declined: { [weak self] error in
            self?.clearAwaitingTrackSwitch()
            declined(error)
        }) else {
            return
        }

        if let optimisticTrackUri {
            playRequestGeneration &+= 1
            applyOptimisticTrackSwitch(trackUri: optimisticTrackUri, generation: playRequestGeneration)
            return
        }

        let prevDur = Double(displayedDurationMs ?? trackDurationMs)
        let prevFrac = prevDur > 0 ? Double(interpolatedPositionMs) / prevDur : 0
        clearPendingOptimisticTrack()
        clearPendingSeek()
        armAwaitingTrackSwitch()
        emitSeekRewind(fromFraction: prevFrac, toFraction: 0)
        anchorPosition(0, optimistic: true)
        updateNowPlayingInfo()
    }

    func seek(
        to positionMs: UInt32,
        animate: Bool = false,
        animateFromMs: Double? = nil,
        immediate: Bool = false,
    ) {
        let prevDur = Double(displayedDurationMs ?? trackDurationMs)
        let currentLiveMs = Double(interpolatedPositionMs)
        let visualFromMs = animateFromMs ?? currentLiveMs
        let prevFrac = prevDur > 0 ? visualFromMs / prevDur : 0
        let targetFrac = prevDur > 0 ? Double(positionMs) / prevDur : 0
        if animate, prevDur > 0, abs(targetFrac - prevFrac) > 0.004 {
            emitSeekTransition(
                fromFraction: prevFrac,
                toFraction: targetFrac,
                duration: 0.28,
                tracksLiveFraction: true,
            )
        }
        latestSeekSeq &+= 1
        let mySeekSeq = latestSeekSeq
        if activeSource == .local {
            clearPendingSeek()
            LocalAudioEngine.shared.seek(toMs: positionMs)
            positionRevision &+= 1
            updateNowPlayingPosition()
            return
        }
        // Record pending target and origin so stale cluster echoes from before this seek
        // (even for short lyric taps within 1-2s) never snap sliders or lyrics backward.
        pendingSeekFromMs = UInt32(max(0, min(Double(UInt32.max), currentLiveMs.rounded())))
        pendingSeekTargetMs = positionMs
        pendingSeekSetAt = Self.positionClockNow()
        pendingSeekTrackUri = currentTrackUri
        // Update anchor immediately for smooth UI feedback during scrubbing and lyric taps
        anchorPosition(positionMs, optimistic: true)
        updateNowPlayingPosition()

        if immediate {
            performSeek(to: positionMs, seq: mySeekSeq)
        } else {
            // Debounce continuous scrubbing to avoid flooding the API with requests
            seekSubject.send((positionMs: positionMs, seq: mySeekSeq))
        }
    }

    /// Shifts playback position by `deltaSeconds` (clamped cleanly to `[0, duration]`).
    func seekBy(seconds deltaSeconds: Double) {
        guard currentTrackUri != nil else { return }
        let currentMs = Double(interpolatedPositionMs)
        let totalMs = Double(displayedDurationMs ?? trackDurationMs)
        let upperBound = totalMs > 0 ? totalMs : currentMs + max(0, deltaSeconds * 1000.0)
        let targetMs = max(0.0, min(upperBound, currentMs + deltaSeconds * 1000.0))
        if totalMs > 0 {
            let now = CACurrentMediaTime()
            let currentFrac = currentMs / totalMs
            let fromFrac = seekRewindEvent?.fraction(at: now, liveFraction: currentFrac) ?? currentFrac
            emitSeekTransition(
                fromFraction: fromFrac,
                toFraction: targetMs / totalMs,
                duration: 0.20,
                tracksLiveFraction: true,
            )
        }
        seek(to: UInt32(targetMs))
    }

    func pause() {
        pendingStartupPlaybackTask?.cancel()
        pendingStartupPlaybackTask = nil
        clearPendingOptimisticTrack()
        if activeSource == .local {
            LocalAudioEngine.shared.pause()
            updateNowPlayingPosition()
            return
        }
        // The cluster reports the paused state; nothing is asserted here.
        sendTransportCommand(.pause)
    }

    /// Resumes the active device, or with nobody active hands Soloist the last playback, which
    /// the bar mirrors: a transfer moves that state to Soloist and plays it there. If Soloist
    /// is still starting on app launch, waits cleanly and retries rather than dropping the press.
    func resume() {
        SleepTimerController.shared.restoreVolumeBeforePlaybackIfNeeded()
        AudioSettingsController.shared.restoreVolumeBeforePlaybackIfNeeded()
        if activeSource == .local {
            LocalAudioEngine.shared.resume()
            updateNowPlayingPosition()
            return
        }
        pendingStartupPlaybackTask?.cancel()
        pendingStartupPlaybackTask = nil

        let soloistNeedsWait = player.activeDeviceId == nil
            && SoloistEngine.isSetUp
            && SoloistEngine.shared.readyDeviceId == nil
        let sessionNeedsWake = !isInitialized || !isConnectionReady || commandSource == nil
        let soloistIsEmptyIdle = player.activeDeviceId != nil
            && player.activeDeviceId == SoloistEngine.shared.readyDeviceId
            && SoloistEngine.shared.reportedPlaybackStatus == "idle"
            && (SoloistEngine.shared.reportedTrackUri?.isEmpty ?? true)

        if soloistIsEmptyIdle {
            isLoading = true
            errorMessage = nil
            pendingStartupPlaybackTask = Task { [weak self] in
                guard let self else { return }
                defer { isLoading = false }
                let fallbackUri = currentTrackUri ?? SoloistEngine.shared.restoredTrack?.track.uri
                await ensureSessionReadyForPlayback()
                guard !Task.isCancelled else { return }
                SoloistEngine.shared.playOn()
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled else { return }
                let stillEmptyIdle = player.activeDeviceId == SoloistEngine.shared.readyDeviceId
                    && SoloistEngine.shared.reportedPlaybackStatus == "idle"
                    && (SoloistEngine.shared.reportedTrackUri?.isEmpty ?? true)
                    && !isPlaying
                guard stillEmptyIdle else { return }
                if let fallbackUri, !fallbackUri.isEmpty {
                    debugLog("PlaybackViewModel", "Soloist stayed idle/empty after playOn — restarting \(fallbackUri)")
                    await play(uri: fallbackUri)
                }
            }
            return
        }

        if soloistNeedsWait || sessionNeedsWake {
            isLoading = true
            errorMessage = nil
            pendingStartupPlaybackTask = Task { [weak self] in
                guard let self else { return }
                defer { isLoading = false }
                await ensureSessionReadyForPlayback()
                if player.activeDeviceId == nil, SoloistEngine.isSetUp, SoloistEngine.shared.readyDeviceId == nil {
                    guard let soloistId = await SoloistEngine.shared.waitUntilReady(), !Task.isCancelled else {
                        if !Task.isCancelled {
                            _ = playbackDevice(activeDeviceId: player.activeDeviceId)
                        }
                        return
                    }
                    if let nowActive = player.activeDeviceId, !nowActive.isEmpty {
                        await MainActor.run {
                            self.dispatchResumeCommand()
                        }
                        return
                    }
                    guard let from = commandSource else { return }
                    await transferOrStartSoloist(from: from, to: soloistId)
                } else {
                    await MainActor.run {
                        self.dispatchResumeCommand()
                    }
                }
            }
            return
        }

        dispatchResumeCommand()
    }

    private func dispatchResumeCommand() {
        guard sendTransportCommand(
            .resume,
            idleSoloist: { [weak self] from, to in
                guard let self else { return }
                await transferOrStartSoloist(from: from, to: to)
            },
        ) else {
            return
        }

        // The position we already hold is correct from the paused state, since only the clock
        // restarts.
        restartPositionClock()
        updateNowPlayingPosition()
    }

    private func transferOrStartSoloist(from: String, to soloistId: String) async {
        _ = await SoloistEngine.shared.waitUntilActive(timeoutSeconds: 1.5)
        for attempt in 0 ..< 5 {
            guard !Task.isCancelled else { return }
            do {
                try await SpclientAPI().transferPlayback(from: from, to: soloistId)
                player.setActiveDevice(soloistId, holdSeconds: 3.2)
                // `transferPlayback` with no body transfers Spotify's paused session state without
                // always resuming it; explicitly issue `.resume` (and local WS `playOn()` fallback)
                // so the very first Play press starts playback instead of only transferring.
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                if !isPlaying {
                    let activeFrom = commandSource ?? from
                    try? await SpclientAPI().sendCommand(.resume, from: activeFrom, to: soloistId)
                }
                restartPositionClock()
                updateNowPlayingPosition()
                try? await Task.sleep(for: .milliseconds(550))
                guard !Task.isCancelled else { return }
                if !isPlaying {
                    debugLog("PlaybackViewModel", "transferOrStartSoloist still paused after resume — nudging Soloist via WS playOn()")
                    SoloistEngine.shared.playOn()
                }
                return
            } catch is CancellationError {
                return
            } catch {
                // During Soloist's first 1-3s after startup or wake from idle, cloud cluster
                // may not list it yet; nudge Soloist directly over its loopback socket and retry.
                if attempt == 0 {
                    SoloistEngine.shared.playOn()
                }
                if attempt < 4 {
                    try? await Task.sleep(for: .milliseconds(350 + attempt * 250))
                    guard !Task.isCancelled else { return }
                    continue
                }
                debugLog("PlaybackViewModel", "transferOrStartSoloist failed: \(error.localizedDescription)")
                errorMessage = error.localizedDescription
            }
        }
    }

    func toggleShuffle() {
        setShuffle(!isShuffleEnabled)
    }

    func setShuffle(_ enabled: Bool) {
        if activeSource == .local {
            localShuffle = enabled
            if enabled, let current = LocalAudioEngine.shared.currentTrack {
                var rest = localQueue.filter { $0.id != current.id }
                rest.shuffle()
                localQueue = [current] + rest
                localQueueIndex = 0
            }
            return
        }
        optimisticShuffleGen &+= 1
        let gen = optimisticShuffleGen
        optimisticShuffle = enabled
        let accepted = sendTransportCommand(.shuffle(enabled), declined: { [weak self] _ in
            guard let self, self.optimisticShuffleGen == gen else { return }
            self.optimisticShuffle = nil
        })
        if !accepted {
            optimisticShuffle = nil
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, self.optimisticShuffleGen == gen else { return }
            self.optimisticShuffle = nil
        }
    }

    /// Steps repeat on to its next mode; see `RepeatMode.next`.
    func cycleRepeat() {
        if activeSource == .local {
            localRepeatMode = localRepeatMode.next
            return
        }
        let next = repeatMode.next
        optimisticRepeatGen &+= 1
        let gen = optimisticRepeatGen
        optimisticRepeatMode = next
        let accepted = sendTransportCommand(.repeatMode(next), declined: { [weak self] _ in
            guard let self, self.optimisticRepeatGen == gen else { return }
            self.optimisticRepeatMode = nil
        })
        if !accepted {
            optimisticRepeatMode = nil
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, self.optimisticRepeatGen == gen else { return }
            self.optimisticRepeatMode = nil
        }
    }

    /// Whether Next goes anywhere; see `PlaybackState.canSkipNext`.
    var hasNext: Bool {
        if activeSource == .local {
            return !localQueue.isEmpty && (localQueueIndex + 1 < localQueue.count || localRepeatMode != .off)
        }
        return shown?.canSkipNext ?? false
    }

    /// Whether shuffle may be switched on; see `PlaybackState.canShuffle`.
    var canShuffle: Bool {
        activeSource == .local ? localQueue.count > 1 : (shown?.canShuffle ?? true)
    }

    /// Whether repeat may be switched on; see `PlaybackState.canRepeat`.
    var canRepeat: Bool {
        activeSource == .local ? true : (shown?.canRepeat ?? true)
    }

    // MARK: - Media Keys & Now Playing

    private func setupRemoteCommandCenter() {
        let commandCenter = MPRemoteCommandCenter.shared()

        // Remove any existing handlers to prevent duplicates
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.togglePlayPauseCommand.removeTarget(nil)
        commandCenter.nextTrackCommand.removeTarget(nil)
        commandCenter.previousTrackCommand.removeTarget(nil)
        commandCenter.changePlaybackPositionCommand.removeTarget(nil)

        // Enable commands
        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.changePlaybackPositionCommand.isEnabled = true

        // Play command
        commandCenter.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                debugLog("PlaybackViewModel", "Media command: play")
                if !self.isPlaying {
                    self.resume()
                }
            }
            return .success
        }

        // Pause command
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                debugLog("PlaybackViewModel", "Media command: pause")
                self.pauseFromMediaControls()
            }
            return .success
        }

        // Toggle play/pause command
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                debugLog("PlaybackViewModel", "Media command: play/pause")
                if self.isPlaying {
                    self.pauseFromMediaControls()
                } else {
                    self.resume()
                }
            }
            return .success
        }

        // Next track command
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            debugLog("PlaybackViewModel", "Media command: next")
            next()
            return .success
        }

        // Previous track command
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            debugLog("PlaybackViewModel", "Media command: previous")
            previous()
            return .success
        }

        // Seek command
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            Task { @MainActor in
                guard let self, let seekEvent = event as? MPChangePlaybackPositionCommandEvent else { return }
                let positionMs = UInt32(seekEvent.positionTime * 1000)
                debugLog("PlaybackViewModel", "Media command: seek to \(positionMs)ms")
                self.seek(to: positionMs)
            }
            return .success
        }
    }

    // MARK: - System Sleep

    /// When the system last said it would sleep, until it says it woke.
    private var systemWillSleepAt: Date?

    /// How long after the system says it will sleep a pause is taken as the sleep's. Seen half
    /// a second after it; long enough for that, and short enough that a sleep which never
    /// happened, so never woke, does not silence the pause key for long.
    private nonisolated static let sleepPauseWindow: TimeInterval = 10

    /// For the life of the process, rather than a window's, whose observers would go with it
    /// when it closes.
    private func observeSystemSleep() {
        guard !GlidifyApp.hostsUnitTests else { return }
        let center = NSWorkspace.shared.notificationCenter
        // On the main queue, so the mark is set before a command that follows it is handled.
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemWillSleep() }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemDidWake() }
        }
    }

    private func systemWillSleep() {
        systemWillSleepAt = Date()
        debugLog("PlaybackViewModel", "System will sleep, disconnecting from Spotify")
        Task { await LibrespotClient.shared.disconnect() }
    }

    /// Reconnects rather than rebuilds; see `LibrespotClient.forceReconnectSync`. A rebuild that then
    /// failed would also leave nothing retrying.
    private func systemDidWake() {
        systemWillSleepAt = nil
        switch LibrespotClient.shared.forceReconnectSync() {
        case .started, .alreadyRecovering:
            debugLog("PlaybackViewModel", "System wake detected, reconnect under way")
        case .noSession:
            // Never initialized, or signed out. Only the first wants a rebuild, and no recovery
            // is running for it to disturb.
            Task {
                guard await KeymasterSession.shared.hasGrant else {
                    debugLog("PlaybackViewModel", "System wake detected, signed out — nothing to reconnect")
                    return
                }
                debugLog("PlaybackViewModel", "System wake detected, no session — rebuilding")
                await forceReinitialize()
            }
        }
    }

    /// A pause from the media controls, unless it is the one macOS sends the now-playing app as
    /// the Mac goes to sleep while another device plays: `pause()` would send that on to the
    /// device, and the sleep stops nothing that plays elsewhere. This Mac's own playback still
    /// takes it; the sleep stops that audio anyway.
    private func pauseFromMediaControls() {
        guard isPlaying else { return }
        if Self.isSleepPause(willSleepAt: systemWillSleepAt, now: Date(), playsHere: player.isPlayingHere) {
            debugLog("PlaybackViewModel", "Pause ignored: the Mac is going to sleep, and another device plays")
            return
        }
        pause()
    }

    /// Whether a pause is the sleep's: another device plays, and the system said it will sleep
    /// less than `sleepPauseWindow` ago and has not woken since.
    nonisolated static func isSleepPause(willSleepAt: Date?, now: Date, playsHere: Bool) -> Bool {
        guard !playsHere, let willSleepAt else { return false }
        return now.timeIntervalSince(willSleepAt) < sleepPauseWindow
    }

    /// Title published while no track resolves.
    ///
    /// The app claims the media controls at init by publishing a Now Playing entry, and
    /// that claim is only as good as the entry: removing the title outright leaves a
    /// nameless row in Control Center. Falling back to the app name keeps the claim
    /// intact between tracks, after logout, and while metadata is still loading.
    private static let unresolvedTrackTitle = "Glidify"

    /// The id of the track the bar shows, as the cluster names it, whose store entry holds the
    /// displayed metadata.
    var currentTrackId: String? {
        if let ov = screenshotOverride { return ov.track.id }
        if activeSource == .local {
            return LocalAudioEngine.shared.currentTrack?.id
        }
        return shown?.trackId ?? SoloistEngine.shared.restoredTrack?.track.id
    }

    /// The store's entry for the track the bar shows, for the bar and Control Center alike; nil
    /// until its metadata has loaded.
    var currentTrack: Track? {
        if let ov = screenshotOverride { return ov.track }
        if activeSource == .local {
            return LocalAudioEngine.shared.currentTrack?.asTrack
        }
        if let stored = currentTrackId.flatMap({ store?.tracks[$0] }) {
            return stored
        }
        return shown == nil ? SoloistEngine.shared.restoredTrack?.track : nil
    }

    /// The current track's length as the bar's scrubber and Control Center show it, or nil
    /// while none is known; see `displayedDuration(reportedMs:storedMs:)`.
    var displayedDurationMs: UInt32? {
        if let ov = screenshotOverride {
            return ov.track.durationMs > 0 ? UInt32(ov.track.durationMs) : nil
        }
        if activeSource == .local {
            let dur = LocalAudioEngine.shared.durationMs
            return dur > 0 ? dur : nil
        }
        return Self.displayedDuration(reportedMs: trackDurationMs, storedMs: currentTrack?.durationMs)
    }

    /// The length the cluster reports, which is authoritative, or the store's until it reports
    /// one: a new track can start without it (`handlePlaybackStateUpdate`), and the store's
    /// bridges that gap, so the first frames show a length. Nil while neither is known. The
    /// store is asked only then, as the scrubber reads this on each tick.
    nonisolated static func displayedDuration(reportedMs: UInt32, storedMs: @autoclosure () -> Int?) -> UInt32? {
        if reportedMs > 0 {
            return reportedMs
        }
        guard let storedMs = storedMs(), let stored = playbackMilliseconds(Int64(storedMs)), stored > 0
        else { return nil }
        return stored
    }

    /// Writes duration, elapsed time, and playback rate into `info`.
    ///
    /// Duration and elapsed time move together: an elapsed time standing next to the
    /// *previous* track's duration is worse than no timing at all, so an unknown
    /// duration removes both keys rather than leaving one behind.
    private func applyNowPlayingTiming(to info: inout [String: Any]) {
        if let durationMs = displayedDurationMs {
            info[MPMediaItemPropertyPlaybackDuration] = Double(durationMs) / 1000.0
            // Where the bar is now, not the anchor: macOS runs the elapsed time on from the
            // moment it is published, and an anchor can be seconds old by then, or back-dated
            // by a report's age.
            let validPosition = min(interpolatedPositionMs, durationMs)
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = Double(validPosition) / 1000.0
        } else {
            info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration)
            info.removeValue(forKey: MPNowPlayingInfoPropertyElapsedPlaybackTime)
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
    }

    /// Full Now Playing update — sets track metadata, duration, position, rate, and artwork.
    /// Call on: track start, next/prev, and when the queue's metadata arrives.
    /// Transfers playback to the next available Connect device (used by global hotkey).
    func cycleOutputDevice() async {
        let candidates = player.devices.filter { !$0.id.isEmpty && $0.id != player.ownDeviceId }
        guard !candidates.isEmpty else { return }
        guard let from = player.ownDeviceId, !from.isEmpty else { return }
        let currentIdx = candidates.firstIndex(where: { $0.id == player.activeDeviceId }) ?? -1
        let nextDevice = candidates[(currentIdx + 1) % candidates.count]
        guard nextDevice.id != player.activeDeviceId else { return }

        let previousActive = player.activeDeviceId
        let revisionBefore = player.clusterRevision
        player.setActiveDevice(nextDevice.id)
        do {
            try await SpclientAPI().transferPlayback(from: from, to: nextDevice.id)
        } catch {
            if player.clusterRevision == revisionBefore {
                player.setActiveDevice(previousActive)
            }
            debugLog("PlaybackViewModel", "Cycle device to \(nextDevice.name) failed: \(error.localizedDescription)")
        }
    }

    private func notifyIntegrations() {
        guard !GlidifyApp.hostsUnitTests else { return }
        if PrivateSessionController.shared.isEffectivelyActive {
            DiscordRPCService.shared.updatePlayback(nil)
            return
        }
        let track = currentTrack
        let uri = currentTrackUri
        let playing = isPlaying
        let durationMs = displayedDurationMs ?? trackDurationMs
        let positionMs = interpolatedPositionMs

        if let uri, let track {
            let discordSnap = DiscordPlaybackSnapshot(
                trackUri: uri,
                title: track.name,
                artist: track.artistName,
                album: track.albumName,
                artworkURL: track.images.variants.first?.url.absoluteString,
                durationMs: durationMs,
                positionMs: positionMs,
                isPlaying: playing,
                capturedAtEpochMs: Int64(Date().timeIntervalSince1970 * 1000.0),
            )
            DiscordRPCService.shared.updatePlayback(discordSnap)
        } else {
            DiscordRPCService.shared.updatePlayback(nil)
        }
    }

    func updateNowPlayingInfo() {
        let track = currentTrack
        notifyIntegrations()

        var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]

        if let track {
            nowPlayingInfo[MPMediaItemPropertyTitle] = track.name
            nowPlayingInfo[MPMediaItemPropertyArtist] = track.artistName
        } else {
            nowPlayingInfo[MPMediaItemPropertyTitle] = Self.unresolvedTrackTitle
            nowPlayingInfo.removeValue(forKey: MPMediaItemPropertyArtist)
            // Drop the cover unconditionally rather than leaving it to the URL
            // comparison below. `lastAlbumArtURL` is not a reliable witness for what is
            // installed: a failed download clears it without uninstalling artwork that an
            // earlier, overlapping download for the same URL may have published. When the
            // two disagree here nothing else would ever clear the cover, and it would sit
            // beside the placeholder title indefinitely.
            nowPlayingInfo.removeValue(forKey: MPMediaItemPropertyArtwork)
            lastAlbumArtURL = nil
        }

        applyNowPlayingTiming(to: &nowPlayingInfo)

        // Artwork arrives late — it has to be downloaded — so a changed cover is dropped
        // from the entry we publish now and reinstated by the download below. A missing
        // URL counts as a change: it drops the previous track's cover and downloads none.
        let artworkURL = track?.images.mediumURL
        let artworkChanged = artworkURL?.absoluteString != lastAlbumArtURL
        if artworkChanged {
            nowPlayingInfo.removeValue(forKey: MPMediaItemPropertyArtwork)
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo

        guard artworkChanged else { return }
        lastAlbumArtURL = artworkURL?.absoluteString
        if let artworkURL {
            downloadAlbumArt(from: artworkURL)
        }
    }

    /// Downloads (via `SmartArtworkStore` dedup + disk cache) and publishes the Now Playing artwork.
    private func downloadAlbumArt(from url: URL) {
        Task {
            let data: Data?
            if url.isFileURL {
                data = try? Data(contentsOf: url)
            } else {
                data = await SmartArtworkStore.shared.fetchData(for: url)
            }
            guard let data else {
                if self.lastAlbumArtURL == url.absoluteString {
                    self.lastAlbumArtURL = nil
                }
                return
            }
            let image: NSImage? = await Task.detached(priority: .userInitiated) {
                guard let cg = decodeThumbnailCGImage(from: data, maxPixelSize: 512) else {
                    return NSImage(data: data)
                }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
            guard let image else {
                if self.lastAlbumArtURL == url.absoluteString {
                    self.lastAlbumArtURL = nil
                }
                return
            }

            // The track may have moved on while this was loading; publishing now would put the old cover next to the new title.
            guard self.currentTrack?.images.mediumURL == url else { return }
            var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            // Mark closure as @Sendable to fix crash - MPNowPlayingInfoCenter executes
            // the closure on an internal dispatch queue, not on MainActor
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in
                image
            }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    /// Lightweight Now Playing update — writes elapsed time, duration, and playback rate.
    /// No title, artist, or artwork processing. Call on: seek, play/pause, drift correction, and
    /// every playback state update.
    ///
    /// Duration belongs here even though it is metadata: a new track can start without a
    /// reported duration, so a path that only wrote elapsed time would leave
    /// the previous track's duration standing against the new track's position.
    func updateNowPlayingPosition() {
        var nowPlayingInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        applyNowPlayingTiming(to: &nowPlayingInfo)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        notifyIntegrations()
    }

    // MARK: - Player State

    /// Follows the connection and the playback state in the player model. Each observation
    /// gives the value as it stands, then every change, on the main actor.
    ///
    /// The playback state is the cluster's, mirrored from whichever device plays, Soloist
    /// included: a pause from a phone arrives here exactly as one sent from this Mac.
    private func observePlayer() {
        lastObservedDeviceId = player.activeDeviceId
        lastObservedVolume = sliderVolume
        player.onActiveDeviceTransition = { [weak self] prevId, prevVol, nextId, nextVol in
            self?.handleDeviceVolumeTransition(
                prevDeviceId: prevId,
                prevReportedVol: prevVol,
                nextDeviceId: nextId,
                nextReportedVol: nextVol,
            )
        }
        PrivateSessionController.shared.onEffectiveStateChanged = { [weak self] in
            self?.notifyIntegrations()
        }
        Task { [weak self, player] in
            for await _ in glidifyObserve({ player.connection }) {
                self?.adoptConnectedSession()
            }
        }
        Task { [weak self, player] in
            for await state in glidifyObserve({ player.playback }) {
                self?.handlePlaybackStateUpdate(state)
            }
        }
    }

    private func handleDeviceVolumeTransition(
        prevDeviceId: String?,
        prevReportedVol: Double?,
        nextDeviceId: String?,
        nextReportedVol: Double?,
    ) {
        let now = CACurrentMediaTime()
        let nextVol = nextReportedVol ?? sliderVolume
        let deviceChanged = (nextDeviceId != (lastObservedDeviceId ?? prevDeviceId))
        if deviceChanged {
            cancelVolumeRamp()
            lastDeviceSwitchAt = now
        }
        let withinSwitchWindow = (now - lastDeviceSwitchAt) < 2.0
        let baselineVol = volumeGlideEvent?.fraction(at: now) ?? lastObservedVolume ?? prevReportedVol
        let canGlideSameDevice = Date() >= draggedVolumeLockUntil
        if !isUserDraggingVolume,
           let fromVol = baselineVol,
           (deviceChanged && abs(nextVol - fromVol) > 0.005)
               || (canGlideSameDevice && withinSwitchWindow && abs(nextVol - fromVol) > 0.01)
               || (canGlideSameDevice && abs(nextVol - fromVol) >= 0.08)
        {
            emitVolumeGlide(from: fromVol, to: nextVol, duration: 0.28)
        }
        lastObservedDeviceId = nextDeviceId
        lastObservedVolume = nextVol
    }

    /// Takes a session the client brought up on its own as this model's, rather than
    /// rebuilding it: a recovery after an explicit initialization failed.
    ///
    /// Do not clear `isInitialized` on a not-ready snapshot: a transient disconnect belongs
    /// to `LibrespotClient`'s auto-recovery, and clearing it would make the next user
    /// command start a destructive rebuild from here. An explicit initialization clears it
    /// itself before rebuilding.
    private func adoptConnectedSession() {
        syncConnectionReadiness()

        guard isConnectionReady,
              !isInitialized,
              !isLoggingOut,
              initializationTask == nil
        else {
            return
        }

        debugLog("PlaybackViewModel", "Adopting the session the client brought up on its own")
        isInitialized = true
        errorMessage = nil
    }

    /// Brings `isConnectionReady` in line with the player model's connection, freezing the
    /// position when it drops. Called on every change of it, which the snapshot stream never
    /// drops: a consumer that falls behind gets the newest snapshot, not none.
    private func syncConnectionReadiness() {
        let isReady = player.connection?.isConnected == true
        guard isReady != isConnectionReady else { return }

        // The position arrives over the session, so it holds while the session is down.
        if !isReady {
            freezePositionClock()
            debugLog("PlaybackViewModel", "Connection not ready, position frozen at \(positionAnchorMs)ms")
        }
        isConnectionReady = isReady
    }

    /// Subscribe to debounced seek requests
    /// Debounces rapid seek events (e.g., slider scrubbing) to avoid flooding the API with requests
    private func setupSeekSubscription() {
        seekSubscription = seekSubject
            .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { [weak self] request in
                self?.performSeek(to: request.positionMs, seq: request.seq)
            }
    }

    /// Perform the actual seek operation (immediately on discrete clicks/lyric taps, or debounced for scrubbing).
    private func performSeek(to positionMs: UInt32, seq: UInt64) {
        guard activeSource != .local, seq == latestSeekSeq else { return }
        let issued = sendTransportCommand(.seek(toMs: Int(positionMs)), promisesPosition: true)

        // seek(to:) already moved the anchor so scrubbing feels immediate. If the command
        // could not be issued at all, go back to where the cluster says playback is instead of
        // leaving the UI parked at a position playback never reached.
        if !issued {
            clearPendingSeek()
            handlePlaybackStateUpdate(player.playback)
            updateNowPlayingPosition()
        }
    }

    /// Handle a playback state published by the client.
    private func handlePlaybackStateUpdate(_ state: PlaybackState?) {
        guard activeSource != .local else { return }
        guard let state else {
            // Nothing is reported any more: the session went. The bar keeps the track, and the
            // clock stops where it had got to.
            if isPlaying {
                freezePositionClock()
                shown?.isPlaying = false
                updateNowPlayingPosition()
            }
            return
        }

        debugLog(
            "PlaybackViewModel",
            "Playback state update: playing=\(state.isPlaying), position=\(state.positionMs)ms, duration=\(state.durationMs)ms, shuffle=\(state.shuffle), uri=\(state.trackUri)",
        )

        // Every report names its track: the mirror skips a cluster's without one. Track
        // metadata (name, artist, etc.) comes from the store.
        let wasPlaying = isPlaying
        let prevTrackUri = currentTrackUri
        let prevDurationMs = Double(displayedDurationMs ?? trackDurationMs)
        let prevPositionMs = Double(interpolatedPositionMs)
        if let pendingUri = pendingOptimisticTrackUri {
            let age = max(0, Self.positionClockNow() - pendingOptimisticSetAt)
            if state.trackUri == pendingUri {
                if state.isPlaying || state.positionMs > 0 || age >= 2.0 {
                    clearPendingOptimisticTrack()
                } else {
                    // Hold the optimistic "starting" state briefly while the remote device buffers
                    // at 0:00, and ensure a watchdog re-checks in case no second push arrives.
                    scheduleOptimisticWatchdog(generation: pendingOptimisticGeneration, delaySeconds: max(0.2, 2.0 - age))
                    return
                }
            } else if age < 5.0 {
                debugLog("PlaybackViewModel", "Ignoring stale track echo \(state.trackUri) while starting \(pendingUri) (age=\(String(format: "%.2f", age))s)")
                return
            } else {
                clearPendingOptimisticTrack()
            }
        }
        let trackChanged = state.trackUri != prevTrackUri
        // Connect snapshots carry these as signed 64-bit integers, so do not let a malformed
        // one turn a narrowing conversion into a process trap.
        let reportedDurationMs = Self.playbackMilliseconds(state.durationMs).flatMap { $0 > 0 ? $0 : nil }
        let resolvedRepeat: RepeatMode = .init(context: state.repeatContext, track: state.repeatTrack)
        if let opt = optimisticShuffle, opt == state.shuffle {
            optimisticShuffle = nil
        }
        if let opt = optimisticRepeatMode, opt == resolvedRepeat {
            optimisticRepeatMode = nil
        }
        shown = ShownPlayback(
            trackUri: state.trackUri,
            trackId: SpotifyURI.trackId(from: state.trackUri),
            isPlaying: state.isPlaying,
            durationMs: reportedDurationMs ?? (trackChanged ? 0 : trackDurationMs),
            shuffle: state.shuffle,
            repeatMode: resolvedRepeat,
            canSkipNext: state.canSkipNext,
            canShuffle: state.canShuffle,
            canRepeat: state.canRepeat,
        )
        if trackChanged {
            clearAwaitingTrackSwitch()
        }

        // Sync position anchor on state changes. Every device that plays is a remote one, and
        // position_ms is the position at timestamp_ms, which can be minutes old.
        if let posMs = Self.playbackMilliseconds(state.positionMs) {
            if trackChanged {
                clearPendingSeek()
                if prevTrackUri != nil, prevDurationMs > 0 {
                    let prevFrac = prevPositionMs / prevDurationMs
                    let newDur = Double(reportedDurationMs ?? 0)
                    let newFrac = newDur > 0 ? Double(posMs) / newDur : 0
                    emitSeekRewind(fromFraction: prevFrac, toFraction: newFrac)
                }
            }
            let anchor = positionAnchor(forPosition: state.positionMs, takenAt: state.timestampMs)
            let now = Self.positionClockNow()
            var shouldApplyAnchor = true
            var wasConfirmingSeek = false
            if !trackChanged, let target = pendingSeekTargetMs, pendingSeekTrackUri == state.trackUri {
                let age = max(0, now - pendingSeekSetAt)
                let reportedNowMs = state.isPlaying
                    ? Double(posMs) + max(0, now - anchor.time) * 1000.0
                    : Double(posMs)
                let expectedMs = positionRuns
                    ? Double(target) + age * 1000.0
                    : Double(target)
                let distToExpected = abs(reportedNowMs - expectedMs)
                let distToFrom = pendingSeekFromMs.map { from -> Double in
                    let expectedFrom = positionRuns ? Double(from) + age * 1000.0 : Double(from)
                    return abs(reportedNowMs - expectedFrom)
                }
                let isCloserToOldPosition = age < 1.8 && distToFrom != nil && (distToFrom! + 80.0 < distToExpected)
                let isSmallBackwardSeekLag = age < 1.2
                    && state.isPlaying
                    && reportedNowMs < expectedMs - 120.0
                    && (expectedMs - reportedNowMs) <= 900.0
                if age >= 2.0 || (distToExpected <= 1500.0 && !isCloserToOldPosition && !isSmallBackwardSeekLag) {
                    clearPendingSeek()
                    wasConfirmingSeek = true
                } else {
                    shouldApplyAnchor = false
                    debugLog("PlaybackViewModel", "Ignoring stale position echo \(posMs)ms while seeking to \(target)ms (age=\(String(format: "%.2f", age))s)")
                }
            }
            if shouldApplyAnchor {
                // Absorb small cluster-latency echoes when pausing so synced lyrics and scrubbers
                // freeze right where your eye was instead of snapping back 100-500ms.
                let isPauseLatencyJitter = wasPlaying
                    && !state.isPlaying
                    && !trackChanged
                    && pendingSeekTargetMs == nil
                    && prevPositionMs >= Double(posMs)
                    && (prevPositionMs - Double(posMs)) <= 600.0
                if isPauseLatencyJitter {
                    anchorPosition(UInt32(max(0, prevPositionMs.rounded())))
                } else {
                    let newLiveMs = state.isPlaying
                        ? Double(posMs) + max(0, now - anchor.time) * 1000.0
                        : Double(posMs)
                    let deltaMs = newLiveMs - prevPositionMs
                    let activeDurMs = Double(displayedDurationMs ?? trackDurationMs)
                    if !trackChanged, prevTrackUri != nil, prevDurationMs > 0, activeDurMs > 0 {
                        let minDeltaForGlide = wasConfirmingSeek ? 500.0 : 250.0
                        if abs(deltaMs) >= minDeltaForGlide {
                            let prevFrac = prevPositionMs / prevDurationMs
                            let currentDisplayFrac = seekRewindEvent?.fraction(
                                at: CACurrentMediaTime(),
                                liveFraction: prevFrac,
                            ) ?? prevFrac
                            let glideDuration = min(0.36, max(0.24, 0.22 + abs(deltaMs) / 10_000.0))
                            emitSeekTransition(
                                fromFraction: currentDisplayFrac,
                                toFraction: newLiveMs / activeDurMs,
                                duration: glideDuration,
                                tracksLiveFraction: true,
                            )
                        }
                    }
                    debugLog("PlaybackViewModel", "Position anchor: \(positionAnchorMs) -> \(posMs)\(anchor.logSuffix)")
                    anchorPosition(posMs, at: anchor.time)
                }
            }
        } else {
            debugLog("PlaybackViewModel", "Ignoring out-of-range playback position: \(state.positionMs)ms")
        }

        // The anchor moved, so Control Center has to move with it: it runs on from the last
        // elapsed time published, and a seek on another device changes no rate and no track.
        if trackChanged {
            updateNowPlayingInfo()
        } else {
            updateNowPlayingPosition()
        }
    }

    // MARK: - Position Tracking

    /// Narrows milliseconds from a Connect snapshot without trapping on malformed state.
    ///
    /// Positions and durations enter Swift as `Int64`, while the player and UI use
    /// `UInt32`. Spotify has produced a remote snapshot whose position was the current Unix
    /// time in milliseconds; a direct `UInt32` conversion traps on that value. Keeping the
    /// conversion exact lets the caller ignore a bad measurement and preserve its last
    /// usable anchor.
    nonisolated static func playbackMilliseconds(_ milliseconds: Int64) -> UInt32? {
        UInt32(exactly: milliseconds)
    }

    // Anchor-based position tracking, timed by positionClockNow()
    // UI reads interpolatedPositionMs (computed)
    private var positionAnchorMs: UInt32 = 0
    private var positionAnchorTime: Double = PlaybackViewModel.positionClockNow()
    /// Bumped whenever the playback anchor or seek position changes so popovers (e.g. menu bar)
    /// update live even while paused.
    private(set) var positionRevision: UInt64 = 0
    /// True briefly between an unknown-URI skip command (which optimistically rewinds the slider to 0)
    /// and the authoritative cluster state, so outgoing lyrics freeze instead of jumping to line 0.
    private(set) var isAwaitingTrackSwitch = false
    @ObservationIgnored private var awaitingTrackSwitchGeneration: UInt64 = 0
    private var pendingSeekFromMs: UInt32?
    private var pendingSeekTargetMs: UInt32?
    private var pendingSeekSetAt: Double = 0
    private var pendingSeekTrackUri: String?

    /// Now, in seconds, on the clock that every anchor time is read from and compared with.
    ///
    /// It has to count the time the Mac sleeps, as the wall clock does: a report's age is
    /// wall-clock time (`positionAnchor(forPosition:takenAt:)`), and another device plays on
    /// while this Mac sleeps. On Darwin, `CLOCK_MONOTONIC` is the wall-clock time since boot.
    nonisolated static func positionClockNow() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    /// When the anchor was last written by a transport command rather than by a
    /// measurement, and so is a promise about where playback is *going*. Cleared by the
    /// next authoritative anchor, which is what "the command landed" looks like from here.
    private var optimisticAnchorTime: Double?

    /// Re-anchors the displayed position: `positionMs` is where playback is, `time` is the
    /// moment it was there.
    ///
    /// The pair is one fact, written only here, so every caller caps the position at the track
    /// length the same way.
    ///
    /// `time` defaults to now. A caller holding a snapshot that was true *earlier* — a
    /// cluster state carrying a timestamp — passes that moment instead, so
    /// interpolation accounts for the delay rather than restarting the clock.
    ///
    /// `optimistic` marks the anchors that transport commands write ahead of playback, to
    /// keep scrubbing and skipping responsive. Those are promises rather than
    /// measurements, and `withdraw` has to know the difference — so every other caller, all
    /// of which anchor something measured, clears the mark by writing.
    private func anchorPosition(
        _ positionMs: UInt32,
        at time: Double = PlaybackViewModel.positionClockNow(),
        optimistic: Bool = false,
    ) {
        positionAnchorMs = positionMs
        positionAnchorTime = time
        optimisticAnchorTime = optimistic ? Self.positionClockNow() : nil
        if !optimistic {
            clearAwaitingTrackSwitch()
        }
        positionRevision &+= 1
    }

    /// Restarts interpolation at the position already held, without claiming to have
    /// measured it.
    ///
    /// Resume is the only caller: it moves neither the position nor its truth, just the
    /// clock. Going through `anchorPosition` instead would re-assign the position to
    /// itself and, worse, clear the optimistic mark — telling `withdraw` that a seek made
    /// while paused had been confirmed, when resuming confirms nothing.
    private func restartPositionClock() {
        positionAnchorTime = Self.positionClockNow()
    }

    /// Pins the position where the clock had got to, before something that stops it, such as
    /// `isPlaying` turning false. Afterwards the display would fall back to the last anchor;
    /// see `positionRuns`.
    private func freezePositionClock() {
        anchorPosition(interpolatedPositionMs)
    }

    /// Computed position using anchor interpolation - UI should bind to this
    /// Read by the bar's TimelineView on each tick
    var interpolatedPositionMs: UInt32 {
        if let ov = screenshotOverride {
            return ov.positionMs
        }
        if activeSource == .local {
            return LocalAudioEngine.shared.currentPositionMs
        }
        if shown == nil, let restored = SoloistEngine.shared.restoredTrack {
            return clampedToTrack(restored.positionMs)
        }
        guard positionRuns else { return clampedToTrack(positionAnchorMs) }
        let elapsed = Self.positionClockNow() - positionAnchorTime
        let elapsedMs = UInt32(max(0, min(elapsed * 1000, Double(UInt32.max - 1))))
        return clampedToTrack(positionAnchorMs.addingReportingOverflow(elapsedMs).partialValue)
    }

    /// Where to start the anchor clock for a snapshot, and what to say about it in the log.
    private struct PositionAnchor {
        let time: Double
        /// Trails the caller's own log line, which names the source. Empty when the snapshot
        /// carried no timestamp and there was nothing to compensate for.
        let logSuffix: String
    }

    /// Works out the anchor time for a position that was true at `timestampMs`.
    ///
    /// A snapshot carries a position and the moment it was measured, so the anchor is
    /// back-dated by the time since — otherwise interpolation reports a stale position as
    /// the current one. That is the ordinary case, and it is what keeps the progress bar in
    /// step with a remote device that Spotify last reported on some seconds ago.
    ///
    /// The compensation is **discarded** when it would carry the position past the end of
    /// the track. A snapshot that stale cannot describe what is playing now, and back-dating
    /// by it parks the bar at the track end, where it reads as broken rather than as behind.
    /// Anchoring at the raw position instead shows something genuinely measured, merely out
    /// of date, and the next update corrects it. Clamping the compensation to land exactly
    /// on the track end was considered and rejected: `clampedToTrack` already bounds the
    /// display, so it looks identical to no guard at all — it tidies the arithmetic without
    /// changing what the user sees.
    ///
    /// The bound reads `trackDurationMs` rather than taking a duration, so it is by
    /// construction the same length the display clamps against; its caller refreshes it from
    /// the same snapshot before anchoring. Cluster updates forward `player_state.timestamp`
    /// unchanged, so it can be minutes old.
    private func positionAnchor(forPosition positionMs: Int64, takenAt timestampMs: Int64) -> PositionAnchor {
        let now = Self.positionClockNow()
        guard timestampMs > 0 else { return PositionAnchor(time: now, logSuffix: "") }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let elapsedMs = max(0, nowMs - timestampMs)
        let overshootsTrack = trackDurationMs > 0
            && positionMs + elapsedMs > Int64(trackDurationMs)

        guard !overshootsTrack else {
            return PositionAnchor(
                time: now,
                logSuffix: " (timestamp was \(elapsedMs)ms ago, stale — ignoring compensation)",
            )
        }

        return PositionAnchor(
            time: now - Double(elapsedMs) / 1000.0,
            logSuffix: " (timestamp was \(elapsedMs)ms ago)",
        )
    }

    /// Caps a position at the track length, leaving it untouched while no length is known.
    ///
    /// The unknown case is what makes a track change safe; see `ShownPlayback.durationMs`.
    private func clampedToTrack(_ positionMs: UInt32) -> UInt32 {
        trackDurationMs > 0 ? min(positionMs, trackDurationMs) : positionMs
    }

    // MARK: - Favorite Management

    /// Toggles the current track's favorite status, for the now-playing bar's heart and the Like
    /// menu item (⌘L), which works without the bar.
    func toggleCurrentTrackFavorite() async {
        guard !isPlayingLocal else { return }
        guard let trackId = currentTrackId, let trackService else { return }

        do {
            try await trackService.toggleFavorite(trackId: trackId)
        } catch {
            errorMessage = String(localized: "error.update_favorite \(error.localizedDescription)")
        }
    }

    // MARK: - Volume

    /// Throttles cloud volume syncs so audio tracks continuously while dragging (not only on
    /// release), always sending the latest value at the end of a drag.
    private func sendRemoteVolumeImmediately(deviceId: String, volume: Double) {
        guard isInitialized, !deviceId.isEmpty, let from = commandSource else { return }
        cancelVolumeRamp()
        let percent = Int((volume * 100).rounded())
        volumeSyncTask?.cancel()
        volumeSyncTask = Task {
            try? await SpclientAPI().setVolume(
                percent: percent,
                from: from,
                to: deviceId,
            )
        }
    }

    private func setupVolumeSubscription() {
        volumeSubscription = volumeSubject
            .throttle(for: .milliseconds(55), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] update in
                self?.sendRemoteVolumeImmediately(deviceId: update.deviceId, volume: update.volume)
            }
    }
}
