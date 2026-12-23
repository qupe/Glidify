//
//  LocalAudioEngine.swift
//  Glidify
//
//  Offline AVAudioEngine player for local FLAC / ALAC / MP3 / M4A / AAC / WAV / AIFF files,
//  with frame-accurate seeking and integrated 6-band EQ + pitch shifting.
//

import AVFoundation
import Foundation
import Observation
import QuartzCore

@MainActor
@Observable
final class LocalAudioEngine {
    static let shared = LocalAudioEngine()

    private(set) var isPlaying = false
    private(set) var currentTrack: LocalTrack?
    private(set) var durationMs: UInt32 = 0
    private(set) var volume: Double
    /// Live gain currently applied to `playerNode` (trails `volume` while a ramp is active).
    var appliedVolume: Double { Double(playerNode.volume) }

    /// Called when the current file finishes naturally (not on stop/seek/load).
    var onTrackEnded: (() -> Void)?

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let inputMixer = AVAudioMixerNode()
    private let eqNode = AVAudioUnitEQ(numberOfBands: 6)
    private let pitchNode = AVAudioUnitTimePitch()
    private var isGraphConfigured = false

    private var activeFile: AVAudioFile?
    private var activeScopedURL: URL?
    private var activeFileSampleRate: Double = 44_100
    private var activeFileLengthFrames: AVAudioFramePosition = 0

    /// Frame offset in `activeFile` corresponding to the start of the most recent scheduled segment.
    private var segmentStartFrame: AVAudioFramePosition = 0
    private var pausedFrame: AVAudioFramePosition = 0
    private var scheduleGeneration: UInt64 = 0
    private var volumeRampTask: Task<Void, Never>?
    @ObservationIgnored private var isVisualizerTapInstalled = false

    private static let volumeKey = "localPlayerVolume.v1"

    private init() {
        let saved = UserDefaults.standard.object(forKey: Self.volumeKey) as? Double ?? 0.8
        volume = min(1.0, max(0.0, saved))
        configureGraphIfNeeded()
        playerNode.volume = Float(volume)
    }

    private func configureGraphIfNeeded() {
        guard !isGraphConfigured else { return }
        isGraphConfigured = true

        engine.attach(playerNode)
        engine.attach(inputMixer)
        engine.attach(eqNode)
        engine.attach(pitchNode)

        let filterFreqs = AudioFXParameters.filterFrequencies
        let qs = AudioFXParameters.bandQs
        for i in 0 ..< min(eqNode.bands.count, filterFreqs.count) {
            let band = eqNode.bands[i]
            if i == 0 {
                band.filterType = .lowShelf
            } else if i == 5 {
                band.filterType = .highShelf
            } else {
                band.filterType = .parametric
            }
            band.frequency = Float(filterFreqs[i])
            band.bandwidth = Float(max(0.25, 1.0 / max(qs[i], 0.2)))
            band.gain = 0
            band.bypass = false
        }
        eqNode.bypass = true
        pitchNode.pitch = 0
        pitchNode.bypass = true

        let standardStereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
        engine.connect(playerNode, to: inputMixer, format: nil)
        engine.connect(inputMixer, to: eqNode, format: standardStereo)
        engine.connect(eqNode, to: pitchNode, format: standardStereo)
        engine.connect(pitchNode, to: engine.mainMixerNode, format: standardStereo)
    }

    func applyAudioFX(eqEnabled: Bool, preampDb: Double, bandsDb: [Double], pitchSemitones: Double) {
        configureGraphIfNeeded()
        eqNode.bypass = !eqEnabled
        eqNode.globalGain = eqEnabled ? Float(preampDb) : 0
        for i in 0 ..< min(eqNode.bands.count, bandsDb.count) {
            eqNode.bands[i].gain = eqEnabled ? Float(bandsDb[i]) : 0
        }
        let pitchCents = Float(pitchSemitones * 100.0)
        pitchNode.pitch = pitchCents
        pitchNode.bypass = abs(pitchSemitones) < 0.05
    }

