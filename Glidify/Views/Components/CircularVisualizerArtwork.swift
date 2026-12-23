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

enum CircularVisualizerColorMode: String, CaseIterable, Identifiable {
    case artworkEdge // default: per-angle rim colors + two-zone backlit Aura
    case classic     // pre-hypothesis palette gradient + screenBlendMode Backlit Glass Aura

    static let storageKey = "fullScreenVisualizerColorMode"

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .artworkEdge: "preferences.visualizer_color.artwork_edge"
        case .classic: "preferences.visualizer_color.classic"
        }
    }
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

// MARK: - Per-Angle Rim Color Cache & Extractor (center-cropped to match circular artwork mask)

@MainActor
private final class RimColorCache {
    static let shared = RimColorCache()
    private static let maxEntries = 64

    private var storage: [String: [HSBColor]] = [:]
    private var order: [String] = []

    func colors(for key: String?) -> [HSBColor]? {
        guard let key else { return nil }
        return storage[key]
    }

    func store(_ colors: [HSBColor], for key: String) {
        if storage[key] == nil {
            order.append(key)
            if order.count > Self.maxEntries, let oldest = order.first {
                order.removeFirst()
                storage.removeValue(forKey: oldest)
            }
        }
        storage[key] = colors
    }
}

nonisolated private func extractArtworkRimColors(from data: Data, count: Int) -> [HSBColor]? {
    guard count > 0,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let decoded = CGImageSourceCreateThumbnailAtIndex(
              source,
              0,
              [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 160,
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

    // Sample the outer artwork zone (just inside borders/logos) with 3 angular offsets.
    // Bitmap row 0 is visual top (sin = -1), matching the flipped NSView angle formula pixel-for-pixel.
    let radii: [(r: Double, w: Double)] = [(0.36, 0.25), (0.42, 0.45), (0.47, 0.30)]
    let angOffsets: [Double] = [-0.035, 0.0, 0.035]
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

    // Balanced circular blur (~14 deg Gaussian sigma): melts sharp text/seams while carrying
    // local hue, brightness, and saturation smoothly onto neighboring bars and aura sectors.
    var rScratch = rBins, gScratch = gBins, bScratch = bBins
    for _ in 0 ..< 12 {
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

    // Light 14% pull toward the ring mean keeps the circle cohesive without flattening real contrast.
    let invCount = 1.0 / Double(count)
    let meanR = rBins.reduce(0, +) * invCount
    let meanG = gBins.reduce(0, +) * invCount
    let meanB = bBins.reduce(0, +) * invCount
    let meanPull = 0.14

    return (0 ..< count).map { i in
        let rr = rBins[i] + (meanR - rBins[i]) * meanPull
        let gg = gBins[i] + (meanG - gBins[i]) * meanPull
        let bb = bBins[i] + (meanB - bBins[i]) * meanPull
        return HSBColor.fromRGB(r: rr, g: gg, b: bb)
    }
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
    var styleBlend: Double { max(0.0, min(1.0, styleSpring.value)) }

    private static func fallbackEdgeColor(for index: Int, colorA: HSBColor, colorB: HSBColor) -> HSBColor {
        let angle = Double.pi * 0.5 - (Double(index) + 0.5) / Double(barCount) * Double.pi * 2.0
        let t = 0.5 - 0.5 * sin(angle) // 0 = bottom (colorA), 1 = top (colorB)
        return colorA.blended(to: colorB, t: t)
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
        let targetStyle: Double = style == .aura ? 1.0 : 0.0
        let hasEdgeTargets = targetEdgeColors.count == Self.barCount

        if !didSeedVisuals {
            presenceSpring = SmoothSpring(value: targetPresence)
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

private struct CircularVisualizerBody: View, Animatable {
    var animatableSize: CGFloat
    let driver: VisualizerRingDriver
    let image: Image?
    let artKey: String?
    let primaryColor: Color
    let targetA: HSBColor
    let targetB: HSBColor
    let targetEdgeColors: [HSBColor]
    let targetLight: Double
    let isPlaying: Bool
    let visualizerEnabled: Bool
    let style: CircularVisualizerStyle
    let colorMode: CircularVisualizerColorMode
    let isAnimatingEnabled: Bool
    let shouldRun: Bool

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
            let sb = driver.styleBlend
            let lm = driver.lightMix
            let bars = driver.displayBars
            let auraLevels = driver.smoothedHaloLevels
            let avgE = driver.avgEnergy
            let colA = driver.colorA
            let colB = driver.colorB
            let edgeCols = driver.edgeColors
            let canvasSide = liveSize * 1.28
            let coverScale = max(0.01, 1.0 - 0.28 * CGFloat(p))
            let renderedSize = liveSize * coverScale
            let artHalf = Double(renderedSize) * 0.5
            let outerRadius = Double(liveSize) * 0.514
            // Scale a constant-size cover via GPU `.scaleEffect` with `.circular` cornerRadius so
            // Square <-> Circle never reallocates the 640x640 artwork texture or squircle mask per frame.
            let unscaledCornerR = 14.0 + (Double(liveSize) * 0.5 - 14.0) * p
            let shape = RoundedRectangle(cornerRadius: CGFloat(unscaledCornerR), style: .circular)

            let darkShadowOp = 0.20 * (1.0 - sb) + 0.10 * sb
            let lightShadowOp = 0.28 * (1.0 - sb) + 0.16 * sb
            let circleShadowOp = darkShadowOp + (lightShadowOp - darkShadowOp) * lm
            let activeShadowOpacity = 0.42 * (1.0 - p) + circleShadowOp * p
            let rimOpacity = (0.14 + 0.10 * lm) * p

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
                        styleBlend: sb,
                        lightMix: lm,
                        avgEnergy: avgE,
                        bars: bars,
                        auraLevels: auraLevels,
                        colorA: colA,
                        colorB: colB,
                        edgeColors: edgeCols,
                        colorMode: colorMode,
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

                CoverArtworkCrossfadeView(image: image, artKey: artKey, side: liveSize)
                    .frame(width: liveSize, height: liveSize)
                    .clipShape(shape)
                    .overlay {
                        shape
                            .stroke(Color.white.opacity(rimOpacity), lineWidth: 1.0 / coverScale)
                            .allowsHitTesting(false)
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
    let artKey: String?
    let side: CGFloat

    @State private var previousImage: Image?
    @State private var currentImage: Image?
    @State private var currentKey: String?
    @State private var reveal: Double = 1.0
    @State private var cleanupTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color(red: 0.08, green: 0.08, blue: 0.10)

            if let previousImage {
                previousImage
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side)
                    .clipped()
                    .transaction { $0.animation = nil }
            }

            if let currentImage {
                currentImage
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side)
                    .clipped()
                    .opacity(reveal)
            }
        }
        .frame(width: side, height: side)
        .onAppear {
            if currentImage == nil, let image {
                currentImage = image
                currentKey = artKey
                reveal = 1.0
            }
        }
        .onChange(of: artKey) { _, newKey in
            transition(to: image, key: newKey)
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

    private func transition(to nextImage: Image?, key nextKey: String?) {
        guard nextKey != currentKey || (nextImage == nil) != (currentImage == nil) else { return }
        cleanupTask?.cancel()

        // First load on empty state or clearing artwork
        guard let nextImage else {
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                previousImage = currentImage
                currentImage = nil
                currentKey = nextKey
                reveal = 1.0
            }
            cleanupTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(360))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.3)) {
                    previousImage = nil
                }
            }
            return
        }

        if currentImage == nil {
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) {
                currentImage = nextImage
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
            currentImage = nextImage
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
        }
    }
}

