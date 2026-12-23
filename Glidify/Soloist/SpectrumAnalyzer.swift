//
//  SpectrumAnalyzer.swift
//  Glidify
//
//  Clean-room MIT real-time dual-window FFT spectrum analyzer built on Apple
//  Accelerate (vDSP), modeled on standard `cava` (MIT) DSP principles:
//  - 8192-sample Hann-windowed FFT for sub-bass/bass (< 110 Hz) resolution
//  - 4096-sample Hann-windowed FFT for snappy mid/high response (>= 110 Hz)
//  - 48 logarithmically spaced bands (40 Hz ... 16 kHz) with gentle HF tilt
//  - Slow adaptive peak reference (volume-independent AGC) + soft exponential curve
//  - Zero heap allocations or syscalls on the real-time CoreAudio IOProc thread.
//

import Accelerate
import Foundation
import os

nonisolated final class SpectrumAnalyzer: @unchecked Sendable {
    static let shared = SpectrumAnalyzer()
    static let bandCount = 48

    private static let mainSize = 4096
    private static let bassSize = 8192
    private static let mainLog2n = vDSP_Length(12)
    private static let bassLog2n = vDSP_Length(13)
    private static let ringCapacity = 16384
    private static let minFreqHz: Float = 40.0
    private static let maxFreqHz: Float = 16_000.0
    private static let bassCrossoverHz: Float = 110.0

    private struct RingState {
        var ring: [Float] = Array(repeating: 0, count: SpectrumAnalyzer.ringCapacity)
        var writeIndex = 0
        var available = 0
        var sampleRate: Double = 48_000
        var lastAudioTime: CFAbsoluteTime = 0
        var generation: UInt64 = 0
        var publishedBands: [Float] = Array(repeating: 0, count: SpectrumAnalyzer.bandCount)
    }

    private let lock = OSAllocatedUnfairLock(initialState: RingState())
    private let workerQueue = DispatchQueue(label: "com.qupe.Glidify.Spectrum", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var isActive = false
    private var workerGeneration: UInt64 = 0

    // DSP scratch buffers owned exclusively by `workerQueue`.
    private let mainSetup: FFTSetup?
    private let bassSetup: FFTSetup?
    private var mainWindow = [Float](repeating: 0, count: SpectrumAnalyzer.mainSize)
    private var bassWindow = [Float](repeating: 0, count: SpectrumAnalyzer.bassSize)
    private var history = [Float](repeating: 0, count: SpectrumAnalyzer.bassSize)
    private var mainInput = [Float](repeating: 0, count: SpectrumAnalyzer.mainSize)
    private var bassInput = [Float](repeating: 0, count: SpectrumAnalyzer.bassSize)
    private var mainReal = [Float](repeating: 0, count: SpectrumAnalyzer.mainSize / 2)
    private var mainImag = [Float](repeating: 0, count: SpectrumAnalyzer.mainSize / 2)
    private var bassReal = [Float](repeating: 0, count: SpectrumAnalyzer.bassSize / 2)
    private var bassImag = [Float](repeating: 0, count: SpectrumAnalyzer.bassSize / 2)
    private var mainMags = [Float](repeating: 0, count: SpectrumAnalyzer.mainSize / 2)
    private var bassMags = [Float](repeating: 0, count: SpectrumAnalyzer.bassSize / 2)
    private var rawBands = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount)
    private var smoothedBands = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount)
    private var bandEdgesHz = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount + 1)
    private var runningPeakRef: Float = 0.08
    private var hasNewSamplesBuffer = [Float](repeating: 0, count: SpectrumAnalyzer.bassSize)

    private init() {
        mainSetup = vDSP_create_fftsetup(Self.mainLog2n, FFTRadix(kFFTRadix2))
        bassSetup = vDSP_create_fftsetup(Self.bassLog2n, FFTRadix(kFFTRadix2))
        vDSP_hann_window(&mainWindow, vDSP_Length(Self.mainSize), Int32(vDSP_HANN_NORM))
        vDSP_hann_window(&bassWindow, vDSP_Length(Self.bassSize), Int32(vDSP_HANN_NORM))

        let ratio = Self.maxFreqHz / Self.minFreqHz
        for i in 0 ... Self.bandCount {
            let t = Float(i) / Float(Self.bandCount)
            bandEdgesHz[i] = Self.minFreqHz * powf(ratio, t)
        }
    }

    deinit {
        timer?.cancel()
        if let mainSetup { vDSP_destroy_fftsetup(mainSetup) }
        if let bassSetup { vDSP_destroy_fftsetup(bassSetup) }
    }

    // MARK: - Control

    /// Starts or stops the background 45 Hz FFT worker. When disabled, uses 0% CPU.
    func setActive(_ active: Bool) {
        workerQueue.async { [weak self] in
            guard let self, active != self.isActive else { return }
            self.isActive = active
            if active {
                self.resetWorkerState()
                let t = DispatchSource.makeTimerSource(queue: self.workerQueue)
                t.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(22), leeway: .milliseconds(4))
                t.setEventHandler { [weak self] in
                    self?.processTick()
                }
                self.timer = t
                t.resume()
            } else {
                self.timer?.cancel()
                self.timer = nil
                self.resetInternal()
            }
        }
    }

    /// Clears history, AGC state, and published bars immediately (e.g. on track/device switch).
    func reset() {
        lock.withLock { st in
            st.generation &+= 1
            st.writeIndex = 0
            st.available = 0
            st.lastAudioTime = 0
            for i in 0 ..< Self.bandCount {
                st.publishedBands[i] = 0
            }
        }
        workerQueue.async { [weak self] in
            self?.resetWorkerState()
        }
    }

    private func resetInternal() {
        lock.withLock { st in
            st.generation &+= 1
            st.writeIndex = 0
            st.available = 0
            st.lastAudioTime = 0
            for i in 0 ..< Self.bandCount {
                st.publishedBands[i] = 0
            }
        }
        resetWorkerState()
    }

    private func resetWorkerState() {
        for i in 0 ..< Self.bassSize {
            history[i] = 0
        }
        for i in 0 ..< Self.bandCount {
            rawBands[i] = 0
            smoothedBands[i] = 0
        }
        runningPeakRef = 0.08
    }

    // MARK: - Real-Time Audio Input (zero allocations, zero syscalls)

    func pushStereo(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        count: Int,
        sampleRate: Double,
    ) {
        guard count > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let stride = min(count, Self.ringCapacity)
        lock.withLockUnchecked { st in
            st.sampleRate = sampleRate
            var energySum: Float = 0
            var w = st.writeIndex
            for i in 0 ..< stride {
                let mono = 0.5 * (left[i] + right[i])
                st.ring[w] = mono.isFinite ? mono : 0
                energySum += mono * mono
                w += 1
                if w >= Self.ringCapacity { w = 0 }
            }
            st.writeIndex = w
            st.available = min(Self.ringCapacity, st.available + stride)
            if energySum > 1e-9 {
                st.lastAudioTime = now
            }
        }
    }

    func pushMono(samples: UnsafePointer<Float>, count: Int, sampleRate: Double) {
        guard count > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let stride = min(count, Self.ringCapacity)
        lock.withLockUnchecked { st in
            st.sampleRate = sampleRate
            var energySum: Float = 0
            var w = st.writeIndex
            for i in 0 ..< stride {
                let s = samples[i]
                let clean = s.isFinite ? s : 0
                st.ring[w] = clean
                energySum += clean * clean
                w += 1
                if w >= Self.ringCapacity { w = 0 }
            }
            st.writeIndex = w
            st.available = min(Self.ringCapacity, st.available + stride)
            if energySum > 1e-9 {
                st.lastAudioTime = now
            }
        }
    }

    /// Reads the latest 48 normalized (`0...1`) spectrum bands and whether audio is currently live.
    func copyBands(into destination: inout [Float]) -> Bool {
        if destination.count != Self.bandCount {
            destination = Array(repeating: 0, count: Self.bandCount)
        }
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLockUnchecked { st in
            let isFresh = (now - st.lastAudioTime) < 0.35
            if isFresh {
                for i in 0 ..< Self.bandCount {
                    destination[i] = st.publishedBands[i]
                }
            } else {
                for i in 0 ..< Self.bandCount {
                    destination[i] = 0
                }
            }
            return isFresh
        }
    }

    // MARK: - Background Dual-Window FFT Worker

    private func processTick() {
        let now = CFAbsoluteTimeGetCurrent()
        let (pulled, sampleRate, gen, isFresh) = lock.withLock { st -> (Int, Double, UInt64, Bool) in
            let fresh = (now - st.lastAudioTime) < 0.35
            let avail = st.available
            if avail == 0 {
                return (0, st.sampleRate, st.generation, fresh)
            }
            let take = min(avail, Self.bassSize)
            var readIdx = st.writeIndex - take
            if readIdx < 0 { readIdx += Self.ringCapacity }
            for i in 0 ..< take {
                hasNewSamplesBuffer[i] = st.ring[readIdx]
                readIdx += 1
                if readIdx >= Self.ringCapacity { readIdx = 0 }
            }
            st.available = 0
            return (take, st.sampleRate, st.generation, fresh)
        }

        if gen != workerGeneration {
            workerGeneration = gen
            resetWorkerState()
        }

        if !isFresh {
            var anyMoving = false
            for i in 0 ..< Self.bandCount {
                smoothedBands[i] *= 0.72
                if smoothedBands[i] < 0.002 {
                    smoothedBands[i] = 0
                } else {
                    anyMoving = true
                }
            }
            if !anyMoving {
                runningPeakRef = max(0.015, runningPeakRef * 0.992)
            }
            lock.withLock { st in
                guard st.generation == gen else { return }
                for i in 0 ..< Self.bandCount {
                    st.publishedBands[i] = smoothedBands[i]
                }
            }
            return
        }

        guard pulled > 0, sampleRate > 1000, let mainSetup, let bassSetup else { return }

        // Shift sliding history window and append newly arrived mono samples.
        if pulled >= Self.bassSize {
            let offset = pulled - Self.bassSize
            for i in 0 ..< Self.bassSize {
                history[i] = hasNewSamplesBuffer[offset + i]
            }
        } else {
            let keep = Self.bassSize - pulled
            history.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                memmove(base, base + pulled, keep * MemoryLayout<Float>.size)
            }
            for i in 0 ..< pulled {
                history[keep + i] = hasNewSamplesBuffer[i]
            }
        }

        // Apply Hann windows to bass (full 8192) and main (latest 4096) slices.
        vDSP_vmul(history, 1, bassWindow, 1, &bassInput, 1, vDSP_Length(Self.bassSize))
        history.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_vmul(base + (Self.bassSize - Self.mainSize), 1, mainWindow, 1, &mainInput, 1, vDSP_Length(Self.mainSize))
        }

        runRealFFT(
            setup: bassSetup,
            log2n: Self.bassLog2n,
            size: Self.bassSize,
            input: &bassInput,
            real: &bassReal,
            imag: &bassImag,
            magnitudes: &bassMags,
        )
        runRealFFT(
            setup: mainSetup,
            log2n: Self.mainLog2n,
            size: Self.mainSize,
            input: &mainInput,
            real: &mainReal,
            imag: &mainImag,
            magnitudes: &mainMags,
        )

        // Bin magnitudes across 48 logarithmic bands using the 8192 FFT below 110 Hz.
        let sr = Float(sampleRate)
        let bassBinHz = sr / Float(Self.bassSize)
        let mainBinHz = sr / Float(Self.mainSize)
        var framePeak: Float = 0

        for i in 0 ..< Self.bandCount {
            let loHz = bandEdgesHz[i]
            let hiHz = bandEdgesHz[i + 1]
            let centerHz = sqrtf(loHz * hiHz)
            let useBass = centerHz < Self.bassCrossoverHz
            let binHz = useBass ? bassBinHz : mainBinHz
            let mags = useBass ? bassMags : mainMags
            let maxBin = mags.count - 1

            let loF = max(1.0, min(Float(maxBin), loHz / binHz))
            let hiF = max(loF, min(Float(maxBin), hiHz / binHz))
            let loBin = Int(floorf(loF))
            let hiBin = Int(ceilf(hiF))

            var mag: Float = 0
            if hiBin <= loBin {
                let frac = loF - Float(loBin)
                let nextBin = min(maxBin, loBin + 1)
                mag = mags[loBin] * (1.0 - frac) + mags[nextBin] * frac
            } else {
                var sum: Float = 0
                var weightSum: Float = 0
                var binPeak: Float = 0
                for bin in loBin ... hiBin {
                    let bLo = Float(bin)
                    let bHi = bLo + 1.0
                    let overlap = max(0.0, min(bHi, hiF) - max(bLo, loF))
                    let w = overlap > 0 ? overlap : 0.25
                    let v = mags[bin]
                    sum += v * w
                    weightSum += w
                    if v > binPeak { binPeak = v }
                }
                let mean = weightSum > 0 ? (sum / weightSum) : 0
                // Blend peak + mean so upper harmonics and transient hits stay lively like cava.
                mag = 0.58 * binPeak + 0.42 * mean
            }

            // Perceptual treble tilt keeps snares, vocals, and cymbals responsive alongside kicks.
            let normIdx = Float(i) / Float(Self.bandCount - 1)
            let tilt: Float = 0.95 + 2.95 * powf(normIdx, 1.05)
            let weighted = max(0, mag * tilt)
            rawBands[i] = weighted
            if weighted > framePeak { framePeak = weighted }
        }

        // Volume-independent AGC: post-volume Soloist taps drop sharply at low app volume,
        // so keep `floorRef` low enough to normalize ~3–100% volume consistently, catch sudden
        // transients immediately (prevents Space-press spikes), and track sudden volume drops cleanly.
        let floorRef: Float = 0.0005
        if framePeak > runningPeakRef * 1.6 {
            runningPeakRef = runningPeakRef * 0.35 + framePeak * 0.65
        } else if framePeak > runningPeakRef {
            runningPeakRef = runningPeakRef * 0.62 + framePeak * 0.38
        } else if framePeak < runningPeakRef * 0.45 && framePeak > floorRef {
            runningPeakRef = max(floorRef, runningPeakRef * 0.86 + framePeak * 0.14)
        } else {
            runningPeakRef = max(floorRef, runningPeakRef * 0.985 + framePeak * 0.015)
        }
        let invRef = 1.0 / max(floorRef, runningPeakRef)

        // Normalized soft-knee curve: unlike raw (1 - exp(-k*x))^p which capped peaks around 0.71,
        // normalizing by drive maps real musical peaks cleanly to 1.0 with a light noise gate.
        let drive: Float = 1.45
        let knee: Float = 1.85
        let kneeNorm: Float = 1.0 / (1.0 - expf(-knee * drive))
        let gate: Float = 0.05
        for i in 0 ..< Self.bandCount {
            let scaled = rawBands[i] * invRef * drive
            let rawComp = min(1.0, max(0.0, (1.0 - expf(-knee * scaled)) * kneeNorm))
            let gated = max(0.0, (rawComp - gate) / (1.0 - gate))
            let shaped = powf(gated, 1.15)
            let prev = smoothedBands[i]
            let coeff: Float = shaped > prev ? 0.82 : 0.24
            smoothedBands[i] = prev + (shaped - prev) * coeff
        }

        lock.withLock { st in
            guard st.generation == gen else { return }
            for i in 0 ..< Self.bandCount {
                st.publishedBands[i] = smoothedBands[i]
            }
        }
    }

    private func runRealFFT(
        setup: FFTSetup,
        log2n: vDSP_Length,
        size: Int,
        input: inout [Float],
        real: inout [Float],
        imag: inout [Float],
        magnitudes: inout [Float],
    ) {
        let half = size / 2
        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                guard let rp = rBuf.baseAddress, let ip = iBuf.baseAddress else { return }
                var split = DSPSplitComplex(realp: rp, imagp: ip)
                input.withUnsafeBytes { rawBytes in
                    let complexPtr = rawBytes.bindMemory(to: DSPComplex.self)
                    if let base = complexPtr.baseAddress {
                        vDSP_ctoz(base, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                // Packed Nyquist lives in imag[0]; clear it so DC/Nyquist never skew low bins.
                ip[0] = 0
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(half))
            }
        }
        // Convert squared magnitude -> normalized amplitude (compensate Hann coherent gain ~0.5).
        var s = 4.0 / Float(size)
        var count = Int32(half)
        magnitudes.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vvsqrtf(ptr, ptr, &count)
            vDSP_vsmul(ptr, 1, &s, ptr, 1, vDSP_Length(half))
        }
    }
}
