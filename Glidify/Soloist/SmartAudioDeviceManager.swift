//
//  SmartAudioDeviceManager.swift
//  Glidify
//
//  Smart Mac audio-output behavior:
//  - Auto-pause when Bluetooth, USB, or wired 3.5mm headphones disconnect.
//  - Remember and restore volume separately per CoreAudio output device UID.
//  - Cycle local Mac audio output devices for a quick global hotkey.
//

import CoreAudio
import Foundation
import Observation

// MARK: - Preferences

@MainActor
@Observable
final class SmartAudioPreferences {
    static let shared = SmartAudioPreferences()

    private enum Keys {
        static let autoPause = "audio.autoPauseOnDisconnect.v1"
        static let perOutputVolume = "audio.rememberPerOutputVolume.v1"
        static let savedVolumes = "audio.savedVolumesByUID.v1"
        static let playOnSingleClick = "playback.playOnSingleClick.v1"
    }

    var playOnSingleClick: Bool {
        didSet {
            guard playOnSingleClick != oldValue else { return }
            UserDefaults.standard.set(playOnSingleClick, forKey: Keys.playOnSingleClick)
        }
    }

    var autoPauseOnDisconnect: Bool {
        didSet {
            guard autoPauseOnDisconnect != oldValue else { return }
            UserDefaults.standard.set(autoPauseOnDisconnect, forKey: Keys.autoPause)
        }
    }

    var rememberPerOutputVolume: Bool {
        didSet {
            guard rememberPerOutputVolume != oldValue else { return }
            UserDefaults.standard.set(rememberPerOutputVolume, forKey: Keys.perOutputVolume)
        }
    }

    private(set) var savedVolumesByUID: [String: Double]
    @ObservationIgnored private var persistTask: Task<Void, Never>?

    private init() {
        let defaults = UserDefaults.standard
        playOnSingleClick = defaults.object(forKey: Keys.playOnSingleClick) as? Bool ?? true
        autoPauseOnDisconnect = defaults.object(forKey: Keys.autoPause) as? Bool ?? true
        rememberPerOutputVolume = defaults.object(forKey: Keys.perOutputVolume) as? Bool ?? true
        if let data = defaults.data(forKey: Keys.savedVolumes),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data)
        {
            savedVolumesByUID = decoded
        } else {
            savedVolumesByUID = [:]
        }
    }

    func savedVolume(for uid: String) -> Double? {
        savedVolumesByUID[uid]
    }

    func recordVolume(_ volume: Double, for uid: String, immediate: Bool = false) {
        guard rememberPerOutputVolume, !uid.isEmpty else { return }
        let clamped = min(1.0, max(0.0, volume))
        if let existing = savedVolumesByUID[uid], abs(existing - clamped) < 0.005 {
            return
        }
        savedVolumesByUID[uid] = clamped
        if immediate {
            persistTask?.cancel()
            persistTask = nil
            persist()
        } else {
            persistTask?.cancel()
            persistTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                self?.persist()
            }
        }
    }

    func clearSavedVolumes() {
        persistTask?.cancel()
        persistTask = nil
        savedVolumesByUID.removeAll()
        UserDefaults.standard.removeObject(forKey: Keys.savedVolumes)
    }

    private func persist() {
        if savedVolumesByUID.isEmpty {
            UserDefaults.standard.removeObject(forKey: Keys.savedVolumes)
        } else if let data = try? JSONEncoder().encode(savedVolumesByUID) {
            UserDefaults.standard.set(data, forKey: Keys.savedVolumes)
        }
    }
}

// MARK: - CoreAudio Smart Device Controller

@MainActor
@Observable
final class SmartAudioDeviceManager {
    static let shared = SmartAudioDeviceManager()

    private(set) var activeOutputUID: String?
    private(set) var activeOutputName: String?

    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var isApplyingVolume = false
    @ObservationIgnored private var previousDefaultID: AudioObjectID = kAudioObjectUnknown
    @ObservationIgnored private var previousDefaultUID: String?
    @ObservationIgnored private var previousTransport: UInt32 = 0
    @ObservationIgnored private var previousDataSource: UInt32 = 0
    @ObservationIgnored private var previousConnectedUIDs: Set<String> = []
    @ObservationIgnored private var watchedDataSourceDeviceID: AudioObjectID = kAudioObjectUnknown
    @ObservationIgnored private var dataSourceListenerBlock: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var soloOutputObservation: Task<Void, Never>?

    private static let internalSpeakerSource: UInt32 = 0x6973_706B // 'ispk'
    private static let headphonesSource: UInt32 = 0x6864_706E // 'hdpn'

    private init() {}

