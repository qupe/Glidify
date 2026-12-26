//
//  CircularVisualizerArtwork.swift
//  Glidify
//
//  Clean-room MIT fullscreen circular album artwork with two crisp adaptive modes
//  switched directly from the dual Liquid Glass capsule in the top bar:
//  - `bars`: grounded frosted-glass radial bars (batched single-path GPU draw).
//  - `aura`: light, airy backlit-glass halo (single merged Metal blur pass).
//
//  Optimized for locked 60/120fps ProMotion morphing:
//  - Zero dynamic `.shadow()` offscreen rasterization on the morphing cover
//    (uses a fast zero-cost RadialGradient backing shadow instead).
//  - Single unified Path + LinearGradient draw for all 64 bars (instead of 64 shaders).
//  - Zero blur pass on bars (soft thin additive halo stroke only).
//  - Single merged offscreen blur pass for Aura instead of two stacked Retina blurs.
//

import Accelerate
import AppKit
import ImageIO
import SwiftUI

// MARK: - Visualizer Styles (dual button capsule in the top bar)

enum CircularVisualizerStyle: String, CaseIterable, Identifiable {
    case bars
    case aura

    var id: String { rawValue }
}

// MARK: - HSB Color Helper

private struct HSBColor {
    var h: Double
    var s: Double
    var b: Double

    static func from(_ color: Color) -> HSBColor {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.white
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return HSBColor(h: Double(h), s: Double(s), b: Double(b))
    }

    func hueDistance(to other: HSBColor) -> Double {
        let d = abs(h - other.h).truncatingRemainder(dividingBy: 1.0)
        return min(d, 1.0 - d)
    }

    func distance(to other: HSBColor) -> Double {
        let hd = hueDistance(to: other) * 2.5
        let sd = s - other.s
        let bd = b - other.b
        return sqrt(hd * hd + sd * sd + bd * bd)
    }

    func blended(to target: HSBColor, t: Double) -> HSBColor {
        var dh = target.h - h
        if dh > 0.5 { dh -= 1.0 }
        if dh < -0.5 { dh += 1.0 }
        var nh = (h + dh * t).truncatingRemainder(dividingBy: 1.0)
        if nh < 0 { nh += 1.0 }
        return HSBColor(h: nh, s: s + (target.s - s) * t, b: b + (target.b - b) * t)
    }

    func color(opacity: Double = 1.0) -> Color {
        Color(hue: h, saturation: s, brightness: b, opacity: opacity)
    }

    func cgColor(opacity: Double = 1.0) -> CGColor {
        (NSColor(hue: h, saturation: s, brightness: b, alpha: opacity).usingColorSpace(.sRGB) ?? .white).cgColor
    }

    func rgbComponents() -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let clampedB = max(0.0, min(1.0, b))
        let clampedS = max(0.0, min(1.0, s))
        if clampedS <= 0.0001 {
            let v = CGFloat(clampedB)
            return (v, v, v)
        }
        var wrappedH = h.truncatingRemainder(dividingBy: 1.0)
        if wrappedH < 0 { wrappedH += 1.0 }
        let sector = wrappedH * 6.0
        let idx = Int(floor(sector)) % 6
        let f = sector - floor(sector)
        let p = clampedB * (1.0 - clampedS)
        let q = clampedB * (1.0 - f * clampedS)
        let t = clampedB * (1.0 - (1.0 - f) * clampedS)
        switch idx {
        case 0: return (CGFloat(clampedB), CGFloat(t), CGFloat(p))
        case 1: return (CGFloat(q), CGFloat(clampedB), CGFloat(p))
        case 2: return (CGFloat(p), CGFloat(clampedB), CGFloat(t))
        case 3: return (CGFloat(p), CGFloat(q), CGFloat(clampedB))
        case 4: return (CGFloat(t), CGFloat(p), CGFloat(clampedB))
        default: return (CGFloat(clampedB), CGFloat(p), CGFloat(q))
        }
    }

    nonisolated static func fromRGB(r: Double, g: Double, b: Double) -> HSBColor {
        let mx = max(r, max(g, b))
        let mn = min(r, min(g, b))
        let delta = mx - mn
        var hue = 0.0
        if delta > 0.00001 {
            if mx == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
            } else if mx == g {
                hue = ((b - r) / delta) + 2.0
            } else {
                hue = ((r - g) / delta) + 4.0
            }
            hue /= 6.0
            if hue < 0 { hue += 1.0 }
        }
        let sat = mx > 0.00001 ? delta / mx : 0.0
        return HSBColor(h: hue, s: max(0, min(1, sat)), b: max(0, min(1, mx)))
    }

    func with(saturation newS: Double? = nil, brightness newB: Double? = nil) -> HSBColor {
        HSBColor(h: h, s: max(0, min(1, newS ?? s)), b: max(0, min(1, newB ?? b)))
    }
}

// MARK: - Per-Angle Rim Color & Blurred-Edge Cache (center-cropped to match circular artwork mask)

private struct ArtworkEdgeExtracted: @unchecked Sendable {
    let colors: [HSBColor]
    let blurredRim: CGImage?
}

@MainActor
private struct ArtworkEdgeCached {
    let colors: [HSBColor]
    let blurredRimImage: Image?
}

@MainActor
private final class RimColorCache {
    static let shared = RimColorCache()
    private static let maxEntries = 64

    private var storage: [String: ArtworkEdgeCached] = [:]
    private var order: [String] = []

    func entry(for key: String?) -> ArtworkEdgeCached? {
        guard let key else { return nil }
        return storage[key]
    }

    func store(_ entry: ArtworkEdgeCached, for key: String) {
        if storage[key] == nil {
            order.append(key)
            if order.count > Self.maxEntries, let oldest = order.first {
                order.removeFirst()
                storage.removeValue(forKey: oldest)
            }
        }
        storage[key] = entry
    }
}

nonisolated private func buildBlurredRimImage(from decoded: CGImage, colorSpace: CGColorSpace) -> CGImage? {
    let dim = 160
    let bytesPerRow = dim * 4
    let byteCount = bytesPerRow * dim
    var src = [UInt8](repeating: 0, count: byteCount)
    var dst = [UInt8](repeating: 0, count: byteCount)

    let drawn: Bool = src.withUnsafeMutableBytes { rawBuf in
        guard let ptr = rawBuf.baseAddress,
              let ctx = CGContext(
                  data: ptr,
                  width: dim,
                  height: dim,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
              )
        else { return false }
        ctx.interpolationQuality = .medium
        let srcW = Double(decoded.width)
        let srcH = Double(decoded.height)
        guard srcW > 0, srcH > 0 else { return false }
        let scale = max(Double(dim) / srcW, Double(dim) / srcH)
        let drawW = srcW * scale
        let drawH = srcH * scale
        ctx.draw(decoded, in: CGRect(x: (Double(dim) - drawW) * 0.5, y: (Double(dim) - drawH) * 0.5, width: drawW, height: drawH))
        return true
    }
    guard drawn else { return nil }

    // [7, 7, 7] edge-extended box blur (~3.5px sigma -> ~8pt on a 360pt cover, soft rim without smearing art).
    let flags = vImage_Flags(kvImageEdgeExtend)
    src.withUnsafeMutableBytes { srcRaw in
        dst.withUnsafeMutableBytes { dstRaw in
            guard let srcPtr = srcRaw.baseAddress, let dstPtr = dstRaw.baseAddress else { return }
            var bufA = vImage_Buffer(data: srcPtr, height: vImagePixelCount(dim), width: vImagePixelCount(dim), rowBytes: bytesPerRow)
            var bufB = vImage_Buffer(data: dstPtr, height: vImagePixelCount(dim), width: vImagePixelCount(dim), rowBytes: bytesPerRow)
            vImageBoxConvolve_ARGB8888(&bufA, &bufB, nil, 0, 0, 7, 7, nil, flags)
            vImageBoxConvolve_ARGB8888(&bufB, &bufA, nil, 0, 0, 7, 7, nil, flags)
            vImageBoxConvolve_ARGB8888(&bufA, &bufB, nil, 0, 0, 7, 7, nil, flags)
        }
    }

    // Radial smoothstep mask: full crisp 0..90% artwork, soft rim blur across 90..99.5% so fade hits blurred pixels.
    let invDim = 1.0 / Double(dim)
    for y in 0 ..< dim {
        let dy = (Double(y) + 0.5) * invDim - 0.5
        let rowOff = y * bytesPerRow
        for x in 0 ..< dim {
            let dx = (Double(x) + 0.5) * invDim - 0.5
            let rn = sqrt(dx * dx + dy * dy) * 2.0
            let off = rowOff + x * 4
            if rn <= 0.90 {
                dst[off] = 0
                dst[off + 1] = 0
                dst[off + 2] = 0
                dst[off + 3] = 0
            } else if rn < 0.995 {
                let t = (rn - 0.90) / (0.995 - 0.90)
                let maskA = t * t * (3.0 - 2.0 * t)
                dst[off] = UInt8(Double(dst[off]) * maskA + 0.5)
                dst[off + 1] = UInt8(Double(dst[off + 1]) * maskA + 0.5)
                dst[off + 2] = UInt8(Double(dst[off + 2]) * maskA + 0.5)
                dst[off + 3] = UInt8(Double(dst[off + 3]) * maskA + 0.5)
            }
        }
    }

    let data = Data(dst)
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(
        width: dim,
        height: dim,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent,
    )
}

