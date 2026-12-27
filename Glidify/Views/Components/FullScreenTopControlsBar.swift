//
//  FullScreenTopControlsBar.swift
//  Glidify
//
//  Pure-AppKit top-right control bar for FullScreenPlayerView split into three
//  distinct native Liquid Glass capsules: contextual toggles (dual lyrics) that
//  slide out smoothly beside the switcher, exclusive mode switcher (Artwork /
//  Lyrics / Sleep Timer) with a soft translucent glass highlight pill, and
//  window utility actions (native full screen / exit).
//

import AppKit
import SwiftUI

enum FullScreenPlayerMode: Int, CaseIterable {
    case artwork
    case lyrics
    case equalizer
    case sleepTimer
}

struct FullScreenTopControlsBar: NSViewRepresentable {
    let mode: FullScreenPlayerMode
    var isHidden: Bool = false
    let hasLyrics: Bool
    let dualLyricsEnabled: Bool
    let showVisualizerToggle: Bool
    let visualizerEnabled: Bool
    let visualizerStyle: CircularVisualizerStyle
    let isSleepTimerActive: Bool
    let isNativeFullScreen: Bool
    let sleepTimerTooltip: String
    let onSelectMode: (FullScreenPlayerMode) -> Void
    let onToggleDualLyrics: () -> Void
    let onToggleVisualizer: () -> Void
    let onSelectVisualizerStyle: (CircularVisualizerStyle) -> Void
    let onToggleNativeFullScreen: () -> Void
    let onExit: () -> Void

    func makeNSView(context _: Context) -> FullScreenTopControlsNSView {
        FullScreenTopControlsNSView()
    }

    func updateNSView(_ view: FullScreenTopControlsNSView, context _: Context) {
        if view.isHidden != isHidden {
            view.isHidden = isHidden
        }
        view.onSelectMode = onSelectMode
        view.onToggleDualLyrics = onToggleDualLyrics
        view.onToggleVisualizer = onToggleVisualizer
        view.onSelectVisualizerStyle = onSelectVisualizerStyle
        view.onToggleNativeFullScreen = onToggleNativeFullScreen
        view.onExit = onExit
        view.applyState(
            mode: mode,
            hasLyrics: hasLyrics,
            dualLyricsEnabled: dualLyricsEnabled,
            showVisualizerToggle: showVisualizerToggle,
            visualizerEnabled: visualizerEnabled,
            visualizerStyle: visualizerStyle,
            isSleepTimerActive: isSleepTimerActive,
            isNativeFullScreen: isNativeFullScreen,
            sleepTimerTooltip: sleepTimerTooltip,
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FullScreenTopControlsNSView, context _: Context) -> CGSize? {
        nsView.intrinsicBarSize
    }
}

final class FullScreenTopControlsNSView: NSView {
    override var isFlipped: Bool { true }

    var onSelectMode: ((FullScreenPlayerMode) -> Void)?
    var onToggleDualLyrics: (() -> Void)?
    var onToggleVisualizer: (() -> Void)?
    var onSelectVisualizerStyle: ((CircularVisualizerStyle) -> Void)?
    var onToggleNativeFullScreen: (() -> Void)?
    var onExit: (() -> Void)?

    private let height: CGFloat = 42
    private let groupGap: CGFloat = 10
    private let itemGap: CGFloat = 3
    private let itemWidth: CGFloat = 42
    private let itemHeight: CGFloat = 34
    private let capsulePad: CGFloat = 4

    // Capsule 0: Dual-button visualizer switcher (Cava Bars / Aura) with sliding glass pill
    private let visualizerCapsule = GlassCapsuleContainer()
    private let vizPillLayer = CALayer()
    private let vizBarsBtn = CapsuleSymbolButton()
    private let vizAuraBtn = CapsuleSymbolButton()

    // Capsule 1: Contextual toggle(s) (Dual Lyrics)
    private let togglesCapsule = GlassCapsuleContainer()
    private let dualLyricsBtn = CapsuleSymbolButton()

    // Capsule 2: Exclusive mode switcher (Artwork / Lyrics / Equalizer / Sleep Timer)
    private let modesCapsule = GlassCapsuleContainer()
    private let modePillLayer = CALayer()
    private let artworkBtn = CapsuleSymbolButton()
    private let lyricsBtn = CapsuleSymbolButton()
    private let eqBtn = CapsuleSymbolButton()
    private let sleepBtn = CapsuleSymbolButton()

