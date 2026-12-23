//
//  CircularVisualizerArtwork.swift
//  Glidify
//
//  Clean-room MIT fullscreen circular album artwork with continuous backdrop-matched
//  glass lighting (right-click the top-bar waveform button):
//  - `bars`: grounded frosted glass radial bars.
//  - `aura`: light, airy backlit glass halo.
//  - `auraMist`: wider, softer 3-pass silk mist halo.
//
//  One continuous optical luminance law scales brightness, saturation, and glow
//  smoothly from the cover/backdrop brightness:
//  - Darker covers/backdrops -> muted, velvety, calm (no harsh neon glare).
//  - Lighter covers/backdrops -> brighter, cleaner pearl contrast (never sinks into mud).
//

import AppKit
import SwiftUI

// MARK: - Visualizer Styles (right-click the top-bar waveform button)

enum CircularVisualizerStyle: String, CaseIterable, Identifiable {
    case bars
    case aura
    case auraMist

    var id: String { rawValue }

    var isAura: Bool {
        switch self {
        case .aura, .auraMist: true
        case .bars: false
        }
    }

    var menuTitle: String {
        switch self {
        case .bars: "Cava Bars"
        case .aura: "Aura"
        case .auraMist: "Aura · Soft Mist"
        }
    }
}

// MARK: - Smooth Rounded-Square <-> Clean Circle Mask Shape

private struct SoftCircleArtworkShape: Shape {
    var morphProgress: Double // 0 = rounded square, 1 = clean circle
    var cornerRadius: CGFloat = 14

    var animatableData: Double {
        get { morphProgress }
        set { morphProgress = newValue }
    }

    private static let sampleCount = 160

    private static func roundedRectRadius(at angle: Double, half: Double, cornerRadius cr: Double) -> Double {
        let cx = abs(cos(angle))
        let sy = abs(sin(angle))
        let inner = max(0, half - cr)
        let denom = max(cx, sy, 1e-6)
        let hitX = cx / denom * half
        let hitY = sy / denom * half
        if hitX <= inner || hitY <= inner {
            return half / denom
        }
        let proj = inner * (cx + sy)
        let disc = proj * proj - (2.0 * inner * inner - cr * cr)
        return disc >= 0 ? proj + sqrt(disc) : (half / denom)
    }

    func path(in rect: CGRect) -> Path {
        let t = max(0.0, min(1.0, morphProgress))
        if t < 0.001 {
            return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: rect)
        }
        if t > 0.999 {
            return Circle().path(in: rect)
        }
        let midX = Double(rect.midX)
        let midY = Double(rect.midY)
        let half = Double(min(rect.width, rect.height)) * 0.5
        let cr = min(Double(cornerRadius), half)