// MARK: - Native AppKit Ring Renderer (immune to macOS SwiftUI Canvas shift glitches + 0.04ms Aura blur)

private struct VisualizerRenderSnapshot {
    let artHalf: Double
    let outerRadius: Double
    let presence: Double
    let styleBlend: Double
    let lightMix: Double
    let avgEnergy: Double
    let bars: [Double]
    let auraLevels: [Double]
    let colorA: HSBColor
    let colorB: HSBColor
    let edgeColors: [HSBColor]
    let colorMode: CircularVisualizerColorMode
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

private final class VisualizerRingNSView: NSView {
    private static let auraDim = 224
    private static let auraBytesPerRow = auraDim * 4
    private static let auraByteCount = auraBytesPerRow * auraDim
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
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
        snapshot = next
        let shouldHide = next.presence <= 0.004
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isHidden != shouldHide {
            isHidden = shouldHide
        }
        auraLayer.frame = bounds
        barsView.frame = bounds
        let desiredFilter: String? = next.colorMode == .classic ? "screenBlendMode" : nil
        if (auraLayer.compositingFilter as? String) != desiredFilter {
            auraLayer.compositingFilter = desiredFilter
        }
        if shouldHide || next.styleBlend <= 0.004 || bounds.width <= 1 || bounds.height <= 1 {
            if !auraLayer.isHidden {
                auraLayer.isHidden = true
                auraLayer.contents = nil
            }
        } else {
            let auraAlpha = next.styleBlend * next.presence
            let auraReach = 0.50 + 0.50 * next.styleBlend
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

    // MARK: - Backlit Glass Aura (224x224 vImage [5,5,3] blur matching SwiftUI sigma + GPU plusL layer)

    private func updateAuraLayer(
        snapshot s: VisualizerRenderSnapshot,
        alpha: Double,
        reachScale: Double,
    ) {
        guard let auraCtx = auraContext, let scratchCtx = auraScratchContext else { return }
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
        let samplesPerSeg = 2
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
                let angle = Double.pi * 0.5 - ((Double(seg) + t + 0.5) / Double(count)) * Double.pi * 2.0
                let shaped = min(1.0, pow(interp, 0.95) * 1.14)
                let r = s.artHalf + (idlePad + shaped * reach * reachScale) * s.presence
                let pt = CGPoint(x: center.x + CGFloat(cos(angle) * r), y: center.y + CGFloat(sin(angle) * r))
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
        let blurKernel: UInt32
        let layerOpacity: Double

        if s.colorMode == .classic {
            // Exact pre-hypothesis Backlit Glass Aura (`33b850c`, paired with screenBlendMode).
            let outerBri = 0.78 + (1.00 - 0.78) * lm
            let innerBri = 0.88 + (1.00 - 0.88) * lm
            let satCap = 0.36 + (0.12 - 0.36) * lm
            let outerOp = 0.38 + 0.12 * lm
            let innerOp = 0.48 + 0.18 * lm

            let colBot = s.colorA.with(saturation: min(satCap, s.colorA.s * (0.52 - 0.28 * lm)), brightness: outerBri)
            let colTop = s.colorB.with(saturation: min(satCap, s.colorB.s * (0.48 - 0.26 * lm)), brightness: min(1.0, outerBri + 0.04))
            let colMid = colBot.blended(to: colTop, t: 0.5)
            let innerTint = s.colorA.with(saturation: min(satCap * 0.78, s.colorA.s * (0.40 - 0.22 * lm)), brightness: innerBri)

            let topPt = CGPoint(x: center.x, y: center.y - CGFloat(s.outerRadius))
            let botPt = CGPoint(x: center.x, y: center.y + CGFloat(s.outerRadius))

            auraCtx.saveGState()
            auraCtx.translateBy(x: 0, y: CGFloat(dim))
            auraCtx.scaleBy(x: scaleX, y: -scaleY)

            if let auraGrad = CGGradient(
                colorsSpace: Self.srgbSpace,
                colors: [
                    colTop.cgColor(opacity: outerOp),
                    colMid.cgColor(opacity: outerOp),
                    colBot.cgColor(opacity: outerOp),
                ] as CFArray,
                locations: [0.0, 0.5, 1.0],
            ) {
                auraCtx.saveGState()
                auraCtx.addPath(blob)
                auraCtx.clip()
                auraCtx.drawLinearGradient(auraGrad, start: topPt, end: botPt, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                auraCtx.restoreGState()
            }

            if let innerGrad = CGGradient(
                colorsSpace: Self.srgbSpace,
                colors: [
                    CGColor(srgbRed: 1, green: 1, blue: 1, alpha: (0.38 + 0.44 * lm) * innerOp),
                    innerTint.cgColor(opacity: (0.42 + 0.14 * lm) * innerOp),
                    innerTint.cgColor(opacity: 0.0),
                ] as CFArray,
                locations: [0.0, 0.5, 1.0],
            ) {
                auraCtx.saveGState()
                auraCtx.addPath(blob)
                auraCtx.clip()
                auraCtx.drawRadialGradient(
                    innerGrad,
                    startCenter: center,
                    startRadius: CGFloat(s.artHalf * 0.96),
                    endCenter: center,
                    endRadius: CGFloat(s.outerRadius * 1.03),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation],
                )
                auraCtx.restoreGState()
            }
            auraCtx.restoreGState()
            blurKernel = 5
            layerOpacity = min(1.0, brightPeak * alpha * 1.04)
        } else {
            let satCap = 0.72 - 0.24 * lm
            let briFloor = 0.38 + 0.22 * lm
            let halfStep = Double.pi / Double(count)
            let wedgeOverlap = 0.014
            let wedgeRadius = s.outerRadius * 1.15
            let hasEdgeColors = s.edgeColors.count == count

            auraCtx.saveGState()
            // Flip y so visual top aligns with row 0 of the CGImage inside the flipped NSView layer.
            auraCtx.translateBy(x: 0, y: CGFloat(dim))
            auraCtx.scaleBy(x: scaleX, y: -scaleY)
            auraCtx.addPath(blob)
            auraCtx.clip()

            // 1) Inner zone: 64 opaque angular wedges carrying the cover's local hue/brightness/saturation.
            for i in 0 ..< count {
                let centerAngle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
                let a0 = centerAngle + halfStep + wedgeOverlap
                let a1 = centerAngle - halfStep - wedgeOverlap
                let raw = hasEdgeColors ? s.edgeColors[i] : s.colorA.blended(to: s.colorB, t: 0.5 - 0.5 * sin(centerAngle))
                let col = raw.with(
                    saturation: min(satCap, raw.s * (0.86 - 0.16 * lm)),
                    brightness: max(briFloor, min(0.98, 0.30 + raw.b * 0.66 + 0.08 * lm)),
                )
                let rgb = col.rgbComponents()
                auraCtx.setFillColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
                auraCtx.beginPath()
                auraCtx.move(to: center)
                auraCtx.addLine(to: CGPoint(x: center.x + CGFloat(cos(a0) * wedgeRadius), y: center.y + CGFloat(sin(a0) * wedgeRadius)))
                auraCtx.addLine(to: CGPoint(x: center.x + CGFloat(cos(a1) * wedgeRadius), y: center.y + CGFloat(sin(a1) * wedgeRadius)))
                auraCtx.closePath()
                auraCtx.fillPath()
            }

            // 2) Subtle inner backlight kiss right behind the cover edge so dark/same-hue covers separate cleanly.
            if let rimKissGrad = CGGradient(
                colorSpace: Self.srgbSpace,
                colorComponents: [
                    1, 1, 1, CGFloat(0.24 + 0.14 * lm),
                    1, 1, 1, 0.0,
                ],
                locations: [0.0, 1.0],
                count: 2,
            ) {
                auraCtx.drawRadialGradient(
                    rimKissGrad,
                    startCenter: center,
                    startRadius: CGFloat(s.artHalf * 0.96),
                    endCenter: center,
                    endRadius: CGFloat(s.artHalf + max(10.0, maxRadialBudget * 0.30)),
                    options: [.drawsBeforeStartLocation],
                )
            }

            // 3) Outer zone transition: stays faithful near the cover, lifts into a softer airy backlit tint further out.
            if let outerLiftGrad = CGGradient(
                colorSpace: Self.srgbSpace,
                colorComponents: [
                    1, 1, 1, 0.0,
                    1, 1, 1, CGFloat(0.22 + 0.10 * lm),
                    1, 1, 1, CGFloat(0.40 + 0.14 * lm),
                ],
                locations: [0.0, 0.55, 1.0],
                count: 3,
            ) {
                auraCtx.drawRadialGradient(
                    outerLiftGrad,
                    startCenter: center,
                    startRadius: CGFloat(s.artHalf + maxRadialBudget * 0.24),
                    endCenter: center,
                    endRadius: CGFloat(s.outerRadius * 0.98),
                    options: [.drawsAfterEndLocation],
                )
            }

            // 4) Soft luminous wave crest stroked inside `blob` before blurring so the silhouette reads cleanly.
            auraCtx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: CGFloat(0.28 + 0.12 * lm))
            auraCtx.setLineWidth(CGFloat(max(6.0, maxRadialBudget * 0.18)))
            auraCtx.setLineJoin(.round)
            auraCtx.addPath(blob)
            auraCtx.strokePath()
            auraCtx.restoreGState()
            blurKernel = 7
            layerOpacity = min(0.95, (0.72 + 0.23 * brightPeak) * alpha)
        }

        // Classic uses [5, 5, 5] (sigma ~2.45px); Artwork Edge uses [7, 7, 7] (sigma ~3.5px).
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
        var clearPixel: [UInt8] = [0, 0, 0, 0]
        let flags = vImage_Flags(kvImageBackgroundColorFill)
        vImageBoxConvolve_ARGB8888(&bufA, &bufB, nil, 0, 0, blurKernel, blurKernel, &clearPixel, flags)
        vImageBoxConvolve_ARGB8888(&bufB, &bufA, nil, 0, 0, blurKernel, blurKernel, &clearPixel, flags)
        vImageBoxConvolve_ARGB8888(&bufA, &bufB, nil, 0, 0, blurKernel, blurKernel, &clearPixel, flags)

        guard let img = scratchCtx.makeImage() else { return }
        auraLayer.isHidden = false
        auraLayer.opacity = Float(layerOpacity)
        auraLayer.contents = img
    }
}

private final class VisualizerBarsSubView: NSView {
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    var snapshot: VisualizerRenderSnapshot?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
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
        let footR = s.artHalf * 0.88
        let half = count / 2

