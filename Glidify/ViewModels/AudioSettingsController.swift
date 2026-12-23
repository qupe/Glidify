//
//  AudioSettingsController.swift
//  Glidify
//
//  Persisted audio FX preferences (Crossfade, Normalize volume, 6-band EQ,
//  Spotify-compatible built-in presets, custom user presets, preamp gain,
//  and real-time Pitch shift) driving AudioFXEngine and smooth crossfade.
//

import Foundation
import Observation

@MainActor
@Observable
final class AudioSettingsController {
    static let shared = AudioSettingsController()

    struct CustomEQPreset: Identifiable, Codable, Equatable {
        let id: UUID
        var name: String
        var bandsDb: [Double]
        var preampDb: Double
    }

    enum EQPreset: String, CaseIterable, Identifiable {
        case flat
        case acoustic
        case bassBooster
        case bassReducer
        case classical
        case dance
        case deep
        case electronic
        case hipHop
        case jazz
        case latin
        case loudness
        case lounge
        case piano
        case pop
        case rnb
        case rock
        case smallSpeakers
        case spokenWord
        case trebleBooster
        case trebleReducer
        case vocalBooster
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .flat: "Flat"
            case .acoustic: "Acoustic"
            case .bassBooster: "Bass Booster"
            case .bassReducer: "Bass Reducer"
            case .classical: "Classical"
            case .dance: "Dance"
            case .deep: "Deep"
            case .electronic: "Electronic"
            case .hipHop: "Hip-Hop"
            case .jazz: "Jazz"
            case .latin: "Latin"
            case .loudness: "Loudness"
            case .lounge: "Lounge"
            case .piano: "Piano"
            case .pop: "Pop"
            case .rnb: "R&B"
            case .rock: "Rock"
            case .smallSpeakers: "Small Speakers"
            case .spokenWord: "Spoken Word"
            case .trebleBooster: "Treble Booster"
            case .trebleReducer: "Treble Reducer"
            case .vocalBooster: "Vocal Booster"
            case .custom: "Custom"
            }
        }

        /// 6-band EQ presets tuned for Glidify's RBJ biquad filter layout
        /// displayed at [60, 150, 400, 1k, 2.4k, 15k] Hz.
        var bandsDb: [Double]? {
            switch self {
            case .flat: [0, 0, 0, 0, 0, 0]
            case .acoustic: [3.5, 2.0, 1.0, 1.5, 2.5, 2.0]
            case .bassBooster: [6.5, 4.5, 1.5, 0, 0, 0]
            case .bassReducer: [-6.5, -4.5, -1.5, 0, 0, 0]
            case .classical: [3.0, 2.0, 0.5, 0, -1.0, 2.5]
            case .dance: [5.5, 3.5, 0, -0.5, 2.0, 4.0]
            case .deep: [6.5, 3.5, 1.0, 0, -2.5, -4.0]
            case .electronic: [5.0, 3.0, -1.0, 0.5, 2.5, 4.5]
            case .hipHop: [6.0, 4.0, 0.5, 1.0, -0.5, 2.5]
            case .jazz: [3.0, 2.0, 0.5, 1.5, 1.5, 2.5]
            case .latin: [4.5, 2.0, 0, -0.5, 2.0, 4.0]
            case .loudness: [6.0, 3.0, -0.5, 0, -1.5, 4.5]
            case .lounge: [-2.0, 0.5, 2.0, 2.5, 0.5, -1.0]
            case .piano: [2.5, 1.0, -0.5, 1.5, 2.5, 2.0]
            case .pop: [-1.0, 1.0, 3.0, 3.0, 1.0, -1.0]
            case .rnb: [4.5, 4.0, 1.0, -1.0, 1.5, 3.0]
            case .rock: [4.5, 2.5, 0, -0.5, 2.0, 4.0]
            case .smallSpeakers: [5.0, 3.5, 1.5, 0, -1.0, -2.5]
            case .spokenWord: [-3.5, -1.5, 2.5, 4.0, 2.5, -0.5]
            case .trebleBooster: [0, 0, 0, 1.5, 4.0, 6.5]
            case .trebleReducer: [0, 0, 0, -1.5, -4.0, -6.5]
            case .vocalBooster: [-2.0, -2.5, 2.0, 4.5, 3.0, -1.0]
            case .custom: nil
            }
        }

        static var menuCases: [EQPreset] {
            allCases.filter { $0 != .custom }
        }
    }

    private enum Keys {
        static let crossfadeEnabled = "audioFX.crossfadeEnabled"
        static let crossfadeDuration = "audioFX.crossfadeDuration"
        static let normalizeEnabled = "audioFX.normalizeEnabled"
        static let eqEnabled = "audioFX.eqEnabled"
        static let eqPreampDb = "audioFX.eqPreampDb"
        static let eqBandsDb = "audioFX.eqBandsDb"
        static let eqPreset = "audioFX.eqPreset"
        static let customPresets = "audioFX.customPresets"
        static let activeCustomPresetId = "audioFX.activeCustomPresetId"
        static let pitchSemitones = "audioFX.pitchSemitones"
    }

    var crossfadeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(crossfadeEnabled, forKey: Keys.crossfadeEnabled)
            syncCrossfadeLoop()
        }
    }

    var crossfadeDuration: Double {
        didSet {
            let clamped = min(max(crossfadeDuration, 1), 12)
            if clamped != crossfadeDuration { crossfadeDuration = clamped; return }
            UserDefaults.standard.set(crossfadeDuration, forKey: Keys.crossfadeDuration)
        }
    }

    var normalizeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(normalizeEnabled, forKey: Keys.normalizeEnabled)
            pushToEngine()
        }
    }

    var eqEnabled: Bool {
        didSet {
            UserDefaults.standard.set(eqEnabled, forKey: Keys.eqEnabled)
            pushToEngine()
        }
    }

    var eqPreampDb: Double {
        didSet {
            let clamped = min(max(eqPreampDb, -12), 12)
            if clamped != eqPreampDb { eqPreampDb = clamped; return }
            UserDefaults.standard.set(eqPreampDb, forKey: Keys.eqPreampDb)
            pushToEngine()
        }
    }

    var eqBandsDb: [Double] {
        didSet {
            UserDefaults.standard.set(eqBandsDb, forKey: Keys.eqBandsDb)
            pushToEngine()
        }
    }

    var eqPreset: EQPreset {
        didSet {
            UserDefaults.standard.set(eqPreset.rawValue, forKey: Keys.eqPreset)
        }
    }

    var customPresets: [CustomEQPreset] = [] {
        didSet {
            saveCustomPresets()
        }
    }

    var activeCustomPresetId: UUID? {
        didSet {
            if let activeCustomPresetId {
                UserDefaults.standard.set(activeCustomPresetId.uuidString, forKey: Keys.activeCustomPresetId)
            } else {
                UserDefaults.standard.removeObject(forKey: Keys.activeCustomPresetId)
            }
        }
    }

    var pitchSemitones: Double {
        didSet {
            let clamped = min(max(pitchSemitones, -12), 12)
            if clamped != pitchSemitones { pitchSemitones = clamped; return }
            UserDefaults.standard.set(pitchSemitones, forKey: Keys.pitchSemitones)
            pushToEngine()
        }
    }

    var activePresetDisplayName: String {
        if let id = activeCustomPresetId, let preset = customPresets.first(where: { $0.id == id }) {
            return preset.name
        }
        return eqPreset.title
    }

    var isModifiedFromFlat: Bool {
        abs(eqPreampDb) > 0.05
            || eqPreset != .flat
            || activeCustomPresetId != nil
            || eqBandsDb.contains { abs($0) > 0.05 }
    }

    private(set) var crossfadeGain: Double = 1.0
    private(set) var engineStatus: AudioFXEngine.TapStatus = .bypassed
    private var crossfadeTask: Task<Void, Never>?
    private var crossfadeArmedTrackId: String?
    private var crossfadePhase: CrossfadePhase = .idle
    private var fadeInStartDate: Date?
    private var fadeInDuration: TimeInterval = 1.5
    private var savedVolumeForWSFade: Double?
    @ObservationIgnored private var isSoloistVisualizerActive = false
    @ObservationIgnored private var isLocalVisualizerActive = false

    private enum CrossfadePhase {
        case idle
        case fadingOut
        case fadingIn
    }

    private init() {
        let defaults = UserDefaults.standard
        crossfadeEnabled = defaults.bool(forKey: Keys.crossfadeEnabled)
        let savedDur = defaults.object(forKey: Keys.crossfadeDuration) as? Double ?? 5.0
        crossfadeDuration = min(max(savedDur, 1), 12)
        normalizeEnabled = defaults.bool(forKey: Keys.normalizeEnabled)
        eqEnabled = defaults.bool(forKey: Keys.eqEnabled)
        let savedPreamp = defaults.object(forKey: Keys.eqPreampDb) as? Double ?? 0.0
        eqPreampDb = min(max(savedPreamp, -12), 12)
        let savedBands = (defaults.array(forKey: Keys.eqBandsDb) as? [Double]) ?? [0, 0, 0, 0, 0, 0]
        if savedBands.count == 6 {
            eqBandsDb = savedBands.map { min(max($0, -12), 12) }
        } else {
            eqBandsDb = [0, 0, 0, 0, 0, 0]
        }
        let loadedPresets: [CustomEQPreset] = if let data = defaults.data(forKey: Keys.customPresets),
                                                 let decoded = try? JSONDecoder().decode([CustomEQPreset].self, from: data)
        {
            decoded
        } else {
            []
        }
        customPresets = loadedPresets
        if let rawId = defaults.string(forKey: Keys.activeCustomPresetId),
           let uuid = UUID(uuidString: rawId),
           loadedPresets.contains(where: { $0.id == uuid })
        {
            activeCustomPresetId = uuid
        }
        let savedPreset = defaults.string(forKey: Keys.eqPreset).flatMap(EQPreset.init(rawValue:))
        eqPreset = savedPreset ?? .flat
        let savedPitch = defaults.object(forKey: Keys.pitchSemitones) as? Double ?? 0.0
        pitchSemitones = min(max(savedPitch, -12), 12)
        AudioFXEngine.shared.onStatusChange = { [weak self] next in
            self?.engineStatus = next
        }
        engineStatus = AudioFXEngine.shared.status
    }

    func applyPreset(_ preset: EQPreset) {
        activeCustomPresetId = nil
        eqPreset = preset
        if let bands = preset.bandsDb {
            eqBandsDb = bands
        }
    }

    func applyCustomPreset(_ preset: CustomEQPreset) {
        activeCustomPresetId = preset.id
        eqPreset = .custom
        eqPreampDb = min(max(preset.preampDb, -12), 12)
        if preset.bandsDb.count == 6 {
            eqBandsDb = preset.bandsDb.map { min(max($0, -12), 12) }
        }
    }

    @discardableResult
    func saveCustomPreset(name: String) -> CustomEQPreset? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let existingIdx = customPresets.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            var updated = customPresets[existingIdx]
            updated.name = trimmed
            updated.bandsDb = eqBandsDb
            updated.preampDb = eqPreampDb
            customPresets[existingIdx] = updated
            activeCustomPresetId = updated.id
            eqPreset = .custom
            return updated
        }
        let created = CustomEQPreset(id: UUID(), name: trimmed, bandsDb: eqBandsDb, preampDb: eqPreampDb)
        customPresets.append(created)
        activeCustomPresetId = created.id
        eqPreset = .custom
        return created
    }

    func deleteCustomPreset(id: UUID) {
        customPresets.removeAll { $0.id == id }
        if activeCustomPresetId == id {
            activeCustomPresetId = nil
            eqPreset = Self.matchingPreset(for: eqBandsDb)
        }
    }

    func setBand(_ index: Int, db: Double) {
        guard eqBandsDb.indices.contains(index) else { return }
        let clamped = min(max(db, -12), 12)
        if abs(eqBandsDb[index] - clamped) < 0.001 { return }
        var copy = eqBandsDb
        copy[index] = clamped
        eqBandsDb = copy
        activeCustomPresetId = nil
        eqPreset = Self.matchingPreset(for: copy)
    }

    func resetEQ() {
        activeCustomPresetId = nil
        eqPreampDb = 0
        eqPreset = .flat
        eqBandsDb = [0, 0, 0, 0, 0, 0]
    }

    func resetPitch() {
        pitchSemitones = 0
    }

    func setVisualizerDemand(soloist: Bool, local: Bool) {
        guard soloist != isSoloistVisualizerActive || local != isLocalVisualizerActive else { return }
        isSoloistVisualizerActive = soloist
        isLocalVisualizerActive = local
        SpectrumAnalyzer.shared.setActive(soloist || local)
        LocalAudioEngine.shared.setVisualizerTapEnabled(local)
        pushToEngine()
    }

    func pushToEngine() {
        let engine = SoloistEngine.shared
        let params = AudioFXParameters(
            eqEnabled: eqEnabled,
            preampDb: eqPreampDb,
            bandsDb: eqBandsDb,
            normalizeEnabled: normalizeEnabled,
            pitchSemitones: pitchSemitones,
            crossfadeGain: crossfadeGain,
            visualizerActive: isSoloistVisualizerActive,
        )
        AudioFXEngine.shared.update(
            parameters: params,
            soloistPID: engine.runningProcessIdentifier,
            outputDeviceUID: engine.outputDevice,
        )
        LocalAudioEngine.shared.applyAudioFX(
            eqEnabled: eqEnabled,
            preampDb: eqPreampDb,
            bandsDb: eqBandsDb,
            pitchSemitones: pitchSemitones,
        )
        syncCrossfadeLoop()
    }

    func restoreVolumeBeforePlaybackIfNeeded() {
        guard crossfadePhase != .fadingIn, let restore = savedVolumeForWSFade else { return }
        savedVolumeForWSFade = nil
        crossfadeGain = 1.0
        crossfadePhase = .idle
        let vm = PlaybackViewModel.shared
        if !vm.sliderRefused {
            vm.setVolumeFromSlider(restore, force: true, remoteSync: true, isSleepFade: true)
        }
        pushToEngine()
    }

    private func saveCustomPresets() {
        guard let data = try? JSONEncoder().encode(customPresets) else { return }
        UserDefaults.standard.set(data, forKey: Keys.customPresets)
    }

    private static func matchingPreset(for bands: [Double]) -> EQPreset {
        for preset in EQPreset.menuCases {
            if let ref = preset.bandsDb,
               zip(ref, bands).allSatisfy({ abs($0 - $1) < 0.25 })
            {
                return preset
            }
        }
        return .custom
    }

    // MARK: - Smooth Track-Transition Crossfade

    private func syncCrossfadeLoop() {
        if crossfadeEnabled {
            guard crossfadeTask == nil else { return }
            crossfadeTask = Task { @MainActor [weak self] in
                while let self, !Task.isCancelled, self.crossfadeEnabled {
                    self.tickCrossfade()
                    let ms = self.crossfadePhase == .idle ? 250 : 50
                    try? await Task.sleep(for: .milliseconds(ms))
                }
            }
        } else {
            crossfadeTask?.cancel()
            crossfadeTask = nil
            if crossfadeGain < 0.999 || savedVolumeForWSFade != nil {
                crossfadeGain = 1.0
                crossfadePhase = .idle
                if let restore = savedVolumeForWSFade {
                    savedVolumeForWSFade = nil
                    let vm = PlaybackViewModel.shared
                    if !vm.sliderRefused {
                        vm.setVolumeFromSlider(restore, force: true, remoteSync: true, isSleepFade: true)
                    }
                }
                pushToEngine()
            }
        }
    }

    private func tickCrossfade() {
        let vm = PlaybackViewModel.shared
        guard vm.isPlaying,
              !SleepTimerController.shared.isActive,
              vm.repeatMode != .track,
              let durationMs = vm.displayedDurationMs,
              durationMs > UInt32(crossfadeDuration * 1500)
        else {
            if crossfadePhase != .idle {
                resetCrossfadeGain()
            }
            return
        }

        let trackId = vm.currentTrackId
        if let armed = crossfadeArmedTrackId, trackId != armed, crossfadePhase == .fadingOut {
            crossfadeArmedTrackId = trackId
            crossfadePhase = .fadingIn
            fadeInStartDate = Date()
            fadeInDuration = min(crossfadeDuration * 0.55, 2.5)
        } else if crossfadeArmedTrackId != trackId && crossfadePhase == .idle {
            crossfadeArmedTrackId = trackId
        }

        let posMs = Double(vm.interpolatedPositionMs)
        let remSec = max(0, (Double(durationMs) - posMs) / 1000.0)

        switch crossfadePhase {
        case .idle:
            if remSec <= crossfadeDuration, remSec > 0.25, vm.hasNext {
                crossfadeArmedTrackId = trackId
                crossfadePhase = .fadingOut
                if !AudioFXEngine.shared.isTapActive, savedVolumeForWSFade == nil {
                    savedVolumeForWSFade = vm.sliderVolume
                }
                applyCrossfadeLevel(pow(min(1, remSec / crossfadeDuration), 1.4))
            }

        case .fadingOut:
            if remSec <= 0.35 {
                applyCrossfadeLevel(0.05)
                crossfadePhase = .fadingIn
                fadeInStartDate = Date()
                fadeInDuration = min(crossfadeDuration * 0.55, 2.5)
                vm.next()
            } else if remSec > crossfadeDuration + 1.0 {
                resetCrossfadeGain()
            } else {
                applyCrossfadeLevel(pow(min(1, remSec / crossfadeDuration), 1.4))
            }

        case .fadingIn:
            guard let start = fadeInStartDate else {
                resetCrossfadeGain()
                return
            }
            let elapsed = Date().timeIntervalSince(start)
            if elapsed >= fadeInDuration {
                resetCrossfadeGain()
            } else {
                let ratio = min(1, max(0, elapsed / fadeInDuration))
                applyCrossfadeLevel(pow(ratio, 0.75))
            }
        }
    }

    private func applyCrossfadeLevel(_ factor: Double) {
        let clamped = min(1, max(0.04, factor))
        crossfadeGain = clamped
        if AudioFXEngine.shared.isTapActive {
            pushToEngine()
        } else if let base = savedVolumeForWSFade, !PlaybackViewModel.shared.sliderRefused {
            PlaybackViewModel.shared.setVolumeFromSlider(base * clamped, force: false, remoteSync: false, isSleepFade: true)
        }
    }

    private func resetCrossfadeGain() {
        crossfadePhase = .idle
        fadeInStartDate = nil
        crossfadeGain = 1.0
        if let restore = savedVolumeForWSFade {
            savedVolumeForWSFade = nil
            if !PlaybackViewModel.shared.sliderRefused {
                PlaybackViewModel.shared.setVolumeFromSlider(restore, force: true, remoteSync: true, isSleepFade: true)
            }
        }
        pushToEngine()
    }
}
