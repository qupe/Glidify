//
//  AppKitLaunchSplashView.swift
//  Glidify
//
//  Pure-AppKit / CoreAnimation launch splash reproducing /glidify-logo-2-app-glide.svg
//  verbatim (Graphite Chrome squircle, glass ribbon glide, Inter Bold chrome wordmark).
//  Runs at native display refresh with zero WebKit overhead, never blocks library loading,
//  honors macOS Reduce Motion, and removes itself from the view tree once complete.
//

import AppKit
import QuartzCore
import SwiftUI

struct LaunchSplashOverlay: NSViewRepresentable {
    let isAuthLoading: Bool
    let onFinished: () -> Void

    func makeNSView(context _: Context) -> AppKitLaunchSplashView {
        let view = AppKitLaunchSplashView()
        view.isAuthLoading = isAuthLoading
        view.onFinished = onFinished
        return view
    }

    func updateNSView(_ nsView: AppKitLaunchSplashView, context _: Context) {
        nsView.isAuthLoading = isAuthLoading
        nsView.onFinished = onFinished
    }
}

@MainActor
final class AppKitLaunchSplashView: NSView {
    // Design coordinate space from /glidify-logo-2-app-glide.svg (560 x 220 viewBox).
    private static let designWidth: CGFloat = 560
    private static let designHeight: CGFloat = 220
    private static let tileCenter = CGPoint(x: 118, y: 110)
    private static let tileScale: CGFloat = 0.36
    private static let squircleRect = CGRect(x: 46, y: 46, width: 420, height: 420)
    private static let squircleRadius: CGFloat = 94
    private static let wordmarkClipRect = CGRect(x: 220, y: 45, width: 340, height: 135)

