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

import AppKit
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

    func with(saturation newS: Double? = nil, brightness newB: Double? = nil) -> HSBColor {
        HSBColor(h: h, s: max(0, min(1, newS ?? s)), b: max(0, min(1, newB ?? b)))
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
    private(set) var lightMix: Double = 0.5
    private(set) var isSettled = true

    private var didSeedVisuals = false
    private var audioWakeProgress: Double = 0
    private var rawBands: [Float] = Array(repeating: 0, count: SpectrumAnalyzer.bandCount)
    private var resampled: [Double] = Array(repeating: 0, count: halfCount)
    private var scratch: [Double] = Array(repeating: 0, count: barCount)
    private var lastTimestamp: TimeInterval?

    var ringPresence: Double { max(0.0, min(1.0, presenceSpring.value)) }
    var styleBlend: Double { max(0.0, min(1.0, styleSpring.value)) }

    func step(
        at now: TimeInterval,
        showRing: Bool,
        isPlaying: Bool,
        style: CircularVisualizerStyle,
        targetColorA: HSBColor,
        targetColorB: HSBColor,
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

        if !didSeedVisuals {
            presenceSpring = SmoothSpring(value: targetPresence)
            styleSpring = SmoothSpring(value: targetStyle)
            colorA = targetColorA
            colorB = targetColorB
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
            lightMix += (targetLightMix - lightMix) * colorStep
        }

        let audioFresh = showRing && isPlaying && SpectrumAnalyzer.shared.copyBands(into: &rawBands)
        if showRing && isPlaying {
            if audioFresh {
                // Smoothstep ramp-in from 0 over ~0.62s so first Play/enable blooms gently instead of spiking.
                audioWakeProgress = min(1.0, audioWakeProgress + dt / 0.62)
            }
        } else {
            audioWakeProgress = max(0.0, audioWakeProgress - dt / 0.22)
        }
        let wakeEase = audioWakeProgress * audioWakeProgress * (3.0 - 2.0 * audioWakeProgress)
        if audioFresh {
            resampleBassExpanded(from: rawBands, into: &resampled)
        } else {
            for i in 0 ..< Self.halfCount { resampled[i] = 0 }
        }

        var maxBar = 0.0
        var sumEnergy = 0.0
        for i in 0 ..< Self.halfCount {
            let target = audioFresh ? min(1.0, resampled[i] * wakeEase) : 0.0
            let prev = displayBars[i]
            let tau = target > prev ? 0.026 : 0.090
            let next = prev + (target - prev) * (1.0 - exp(-dt / tau))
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

        let colorDist = colorA.distance(to: targetColorA) + colorB.distance(to: targetColorB) + abs(targetLightMix - lightMix)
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
    let targetLight: Double
    let isPlaying: Bool
    let visualizerEnabled: Bool
    let style: CircularVisualizerStyle
    let isAnimatingEnabled: Bool
    let shouldRun: Bool

    var animatableData: CGFloat {
        get { animatableSize }
        set { animatableSize = newValue }
    }

    var body: some View {
        let liveSize = max(120, animatableSize)

        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !shouldRun)) { context in
            let _ = driver.step(
                at: context.date.timeIntervalSinceReferenceDate,
                showRing: visualizerEnabled,
                isPlaying: isPlaying && isAnimatingEnabled,
                style: style,
                targetColorA: targetA,
                targetColorB: targetB,
                targetLightMix: targetLight,
            )
            // Capture value-type snapshots outside `Canvas` so SwiftUI's AttributeGraph
            // sees changed inputs on every frame instead of comparing the same `driver`
            // class pointer and stopping redraws once `p`/`sb`/`lm` settle.
            let p = driver.ringPresence
            let sb = driver.styleBlend
            let lm = driver.lightMix
            let bars = driver.displayBars
            let auraLevels = driver.smoothedHaloLevels
            let avgE = driver.avgEnergy
            let colA = driver.colorA
            let colB = driver.colorB
            let canvasSide = liveSize * 1.56
            let renderedSize = liveSize * (1.0 - 0.28 * CGFloat(p))
            let artHalf = Double(renderedSize) * 0.5
            let outerRadius = Double(liveSize) * 0.514
            let cornerR = 14.0 + (Double(renderedSize) * 0.5 - 14.0) * p
            let shape = RoundedRectangle(cornerRadius: CGFloat(cornerR), style: .continuous)

            let darkShadowOp = 0.20 * (1.0 - sb) + 0.10 * sb
            let lightShadowOp = 0.28 * (1.0 - sb) + 0.16 * sb
            let circleShadowOp = darkShadowOp + (lightShadowOp - darkShadowOp) * lm
            let activeShadowOpacity = 0.42 * (1.0 - p) + circleShadowOp * p
            let rimOpacity = (0.14 + 0.10 * lm) * p

            ZStack {
                // Square-mode glow halo (fades out cleanly as circle blooms)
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

                Canvas { ctx, cSize in
                    guard p > 0.004 else { return }
                    let center = CGPoint(x: cSize.width * 0.5, y: cSize.height * 0.5)

                    if sb < 0.996 {
                        let barAlpha = (1.0 - sb) * p
                        let barReach = 1.0 - 0.35 * sb
                        CircularVisualizerArtwork.drawGlassBars(
                            in: &ctx,
                            center: center,
                            artHalf: artHalf,
                            outerRadius: outerRadius,
                            bars: bars,
                            presence: p,
                            alpha: barAlpha,
                            reachScale: barReach,
                            lightMix: lm,
                            colorA: colA,
                            colorB: colB,
                        )
                    }
                    if sb > 0.004 {
                        let auraAlpha = sb * p
                        let auraReach = 0.50 + 0.50 * sb
                        CircularVisualizerArtwork.drawGlassAura(
                            in: &ctx,
                            center: center,
                            artHalf: artHalf,
                            outerRadius: outerRadius,
                            levels: auraLevels,
                            avgEnergy: avgE,
                            presence: p,
                            alpha: auraAlpha,
                            reachScale: auraReach,
                            lightMix: lm,
                            colorA: colA,
                            colorB: colB,
                        )
                    }
                }
                .frame(width: canvasSide, height: canvasSide)
                .allowsHitTesting(false)

                // Zero-cost soft radial shadow behind the cover (replaces dynamic `.shadow()` offscreen
                // Gaussian blur that stalled frame times during Square <-> Circle morphing!).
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
                            endRadius: renderedSize * 0.68,
                        ),
                    )
                    .frame(width: renderedSize * 1.36, height: renderedSize * 1.36)
                    .offset(y: 12 * (1.0 - CGFloat(p)))
                    .allowsHitTesting(false)

                CoverArtworkCrossfadeView(image: image, artKey: artKey)
                    .frame(width: renderedSize, height: renderedSize)
                    .clipShape(shape)
                    .overlay {
                        shape
                            .stroke(Color.white.opacity(rimOpacity), lineWidth: 1.0)
                            .allowsHitTesting(false)
                    }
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
                    .transaction { $0.animation = nil }
            }

            if let currentImage {
                currentImage
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .opacity(reveal)
            }
        }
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

    @State private var driver = VisualizerRingDriver()
    @State private var isSettling = false
    @State private var settleTask: Task<Void, Never>?

    var body: some View {
        let shouldRun = isAnimatingEnabled && ((visualizerEnabled && isPlaying) || isSettling)
        let (targetA, targetB) = Self.pickAnalogousHuePair(from: palette)
        let targetLight = Self.computeBackdropLightness(from: palette)

        CircularVisualizerBody(
            animatableSize: size,
            driver: driver,
            image: image,
            artKey: artKey,
            primaryColor: palette.first ?? .white,
            targetA: targetA,
            targetB: targetB,
            targetLight: targetLight,
            isPlaying: isPlaying,
            visualizerEnabled: visualizerEnabled,
            style: style,
            isAnimatingEnabled: isAnimatingEnabled,
            shouldRun: shouldRun,
        )
        .onChange(of: visualizerEnabled) { _, _ in kickSettleWindow() }
        .onChange(of: isPlaying) { _, _ in kickSettleWindow() }
        .onChange(of: style) { _, _ in kickSettleWindow() }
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

    private func kickSettleWindow() {
        settleTask?.cancel()
        isSettling = true
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1300))
            guard !Task.isCancelled else { return }
            isSettling = false
        }
    }

    // MARK: - Cava Bars (single unified Path + gradient — zero offscreen blur, 120fps)

    fileprivate static func drawGlassBars(
        in ctx: inout GraphicsContext,
        center: CGPoint,
        artHalf: Double,
        outerRadius: Double,
        bars: [Double],
        presence: Double,
        alpha: Double,
        reachScale: Double,
        lightMix: Double,
        colorA: HSBColor,
        colorB: HSBColor,
    ) {
        let count = VisualizerRingDriver.barCount
        let pitch = (2.0 * Double.pi * artHalf) / Double(count)
        let barWidth = max(3.0, pitch * 0.64)
        let maxTipR = outerRadius - barWidth * 0.5
        let restingBase = max(4.0, (outerRadius - artHalf) * 0.10)
        let footR = artHalf * 0.88
        let half = count / 2

        let satCap = 0.38 + (0.12 - 0.38) * lightMix
        let rootBri = 0.78 + (0.96 - 0.78) * lightMix
        let tipBri = 0.88 + (1.00 - 0.88) * lightMix
        let glowOpacity = (0.11 + (0.16 - 0.11) * lightMix) * alpha
        let mainAlpha = (0.86 + (0.96 - 0.86) * lightMix) * alpha
        let subtleVerticalShift = 0.45 * (1.0 - 0.5 * lightMix)

        let baseTone = colorA.with(saturation: min(satCap, colorA.s * (0.50 - 0.26 * lightMix)), brightness: rootBri)
        let altTone = colorB.with(saturation: min(satCap, colorB.s * (0.46 - 0.24 * lightMix)), brightness: tipBri)

        var unifiedPath = Path()
        for i in 0 ..< count {
            let distFromBottom = i < half ? Double(i) : Double(count - 1 - i)
            let t = distFromBottom / Double(max(1, half - 1))
            let angle = Double.pi * 0.5 - (Double(i) + 0.5) / Double(count) * Double.pi * 2.0
            let restTipR = min(maxTipR, artHalf + restingBase)
            let available = max(8.0, maxTipR - restTipR)
            let targetTipR = restTipR + available * min(1.0, bars[i] * (1.0 - 0.10 * t)) * reachScale
            let drawnTipR = artHalf + (targetTipR - artHalf) * presence
            guard drawnTipR > footR + 0.5 else { continue }
            let cosA = cos(angle), sinA = sin(angle)
            unifiedPath.move(to: CGPoint(x: center.x + CGFloat(cosA * footR), y: center.y + CGFloat(sinA * footR)))
            unifiedPath.addLine(to: CGPoint(x: center.x + CGFloat(cosA * drawnTipR), y: center.y + CGFloat(sinA * drawnTipR)))
        }

        let topY = center.y - CGFloat(outerRadius)
        let botY = center.y + CGFloat(outerRadius)
        let topCol = baseTone.blended(to: altTone, t: subtleVerticalShift).with(brightness: tipBri).color()
        let botCol = baseTone.with(brightness: rootBri).color()
        let barGrad = Gradient(colors: [topCol, botCol])

        // Fast zero-blur additive halo stroke (1 draw call instead of a full-screen Metal blur!).
        var haloCtx = ctx
        haloCtx.blendMode = .plusLighter
        haloCtx.opacity = glowOpacity
        haloCtx.stroke(
            unifiedPath,
            with: .linearGradient(barGrad, startPoint: CGPoint(x: center.x, y: topY), endPoint: CGPoint(x: center.x, y: botY)),
            style: StrokeStyle(lineWidth: CGFloat(barWidth + 3.2), lineCap: .round),
        )

        // Single unified crisp bar stroke on a local context copy so `ctx.opacity`
        // never leaks into `drawGlassAura` during Bars <-> Aura cross-morphing.
        var barCtx = ctx
        barCtx.opacity = mainAlpha
        barCtx.stroke(
            unifiedPath,
            with: .linearGradient(barGrad, startPoint: CGPoint(x: center.x, y: topY), endPoint: CGPoint(x: center.x, y: botY)),
            style: StrokeStyle(lineWidth: CGFloat(barWidth), lineCap: .round),
        )
    }

    // MARK: - Aura (single merged Metal blur pass)

    fileprivate static func drawGlassAura(
        in ctx: inout GraphicsContext,
        center: CGPoint,
        artHalf: Double,
        outerRadius: Double,
        levels: [Double],
        avgEnergy: Double,
        presence: Double,
        alpha: Double,
        reachScale: Double,
        lightMix: Double,
        colorA: HSBColor,
        colorB: HSBColor,
    ) {
        let count = VisualizerRingDriver.barCount
        let maxRadialBudget = max(16.0, outerRadius - artHalf)
        let idlePad = max(3.5, maxRadialBudget * 0.09)
        let reach = max(16.0, maxRadialBudget - idlePad)

        var blob = Path()
        let samplesPerSeg = 2
        for seg in 0 ..< count {
            let l0 = levels[(seg + count - 1) % count]
            let l1 = levels[seg]
            let l2 = levels[(seg + 1) % count]
            let l3 = levels[(seg + 2) % count]
            for s in 0 ..< samplesPerSeg {
                let t = Double(s) / Double(samplesPerSeg)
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
                let r = artHalf + (idlePad + shaped * reach * reachScale) * presence
                let pt = CGPoint(x: center.x + CGFloat(cos(angle) * r), y: center.y + CGFloat(sin(angle) * r))
                if seg == 0 && s == 0 {
                    blob.move(to: pt)
                } else {
                    blob.addLine(to: pt)
                }
            }
        }
        blob.closeSubpath()

        let topY = center.y - CGFloat(outerRadius)
        let botY = center.y + CGFloat(outerRadius)
        let brightPeak = min(1.0, 0.56 + 0.44 * avgEnergy)

        let outerBri = 0.78 + (1.00 - 0.78) * lightMix
        let innerBri = 0.88 + (1.00 - 0.88) * lightMix
        let satCap = 0.36 + (0.12 - 0.36) * lightMix
        let outerOp = 0.38 + 0.12 * lightMix
        let innerOp = 0.48 + 0.18 * lightMix
        let mergedBlur = max(4.2, outerRadius * 0.025)

        let colBot = colorA.with(saturation: min(satCap, colorA.s * (0.52 - 0.28 * lightMix)), brightness: outerBri)
        let colTop = colorB.with(saturation: min(satCap, colorB.s * (0.48 - 0.26 * lightMix)), brightness: min(1.0, outerBri + 0.04))
        let colMid = colBot.blended(to: colTop, t: 0.5)
        let auraGrad = Gradient(colors: [
            colTop.color(opacity: outerOp),
            colMid.color(opacity: outerOp),
            colBot.color(opacity: outerOp),
        ])
        let innerTint = colorA.with(saturation: min(satCap * 0.78, colorA.s * (0.40 - 0.22 * lightMix)), brightness: innerBri)

        ctx.drawLayer { layer in
            layer.blendMode = .plusLighter
            layer.addFilter(.blur(radius: mergedBlur))
            layer.opacity = brightPeak * alpha
            layer.fill(
                blob,
                with: .linearGradient(auraGrad, startPoint: CGPoint(x: center.x, y: topY), endPoint: CGPoint(x: center.x, y: botY)),
            )
            layer.fill(
                blob,
                with: .radialGradient(
                    Gradient(colors: [
                        Color.white.opacity((0.38 + 0.44 * lightMix) * innerOp),
                        innerTint.color(opacity: (0.42 + 0.14 * lightMix) * innerOp),
                        innerTint.color(opacity: 0.0),
                    ]),
                    center: center,
                    startRadius: CGFloat(artHalf * 0.96),
                    endRadius: CGFloat(outerRadius * 1.03),
                ),
            )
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