nonisolated private func extractArtworkRimColors(from data: Data, count: Int) -> ArtworkEdgeExtracted? {
    guard count > 0,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let decoded = CGImageSourceCreateThumbnailAtIndex(
              source,
              0,
              [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 200,
                  kCGImageSourceShouldCacheImmediately: false,
              ] as CFDictionary,
          )
    else { return nil }

    let dim = 96
    let bytesPerRow = dim * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * dim)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let drawn: Bool = pixels.withUnsafeMutableBytes { rawBuf in
        guard let ptr = rawBuf.baseAddress,
              let ctx = CGContext(
                  data: ptr,
                  width: dim,
                  height: dim,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
              )
        else { return false }
        ctx.interpolationQuality = .medium
        // Center-crop aspect fill to match CoverArtworkCrossfadeView.
        let srcW = Double(decoded.width)
        let srcH = Double(decoded.height)
        guard srcW > 0, srcH > 0 else { return false }
        let scale = max(Double(dim) / srcW, Double(dim) / srcH)
        let drawW = srcW * scale
        let drawH = srcH * scale
        let drawX = (Double(dim) - drawW) * 0.5
        let drawY = (Double(dim) - drawH) * 0.5
        ctx.draw(decoded, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
        return true
    }
    guard drawn else { return nil }

    // Sample closely along the circular rim with small angular spread to ignore thin border lettering.
    // Bitmap row 0 is visual top (sin = -1), matching the flipped NSView angle formula pixel-for-pixel.
    let radii: [(r: Double, w: Double)] = [(0.40, 0.25), (0.45, 0.45), (0.485, 0.30)]
    let angOffsets: [Double] = [-0.05, 0.0, 0.05]
    var rBins = [Double](repeating: 0, count: count)
    var gBins = [Double](repeating: 0, count: count)
    var bBins = [Double](repeating: 0, count: count)

    for i in 0 ..< count {
        let baseAngle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
        var rSum = 0.0, gSum = 0.0, bSum = 0.0, wSum = 0.0
        for ring in radii {
            for dAng in angOffsets {
                let a = baseAngle + dAng
                let px = max(0, min(dim - 1, Int((0.5 + cos(a) * ring.r) * Double(dim - 1) + 0.5)))
                let py = max(0, min(dim - 1, Int((0.5 + sin(a) * ring.r) * Double(dim - 1) + 0.5)))
                let off = py * bytesPerRow + px * 4
                let alpha = Double(pixels[off + 3]) / 255.0
                if alpha > 0.05 {
                    rSum += (Double(pixels[off]) / 255.0 / alpha) * ring.w
                    gSum += (Double(pixels[off + 1]) / 255.0 / alpha) * ring.w
                    bSum += (Double(pixels[off + 2]) / 255.0 / alpha) * ring.w
                    wSum += ring.w
                }
            }
        }
        if wSum > 0 {
            rBins[i] = max(0, min(1, rSum / wSum))
            gBins[i] = max(0, min(1, gSum / wSum))
            bBins[i] = max(0, min(1, bSum / wSum))
        }
    }

    // Gentle circular smoothing (~10 deg Gaussian sigma): blends small dark text while keeping exact rim direction.
    var rScratch = rBins, gScratch = gBins, bScratch = bBins
    for _ in 0 ..< 6 {
        for i in 0 ..< count {
            let l = (i + count - 1) % count
            let r = (i + 1) % count
            rScratch[i] = (rBins[l] + 2.0 * rBins[i] + rBins[r]) * 0.25
            gScratch[i] = (gBins[l] + 2.0 * gBins[i] + gBins[r]) * 0.25
            bScratch[i] = (bBins[l] + 2.0 * bBins[i] + bBins[r]) * 0.25
        }
        swap(&rBins, &rScratch)
        swap(&gBins, &gScratch)
        swap(&bBins, &bScratch)
    }

    // Light 8% mean pull softens isolated border speckles without flattening directional colors.
    let invCount = 1.0 / Double(count)
    let meanR = rBins.reduce(0, +) * invCount
    let meanG = gBins.reduce(0, +) * invCount
    let meanB = bBins.reduce(0, +) * invCount
    let meanPull = 0.08

    let colors = (0 ..< count).map { i in
        let rr = rBins[i] + (meanR - rBins[i]) * meanPull
        let gg = gBins[i] + (meanG - gBins[i]) * meanPull
        let bb = bBins[i] + (meanB - bBins[i]) * meanPull
        return HSBColor.fromRGB(r: rr, g: gg, b: bb)
    }
    let blurredRim = buildBlurredRimImage(from: decoded, colorSpace: colorSpace)
    return ArtworkEdgeExtracted(colors: colors, blurredRim: blurredRim)
}

// MARK: - Critically Damped Scalar Spring (velocity = 0 on Frame 1 -> zero snap)

private struct SmoothSpring {
    var value: Double
    var velocity: Double = 0

    mutating func step(target: Double, dt: Double, stiffness: Double, damping: Double) {
        let clampedDt = min(max(dt, 0.001), 0.04)
        let sub = clampedDt * 0.5
        for _ in 0 ..< 2 {
            let disp = value - target
            let accel = -stiffness * disp - damping * velocity
            velocity += accel * sub
            value += velocity * sub
        }
        if abs(value - target) < 0.001 && abs(velocity) < 0.004 {
            value = target
            velocity = 0
        }
    }
}

// MARK: - Frame-Synced Visualizer Driver

@MainActor
private final class VisualizerRingDriver {
    static let barCount = 64
    static let halfCount = barCount / 2

    private(set) var displayBars: [Double] = Array(repeating: 0, count: barCount)
    private(set) var smoothedHaloLevels: [Double] = Array(repeating: 0, count: barCount)
    private(set) var avgEnergy: Double = 0
    private(set) var presenceSpring = SmoothSpring(value: 0)
    private(set) var playPresenceSpring = SmoothSpring(value: 0) // 0 = paused/dissolved, 1 = playing/bloomed
    private(set) var styleSpring = SmoothSpring(value: 0) // 0 = bars, 1 = aura
    private(set) var colorA = HSBColor(h: 0.56, s: 0.35, b: 0.80)
    private(set) var colorB = HSBColor(h: 0.61, s: 0.32, b: 0.78)
    private(set) var edgeColors: [HSBColor] = Array(repeating: HSBColor(h: 0.58, s: 0.32, b: 0.80), count: barCount)
    private(set) var lightMix: Double = 0.5
    private(set) var isSettled = true

    private var didSeedVisuals = false
    private var audioWakeProgress: Double = 0
    private var dryAudioDuration: Double = 0
    private var rawBands: [Float] = Array(repeating: 0, count: SpectrumAnalyzer.bandCount)
    private var resampled: [Double] = Array(repeating: 0, count: halfCount)
    private var scratch: [Double] = Array(repeating: 0, count: barCount)
    private var lastTimestamp: TimeInterval?

    var ringPresence: Double { max(0.0, min(1.0, presenceSpring.value)) }
    var playPresence: Double { max(0.0, min(1.0, playPresenceSpring.value)) }
    var styleBlend: Double { max(0.0, min(1.0, styleSpring.value)) }

    private static func fallbackEdgeColor(for index: Int, colorA: HSBColor, colorB: HSBColor) -> HSBColor {
        let angle = Double.pi * 0.5 - (Double(index) + 0.5) / Double(barCount) * Double.pi * 2.0
        let t = 0.5 - 0.5 * sin(angle) // 0 = bottom (colorA), 1 = top (colorB)
        return colorA.blended(to: colorB, t: t)
    }

    func snapColors(
        targetColorA: HSBColor,
        targetColorB: HSBColor,
        targetEdgeColors: [HSBColor],
        targetLightMix: Double,
    ) {
        let hasEdgeTargets = targetEdgeColors.count == Self.barCount
        colorA = targetColorA
        colorB = targetColorB
        for i in 0 ..< Self.barCount {
            edgeColors[i] = hasEdgeTargets
                ? targetEdgeColors[i]
                : Self.fallbackEdgeColor(for: i, colorA: targetColorA, colorB: targetColorB)
        }
        lightMix = targetLightMix
        lastTimestamp = nil
    }