    func start() {
        guard !isStarted, !GlidifyApp.hostsUnitTests else { return }
        isStarted = true

        // Snapshot current hardware state before registering listeners.
        let snapshot = Self.readHardwareSnapshot()
        previousDefaultID = snapshot.defaultID
        previousDefaultUID = snapshot.defaultUID
        previousTransport = snapshot.transportType
        previousDataSource = snapshot.dataSource
        previousConnectedUIDs = snapshot.connectedUIDs
        activeOutputUID = SoloistEngine.shared.outputDevice ?? snapshot.defaultUID
        activeOutputName = Self.resolveActiveName(uid: activeOutputUID, fallbackName: snapshot.defaultName)

        attachDataSourceListenerIfNeeded(deviceID: snapshot.defaultID)

        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
                MainActor.assumeIsolated {
                    SmartAudioDeviceManager.shared.handleHardwareChange(reason: selector)
                }
            }
        }

        // Also react when the user picks a different explicit Soloist output device.
        soloOutputObservation = Task { [weak self] in
            var lastPinned = SoloistEngine.shared.outputDevice
            for await pinned in glidifyObserve({ SoloistEngine.shared.outputDevice }).dropFirst() {
                guard let self else { return }
                let oldEffective = lastPinned ?? self.previousDefaultUID
                lastPinned = pinned
                let newEffective = pinned ?? self.previousDefaultUID
                if oldEffective != newEffective {
                    self.handleEffectiveOutputSwitch(from: oldEffective, to: newEffective, fallbackName: nil)
                }
            }
        }
    }

    func recordVolumeIfApplicable(_ volume: Double, immediate: Bool = false) {
        guard !isApplyingVolume,
              PlayerModel.shared.isPlayingHere,
              let uid = effectiveOutputUID,
              !uid.isEmpty
        else { return }
        SmartAudioPreferences.shared.recordVolume(volume, for: uid, immediate: immediate)
    }

    var effectiveOutputUID: String? {
        SoloistEngine.shared.outputDevice ?? previousDefaultUID
    }

    /// Cycles Mac's local audio outputs (`AudioOutputs.shared.devices`).
    /// Moves the system default output directly when Soloist follows the system output (instant, zero restart),
    /// or switches Soloist's pinned device if one is explicitly configured.
    func cycleLocalAudioOutput() async -> String? {
        let outputs = AudioOutputs.shared.devices
        guard outputs.count >= 2 else { return outputs.first?.name }

        let currentUID = effectiveOutputUID
        let currentIndex = outputs.firstIndex(where: { $0.uid == currentUID }) ?? -1
        let next = outputs[(currentIndex + 1) % outputs.count]

        if SoloistEngine.shared.outputDevice != nil {
            await SoloistEngine.shared.chooseOutput(next.uid)
            debugLog("SmartAudio", "Cycled Soloist output to \(next.name)")
            return next.name
        }

        if AudioOutputs.setSystemDefaultOutput(uid: next.uid) {
            debugLog("SmartAudio", "Cycled system default output to \(next.name)")
            return next.name
        }

        await SoloistEngine.shared.chooseOutput(next.uid)
        return next.name
    }

    // MARK: - CoreAudio Events

    private func handleHardwareChange(reason: AudioObjectPropertySelector) {
        let next = Self.readHardwareSnapshot()
        let oldDefaultUID = previousDefaultUID
        let oldTransport = previousTransport
        let oldDataSource = previousDataSource
        let oldConnected = previousConnectedUIDs
        let oldEffective = SoloistEngine.shared.outputDevice ?? oldDefaultUID

        let disconnectedUIDs = oldConnected.subtracting(next.connectedUIDs)
        let pinnedUID = SoloistEngine.shared.outputDevice

        let pinnedDisconnected = pinnedUID.map { disconnectedUIDs.contains($0) } ?? false
        let defaultDisconnected = oldDefaultUID.map { disconnectedUIDs.contains($0) } ?? false
        let wiredJackUnplugged = (oldDefaultUID == next.defaultUID)
            && oldDataSource == Self.headphonesSource
            && next.dataSource == Self.internalSpeakerSource
        let switchedFromHeadphonesToSpeaker = (oldDefaultUID != next.defaultUID)
            && next.transportType == kAudioDeviceTransportTypeBuiltIn
            && (oldTransport == kAudioDeviceTransportTypeBluetooth
                || oldTransport == kAudioDeviceTransportTypeBluetoothLE
                || oldTransport == kAudioDeviceTransportTypeUSB)
            && defaultDisconnected

        previousDefaultID = next.defaultID
        previousDefaultUID = next.defaultUID
        previousTransport = next.transportType
        previousDataSource = next.dataSource
        previousConnectedUIDs = next.connectedUIDs
        attachDataSourceListenerIfNeeded(deviceID: next.defaultID)

        if SmartAudioPreferences.shared.autoPauseOnDisconnect,
           PlayerModel.shared.isPlayingHere,
           PlaybackViewModel.shared.isPlaying,
           (pinnedDisconnected || defaultDisconnected || wiredJackUnplugged || switchedFromHeadphonesToSpeaker)
        {
            debugLog(
                "SmartAudio",
                "Auto-pausing (reason=\(reason), pinnedDisc=\(pinnedDisconnected), defaultDisc=\(defaultDisconnected), jackUnplug=\(wiredJackUnplugged))",
            )
            PlaybackViewModel.shared.pause()
        }

        let newEffective = SoloistEngine.shared.outputDevice ?? next.defaultUID
        if oldEffective != newEffective {
            handleEffectiveOutputSwitch(from: oldEffective, to: newEffective, fallbackName: next.defaultName)
        } else {
            activeOutputUID = newEffective
            activeOutputName = Self.resolveActiveName(uid: newEffective, fallbackName: next.defaultName)
        }
    }

    private func handleEffectiveOutputSwitch(from oldUID: String?, to newUID: String?, fallbackName: String?) {
        let prefs = SmartAudioPreferences.shared
        let playback = PlaybackViewModel.shared

        if let oldUID, !oldUID.isEmpty,
           prefs.rememberPerOutputVolume,
           PlayerModel.shared.isPlayingHere,
           !SleepTimerController.shared.isFadingOut
        {
            prefs.recordVolume(playback.sliderVolume, for: oldUID, immediate: true)
        }

        activeOutputUID = newUID
        activeOutputName = Self.resolveActiveName(uid: newUID, fallbackName: fallbackName)

        guard let newUID, !newUID.isEmpty,
              prefs.rememberPerOutputVolume,
              PlayerModel.shared.isPlayingHere,
              !SleepTimerController.shared.isFadingOut,
              let restoredVolume = prefs.savedVolume(for: newUID)
        else { return }

        debugLog("SmartAudio", "Restoring saved volume \(Int((restoredVolume * 100).rounded()))% for output \(activeOutputName ?? newUID)")
        isApplyingVolume = true
        defer { isApplyingVolume = false }
        playback.setVolumeFromSlider(restoredVolume, force: true, remoteSync: true)
    }

    private func attachDataSourceListenerIfNeeded(deviceID: AudioObjectID) {
        if let oldBlock = dataSourceListenerBlock, watchedDataSourceDeviceID != kAudioObjectUnknown {
            var oldAddr = Self.address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
            AudioObjectRemovePropertyListenerBlock(watchedDataSourceDeviceID, &oldAddr, .main, oldBlock)
            dataSourceListenerBlock = nil
            watchedDataSourceDeviceID = kAudioObjectUnknown
        }
        guard deviceID != kAudioObjectUnknown else { return }
        var addr = Self.address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
        guard AudioObjectHasProperty(deviceID, &addr) else { return }

        let block: AudioObjectPropertyListenerBlock = { _, _ in
            MainActor.assumeIsolated {
                SmartAudioDeviceManager.shared.handleHardwareChange(reason: kAudioDevicePropertyDataSource)
            }
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, .main, block) == noErr {
            watchedDataSourceDeviceID = deviceID
            dataSourceListenerBlock = block
        }
    }

    // MARK: - CoreAudio Snapshot Helpers

    private struct HardwareSnapshot {
        let defaultID: AudioObjectID
        let defaultUID: String?
        let defaultName: String?
        let transportType: UInt32
        let dataSource: UInt32
        let connectedUIDs: Set<String>
    }

    private static func resolveActiveName(uid: String?, fallbackName: String?) -> String? {
        if let uid, let match = AudioOutputs.shared.devices.first(where: { $0.uid == uid }) {
            return match.name
        }
        return fallbackName ?? AudioOutputs.shared.systemOutputName
    }

    private static func readHardwareSnapshot() -> HardwareSnapshot {
        let defaultID = defaultOutputID()
        let defaultUID = defaultID == kAudioObjectUnknown ? nil : string(defaultID, kAudioDevicePropertyDeviceUID)
        let defaultName = defaultID == kAudioObjectUnknown ? nil : string(defaultID, kAudioObjectPropertyName)
        let transport = defaultID == kAudioObjectUnknown ? 0 : (value(defaultID, kAudioDevicePropertyTransportType) ?? 0)
        let dataSource = defaultID == kAudioObjectUnknown
            ? 0
            : (value(defaultID, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput) ?? 0)
        let connected = Set(AudioOutputs.shared.devices.map(\.uid))
        return HardwareSnapshot(
            defaultID: defaultID,
            defaultUID: defaultUID,
            defaultName: defaultName,
            transportType: transport,
            dataSource: dataSource,
            connectedUIDs: connected,
        )
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func defaultOutputID() -> AudioObjectID {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var devID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr
            ? devID
            : kAudioObjectUnknown
    }

    private static func value(
        _ id: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    ) -> UInt32? {
        var addr = address(selector, scope)
        var val: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr ? val : nil
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var val: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &val) == noErr else { return nil }
        return val?.takeRetainedValue() as String?
    }
}