    // Capsule 3: Window controls (Native Full Screen / Close)
    private let windowCapsule = GlassCapsuleContainer()
    private let nativeFSBtn = CapsuleSymbolButton()
    private let exitBtn = CapsuleSymbolButton()

    private var currentMode: FullScreenPlayerMode = .lyrics
    private var showTogglesCapsule = false
    private var showVisualizerCapsule = false
    private var currentVisualizerEnabled = false
    private var currentVisualizerStyle: CircularVisualizerStyle = .bars
    private var hasInitialized = false
    private var hasLaidOut = false
    private var visualizerHideGeneration = 0

    private static let symPhoto = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
    private static let symLyrics = NSImage(systemSymbolName: "quote.bubble", accessibilityDescription: nil)
    private static let symLyricsFill = NSImage(systemSymbolName: "quote.bubble.fill", accessibilityDescription: nil)
    private static let symEQ = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
    private static let symMoon = NSImage(systemSymbolName: "moon", accessibilityDescription: nil)
    private static let symMoonFill = NSImage(systemSymbolName: "moon.fill", accessibilityDescription: nil)
    private static let symMoonZzz = NSImage(systemSymbolName: "moon.zzz.fill", accessibilityDescription: nil)
    private static let symCaptions = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: nil)
    private static let symCaptionsFill = NSImage(systemSymbolName: "captions.bubble.fill", accessibilityDescription: nil)
    private static let symWaveform = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
    private static let symAura = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
    private static let symExpand = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)
    private static let symCollapse = NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: nil)
    private static let symClose = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)

    // Constant total width prevents SwiftUI overlay jumps while contextual toggles slide out.
    var intrinsicBarSize: CGSize {
        let vizW = capsulePad * 2 + itemWidth * 2 + itemGap
        let toggleW = capsulePad * 2 + itemWidth
        let modeW = capsulePad * 2 + itemWidth * 4 + itemGap * 3
        let winW = capsulePad * 2 + itemWidth * 2 + itemGap
        return CGSize(width: vizW + groupGap + toggleW + groupGap + modeW + groupGap + winW, height: height)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        setupCapsules()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupCapsules() {
        // Capsule 0: dual-button visualizer switcher (click active button to hide visualizer)
        vizPillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
        vizPillLayer.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        vizPillLayer.borderWidth = 0.75
        vizPillLayer.cornerCurve = .continuous
        vizPillLayer.cornerRadius = itemHeight * 0.5
        vizPillLayer.opacity = 0
        visualizerCapsule.contentView.layer?.addSublayer(vizPillLayer)

        vizBarsBtn.toolTip = "Cava Bars"
        vizBarsBtn.setAccessibilityLabel("Cava Bars")
        vizBarsBtn.onClick = { [weak self] in
            guard let self else { return }
            if self.currentVisualizerEnabled && self.currentVisualizerStyle == .bars {
                self.onToggleVisualizer?()
            } else {
                self.onSelectVisualizerStyle?(.bars)
            }
        }

        vizAuraBtn.toolTip = "Aura"
        vizAuraBtn.setAccessibilityLabel("Aura")
        vizAuraBtn.onClick = { [weak self] in
            guard let self else { return }
            if self.currentVisualizerEnabled && self.currentVisualizerStyle == .aura {
                self.onToggleVisualizer?()
            } else {
                self.onSelectVisualizerStyle?(.aura)
            }
        }

        visualizerCapsule.contentView.addSubview(vizBarsBtn)
        visualizerCapsule.contentView.addSubview(vizAuraBtn)
        addSubview(visualizerCapsule)

        // Capsule 1: contextual toggles (placed beneath modesCapsule so it slides smoothly out from behind it)
        dualLyricsBtn.toolTip = String(localized: "lyrics.dual_subtitles")
        dualLyricsBtn.setAccessibilityLabel(String(localized: "lyrics.dual_subtitles"))
        dualLyricsBtn.onClick = { [weak self] in self?.onToggleDualLyrics?() }
        togglesCapsule.contentView.addSubview(dualLyricsBtn)
        addSubview(togglesCapsule)

        // Capsule 2: exclusive mode switcher with soft translucent grey glass highlight
        modePillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
        modePillLayer.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        modePillLayer.borderWidth = 0.75
        modePillLayer.cornerCurve = .continuous
        modePillLayer.cornerRadius = itemHeight * 0.5
        modesCapsule.contentView.layer?.addSublayer(modePillLayer)

        artworkBtn.toolTip = "Artwork"
        artworkBtn.setAccessibilityLabel("Artwork")
        artworkBtn.onClick = { [weak self] in self?.onSelectMode?(.artwork) }

        lyricsBtn.toolTip = String(localized: "full_screen_player.lyrics")
        lyricsBtn.setAccessibilityLabel(String(localized: "full_screen_player.lyrics"))
        lyricsBtn.onClick = { [weak self] in self?.onSelectMode?(.lyrics) }

        eqBtn.toolTip = String(localized: "eq.title")
        eqBtn.setAccessibilityLabel(String(localized: "eq.title"))
        eqBtn.onClick = { [weak self] in self?.onSelectMode?(.equalizer) }

        sleepBtn.toolTip = String(localized: "sleep_timer.title")
        sleepBtn.setAccessibilityLabel(String(localized: "sleep_timer.title"))
        sleepBtn.onClick = { [weak self] in self?.onSelectMode?(.sleepTimer) }

        for btn in [artworkBtn, lyricsBtn, eqBtn, sleepBtn] {
            modesCapsule.contentView.addSubview(btn)
        }
        addSubview(modesCapsule)

        // Capsule 3: window actions
        nativeFSBtn.toolTip = String(localized: "full_screen_player.native_fullscreen")
        nativeFSBtn.setAccessibilityLabel(String(localized: "full_screen_player.native_fullscreen"))
        nativeFSBtn.onClick = { [weak self] in self?.onToggleNativeFullScreen?() }

        exitBtn.toolTip = String(localized: "full_screen_player.exit")
        exitBtn.setAccessibilityLabel(String(localized: "full_screen_player.exit"))
        exitBtn.onClick = { [weak self] in
            self?.clearAllHovers(animated: false)
            self?.onExit?()
        }

        for btn in [nativeFSBtn, exitBtn] {
            windowCapsule.contentView.addSubview(btn)
        }
        addSubview(windowCapsule)
        wireHoverCoordination()
    }

    func applyState(
        mode: FullScreenPlayerMode,
        hasLyrics: Bool,
        dualLyricsEnabled: Bool,
        showVisualizerToggle: Bool,
        visualizerEnabled: Bool,
        visualizerStyle: CircularVisualizerStyle,
        isSleepTimerActive: Bool,
        isNativeFullScreen: Bool,
        sleepTimerTooltip: String,
    ) {
        let modeChanged = (mode != currentMode)
        currentMode = mode
        let vizChanged = (visualizerEnabled != currentVisualizerEnabled) || (visualizerStyle != currentVisualizerStyle)
        let vizEnabledChanged = (visualizerEnabled != currentVisualizerEnabled)
        let vizStyleChanged = (visualizerStyle != currentVisualizerStyle)
        currentVisualizerEnabled = visualizerEnabled
        currentVisualizerStyle = visualizerStyle
        let nextShowToggles = (mode == .lyrics && hasLyrics)
        let toggleVisibilityChanged = (nextShowToggles != showTogglesCapsule)
        showTogglesCapsule = nextShowToggles
        let visualizerVisibilityChanged = (showVisualizerToggle != showVisualizerCapsule)
        showVisualizerCapsule = showVisualizerToggle

        let activeInk = NSColor.white
        let inactiveInk = NSColor.white.withAlphaComponent(0.60)
        let disabledInk = NSColor.white.withAlphaComponent(0.28)
        let activeFill = NSColor.white.withAlphaComponent(0.22)
        let activeBorder = NSColor.white.withAlphaComponent(0.24)

        let barsActive = visualizerEnabled && visualizerStyle == .bars
        let auraActive = visualizerEnabled && visualizerStyle == .aura
        vizBarsBtn.configure(
            symbol: Self.symWaveform,
            tint: barsActive ? activeInk : NSColor.white.withAlphaComponent(0.72),
            fillColor: .clear,
            borderColor: .clear,
            isEnabled: showVisualizerCapsule,
            animated: hasInitialized && vizChanged,
        )
        vizAuraBtn.configure(
            symbol: Self.symAura,
            tint: auraActive ? activeInk : NSColor.white.withAlphaComponent(0.72),
            fillColor: .clear,
            borderColor: .clear,
            isEnabled: showVisualizerCapsule,
            animated: hasInitialized && vizChanged,
        )

        dualLyricsBtn.configure(
            symbol: dualLyricsEnabled ? Self.symCaptionsFill : Self.symCaptions,
            tint: dualLyricsEnabled ? activeInk : NSColor.white.withAlphaComponent(0.76),
            fillColor: dualLyricsEnabled ? activeFill : .clear,
            borderColor: dualLyricsEnabled ? activeBorder : .clear,
            isEnabled: showTogglesCapsule,
            animated: hasInitialized,
        )

        artworkBtn.configure(
            symbol: Self.symPhoto,
            tint: mode == .artwork ? activeInk : inactiveInk,
            fillColor: .clear,
            borderColor: .clear,
            isEnabled: true,
            animated: hasInitialized && modeChanged,
        )

        lyricsBtn.configure(
            symbol: mode == .lyrics ? Self.symLyricsFill : Self.symLyrics,
            tint: !hasLyrics ? disabledInk : (mode == .lyrics ? activeInk : inactiveInk),
            fillColor: .clear,
            borderColor: .clear,
            isEnabled: hasLyrics,
            animated: hasInitialized && modeChanged,
        )
        lyricsBtn.toolTip = String(localized: hasLyrics ? "full_screen_player.lyrics" : "lyrics.unavailable")

        eqBtn.configure(
            symbol: Self.symEQ,
            tint: mode == .equalizer ? activeInk : inactiveInk,
            fillColor: .clear,
            borderColor: .clear,
            isEnabled: true,
            animated: hasInitialized && modeChanged,
        )

        let sleepSymbol = isSleepTimerActive ? Self.symMoonZzz : (mode == .sleepTimer ? Self.symMoonFill : Self.symMoon)
        sleepBtn.configure(
            symbol: sleepSymbol,
            tint: mode == .sleepTimer ? activeInk : (isSleepTimerActive ? NSColor.white.withAlphaComponent(0.92) : inactiveInk),
            fillColor: .clear,
            borderColor: .clear,
            isEnabled: true,
            animated: hasInitialized && modeChanged,
        )
        sleepBtn.toolTip = sleepTimerTooltip

        nativeFSBtn.configure(
            symbol: isNativeFullScreen ? Self.symCollapse : Self.symExpand,
            tint: NSColor.white.withAlphaComponent(0.84),
            fillColor: .clear,
            borderColor: .clear,
            isEnabled: true,
            animated: false,
        )
        exitBtn.configure(
            symbol: Self.symClose,
            tint: NSColor.white.withAlphaComponent(0.84),
            fillColor: .clear,
            borderColor: .clear,
            isEnabled: true,
            animated: false,
        )

        let canAnimate = hasInitialized && hasLaidOut && bounds.width >= intrinsicBarSize.width * 0.5
        positionModePill(animated: canAnimate && modeChanged)
        positionVizPill(animated: canAnimate && vizChanged, slideStyle: vizStyleChanged && !vizEnabledChanged)
        updateTogglesCapsuleVisibility(animated: canAnimate && toggleVisibilityChanged)
        updateVisualizerCapsuleVisibility(animated: canAnimate && (visualizerVisibilityChanged || toggleVisibilityChanged))
        hasInitialized = true
    }

    override var intrinsicContentSize: NSSize {
        intrinsicBarSize
    }

    override func layout() {
        super.layout()
        guard bounds.width >= intrinsicBarSize.width * 0.5 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let modeW = capsulePad * 2 + itemWidth * 4 + itemGap * 3
        let winW = capsulePad * 2 + itemWidth * 2 + itemGap
        let toggleW = capsulePad * 2 + itemWidth
        let step = itemWidth + itemGap

        var x = bounds.width - winW
        windowCapsule.frame = NSRect(x: x, y: 0, width: winW, height: height)
        nativeFSBtn.frame = NSRect(x: capsulePad, y: capsulePad, width: itemWidth, height: itemHeight)
        exitBtn.frame = NSRect(x: capsulePad + step, y: capsulePad, width: itemWidth, height: itemHeight)

        x -= groupGap + modeW
        modesCapsule.frame = NSRect(x: x, y: 0, width: modeW, height: height)
        artworkBtn.frame = NSRect(x: capsulePad, y: capsulePad, width: itemWidth, height: itemHeight)
        lyricsBtn.frame = NSRect(x: capsulePad + step, y: capsulePad, width: itemWidth, height: itemHeight)
        eqBtn.frame = NSRect(x: capsulePad + step * 2, y: capsulePad, width: itemWidth, height: itemHeight)
        sleepBtn.frame = NSRect(x: capsulePad + step * 3, y: capsulePad, width: itemWidth, height: itemHeight)

        let shownToggleX = x - groupGap - toggleW
        togglesCapsule.frame = NSRect(x: shownToggleX, y: 0, width: toggleW, height: height)
        dualLyricsBtn.frame = NSRect(x: capsulePad, y: capsulePad, width: itemWidth, height: itemHeight)

        let vizW = capsulePad * 2 + itemWidth * 2 + itemGap
        let shownVizX = showTogglesCapsule ? (shownToggleX - groupGap - vizW) : shownToggleX
        visualizerCapsule.frame = NSRect(x: shownVizX, y: 0, width: vizW, height: height)
        vizBarsBtn.frame = NSRect(x: capsulePad, y: capsulePad, width: itemWidth, height: itemHeight)
        vizAuraBtn.frame = NSRect(x: capsulePad + step, y: capsulePad, width: itemWidth, height: itemHeight)

        if !hasLaidOut {
            hasLaidOut = true
            togglesCapsule.layer?.removeAllAnimations()
            togglesCapsule.layer?.transform = showTogglesCapsule ? CATransform3DIdentity : CATransform3DMakeTranslation(36, 0, 0)
            togglesCapsule.layer?.opacity = showTogglesCapsule ? 1 : 0
            togglesCapsule.isHidden = !showTogglesCapsule

            let hiddenX = x - vizW * 0.5
            visualizerCapsule.layer?.removeAllAnimations()
            visualizerCapsule.layer?.transform = showVisualizerCapsule ? CATransform3DIdentity : CATransform3DMakeTranslation(hiddenX - shownVizX, 0, 0)
            visualizerCapsule.layer?.opacity = showVisualizerCapsule ? 1 : 0
            visualizerCapsule.isHidden = !showVisualizerCapsule
        }

        positionModePill(animated: false)
        positionVizPill(animated: false, slideStyle: false)
    }

    private var allButtons: [CapsuleSymbolButton] {
        [vizBarsBtn, vizAuraBtn, dualLyricsBtn, artworkBtn, lyricsBtn, eqBtn, sleepBtn, nativeFSBtn, exitBtn]
    }
    private weak var hoveredButton: CapsuleSymbolButton?
    private var barTrackingArea: NSTrackingArea?
    private var windowResignObserver: NSObjectProtocol?

    private func wireHoverCoordination() {
        for btn in allButtons {
            btn.onHoverChanged = { [weak self, weak btn] hovering in
                guard let self, let btn else { return }
                if hovering {
                    if let prev = self.hoveredButton, prev !== btn {
                        prev.clearHover(animated: true)
                    }
                    self.hoveredButton = btn
                } else if self.hoveredButton === btn {
                    self.hoveredButton = nil
                }
            }
        }
    }

    private func clearAllHovers(animated: Bool = true) {
        hoveredButton = nil
        for btn in allButtons {
            btn.clearHover(animated: animated)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let barTrackingArea { removeTrackingArea(barTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        barTrackingArea = area
    }

    override func mouseExited(with _: NSEvent) {
        clearAllHovers(animated: true)
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard let current = hoveredButton else { return }
        let ptInBtn = current.convert(pt, from: self)
        if !current.bounds.contains(ptInBtn) {
            current.clearHover(animated: true)
            hoveredButton = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowResignObserver {
            NotificationCenter.default.removeObserver(windowResignObserver)
            self.windowResignObserver = nil
        }
        if let win = window {
            windowResignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: win,
                queue: .main,
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.clearAllHovers(animated: false)
                }
            }
        } else {
            clearAllHovers(animated: false)
        }
    }

    private func updateTogglesCapsuleVisibility(animated: Bool) {
        let toggleW = capsulePad * 2 + itemWidth
        let modeW = capsulePad * 2 + itemWidth * 4 + itemGap * 3
        let winW = capsulePad * 2 + itemWidth * 2 + itemGap
        let modesX = bounds.width - winW - groupGap - modeW
        let shownX = modesX - groupGap - toggleW
        togglesCapsule.frame = NSRect(x: shownX, y: 0, width: toggleW, height: height)

        let targetTransform = showTogglesCapsule ? CATransform3DIdentity : CATransform3DMakeTranslation(36, 0, 0)
        let targetAlpha: Float = showTogglesCapsule ? 1.0 : 0.0

        guard let layer = togglesCapsule.layer else { return }
        if showTogglesCapsule {
            togglesCapsule.isHidden = false
        }

        if animated {
            let fromTx = (layer.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat)
                ?? (layer.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0)
            let fromAlpha = layer.presentation()?.opacity ?? layer.opacity

            let slide = CASpringAnimation(keyPath: "transform.translation.x")
            slide.fromValue = fromTx
            slide.toValue = showTogglesCapsule ? 0.0 : 36.0
            slide.mass = 1.0
            slide.stiffness = MotionTokens.panelSpec.stiffness
            slide.damping = MotionTokens.panelSpec.damping
            slide.duration = slide.settlingDuration

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = fromAlpha
            fade.toValue = targetAlpha
            fade.duration = showTogglesCapsule ? 0.22 : 0.16
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = targetTransform
            layer.opacity = targetAlpha
            if !showTogglesCapsule {
                let hideToken = currentMode
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                    guard let self, !self.showTogglesCapsule, self.currentMode == hideToken else { return }
                    self.togglesCapsule.isHidden = true
                }
            }
            CATransaction.commit()

            layer.add(slide, forKey: "toggleSlide")
            layer.add(fade, forKey: "toggleFade")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            layer.transform = targetTransform
            layer.opacity = targetAlpha
            togglesCapsule.isHidden = !showTogglesCapsule
            CATransaction.commit()
        }
    }

    private func updateVisualizerCapsuleVisibility(animated: Bool) {
        let vizW = capsulePad * 2 + itemWidth * 2 + itemGap
        let toggleW = capsulePad * 2 + itemWidth
        let modeW = capsulePad * 2 + itemWidth * 4 + itemGap * 3
        let winW = capsulePad * 2 + itemWidth * 2 + itemGap
        let modesX = bounds.width - winW - groupGap - modeW
        let slot1X = modesX - groupGap - vizW
        let shownX = showTogglesCapsule ? (modesX - groupGap - toggleW - groupGap - vizW) : slot1X
        let hiddenX = modesX - vizW * 0.5
        let targetFrame = NSRect(x: shownX, y: 0, width: vizW, height: height)
        let targetTx: CGFloat = showVisualizerCapsule ? 0.0 : (hiddenX - shownX)
        let targetAlpha: Float = showVisualizerCapsule ? 1.0 : 0.0
        guard let layer = visualizerCapsule.layer else { return }

        visualizerHideGeneration += 1
        let hideToken = visualizerHideGeneration

        if showVisualizerCapsule {
            visualizerCapsule.isHidden = false
        }

        // AppKit view-backed layers default to anchorPoint = (0, 0), so animate
        // transform.translation.x relative to the real origin `shownX` rather than
        // position.x = midX (which shifted the capsule +toggleW/2 into togglesCapsule).
        let canAnimate = animated && bounds.width >= intrinsicBarSize.width * 0.5
        if canAnimate {
            let currentTx = (layer.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat)
                ?? (layer.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0)
            let prevVisualX = visualizerCapsule.frame.origin.x + currentTx
            let wasVisible = !visualizerCapsule.isHidden && (layer.presentation()?.opacity ?? layer.opacity) > 0.02
            let fromTx = showVisualizerCapsule
                ? (wasVisible ? (prevVisualX - shownX) : (hiddenX - shownX))
                : (prevVisualX - shownX)
            let fromAlpha = layer.presentation()?.opacity ?? layer.opacity

            let slide = CASpringAnimation(keyPath: "transform.translation.x")
            slide.fromValue = fromTx
            slide.toValue = targetTx
            slide.mass = 1.0
            slide.stiffness = MotionTokens.panelSpec.stiffness
            slide.damping = MotionTokens.panelSpec.damping
            slide.duration = slide.settlingDuration

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = fromAlpha
            fade.toValue = targetAlpha
            fade.duration = showVisualizerCapsule ? 0.20 : 0.14
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "vizSlide")
            layer.removeAnimation(forKey: "vizFade")
            visualizerCapsule.frame = targetFrame
            layer.transform = CATransform3DMakeTranslation(targetTx, 0, 0)
            layer.opacity = targetAlpha
            if !showVisualizerCapsule {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                    guard let self, !self.showVisualizerCapsule, self.visualizerHideGeneration == hideToken else { return }
                    self.visualizerCapsule.isHidden = true
                }
            }
            CATransaction.commit()

            layer.add(slide, forKey: "vizSlide")
            layer.add(fade, forKey: "vizFade")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            visualizerCapsule.frame = targetFrame
            layer.transform = CATransform3DMakeTranslation(targetTx, 0, 0)
            layer.opacity = targetAlpha
            visualizerCapsule.isHidden = !showVisualizerCapsule
            CATransaction.commit()
        }
    }

    private func positionVizPill(animated: Bool, slideStyle: Bool) {
        let index: CGFloat = currentVisualizerStyle == .aura ? 1 : 0
        let target = CGRect(
            x: capsulePad + index * (itemWidth + itemGap),
            y: capsulePad,
            width: itemWidth,
            height: itemHeight,
        )
        let targetOpacity: Float = currentVisualizerEnabled ? 1.0 : 0.0
        if animated {
            let fromOpacity = vizPillLayer.presentation()?.opacity ?? vizPillLayer.opacity
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = fromOpacity
            fade.toValue = targetOpacity
            fade.duration = 0.20
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)

            if slideStyle && currentVisualizerEnabled {
                let spring = CASpringAnimation(keyPath: "position.x")
                spring.fromValue = vizPillLayer.presentation()?.position.x ?? vizPillLayer.position.x
                spring.toValue = target.midX
                spring.mass = 1.0
                spring.stiffness = MotionTokens.pillSpec.stiffness
                spring.damping = MotionTokens.pillSpec.damping
                spring.duration = spring.settlingDuration
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                vizPillLayer.frame = target
                vizPillLayer.opacity = targetOpacity
                CATransaction.commit()
                vizPillLayer.add(spring, forKey: "vizPillSlide")
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                vizPillLayer.removeAnimation(forKey: "vizPillSlide")
                vizPillLayer.frame = target
                vizPillLayer.opacity = targetOpacity
                CATransaction.commit()
            }
            vizPillLayer.add(fade, forKey: "vizPillFade")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            vizPillLayer.removeAllAnimations()
            vizPillLayer.frame = target
            vizPillLayer.opacity = targetOpacity
            CATransaction.commit()
        }
    }

    private func positionModePill(animated: Bool) {
        let index: CGFloat = switch currentMode {
        case .artwork: 0
        case .lyrics: 1
        case .equalizer: 2
        case .sleepTimer: 3
        }
        let target = CGRect(
            x: capsulePad + index * (itemWidth + itemGap),
            y: capsulePad,
            width: itemWidth,
            height: itemHeight,
        )
        if animated {
            let spring = CASpringAnimation(keyPath: "position.x")
            let fromPos = modePillLayer.presentation()?.position.x ?? modePillLayer.position.x
            spring.fromValue = fromPos
            spring.toValue = target.midX
            spring.mass = 1.0
            spring.stiffness = MotionTokens.pillSpec.stiffness
            spring.damping = MotionTokens.pillSpec.damping
            spring.duration = spring.settlingDuration
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            modePillLayer.frame = target
            CATransaction.commit()
            modePillLayer.add(spring, forKey: "pillSlide")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            modePillLayer.removeAnimation(forKey: "pillSlide")
            modePillLayer.frame = target
            CATransaction.commit()
        }
    }
}