    func step(
        at now: TimeInterval,
        showRing: Bool,
        isPlaying: Bool,
        style: CircularVisualizerStyle,
        targetColorA: HSBColor,
        targetColorB: HSBColor,
        targetEdgeColors: [HSBColor],
        targetLightMix: Double,
    ) {
        let dt: Double
        if let prev = lastTimestamp {
            dt = min(max(now - prev, 0.001), 0.04)
        } else {
            dt = 1.0 / 60.0
        }
        lastTimestamp = now

        let targetPresence: Double = showRing ? 1.0 : 0.0
        let targetPlay: Double = (showRing && isPlaying) ? 1.0 : 0.0
        let targetStyle: Double = style == .aura ? 1.0 : 0.0
        let hasEdgeTargets = targetEdgeColors.count == Self.barCount

        if !didSeedVisuals {
            presenceSpring = SmoothSpring(value: targetPresence)
            playPresenceSpring = SmoothSpring(value: targetPlay)
            styleSpring = SmoothSpring(value: targetStyle)
            colorA = targetColorA
            colorB = targetColorB
            for i in 0 ..< Self.barCount {
                edgeColors[i] = hasEdgeTargets
                    ? targetEdgeColors[i]
                    : Self.fallbackEdgeColor(for: i, colorA: targetColorA, colorB: targetColorB)
            }
            lightMix = targetLightMix
            didSeedVisuals = true
        } else {
            presenceSpring.step(target: targetPresence, dt: dt, stiffness: 185.0, damping: 27.2)
            // Silky bloom on Play (95 / 19.5), long velvety exhale dissolve on Pause (52 / 14.4).
            let playStiff = targetPlay > playPresenceSpring.value ? 95.0 : 52.0
            let playDamp = targetPlay > playPresenceSpring.value ? 19.5 : 14.4
            playPresenceSpring.step(target: targetPlay, dt: dt, stiffness: playStiff, damping: playDamp)
            if showRing {
                styleSpring.step(target: targetStyle, dt: dt, stiffness: 165.0, damping: 25.7)
            } else {
                styleSpring = SmoothSpring(value: targetStyle)
            }
            let colorStep = 1.0 - exp(-dt / 0.28)
            colorA = colorA.blended(to: targetColorA, t: colorStep)
            colorB = colorB.blended(to: targetColorB, t: colorStep)
            for i in 0 ..< Self.barCount {
                let target = hasEdgeTargets
                    ? targetEdgeColors[i]
                    : Self.fallbackEdgeColor(for: i, colorA: targetColorA, colorB: targetColorB)
                edgeColors[i] = edgeColors[i].blended(to: target, t: colorStep)
            }
            lightMix += (targetLightMix - lightMix) * colorStep
        }

        let audioFresh = showRing && isPlaying && SpectrumAnalyzer.shared.copyBands(into: &rawBands)
        if audioFresh {
            dryAudioDuration = 0
            // Smoothstep ramp-in from 0 over ~0.62s so first Play/enable blooms gently instead of spiking.
            audioWakeProgress = min(1.0, audioWakeProgress + dt / 0.62)
        } else {
            dryAudioDuration += dt
            if !showRing || !isPlaying || dryAudioDuration > 0.12 {
                audioWakeProgress = max(0.0, audioWakeProgress - dt / 0.22)
            }
        }
        let wakeEase = audioWakeProgress * audioWakeProgress * (3.0 - 2.0 * audioWakeProgress)
        if audioFresh {
            resampleBassExpanded(from: rawBands, into: &resampled)
        } else {
            for i in 0 ..< Self.halfCount { resampled[i] = 0 }
        }

        let barDt = min(dt, 0.033)
        let attackTau = 0.068 - (0.068 - 0.026) * wakeEase
        var maxBar = 0.0
        var sumEnergy = 0.0
        for i in 0 ..< Self.halfCount {
            let target = audioFresh ? min(1.0, resampled[i] * wakeEase) : 0.0
            let prev = displayBars[i]
            let tau = target > prev ? attackTau : 0.090
            let next = prev + (target - prev) * (1.0 - exp(-barDt / tau))
            let val = next < 0.002 ? 0.0 : min(1.0, next)
            displayBars[i] = val
            displayBars[Self.barCount - 1 - i] = val
            if val > maxBar { maxBar = val }
            sumEnergy += val
        }
        let targetAvg = sumEnergy / Double(max(1, Self.halfCount))
        avgEnergy += (targetAvg - avgEnergy) * (1.0 - exp(-dt / (targetAvg > avgEnergy ? 0.05 : 0.14)))

        let n = Self.barCount
        for i in 0 ..< n {
            smoothedHaloLevels[i] = displayBars[i]
        }
        smoothCircular(&smoothedHaloLevels, passes: 2)

        var edgeColorDist = 0.0
        for i in stride(from: 0, to: n, by: 8) {
            let target = hasEdgeTargets
                ? targetEdgeColors[i]
                : Self.fallbackEdgeColor(for: i, colorA: targetColorA, colorB: targetColorB)
            edgeColorDist = max(edgeColorDist, edgeColors[i].distance(to: target))
        }
        let colorDist = colorA.distance(to: targetColorA) + colorB.distance(to: targetColorB) + abs(targetLightMix - lightMix) + edgeColorDist
        isSettled = (!showRing || !isPlaying)
            && maxBar < 0.003
            && avgEnergy < 0.003
            && colorDist < 0.006
            && abs(targetPresence - presenceSpring.value) < 0.002
            && abs(presenceSpring.velocity) < 0.005
            && abs(targetPlay - playPresenceSpring.value) < 0.002
            && abs(playPresenceSpring.velocity) < 0.005
            && abs(targetStyle - styleSpring.value) < 0.002
            && abs(styleSpring.velocity) < 0.005
        if isSettled {
            lastTimestamp = nil
        }
    }

    private func smoothCircular(_ buffer: inout [Double], passes: Int) {
        let n = Self.barCount
        for _ in 0 ..< passes {
            for i in 0 ..< n {
                let l = buffer[(i + n - 1) % n]
                let c = buffer[i]
                let r = buffer[(i + 1) % n]
                scratch[i] = (l + 2.0 * c + r) * 0.25
            }
            swap(&buffer, &scratch)
        }
    }

    private func resampleBassExpanded(from source: [Float], into dest: inout [Double]) {
        let count = dest.count
        guard count > 0, !source.isEmpty else { return }
        let lastSrc = Double(source.count - 1)
        let bassArc = 0.46
        let bassBand = 0.30

        func sample(_ pos: Double) -> Double {
            let clamped = max(0, min(lastSrc, pos))
            let lo = Int(floor(clamped))
            let hi = min(source.count - 1, lo + 1)
            let f = clamped - Double(lo)
            return Double(source[lo]) * (1.0 - f) + Double(source[hi]) * f
        }

        func srcPos(for index: Int) -> Double {
            let u = count == 1 ? 0.0 : Double(index) / Double(count - 1)
            let warped = u <= bassArc
                ? (u / bassArc) * bassBand
                : bassBand + ((u - bassArc) / (1.0 - bassArc)) * (1.0 - bassBand)
            return warped * lastSrc
        }

        for i in 0 ..< count {
            let p = srcPos(for: i)
            let lo = i == 0 ? 0.0 : (srcPos(for: i - 1) + p) * 0.5
            let hi = i == count - 1 ? lastSrc : (p + srcPos(for: i + 1)) * 0.5
            let centerVal = sample(p)
            var peak = centerVal
            if hi - lo > 1.0 {
                let first = max(0, Int(ceil(lo)))
                let last = min(source.count - 1, Int(floor(hi)))
                if first <= last {
                    for s in first ... last {
                        peak = max(peak, Double(source[s]))
                    }
                }
            }
            dest[i] = min(1.0, max(0.0, 0.58 * peak + 0.42 * centerVal))
        }
    }
}

// MARK: - Animatable Size-Locked Visualizer Core

private func buildEdgeFeatherMaskImage() -> Image? {
    let dim = 256
    let bytesPerRow = dim * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * dim)
    let invDim = 1.0 / Double(dim)

    // Minimal outer edge feather (0..94% fully solid, 94..99.5% soft dissolve — keeps cover generous).
    for y in 0 ..< dim {
        let dy = (Double(y) + 0.5) * invDim - 0.5
        let rowOff = y * bytesPerRow
        for x in 0 ..< dim {
            let dx = (Double(x) + 0.5) * invDim - 0.5
            let rn = sqrt(dx * dx + dy * dy) * 2.0
            let alpha: Double
            if rn <= 0.94 {
                alpha = 1.0
            } else if rn >= 0.995 {
                alpha = 0.0
            } else {
                let t = (rn - 0.94) / (0.995 - 0.94)
                let sm = t * t * (3.0 - 2.0 * t)
                alpha = 1.0 - sm
            }
            pixels[rowOff + x * 4 + 3] = UInt8(max(0.0, min(255.0, alpha * 255.0 + 0.5)))
        }
    }

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let data = Data(pixels)
    guard let provider = CGDataProvider(data: data as CFData),
          let cg = CGImage(
              width: dim,
              height: dim,
              bitsPerComponent: 8,
              bitsPerPixel: 32,
              bytesPerRow: bytesPerRow,
              space: colorSpace,
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
              provider: provider,
              decode: nil,
              shouldInterpolate: true,
              intent: .defaultIntent,
          )
    else { return nil }
    return Image(decorative: cg, scale: 1.0)
}