        let lm = s.lightMix
        if s.colorMode == .classic {
            // Exact pre-hypothesis frosted palette gradient bars (`33b850c`).
            let satCap = 0.38 + (0.12 - 0.38) * lm
            let rootBri = 0.78 + (0.96 - 0.78) * lm
            let tipBri = 0.88 + (1.00 - 0.88) * lm
            let glowOpacity = (0.11 + (0.16 - 0.11) * lm) * alpha
            let mainAlpha = (0.86 + (0.96 - 0.86) * lm) * alpha
            let subtleVerticalShift = 0.45 * (1.0 - 0.5 * lm)

            let baseTone = s.colorA.with(saturation: min(satCap, s.colorA.s * (0.50 - 0.26 * lm)), brightness: rootBri)
            let altTone = s.colorB.with(saturation: min(satCap, s.colorB.s * (0.46 - 0.24 * lm)), brightness: tipBri)

            let unifiedPath = CGMutablePath()
            for i in 0 ..< count {
                let distFromBottom = i < half ? Double(i) : Double(count - 1 - i)
                let t = distFromBottom / Double(max(1, half - 1))
                let angle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
                let restTipR = min(maxTipR, s.artHalf + restingBase)
                let available = max(8.0, maxTipR - restTipR)
                let targetTipR = restTipR + available * min(1.0, s.bars[i] * (1.0 - 0.10 * t)) * reachScale
                let drawnTipR = s.artHalf + (targetTipR - s.artHalf) * s.presence
                guard drawnTipR > footR + 0.5 else { continue }
                let cosA = cos(angle), sinA = sin(angle)
                unifiedPath.move(to: CGPoint(x: center.x + CGFloat(cosA * footR), y: center.y + CGFloat(sinA * footR)))
                unifiedPath.addLine(to: CGPoint(x: center.x + CGFloat(cosA * drawnTipR), y: center.y + CGFloat(sinA * drawnTipR)))
            }

            let topPt = CGPoint(x: center.x, y: center.y - CGFloat(s.outerRadius))
            let botPt = CGPoint(x: center.x, y: center.y + CGFloat(s.outerRadius))
            let topCol = baseTone.blended(to: altTone, t: subtleVerticalShift).with(brightness: tipBri).cgColor()
            let botCol = baseTone.with(brightness: rootBri).cgColor()
            guard let barGrad = CGGradient(
                colorsSpace: Self.srgbSpace,
                colors: [topCol, botCol] as CFArray,
                locations: [0.0, 1.0],
            ) else { return }

            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            ctx.setAlpha(CGFloat(glowOpacity))
            ctx.addPath(unifiedPath)
            ctx.setLineWidth(CGFloat(barWidth + 3.2))
            ctx.setLineCap(.round)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.drawLinearGradient(barGrad, start: topPt, end: botPt, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setBlendMode(.normal)
            ctx.setAlpha(CGFloat(mainAlpha))
            ctx.addPath(unifiedPath)
            ctx.setLineWidth(CGFloat(barWidth))
            ctx.setLineCap(.round)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.drawLinearGradient(barGrad, start: topPt, end: botPt, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.restoreGState()
            return
        }

        let satCap = 0.72 - 0.24 * lm
        let briFloor = 0.32 + 0.22 * lm
        let glowOpacity = (0.11 + (0.14 - 0.11) * lm) * alpha
        let mainAlpha = (0.84 + (0.94 - 0.84) * lm) * alpha
        let hasEdgeColors = s.edgeColors.count == count
        let gradStartR = s.artHalf * 0.96
        let locs: [CGFloat] = [0.0, 1.0]

        // Precompute per-bar geometry & directional artwork-edge -> gently brightened tip gradients.
        struct BarSegment {
            let p0: CGPoint
            let p1: CGPoint
            let g0: CGPoint
            let components: [CGFloat]
        }
        var segments: [BarSegment] = []
        segments.reserveCapacity(count)

        for i in 0 ..< count {
            let distFromBottom = i < half ? Double(i) : Double(count - 1 - i)
            let t = distFromBottom / Double(max(1, half - 1))
            let angle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
            let restTipR = min(maxTipR, s.artHalf + restingBase)
            let available = max(8.0, maxTipR - restTipR)
            let targetTipR = restTipR + available * min(1.0, s.bars[i] * (1.0 - 0.10 * t)) * reachScale
            let drawnTipR = s.artHalf + (targetTipR - s.artHalf) * s.presence
            guard drawnTipR > footR + 0.5 else { continue }
            let cosA = cos(angle), sinA = sin(angle)
            let p0 = CGPoint(x: center.x + CGFloat(cosA * footR), y: center.y + CGFloat(sinA * footR))
            let p1 = CGPoint(x: center.x + CGFloat(cosA * drawnTipR), y: center.y + CGFloat(sinA * drawnTipR))
            let g0 = CGPoint(x: center.x + CGFloat(cosA * gradStartR), y: center.y + CGFloat(sinA * gradStartR))
            let raw = hasEdgeColors ? s.edgeColors[i] : s.colorA.blended(to: s.colorB, t: 0.5 - 0.5 * sinA)
            let root = raw.with(
                saturation: min(satCap, raw.s * (0.88 - 0.16 * lm)),
                brightness: max(briFloor, min(0.96, 0.22 + raw.b * 0.74 + 0.08 * lm)),
            )
            let tip = root.with(
                saturation: root.s * 0.74,
                brightness: min(1.0, root.b + 0.12 + (1.0 - root.b) * 0.22),
            )
            let rRGB = root.rgbComponents()
            let tRGB = tip.rgbComponents()
            segments.append(BarSegment(
                p0: p0,
                p1: p1,
                g0: g0,
                components: [rRGB.r, rRGB.g, rRGB.b, 1.0, tRGB.r, tRGB.g, tRGB.b, 1.0],
            ))
        }

        // Soft zero-blur additive halo stroke using each bar's tip-lit color.
        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setAlpha(CGFloat(glowOpacity))
        ctx.setLineWidth(CGFloat(barWidth + 4.0))
        ctx.setLineCap(.round)
        for seg in segments {
            ctx.setStrokeColor(red: seg.components[4], green: seg.components[5], blue: seg.components[6], alpha: 1.0)
            ctx.beginPath()
            ctx.move(to: seg.p0)
            ctx.addLine(to: seg.p1)
            ctx.strokePath()
        }
        ctx.restoreGState()

        // Crisp main bar bodies extending directly out of the circular artwork rim.
        ctx.saveGState()
        ctx.setBlendMode(.normal)
        ctx.setAlpha(CGFloat(mainAlpha))
        ctx.setLineWidth(CGFloat(barWidth))
        ctx.setLineCap(.round)
        for seg in segments {
            ctx.saveGState()
            ctx.beginPath()
            ctx.move(to: seg.p0)
            ctx.addLine(to: seg.p1)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            if let grad = CGGradient(
                colorSpace: Self.srgbSpace,
                colorComponents: seg.components,
                locations: locs,
                count: 2,
            ) {
                ctx.drawLinearGradient(grad, start: seg.g0, end: seg.p1, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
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
    var colorMode: CircularVisualizerColorMode = .artworkEdge
    let isAnimatingEnabled: Bool

    @State private var driver = VisualizerRingDriver()
    @State private var rimColors: [HSBColor] = []
    @State private var rimColorsKey: String?
    @State private var isSettling = false
    @State private var settleTask: Task<Void, Never>?

    var body: some View {
        let shouldRun = isAnimatingEnabled && ((visualizerEnabled && isPlaying) || isSettling)
        let (targetA, targetB) = Self.pickAnalogousHuePair(from: palette)
        let targetLight = Self.computeBackdropLightness(from: palette)
        let activeEdgeColors: [HSBColor] = {
            guard colorMode == .artworkEdge else { return [] }
            if let cached = RimColorCache.shared.colors(for: artKey) {
                return cached
            }
            return rimColorsKey == artKey ? rimColors : []
        }()

        CircularVisualizerBody(
            animatableSize: size,
            driver: driver,
            image: image,
            artKey: artKey,
            primaryColor: palette.first ?? .white,
            targetA: targetA,
            targetB: targetB,
            targetEdgeColors: activeEdgeColors,
            targetLight: targetLight,
            isPlaying: isPlaying,
            visualizerEnabled: visualizerEnabled,
            style: style,
            colorMode: colorMode,
            isAnimatingEnabled: isAnimatingEnabled,
            shouldRun: shouldRun,
        )
        .task(id: "\(colorMode.rawValue)|\(artKey ?? "")") {
            guard colorMode == .artworkEdge else { return }
            await loadRimColorsIfNeeded(for: artKey)
        }
        .onChange(of: visualizerEnabled) { _, _ in kickSettleWindow() }
        .onChange(of: isPlaying) { _, _ in kickSettleWindow() }
        .onChange(of: style) { _, _ in kickSettleWindow() }
        .onChange(of: colorMode) { _, _ in kickSettleWindow() }
        .onChange(of: artKey) { _, _ in kickSettleWindow() }
        .onChange(of: isAnimatingEnabled) { _, active in
            if !active {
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
        guard let key else {
            rimColors = []
            rimColorsKey = nil
            return
        }
        if let cached = RimColorCache.shared.colors(for: key) {
            rimColors = cached
            rimColorsKey = key
            kickSettleWindow()
            return
        }
        guard let url = URL(string: key) else { return }
        let data: Data?
        if let hit = await SmartArtworkStore.shared.cachedData(for: url) {
            data = hit
        } else {
            data = await SmartArtworkStore.shared.fetchData(for: url)
        }
        guard !Task.isCancelled, let data else { return }
        let count = VisualizerRingDriver.barCount
        let extracted = await Task.detached(priority: .userInitiated) {
            extractArtworkRimColors(from: data, count: count)
        }.value
        guard !Task.isCancelled, let extracted else { return }
        RimColorCache.shared.store(extracted, for: key)
        rimColors = extracted
        rimColorsKey = key
        kickSettleWindow()
    }

    private func kickSettleWindow() {
        settleTask?.cancel()
        isSettling = true
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1300))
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
