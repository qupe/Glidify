//
//  AudioFXEngine.swift
//  Glidify
//
//  Real-time CoreAudio process tap DSP engine for Soloist:
//  6-band RBJ biquad equalizer + preamp gain + slow RMS loudness normalizer +
//  soft-knee safety limiter + live NewTimePitch pitch shifter.
//  When bypassed (all effects neutral), the tap is destroyed so Soloist plays
//  directly to CoreAudio with zero latency and zero CPU overhead.
//

import AudioToolbox
import CoreAudio
import Foundation
import os

nonisolated struct AudioFXParameters: Equatable, Sendable {
    var eqEnabled: Bool = false
    var preampDb: Double = 0.0
    /// 6 band gains in dB corresponding to [60, 150, 400, 1000, 2000, 15000] Hz.
    var bandsDb: [Double] = [0, 0, 0, 0, 0, 0]
    var normalizeEnabled: Bool = false
    var pitchSemitones: Double = 0.0
    /// Smooth transient fade multiplier used by Crossfade when the tap is active (0...1).
    var crossfadeGain: Double = 1.0
    /// Keeps the CoreAudio tap alive in pass-through mode when the fullscreen visualizer is visible.
    var visualizerActive: Bool = false

    /// UI display frequencies matching Spotify's 6-band graphic EQ.
    static let bandFrequencies: [Double] = [60, 150, 400, 1000, 2400, 15000]
    static let bandLabels: [String] = ["60", "150", "400", "1k", "2.4k", "15k"]
    /// Actual RBJ filter corners & Q values tuned so adjacent raised bands form a flat
    /// plateau (~0 dB dip) instead of sagging between frequencies (shelf f0 = half-gain point).
    static let filterFrequencies: [Double] = [92, 165, 400, 1000, 2400, 4800]
    static let bandQs: [Double] = [0.707, 0.80, 0.80, 0.82, 0.65, 0.707]

    var hasActiveEQ: Bool {
        eqEnabled && (abs(preampDb) >= 0.01 || bandsDb.contains { abs($0) >= 0.01 })
    }

    /// True when audio must be muted at the source and replaced with DSP-processed output.
    /// When only `visualizerActive` is true, the tap runs read-only (`.unmuted`) with zero glitch.
    var needsAudioFX: Bool {
        hasActiveEQ || normalizeEnabled || abs(pitchSemitones) >= 0.05 || crossfadeGain < 0.999
    }

    var needsTap: Bool {
        needsAudioFX || visualizerActive
    }

    /// Evaluates the exact combined magnitude response (in dB) of the 6-band RBJ biquad EQ
    /// at `frequency` Hz for a given `sampleRate`. Used by the UI curve renderer so the plot
    /// matches the DSP running on the audio.
    static func magnitudeDb(at frequency: Double, bandsDb: [Double], sampleRate: Double = 48000) -> Double {
        let clampedFreq = min(max(frequency, 10), sampleRate * 0.49)
        let w = 2.0 * Double.pi * clampedFreq / sampleRate
        let cosW = cos(w)
        let cos2W = cos(2.0 * w)
        let sinW = sin(w)
        let sin2W = sin(2.0 * w)

        var totalDb = 0.0
        for i in 0 ..< min(bandsDb.count, filterFrequencies.count) {
            let db = bandsDb[i]
            if abs(db) < 0.001 { continue }
            let coeffs = BiquadCoeffs.make(
                index: i,
                frequency: filterFrequencies[i],
                q: bandQs[i],
                gainDb: db,
                sampleRate: sampleRate,
            )
            let numRe = coeffs.b0 + coeffs.b1 * cosW + coeffs.b2 * cos2W
            let numIm = -(coeffs.b1 * sinW + coeffs.b2 * sin2W)
            let denRe = 1.0 + coeffs.a1 * cosW + coeffs.a2 * cos2W
            let denIm = -(coeffs.a1 * sinW + coeffs.a2 * sin2W)
            let numMag2 = numRe * numRe + numIm * numIm
            let denMag2 = max(denRe * denRe + denIm * denIm, 1e-18)
            totalDb += 10.0 * log10(max(numMag2 / denMag2, 1e-12))
        }
        return totalDb
    }
}