private struct CircularVisualizerBody: View, Animatable {
    private static let edgeFeatherMask: Image? = buildEdgeFeatherMaskImage()
    var animatableSize: CGFloat
    let driver: VisualizerRingDriver
    let image: Image?
    let edgeBlurImage: Image?
    let edgeBlurKey: String?
    let artKey: String?
    let primaryColor: Color
    let targetA: HSBColor
    let targetB: HSBColor
    let targetEdgeColors: [HSBColor]
    let targetLight: Double
    let isPlaying: Bool
    let visualizerEnabled: Bool
    let style: CircularVisualizerStyle
    let isAnimatingEnabled: Bool
    let shouldRun: Bool
    var snapGeneration: UInt64 = 0

    var animatableData: CGFloat {
        get { animatableSize }
        set { animatableSize = newValue }
    }

    var body: some View {
        let liveSize = max(120, animatableSize)

        // Use native display cadence (`minimumInterval: nil`) instead of `1.0 / 60.0`: on 60Hz panels,
        // `1.0 / 60.0` drops every frame that arrives ~0.2ms early -> uneven 30/60 (~40fps) cadence.
        TimelineView(.animation(minimumInterval: nil, paused: !shouldRun)) { context in
            let _ = driver.step(
                at: context.date.timeIntervalSinceReferenceDate,
                showRing: visualizerEnabled,
                isPlaying: isPlaying && isAnimatingEnabled,
                style: style,
                targetColorA: targetA,
                targetColorB: targetB,
                targetEdgeColors: targetEdgeColors,
                targetLightMix: targetLight,
            )
            let p = driver.ringPresence
            let pp = driver.playPresence
            let sb = driver.styleBlend
            let lm = driver.lightMix
            let bars = driver.displayBars
            let auraLevels = driver.smoothedHaloLevels
            let avgE = driver.avgEnergy
            let colA = driver.colorA
            let colB = driver.colorB
            let edgeCols = driver.edgeColors
            let canvasSide = liveSize * 1.40
            let coverScale = max(0.01, 1.0 - 0.10 * CGFloat(p))
            let renderedSize = liveSize * coverScale
            let artHalf = Double(renderedSize) * 0.5
            let outerRadius = Double(liveSize) * 0.560
            // Scale a constant-size cover via GPU `.scaleEffect` with `.circular` cornerRadius so
            // Square <-> Circle never reallocates the 640x640 artwork texture or squircle mask per frame.
            let unscaledCornerR = 14.0 + (Double(liveSize) * 0.5 - 14.0) * p
            let shape = RoundedRectangle(cornerRadius: CGFloat(unscaledCornerR), style: .circular)

            let activeShadowOpacity = 0.42 * (1.0 - p)
            // Delay the circular rim blur and edge feather until the rounded corners have nearly
            // tucked into the circle; otherwise mid-morph corners outside the circle fade translucent.
            let featherT = max(0.0, min(1.0, (p - 0.92) / (0.99 - 0.92)))
            let edgeFeather = featherT * featherT * (3.0 - 2.0 * featherT)
            let edgeBlurOpacity = edgeFeather

            ZStack {
                // Square-mode glow halo (skipped once fully circular to avoid redundant full-frame gradient work)
                if p < 0.999 {
                    Circle()
                        .fill(
                            RadialGradient(
                                stops: [
                                    .init(color: primaryColor.opacity(0.75), location: 0.0),
                                    .init(color: primaryColor.opacity(0.28), location: 0.52),
                                    .init(color: .clear, location: 1.0),
                                ],
                                center: .center,
                                startRadius: 0,
                                endRadius: liveSize * 0.72,
                            ),
                        )
                        .frame(width: liveSize * 1.44, height: liveSize * 1.44)
                        .opacity(0.46 * (1.0 - p))
                        .allowsHitTesting(false)
                }

                VisualizerRingView(
                    snapshot: VisualizerRenderSnapshot(
                        artHalf: artHalf,
                        outerRadius: outerRadius,
                        presence: p,
                        playPresence: pp,
                        styleBlend: sb,
                        lightMix: lm,
                        avgEnergy: avgE,
                        bars: bars,
                        auraLevels: auraLevels,
                        colorA: colA,
                        colorB: colB,
                        edgeColors: edgeCols,
                    ),
                )
                .frame(width: canvasSide, height: canvasSide)
                .allowsHitTesting(false)

                // Constant-size radial shadow scaled on GPU (zero gradient re-rasterization during morph).
                Circle()
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(color: .black.opacity(activeShadowOpacity), location: 0.55),
                                .init(color: .black.opacity(activeShadowOpacity * 0.38), location: 0.78),
                                .init(color: .clear, location: 1.0),
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: liveSize * 0.68,
                        ),
                    )
                    .frame(width: liveSize * 1.36, height: liveSize * 1.36)
                    .scaleEffect(coverScale)
                    .offset(y: 12 * (1.0 - CGFloat(p)))
                    .allowsHitTesting(false)

                CoverArtworkCrossfadeView(
                    image: image,
                    edgeBlurImage: edgeBlurImage,
                    edgeBlurKey: edgeBlurKey,
                    edgeBlurOpacity: edgeBlurOpacity,
                    artKey: artKey,
                    side: liveSize,
                    snapGeneration: snapGeneration,
                )
                .frame(width: liveSize, height: liveSize)
                .clipShape(shape)
                .mask {
                    if edgeFeather > 0.004, let maskImg = Self.edgeFeatherMask {
                        // Layer opaque base `(1 - edgeFeather)` over `maskImg` so alpha = (1 - f) + f*m:
                        // center (m=1) stays 1.0 throughout every Square/Bars/Aura morph.
                        ZStack {
                            maskImg
                                .resizable()
                                .interpolation(.high)
                                .frame(width: liveSize, height: liveSize)
                            Color.black.opacity(1.0 - edgeFeather)
                        }
                    } else {
                        Rectangle()
                    }
                }
                .scaleEffect(coverScale)
                .scaleEffect(isPlaying ? 1.0 : 0.95)
                .animation(.spring(response: 0.35, dampingFraction: 0.82), value: isPlaying)
            }
        }
        .frame(width: liveSize, height: liveSize)
        .allowsHitTesting(false)
    }
}

// MARK: - Opaque Zero-Dip Artwork Crossfade (prevents bar feet bleeding through during skips)

private struct CoverArtworkCrossfadeView: View {
    let image: Image?
    let edgeBlurImage: Image?
    let edgeBlurKey: String?
    let edgeBlurOpacity: Double
    let artKey: String?
    let side: CGFloat
    var snapGeneration: UInt64 = 0

    @State private var previousImage: Image?
    @State private var previousEdgeBlur: Image?
    @State private var currentImage: Image?
    @State private var currentEdgeBlur: Image?
    @State private var currentKey: String?
    @State private var reveal: Double = 1.0
    @State private var cleanupTask: Task<Void, Never>?
    @State private var lastSnapGeneration: UInt64 = 0

    var body: some View {
        ZStack {
            Color(red: 0.08, green: 0.08, blue: 0.10)

            if let previousImage {
                ZStack {
                    previousImage
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: side, height: side)
                        .clipped()
                    if let previousEdgeBlur, edgeBlurOpacity > 0.004 {
                        previousEdgeBlur
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: side, height: side)
                            .clipped()
                            .opacity(edgeBlurOpacity)
                    }
                }
                .transaction { $0.animation = nil }
            }