    private static let revealCurve = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
    private static let exitCurve = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)

    private let backdropLayer = CAGradientLayer()
    private let sheenLayer = CALayer()
    private let lockupLayer = CALayer()
    private let tileGroupLayer = CALayer()
    private let tileShadowBaseLayer = CALayer()
    private let squircleClipLayer = CALayer()
    private let ribbonLayer = CALayer()
    private let rimOverlayLayer = CALayer()
    private let wordmarkClipLayer = CALayer()
    private let wordmarkLayer = CALayer()

    private var didStart = false
    private var didStartExit = false
    private var isRevealComplete = false
    private var renderedScale: CGFloat = 0
    private var renderedDark: Bool?
    private var holdTimer: Timer?
    private var exitTimer: Timer?

    var isAuthLoading = false {
        didSet {
            if !isAuthLoading && isRevealComplete {
                beginExitIfReady()
            }
        }
    }

    var onFinished: (() -> Void)?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        didStartExit ? nil : super.hitTest(point)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        setupLayerHierarchy()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            holdTimer?.invalidate()
            holdTimer = nil
            exitTimer?.invalidate()
            exitTimer = nil
            return
        }
        syncAppearanceAndAssets()
        needsLayout = true
        if !didStart {
            didStart = true
            startAnimation()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard !didStartExit else { return }
        syncAppearanceAndAssets()
        needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard !didStartExit else { return }
        syncAppearanceAndAssets()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        backdropLayer.frame = bounds
        sheenLayer.frame = bounds

        // Keep lockup comfortably sized on both compact login windows (500x400) and large desktops (1320x840).
        let targetW = min(max(bounds.width * 0.42, 260), 390)
        let s = targetW / Self.designWidth

        // Use bounds + position with center anchor so scale animations expand strictly around optical center.
        lockupLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        lockupLayer.bounds = CGRect(x: 0, y: 0, width: Self.designWidth, height: Self.designHeight)
        lockupLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        lockupLayer.setAffineTransform(CGAffineTransform(scaleX: s, y: s))

        // Tile group centered at SVG (118, 110) with 512*0.36 = 184.32 design box + shadow bleed.
        let tileOuter: CGFloat = 512 * Self.tileScale
        let pad: CGFloat = 34
        tileGroupLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        tileGroupLayer.bounds = CGRect(x: 0, y: 0, width: tileOuter + pad * 2, height: tileOuter + pad * 2)
        tileGroupLayer.position = Self.tileCenter

        let innerOrigin = CGPoint(x: pad, y: pad)
        tileShadowBaseLayer.frame = tileGroupLayer.bounds
        squircleClipLayer.frame = CGRect(origin: innerOrigin, size: CGSize(width: tileOuter, height: tileOuter))
        if let mask = squircleClipLayer.mask as? CAShapeLayer {
            let scaledSq = Self.scaledSquirclePath(scale: Self.tileScale)
            mask.frame = squircleClipLayer.bounds
            mask.path = scaledSq
        }

        ribbonLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        ribbonLayer.bounds = CGRect(x: 0, y: 0, width: tileOuter, height: tileOuter)
        ribbonLayer.position = CGPoint(x: tileOuter * 0.5, y: tileOuter * 0.5)

        rimOverlayLayer.frame = CGRect(origin: innerOrigin, size: CGSize(width: tileOuter, height: tileOuter))

        // Wordmark clip matches SVG <clipPath id="wordmark-mask"><rect x="220" y="45" width="360" height="135" /></clipPath>.
        wordmarkClipLayer.frame = Self.wordmarkClipRect
        wordmarkLayer.anchorPoint = CGPoint(x: 0, y: 0)
        wordmarkLayer.bounds = CGRect(x: 0, y: 0, width: Self.wordmarkClipRect.width, height: Self.wordmarkClipRect.height)
        wordmarkLayer.position = .zero

        CATransaction.commit()
    }

    // MARK: - Layer Setup

    private func setupLayerHierarchy() {
        backdropLayer.startPoint = CGPoint(x: 0.15, y: 0.0)
        backdropLayer.endPoint = CGPoint(x: 0.85, y: 1.0)
        layer?.addSublayer(backdropLayer)

        sheenLayer.contentsGravity = .resizeAspectFill
        layer?.addSublayer(sheenLayer)

        lockupLayer.masksToBounds = false
        layer?.addSublayer(lockupLayer)

        wordmarkClipLayer.masksToBounds = true
        lockupLayer.addSublayer(wordmarkClipLayer)
        wordmarkLayer.contentsGravity = .resize
        wordmarkClipLayer.addSublayer(wordmarkLayer)

        tileGroupLayer.masksToBounds = false
        lockupLayer.addSublayer(tileGroupLayer)

        tileShadowBaseLayer.contentsGravity = .resize
        tileGroupLayer.addSublayer(tileShadowBaseLayer)

        let clipMask = CAShapeLayer()
        clipMask.fillColor = NSColor.white.cgColor
        squircleClipLayer.mask = clipMask
        squircleClipLayer.masksToBounds = true
        tileGroupLayer.addSublayer(squircleClipLayer)

        ribbonLayer.contentsGravity = .resize
        squircleClipLayer.addSublayer(ribbonLayer)

        rimOverlayLayer.contentsGravity = .resize
        tileGroupLayer.addSublayer(rimOverlayLayer)
    }

    private func syncAppearanceAndAssets() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)

        guard renderedDark != dark || abs(renderedScale - scale) > 0.1 else { return }
        renderedDark = dark
        renderedScale = scale

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if dark {
            backdropLayer.colors = [
                NSColor(srgbRed: 0.075, green: 0.078, blue: 0.094, alpha: 1).cgColor,
                NSColor(srgbRed: 0.043, green: 0.047, blue: 0.059, alpha: 1).cgColor,
                NSColor(srgbRed: 0.024, green: 0.024, blue: 0.031, alpha: 1).cgColor,
            ]
        } else {
            backdropLayer.colors = [
                NSColor(srgbRed: 0.965, green: 0.968, blue: 0.976, alpha: 1).cgColor,
                NSColor(srgbRed: 0.925, green: 0.930, blue: 0.945, alpha: 1).cgColor,
                NSColor(srgbRed: 0.895, green: 0.902, blue: 0.922, alpha: 1).cgColor,
            ]
        }
        backdropLayer.locations = [0.0, 0.55, 1.0]

        sheenLayer.contents = Self.renderAmbientSheen(isDark: dark)
        let tileOuter: CGFloat = 512 * Self.tileScale
        let pad: CGFloat = 34
        tileShadowBaseLayer.contents = Self.renderTileBase(size: CGSize(width: tileOuter + pad * 2, height: tileOuter + pad * 2), pad: pad, scale: scale)
        ribbonLayer.contents = Self.renderGlassRibbon(size: CGSize(width: tileOuter, height: tileOuter), scale: scale)
        rimOverlayLayer.contents = Self.renderTileRim(size: CGSize(width: tileOuter, height: tileOuter), scale: scale)
        wordmarkLayer.contents = Self.renderWordmark(size: Self.wordmarkClipRect.size, isDark: dark, scale: scale)

        CATransaction.commit()
    }

    // MARK: - Animation Choreography

    private func startAnimation() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if reduceMotion {
            // Tiered reduced motion: no scale bounce or spatial glide, only calm opacity fade.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tileGroupLayer.opacity = 1
            ribbonLayer.opacity = 1
            wordmarkLayer.opacity = 1
            lockupLayer.opacity = 0
            CATransaction.commit()

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = 0.16
            fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
            lockupLayer.opacity = 1.0
            lockupLayer.add(fadeIn, forKey: "reducedFadeIn")

            scheduleRevealComplete(after: 0.42)
            return
        }

        let now = CACurrentMediaTime()

        // 1. Tile: 0.00s -> 0.34s, scale(0.84 -> 1.0), opacity(0 -> 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tileGroupLayer.opacity = 1.0
        tileGroupLayer.transform = CATransform3DIdentity
        ribbonLayer.opacity = 1.0
        ribbonLayer.transform = CATransform3DIdentity
        wordmarkLayer.opacity = 1.0
        wordmarkLayer.transform = CATransform3DIdentity
        CATransaction.commit()

        let tileScaleAnim = CABasicAnimation(keyPath: "transform.scale")
        tileScaleAnim.fromValue = 0.84
        tileScaleAnim.toValue = 1.0
        tileScaleAnim.duration = 0.34
        tileScaleAnim.timingFunction = Self.revealCurve
        tileScaleAnim.fillMode = .backwards
        tileScaleAnim.beginTime = now
        tileGroupLayer.add(tileScaleAnim, forKey: "tileScale")

        let tileOpacityAnim = CABasicAnimation(keyPath: "opacity")
        tileOpacityAnim.fromValue = 0.0
        tileOpacityAnim.toValue = 1.0
        tileOpacityAnim.duration = 0.24
        tileOpacityAnim.timingFunction = Self.revealCurve
        tileOpacityAnim.fillMode = .backwards
        tileOpacityAnim.beginTime = now
        tileGroupLayer.add(tileOpacityAnim, forKey: "tileOpacity")

        // 2. Glass ribbon: 0.06s -> 0.44s -> 0.56s, diagonal glide with crisp overshoot settle inside squircle.
        let dxStart: CGFloat = -48.0 * Self.tileScale
        let dyStart: CGFloat = 44.0 * Self.tileScale
        let dxOver: CGFloat = 3.0 * Self.tileScale
        let dyOver: CGFloat = -3.0 * Self.tileScale

        let t0 = CATransform3DConcat(
            CATransform3DMakeScale(0.86, 0.86, 1),
            CATransform3DMakeTranslation(dxStart, dyStart, 0),
        )
        let t1 = CATransform3DConcat(
            CATransform3DMakeScale(1.02, 1.02, 1),
            CATransform3DMakeTranslation(dxOver, dyOver, 0),
        )
        let t2 = CATransform3DIdentity

        let ribbonTransform = CAKeyframeAnimation(keyPath: "transform")
        ribbonTransform.values = [t0, t1, t2]
        ribbonTransform.keyTimes = [0.0, 0.72, 1.0]
        ribbonTransform.timingFunctions = [Self.revealCurve, CAMediaTimingFunction(name: .easeOut)]
        ribbonTransform.duration = 0.50
        ribbonTransform.fillMode = .backwards
        ribbonTransform.beginTime = now + 0.06
        ribbonLayer.add(ribbonTransform, forKey: "ribbonGlide")

        let ribbonOpacity = CABasicAnimation(keyPath: "opacity")
        ribbonOpacity.fromValue = 0.0
        ribbonOpacity.toValue = 1.0
        ribbonOpacity.duration = 0.24
        ribbonOpacity.timingFunction = Self.revealCurve
        ribbonOpacity.fillMode = .backwards
        ribbonOpacity.beginTime = now + 0.06
        ribbonLayer.add(ribbonOpacity, forKey: "ribbonOpacity")

        // 3. Wordmark: 0.16s -> 0.56s, slides cleanly from behind the icon tile clip.
        let wordSlide = CABasicAnimation(keyPath: "transform.translation.x")
        wordSlide.fromValue = -34.0
        wordSlide.toValue = 0.0
        wordSlide.duration = 0.40
        wordSlide.timingFunction = Self.revealCurve
        wordSlide.fillMode = .backwards
        wordSlide.beginTime = now + 0.16
        wordmarkLayer.add(wordSlide, forKey: "wordSlide")

        let wordOpacity = CABasicAnimation(keyPath: "opacity")
        wordOpacity.fromValue = 0.0
        wordOpacity.toValue = 1.0
        wordOpacity.duration = 0.30
        wordOpacity.timingFunction = Self.revealCurve
        wordOpacity.fillMode = .backwards
        wordOpacity.beginTime = now + 0.16
        wordmarkLayer.add(wordOpacity, forKey: "wordOpacity")

        // Ensure view exits smoothly once both reveal (~0.66s) and initial auth check finish.
        scheduleRevealComplete(after: 0.66)
    }

    private func scheduleRevealComplete(after delay: TimeInterval) {
        holdTimer?.invalidate()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isRevealComplete = true
                self.beginExitIfReady()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        holdTimer = timer
    }

    private func beginExitIfReady() {
        guard !didStartExit, !isAuthLoading else { return }
        didStartExit = true

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration: TimeInterval = reduceMotion ? 0.18 : 0.24

        guard let rootLayer = layer else {
            onFinished?()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.opacity = 0.0
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.duration = duration
        fade.timingFunction = Self.exitCurve
        rootLayer.add(fade, forKey: "splashExitFade")

        if !reduceMotion {
            let s = lockupLayer.bounds.width > 1 ? (min(max(bounds.width * 0.42, 260), 390) / Self.designWidth) : 1.0
            let lift = CABasicAnimation(keyPath: "transform")
            lift.fromValue = CATransform3DMakeScale(s, s, 1)
            lift.toValue = CATransform3DMakeScale(s * 1.03, s * 1.03, 1)
            lift.duration = duration
            lift.timingFunction = Self.exitCurve
            lockupLayer.transform = CATransform3DMakeScale(s * 1.03, s * 1.03, 1)
            lockupLayer.add(lift, forKey: "splashExitScale")
        }

        exitTimer?.invalidate()
        let timer = Timer(timeInterval: duration + 0.02, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onFinished?()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        exitTimer = timer
    }

    // MARK: - Vector Asset Rendering (Cached Retina CGImages)

    private static func scaledSquirclePath(scale: CGFloat) -> CGPath {
        let r = squircleRect.applying(CGAffineTransform(scaleX: scale, y: scale))
        let rad = squircleRadius * scale
        return CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil)
    }

    private static func makeRibbonPath() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 84, y: 384))
        path.addCurve(to: CGPoint(x: 134, y: 188), control1: CGPoint(x: 116, y: 356), control2: CGPoint(x: 128, y: 280))
        path.addCurve(to: CGPoint(x: 206, y: 128), control1: CGPoint(x: 137, y: 142), control2: CGPoint(x: 168, y: 110))
        path.addCurve(to: CGPoint(x: 392, y: 232), control1: CGPoint(x: 258, y: 152), control2: CGPoint(x: 340, y: 198))
        path.addCurve(to: CGPoint(x: 392, y: 280), control1: CGPoint(x: 416, y: 248), control2: CGPoint(x: 416, y: 264))
        path.addCurve(to: CGPoint(x: 232, y: 366), control1: CGPoint(x: 344, y: 312), control2: CGPoint(x: 278, y: 344))
        path.addCurve(to: CGPoint(x: 214, y: 326), control1: CGPoint(x: 210, y: 376), control2: CGPoint(x: 190, y: 338))
        path.addCurve(to: CGPoint(x: 348, y: 262), control1: CGPoint(x: 260, y: 304), control2: CGPoint(x: 312, y: 280))
        path.addCurve(to: CGPoint(x: 348, y: 250), control1: CGPoint(x: 360, y: 256), control2: CGPoint(x: 360, y: 256))
        path.addCurve(to: CGPoint(x: 190, y: 170), control1: CGPoint(x: 302, y: 227), control2: CGPoint(x: 240, y: 195))
        path.addCurve(to: CGPoint(x: 172, y: 188), control1: CGPoint(x: 178, y: 164), control2: CGPoint(x: 172, y: 170))
        path.addCurve(to: CGPoint(x: 84, y: 384), control1: CGPoint(x: 172, y: 278), control2: CGPoint(x: 152, y: 356))
        path.closeSubpath()
        return path
    }

    private static func makeCGImage(size: CGSize, scale: CGFloat, draw: (CGContext) -> Void) -> CGImage? {
        let pxW = max(1, Int(ceil(size.width * scale)))
        let pxH = max(1, Int(ceil(size.height * scale)))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pxW,
                  height: pxH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
              )
        else { return nil }
        // Flip to top-down SVG coordinate system.
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)
        draw(ctx)
        return ctx.makeImage()
    }

    private static func makeGradient(_ stops: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)]) -> CGGradient? {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let comps = stops.flatMap { [$0.1, $0.2, $0.3, $0.4] }
        let locs = stops.map(\.0)
        return CGGradient(colorSpace: cs, colorComponents: comps, locations: locs, count: stops.count)
    }

    private static func renderAmbientSheen(isDark: Bool) -> CGImage? {
        let size = CGSize(width: 512, height: 512)
        return makeCGImage(size: size, scale: 1.0) { ctx in
            let alpha: CGFloat = isDark ? 0.055 : 0.25
            guard let grad = makeGradient([
                (0.0, 1, 1, 1, alpha),
                (0.55, 0.7, 0.75, 0.85, alpha * 0.25),
                (1.0, 1, 1, 1, 0.0),
            ]) else { return }
            let center = CGPoint(x: 256, y: 240)
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: 240, options: [])
        }
    }

    private static func renderTileBase(size: CGSize, pad: CGFloat, scale: CGFloat) -> CGImage? {
        let s = tileScale
        return makeCGImage(size: size, scale: scale) { ctx in
            ctx.translateBy(x: pad, y: pad)
            ctx.scaleBy(x: s, y: s)

            let sq = CGPath(roundedRect: squircleRect, cornerWidth: squircleRadius, cornerHeight: squircleRadius, transform: nil)

            // Icon drop shadow outside the squircle clip (SVG #icon-shadow).
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -14 * s * scale * 0.5), blur: 16 * s * scale * 0.7, color: NSColor.black.withAlphaComponent(0.55).cgColor)
            ctx.addPath(sq)
            ctx.setFillColor(NSColor(srgbRed: 0.04, green: 0.045, blue: 0.055, alpha: 1).cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(sq)
            ctx.clip()

            // Base dark obsidian gradient (#18191D -> #0C0D10 -> #040406).
            if let bgGrad = makeGradient([
                (0.00, 0.094, 0.098, 0.114, 1.0),
                (0.55, 0.047, 0.051, 0.063, 1.0),
                (1.00, 0.016, 0.016, 0.024, 1.0),
            ]) {
                ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 70, y: 46), end: CGPoint(x: 442, y: 466), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }

            // Primary silver aurora glow (cx=195, cy=215, r=175).
            if let aurora1 = makeGradient([
                (0.00, 1.0, 1.0, 1.0, 0.52),
                (0.55, 0.580, 0.639, 0.722, 0.18),
                (1.00, 0.580, 0.639, 0.722, 0.0),
            ]) {
                let c = CGPoint(x: 195, y: 215)
                ctx.drawRadialGradient(aurora1, startCenter: c, startRadius: 0, endCenter: c, endRadius: 175, options: [])
            }

            // Secondary slate aurora glow (cx=335, cy=305, r=170).
            if let aurora2 = makeGradient([
                (0.00, 0.796, 0.835, 0.882, 0.45),
                (0.55, 0.278, 0.333, 0.412, 0.16),
                (1.00, 0.278, 0.333, 0.412, 0.0),
            ]) {
                let c = CGPoint(x: 335, y: 305)
                ctx.drawRadialGradient(aurora2, startCenter: c, startRadius: 0, endCenter: c, endRadius: 170, options: [])
            }

            // Squircle top sheen.
            if let sheen = makeGradient([
                (0.00, 1.0, 1.0, 1.0, 0.14),
                (0.45, 0.886, 0.910, 0.941, 0.04),
                (1.00, 1.0, 1.0, 1.0, 0.0),
            ]) {
                let c = CGPoint(x: 46 + 420 * 0.30, y: 46 + 420 * 0.15)
                ctx.drawRadialGradient(sheen, startCenter: c, startRadius: 0, endCenter: c, endRadius: 420 * 0.65, options: [])
            }

            // Soft top-edge highlight curve.
            let edgeHighlight = CGMutablePath()
            edgeHighlight.move(to: CGPoint(x: 46, y: 150))
            edgeHighlight.addQuadCurve(to: CGPoint(x: 150, y: 46), control: CGPoint(x: 46, y: 46))
            edgeHighlight.addLine(to: CGPoint(x: 340, y: 46))
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 5 * s * scale, color: NSColor.white.withAlphaComponent(0.28).cgColor)
            ctx.addPath(edgeHighlight)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
            ctx.setLineWidth(6)
            ctx.setLineCap(.round)
            ctx.strokePath()
            ctx.restoreGState()

            ctx.restoreGState()
        }
    }

    private static func renderGlassRibbon(size: CGSize, scale: CGFloat) -> CGImage? {
        let s = tileScale
        return makeCGImage(size: size, scale: scale) { ctx in
            ctx.scaleBy(x: s, y: s)
            ctx.translateBy(x: 256, y: 258)
            ctx.scaleBy(x: 0.76, y: 0.76)
            ctx.translateBy(x: -256, y: -256)

            let ribbon = makeRibbonPath()

            // Soft caustic glow beneath the glass ribbon.
            ctx.saveGState()
            ctx.translateBy(x: 0, y: 14)
            ctx.setShadow(offset: .zero, blur: 14 * s * scale * 0.65, color: NSColor(srgbRed: 0.886, green: 0.910, blue: 0.941, alpha: 0.42).cgColor)
            ctx.addPath(ribbon)
            ctx.setFillColor(NSColor(srgbRed: 0.886, green: 0.910, blue: 0.941, alpha: 0.24).cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            // Main frosted glass body + depth drop shadow.
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -10 * s * scale * 0.5), blur: 10 * s * scale * 0.65, color: NSColor(srgbRed: 0.008, green: 0.024, blue: 0.090, alpha: 0.65).cgColor)
            ctx.addPath(ribbon)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.35).cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(ribbon)
            ctx.clip()

            if let body = makeGradient([
                (0.00, 1.0, 1.0, 1.0, 0.74),
                (0.32, 0.945, 0.961, 0.976, 0.42),
                (0.68, 0.580, 0.639, 0.722, 0.34),
                (1.00, 0.886, 0.910, 0.941, 0.54),
            ]) {
                ctx.drawLinearGradient(body, start: CGPoint(x: 110, y: 120), end: CGPoint(x: 395, y: 380), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }

            if let innerDepth = makeGradient([
                (0.00, 0.008, 0.024, 0.090, 0.55),
                (0.50, 0.008, 0.024, 0.090, 0.10),
                (1.00, 1.0, 1.0, 1.0, 0.0),
            ]) {
                ctx.drawLinearGradient(innerDepth, start: CGPoint(x: 400, y: 380), end: CGPoint(x: 120, y: 120), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }

            // Inner specular glow strokes.
            ctx.saveGState()
            ctx.translateBy(x: -6, y: -8)
            ctx.setShadow(offset: .zero, blur: 5 * s * scale, color: NSColor.white.withAlphaComponent(0.55).cgColor)
            ctx.addPath(ribbon)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.36).cgColor)
            ctx.setLineWidth(14)
            ctx.strokePath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.translateBy(x: 2, y: 3)
            ctx.addPath(ribbon)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.65).cgColor)
            ctx.setLineWidth(3.5)
            ctx.strokePath()
            ctx.restoreGState()

            ctx.restoreGState()

            // Crisp chrome rim stroke.
            ctx.saveGState()
            ctx.addPath(ribbon)
            ctx.setLineWidth(2.6)
            ctx.setLineJoin(.round)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            if let rim = makeGradient([
                (0.00, 1.0, 1.0, 1.0, 0.96),
                (0.35, 1.0, 1.0, 1.0, 0.68),
                (0.68, 0.796, 0.835, 0.882, 0.48),
                (1.00, 1.0, 1.0, 1.0, 0.82),
            ]) {
                ctx.drawLinearGradient(rim, start: CGPoint(x: 90, y: 120), end: CGPoint(x: 405, y: 380), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            ctx.restoreGState()
        }
    }

    private static func renderTileRim(size: CGSize, scale: CGFloat) -> CGImage? {
        let s = tileScale
        return makeCGImage(size: size, scale: scale) { ctx in
            ctx.scaleBy(x: s, y: s)
            let sq = CGPath(roundedRect: squircleRect, cornerWidth: squircleRadius, cornerHeight: squircleRadius, transform: nil)
            ctx.addPath(sq)
            ctx.setLineWidth(2.5)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            if let rim = makeGradient([
                (0.00, 1.0, 1.0, 1.0, 0.55),
                (0.30, 1.0, 1.0, 1.0, 0.22),
                (0.70, 0.796, 0.835, 0.882, 0.16),
                (1.00, 1.0, 1.0, 1.0, 0.28),
            ]) {
                ctx.drawLinearGradient(rim, start: CGPoint(x: 60, y: 46), end: CGPoint(x: 452, y: 466), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }
    }

    private static func renderWordmark(size: CGSize, isDark: Bool, scale: CGFloat) -> CGImage? {
        makeCGImage(size: size, scale: scale) { ctx in
            // Align SVG wordmark coordinates into wordmarkClipRect (x=220, y=45) with SVG transform="translate(4, 0)".
            ctx.translateBy(x: -wordmarkClipRect.minX + 4, y: -wordmarkClipRect.minY)
            let path = parseSVGPath(wordmarkPathData)
            ctx.addPath(path)
            ctx.clip()

            let grad: CGGradient?
            if isDark {
                grad = makeGradient([
                    (0.00, 1.0, 1.0, 1.0, 1.0),
                    (0.58, 0.886, 0.910, 0.941, 1.0),
                    (1.00, 0.580, 0.639, 0.722, 1.0),
                ])
            } else {
                grad = makeGradient([
                    (0.00, 0.075, 0.082, 0.102, 1.0),
                    (0.58, 0.180, 0.215, 0.285, 1.0),
                    (1.00, 0.340, 0.400, 0.490, 1.0),
                ])
            }
            if let grad {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 230, y: 65), end: CGPoint(x: 230, y: 165), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }
    }

    // Minimal absolute-command SVG path parser covering M, L, H, V, Q, Z from glidify-logo-2-app-glide.svg.
    private static func parseSVGPath(_ d: String) -> CGPath {
        let path = CGMutablePath()
        var current = CGPoint.zero
        var command: Character = "M"
        let utf8 = Array(d.utf8)
        var i = 0
        let count = utf8.count

        func skipSep() {
            while i < count {
                let b = utf8[i]
                if b == 32 || b == 9 || b == 10 || b == 13 || b == 44 {
                    i += 1
                } else {
                    break
                }
            }
        }

        func readNumber() -> CGFloat? {
            skipSep()
            guard i < count else { return nil }
            let start = i
            if utf8[i] == 45 || utf8[i] == 43 { i += 1 }
            var hasDigit = false
            while i < count && utf8[i] >= 48 && utf8[i] <= 57 {
                hasDigit = true
                i += 1
            }
            if i < count && utf8[i] == 46 {
                i += 1
                while i < count && utf8[i] >= 48 && utf8[i] <= 57 {
                    hasDigit = true
                    i += 1
                }
            }
            guard hasDigit else {
                i = start
                return nil
            }
            guard let str = String(bytes: utf8[start ..< i], encoding: .utf8),
                  let val = Double(str)
            else { return nil }
            return CGFloat(val)
        }

        while i < count {
            skipSep()
            guard i < count else { break }
            let b = utf8[i]
            if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) {
                command = Character(UnicodeScalar(b))
                i += 1
            }

            switch command {
            case "M":
                if let x = readNumber(), let y = readNumber() {
                    current = CGPoint(x: x, y: y)
                    path.move(to: current)
                    command = "L"
                } else {
                    i += 1
                }
            case "L":
                if let x = readNumber(), let y = readNumber() {
                    current = CGPoint(x: x, y: y)
                    path.addLine(to: current)
                } else {
                    i += 1
                }
            case "H":
                if let x = readNumber() {
                    current.x = x
                    path.addLine(to: current)
                } else {
                    i += 1
                }
            case "V":
                if let y = readNumber() {
                    current.y = y
                    path.addLine(to: current)
                } else {
                    i += 1
                }
            case "Q":
                if let cx = readNumber(), let cy = readNumber(), let x = readNumber(), let y = readNumber() {
                    current = CGPoint(x: x, y: y)
                    path.addQuadCurve(to: current, control: CGPoint(x: cx, y: cy))
                } else {
                    i += 1
                }
            case "Z", "z":
                path.closeSubpath()
            default:
                i += 1
            }
        }
        return path
    }

    // Verbatim Inter Bold vectorized "Glidify" wordmark path from /glidify-logo-2-app-glide.svg.
    private static let wordmarkPathData =
        "M259.712890625 140.8984375Q250.32421875 140.8984375 243.2490234375 136.7431640625Q236.173828125 132.587890625 232.1982421875 124.8837890625Q228.22265625 117.1796875 228.22265625 106.623046875Q228.22265625 95.751953125 232.35546875 88.0478515625Q236.48828125 80.34375 243.541015625 76.255859375Q250.59375 72.16796875 259.3984375 72.16796875Q265.05859375 72.16796875 269.9326171875 73.8076171875Q274.806640625 75.447265625 278.6025390625 78.45703125Q282.3984375 81.466796875 284.8017578125 85.5771484375Q287.205078125 89.6875 287.923828125 94.673828125H273.998046875Q273.279296875 92.248046875 271.9990234375 90.3388671875Q270.71875 88.4296875 268.8994140625 87.08203125Q267.080078125 85.734375 264.744140625 85.0380859375Q262.408203125 84.341796875 259.623046875 84.341796875Q254.45703125 84.341796875 250.50390625 86.9248046875Q246.55078125 89.5078125 244.349609375 94.44921875Q242.1484375 99.390625 242.1484375 106.48828125Q242.1484375 113.5859375 244.3271484375 118.5498046875Q246.505859375 123.513671875 250.458984375 126.119140625Q254.412109375 128.724609375 259.802734375 128.724609375Q264.654296875 128.724609375 268.11328125 126.97265625Q271.572265625 125.220703125 273.4365234375 121.9638671875Q275.30078125 118.70703125 275.30078125 114.349609375L278.17578125 114.75390625H260.74609375V104.33203125H288.59765625V112.6875Q288.59765625 121.4921875 284.869140625 127.8037109375Q281.140625 134.115234375 274.626953125 137.5068359375Q268.11328125 140.8984375 259.712890625 140.8984375Z M309.071484375 73.06640625V140.0H295.594921875V73.06640625Z M317.3265625 140.0V89.77734375H330.803125V140.0ZM324.06484375 83.21875Q321.01015625 83.21875 318.85390625 81.197265625Q316.69765625 79.17578125 316.69765625 76.30078125Q316.69765625 73.42578125 318.85390625 71.404296875Q321.01015625 69.3828125 324.06484375 69.3828125Q327.11953125 69.3828125 329.2982421875 71.3818359375Q331.476953125 73.380859375 331.476953125 76.30078125Q331.476953125 79.17578125 329.2982421875 81.197265625Q327.11953125 83.21875 324.06484375 83.21875Z M357.38632812500003 140.853515625Q351.63632812500003 140.853515625 346.98691406250003 137.8662109375Q342.33750000000003 134.87890625 339.64218750000003 129.1064453125Q336.94687500000003 123.333984375 336.94687500000003 114.978515625Q336.94687500000003 106.3984375 339.73203125000003 100.6484375Q342.51718750000003 94.8984375 347.14414062500003 92.0234375Q351.77109375000003 89.1484375 357.34140625000003 89.1484375Q361.60898437500003 89.1484375 364.43906250000003 90.5859375Q367.26914062500003 92.0234375 369.02109375000003 94.134765625Q370.77304687500003 96.24609375 371.62656250000003 98.22265625H372.07578125000003V73.06640625H385.55234375000003V140.0H372.30039062500003V131.958984375H371.62656250000003Q370.72812500000003 133.98046875 368.95371093750003 136.0244140625Q367.17929687500003 138.068359375 364.34921875000003 139.4609375Q361.51914062500003 140.853515625 357.38632812500003 140.853515625ZM361.56406250000003 130.02734375Q364.97812500000003 130.02734375 367.40390625000003 128.140625Q369.82968750000003 126.25390625 371.08750000000003 122.8623046875Q372.34531250000003 119.470703125 372.34531250000003 114.93359375Q372.34531250000003 110.3515625 371.10996093750003 107.0048828125Q369.87460937500003 103.658203125 367.44882812500003 101.7939453125Q365.02304687500003 99.9296875 361.56406250000003 99.9296875Q358.01523437500003 99.9296875 355.61191406250003 101.861328125Q353.20859375000003 103.79296875 351.99570312500003 107.162109375Q350.78281250000003 110.53125 350.78281250000003 114.93359375Q350.78281250000003 119.3359375 352.01816406250003 122.75Q353.25351562500003 126.1640625 355.65683593750003 128.095703125Q358.06015625000003 130.02734375 361.56406250000003 130.02734375Z M393.85234375000005 140.0V89.77734375H407.32890625000005V140.0ZM400.59062500000005 83.21875Q397.53593750000005 83.21875 395.37968750000005 81.197265625Q393.22343750000005 79.17578125 393.22343750000005 76.30078125Q393.22343750000005 73.42578125 395.37968750000005 71.404296875Q397.53593750000005 69.3828125 400.59062500000005 69.3828125Q403.64531250000005 69.3828125 405.82402343750005 71.3818359375Q408.00273437500005 73.380859375 408.00273437500005 76.30078125Q408.00273437500005 79.17578125 405.82402343750005 81.197265625Q403.64531250000005 83.21875 400.59062500000005 83.21875Z M443.52539062500006 89.77734375V100.064453125H410.73242187500006V89.77734375ZM419.58203125000006 140.0V85.9140625Q419.58203125000006 80.568359375 421.71582031250006 77.01953125Q423.84960937500006 73.470703125 427.53320312500006 71.6962890625Q431.21679687500006 69.921875 435.88867187500006 69.921875Q439.07812500000006 69.921875 441.70605468750006 70.4384765625Q444.33398437500006 70.955078125 445.54687500000006 71.314453125L443.12109375000006 81.466796875Q442.26757812500006 81.2421875 441.12207031250006 81.017578125Q439.97656250000006 80.79296875 438.62890625000006 80.79296875Q435.57421875000006 80.79296875 434.29394531250006 82.2529296875Q433.01367187500006 83.712890625 433.01367187500006 86.36328125V140.0Z M448.63593750000007 157.7890625 451.73554687500007 147.63671875 453.39765625000007 148.041015625Q456.09296875000007 148.759765625 458.20429687500007 148.4453125Q460.31562500000007 148.130859375 461.59589843750007 146.73828125Q462.87617187500007 145.345703125 463.14570312500007 142.830078125L463.50507812500007 140.134765625L444.63789062500007 89.77734375H458.96796875000007L467.41328125000007 115.83203125Q468.94062500000007 120.7734375 469.90644531250007 125.71484375Q470.87226562500007 130.65625 472.13007812500007 136.046875H468.98554687500007Q470.19843750000007 130.65625 471.41132812500007 125.6923828125Q472.62421875000007 120.728515625 474.24140625000007 115.83203125L483.04609375000007 89.77734375H497.19648437500007L475.85859375000007 145.9296875Q474.33125000000007 149.97265625 471.95039062500007 152.9375Q469.56953125000007 155.90234375 466.02070312500007 157.51953125Q462.47187500000007 159.13671875 457.44062500000007 159.13671875Q454.74531250000007 159.13671875 452.40937500000007 158.7548828125Q450.07343750000007 158.373046875 448.63593750000007 157.7890625Z"
}