        var path = Path()
        for i in 0 ..< Self.sampleCount {
            let angle = (Double(i) / Double(Self.sampleCount)) * Double.pi * 2.0
            let rRect = Self.roundedRectRadius(at: angle, half: half, cornerRadius: cr)
            let r = rRect + (half - rRect) * t
            let pt = CGPoint(x: midX + cos(angle) * r, y: midY + sin(angle) * r)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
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
        if abs(value - target) < 0.0015 && abs(velocity) < 0.005 {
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
    private(set) var silkHaloLevels: [Double] = Array(repeating: 0, count: barCount)
    private(set) var avgEnergy: Double = 0
    private(set) var presenceSpring = SmoothSpring(value: 0)
    private(set) var styleSpring = SmoothSpring(value: 0) // 0 = bars, 1 = aura
    private(set) var colorA = HSBColor(h: 0.56, s: 0.35, b: 0.80)
    private(set) var colorB = HSBColor(h: 0.61, s: 0.32, b: 0.78)
    private(set) var lightMix: Double = 0.5 // 0 = dark backdrop (muted), 1 = light backdrop (brighter)
    private(set) var lastAuraStyle: CircularVisualizerStyle = .aura
    private(set) var isSettled = true

    private var didSeedVisuals = false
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

        if style.isAura {
            lastAuraStyle = style
        }

        let targetPresence: Double = showRing ? 1.0 : 0.0
        presenceSpring.step(target: targetPresence, dt: dt, stiffness: 185.0, damping: 27.2)

        let targetStyle: Double = style.isAura ? 1.0 : 0.0
        if showRing {
            styleSpring.step(target: targetStyle, dt: dt, stiffness: 165.0, damping: 25.7)
        } else {
            styleSpring.value = targetStyle
            styleSpring.velocity = 0
        }

        if !didSeedVisuals {
            colorA = targetColorA
            colorB = targetColorB
            lightMix = targetLightMix
            didSeedVisuals = true
        } else {
            let colorStep = 1.0 - exp(-dt / 0.28)
            colorA = colorA.blended(to: targetColorA, t: colorStep)
            colorB = colorB.blended(to: targetColorB, t: colorStep)
            lightMix += (targetLightMix - lightMix) * colorStep
        }

        let audioFresh = showRing && isPlaying && SpectrumAnalyzer.shared.copyBands(into: &rawBands)
        if audioFresh {
            resampleBassExpanded(from: rawBands, into: &resampled)
        } else {
            for i in 0 ..< Self.halfCount { resampled[i] = 0 }
        }

        var maxBar = 0.0
        var sumEnergy = 0.0
        for i in 0 ..< Self.halfCount {
            let target = audioFresh ? min(1.0, resampled[i]) : 0.0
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

        for i in 0 ..< n {
            silkHaloLevels[i] = smoothedHaloLevels[i]
        }
        smoothCircular(&silkHaloLevels, passes: 1)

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

// MARK: - Full-Screen Artwork with Continuous Luminance-Matched Glass Visualizer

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

    private var primaryColor: Color { palette.first ?? .white }

    var body: some View {
        let shouldRun = isAnimatingEnabled && ((visualizerEnabled && isPlaying) || isSettling)
        let canvasSide = size * 1.66
        let (targetA, targetB) = Self.pickAnalogousHuePair(from: palette)
        let targetLight = Self.computeBackdropLightness(from: palette)

        ZStack {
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
                let p = driver.ringPresence
                let sb = driver.styleBlend
                let lm = driver.lightMix // Continuous: 0 = dark (muted), 1 = light (brighter)
                let renderedSize = size * (1.0 - 0.28 * CGFloat(p))
                let artHalf = Double(renderedSize) * 0.5
                let outerRadius = Double(size) * 0.514
                let bars = driver.displayBars
                let useSilkMist = (driver.lastAuraStyle == .auraMist)
                let auraLevels = useSilkMist ? driver.silkHaloLevels : driver.smoothedHaloLevels
                let colA = driver.colorA
                let colB = driver.colorB
                let avgE = driver.avgEnergy

                ZStack {
                    Canvas { ctx, cSize in
                        guard p > 0.004 else { return }
                        let center = CGPoint(x: cSize.width * 0.5, y: cSize.height * 0.5)

                        if sb < 0.996 {
                            let barAlpha = (1.0 - sb) * p
                            let barReach = 1.0 - 0.35 * sb
                            Self.drawGlassBars(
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
                            Self.drawGlassAura(
                                isSoftMist: useSilkMist,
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

                    // Calm square-mode glow (smoothly fades out as circle blooms)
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
                                endRadius: size * 0.72,
                            ),
                        )
                        .frame(width: size * 1.44, height: size * 1.44)
                        .opacity(0.46 * (1.0 - p))
                        .allowsHitTesting(false)

                    // Gentle centered shadow: softer on dark, slightly firmer on bright covers so edges read cleanly.
                    let darkShadowOp = 0.16 * (1.0 - sb) + 0.08 * sb
                    let lightShadowOp = 0.26 * (1.0 - sb) + 0.16 * sb
                    let circleShadowOp = darkShadowOp + (lightShadowOp - darkShadowOp) * lm
                    let activeShadowOpacity = 0.42 * (1.0 - p) + circleShadowOp * p
                    let rimOpacity = (0.14 + 0.10 * lm) * p

                    Group {
                        if let image {
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            RoundedRectangle(cornerRadius: 14)
                                .fill(.white.opacity(0.085))
                        }
                    }
                    .id(artKey ?? "empty")
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .frame(width: renderedSize, height: renderedSize)
                    .clipShape(SoftCircleArtworkShape(morphProgress: p, cornerRadius: 14))
                    .animation(.easeInOut(duration: 0.55), value: artKey)
                    .shadow(
                        color: .black.opacity(activeShadowOpacity),
                        radius: 13 - 2 * CGFloat(sb * p),
                        x: 0,
                        y: 12 * (1.0 - CGFloat(p)),
                    )
                    .overlay {
                        SoftCircleArtworkShape(morphProgress: p, cornerRadius: 14)
                            .stroke(Color.white.opacity(rimOpacity), lineWidth: 1.0)
                            .allowsHitTesting(false)
                    }
                    .scaleEffect(isPlaying ? 1.0 : 0.95)
                    .animation(.spring(response: 0.35, dampingFraction: 0.82), value: isPlaying)
                }
            }
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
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

    // MARK: - Cava Bars (Dark = muted & calm, Light = brighter & crisp so it never merges)

    private static func drawGlassBars(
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

        // Crisp optical contrast without washing out on dark colors or vanishing on bright covers:
        // dark-colored (0) -> balanced, harmonious tinted glass (bri 0.78..0.88, strong readable body)
        // white/bright (1) -> bright crisp frosted pearl (bri 0.96..1.00, firm readable contrast)
        let satCap = 0.38 + (0.12 - 0.38) * lightMix
        let rootBri = 0.78 + (0.96 - 0.78) * lightMix
        let tipBri = 0.88 + (1.00 - 0.88) * lightMix
        let glowBlur = CGFloat(4.8 + (5.8 - 4.8) * lightMix)
        let glowOpacity = (0.24 + (0.34 - 0.24) * lightMix) * alpha
        let mainAlpha = (0.92 + (1.00 - 0.92) * lightMix) * alpha
        let subtleVerticalShift = 0.45 * (1.0 - 0.5 * lightMix)

        let baseTone = colorA.with(saturation: min(satCap, colorA.s * (0.50 - 0.26 * lightMix)), brightness: rootBri)
        let altTone = colorB.with(saturation: min(satCap, colorB.s * (0.46 - 0.24 * lightMix)), brightness: tipBri)

        ctx.drawLayer { layer in
            layer.blendMode = .plusLighter
            layer.addFilter(.blur(radius: glowBlur))
            layer.opacity = glowOpacity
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
                var bar = Path()
                bar.move(to: CGPoint(x: center.x + CGFloat(cosA * footR), y: center.y + CGFloat(sinA * footR)))
                bar.addLine(to: CGPoint(x: center.x + CGFloat(cosA * drawnTipR), y: center.y + CGFloat(sinA * drawnTipR)))
                let col = baseTone.blended(to: altTone, t: t * subtleVerticalShift).color()
                layer.stroke(bar, with: .color(col), style: StrokeStyle(lineWidth: CGFloat(barWidth), lineCap: .round))
            }
        }

        // Main bar body uses normal blend for rock-solid predictable contrast on both dark-blue
        // and bright/white covers (the glow layer behind stays additive `.plusLighter`).
        ctx.drawLayer { layer in
            layer.opacity = mainAlpha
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
                let startPt = CGPoint(x: center.x + CGFloat(cosA * footR), y: center.y + CGFloat(sinA * footR))
                let endPt = CGPoint(x: center.x + CGFloat(cosA * drawnTipR), y: center.y + CGFloat(sinA * drawnTipR))
                var bar = Path()
                bar.move(to: startPt)
                bar.addLine(to: endPt)

                let tone = baseTone.blended(to: altTone, t: t * subtleVerticalShift)
                let op = (0.72 + 0.10 * lightMix) + (0.24 + 0.04 * lightMix) * bars[i]
                let root = tone.with(brightness: rootBri).color(opacity: min(1.0, op * 0.90))
                let tip = tone.with(brightness: tipBri).color(opacity: min(1.0, op))
                layer.stroke(
                    bar,
                    with: .linearGradient(Gradient(colors: [root, tip]), startPoint: startPt, endPoint: endPt),
                    style: StrokeStyle(lineWidth: CGFloat(barWidth), lineCap: .round),
                )
            }
        }
    }

    // MARK: - Aura (Dark = muted calm glow, Light = brighter clean pearl sheen)

    private static func drawGlassAura(
        isSoftMist: Bool,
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
        let idleRatio = isSoftMist ? 0.11 : 0.09
        let powerExp = isSoftMist ? 0.98 : 0.95
        let gain = isSoftMist ? 1.08 : 1.14
        let idlePad = max(3.5, maxRadialBudget * idleRatio)
        let reach = max(16.0, maxRadialBudget - idlePad)

        var blob = Path()
        let samplesPerSeg = 4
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
                let shaped = min(1.0, pow(interp, powerExp) * gain)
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

        // Strong, airy backlit glow clearly visible on both dark-colored and bright/white covers:
        let outerBri = 0.78 + (1.00 - 0.78) * lightMix
        let innerBri = 0.88 + (1.00 - 0.88) * lightMix
        let satCap = 0.36 + (0.12 - 0.36) * lightMix
        let outerOp = (isSoftMist ? 0.30 : 0.34) + (isSoftMist ? 0.12 : 0.12) * lightMix
        let innerOp = (isSoftMist ? 0.38 : 0.44) + (isSoftMist ? 0.16 : 0.18) * lightMix
        let outerBlur = isSoftMist ? max(9.5, outerRadius * 0.055) : max(6.8, outerRadius * 0.040)
        let innerBlur = isSoftMist ? max(3.2, outerRadius * 0.019) : max(2.1, outerRadius * 0.013)

        let colBot = colorA.with(saturation: min(satCap, colorA.s * (0.52 - 0.28 * lightMix)), brightness: outerBri)
        let colTop = colorB.with(saturation: min(satCap, colorB.s * (0.48 - 0.26 * lightMix)), brightness: min(1.0, outerBri + 0.04))
        let colMid = colBot.blended(to: colTop, t: 0.5)
        let auraGrad = Gradient(colors: [colTop.color(), colMid.color(), colBot.color()])
        let innerTint = colorA.with(saturation: min(satCap * 0.78, colorA.s * (0.40 - 0.22 * lightMix)), brightness: innerBri)

        ctx.drawLayer { layer in
            layer.blendMode = .plusLighter
            layer.addFilter(.blur(radius: outerBlur))
            layer.opacity = (outerOp * brightPeak) * alpha
            layer.fill(
                blob,
                with: .linearGradient(auraGrad, startPoint: CGPoint(x: center.x, y: topY), endPoint: CGPoint(x: center.x, y: botY)),
            )
        }
        ctx.drawLayer { layer in
            layer.blendMode = .plusLighter
            layer.addFilter(.blur(radius: innerBlur))
            layer.opacity = (innerOp * brightPeak) * alpha
            layer.fill(
                blob,
                with: .radialGradient(
                    Gradient(colors: [
                        Color.white.opacity(0.38 + 0.44 * lightMix),
                        innerTint.color(opacity: 0.42 + 0.14 * lightMix),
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
        // Slightly convex curve keeps dark-colored backdrops firmly muted/tinted while giving
        // genuinely bright/white gradients an extra luminous boost.
        return pow(t * t * (3.0 - 2.0 * t), 1.35)
    }

    // MARK: - Analogous Hue Pair Picker (hue only; brightness/saturation scale continuously above)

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