private final class GlassCapsuleContainer: NSView {
    private let bgView: NSView
    let contentView = NSView()

    override init(frame frameRect: NSRect) {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            // Clear Liquid Glass refracts the active track gradient cleanly without turning muddy black.
            glass.tintColor = nil
            glass.appearance = NSAppearance(named: .darkAqua)
            glass.wantsLayer = true
            bgView = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.masksToBounds = true
            bgView = vev
        }
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        addSubview(bgView)

        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(contentView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let r = bounds.height * 0.5
        bgView.frame = bounds
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = bgView as? NSGlassEffectView {
            g.cornerRadius = r
        } else {
            bgView.layer?.cornerRadius = r
            bgView.layer?.cornerCurve = .continuous
        }
        contentView.frame = bounds
    }
}

private final class CapsuleSymbolButton: NSView {
    private let fillLayer = CALayer()
    private let hoverLayer = CALayer()
    private let iconLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    private var isEnabled = true
    private var lastSymbol: NSImage?
    private var lastTint: NSColor = .white
    private var lastRenderedScale: CGFloat = 0
    var onClick: (() -> Void)?
    var onRightClick: ((NSView) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        fillLayer.cornerCurve = .continuous
        layer?.addSublayer(fillLayer)

        hoverLayer.backgroundColor = NSColor.white.withAlphaComponent(0.13).cgColor
        hoverLayer.cornerCurve = .continuous
        hoverLayer.opacity = 0
        layer?.addSublayer(hoverLayer)

        iconLayer.contentsGravity = .center
        iconLayer.contentsScale = 2.0
        iconLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer?.addSublayer(iconLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        symbol: NSImage?,
        tint: NSColor,
        fillColor: NSColor,
        borderColor: NSColor,
        isEnabled: Bool,
        animated: Bool,
    ) {
        self.isEnabled = isEnabled
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.18)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        fillLayer.backgroundColor = fillColor.cgColor
        fillLayer.borderColor = borderColor.cgColor
        fillLayer.borderWidth = borderColor.alphaComponent > 0 ? 0.75 : 0
        lastSymbol = symbol
        lastTint = tint
        updateIconContents(scale: window?.backingScaleFactor ?? 2.0)
        if !isEnabled {
            isHovered = false
            isPressed = false
            hoverLayer.opacity = 0
            applyIconScale()
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 2.0
        if abs(scale - lastRenderedScale) > 0.01 {
            updateIconContents(scale: scale)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateIconContents(scale: window?.backingScaleFactor ?? 2.0)
    }

    private func updateIconContents(scale: CGFloat) {
        let prev = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(prev) }
        lastRenderedScale = scale
        iconLayer.contentsScale = scale
        if let symbol = lastSymbol {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [lastTint]))
            if let tinted = symbol.withSymbolConfiguration(cfg) {
                var r = NSRect(origin: .zero, size: tinted.size)
                iconLayer.contents = tinted.cgImage(forProposedRect: &r, context: nil, hints: [
                    .ctm: NSAffineTransform(transform: AffineTransform(scale: scale)),
                ]) ?? tinted
            }
        } else {
            iconLayer.contents = nil
        }
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let r = bounds.height * 0.5
        fillLayer.frame = bounds
        fillLayer.cornerRadius = r
        hoverLayer.frame = bounds
        hoverLayer.cornerRadius = r
        iconLayer.bounds = bounds
        iconLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if abs(scale - lastRenderedScale) > 0.01 {
            updateIconContents(scale: scale)
        } else {
            iconLayer.contentsScale = scale
        }
        CATransaction.commit()
    }

    func clearHover(animated: Bool) {
        guard isHovered || isPressed || hoverLayer.opacity > 0.001 else { return }
        isHovered = false
        isPressed = false
        setHoverOpacity(0, animated: animated, duration: 0.14)
        applyIconScale()
    }

    private func setHoverOpacity(_ target: Float, animated: Bool, duration: CFTimeInterval) {
        let from = hoverLayer.presentation()?.opacity ?? hoverLayer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverLayer.removeAnimation(forKey: "hoverOpacity")
        hoverLayer.opacity = target
        CATransaction.commit()
        if animated && abs(from - target) > 0.001 {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = from
            anim.toValue = target
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            hoverLayer.add(anim, forKey: "hoverOpacity")
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        onHoverChanged?(true)
        setHoverOpacity(1, animated: true, duration: 0.14)
        applyIconScale()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside != isHovered {
            isHovered = inside
            onHoverChanged?(inside)
            setHoverOpacity(inside ? 1 : 0, animated: true, duration: inside ? 0.14 : 0.16)
            applyIconScale()
        }
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        isPressed = false
        onHoverChanged?(false)
        setHoverOpacity(0, animated: true, duration: 0.16)
        applyIconScale()
    }

    override func mouseDown(with _: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        applyIconScale()
    }

    override func rightMouseDown(with event: NSEvent) {
        if isEnabled, let onRightClick {
            onRightClick(self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = false
        applyIconScale()
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) {
            onClick?()
        }
    }

    private func applyIconScale() {
        let targetScale: CGFloat = isPressed ? 0.90 : (isHovered ? 1.12 : 1.0)
        let target = CATransform3DMakeScale(targetScale, targetScale, 1)
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = iconLayer.presentation()?.transform ?? iconLayer.transform
        spring.toValue = target
        spring.mass = 1.0
        spring.stiffness = MotionTokens.hoverSpec.stiffness
        spring.damping = MotionTokens.hoverSpec.damping
        spring.duration = spring.settlingDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.transform = target
        CATransaction.commit()
        iconLayer.add(spring, forKey: "iconHoverScale")
    }
}
