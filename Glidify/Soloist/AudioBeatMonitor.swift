//
//  AudioBeatMonitor.swift
//  Spotifly
//
//  Real-time sub-bass / kick onset detector using a macOS CoreAudio process tap on Soloist
//

import AudioToolbox
import CoreAudio
import Foundation
import os

nonisolated final class AudioBeatMonitor: @unchecked Sendable {
    static let shared = AudioBeatMonitor()

    private struct State {
        var lowPass: Float = 0
        var prevBass: Float = 0
        var avgBass: Float = 0.015
        var peakBass: Float = 0.025
        var kickLevel: Float = 0
        var bassLevel: Float = 0
        var lastKickTime: CFAbsoluteTime = 0
        var beatIndex: Int = 0
        var lastSampleTime: CFAbsoluteTime = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let tapQueue = DispatchQueue(label: "com.qupe.Glidify.AudioBeatTap", qos: .utility)

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var tappedPID: pid_t = 0
    @MainActor private var desiredPID: pid_t = 0
    @MainActor private var generation: UInt64 = 0
    @MainActor private(set) var isTapActive = false

    private init() {}

    @MainActor
    func startIfNeeded(for pid: pid_t?) {
        guard let pid, pid > 0 else {
            stop()
            return
        }
        if desiredPID == pid, isTapActive {
            return
        }
        desiredPID = pid
        generation &+= 1
        let targetGen = generation
        tapQueue.async { [weak self] in
            guard let self else { return }
            self.startSync(for: pid, expectedGeneration: targetGen)
        }
    }

    @MainActor
    func stop() {
        desiredPID = 0
        isTapActive = false
        generation &+= 1
        lock.withLock { state in
            state = State()
        }
        tapQueue.async { [weak self] in
            self?.stopSync()
        }
    }

    private func startSync(for pid: pid_t, expectedGeneration: UInt64) {
        stopSync()

        guard let processObjectID = Self.translatePID(pid) else { return }

        let tapDesc = CATapDescription(stereoMixdownOfProcesses: [processObjectID])
        tapDesc.muteBehavior = .unmuted
        tapDesc.isPrivate = true
        tapDesc.name = "Glidify Beat Tap"

        var createdTap: AudioObjectID = kAudioObjectUnknown
        guard AudioHardwareCreateProcessTap(tapDesc, &createdTap) == noErr,
              createdTap != kAudioObjectUnknown
        else { return }

        guard let tapUID = Self.readStringProperty(
            objectID: createdTap,
            selector: kAudioTapPropertyUID,
        ) else {
            AudioHardwareDestroyProcessTap(createdTap)
            return
        }

        let aggUID = "com.qupe.Glidify.BeatTap.\(UUID().uuidString)"
        let aggDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Glidify Beat Tap",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ],
            ],
        ]

        var createdAgg: AudioObjectID = kAudioObjectUnknown
        guard AudioHardwareCreateAggregateDevice(aggDescription as CFDictionary, &createdAgg) == noErr,
              createdAgg != kAudioObjectUnknown
        else {
            AudioHardwareDestroyProcessTap(createdTap)
            return
        }

        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAgg, nil) { [weak self] _, inInputData, _, _, _ in
            self?.processAudioBuffer(inInputData)
        }
        guard status == noErr, let procID else {
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            return
        }

        guard AudioDeviceStart(createdAgg, procID) == noErr else {
            AudioDeviceDestroyIOProcID(createdAgg, procID)
            AudioHardwareDestroyAggregateDevice(createdAgg)
            AudioHardwareDestroyProcessTap(createdTap)
            return
        }

        tapID = createdTap
        aggregateDeviceID = createdAgg
        ioProcID = procID
        tappedPID = pid

        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.generation == expectedGeneration, self.desiredPID == pid {
                self.isTapActive = true
                debugLog("BeatMonitor", "Started CoreAudio tap for pid \(pid)")
            } else {
                self.tapQueue.async { [weak self] in
                    self?.stopSync()
                }
            }
        }
    }

    private func stopSync() {
        if aggregateDeviceID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioProcID = nil
        aggregateDeviceID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
        tappedPID = 0
    }

    /// Returns smoothed `(kick: 0...1, bass: 0...1, beatIndex: Int)` from the live audio stream,
    /// or `nil` when no audio frames arrived recently (e.g. remote Connect playback or no tap).
    func sampleLiveBeat() -> (kick: Double, bass: Double, beatIndex: Int)? {
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock { state in
            guard now - state.lastSampleTime < 0.35 else { return nil }
            let elapsed = now - state.lastKickTime
            let decayedKick = Double(state.kickLevel) * exp(-elapsed * 11.0)
            return (min(max(decayedKick, 0), 1), min(max(Double(state.bassLevel), 0), 1), state.beatIndex)
        }
    }

    private func processAudioBuffer(_ bufferListPtr: UnsafePointer<AudioBufferList>) {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard let first = bufferList.first, let data = first.mData, first.mDataByteSize >= 4 else { return }

        let channels = max(Int(first.mNumberChannels), 1)
        let totalFloats = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        let frameCount = totalFloats / channels
        guard frameCount > 0 else { return }

        let samples = data.assumingMemoryBound(to: Float.self)
        let now = CFAbsoluteTimeGetCurrent()

        lock.withLock { state in
            state.lastSampleTime = now
            var lp = state.lowPass
            var bassEnergySum: Float = 0
            let alpha: Float = 0.025 // ~180Hz low-pass at 44.1-48kHz

            if channels >= 2 {
                for f in 0 ..< frameCount {
                    let mono = 0.5 * (samples[f * channels] + samples[f * channels + 1])
                    lp += alpha * (mono - lp)
                    bassEnergySum += lp * lp
                }
            } else {
                for f in 0 ..< frameCount {
                    lp += alpha * (samples[f] - lp)
                    bassEnergySum += lp * lp
                }
            }
            state.lowPass = lp

            let bassRMS = sqrt(bassEnergySum / Float(frameCount))
            // Smooth adaptive floor & peak tracking
            state.avgBass = state.avgBass * 0.96 + bassRMS * 0.04
            state.peakBass = max(bassRMS, state.peakBass * 0.994)
            let normBass = min(1.0, bassRMS / max(state.peakBass * 0.82, 0.018))
            state.bassLevel = state.bassLevel * 0.80 + normBass * 0.20

            // Selective kick onset detector with 280ms cooldown and positive transient check
            let threshold = max(state.avgBass * 1.56, 0.016)
            if bassRMS > threshold,
               bassRMS > state.prevBass * 1.12,
               (now - state.lastKickTime) > 0.28
            {
                let ratio = (bassRMS / max(state.avgBass, 0.008)) - 1.0
                state.kickLevel = min(1.0, max(0.16, (ratio - 0.50) * 1.15))
                state.lastKickTime = now
                state.beatIndex &+= 1
            }
            state.prevBass = bassRMS
        }
    }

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