            if let currentImage {
                ZStack {
                    currentImage
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: side, height: side)
                        .clipped()
                    if let currentEdgeBlur, edgeBlurOpacity > 0.004 {
                        currentEdgeBlur
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: side, height: side)
                            .clipped()
                            .opacity(edgeBlurOpacity)
                    }
                }
                .opacity(reveal)
            }
        }
        .frame(width: side, height: side)
        .onAppear {
            lastSnapGeneration = snapGeneration
            if currentImage == nil, let image {
                currentImage = image
                currentEdgeBlur = (edgeBlurKey == artKey) ? edgeBlurImage : nil
                currentKey = artKey
                reveal = 1.0
            }
        }
        .onChange(of: snapGeneration) { _, newGen in
            snapImmediately(to: image, key: artKey, generation: newGen)
        }
        .onChange(of: artKey) { _, newKey in
            if lastSnapGeneration != snapGeneration {
                snapImmediately(to: image, key: newKey, generation: snapGeneration)
            } else {
                transition(to: image, key: newKey)
            }
        }
        .onChange(of: edgeBlurKey) { _, newBlurKey in
            if newBlurKey == currentKey {
                currentEdgeBlur = edgeBlurImage
            }
        }
        .onChange(of: image != nil) { _, hasImage in
            if hasImage && currentImage == nil {
                transition(to: image, key: artKey)
            } else if !hasImage && artKey == nil {
                transition(to: nil, key: nil)
            }
        }
        .onDisappear {
            cleanupTask?.cancel()
            cleanupTask = nil
        }
    }

    private func snapImmediately(to nextImage: Image?, key nextKey: String?, generation: UInt64) {
        cleanupTask?.cancel()
        cleanupTask = nil
        lastSnapGeneration = generation
        let nextBlur = (edgeBlurKey == nextKey) ? edgeBlurImage : nil
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            previousImage = nil
            previousEdgeBlur = nil
            currentImage = nextImage
            currentEdgeBlur = nextBlur
            currentKey = nextKey
            reveal = 1.0
        }
    }

    private func transition(to nextImage: Image?, key nextKey: String?) {
        guard nextKey != currentKey || (nextImage == nil) != (currentImage == nil) else { return }
        cleanupTask?.cancel()
        let nextBlur = (edgeBlurKey == nextKey) ? edgeBlurImage : nil

        // First load on empty state or clearing artwork
        guard let nextImage else {
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                previousImage = currentImage
                previousEdgeBlur = currentEdgeBlur
                currentImage = nil
                currentEdgeBlur = nil
                currentKey = nextKey
                reveal = 1.0
            }
            cleanupTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(360))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.3)) {
                    previousImage = nil
                    previousEdgeBlur = nil
                }
            }
            return
        }

        if currentImage == nil {
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                currentImage = nextImage
                currentEdgeBlur = nextBlur
                currentKey = nextKey
                reveal = 0.0
            }
            withAnimation(.easeInOut(duration: 0.38)) {
                reveal = 1.0
            }
            return
        }

        // Crossfade new cover over opaque previous cover so reveal never dips transparent.
        var noAnim = Transaction()
        noAnim.disablesAnimations = true
        withTransaction(noAnim) {
            previousImage = currentImage
            previousEdgeBlur = currentEdgeBlur
            currentImage = nextImage
            currentEdgeBlur = nextBlur
            currentKey = nextKey
            reveal = 0.0
        }
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.42)) {
                reveal = 1.0
            }
        }
        cleanupTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(460))
            guard !Task.isCancelled else { return }
            previousImage = nil
            previousEdgeBlur = nil
        }
    }
}

// MARK: - Native AppKit Ring Renderer (immune to macOS SwiftUI Canvas shift glitches + 0.04ms Aura blur)

private struct VisualizerRenderSnapshot {
    let artHalf: Double
    let outerRadius: Double
    let presence: Double
    let playPresence: Double
    let styleBlend: Double
    let lightMix: Double
    let avgEnergy: Double
    let bars: [Double]
    let auraLevels: [Double]
    let colorA: HSBColor
    let colorB: HSBColor
    let edgeColors: [HSBColor]
}

private struct VisualizerRingView: NSViewRepresentable {
    let snapshot: VisualizerRenderSnapshot

    func makeNSView(context _: Context) -> VisualizerRingNSView {
        VisualizerRingNSView()
    }

    func updateNSView(_ nsView: VisualizerRingNSView, context _: Context) {
        nsView.update(snapshot: snapshot)
    }
}

private enum VisualizerTrigTable {
    static let count = VisualizerRingDriver.barCount
    static let samplesPerSeg = 2
    static let halfStep = Double.pi / Double(count)
    static let wedgeOverlap = 0.014

    static let barCos: [Double] = (0 ..< count).map { i in
        let angle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
        return cos(angle)
    }
    static let barSin: [Double] = (0 ..< count).map { i in
        let angle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
        return sin(angle)
    }
    static let wedgeA0Cos: [Double] = (0 ..< count).map { i in
        let centerAngle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
        return cos(centerAngle + halfStep + wedgeOverlap)
    }
    static let wedgeA0Sin: [Double] = (0 ..< count).map { i in
        let centerAngle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
        return sin(centerAngle + halfStep + wedgeOverlap)
    }
    static let wedgeA1Cos: [Double] = (0 ..< count).map { i in
        let centerAngle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
        return cos(centerAngle - halfStep - wedgeOverlap)
    }
    static let wedgeA1Sin: [Double] = (0 ..< count).map { i in
        let centerAngle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
        return sin(centerAngle - halfStep - wedgeOverlap)
    }
    static let blobCos: [Double] = (0 ..< (count * samplesPerSeg)).map { idx in
        let seg = idx / samplesPerSeg
        let j = idx % samplesPerSeg
        let t = Double(j) / Double(samplesPerSeg)
        let angle = Double.pi * 0.5 - ((Double(seg) + t + 0.5) / Double(count)) * Double.pi * 2.0
        return cos(angle)
    }
    static let blobSin: [Double] = (0 ..< (count * samplesPerSeg)).map { idx in
        let seg = idx / samplesPerSeg
        let j = idx % samplesPerSeg
        let t = Double(j) / Double(samplesPerSeg)
        let angle = Double.pi * 0.5 - ((Double(seg) + t + 0.5) / Double(count)) * Double.pi * 2.0
        return sin(angle)
    }
}