    func setVisualizerTapEnabled(_ enabled: Bool) {
        configureGraphIfNeeded()
        if enabled {
            guard !isVisualizerTapInstalled else { return }
            isVisualizerTapInstalled = true
            eqNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                guard let channelData = buffer.floatChannelData else { return }
                let frameCount = Int(buffer.frameLength)
                let sr = buffer.format.sampleRate
                if buffer.format.channelCount >= 2 {
                    SpectrumAnalyzer.shared.pushStereo(left: channelData[0], right: channelData[1], count: frameCount, sampleRate: sr)
                } else {
                    SpectrumAnalyzer.shared.pushMono(samples: channelData[0], count: frameCount, sampleRate: sr)
                }
            }
        } else if isVisualizerTapInstalled {
            isVisualizerTapInstalled = false
            eqNode.removeTap(onBus: 0)
        }
    }

    /// Sets the target volume, optionally ramping `playerNode.volume` smoothly while playing.
    func setVolume(_ newVolume: Double, rampDuration: TimeInterval = 0) {
        let clamped = min(1.0, max(0.0, newVolume))
        // Ignore duplicate commit calls (e.g. slider mouse-up right after a click) mid-ramp.
        if volumeRampTask != nil, abs(clamped - volume) < 0.005 {
            return
        }
        volumeRampTask?.cancel()
        volumeRampTask = nil
        volume = clamped
        UserDefaults.standard.set(clamped, forKey: Self.volumeKey)

        let start = Double(playerNode.volume)
        guard rampDuration > 0, isPlaying, abs(clamped - start) >= 0.01 else {
            playerNode.volume = Float(clamped)
            return
        }

        let startedAt = CACurrentMediaTime()
        volumeRampTask = Task { @MainActor [weak self] in
            defer { self?.volumeRampTask = nil }
            while !Task.isCancelled {
                let elapsed = CACurrentMediaTime() - startedAt
                let t = min(1.0, max(0.0, elapsed / rampDuration))
                let eased = t * t * (3.0 - 2.0 * t)
                self?.playerNode.volume = Float(start + (clamped - start) * eased)
                if t >= 1.0 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            if !Task.isCancelled {
                self?.playerNode.volume = Float(clamped)
            }
        }
    }

    private func finishVolumeRampImmediately() {
        volumeRampTask?.cancel()
        volumeRampTask = nil
        playerNode.volume = Float(volume)
    }

    var currentPositionMs: UInt32 {
        guard let activeFile else { return 0 }
        let sampleRate = max(activeFileSampleRate, 1)
        if isPlaying,
           let nodeTime = playerNode.lastRenderTime,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime)
        {
            let frame = max(0, min(activeFileLengthFrames, segmentStartFrame + playerTime.sampleTime))
            let ms = Double(frame) / sampleRate * 1000.0
            return UInt32(max(0, min(Double(UInt32.max - 1), ms)))
        }
        _ = activeFile
        let ms = Double(max(0, min(activeFileLengthFrames, pausedFrame))) / sampleRate * 1000.0
        return UInt32(max(0, min(Double(UInt32.max - 1), ms)))
    }

    @discardableResult
    func play(track: LocalTrack, startAtMs: UInt32 = 0) throws -> UInt32 {
        configureGraphIfNeeded()
        stopInternal(clearTrack: false)

        let url = LocalLibraryStore.shared.resolveAccessibleURL(for: track)
        let startedScope = url.startAccessingSecurityScopedResource()
        if startedScope {
            activeScopedURL = url
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            if startedScope {
                url.stopAccessingSecurityScopedResource()
                activeScopedURL = nil
            }
            throw error
        }

        activeFile = audioFile
        activeFileSampleRate = max(audioFile.processingFormat.sampleRate, 1)
        activeFileLengthFrames = audioFile.length
        currentTrack = track
        let computedMs = UInt32(max(0, min(Double(UInt32.max - 1), Double(audioFile.length) / activeFileSampleRate * 1000.0)))
        durationMs = computedMs > 0 ? computedMs : UInt32(max(0, track.durationMs))

        // Route playerNode -> inputMixer (accepting any mono/stereo/sample rate) -> stereo 48kHz EQ/Pitch graph.
        if engine.isRunning {
            engine.stop()
        }
        let targetRate = max(44_100, audioFile.processingFormat.sampleRate)
        let stereoFormat = AVAudioFormat(standardFormatWithSampleRate: targetRate, channels: 2)
        let hadVisualizerTap = isVisualizerTapInstalled
        if hadVisualizerTap {
            eqNode.removeTap(onBus: 0)
            isVisualizerTapInstalled = false
        }
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(inputMixer)
        engine.disconnectNodeOutput(eqNode)
        engine.disconnectNodeOutput(pitchNode)
        engine.connect(playerNode, to: inputMixer, format: audioFile.processingFormat)
        engine.connect(inputMixer, to: eqNode, format: stereoFormat)
        engine.connect(eqNode, to: pitchNode, format: stereoFormat)
        engine.connect(pitchNode, to: engine.mainMixerNode, format: stereoFormat)
        if hadVisualizerTap {
            setVisualizerTapEnabled(true)
        }

        let fx = AudioSettingsController.shared
        applyAudioFX(
            eqEnabled: fx.eqEnabled,
            preampDb: fx.eqPreampDb,
            bandsDb: fx.eqBandsDb,
            pitchSemitones: fx.pitchSemitones,
        )

        if !engine.isRunning {
            try engine.start()
        }

        let startFrame = framePosition(forMs: startAtMs)
        scheduleSegment(from: startFrame, autoPlay: true)
        return durationMs
    }

    func pause() {
        guard isPlaying else { return }
        finishVolumeRampImmediately()
        pausedFrame = currentFramePosition()
        playerNode.pause()
        isPlaying = false
    }

    func resume() {
        guard activeFile != nil, !isPlaying else { return }
        if !engine.isRunning {
            try? engine.start()
        }
        if playerNode.isPlaying == false, pausedFrame >= activeFileLengthFrames {
            scheduleSegment(from: 0, autoPlay: true)
        } else {
            playerNode.play()
            isPlaying = true
        }
    }

    func seek(toMs positionMs: UInt32) {
        guard activeFile != nil else { return }
        let targetFrame = framePosition(forMs: positionMs)
        let shouldResume = isPlaying
        scheduleGeneration &+= 1
        playerNode.stop()
        scheduleSegment(from: targetFrame, autoPlay: shouldResume)
    }

    func stop() {
        stopInternal(clearTrack: true)
    }

    private func stopInternal(clearTrack: Bool) {
        finishVolumeRampImmediately()
        scheduleGeneration &+= 1
        playerNode.stop()
        isPlaying = false
        segmentStartFrame = 0
        pausedFrame = 0
        activeFile = nil
        activeFileLengthFrames = 0
        if let scoped = activeScopedURL {
            scoped.stopAccessingSecurityScopedResource()
            activeScopedURL = nil
        }
        if clearTrack {
            currentTrack = nil
            durationMs = 0
        }
    }

    private func framePosition(forMs ms: UInt32) -> AVAudioFramePosition {
        let raw = AVAudioFramePosition((Double(ms) / 1000.0) * activeFileSampleRate)
        return max(0, min(activeFileLengthFrames, raw))
    }

    private func currentFramePosition() -> AVAudioFramePosition {
        guard activeFile != nil else { return 0 }
        if isPlaying,
           let nodeTime = playerNode.lastRenderTime,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime)
        {
            return max(0, min(activeFileLengthFrames, segmentStartFrame + playerTime.sampleTime))
        }
        return pausedFrame
    }

    private func scheduleSegment(from startFrame: AVAudioFramePosition, autoPlay: Bool) {
        guard let file = activeFile else { return }
        let clampedStart = max(0, min(activeFileLengthFrames, startFrame))
        let remaining = activeFileLengthFrames - clampedStart
        segmentStartFrame = clampedStart
        pausedFrame = clampedStart

        guard remaining > 0 else {
            isPlaying = false
            return
        }

        scheduleGeneration &+= 1
        let gen = scheduleGeneration

        playerNode.scheduleSegment(
            file,
            startingFrame: clampedStart,
            frameCount: AVAudioFrameCount(min(remaining, AVAudioFramePosition(AVAudioFrameCount.max))),
            at: nil,
            completionCallbackType: .dataPlayedBack,
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.scheduleGeneration == gen else { return }
                self.isPlaying = false
                self.pausedFrame = self.activeFileLengthFrames
                self.onTrackEnded?()
            }
        }

        if autoPlay {
            if !engine.isRunning {
                try? engine.start()
            }
            playerNode.play()
            isPlaying = true
        } else {
            isPlaying = false
        }
    }
}