nonisolated struct BiquadCoeffs: Sendable {
    var b0: Double = 1
    var b1: Double = 0
    var b2: Double = 0
    var a1: Double = 0
    var a2: Double = 0

    static let identity = BiquadCoeffs()

    /// Audio EQ Cookbook RBJ filters: band 0 low-shelf, bands 1...4 peaking, band 5 high-shelf.
    static func make(index: Int, frequency: Double, q: Double, gainDb: Double, sampleRate: Double) -> BiquadCoeffs {
        if abs(gainDb) < 0.001 || sampleRate <= 0 {
            return .identity
        }
        let clampedFreq = min(max(frequency, 20), sampleRate * 0.46)
        let a = pow(10.0, gainDb / 40.0)
        let w0 = 2.0 * Double.pi * clampedFreq / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)
        let alpha = sinW0 / (2.0 * q)

        let b0: Double
        let b1: Double
        let b2: Double
        let a0: Double
        let a1: Double
        let a2: Double

        if index == 0 {
            let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
            b0 = a * ((a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha)
            b1 = 2 * a * ((a - 1) - (a + 1) * cosW0)
            b2 = a * ((a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha)
            a0 = (a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha
            a1 = -2 * ((a - 1) + (a + 1) * cosW0)
            a2 = (a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha
        } else if index == 5 {
            let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
            b0 = a * ((a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha)
            b1 = -2 * a * ((a - 1) + (a + 1) * cosW0)
            b2 = a * ((a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha)
            a0 = (a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha
            a1 = 2 * ((a - 1) - (a + 1) * cosW0)
            a2 = (a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha
        } else {
            b0 = 1 + alpha * a
            b1 = -2 * cosW0
            b2 = 1 - alpha * a
            a0 = 1 + alpha / a
            a1 = -2 * cosW0
            a2 = 1 - alpha / a
        }

        let invA0 = 1.0 / a0
        return BiquadCoeffs(
            b0: b0 * invA0,
            b1: b1 * invA0,
            b2: b2 * invA0,
            a1: a1 * invA0,
            a2: a2 * invA0,
        )
    }
}

private nonisolated struct BiquadState {
    var x1: Double = 0
    var x2: Double = 0
    var y1: Double = 0
    var y2: Double = 0

    @inline(__always)
    mutating func process(_ x: Double, c: BiquadCoeffs) -> Double {
        var y = c.b0 * x + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
        if abs(y) < 1e-18 { y = 0 }
        x2 = x1
        x1 = x
        y2 = y1
        y1 = y
        return y
    }

    mutating func reset() {
        x1 = 0; x2 = 0; y1 = 0; y2 = 0
    }
}

nonisolated final class AudioFXEngine: @unchecked Sendable {
    static let shared = AudioFXEngine()

    enum TapStatus: Equatable, Sendable {
        case bypassed
        case active
        case waitingForSoloist
        case unavailable(String)
    }

    private struct SendableAudioUnit: @unchecked Sendable {
        let raw: AudioUnit
    }

    private struct SharedState {
        var params = AudioFXParameters()
        var targetCoeffs: [BiquadCoeffs] = Array(repeating: .identity, count: 6)
        var currentBandsDb: [Double] = Array(repeating: 0, count: 6)
        var currentPreampLinear: Double = 1.0
        var currentCrossfadeGain: Double = 1.0
        var normalizerGain: Double = 1.0
        var rmsSlow: Double = 0.08
        var sampleRate: Double = 48000
        var spectrumBands: (Float, Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0, 0)
        var lastAudioTime: CFAbsoluteTime = 0
        var needsCoeffRefresh = true
        var lastPitchSemitones: Double = 0
        var isPitchActive = false
        var isTapMuted = false
        var pitchUnit: SendableAudioUnit?
        var latestGeneration: UInt64 = 0
    }

    // Lock-free access from IOProc uses short critical sections (copying a few floats/doubles).
    private let stateLock = OSAllocatedUnfairLock(initialState: SharedState())
    private let tapQueue = DispatchQueue(label: "com.qupe.Glidify.AudioFXTap", qos: .userInteractive)

    // Real-time DSP state owned exclusively by the CoreAudio IOProc thread.
    private static let maxFrames = 8192
    private var leftFilterStates: [BiquadState] = Array(repeating: BiquadState(), count: 6)
    private var rightFilterStates: [BiquadState] = Array(repeating: BiquadState(), count: 6)
    private var activeCoeffs: [BiquadCoeffs] = Array(repeating: .identity, count: 6)
    private var scratchL = UnsafeMutablePointer<Float>.allocate(capacity: AudioFXEngine.maxFrames)
    private var scratchR = UnsafeMutablePointer<Float>.allocate(capacity: AudioFXEngine.maxFrames)
    private var pitchOutL = UnsafeMutablePointer<Float>.allocate(capacity: AudioFXEngine.maxFrames)
    private var pitchOutR = UnsafeMutablePointer<Float>.allocate(capacity: AudioFXEngine.maxFrames)
    private var pitchReadOffset = 0
    private var pitchAvailableFrames = 0
    private var pitchSampleTime: Float64 = 0
    private let pitchOutputABLRaw: UnsafeMutableRawPointer

    // Cheap 5-pole split filters for calm live dotted meter feedback.
    private var meterLp1: Float = 0
    private var meterLp2: Float = 0
    private var meterLp3: Float = 0
    private var meterLp4: Float = 0
    private var meterLp5: Float = 0

    // CoreAudio handles owned on `tapQueue`.
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var pitchUnit: AudioUnit?
    private var activePID: pid_t = 0
    private var activeOutputUID: String?
    private var activeSampleRate: Double = 48000
    private var isRunning = false
    private var activeMuteOutput = false
    private var activeGeneration: UInt64 = 0
    private var watchingDefaultOutput = false

    @MainActor private(set) var status: TapStatus = .bypassed {
        didSet {
            if status != oldValue {
                onStatusChange?(status)
            }
        }
    }
    @MainActor var onStatusChange: ((TapStatus) -> Void)?
    @MainActor private var generation: UInt64 = 0
    @MainActor private var desiredPID: pid_t = 0
    @MainActor private var desiredOutputUID: String?
    @MainActor private var desiredMuteOutput = false
    @MainActor private var desiredNeedsTap = false
    @MainActor private var retryTask: Task<Void, Never>?

    private init() {
        scratchL.initialize(repeating: 0, count: Self.maxFrames)
        scratchR.initialize(repeating: 0, count: Self.maxFrames)
        pitchOutL.initialize(repeating: 0, count: Self.maxFrames)
        pitchOutR.initialize(repeating: 0, count: Self.maxFrames)
        pitchOutputABLRaw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size,
            alignment: MemoryLayout<AudioBufferList>.alignment,
        )
        let ablPtr = pitchOutputABLRaw.assumingMemoryBound(to: AudioBufferList.self)
        ablPtr.pointee.mNumberBuffers = 2
    }

    deinit {
        scratchL.deallocate()
        scratchR.deallocate()
        pitchOutL.deallocate()
        pitchOutR.deallocate()
        pitchOutputABLRaw.deallocate()
    }

    // MARK: - MainActor Control

    @MainActor
    var isTapActive: Bool {
        status == .active
    }

    @MainActor
    func update(parameters: AudioFXParameters, soloistPID: pid_t?, outputDeviceUID: String?) {
        stateLock.withLock { st in
            st.params = parameters
            st.needsCoeffRefresh = true
        }

        let targetPID = soloistPID ?? 0
        let needsTap = parameters.needsTap
        desiredNeedsTap = needsTap

        if !needsTap {
            cancelRetryLoop()
            desiredPID = 0
            desiredOutputUID = outputDeviceUID
            generation &+= 1
            let nextGen = generation
            stateLock.withLock { $0.latestGeneration = nextGen }
            status = .bypassed
            tapQueue.async { [weak self] in
                self?.stopSync()
            }
            return
        }

        guard targetPID > 0 else {
            cancelRetryLoop()
            desiredPID = 0
            desiredOutputUID = outputDeviceUID
            generation &+= 1
            let nextGen = generation
            stateLock.withLock { $0.latestGeneration = nextGen }
            status = .waitingForSoloist
            tapQueue.async { [weak self] in
                self?.stopSync()
            }
            return
        }

        let wantedMuteOutput = parameters.needsAudioFX
        if desiredPID == targetPID, desiredOutputUID == outputDeviceUID, desiredMuteOutput == wantedMuteOutput, status == .active {
            cancelRetryLoop()
            if wantedMuteOutput, abs(parameters.pitchSemitones) >= 0.05 {
                tapQueue.async { [weak self] in
                    guard let self, self.isRunning, self.pitchUnit == nil else { return }
                    self.setupPitchUnit(sampleRate: self.activeSampleRate)
                }
            }
            return
        }

        desiredPID = targetPID
        desiredOutputUID = outputDeviceUID
        desiredMuteOutput = wantedMuteOutput
        generation &+= 1
        let expectedGen = generation
        stateLock.withLock { $0.latestGeneration = expectedGen }
        let wantedOutput = outputDeviceUID

        tapQueue.async { [weak self] in
            self?.startSync(for: targetPID, outputUID: wantedOutput, muteOutput: wantedMuteOutput, expectedGeneration: expectedGen)
        }
    }

    @MainActor
    private func cancelRetryLoop() {
        retryTask?.cancel()
        retryTask = nil
    }

    /// Retries `.waitingForSoloist` until Soloist opens its CoreAudio output stream and
    /// `translatePID` succeeds (pure read-only HAL lookup, zero TCC prompt spam).
    @MainActor
    private func ensureRetryLoop() {
        guard retryTask == nil, desiredNeedsTap, desiredPID > 0, status == .waitingForSoloist else { return }
        retryTask = Task { @MainActor [weak self] in
            defer { self?.retryTask = nil }
            var attempts = 0
            while let self, !Task.isCancelled, self.desiredNeedsTap, self.status == .waitingForSoloist, self.desiredPID > 0 {
                let delayMs = attempts < 30 ? 350 : 1000
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, self.desiredNeedsTap, self.status == .waitingForSoloist, self.desiredPID > 0 else { return }
                attempts += 1
                let pid = self.desiredPID
                let wantedOutput = self.desiredOutputUID
                let wantedMute = self.desiredMuteOutput
                let expectedGen = self.generation
                self.tapQueue.async { [weak self] in
                    guard let self,
                          self.stateLock.withLock({ $0.latestGeneration == expectedGen }),
                          Self.translatePID(pid) != nil
                    else { return }
                    self.startSync(for: pid, outputUID: wantedOutput, muteOutput: wantedMute, expectedGeneration: expectedGen)
                }
            }
        }
    }

    /// Reads the latest calm 6-band level snapshot (`0...1`) if audio flowed recently.
    func sampleLevels() -> [Float]? {
        let now = CFAbsoluteTimeGetCurrent()
        return stateLock.withLock { st in
            guard now - st.lastAudioTime < 0.35 else { return nil }
            let b = st.spectrumBands
            return [b.0, b.1, b.2, b.3, b.4, b.5]
        }
    }

    /// Immediate clean shutdown on app termination so the tap never lingers.
    func shutdown() {
        stateLock.withLock { $0.latestGeneration &+= 1 }
        Task { @MainActor [weak self] in
            self?.cancelRetryLoop()
        }
        tapQueue.sync {
            stopSync()
        }
    }

    // MARK: - CoreAudio Tap Lifecycle (tapQueue)

    private func startSync(for pid: pid_t, outputUID: String?, muteOutput: Bool, expectedGeneration: UInt64) {
        guard stateLock.withLock({ $0.latestGeneration == expectedGeneration }) else { return }
        if isRunning, activePID == pid, activeOutputUID == outputUID, activeMuteOutput == muteOutput {
            activeGeneration = expectedGeneration
            publishStatus(.active, expectedGeneration: expectedGeneration)
            return
        }
        stopSync()

        guard let processObjectID = Self.translatePID(pid) else {
            publishStatus(.waitingForSoloist, expectedGeneration: expectedGeneration)
            return
        }

        guard let targetOutputID = Self.resolveOutputDeviceID(uid: outputUID),
              let resolvedOutputUID = Self.readStringProperty(objectID: targetOutputID, selector: kAudioDevicePropertyDeviceUID)
        else {
            publishStatus(.unavailable("Output device unavailable"), expectedGeneration: expectedGeneration)
            return
        }

        let tapDesc = CATapDescription(stereoMixdownOfProcesses: [processObjectID])
        // Listen-only (`.unmuted`) for visualizer-only mode so raw Soloist audio plays untouched
        // with zero micro-dropout when toggling/refocusing; mute raw output only when DSP FX run.
        tapDesc.muteBehavior = muteOutput ? .mutedWhenTapped : .unmuted
        tapDesc.isPrivate = true
        tapDesc.name = "Glidify Audio FX Tap"

        var createdTap: AudioObjectID = kAudioObjectUnknown
        let tapErr = AudioHardwareCreateProcessTap(tapDesc, &createdTap)
        guard tapErr == noErr, createdTap != kAudioObjectUnknown else {
            debugLog("AudioFX", "AudioHardwareCreateProcessTap failed: \(tapErr)")
            publishStatus(.unavailable("Audio capture permission required"), expectedGeneration: expectedGeneration)
            return
        }

        guard let tapUID = Self.readStringProperty(objectID: createdTap, selector: kAudioTapPropertyUID) else {
            AudioHardwareDestroyProcessTap(createdTap)
            publishStatus(.unavailable("Tap UID unavailable"), expectedGeneration: expectedGeneration)
            return
        }

        let aggUID = "com.qupe.Glidify.AudioFX.\(UUID().uuidString)"
        let aggDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Glidify Audio FX",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: resolvedOutputUID,
            kAudioAggregateDeviceClockDeviceKey: resolvedOutputUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: resolvedOutputUID,
                ],
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ],
            ],
        ]

        var createdAgg: AudioObjectID = kAudioObjectUnknown
        let aggErr = AudioHardwareCreateAggregateDevice(aggDescription as CFDictionary, &createdAgg)
        guard aggErr == noErr, createdAgg != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTap)
            debugLog("AudioFX", "AudioHardwareCreateAggregateDevice failed: \(aggErr)")
            publishStatus(.unavailable("Aggregate device failed (\(aggErr))"), expectedGeneration: expectedGeneration)
            return
        }

        let sr = Self.readNominalSampleRate(objectID: createdAgg) ?? Self.readNominalSampleRate(objectID: targetOutputID) ?? 48000
        activeSampleRate = sr
        resetDSPState(sampleRate: sr)
        // Lazily initialize NewTimePitch only when pitch shift is actually active.
        let wantsPitch = stateLock.withLock { abs($0.params.pitchSemitones) >= 0.05 }
        if wantsPitch {
            setupPitchUnit(sampleRate: sr)
        }

        var procID: AudioDeviceIOProcID?
        let ioErr = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAgg, nil) { [weak self] _, inInputData, _, outOutputData, _ in
            self?.processIO(inInputData: inInputData, outOutputData: outOutputData)
        }
        guard ioErr == noErr, let procID else {
            destroyPitchUnit()
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            debugLog("AudioFX", "AudioDeviceCreateIOProcIDWithBlock failed: \(ioErr)")
            publishStatus(.unavailable("Audio IOProc failed (\(ioErr))"), expectedGeneration: expectedGeneration)
            return
        }

        let startErr = AudioDeviceStart(createdAgg, procID)
        guard startErr == noErr else {
            AudioDeviceDestroyIOProcID(createdAgg, procID)
            destroyPitchUnit()
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            debugLog("AudioFX", "AudioDeviceStart failed: \(startErr)")
            publishStatus(.unavailable("Audio start failed (\(startErr))"), expectedGeneration: expectedGeneration)
            return
        }

        guard stateLock.withLock({ $0.latestGeneration == expectedGeneration }) else {
            AudioDeviceStop(createdAgg, procID)
            AudioDeviceDestroyIOProcID(createdAgg, procID)
            destroyPitchUnit()
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            return
        }

        tapID = createdTap
        aggregateDeviceID = createdAgg
        ioProcID = procID
        activePID = pid
        activeOutputUID = outputUID
        activeMuteOutput = muteOutput
        activeGeneration = expectedGeneration
        isRunning = true
        stateLock.withLock { $0.isTapMuted = muteOutput }
        installDefaultOutputWatcherIfNeeded()
        debugLog("AudioFX", "Started \(muteOutput ? "DSP" : "listen-only") tap for pid \(pid) -> \(resolvedOutputUID) @ \(Int(sr)) Hz")
        publishStatus(.active, expectedGeneration: expectedGeneration)
    }

    private func stopSync() {
        if aggregateDeviceID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        destroyPitchUnit()
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioProcID = nil
        aggregateDeviceID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
        activePID = 0
        activeOutputUID = nil
        activeMuteOutput = false
        activeGeneration = 0
        isRunning = false
        stateLock.withLock { st in
            st.isTapMuted = false
            st.spectrumBands = (0, 0, 0, 0, 0, 0)
            st.lastAudioTime = 0
        }
    }

    private func resetDSPState(sampleRate: Double) {
        for i in 0 ..< 6 {
            leftFilterStates[i].reset()
            rightFilterStates[i].reset()
            activeCoeffs[i] = .identity
        }
        meterLp1 = 0; meterLp2 = 0; meterLp3 = 0; meterLp4 = 0; meterLp5 = 0
        pitchSampleTime = 0
        pitchReadOffset = 0
        pitchAvailableFrames = 0
        stateLock.withLock { st in
            st.sampleRate = sampleRate
            st.normalizerGain = 1.0
            st.rmsSlow = 0.08
            st.needsCoeffRefresh = true
            st.currentBandsDb = [0, 0, 0, 0, 0, 0]
            st.currentPreampLinear = 1.0
            st.currentCrossfadeGain = st.params.crossfadeGain
        }
    }

    private func publishStatus(_ next: TapStatus, expectedGeneration: UInt64) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.generation == expectedGeneration {
                self.status = next
                if next == .waitingForSoloist {
                    self.ensureRetryLoop()
                } else {
                    self.cancelRetryLoop()
                }
            } else if next == .active {
                self.tapQueue.async { [weak self] in
                    guard let self, self.activeGeneration == expectedGeneration else { return }
                    self.stopSync()
                }
            }
        }
    }

    private func installDefaultOutputWatcherIfNeeded() {
        guard !watchingDefaultOutput else { return }
        watchingDefaultOutput = true
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, tapQueue) { [weak self] _, _ in
            guard let self, self.isRunning, self.activeOutputUID == nil else { return }
            let pid = self.activePID
            let (stillNeedsTap, wantedMute) = self.stateLock.withLock { ($0.params.needsTap, $0.params.needsAudioFX) }
            guard stillNeedsTap else { return }
            Task { @MainActor [weak self] in
                guard let self, self.desiredOutputUID == nil else { return }
                self.desiredMuteOutput = wantedMute
                self.generation &+= 1
                let gen = self.generation
                self.stateLock.withLock { $0.latestGeneration = gen }
                self.tapQueue.async { [weak self] in
                    self?.stopSync()
                    self?.startSync(for: pid, outputUID: nil, muteOutput: wantedMute, expectedGeneration: gen)
                }
            }
        }
    }

    // MARK: - NewTimePitch AudioUnit (real-time pitch shift)

    private func setupPitchUnit(sampleRate: Double) {
        destroyPitchUnit()
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter,
            componentSubType: kAudioUnitSubType_NewTimePitch,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0,
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { return }
        var au: AudioUnit?
        guard AudioComponentInstanceNew(comp, &au) == noErr, let au else { return }

        var streamFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0,
        )
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &streamFormat, size) == noErr,
              AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &streamFormat, size) == noErr
        else {
            AudioComponentInstanceDispose(au)
            return
        }

        var maxFramesUInt = UInt32(Self.maxFrames)
        AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFramesUInt, UInt32(MemoryLayout<UInt32>.size))

        var callbackStruct = AURenderCallbackStruct(
            inputProc: Self.pitchInputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque(),
        )
        guard AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callbackStruct, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(au) == noErr
        else {
            AudioComponentInstanceDispose(au)
            return
        }
        AudioUnitSetParameter(au, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, 1.0, 0)
        AudioUnitSetParameter(au, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, 0.0, 0)
        pitchUnit = au
        let boxed = SendableAudioUnit(raw: au)
        stateLock.withLock { st in
            st.pitchUnit = boxed
        }
    }

    private func destroyPitchUnit() {
        let old = stateLock.withLock { st -> SendableAudioUnit? in
            let prev = st.pitchUnit
            st.pitchUnit = nil
            return prev
        }?.raw ?? pitchUnit
        pitchUnit = nil
        if let old {
            AudioUnitUninitialize(old)
            AudioComponentInstanceDispose(old)
        }
    }

    private static let pitchInputCallback: AURenderCallback = { refCon, _, _, _, inNumberFrames, ioData in
        guard let ioData else { return noErr }
        let engine = Unmanaged<AudioFXEngine>.fromOpaque(refCon).takeUnretainedValue()
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        guard buffers.count >= 2,
              let dstL = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let dstR = buffers[1].mData?.assumingMemoryBound(to: Float.self)
        else { return noErr }

        let needed = Int(inNumberFrames)
        let available = engine.pitchAvailableFrames
        let toCopy = min(needed, available)
        if toCopy > 0 {
            let off = engine.pitchReadOffset
            dstL.update(from: engine.scratchL.advanced(by: off), count: toCopy)
            dstR.update(from: engine.scratchR.advanced(by: off), count: toCopy)
            engine.pitchReadOffset += toCopy
            engine.pitchAvailableFrames -= toCopy
        }
        if toCopy < needed {
            dstL.advanced(by: toCopy).update(repeating: 0, count: needed - toCopy)
            dstR.advanced(by: toCopy).update(repeating: 0, count: needed - toCopy)
        }
        return noErr
    }

    // MARK: - Real-Time IO Callback

    private func processIO(
        inInputData: UnsafePointer<AudioBufferList>?,
        outOutputData: UnsafeMutablePointer<AudioBufferList>?,
    ) {
        guard let outOutputData else { return }
        let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
        guard let firstOut = outList.first, firstOut.mDataByteSize > 0 else { return }

        let outChannels = max(Int(firstOut.mNumberChannels), 1)
        let isOutInterleaved = (outList.count == 1 && outChannels >= 2)
        let outFrames = isOutInterleaved
            ? Int(firstOut.mDataByteSize) / (MemoryLayout<Float>.size * outChannels)
            : Int(firstOut.mDataByteSize) / MemoryLayout<Float>.size
        guard outFrames > 0, outFrames <= Self.maxFrames else { return }

        // Clear output first in case input is silent/missing.
        for buf in outList {
            if let mData = buf.mData {
                memset(mData, 0, Int(buf.mDataByteSize))
            }
        }

        guard let inInputData else { return }
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard let firstIn = inList.first, let firstInData = firstIn.mData, firstIn.mDataByteSize > 0 else { return }

        // 1) Decode input stream (interleaved or non-interleaved Float32) into scratch L/R.
        let inChannels = max(Int(firstIn.mNumberChannels), 1)
        let isInInterleaved = (inList.count == 1 && inChannels >= 2)
        let inFrames = isInInterleaved
            ? Int(firstIn.mDataByteSize) / (MemoryLayout<Float>.size * inChannels)
            : Int(firstIn.mDataByteSize) / MemoryLayout<Float>.size
        let frameCount = min(outFrames, inFrames)
        guard frameCount > 0 else { return }

        if isInInterleaved {
            let src = firstInData.assumingMemoryBound(to: Float.self)
            for f in 0 ..< frameCount {
                scratchL[f] = src[f * inChannels]
                scratchR[f] = src[f * inChannels + 1]
            }
        } else if inList.count >= 2,
                  let ptrL = inList[0].mData?.assumingMemoryBound(to: Float.self),
                  let ptrR = inList[1].mData?.assumingMemoryBound(to: Float.self)
        {
            scratchL.update(from: ptrL, count: frameCount)
            scratchR.update(from: ptrR, count: frameCount)
        } else {
            let src = firstInData.assumingMemoryBound(to: Float.self)
            scratchL.update(from: src, count: frameCount)
            scratchR.update(from: src, count: frameCount)
        }

        // Listen-only (`.unmuted`) tap: Soloist plays directly to CoreAudio, so leave output
        // completely silent (already zeroed above) to avoid doubling/phasing, and only feed FFT.
        let (isMuted, srForTap, vizForTap) = stateLock.withLock { ($0.isTapMuted, $0.sampleRate, $0.params.visualizerActive) }
        if !isMuted {
            if vizForTap {
                SpectrumAnalyzer.shared.pushStereo(left: scratchL, right: scratchR, count: frameCount, sampleRate: srForTap)
            }
            return
        }

        // 2) Pull & smoothly ramp parameters inside a tiny lock.
        let (eqEnabled, normalizeEnabled, visualizerActive, targetPreamp, targetCrossfade, targetPitch, sampleRate, normGainIn, rmsIn, coeffsChanged) = stateLock.withLock { st in
            let p = st.params
            let targetBands: [Double] = p.eqEnabled ? p.bandsDb : [0, 0, 0, 0, 0, 0]
            var changed = false
            for i in 0 ..< 6 {
                let target = targetBands.indices.contains(i) ? targetBands[i] : 0
                let next = st.currentBandsDb[i] + (target - st.currentBandsDb[i]) * 0.25
                if abs(next - st.currentBandsDb[i]) > 0.002 || st.needsCoeffRefresh {
                    st.currentBandsDb[i] = abs(next - target) < 0.01 ? target : next
                    st.targetCoeffs[i] = BiquadCoeffs.make(
                        index: i,
                        frequency: AudioFXParameters.filterFrequencies[i],
                        q: AudioFXParameters.bandQs[i],
                        gainDb: st.currentBandsDb[i],
                        sampleRate: st.sampleRate,
                    )
                    changed = true
                }
            }
            st.needsCoeffRefresh = false
            let desiredPreamp = p.eqEnabled ? pow(10.0, p.preampDb / 20.0) : 1.0
            let nextPreamp = st.currentPreampLinear + (desiredPreamp - st.currentPreampLinear) * 0.25
            st.currentPreampLinear = nextPreamp
            let nextCrossfade = st.currentCrossfadeGain + (p.crossfadeGain - st.currentCrossfadeGain) * 0.25
            st.currentCrossfadeGain = abs(nextCrossfade - p.crossfadeGain) < 0.001 ? p.crossfadeGain : nextCrossfade
            return (p.eqEnabled, p.normalizeEnabled, p.visualizerActive, nextPreamp, st.currentCrossfadeGain, p.pitchSemitones, st.sampleRate, st.normalizerGain, st.rmsSlow, changed)
        }
        if coeffsChanged {
            stateLock.withLock { st in
                for i in 0 ..< 6 {
                    activeCoeffs[i] = st.targetCoeffs[i]
                }
            }
        }

        // 3) Process preamp + 6-band RBJ biquads + measure block RMS.
        var energySum: Double = 0
        var runEQ = eqEnabled
        if !runEQ {
            for i in 0 ..< 6 where abs(activeCoeffs[i].b0 - 1.0) > 0.0005 || abs(activeCoeffs[i].b1) > 0.0005 {
                runEQ = true
                break
            }
        }

        let preampF = Float(targetPreamp)
        var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0
        for f in 0 ..< frameCount {
            var l = Double(scratchL[f] * preampF)
            var r = Double(scratchR[f] * preampF)

            if runEQ {
                for i in 0 ..< 6 {
                    l = leftFilterStates[i].process(l, c: activeCoeffs[i])
                    r = rightFilterStates[i].process(r, c: activeCoeffs[i])
                }
            }

            let fl = Float(l)
            let fr = Float(r)
            scratchL[f] = fl
            scratchR[f] = fr

            let mono = 0.5 * (fl + fr)
            energySum += Double(mono * mono)

            // Lightweight 6-band envelope split for subtle live dots.
            meterLp1 += 0.012 * (mono - meterLp1)
            meterLp2 += 0.032 * (mono - meterLp2)
            meterLp3 += 0.085 * (mono - meterLp3)
            meterLp4 += 0.210 * (mono - meterLp4)
            meterLp5 += 0.450 * (mono - meterLp5)
            b0 += abs(meterLp1)
            b1 += abs(meterLp2 - meterLp1)
            b2 += abs(meterLp3 - meterLp2)
            b3 += abs(meterLp4 - meterLp3)
            b4 += abs(meterLp5 - meterLp4)
            b5 += abs(mono - meterLp5)
        }

        if visualizerActive {
            SpectrumAnalyzer.shared.pushStereo(left: scratchL, right: scratchR, count: frameCount, sampleRate: sampleRate)
        }

        // 4) Slow RMS loudness normalizer (target -15 dBFS RMS, silence gate -52 dBFS).
        let blockRMS = sqrt(energySum / Double(frameCount))
        var nextRMS = rmsIn
        var nextNormGain = normGainIn
        if normalizeEnabled {
            if blockRMS > 0.0025 {
                let coeff = blockRMS > rmsIn ? 0.04 : 0.012
                nextRMS = rmsIn + (blockRMS - rmsIn) * coeff
                let targetRMS = 0.178 // ~ -15 dBFS
                let desired = min(2.5, max(0.32, targetRMS / max(nextRMS, 0.02)))
                nextNormGain = normGainIn + (desired - normGainIn) * 0.035
            }
        } else {
            nextNormGain = normGainIn + (1.0 - normGainIn) * 0.15
        }

        let totalGain = Float(nextNormGain * targetCrossfade)
        for f in 0 ..< frameCount {
            scratchL[f] *= totalGain
            scratchR[f] *= totalGain
        }

        // 5) Optional real-time Pitch Shift (rate locked at 1.0 so Soloist never drifts).
        var srcOutL = scratchL
        var srcOutR = scratchR
        if abs(targetPitch) >= 0.05, let activePitchUnit = stateLock.withLock({ $0.pitchUnit })?.raw {
            AudioUnitSetParameter(activePitchUnit, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, Float(targetPitch * 100.0), 0)
            pitchReadOffset = 0
            pitchAvailableFrames = frameCount

            let mBytes = UInt32(frameCount * MemoryLayout<Float>.size)
            let ablPtr = pitchOutputABLRaw.assumingMemoryBound(to: AudioBufferList.self)
            ablPtr.pointee.mNumberBuffers = 2
            let bufs = UnsafeMutableAudioBufferListPointer(ablPtr)
            bufs[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: mBytes, mData: pitchOutL)
            bufs[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: mBytes, mData: pitchOutR)

            var flags = AudioUnitRenderActionFlags(rawValue: 0)
            var ts = AudioTimeStamp()
            ts.mFlags = .sampleTimeValid
            ts.mSampleTime = pitchSampleTime
            pitchSampleTime += Float64(frameCount)
            if AudioUnitRender(activePitchUnit, &flags, &ts, 0, UInt32(frameCount), ablPtr) == noErr {
                srcOutL = pitchOutL
                srcOutR = pitchOutR
            }
        } else if let activePitchUnit = stateLock.withLock({ $0.pitchUnit })?.raw {
            AudioUnitSetParameter(activePitchUnit, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, 0.0, 0)
        }

        // 6) Soft-knee limiter ceiling (~ -0.5 dBFS) so boosted EQ bands never clip harshly.
        for f in 0 ..< frameCount {
            srcOutL[f] = Self.softLimit(srcOutL[f])
            srcOutR[f] = Self.softLimit(srcOutR[f])
        }

        // 7) Write processed audio to hardware output buffers.
        if isOutInterleaved {
            if let dst = firstOut.mData?.assumingMemoryBound(to: Float.self) {
                for f in 0 ..< frameCount {
                    dst[f * outChannels] = srcOutL[f]
                    dst[f * outChannels + 1] = srcOutR[f]
                }
            }
        } else if outList.count >= 2,
                  let dstL = outList[0].mData?.assumingMemoryBound(to: Float.self),
                  let dstR = outList[1].mData?.assumingMemoryBound(to: Float.self)
        {
            dstL.update(from: srcOutL, count: frameCount)
            dstR.update(from: srcOutR, count: frameCount)
        } else if let dst = firstOut.mData?.assumingMemoryBound(to: Float.self) {
            for f in 0 ..< frameCount {
                dst[f] = 0.5 * (srcOutL[f] + srcOutR[f])
            }
        }

        // 8) Publish smoothed telemetry for UI dots (immutable snapshots for Swift 6 Sendable).
        let invN = 1.0 / Float(frameCount)
        let now = CFAbsoluteTimeGetCurrent()
        let scale: Float = 5.0
        let finalNormGain = nextNormGain
        let finalRMS = nextRMS
        let s0 = min(1, b0 * invN * scale)
        let s1 = min(1, b1 * invN * scale * 1.4)
        let s2 = min(1, b2 * invN * scale * 1.8)
        let s3 = min(1, b3 * invN * scale * 2.2)
        let s4 = min(1, b4 * invN * scale * 2.6)
        let s5 = min(1, b5 * invN * scale * 3.0)
        stateLock.withLock { st in
            st.normalizerGain = finalNormGain
            st.rmsSlow = finalRMS
            if blockRMS > 0.0005 {
                st.lastAudioTime = now
            }
            let s = st.spectrumBands
            st.spectrumBands = (
                s.0 * 0.72 + s0 * 0.28,
                s.1 * 0.72 + s1 * 0.28,
                s.2 * 0.72 + s2 * 0.28,
                s.3 * 0.72 + s3 * 0.28,
                s.4 * 0.72 + s4 * 0.28,
                s.5 * 0.72 + s5 * 0.28,
            )
        }
    }

    @inline(__always)
    private static func softLimit(_ x: Float) -> Float {
        let threshold: Float = 0.85
        let ax = abs(x)
        if ax <= threshold { return x }
        let excess = ax - threshold
        let limited = threshold + (1.0 - threshold) * tanhf(excess / (1.0 - threshold))
        return x >= 0 ? min(limited, 0.98) : max(-limited, -0.98)
    }

    // MARK: - CoreAudio Helpers

    private static func translatePID(_ pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var mutablePID = pid
        var objID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePID,
            &size,
            &objID,
        )
        return (status == noErr && objID != kAudioObjectUnknown) ? objID : nil
    }

    private static func resolveOutputDeviceID(uid: String?) -> AudioObjectID? {
        if let uid, !uid.isEmpty {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain,
            )
            var cfUID = uid as CFString
            var deviceID: AudioObjectID = kAudioObjectUnknown
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let err = withUnsafeMutablePointer(to: &cfUID) { ptr in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    UInt32(MemoryLayout<CFString>.size),
                    ptr,
                    &size,
                    &deviceID,
                )
            }
            if err == noErr, deviceID != kAudioObjectUnknown {
                return deviceID
            }
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var deviceID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown
        else { return nil }
        return deviceID
    }

    private static func readNominalSampleRate(objectID: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    private static func readStringProperty(objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        guard status == noErr, let cfStr = value?.takeRetainedValue() else { return nil }
        return cfStr as String
    }
}