private final class VisualizerRingNSView: NSView {
    private static let auraDim = 224
    private static let auraBytesPerRow = auraDim * 4
    private static let auraByteCount = auraBytesPerRow * auraDim
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let clearPixel: [UInt8] = [0, 0, 0, 0]
    // Cap steady-state CPU Aura/Bars redraws to ~60 Hz on 120 Hz ProMotion panels while keeping 60 Hz panels drop-free.
    private static let minSteadyFrameInterval: CFTimeInterval = 1.0 / 64.0
    private static let noActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "opacity": NSNull(),
        "hidden": NSNull(),
    ]

    private var snapshot: VisualizerRenderSnapshot?
    private let auraBuffer: UnsafeMutablePointer<UInt8>
    private let auraScratch: UnsafeMutablePointer<UInt8>
    private var auraContext: CGContext?
    private var auraScratchContext: CGContext?
    private let auraLayer = CALayer()
    private let barsView = VisualizerBarsSubView()
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var lastAuraColorKey: Int = 0
    private var cachedOuterLiftBucket: Int = -1
    private var cachedOuterLiftGrad: CGGradient?
    private var lastAuraSignature: Int = 0
    private var lastAuraSize: CGSize = .zero
    private var hasDrawnAuraOnce = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        auraBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.auraByteCount)
        auraScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.auraByteCount)
        auraBuffer.initialize(repeating: 0, count: Self.auraByteCount)
        auraScratch.initialize(repeating: 0, count: Self.auraByteCount)
        auraContext = CGContext(
            data: auraBuffer,
            width: Self.auraDim,
            height: Self.auraDim,
            bitsPerComponent: 8,
            bytesPerRow: Self.auraBytesPerRow,
            space: Self.srgbSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        )
        auraScratchContext = CGContext(
            data: auraScratch,
            width: Self.auraDim,
            height: Self.auraDim,
            bitsPerComponent: 8,
            bytesPerRow: Self.auraBytesPerRow,
            space: Self.srgbSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        )
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        layer?.actions = Self.noActions

        // Normal blend extends the actual artwork rim colors seamlessly without screen-mode washout.
        layer?.allowsGroupOpacity = false
        auraLayer.actions = Self.noActions
        auraLayer.backgroundColor = NSColor.clear.cgColor
        auraLayer.masksToBounds = false
        auraLayer.compositingFilter = nil
        auraLayer.contentsGravity = .resize
        auraLayer.magnificationFilter = .linear
        auraLayer.minificationFilter = .linear
        auraLayer.isHidden = true
        layer?.addSublayer(auraLayer)

        barsView.frame = bounds
        addSubview(barsView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        auraContext = nil
        auraScratchContext = nil
        auraBuffer.deallocate()
        auraScratch.deallocate()
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.setFrameSize(newSize)
        layer?.removeAllAnimations()
        auraLayer.frame = bounds
        barsView.frame = bounds
        CATransaction.commit()
    }

    func update(snapshot next: VisualizerRenderSnapshot) {
        let shouldHide = next.presence <= 0.004
        let isMorphing = abs(next.presence - (snapshot?.presence ?? next.presence)) > 0.0005
            || abs(next.styleBlend - (snapshot?.styleBlend ?? next.styleBlend)) > 0.0005
            || abs(next.artHalf - (snapshot?.artHalf ?? next.artHalf)) > 0.25
        let hasEdgeColorsChanged = (snapshot?.edgeColors.count != next.edgeColors.count)
        let colorKey = computeAuraColorKey(next)
        let colorChanged = (colorKey != lastAuraColorKey)
        let now = CACurrentMediaTime()
        if !shouldHide && !isMorphing && !hasEdgeColorsChanged && !colorChanged && snapshot != nil && (now - lastFrameTimestamp) < Self.minSteadyFrameInterval {
            return
        }
        lastFrameTimestamp = now
        lastAuraColorKey = colorKey
        snapshot = next

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isHidden != shouldHide {
            isHidden = shouldHide
        }
        auraLayer.frame = bounds
        barsView.frame = bounds
        if shouldHide || bounds.width <= 1 || bounds.height <= 1 {
            if !auraLayer.isHidden {
                auraLayer.isHidden = true
                auraLayer.contents = nil
                hasDrawnAuraOnce = false
            }
        } else {
            // Keep a velvety idle-pad mist halo under Bars too (zero sharp circle cut, zero pie slices);
            // switching Bars -> Aura smoothly blooms its audio reach from 0 -> 1.
            let auraAlpha = next.presence
            let auraReach = next.styleBlend
            updateAuraLayer(snapshot: next, alpha: auraAlpha, reachScale: auraReach)
        }
        if shouldHide || next.styleBlend >= 0.996 {
            barsView.isHidden = true
        } else {
            barsView.isHidden = false
            barsView.snapshot = next
            barsView.needsDisplay = true
        }
        CATransaction.commit()
    }

    // MARK: - Artwork-Edge Aura (224x224 vImage [7,7,7] blur matching directional rim colors)

    private func computeAuraColorKey(_ s: VisualizerRenderSnapshot) -> Int {
        var hasher = Hasher()
        hasher.combine(s.edgeColors.count)
        for c in s.edgeColors {
            hasher.combine(Int((c.h * 200).rounded()))
            hasher.combine(Int((c.s * 200).rounded()))
            hasher.combine(Int((c.b * 200).rounded()))
        }
        hasher.combine(Int((s.colorA.h * 200).rounded()))
        hasher.combine(Int((s.colorA.s * 200).rounded()))
        hasher.combine(Int((s.colorA.b * 200).rounded()))
        hasher.combine(Int((s.colorB.h * 200).rounded()))
        hasher.combine(Int((s.colorB.s * 200).rounded()))
        hasher.combine(Int((s.colorB.b * 200).rounded()))
        return hasher.finalize()
    }

    private func computeAuraSignature(_ s: VisualizerRenderSnapshot, alpha: Double, reachScale: Double) -> Int {
        var hasher = Hasher()
        hasher.combine(Int((s.artHalf * 4).rounded()))
        hasher.combine(Int((s.outerRadius * 4).rounded()))
        hasher.combine(Int((s.presence * 500).rounded()))
        hasher.combine(Int((alpha * 500).rounded()))
        hasher.combine(Int((reachScale * 500).rounded()))
        hasher.combine(Int((s.lightMix * 100).rounded()))
        hasher.combine(Int((s.avgEnergy * 200).rounded()))
        for v in s.auraLevels {
            hasher.combine(Int((v * 400).rounded()))
        }
        hasher.combine(computeAuraColorKey(s))
        return hasher.finalize()
    }

    private func outerLiftGradient(lightMix lm: Double) -> CGGradient? {
        let bucket = Int((lm * 20.0).rounded())
        if bucket != cachedOuterLiftBucket || cachedOuterLiftGrad == nil {
            cachedOuterLiftBucket = bucket
            let qLm = Double(bucket) / 20.0
            cachedOuterLiftGrad = CGGradient(
                colorSpace: Self.srgbSpace,
                colorComponents: [
                    1, 1, 1, 0.0,
                    1, 1, 1, CGFloat(0.09 + 0.04 * qLm),
                    1, 1, 1, CGFloat(0.20 + 0.06 * qLm),
                ],
                locations: [0.0, 0.55, 1.0],
                count: 3,
            )
        }
        return cachedOuterLiftGrad
    }

    private func updateAuraLayer(
        snapshot s: VisualizerRenderSnapshot,
        alpha: Double,
        reachScale: Double,
    ) {
        guard let auraCtx = auraContext, let scratchCtx = auraScratchContext else { return }
        let sig = computeAuraSignature(s, alpha: alpha, reachScale: reachScale)
        if hasDrawnAuraOnce && sig == lastAuraSignature && bounds.size == lastAuraSize {
            if auraLayer.isHidden { auraLayer.isHidden = false }
            return
        }
        lastAuraSignature = sig
        lastAuraSize = bounds.size
        hasDrawnAuraOnce = true

        let dim = Self.auraDim
        memset(auraBuffer, 0, Self.auraByteCount)

        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let scaleX = CGFloat(dim) / max(1, bounds.width)
        let scaleY = CGFloat(dim) / max(1, bounds.height)
        let count = VisualizerRingDriver.barCount
        let maxRadialBudget = max(16.0, s.outerRadius - s.artHalf)
        let idlePad = max(3.5, maxRadialBudget * 0.09)
        let reach = max(16.0, maxRadialBudget - idlePad)

        let blob = CGMutablePath()
        let samplesPerSeg = VisualizerTrigTable.samplesPerSeg
        for seg in 0 ..< count {
            let l0 = s.auraLevels[(seg + count - 1) % count]
            let l1 = s.auraLevels[seg]
            let l2 = s.auraLevels[(seg + 1) % count]
            let l3 = s.auraLevels[(seg + 2) % count]
            for j in 0 ..< samplesPerSeg {
                let t = Double(j) / Double(samplesPerSeg)
                let t2 = t * t
                let t3 = t2 * t
                let interp = max(
                    0.0,
                    min(
                        1.0,
                        0.5 * (2.0 * l1 + (l2 - l0) * t + (2.0 * l0 - 5.0 * l1 + 4.0 * l2 - l3) * t2 + (-l0 + 3.0 * l1 - 3.0 * l2 + l3) * t3),
                    ),
                )
                let trigIdx = seg * samplesPerSeg + j
                let shaped = min(1.0, pow(interp, 0.95) * 1.14)
                let r = s.artHalf + (idlePad + shaped * reach * reachScale) * s.presence
                let pt = CGPoint(
                    x: center.x + CGFloat(VisualizerTrigTable.blobCos[trigIdx] * r),
                    y: center.y + CGFloat(VisualizerTrigTable.blobSin[trigIdx] * r),
                )
                if seg == 0 && j == 0 {
                    blob.move(to: pt)
                } else {
                    blob.addLine(to: pt)
                }
            }
        }
        blob.closeSubpath()

        let lm = s.lightMix
        let brightPeak = min(1.0, 0.56 + 0.44 * s.avgEnergy)
        let wedgeRadius = s.outerRadius * 1.15
        let hasEdgeColors = s.edgeColors.count == count

        auraCtx.saveGState()
        // Flip y so visual top aligns with row 0 of the CGImage inside the flipped NSView layer.
        auraCtx.translateBy(x: 0, y: CGFloat(dim))
        auraCtx.scaleBy(x: scaleX, y: -scaleY)
        auraCtx.addPath(blob)
        auraCtx.clip()

        // 1) 64 opaque angular wedges matching the exact rim pixels so the cover itself stretches outward.
        for i in 0 ..< count {
            let col = hasEdgeColors ? s.edgeColors[i] : s.colorA.blended(to: s.colorB, t: 0.5 - 0.5 * VisualizerTrigTable.barSin[i])
            let rgb = col.rgbComponents()
            auraCtx.setFillColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
            auraCtx.beginPath()
            auraCtx.move(to: center)
            auraCtx.addLine(to: CGPoint(x: center.x + CGFloat(VisualizerTrigTable.wedgeA0Cos[i] * wedgeRadius), y: center.y + CGFloat(VisualizerTrigTable.wedgeA0Sin[i] * wedgeRadius)))
            auraCtx.addLine(to: CGPoint(x: center.x + CGFloat(VisualizerTrigTable.wedgeA1Cos[i] * wedgeRadius), y: center.y + CGFloat(VisualizerTrigTable.wedgeA1Sin[i] * wedgeRadius)))
            auraCtx.closePath()
            auraCtx.fillPath()
        }

        // 2) Gentle outward brightening only (0 -> 9% -> 20%) so the cover grows outward and catches light.
        if let outerLiftGrad = outerLiftGradient(lightMix: lm) {
            auraCtx.drawRadialGradient(
                outerLiftGrad,
                startCenter: center,
                startRadius: CGFloat(s.artHalf * 0.96),
                endCenter: center,
                endRadius: CGFloat(s.outerRadius * 1.02),
                options: [.drawsAfterEndLocation],
            )
        }
        auraCtx.restoreGState()

        // [7, 7, 7] box blur at 224x224 (sigma ~3.5px).
        var bufA = vImage_Buffer(
            data: auraBuffer,
            height: vImagePixelCount(dim),
            width: vImagePixelCount(dim),
            rowBytes: Self.auraBytesPerRow,
        )
        var bufB = vImage_Buffer(
            data: auraScratch,
            height: vImagePixelCount(dim),
            width: vImagePixelCount(dim),
            rowBytes: Self.auraBytesPerRow,
        )
        let flags = vImage_Flags(kvImageBackgroundColorFill)
        Self.clearPixel.withUnsafeBufferPointer { bg in
            guard let ptr = bg.baseAddress else { return }
            vImageBoxConvolve_ARGB8888(&bufA, &bufB, nil, 0, 0, 7, 7, ptr, flags)
            vImageBoxConvolve_ARGB8888(&bufB, &bufA, nil, 0, 0, 7, 7, ptr, flags)
            vImageBoxConvolve_ARGB8888(&bufA, &bufB, nil, 0, 0, 7, 7, ptr, flags)
        }

        guard let img = scratchCtx.makeImage() else { return }
        auraLayer.isHidden = false
        // Near-opaque (0.94..1.00) so the cover edge flows into Aura with zero dark backdrop seam.
        auraLayer.opacity = Float(min(1.0, (0.94 + 0.06 * brightPeak) * alpha))
        auraLayer.contents = img
    }
}

private final class VisualizerBarsSubView: NSView {
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    var snapshot: VisualizerRenderSnapshot?

    private struct BarSegment {
        let index: Int
        let p0: CGPoint
        let p1: CGPoint
        let gradStart: CGPoint
        let gradEnd: CGPoint
        let haloStart: CGPoint
        let haloFade: CGFloat
        let haloBucket: Int
    }

    private var segments: [BarSegment] = []
    private var cachedBodyColorKey: Int = 0
    private var cachedBodyGradients: [CGGradient?] = Array(repeating: nil, count: VisualizerRingDriver.barCount)
    private var cachedHaloGradients: [Int: CGGradient] = [:]
    private var cachedBarRGBs: [(r: CGFloat, g: CGFloat, b: CGFloat)] = []

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        segments.reserveCapacity(VisualizerRingDriver.barCount)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        layer?.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "hidden": NSNull(),
        ]
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    private func ensureGradientCache(for s: VisualizerRenderSnapshot, ppEase: Double) {
        let count = VisualizerRingDriver.barCount
        let hasEdgeColors = s.edgeColors.count == count
        let ppBucket = Int((ppEase * 64.0).rounded())

        var hasher = Hasher()
        hasher.combine(ppBucket)
        hasher.combine(hasEdgeColors)
        if hasEdgeColors {
            for c in s.edgeColors {
                hasher.combine(Int((c.h * 200).rounded()))
                hasher.combine(Int((c.s * 200).rounded()))
                hasher.combine(Int((c.b * 200).rounded()))
            }
        } else {
            hasher.combine(Int((s.colorA.h * 200).rounded()))
            hasher.combine(Int((s.colorA.s * 200).rounded()))
            hasher.combine(Int((s.colorA.b * 200).rounded()))
            hasher.combine(Int((s.colorB.h * 200).rounded()))
            hasher.combine(Int((s.colorB.s * 200).rounded()))
            hasher.combine(Int((s.colorB.b * 200).rounded()))
        }
        let key = hasher.finalize()
        guard key != cachedBodyColorKey || cachedBarRGBs.count != count else { return }

        cachedBodyColorKey = key
        cachedHaloGradients.removeAll(keepingCapacity: true)
        cachedBarRGBs.removeAll(keepingCapacity: true)
        let qPP = Double(ppBucket) / 64.0
        let rootAlpha = CGFloat(qPP)
        let tipAlpha = CGFloat(qPP * sqrt(qPP))
        let locs: [CGFloat] = [0.0, 1.0]

        for i in 0 ..< count {
            let root = hasEdgeColors
                ? s.edgeColors[i]
                : s.colorA.blended(to: s.colorB, t: 0.5 - 0.5 * VisualizerTrigTable.barSin[i])
            let tip = root.with(
                saturation: root.s * 0.78,
                brightness: min(1.0, root.b + 0.14 + (1.0 - root.b) * 0.22),
            )
            let rRGB = root.rgbComponents()
            let tRGB = tip.rgbComponents()
            cachedBarRGBs.append(tRGB)
            let bodyComps: [CGFloat] = [
                rRGB.r, rRGB.g, rRGB.b, rootAlpha,
                tRGB.r, tRGB.g, tRGB.b, tipAlpha,
            ]
            cachedBodyGradients[i] = CGGradient(
                colorSpace: Self.srgbSpace,
                colorComponents: bodyComps,
                locations: locs,
                count: 2,
            )
        }
    }

    private func haloGradient(barIndex: Int, bucket: Int) -> CGGradient? {
        let cacheKey = (barIndex << 6) | bucket
        if let hit = cachedHaloGradients[cacheKey] {
            return hit
        }
        let tRGB = cachedBarRGBs[barIndex]
        let fade = CGFloat(bucket) / 32.0
        let comps: [CGFloat] = [
            tRGB.r, tRGB.g, tRGB.b, 0.0,
            tRGB.r, tRGB.g, tRGB.b, fade,
        ]
        guard let grad = CGGradient(
            colorSpace: Self.srgbSpace,
            colorComponents: comps,
            locations: [0.0, 1.0],
            count: 2,
        ) else { return nil }
        cachedHaloGradients[cacheKey] = grad
        return grad
    }

    override func draw(_: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let s = snapshot,
              s.presence > 0.004,
              s.styleBlend < 0.996,
              bounds.width > 1,
              bounds.height > 1
        else { return }

        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let alpha = (1.0 - s.styleBlend) * s.presence
        let reachScale = 1.0 - 0.35 * s.styleBlend

        let count = VisualizerRingDriver.barCount
        let pitch = (2.0 * Double.pi * s.artHalf) / Double(count)
        let barWidth = max(3.0, pitch * 0.64)
        let maxTipR = s.outerRadius - barWidth * 0.5
        let restingBase = max(4.0, (s.outerRadius - s.artHalf) * 0.10)
        let half = count / 2

        let lm = s.lightMix
        let pp = max(0.0, min(1.0, s.playPresence))
        let ppEase = pp * pp * (3.0 - 2.0 * pp)
        guard ppEase > 0.004 else { return }

        ensureGradientCache(for: s, ppEase: ppEase)

        let glowOpacity = (0.08 + (0.11 - 0.08) * lm) * alpha * ppEase * ppEase
        let mainAlpha = (0.94 + 0.06 * lm) * alpha
        let footR = s.artHalf * 0.88
        let gradStartR = s.artHalf * 0.985
        let haloStartR = s.artHalf * 0.96
        let activeRestTipR = min(maxTipR, s.artHalf + restingBase)
        let retractedTipR = s.artHalf - barWidth * 0.40
        let restTipR = retractedTipR + (activeRestTipR - retractedTipR) * ppEase
        let gradSpan = max(28.0, maxTipR - gradStartR)

        segments.removeAll(keepingCapacity: true)
        for i in 0 ..< count {
            let distFromBottom = i < half ? Double(i) : Double(count - 1 - i)
            let t = distFromBottom / Double(max(1, half - 1))
            let available = max(8.0, maxTipR - activeRestTipR)
            let targetTipR = restTipR + available * min(1.0, s.bars[i] * (1.0 - 0.10 * t)) * reachScale
            let drawnTipR = s.artHalf + (targetTipR - s.artHalf) * s.presence
            guard drawnTipR > footR + 0.5 else { continue }
            let cosA = VisualizerTrigTable.barCos[i]
            let sinA = VisualizerTrigTable.barSin[i]
            let p0 = CGPoint(x: center.x + CGFloat(cosA * footR), y: center.y + CGFloat(sinA * footR))
            let p1 = CGPoint(x: center.x + CGFloat(cosA * drawnTipR), y: center.y + CGFloat(sinA * drawnTipR))
            let gradEndR = max(gradStartR + gradSpan, drawnTipR)
            let gradStart = CGPoint(x: center.x + CGFloat(cosA * gradStartR), y: center.y + CGFloat(sinA * gradStartR))
            let gradEnd = CGPoint(x: center.x + CGFloat(cosA * gradEndR), y: center.y + CGFloat(sinA * gradEndR))
            let haloStart = CGPoint(x: center.x + CGFloat(cosA * haloStartR), y: center.y + CGFloat(sinA * haloStartR))
            let haloFade = CGFloat(min(1.0, max(0.0, (drawnTipR - haloStartR - 2.0) / 14.0)))
            let haloBucket = Int((haloFade * 32.0).rounded())
            segments.append(BarSegment(
                index: i,
                p0: p0,
                p1: p1,
                gradStart: gradStart,
                gradEnd: gradEnd,
                haloStart: haloStart,
                haloFade: haloFade,
                haloBucket: haloBucket,
            ))
        }

        // Soft zero-blur additive halo faded from alpha 0 at the rim (skipped until bar clears rim).
        if glowOpacity > 0.002 {
            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            ctx.setAlpha(CGFloat(glowOpacity))
            ctx.setLineWidth(CGFloat(barWidth + 3.6))
            ctx.setLineCap(.round)
            for seg in segments where seg.haloBucket > 0 {
                guard let grad = haloGradient(barIndex: seg.index, bucket: seg.haloBucket) else { continue }
                ctx.saveGState()
                ctx.beginPath()
                ctx.move(to: seg.haloStart)
                ctx.addLine(to: seg.p1)
                ctx.replacePathWithStrokedPath()
                ctx.clip()
                ctx.drawLinearGradient(grad, start: seg.haloStart, end: seg.p1, options: [.drawsAfterEndLocation])
                ctx.restoreGState()
            }
            ctx.restoreGState()
        }

        // Clean uniform-width bars emerging directly from the exact rim colors toward brightened round tips.
        ctx.saveGState()
        ctx.setBlendMode(.normal)
        ctx.setAlpha(CGFloat(mainAlpha))
        ctx.setLineWidth(CGFloat(barWidth))
        ctx.setLineCap(.round)
        for seg in segments {
            guard let grad = cachedBodyGradients[seg.index] else { continue }
            ctx.saveGState()
            ctx.beginPath()
            ctx.move(to: seg.p0)
            ctx.addLine(to: seg.p1)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.drawLinearGradient(grad, start: seg.gradStart, end: seg.gradEnd, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }
}

// MARK: - Full-Screen Artwork with Crisp Adaptive Bars & Airy Aura

struct CircularVisualizerArtwork: View {
    let image: Image?
    let artKey: String?
    let size: CGFloat
    let palette: [Color]
    let isPlaying: Bool
    let visualizerEnabled: Bool
    let style: CircularVisualizerStyle
    let isAnimatingEnabled: Bool
    var snapGeneration: UInt64 = 0

    @State private var driver = VisualizerRingDriver()
    @State private var rimColors: [HSBColor] = []
    @State private var rimBlurImage: Image?
    @State private var rimColorsKey: String?
    @State private var isSettling = false
    @State private var settleTask: Task<Void, Never>?
    @State private var lastSnappedGeneration: UInt64 = 0

    private var targetColorSignature: Int {
        var hasher = Hasher()
        let (a, b) = Self.pickAnalogousHuePair(from: palette)
        hasher.combine(Int((a.h * 200).rounded()))
        hasher.combine(Int((a.s * 200).rounded()))
        hasher.combine(Int((b.h * 200).rounded()))
        hasher.combine(Int((b.s * 200).rounded()))
        hasher.combine(artKey ?? "")
        return hasher.finalize()
    }

    var body: some View {
        let shouldRun = isAnimatingEnabled && ((visualizerEnabled && isPlaying) || isSettling)
        let (targetA, targetB) = Self.pickAnalogousHuePair(from: palette)
        let targetLight = Self.computeBackdropLightness(from: palette)
        let cachedEntry = RimColorCache.shared.entry(for: artKey)
        let activeEdgeColors: [HSBColor] = cachedEntry?.colors ?? (rimColorsKey == artKey ? rimColors : [])
        let activeBlurImage: Image? = cachedEntry?.blurredRimImage ?? (rimColorsKey == artKey ? rimBlurImage : nil)
        let activeBlurKey: String? = activeBlurImage != nil ? artKey : nil

        CircularVisualizerBody(
            animatableSize: size,
            driver: driver,
            image: image,
            edgeBlurImage: activeBlurImage,
            edgeBlurKey: activeBlurKey,
            artKey: artKey,
            primaryColor: palette.first ?? .white,
            targetA: targetA,
            targetB: targetB,
            targetEdgeColors: activeEdgeColors,
            targetLight: targetLight,
            isPlaying: isPlaying,
            visualizerEnabled: visualizerEnabled,
            style: style,
            isAnimatingEnabled: isAnimatingEnabled,
            shouldRun: shouldRun,
            snapGeneration: snapGeneration,
        )
        .onAppear {
            lastSnappedGeneration = snapGeneration
            driver.snapColors(
                targetColorA: targetA,
                targetColorB: targetB,
                targetEdgeColors: activeEdgeColors,
                targetLightMix: targetLight,
            )
            kickSettleWindow()
        }
        .task(id: artKey) {
            await loadRimColorsIfNeeded(for: artKey)
        }
        .onChange(of: snapGeneration) { _, newGen in
            lastSnappedGeneration = newGen
            driver.snapColors(
                targetColorA: targetA,
                targetColorB: targetB,
                targetEdgeColors: activeEdgeColors,
                targetLightMix: targetLight,
            )
            kickSettleWindow()
        }
        .onChange(of: targetColorSignature) { _, _ in
            if !isPlaying {
                driver.snapColors(
                    targetColorA: targetA,
                    targetColorB: targetB,
                    targetEdgeColors: activeEdgeColors,
                    targetLightMix: targetLight,
                )
            }
            kickSettleWindow()
        }
        .onChange(of: visualizerEnabled) { _, _ in kickSettleWindow() }
        .onChange(of: isPlaying) { _, _ in kickSettleWindow() }
        .onChange(of: style) { _, _ in kickSettleWindow() }
        .onChange(of: artKey) { _, _ in kickSettleWindow() }
        .onChange(of: isAnimatingEnabled) { _, active in
            if active {
                if !isPlaying {
                    driver.snapColors(
                        targetColorA: targetA,
                        targetColorB: targetB,
                        targetEdgeColors: activeEdgeColors,
                        targetLightMix: targetLight,
                    )
                }
                kickSettleWindow()
            } else {
                settleTask?.cancel()
                isSettling = false
            }
        }
        .onDisappear {
            settleTask?.cancel()
            settleTask = nil
            isSettling = false
        }
    }

    private func loadRimColorsIfNeeded(for key: String?) async {
        let (targetA, targetB) = Self.pickAnalogousHuePair(from: palette)
        let targetLight = Self.computeBackdropLightness(from: palette)
        guard let key else {
            rimColors = []
            rimBlurImage = nil
            rimColorsKey = nil
            if !isPlaying {
                driver.snapColors(targetColorA: targetA, targetColorB: targetB, targetEdgeColors: [], targetLightMix: targetLight)
            }
            kickSettleWindow()
            return
        }
        if let cached = RimColorCache.shared.entry(for: key) {
            rimColors = cached.colors
            rimBlurImage = cached.blurredRimImage
            rimColorsKey = key
            if !isPlaying {
                driver.snapColors(targetColorA: targetA, targetColorB: targetB, targetEdgeColors: cached.colors, targetLightMix: targetLight)
            }
            kickSettleWindow()
            return
        }
        guard let url = URL(string: key) else { return }
        let data = await SmartArtworkStore.shared.fetchData(for: url)
        guard !Task.isCancelled, let data else { return }
        let count = VisualizerRingDriver.barCount
        let extracted = await Task.detached(priority: .userInitiated) {
            extractArtworkRimColors(from: data, count: count)
        }.value
        guard !Task.isCancelled, let extracted else { return }
        let blurImg = extracted.blurredRim.map { Image(decorative: $0, scale: 1.0) }
        let cached = ArtworkEdgeCached(colors: extracted.colors, blurredRimImage: blurImg)
        RimColorCache.shared.store(cached, for: key)
        rimColors = extracted.colors
        rimBlurImage = blurImg
        rimColorsKey = key
        if !isPlaying {
            let (freshA, freshB) = Self.pickAnalogousHuePair(from: palette)
            let freshLight = Self.computeBackdropLightness(from: palette)
            driver.snapColors(targetColorA: freshA, targetColorB: freshB, targetEdgeColors: extracted.colors, targetLightMix: freshLight)
        }
        kickSettleWindow()
    }

    private func kickSettleWindow() {
        settleTask?.cancel()
        isSettling = true
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled else { return }
            isSettling = false
        }
    }

    // MARK: - Backdrop Luminance Estimation (continuous 0 = dark ... 1 = light)

    private static func computeBackdropLightness(from palette: [Color]) -> Double {
        let weights = [0.40, 0.30, 0.20, 0.10]
        var lumaSum = 0.0
        var weightSum = 0.0
        for i in 0 ..< min(palette.count, weights.count) {
            let ns = NSColor(palette[i]).usingColorSpace(.sRGB) ?? NSColor.gray
            let luma = 0.2126 * Double(ns.redComponent) + 0.7152 * Double(ns.greenComponent) + 0.0722 * Double(ns.blueComponent)
            lumaSum += luma * weights[i]
            weightSum += weights[i]
        }
        guard weightSum > 0 else { return 0.5 }
        let raw = lumaSum / weightSum
        let t = max(0.0, min(1.0, (raw - 0.18) / (0.46 - 0.18)))
        return pow(t * t * (3.0 - 2.0 * t), 1.35)
    }

    // MARK: - Analogous Hue Pair Picker

    private static func pickAnalogousHuePair(from palette: [Color]) -> (HSBColor, HSBColor) {
        let hsbs = palette.map { HSBColor.from($0) }
        guard !hsbs.isEmpty else {
            return (HSBColor(h: 0.58, s: 0.10, b: 0.85), HSBColor(h: 0.61, s: 0.12, b: 0.82))
        }

        let sorted = hsbs.sorted { ($0.s * 1.45 + min($0.b, 0.75) * 0.35) > ($1.s * 1.45 + min($1.b, 0.75) * 0.35) }
        let lead = sorted[0]
        if lead.s < 0.12 {
            return (HSBColor(h: 0.59, s: 0.08, b: 0.86), HSBColor(h: 0.62, s: 0.10, b: 0.82))
        }

        let baseA = HSBColor(h: lead.h, s: max(0.32, min(0.86, lead.s)), b: 0.85)
        for cand in sorted.dropFirst() {
            let hDist = baseA.hueDistance(to: cand)
            guard cand.s >= 0.22, hDist >= 0.045, hDist <= 0.24 else { continue }
            return (baseA, HSBColor(h: cand.h, s: max(0.30, min(0.82, cand.s)), b: 0.85))
        }

        var siblingH = (baseA.h + 0.07).truncatingRemainder(dividingBy: 1.0)
        if siblingH < 0 { siblingH += 1.0 }
        return (baseA, HSBColor(h: siblingH, s: baseA.s * 0.90, b: 0.85))
    }
}
