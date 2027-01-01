//
//  AppKitNowPlayingBarView.swift
//  Glidify
//
//  Pure-AppKit floating Now Playing bar capsule using native NSGlassEffectView (macOS 26+),
//  cached shadow path, direct frame layout on live resize, and a lightweight progress timer
//  so window resize and playback ticks never re-run SwiftUI layout or Liquid Glass graphs.
//

import AppKit
import ObjectiveC.runtime
import QuartzCore
import SwiftUI

@MainActor
final class AppKitNowPlayingBarView: NSView {
    private enum Fit: Equatable {
        case everything
        case noVolume
        case noTime
        case compact
        case ultraCompact

        init(unscaledWidth: CGFloat) {
            if unscaledWidth >= 820 {
                self = .everything
            } else if unscaledWidth >= 720 {
                self = .noVolume
            } else if unscaledWidth >= 560 {
                self = .noTime
            } else if unscaledWidth >= 460 {
                self = .compact
            } else {
                self = .ultraCompact
            }
        }
    }

    private let session: LoggedInSession
    private let player: PlayerModel
    private let playbackViewModel: PlaybackViewModel
    private let navigationCoordinator: NavigationCoordinator
    private let windowState: WindowState
    private let isMiniPlayerMode: Bool

    private let pillShadowView = FlippedView()
    private var glassBackground: NSView!
    private let contentView = FlippedView()
    private let artworkHorizonLayer = CAGradientLayer()
    private let artworkAuraLayer = CAGradientLayer()
    private let secondaryAuraLayer = CAGradientLayer()
    private let artworkGlassSheenLayer = CAGradientLayer()
    private let prismContainerLayer = CALayer()
    private let prismPoolA = CAGradientLayer()
    private let prismPoolB = CAGradientLayer()
    private let prismPoolC = CAGradientLayer()
    private let prismRibbonLayer = CAGradientLayer()
    private let prismRibbonMask = CAShapeLayer()
    private var isPrismAnimating = false
    private let artworkRimLayer = CAShapeLayer()
    private let artworkRimMask = CAGradientLayer()
    private var currentTintPalette: [NSColor] = [.clear, .clear, .clear]
    private var hasObservedTintState = false
    private var lastTintStyle: NowPlayingBarTintStyle?
    private var lastTintIsDark: Bool?
    private var glassTintAnimActive = false
    private var glassTintStartTime: CFTimeInterval = 0
    private var glassTintDuration: CFTimeInterval = 0.55
    private var glassTintFrom: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) = (0, 0, 0, 0)
    private var glassTintTo: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) = (0, 0, 0, 0)
    private var glassTintCurrent: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) = (0, 0, 0, 0)
    private var glassTintClearToNil = true
    private static var artworkTintPaletteCache: [String: [NSColor]] = [:]
    private static var artworkTintPaletteOrder: [String] = []

    // Left transport group
    private let transportGroup = FlippedView()
    private let shuffleBtn = DockIconButton(size: 34, useSymbolMorph: true)
    private let prevBtn = DockIconButton(size: 34)
    private let playPauseBtn = DockIconButton(size: 42, useSymbolMorph: true)
    private let nextBtn = DockIconButton(size: 34)
    private let repeatBtn = DockIconButton(size: 34, useSymbolMorph: true)

    // Center group
    private let centerGroup = FlippedView()
    private let artButton = DockArtworkButton()
    private let titleLabel = NSTextField(labelWithString: "")
    private let artistLabel = HoverLinkLabel()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
    private let seekSlider = NativeLiquidGlassSliderHost(controlSize: .mini)

    // Right trailing group
    private let trailingGroup = FlippedView()
    private let favoriteBtn = DockIconButton(size: 34)
    private let moreBtn = DockIconButton(size: 34)
    private let speakersBtn = DockIconButton(size: 34)
    private let jamBadgeView = JamCountBadgeView()
    private let sleepTimerBtn = DockIconButton(size: 34)
    private let volumeGroup = FlippedView()
    private let volumeIcon = VolumeSpeakerNSView(pointSize: 13, weight: .regular)
    private let volumeSlider = NativeLiquidGlassSliderHost(controlSize: .small)
    private let fullscreenBtn = DockIconButton(size: 34)
    private let inspectorBtn = DockIconButton(size: 34)

    // Cached SF symbols
    private static let symShuffle = NSImage(systemSymbolName: "shuffle", accessibilityDescription: nil)
    private static let symPrev = NSImage(systemSymbolName: "backward.fill", accessibilityDescription: nil)
    private static let symPlay = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
    private static let symPause = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)
    private static let symNext = NSImage(systemSymbolName: "forward.fill", accessibilityDescription: nil)
    private static let symRepeat = NSImage(systemSymbolName: "repeat", accessibilityDescription: nil)
    private static let symRepeatOne = NSImage(systemSymbolName: "repeat.1", accessibilityDescription: nil)
    private static let symHeart = NSImage(systemSymbolName: "heart", accessibilityDescription: nil)
    private static let symHeartFill = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: nil)
    private static let symEllipsis = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
    private static let symCheckmark = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
    private static let symSpeakers = NSImage(systemSymbolName: "hifispeaker.2", accessibilityDescription: nil)
    private static let symLocalDrive = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: nil)
    private static let symMoon = NSImage(systemSymbolName: "moon", accessibilityDescription: nil)
    private static let symMoonFill = NSImage(systemSymbolName: "moon.zzz.fill", accessibilityDescription: nil)
    private static let symExpand = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)
    private static let symSidebarRight = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: nil)

    private var uiScale: CGFloat = 1.0
    private var fit: Fit = .everything
    private var isObserving = false
    private var observationGeneration: UInt64 = 0
    private var progressTimer: Timer?
    private var isHoveringSeek = false
    private final class RewindProxy: NSObject {
        weak var owner: AppKitNowPlayingBarView?
        @objc func tick(_: CADisplayLink) {
            owner?.stepSeekRewind()
        }
    }

    private var isSeeking = false
    private var seekEditStartedAt: CFTimeInterval = 0
    private var seekEditStartMs: Double = 0
    private var dragPositionMs: Double = 0
    private var activeRewindEvent: SeekRewindEvent?
    private var lastHandledRewindEventId: UInt64 = 0
    private var activeVolumeGlideEvent: SeekRewindEvent?
    private var lastHandledVolumeGlideEventId: UInt64 = 0
    private var rewindDisplayLink: CADisplayLink?
    private let rewindProxy = RewindProxy()
    private var isDraggingVolume = false
    private var dragVolume: Double = 0
    private var lastNonZeroVolume: Double = 50
    private var optimisticIsPlaying: Bool?
    private var optimisticGeneration: UInt64 = 0
    private var lastShuffleEnabled: Bool?
    private var shuffleBounceToken = 0
    private var lastRepeatMode: RepeatMode?
    private var repeatBounceToken = 0
    private var lastFavoriteTrackId: String?
    private var lastFavoriteState = false
    private var favoriteBounceToken = 0
    private var showPlaylistAddedSuccess = false
    private var currentArtworkKey: String?
    private var currentArtworkURLString: String?
    private var artworkTask: Task<Void, Never>?
    private var lastLoadedTrackId: String?
    private var lastDisplayedTrackKey: String?
    private var lastDisplayedDurationMs: Int?
    private var lastDisplayedSecond: Int = -1
    private var lastDisplayedDurationSecond: Int = -1
    private var metadataTask: Task<Void, Never>?
    private var favoriteTask: Task<Void, Never>?
    private var lastShadowSize: CGSize = .zero
    private var lastCornerRadius: CGFloat = 0
    private var barHoverTrackingArea: NSTrackingArea?
    private weak var hoveredDockButton: DockIconButton?
    private var windowResignObserver: NSObjectProtocol?
    private var errorPopover: NSPopover?
    private var isMoreMenuOpen = false
    private var sleepTimerPanel: NSPanel?
    private var sleepTimerOutsideMonitor: Any?
    private var sleepTimerLocalMonitor: Any?
    private var devicesPanel: NSPanel?
    private var devicesOutsideMonitor: Any?
    private var devicesLocalMonitor: Any?
    private var currentErrorText: String?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { isMiniPlayerMode }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isMiniPlayerMode else {
            return super.hitTest(point)
        }
        // Let clicks on the transparent side/bottom margins and rounded corners pass through
        // to the page underneath (e.g. Playing On's Jam buttons near the bottom edge).
        let local = superview.map { convert(point, from: $0) } ?? point
        let pf = pillShadowView.frame
        let r = pf.height * 0.5
        guard pf.contains(local),
              NSBezierPath(roundedRect: pf, xRadius: r, yRadius: r).contains(local)
        else {
            return nil
        }
        return super.hitTest(point)
    }

    init(
        session: LoggedInSession,
        player: PlayerModel,
        playbackViewModel: PlaybackViewModel,
        navigationCoordinator: NavigationCoordinator,
        windowState: WindowState,
        isMiniPlayerMode: Bool = false,
    ) {
        self.session = session
        self.player = player
        self.playbackViewModel = playbackViewModel
        self.navigationCoordinator = navigationCoordinator
        self.windowState = windowState
        self.isMiniPlayerMode = isMiniPlayerMode
        super.init(frame: .zero)
        rewindProxy.owner = self

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        pillShadowView.wantsLayer = true
        pillShadowView.layer?.backgroundColor = NSColor.clear.cgColor
        pillShadowView.layer?.masksToBounds = false
        pillShadowView.layer?.shadowColor = NSColor.black.cgColor
        pillShadowView.layer?.shadowOpacity = isMiniPlayerMode ? 0.22 : 0.15
        pillShadowView.layer?.shadowRadius = 8
        pillShadowView.layer?.shadowOffset = CGSize(width: 0, height: -4)
        addSubview(pillShadowView)

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = nil
            glass.wantsLayer = true
            glassBackground = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = isMiniPlayerMode ? .behindWindow : .withinWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.masksToBounds = true
            glassBackground = vev
        }
        pillShadowView.addSubview(glassBackground)

        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView.layer?.masksToBounds = true

        let clear = NSColor.clear.cgColor
        artworkHorizonLayer.type = .axial
        artworkHorizonLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        artworkHorizonLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        artworkHorizonLayer.locations = [0.0, 0.36, 1.0]
        artworkHorizonLayer.colors = [clear, clear, clear]
        contentView.layer?.addSublayer(artworkHorizonLayer)

        artworkAuraLayer.type = .radial
        artworkAuraLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        artworkAuraLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        artworkAuraLayer.locations = [0.0, 0.48, 1.0]
        artworkAuraLayer.colors = [clear, clear, clear]
        contentView.layer?.addSublayer(artworkAuraLayer)

        secondaryAuraLayer.type = .radial
        secondaryAuraLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        secondaryAuraLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        secondaryAuraLayer.locations = [0.0, 0.55, 1.0]
        secondaryAuraLayer.colors = [clear, clear, clear]
        contentView.layer?.addSublayer(secondaryAuraLayer)

        artworkGlassSheenLayer.type = .axial
        artworkGlassSheenLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        artworkGlassSheenLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        artworkGlassSheenLayer.locations = [0.0, 0.52, 1.0]
        artworkGlassSheenLayer.colors = [clear, clear, clear]
        contentView.layer?.addSublayer(artworkGlassSheenLayer)

        prismContainerLayer.masksToBounds = true
        for pool in [prismPoolA, prismPoolB, prismPoolC] {
            pool.type = .radial
            pool.startPoint = CGPoint(x: 0.5, y: 0.5)
            pool.endPoint = CGPoint(x: 1.0, y: 1.0)
            pool.locations = [0.0, 0.52, 1.0]
            pool.colors = [clear, clear, clear]
            prismContainerLayer.addSublayer(pool)
        }
        contentView.layer?.addSublayer(prismContainerLayer)

        prismRibbonLayer.type = .axial
        prismRibbonLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        prismRibbonLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        prismRibbonLayer.locations = [0.0, 0.24, 0.52, 0.78, 1.0]
        prismRibbonLayer.colors = [clear, clear, clear, clear, clear]
        prismRibbonMask.fillColor = nil
        prismRibbonMask.strokeColor = NSColor.white.cgColor
        prismRibbonMask.lineWidth = 1.6
        prismRibbonLayer.mask = prismRibbonMask
        contentView.layer?.addSublayer(prismRibbonLayer)

        artworkRimLayer.fillColor = nil
        artworkRimLayer.lineWidth = 1.25
        artworkRimLayer.strokeColor = clear
        artworkRimMask.type = .axial
        artworkRimMask.startPoint = CGPoint(x: 0.0, y: 0.5)
        artworkRimMask.endPoint = CGPoint(x: 1.0, y: 0.5)
        artworkRimMask.locations = [0.0, 0.34, 0.72, 1.0]
        artworkRimMask.colors = [clear, clear, clear, clear]
        artworkRimLayer.mask = artworkRimMask
        contentView.layer?.addSublayer(artworkRimLayer)

        pillShadowView.addSubview(contentView)

        setupControls()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupControls() {
        let allButtons: [DockIconButton] = [
            shuffleBtn, prevBtn, playPauseBtn, nextBtn, repeatBtn,
            favoriteBtn, moreBtn, speakersBtn, sleepTimerBtn, fullscreenBtn, inspectorBtn,
        ]
        for btn in allButtons {
            btn.onHoverStateChanged = { [weak self, weak btn] hovering in
                guard let self, let btn else { return }
                if hovering {
                    if let prev = self.hoveredDockButton, prev !== btn {
                        prev.clearHover()
                    }
                    self.hoveredDockButton = btn
                } else if self.hoveredDockButton === btn {
                    self.hoveredDockButton = nil
                }
                if btn === self.speakersBtn {
                    self.jamBadgeView.setInteraction(hovered: hovering, pressed: false)
                }
            }
        }
        speakersBtn.onPressStateChanged = { [weak self] pressed in
            guard let self else { return }
            self.jamBadgeView.setInteraction(hovered: pressed ? true : (self.hoveredDockButton === self.speakersBtn), pressed: pressed)
        }

        // Left transport group
        contentView.addSubview(transportGroup)
        shuffleBtn.setAccessibilityIdentifier("now_playing.shuffle")
        shuffleBtn.onClick = { [weak self] in self?.playbackViewModel.toggleShuffle() }
        prevBtn.setAccessibilityIdentifier("menu.previous_track")
        prevBtn.toolTip = String(localized: "menu.previous_track")
        prevBtn.onClick = { [weak self] in self?.playbackViewModel.previous() }
        playPauseBtn.onClick = { [weak self] in self?.togglePlayPause() }
        nextBtn.setAccessibilityIdentifier("menu.next_track")
        nextBtn.toolTip = String(localized: "menu.next_track")
        nextBtn.onClick = { [weak self] in self?.playbackViewModel.next() }
        repeatBtn.setAccessibilityIdentifier("now_playing.repeat")
        repeatBtn.onClick = { [weak self] in self?.playbackViewModel.cycleRepeat() }

        for btn in [shuffleBtn, prevBtn, playPauseBtn, nextBtn, repeatBtn] {
            transportGroup.addSubview(btn)
        }

        // Center group
        contentView.addSubview(centerGroup)
        artButton.toolTip = String(localized: "full_screen_player.menu")
        artButton.setAccessibilityLabel(String(localized: "full_screen_player.menu"))
        artButton.onClick = { [weak self] in self?.windowState.enterFullScreenPlayer() }
        centerGroup.addSubview(artButton)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.textColor = .labelColor
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.cell?.truncatesLastVisibleLine = true
        centerGroup.addSubview(titleLabel)

        artistLabel.onClick = { [weak self] in
            guard let self, let artistId = self.playbackViewModel.currentTrack?.artistId else { return }
            self.exitMiniPlayerIfNeeded()
            self.navigationCoordinator.navigateToArtistSection(artistId: artistId)
        }
        centerGroup.addSubview(artistLabel)

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.maximumNumberOfLines = 2
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.isHidden = true
        centerGroup.addSubview(errorLabel)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.alignment = .right
        timeLabel.lineBreakMode = .byClipping
        centerGroup.addSubview(timeLabel)

        seekSlider.setAccessibilityLabel(String(localized: "now_playing.position"))
        seekSlider.glidesOnTrackClick = true
        seekSlider.onTrackClick = { [weak self] target in
            guard let self else { return }
            let durationMs = Double(self.playbackViewModel.displayedDurationMs ?? 0)
            guard durationMs > 0 else { return }
            let liveMs = Double(self.playbackViewModel.interpolatedPositionMs)
            let liveFrac = min(1, max(0, liveMs / durationMs))
            let startMs = self.activeRewindEvent?.fraction(at: CACurrentMediaTime(), liveFraction: liveFrac)
                .map { $0 * durationMs } ?? liveMs
            let clamped = max(0, min(durationMs, target))
            guard abs(clamped - startMs) > 80 else { return }
            self.dragPositionMs = clamped
            self.isSeeking = false
            self.playbackViewModel.seek(
                to: UInt32(clamped),
                animate: true,
                animateFromMs: startMs,
                immediate: true,
            )
            if let evt = self.playbackViewModel.seekRewindEvent, evt.id != self.lastHandledRewindEventId {
                self.lastHandledRewindEventId = evt.id
                self.activeRewindEvent = evt
                self.startSeekRewindIfNeeded()
            }
            self.updateTimeLabelIfNeeded(shownMs: clamped, durationMs: durationMs)
        }
        seekSlider.onHoverChanged = { [weak self] hovering in
            guard let self else { return }
            self.isHoveringSeek = hovering
            self.restartProgressTimerIfNeeded()
        }
        seekSlider.onEditingChanged = { [weak self] editing in
            guard let self else { return }
            if editing {
                self.stopSeekRewind()
                if let evt = self.playbackViewModel.seekRewindEvent {
                    self.lastHandledRewindEventId = evt.id
                }
                let startMs = Double(self.playbackViewModel.interpolatedPositionMs)
                self.seekEditStartedAt = CACurrentMediaTime()
                self.seekEditStartMs = startMs
                self.dragPositionMs = startMs
                self.isSeeking = true
            } else {
                let target = UInt32(max(0, self.dragPositionMs))
                self.isSeeking = false
                self.playbackViewModel.seek(to: target, animate: false, immediate: true)
            }
            self.restartProgressTimerIfNeeded()
            self.updateProgressUI()
        }
        seekSlider.onValueChanged = { [weak self] newValue in
            guard let self else { return }
            self.dragPositionMs = newValue
            if !self.isSeeking {
                self.playbackViewModel.seek(to: UInt32(max(0, newValue)), animate: true, immediate: true)
            }
            self.updateProgressUI()
        }
        centerGroup.addSubview(seekSlider)

        // Trailing group
        contentView.addSubview(trailingGroup)
        favoriteBtn.onClick = { [weak self] in
            guard let self else { return }
            Task { await self.playbackViewModel.toggleCurrentTrackFavorite() }
        }
        moreBtn.toolTip = String(localized: "action.more")
        moreBtn.setAccessibilityLabel(String(localized: "action.more"))
        moreBtn.onClick = { [weak self] in self?.presentTrackMenu() }
        speakersBtn.setAccessibilityIdentifier("now_playing.playing_on")
        speakersBtn.toolTip = String(localized: "playing_on.title")
        speakersBtn.onClick = { [weak self] in self?.presentDevicesMenu() }
        jamBadgeView.frame = NSRect(x: 19, y: 1, width: 15, height: 15)
        jamBadgeView.isHidden = true
        speakersBtn.addSubview(jamBadgeView)
        sleepTimerBtn.setAccessibilityIdentifier("sleep_timer.title")
        sleepTimerBtn.toolTip = String(localized: "sleep_timer.title")
        sleepTimerBtn.onClick = { [weak self] in self?.presentSleepTimerMenu() }

        volumeIcon.contentTintColor = .secondaryLabelColor
        volumeIcon.toolTip = String(localized: "volume.title")
        let muteClick = NSClickGestureRecognizer(target: self, action: #selector(handleVolumeIconClick))
        volumeIcon.addGestureRecognizer(muteClick)
        volumeGroup.addSubview(volumeIcon)

        volumeSlider.setAccessibilityLabel(String(localized: "volume.title"))
        volumeSlider.glidesOnTrackClick = true
        volumeSlider.onTrackClick = { [weak self] target in
            guard let self, !self.playbackViewModel.sliderRefused else { return }
            let startVol = self.activeVolumeGlideEvent?.fraction(at: CACurrentMediaTime()).map { $0 * 100 }
                ?? (self.playbackViewModel.sliderVolume * 100)
            let clamped = max(0, min(100, target))
            guard abs(clamped - startVol) > 0.2 else { return }
            if clamped > 2 { self.lastNonZeroVolume = clamped }
            self.dragVolume = clamped
            self.isDraggingVolume = false
            self.playbackViewModel.setVolumeFromSlider(
                clamped / 100,
                glideThumb: true,
                glideFrom: startVol / 100,
            )
            if let evt = self.playbackViewModel.volumeGlideEvent, evt.id != self.lastHandledVolumeGlideEventId {
                self.lastHandledVolumeGlideEventId = evt.id
                self.activeVolumeGlideEvent = evt
                self.startSeekRewindIfNeeded()
            }
        }
        volumeSlider.onEditingChanged = { [weak self] editing in
            guard let self else { return }
            self.playbackViewModel.setVolumeDragging(editing)
            if editing {
                self.stopVolumeGlide()
                if let evt = self.playbackViewModel.volumeGlideEvent {
                    self.lastHandledVolumeGlideEventId = evt.id
                }
                let startVol = self.playbackViewModel.sliderVolume * 100
                self.dragVolume = startVol
                self.isDraggingVolume = true
            } else {
                self.isDraggingVolume = false
                self.playbackViewModel.setVolumeFromSlider(self.dragVolume / 100, glideThumb: false)
            }
        }
        volumeSlider.onValueChanged = { [weak self] newValue in
            guard let self else { return }
            self.dragVolume = newValue
            if newValue > 2 { self.lastNonZeroVolume = newValue }
            self.playbackViewModel.setVolumeFromSlider(newValue / 100, glideThumb: false)
            self.volumeIcon.setVolume(newValue)
        }
        volumeGroup.addSubview(volumeSlider)

        if isMiniPlayerMode {
            fullscreenBtn.setAccessibilityIdentifier("mini_player.restore")
            fullscreenBtn.setAccessibilityLabel(String(localized: "mini_player.restore"))
            fullscreenBtn.toolTip = String(localized: "mini_player.restore")
            fullscreenBtn.onClick = { [weak self] in self?.windowState.toggleMiniPlayerMode() }
            inspectorBtn.isHidden = true
        } else {
            fullscreenBtn.setAccessibilityIdentifier("full_screen_player.menu")
            fullscreenBtn.setAccessibilityLabel(String(localized: "full_screen_player.menu"))
            fullscreenBtn.toolTip = String(localized: "full_screen_player.menu")
            fullscreenBtn.onClick = { [weak self] in self?.windowState.enterFullScreenPlayer() }
            inspectorBtn.setAccessibilityIdentifier("inspector.title")
            inspectorBtn.toolTip = String(localized: "inspector.title")
            inspectorBtn.onClick = { [weak self] in self?.windowState.toggleInspector() }
        }

        for v: NSView in [favoriteBtn, moreBtn, speakersBtn, sleepTimerBtn, volumeGroup, fullscreenBtn, inspectorBtn] {
            trailingGroup.addSubview(v)
        }
    }

    // MARK: - Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startObservingIfNeeded()
            refreshAll()
            restartProgressTimerIfNeeded()
            if windowResignObserver == nil {
                windowResignObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification,
                    object: window,
                    queue: .main,
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.clearAllButtonHovers()
                        self?.dismissSleepTimerPanel(animated: true)
                    }
                }
            }
        } else {
            stopObserving()
            activeRewindEvent = nil
            activeVolumeGlideEvent = nil
            stopSliderDisplayLink()
            if let windowResignObserver {
                NotificationCenter.default.removeObserver(windowResignObserver)
                self.windowResignObserver = nil
            }
            clearAllButtonHovers()
        }
    }

    private func exitMiniPlayerIfNeeded() {
        if isMiniPlayerMode {
            windowState.toggleMiniPlayerMode()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAll()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let barHoverTrackingArea {
            removeTrackingArea(barHoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        barHoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let winPt = event.locationInWindow
        if let hovered = hoveredDockButton {
            let local = hovered.convert(winPt, from: nil)
            if !hovered.bounds.contains(local) {
                hovered.clearHover()
                hoveredDockButton = nil
            }
        }
        let artLocal = artButton.convert(winPt, from: nil)
        if !artButton.bounds.contains(artLocal) {
            artButton.clearHover()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        let local = centerGroup.convert(event.locationInWindow, from: nil)
        if !errorLabel.isHidden, errorLabel.frame.contains(local), let msg = currentErrorText {
            showErrorPopover(msg)
        }
    }

    override func mouseExited(with _: NSEvent) {
        dismissErrorPopover()
        clearAllButtonHovers()
    }

    private func clearAllButtonHovers() {
        hoveredDockButton?.clearHover()
        hoveredDockButton = nil
        for btn in [shuffleBtn, prevBtn, playPauseBtn, nextBtn, repeatBtn, favoriteBtn, moreBtn, speakersBtn, sleepTimerBtn, fullscreenBtn, inspectorBtn] {
            btn.clearHover()
        }
        artButton.clearHover()
    }

    private func restoreHoverUnderCursor() {
        guard let window else { return }
        let winPt = window.mouseLocationOutsideOfEventStream
        let allButtons = [shuffleBtn, prevBtn, playPauseBtn, nextBtn, repeatBtn, favoriteBtn, moreBtn, speakersBtn, sleepTimerBtn, fullscreenBtn, inspectorBtn]
        var hit: DockIconButton?
        for btn in allButtons where !btn.isHidden {
            let local = btn.convert(winPt, from: nil)
            if btn.bounds.contains(local) {
                hit = btn
                break
            }
        }
        if let hit {
            if let prev = hoveredDockButton, prev !== hit {
                prev.clearHover()
            }
            hoveredDockButton = hit
            hit.forceHovered(true)
        } else {
            hoveredDockButton?.clearHover()
            hoveredDockButton = nil
        }
    }

    // MARK: - Layout (Fast Direct Frame Updates)

    override func layout() {
        super.layout()
        let W = bounds.width
        let H = bounds.height
        guard W > 40, H > 20 else { return }

        let s = uiScale
        let padX: CGFloat = isMiniPlayerMode ? 14 : 20 * s
        let padBottom: CGFloat = isMiniPlayerMode ? 14 : 14 * s
        let pillH: CGFloat = isMiniPlayerMode
            ? min((72 * s).rounded(), max(56, H - padBottom * 2))
            : (72 * s).rounded()
        let pillW = max(120, W - padX * 2)
        let pillY: CGFloat = isMiniPlayerMode
            ? ((H - pillH) * 0.5).rounded()
            : max(0, H - padBottom - pillH)
        let pillFrame = NSRect(x: padX, y: pillY, width: pillW, height: pillH)
        let cornerR = pillH * 0.5

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if pillShadowView.frame != pillFrame {
            pillShadowView.frame = pillFrame
        }
        let localBounds = NSRect(origin: .zero, size: pillFrame.size)
        if glassBackground.frame != localBounds {
            glassBackground.frame = localBounds
        }
        if contentView.frame != localBounds {
            contentView.frame = localBounds
        }
        if artworkHorizonLayer.frame != localBounds {
            artworkHorizonLayer.frame = localBounds
        }
        if artworkGlassSheenLayer.frame != localBounds {
            artworkGlassSheenLayer.frame = localBounds
        }
        if prismContainerLayer.frame != localBounds {
            prismContainerLayer.frame = localBounds
        }
        if prismRibbonLayer.frame != localBounds {
            prismRibbonLayer.frame = localBounds
        }
        prismRibbonMask.frame = localBounds
        let prismPath = CGPath(roundedRect: localBounds.insetBy(dx: 0.8, dy: 0.8), cornerWidth: max(0, cornerR - 0.8), cornerHeight: max(0, cornerR - 0.8), transform: nil)
        prismRibbonMask.path = prismPath
        // Trim prism ribbon strictly along the top chamfered rim so it glints like colored light on glass.
        prismRibbonMask.strokeStart = 0.0
        prismRibbonMask.strokeEnd = 1.0
        let pAW = max(290, pillW * 0.42)
        let pAH = pillH * 2.5
        prismPoolA.bounds = CGRect(x: 0, y: 0, width: pAW, height: pAH)
        prismPoolA.position = CGPoint(x: pillW * 0.26, y: pillH * 0.44)

        let pBW = max(310, pillW * 0.46)
        let pBH = pillH * 2.4
        prismPoolB.bounds = CGRect(x: 0, y: 0, width: pBW, height: pBH)
        prismPoolB.position = CGPoint(x: pillW * 0.56, y: pillH * 0.62)

        let pCW = max(260, pillW * 0.38)
        let pCH = pillH * 2.3
        prismPoolC.bounds = CGRect(x: 0, y: 0, width: pCW, height: pCH)
        prismPoolC.position = CGPoint(x: pillW * 0.84, y: pillH * 0.38)
        updatePrismMotion(isPlaying: playbackViewModel.isPlaying, pillW: pillW, pillH: pillH)
        if abs(lastCornerRadius - cornerR) > 0.25 {
            lastCornerRadius = cornerR
            if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassBackground as? NSGlassEffectView {
                g.cornerRadius = cornerR
            } else {
                glassBackground.layer?.cornerRadius = cornerR
            }
            contentView.layer?.cornerRadius = cornerR
        }
        if lastShadowSize != localBounds.size {
            lastShadowSize = localBounds.size
            let path = CGPath(roundedRect: localBounds, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
            pillShadowView.layer?.shadowPath = path
        }

        let newFit = Fit(unscaledWidth: pillW / max(0.85, s))
        if newFit != fit {
            fit = newFit
            let wasTimeHidden = timeLabel.isHidden
            timeLabel.isHidden = (fit != .everything && fit != .noVolume)
            if wasTimeHidden && !timeLabel.isHidden {
                updateProgressUI()
            }
            volumeGroup.isHidden = (fit != .everything)
            let hideOuterTransport = (fit == .compact || fit == .ultraCompact)
            shuffleBtn.isHidden = hideOuterTransport
            repeatBtn.isHidden = hideOuterTransport
            let ultra = (fit == .ultraCompact)
            speakersBtn.isHidden = ultra
            sleepTimerBtn.isHidden = ultra
            fullscreenBtn.isHidden = ultra
        }

        let compactLayout = (fit == .compact || fit == .ultraCompact)
        let leadPad: CGFloat = compactLayout ? 10 : 16
        let trailPad: CGFloat = compactLayout ? 12 : 18
        let midY = pillH * 0.5

        // Left transport group
        let tGap = (compactLayout ? 2 : 4) * s
        let smallSz = ((compactLayout ? 30 : 34) * s).rounded()
        let playSz = ((compactLayout ? 36 : 42) * s).rounded()
        let tH = max(smallSz, playSz)
        var tx: CGFloat = 0
        for (btn, sz) in [(shuffleBtn, smallSz), (prevBtn, smallSz), (playPauseBtn, playSz), (nextBtn, smallSz), (repeatBtn, smallSz)] where !btn.isHidden {
            let f = NSRect(x: tx, y: (tH - sz) * 0.5, width: sz, height: sz)
            if btn.frame != f { btn.frame = f }
            tx += sz + tGap
        }
        let tW = max(0, tx - tGap)
        let tgFrame = NSRect(x: leadPad, y: midY - tH * 0.5, width: tW, height: tH)
        if transportGroup.frame != tgFrame { transportGroup.frame = tgFrame }

        // Right trailing group
        let rGap: CGFloat = compactLayout ? 2 : 4
        let iconSz: CGFloat = fit == .ultraCompact ? 28 : 34
        let volW: CGFloat = 18 + 6 + 84 + 8
        var rx: CGFloat = 0
        for btn in [favoriteBtn, moreBtn, speakersBtn, sleepTimerBtn] where !btn.isHidden {
            let f = NSRect(x: rx, y: 0, width: iconSz, height: iconSz)
            if btn.frame != f { btn.frame = f }
            rx += iconSz + rGap
        }
        if !volumeGroup.isHidden {
            let vf = NSRect(x: rx, y: 0, width: volW, height: iconSz)
            if volumeGroup.frame != vf { volumeGroup.frame = vf }
            let iconF = NSRect(x: 2, y: (iconSz - 24) * 0.5, width: 22, height: 24)
            if volumeIcon.frame != iconF { volumeIcon.frame = iconF }
            let slF = NSRect(x: 28, y: (iconSz - 18) * 0.5, width: 84, height: 18)
            if volumeSlider.frame != slF { volumeSlider.frame = slF }
            rx += volW + rGap
        }
        for btn in [fullscreenBtn, inspectorBtn] where !btn.isHidden {
            let f = NSRect(x: rx, y: 0, width: iconSz, height: iconSz)
            if btn.frame != f { btn.frame = f }
            rx += iconSz + rGap
        }
        let rW = max(0, rx - rGap)
        let rgFrame = NSRect(x: pillW - trailPad - rW, y: midY - iconSz * 0.5, width: rW, height: iconSz)
        if trailingGroup.frame != rgFrame { trailingGroup.frame = rgFrame }

        // Center group (artwork + track info + time + seek slider)
        let groupGap = (compactLayout ? 4 : 6) * s
        let centerX = tgFrame.maxX + groupGap
        let centerW = max(60, rgFrame.minX - groupGap - centerX)
        let artSz = ((compactLayout ? 38 : 46) * s).rounded()
        let centerH = max(artSz, 46)
        let cgFrame = NSRect(x: centerX, y: midY - centerH * 0.5, width: centerW, height: centerH)
        if centerGroup.frame != cgFrame { centerGroup.frame = cgFrame }

        let artLead: CGFloat = compactLayout ? 6 : 12
        let artFrame = NSRect(x: artLead, y: (centerH - artSz) * 0.5, width: artSz, height: artSz)
        if artButton.frame != artFrame { artButton.frame = artFrame }

        // Variant 2 geometry: primary radial bloom locked behind the album cover + trailing counterweight + rim sheen.
        let artCenterX = cgFrame.minX + artFrame.midX
        let primaryW = max(320, pillW * 0.44)
        let primaryH = pillH * 2.4
        artworkAuraLayer.frame = CGRect(x: artCenterX - primaryW * 0.5, y: midY - primaryH * 0.5, width: primaryW, height: primaryH)

        let secondaryW = max(280, pillW * 0.38)
        let secondaryH = pillH * 2.2
        secondaryAuraLayer.frame = CGRect(x: pillW * 0.80 - secondaryW * 0.5, y: midY * 1.15 - secondaryH * 0.5, width: secondaryW, height: secondaryH)

        artworkRimLayer.frame = localBounds
        artworkRimMask.frame = localBounds
        let rimPath = CGPath(roundedRect: localBounds.insetBy(dx: 0.65, dy: 0.65), cornerWidth: cornerR - 0.65, cornerHeight: cornerR - 0.65, transform: nil)
        artworkRimLayer.path = rimPath
        let peakFrac = max(0.16, min(0.60, Double(artCenterX / max(1, pillW))))
        artworkRimMask.locations = [
            0.0,
            NSNumber(value: peakFrac),
            NSNumber(value: min(0.92, peakFrac + 0.38)),
            1.0,
        ]

        let textX = artFrame.maxX + (compactLayout ? 8 : 12) * s
        let textW = max(20, centerW - artLead - textX)
        let sliderH: CGFloat = 12
        let sliderY = centerH - sliderH + 1

        if !errorLabel.isHidden {
            let errFrame = NSRect(x: textX, y: 1, width: textW, height: max(24, sliderY - 2))
            if errorLabel.frame != errFrame { errorLabel.frame = errFrame }
        } else {
            let timeW: CGFloat = timeLabel.isHidden ? 0 : 78
            let titleW = max(20, textW - (timeW > 0 ? timeW + 6 : 0))
            let titleFrame = NSRect(x: textX, y: 0, width: titleW, height: 17)
            if titleLabel.frame != titleFrame { titleLabel.frame = titleFrame }
            let artistFrame = NSRect(x: textX, y: 17, width: titleW, height: 15)
            if artistLabel.frame != artistFrame { artistLabel.frame = artistFrame }
            if !timeLabel.isHidden {
                let tmFrame = NSRect(x: textX + textW - timeW, y: 2, width: timeW, height: 15)
                if timeLabel.frame != tmFrame { timeLabel.frame = tmFrame }
            }
        }
        let seekFrame = NSRect(x: textX, y: sliderY, width: textW, height: sliderH)
        if seekSlider.frame != seekFrame { seekSlider.frame = seekFrame }

        CATransaction.commit()
    }

    // MARK: - Observation & Updates

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        observeNext(generation: observationGeneration)
    }

    private func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
        progressTimer?.invalidate()
        progressTimer = nil
        stopSliderDisplayLink()
        stopPrismAnimations()
        if glassTintAnimActive {
            glassTintAnimActive = false
            glassTintCurrent = glassTintTo
            applyNativeGlassTintRGBA(glassTintClearToNil ? nil : glassTintTo)
        }
        artworkTask?.cancel()
        metadataTask?.cancel()
        favoriteTask?.cancel()
        dismissErrorPopover()
        dismissDevicesPanel(animated: false)
        dismissSleepTimerPanel(animated: false)
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            let vm = self.playbackViewModel
            let tid = vm.currentTrackId
            _ = vm.currentTrackUri
            _ = vm.seekRewindEvent
            _ = vm.volumeGlideEvent
            _ = vm.positionRevision
            if let tid {
                _ = self.session.store.tracks[tid]
            }
            _ = vm.isPlaying
            _ = vm.hasNext
            _ = vm.isShuffleEnabled
            _ = vm.canShuffle
            _ = vm.repeatMode
            _ = vm.canRepeat
            _ = vm.errorMessage
            _ = vm.sliderVolume
            _ = vm.sliderRefused
            _ = vm.displayedDurationMs
            _ = vm.interpolatedPositionMs
            _ = self.session.store.favoriteTrackIds
            _ = self.windowState.effectiveInspectorPresented
            _ = self.windowState.isFullScreenPlayer
            _ = AppRenderLifecycle.shared.isWindowVisible
            _ = AppRenderLifecycle.shared.isPanelReflowing
            _ = UIScaleState.shared.scale
            _ = AccentColorState.shared.option
            _ = NowPlayingBarAppearanceState.shared.isTintEnabled
            _ = NowPlayingBarAppearanceState.shared.isArtworkHeartEnabled
            _ = NowPlayingBarAppearanceState.shared.tintStyle
            _ = NetworkMonitor.shared.isOnline
            _ = SleepTimerController.shared.mode
            _ = SleepTimerController.shared.remainingSeconds
            _ = self.session.jamService.currentSession?.sessionId
            _ = self.session.jamService.memberCount
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                self.refreshAll()
                self.observeNext(generation: generation)
            }
        }
    }

    private func refreshAll() {
        let vm = playbackViewModel
        let s = UIScaleState.shared.scale
        let scaleChanged = abs(uiScale - s) > 0.001
        uiScale = s

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme: ColorScheme = isDark ? .dark : .light
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassBackground as? NSGlassEffectView {
            g.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        }
        let accentSwiftUI = AccentColorState.shared.option.resolvedColor(for: colorScheme)
        let accent = NSColor(accentSwiftUI)
        seekSlider.setAccent(accentSwiftUI)
        volumeSlider.setAccent(accentSwiftUI)
        let tintStyle = NowPlayingBarAppearanceState.shared.effectiveTintStyle
        if hasObservedTintState, (lastTintStyle != tintStyle || lastTintIsDark != isDark) {
            lastTintStyle = tintStyle
            lastTintIsDark = isDark
            applyArtworkTintColors(currentTintPalette, isDark: isDark, animated: true)
        } else {
            hasObservedTintState = true
            lastTintStyle = tintStyle
            lastTintIsDark = isDark
        }
        let hasPlayback = vm.currentTrackUri != nil
        let isPlaying = optimisticIsPlaying ?? vm.isPlaying
        if let opt = optimisticIsPlaying, opt == vm.isPlaying {
            optimisticIsPlaying = nil
        }

        // Transport
        if let prevShuffle = lastShuffleEnabled, !prevShuffle, vm.isShuffleEnabled {
            shuffleBounceToken &+= 1
        }
        lastShuffleEnabled = vm.isShuffleEnabled
        shuffleBtn.configure(
            symbol: Self.symShuffle,
            symbolName: "shuffle",
            pointSize: 14,
            weight: vm.isShuffleEnabled ? .bold : .regular,
            tint: vm.isShuffleEnabled ? accent : .labelColor.withAlphaComponent(0.54),
            isActive: false,
            accentColor: accent,
            isEnabled: hasPlayback && vm.canShuffle,
            animateSymbolTransition: true,
            bounceToken: shuffleBounceToken,
        )
        shuffleBtn.toolTip = String(localized: vm.canShuffle ? (vm.isShuffleEnabled ? "shuffle.disable" : "shuffle.enable") : "shuffle.unavailable")

        prevBtn.configure(
            symbol: Self.symPrev,
            pointSize: 15 * s,
            weight: .semibold,
            tint: .labelColor,
            isActive: false,
            accentColor: accent,
            isEnabled: hasPlayback,
        )

        playPauseBtn.configure(
            symbol: isPlaying ? Self.symPause : Self.symPlay,
            symbolName: isPlaying ? "pause.fill" : "play.fill",
            pointSize: 23 * s,
            weight: .semibold,
            tint: .labelColor,
            isActive: false,
            accentColor: accent,
            isEnabled: true,
            animateSymbolTransition: true,
            opticalOffsetX: 0,
        )
        playPauseBtn.setAccessibilityIdentifier(isPlaying ? "action.pause" : "action.play")
        playPauseBtn.toolTip = String(localized: isPlaying ? "action.pause" : "action.play")

        nextBtn.configure(
            symbol: Self.symNext,
            pointSize: 15 * s,
            weight: .semibold,
            tint: .labelColor,
            isActive: false,
            accentColor: accent,
            isEnabled: vm.hasNext,
        )

        let rMode = vm.repeatMode
        repeatBtn.configure(
            symbol: rMode == .track ? Self.symRepeatOne : Self.symRepeat,
            symbolName: rMode == .track ? "repeat.1" : "repeat",
            pointSize: 14,
            weight: rMode == .off ? .regular : .bold,
            tint: rMode == .off ? .labelColor.withAlphaComponent(0.54) : accent,
            isActive: false,
            accentColor: accent,
            isEnabled: hasPlayback && (rMode != .off || vm.canRepeat),
            animateSymbolTransition: true,
            bounceToken: repeatBounceToken,
        )

        // Track metadata & error
        let track = vm.currentTrack
        let trackId = vm.currentTrackId
        if trackId != lastLoadedTrackId {
            lastLoadedTrackId = trackId
            metadataTask?.cancel()
            favoriteTask?.cancel()
            if let trackId {
                metadataTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.session.trackService.ensureTracksLoaded(trackIds: [trackId])
                        self.playbackViewModel.updateNowPlayingInfo()
                    } catch {
                        debugLog("AppKitNowPlayingBarView", "Failed to load metadata for \(trackId): \(error)")
                    }
                }
                favoriteTask = Task { [weak self] in
                    guard let self else { return }
                    await self.session.trackService.ensureFavoriteStatuses(trackIds: [trackId])
                }
            }
        }

        let wasErrorHidden = errorLabel.isHidden
        let wasTitleHidden = titleLabel.isHidden
        if let message = vm.errorMessage, !message.isEmpty {
            currentErrorText = message
            LowercaseUI.setText(errorLabel, message)
            errorLabel.isHidden = false
            titleLabel.isHidden = true
            artistLabel.isHidden = true
            timeLabel.isHidden = true
            if wasErrorHidden {
                needsLayout = true
            }
        } else {
            currentErrorText = nil
            dismissErrorPopover()
            errorLabel.isHidden = true
            titleLabel.isHidden = (track == nil)
            artistLabel.isHidden = (track == nil)
            timeLabel.isHidden = (track == nil || (fit != .everything && fit != .noVolume))
            if !wasErrorHidden || titleLabel.isHidden != wasTitleHidden {
                needsLayout = true
                updateProgressUI()
            }
            if let track {
                let nextTrackKey = "\(track.name)|\(track.artistName)"
                let shouldAnimateText = (lastDisplayedTrackKey != nil && lastDisplayedTrackKey != nextTrackKey)
                lastDisplayedTrackKey = nextTrackKey
                if shouldAnimateText {
                    Self.animateTrackTextSwap(on: titleLabel)
                    Self.animateTrackTextSwap(on: artistLabel)
                }
                LowercaseUI.setText(titleLabel, track.name)
                artistLabel.configure(text: track.artistName, isClickable: track.artistId != nil)
            } else {
                lastDisplayedTrackKey = nil
            }
        }

        updateArtwork(track: track, size: (46 * s).rounded(), isDark: isDark)

        // Trailing buttons
        let isLocal = playbackViewModel.isPlayingLocal
        let isFav = !isLocal && (trackId.map { session.store.isFavorite($0) } ?? false)
        if !isLocal, let trackId, lastFavoriteTrackId == trackId, lastFavoriteState != isFav {
            favoriteBounceToken &+= 1
        }
        lastFavoriteTrackId = isLocal ? nil : trackId
        lastFavoriteState = isFav
        favoriteBtn.configure(
            symbol: isFav ? Self.symHeartFill : Self.symHeart,
            pointSize: 15,
            weight: .medium,
            tint: resolvedFavoriteTint(isFav: isFav, isDark: isDark),
            isActive: false,
            accentColor: accent,
            isEnabled: track != nil && !isLocal,
            bounceToken: favoriteBounceToken,
            bounceIsPositive: isFav,
        )
        favoriteBtn.setAccessibilityIdentifier(isFav ? "action.remove_favorite" : "action.add_favorite")

        let hideMore = (track == nil)
        if moreBtn.isHidden != hideMore {
            moreBtn.isHidden = hideMore
            needsLayout = true
        }
        moreBtn.configure(
            symbol: showPlaylistAddedSuccess ? Self.symCheckmark : Self.symEllipsis,
            pointSize: 14.5,
            weight: .medium,
            tint: (showPlaylistAddedSuccess || isMoreMenuOpen) ? accent : .labelColor,
            isActive: isMoreMenuOpen,
            accentColor: accent,
            isEnabled: !showPlaylistAddedSuccess,
        )

        let devicesOpen = devicesPanel != nil
        let jamActive = session.jamService.isInJam
        let jamMembers = session.jamService.memberCount
        let activeFG = NSColor(AccentColorState.shared.option.contrastingForeground(for: colorScheme))
        jamBadgeView.setVisible(jamActive, count: jamMembers, background: accent, foreground: activeFG)
        speakersBtn.toolTip = jamActive
            ? String(localized: "jam.status.active_count \(jamMembers)")
            : (isLocal
                ? String(localized: "local.playing_locally")
                : String(localized: "playing_on.title"))
        speakersBtn.configure(
            symbol: isLocal ? Self.symLocalDrive : Self.symSpeakers,
            pointSize: 14.5,
            weight: .medium,
            tint: (devicesOpen || jamActive) ? accent : .labelColor,
            isActive: devicesOpen,
            accentColor: accent,
            isEnabled: true,
        )

        let sleepTimer = SleepTimerController.shared
        let sleepActive = sleepTimer.isActive
        let sleepOpen = sleepTimerPanel != nil
        let sleepLit = sleepActive || sleepOpen
        sleepTimerBtn.configure(
            symbol: sleepActive ? Self.symMoonFill : Self.symMoon,
            pointSize: 14.5,
            weight: .medium,
            tint: sleepLit ? accent : .labelColor,
            isActive: sleepLit,
            accentColor: accent,
            isEnabled: true,
        )
        sleepTimerBtn.toolTip = sleepActive ? sleepTimer.statusLabel : String(localized: "sleep_timer.title")

        let liveVol = vm.sliderVolume * 100
        let vol = isDraggingVolume ? dragVolume : liveVol
        let refused = vm.sliderRefused
        volumeIcon.contentTintColor = refused ? .tertiaryLabelColor : .secondaryLabelColor
        if isDraggingVolume {
            stopVolumeGlide()
            if let evt = vm.volumeGlideEvent {
                lastHandledVolumeGlideEventId = evt.id
            }
            volumeIcon.setVolume(vol)
        } else {
            if let evt = vm.volumeGlideEvent, evt.id != lastHandledVolumeGlideEventId {
                lastHandledVolumeGlideEventId = evt.id
                if evt.fraction(at: CACurrentMediaTime()) != nil {
                    activeVolumeGlideEvent = evt
                    startSeekRewindIfNeeded()
                }
            }
            if let glideEvt = activeVolumeGlideEvent, let frac = glideEvt.fraction(at: CACurrentMediaTime()) {
                let displayedVol = frac * 100
                volumeSlider.setRangeAndValue(min: 0, max: 100, value: displayedVol)
                volumeIcon.setVolume(displayedVol)
            } else {
                activeVolumeGlideEvent = nil
                volumeSlider.setRangeAndValue(min: 0, max: 100, value: vol)
                volumeIcon.setVolume(vol)
            }
        }
        volumeSlider.setEnabled(!refused)
        if refused, let dev = player.activeDevice {
            volumeGroup.toolTip = String(localized: "volume.device_controls_itself \(dev.name)")
        } else {
            volumeGroup.toolTip = String(localized: "volume.title")
        }

        fullscreenBtn.configure(
            symbol: Self.symExpand,
            pointSize: 14,
            weight: .medium,
            tint: .labelColor,
            isActive: false,
            accentColor: accent,
            isEnabled: true,
        )

        let inspOpen = windowState.effectiveInspectorPresented
        inspectorBtn.configure(
            symbol: Self.symSidebarRight,
            pointSize: 15,
            weight: .medium,
            tint: inspOpen ? accent : .labelColor,
            isActive: inspOpen,
            accentColor: accent,
            isEnabled: true,
        )

        updateProgressUI()
        restartProgressTimerIfNeeded()
        updatePrismMotion(
            isPlaying: isPlaying,
            pillW: contentView.bounds.width,
            pillH: contentView.bounds.height,
        )
        if scaleChanged {
            needsLayout = true
        }
    }

    private func updateArtwork(track: Track?, size: CGFloat, isDark: Bool) {
        let scale = window?.backingScaleFactor ?? 2.0
        let url = track?.images.url(for: size, scale: scale)
        let urlString = url?.absoluteString
        let key = urlString.map { "\($0)#\(Int(size))#\(isDark ? 1 : 0)" } ?? "placeholder#\(Int(size))#\(isDark ? 1 : 0)"
        guard key != currentArtworkKey else { return }
        let prevURLString = currentArtworkURLString
        let isTrackChange = (prevURLString != urlString)
        let hadPrevious = (currentArtworkKey != nil)
        currentArtworkKey = key
        currentArtworkURLString = urlString
        artworkTask?.cancel()

        guard let url else {
            artButton.setImage(
                AppKitArtworkCache.placeholder(size: size, cornerRadius: 6, isDark: isDark),
                animated: hadPrevious && isTrackChange,
            )
            applyArtworkTintColors([.clear, .clear, .clear], isDark: isDark, animated: hadPrevious && isTrackChange)
            return
        }
        let maxPx = max(64, Int((size * scale).rounded()))
        if let hit = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: maxPx) {
            artButton.setImage(hit, animated: hadPrevious && isTrackChange)
            updateArtworkTint(urlString: urlString, images: track?.images, image: hit, scale: scale, isDark: isDark, animated: hadPrevious && isTrackChange)
            return
        }
        // Keep the previous track's artwork visible while decoding to avoid flashing a placeholder.
        if !hadPrevious {
            artButton.setImage(AppKitArtworkCache.placeholder(size: size, cornerRadius: 6, isDark: isDark), animated: false)
        }
        if let urlString, let cached = Self.cachedTintPalette(urlString: urlString, images: track?.images, scale: scale) {
            applyArtworkTintColors(cached, isDark: isDark, animated: hadPrevious && isTrackChange)
        }
        artworkTask = Task { @MainActor [weak self] in
            guard let img = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: maxPx),
                  !Task.isCancelled,
                  let self,
                  self.currentArtworkKey == key
            else { return }
            self.artButton.setImage(img, animated: hadPrevious && isTrackChange)
            self.updateArtworkTint(urlString: urlString, images: track?.images, image: img, scale: scale, isDark: isDark, animated: hadPrevious && isTrackChange)
        }
    }

    private static func cachedTintPalette(urlString: String, images: ImageSet?, scale: CGFloat) -> [NSColor]? {
        if let hit = artworkTintPaletteCache[urlString] {
            return hit
        }
        if let visual = CurrentTrackVisualCache.cachedVisual(for: images, scale: scale) {
            let colors = visual.palette.prefix(3).map { NSColor($0) }
            if !colors.isEmpty {
                storeTintPalette(colors, for: urlString)
                return colors
            }
        }
        return nil
    }

    private static func storeTintPalette(_ colors: [NSColor], for key: String) {
        if artworkTintPaletteCache[key] == nil {
            artworkTintPaletteOrder.append(key)
            if artworkTintPaletteOrder.count > 48 {
                let evicted = artworkTintPaletteOrder.removeFirst()
                artworkTintPaletteCache.removeValue(forKey: evicted)
            }
        }
        artworkTintPaletteCache[key] = colors
    }

    private func updateArtworkTint(
        urlString: String?,
        images: ImageSet?,
        image: NSImage,
        scale: CGFloat,
        isDark: Bool,
        animated: Bool,
    ) {
        guard let urlString else {
            applyArtworkTintColors([.clear, .clear, .clear], isDark: isDark, animated: animated)
            return
        }
        if let cached = Self.cachedTintPalette(urlString: urlString, images: images, scale: scale) {
            applyArtworkTintColors(cached, isDark: isDark, animated: animated)
            return
        }
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let extracted: [NSColor]
        if let cg {
            extracted = ArtworkColorExtractor.extractPalette(from: cg).prefix(3).map { NSColor($0) }
        } else {
            extracted = ArtworkColorExtractor.extractPalette(from: image).prefix(3).map { NSColor($0) }
        }
        let palette = extracted.isEmpty ? [.clear, .clear, .clear] : extracted
        Self.storeTintPalette(palette, for: urlString)
        applyArtworkTintColors(palette, isDark: isDark, animated: animated)
    }

    private static func tunedTintRGBA(_ color: NSColor, alpha: CGFloat, isDark: Bool, satBoost: CGFloat = 1.15) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)? {
        guard color.alphaComponent > 0.01, let rgb = color.usingColorSpace(.sRGB) else {
            return nil
        }
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        if s < 0.08 {
            return (rgb.redComponent, rgb.greenComponent, rgb.blueComponent, isDark ? min(alpha, 0.12) : min(alpha, 0.08))
        }
        let tunedSat = min(0.95, s * satBoost)
        let tunedBri = isDark ? max(0.45, min(0.85, b)) : max(0.35, min(0.75, b))
        let tuned = NSColor(hue: h, saturation: tunedSat, brightness: tunedBri, alpha: alpha).usingColorSpace(.sRGB) ?? rgb
        return (tuned.redComponent, tuned.greenComponent, tuned.blueComponent, alpha)
    }

    private static func tunedTintCGColor(_ color: NSColor, alpha: CGFloat, isDark: Bool) -> CGColor {
        guard let rgba = tunedTintRGBA(color, alpha: alpha, isDark: isDark) else {
            return NSColor.clear.cgColor
        }
        return NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a).cgColor
    }

    private func applyNativeGlassTintRGBA(_ rgba: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)?) {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassBackground as? NSGlassEffectView {
            if let rgba, rgba.a > 0.002 {
                g.tintColor = NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a)
            } else {
                g.tintColor = nil
            }
        }
    }

    private func resolvedFavoriteTint(isFav: Bool, isDark: Bool) -> NSColor {
        guard isFav else { return .labelColor }
        guard NowPlayingBarAppearanceState.shared.isArtworkHeartEnabled else {
            return .systemRed
        }
        let palette: [NSColor]
        if currentTintPalette.contains(where: { $0.alphaComponent > 0.01 }) {
            palette = currentTintPalette
        } else if let visual = CurrentTrackVisualCache.cachedVisual(
            for: playbackViewModel.currentTrack?.images,
            scale: window?.backingScaleFactor ?? 2.0,
        ) {
            palette = visual.palette.map { NSColor($0) }
        } else {
            return .systemRed
        }
        return ArtworkColorExtractor.heartNSColor(from: palette, isDark: isDark, isFullScreen: false)
    }

    private func refreshFavoriteButtonTint(isDark: Bool) {
        let isLocal = playbackViewModel.isPlayingLocal
        let isFav = lastFavoriteState && !isLocal
        let accent = NSColor(AccentColorState.shared.option.resolvedColor(for: isDark ? .dark : .light))
        favoriteBtn.configure(
            symbol: isFav ? Self.symHeartFill : Self.symHeart,
            pointSize: 15,
            weight: .medium,
            tint: resolvedFavoriteTint(isFav: isFav, isDark: isDark),
            isActive: false,
            accentColor: accent,
            isEnabled: playbackViewModel.currentTrack != nil && !isLocal,
            bounceToken: favoriteBounceToken,
            bounceIsPositive: isFav,
        )
    }

    private func applyArtworkTintColors(_ palette: [NSColor], isDark: Bool, animated: Bool) {
        currentTintPalette = palette
        refreshFavoriteButtonTint(isDark: isDark)
        let style = NowPlayingBarAppearanceState.shared.effectiveTintStyle
        let hasColor = palette.contains(where: { $0.alphaComponent > 0.01 })
        let c0 = palette.first ?? .clear
        let c1 = palette.count > 1 ? palette[1] : c0
        let c2 = palette.count > 2 ? palette[2] : c1
        let clear = NSColor.clear.cgColor
        let useNativeGlass: Bool
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            useNativeGlass = (glassBackground is NSGlassEffectView)
        } else {
            useNativeGlass = false
        }

        // Variant 1: horizontal 3-stop axial wash (.horizon), also macOS <26 fallback for .liquidGlass.
        let horizonTarget: [CGColor] = if style == .horizon || (style == .liquidGlass && !useNativeGlass) {
            [
                Self.tunedTintCGColor(c2, alpha: isDark ? 0.16 : 0.11, isDark: isDark),
                Self.tunedTintCGColor(c0, alpha: isDark ? 0.28 : 0.20, isDark: isDark),
                Self.tunedTintCGColor(c1, alpha: isDark ? 0.18 : 0.12, isDark: isDark),
            ]
        } else {
            [clear, clear, clear]
        }

        // Variant 2: localized radial bloom behind artwork + trailing counterweight + colored rim (.aura).
        let primaryTarget: [CGColor] = if style == .aura {
            [
                Self.tunedTintCGColor(c0, alpha: isDark ? 0.42 : 0.30, isDark: isDark),
                Self.tunedTintCGColor(c1, alpha: isDark ? 0.16 : 0.11, isDark: isDark),
                clear,
            ]
        } else {
            [clear, clear, clear]
        }
        let secondaryTarget: [CGColor] = if style == .aura {
            [
                Self.tunedTintCGColor(c2, alpha: isDark ? 0.22 : 0.14, isDark: isDark),
                Self.tunedTintCGColor(c1, alpha: isDark ? 0.08 : 0.05, isDark: isDark),
                clear,
            ]
        } else {
            [clear, clear, clear]
        }
        let rimStroke = (style == .aura && hasColor) ? Self.tunedTintCGColor(c0, alpha: 1.0, isDark: isDark) : clear
        let rimMaskTarget: [CGColor] = if style == .aura && hasColor {
            [
                NSColor.white.withAlphaComponent(isDark ? 0.08 : 0.05).cgColor,
                NSColor.white.withAlphaComponent(isDark ? 0.50 : 0.34).cgColor,
                NSColor.white.withAlphaComponent(isDark ? 0.22 : 0.14).cgColor,
                NSColor.white.withAlphaComponent(isDark ? 0.05 : 0.03).cgColor,
            ]
        } else {
            [clear, clear, clear, clear]
        }

        // Variant 3: native macOS 26 NSGlassEffectView.tintColor + subtle vertical liquid sheen (.liquidGlass).
        let sheenTarget: [CGColor] = if style == .liquidGlass && hasColor {
            [
                Self.tunedTintCGColor(c0, alpha: isDark ? 0.14 : 0.10, isDark: isDark),
                clear,
                Self.tunedTintCGColor(c1, alpha: isDark ? 0.09 : 0.06, isDark: isDark),
            ]
        } else {
            [clear, clear, clear]
        }

        // Variant 4: living 3-pool chromatic prism + iridescent top-edge ribbon (.prism).
        let prismATarget: [CGColor] = if style == .prism && hasColor {
            [
                Self.tunedTintCGColor(c0, alpha: isDark ? 0.38 : 0.26, isDark: isDark),
                Self.tunedTintCGColor(c1, alpha: isDark ? 0.12 : 0.08, isDark: isDark),
                clear,
            ]
        } else {
            [clear, clear, clear]
        }
        let prismBTarget: [CGColor] = if style == .prism && hasColor {
            [
                Self.tunedTintCGColor(c1, alpha: isDark ? 0.32 : 0.22, isDark: isDark),
                Self.tunedTintCGColor(c2, alpha: isDark ? 0.12 : 0.08, isDark: isDark),
                clear,
            ]
        } else {
            [clear, clear, clear]
        }
        let prismCTarget: [CGColor] = if style == .prism && hasColor {
            [
                Self.tunedTintCGColor(c2, alpha: isDark ? 0.30 : 0.20, isDark: isDark),
                Self.tunedTintCGColor(c0, alpha: isDark ? 0.10 : 0.07, isDark: isDark),
                clear,
            ]
        } else {
            [clear, clear, clear]
        }
        let ribbonTarget: [CGColor] = if style == .prism && hasColor {
            [
                clear,
                Self.tunedTintCGColor(c0, alpha: isDark ? 0.56 : 0.38, isDark: isDark),
                Self.tunedTintCGColor(c1, alpha: isDark ? 0.48 : 0.32, isDark: isDark),
                Self.tunedTintCGColor(c2, alpha: isDark ? 0.42 : 0.28, isDark: isDark),
                clear,
            ]
        } else {
            [clear, clear, clear, clear, clear]
        }

        let animateColors: (CAGradientLayer, [CGColor], String) -> Void = { layer, target, key in
            let from = (layer.presentation()?.colors as? [CGColor]) ?? (layer.colors as? [CGColor]) ?? target.map { _ in clear }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: key)
            layer.colors = target
            CATransaction.commit()
            if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let anim = CABasicAnimation(keyPath: "colors")
                anim.fromValue = from
                anim.toValue = target
                anim.duration = 0.65
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(anim, forKey: key)
            }
        }

        animateColors(artworkHorizonLayer, horizonTarget, "artworkHorizonFade")
        animateColors(artworkAuraLayer, primaryTarget, "artworkAuraFade")
        animateColors(secondaryAuraLayer, secondaryTarget, "secondaryAuraFade")
        animateColors(artworkGlassSheenLayer, sheenTarget, "artworkGlassSheenFade")
        animateColors(prismPoolA, prismATarget, "prismAFade")
        animateColors(prismPoolB, prismBTarget, "prismBFade")
        animateColors(prismPoolC, prismCTarget, "prismCFade")
        animateColors(prismRibbonLayer, ribbonTarget, "prismRibbonFade")
        animateColors(artworkRimMask, rimMaskTarget, "artworkRimMaskFade")
        updatePrismMotion(
            isPlaying: playbackViewModel.isPlaying,
            pillW: contentView.bounds.width,
            pillH: contentView.bounds.height,
        )

        let fromStroke = artworkRimLayer.presentation()?.strokeColor ?? artworkRimLayer.strokeColor ?? clear
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artworkRimLayer.removeAnimation(forKey: "artworkRimStrokeFade")
        artworkRimLayer.strokeColor = rimStroke
        CATransaction.commit()
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = CABasicAnimation(keyPath: "strokeColor")
            anim.fromValue = fromStroke
            anim.toValue = rimStroke
            anim.duration = 0.65
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            artworkRimLayer.add(anim, forKey: "artworkRimStrokeFade")
        }

        if useNativeGlass {
            let targetRGBA: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)
            let clearToNil: Bool
            if style == .liquidGlass, hasColor,
               let tuned = Self.tunedTintRGBA(c0, alpha: isDark ? 0.34 : 0.22, isDark: isDark, satBoost: 1.18)
            {
                targetRGBA = tuned
                clearToNil = false
            } else {
                targetRGBA = (glassTintCurrent.r, glassTintCurrent.g, glassTintCurrent.b, 0.0)
                clearToNil = true
            }

            if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window != nil {
                if glassTintCurrent.a <= 0.002, !clearToNil {
                    glassTintFrom = (targetRGBA.r, targetRGBA.g, targetRGBA.b, 0.0)
                } else {
                    glassTintFrom = glassTintCurrent
                }
                glassTintTo = targetRGBA
                glassTintClearToNil = clearToNil
                glassTintStartTime = CACurrentMediaTime()
                glassTintDuration = 0.55
                glassTintAnimActive = true
                startSeekRewindIfNeeded()
            } else {
                glassTintAnimActive = false
                glassTintTo = targetRGBA
                glassTintCurrent = targetRGBA
                glassTintClearToNil = clearToNil
                applyNativeGlassTintRGBA(clearToNil ? nil : targetRGBA)
            }
        }
    }

    private func updatePrismMotion(isPlaying: Bool, pillW: CGFloat, pillH: CGFloat) {
        let shouldAnimate = NowPlayingBarAppearanceState.shared.effectiveTintStyle == .prism
            && window != nil
            && pillW > 60
            && pillH > 20
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard shouldAnimate else {
            stopPrismAnimations()
            return
        }
        let restLocations: [NSNumber] = [0.0, 0.24, 0.52, 0.78, 1.0]
        if isPlaying {
            guard !isPrismAnimating else { return }
            isPrismAnimating = true

            // Build C-infinity sinusoidal cycles starting at exact current presentation offset (zero 1-frame jump on Play).
            let makeSineValues: (CGFloat, CGFloat) -> [CGFloat] = { cur, amp in
                guard abs(amp) > 0.001 else { return [0, 0] }
                let clamped = max(-1.0, min(1.0, Double(cur / amp)))
                let phase = abs(cur) < 0.25 ? 0.0 : asin(clamped)
                let steps = 24
                return (0 ... steps).map { i in
                    let angle = phase + (Double(i) / Double(steps)) * 2.0 * .pi
                    return CGFloat(sin(angle)) * amp
                }
            }

            let addDrift: (CAGradientLayer, CGFloat, CGFloat, CFTimeInterval) -> Void = { pool, dx, dy, duration in
                let pt = pool.presentation()?.transform ?? pool.transform
                let curX = pt.m41
                let curY = pt.m42
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                pool.removeAnimation(forKey: "prismDriftX")
                pool.removeAnimation(forKey: "prismDriftY")
                pool.removeAnimation(forKey: "prismSettleX")
                pool.removeAnimation(forKey: "prismSettleY")
                pool.transform = CATransform3DIdentity
                CATransaction.commit()

                let ax = CAKeyframeAnimation(keyPath: "transform.translation.x")
                ax.values = makeSineValues(curX, dx)
                ax.duration = duration * 2.0
                ax.repeatCount = .infinity
                ax.calculationMode = .linear
                pool.add(ax, forKey: "prismDriftX")

                let ay = CAKeyframeAnimation(keyPath: "transform.translation.y")
                ay.values = makeSineValues(curY, dy)
                ay.duration = duration * 1.46
                ay.repeatCount = .infinity
                ay.calculationMode = .linear
                pool.add(ay, forKey: "prismDriftY")
            }
            addDrift(prismPoolA, max(28, pillW * 0.08), pillH * 0.16, 11.5)
            addDrift(prismPoolB, max(36, pillW * 0.10), -pillH * 0.18, 13.8)
            addDrift(prismPoolC, -max(26, pillW * 0.07), pillH * 0.15, 10.2)

            let curLocs = (prismRibbonLayer.presentation()?.locations as? [NSNumber]) ?? restLocations
            let curMid = curLocs.count >= 4 ? curLocs[2].doubleValue : 0.52
            let ribAmp = 0.08
            let ribPhase = abs(curMid - 0.52) < 0.002 ? 0.0 : asin(max(-1.0, min(1.0, (curMid - 0.52) / ribAmp)))
            let ribSteps = 20
            let ribValues: [[NSNumber]] = (0 ... ribSteps).map { i in
                let wave = sin(ribPhase + (Double(i) / Double(ribSteps)) * 2.0 * .pi)
                return [
                    0.0,
                    NSNumber(value: 0.24 + 0.06 * wave),
                    NSNumber(value: 0.52 + ribAmp * wave),
                    NSNumber(value: 0.78 + 0.06 * wave),
                    1.0,
                ]
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            prismRibbonLayer.removeAnimation(forKey: "prismRibbonBreath")
            prismRibbonLayer.removeAnimation(forKey: "prismRibbonSettle")
            prismRibbonLayer.locations = restLocations
            CATransaction.commit()
            let ribbon = CAKeyframeAnimation(keyPath: "locations")
            ribbon.values = ribValues
            ribbon.duration = 18.0
            ribbon.repeatCount = .infinity
            ribbon.calculationMode = .linear
            prismRibbonLayer.add(ribbon, forKey: "prismRibbonBreath")
        } else if isPrismAnimating {
            // Read exact m41/m42 matrix translation and ease both pools and ribbon back cleanly (zero snap on Pause).
            isPrismAnimating = false
            for pool in [prismPoolA, prismPoolB, prismPoolC] {
                let pt = pool.presentation()?.transform ?? pool.transform
                let curX = pt.m41
                let curY = pt.m42
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                pool.removeAnimation(forKey: "prismDriftX")
                pool.removeAnimation(forKey: "prismDriftY")
                pool.removeAnimation(forKey: "prismSettleX")
                pool.removeAnimation(forKey: "prismSettleY")
                pool.transform = CATransform3DIdentity
                CATransaction.commit()

                let sx = CABasicAnimation(keyPath: "transform.translation.x")
                sx.fromValue = curX
                sx.toValue = 0
                sx.duration = 0.9
                sx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                pool.add(sx, forKey: "prismSettleX")

                let sy = CABasicAnimation(keyPath: "transform.translation.y")
                sy.fromValue = curY
                sy.toValue = 0
                sy.duration = 0.9
                sy.timingFunction = CAMediaTimingFunction(name: .easeOut)
                pool.add(sy, forKey: "prismSettleY")
            }

            let curLocs = (prismRibbonLayer.presentation()?.locations as? [NSNumber]) ?? restLocations
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            prismRibbonLayer.removeAnimation(forKey: "prismRibbonBreath")
            prismRibbonLayer.removeAnimation(forKey: "prismRibbonSettle")
            prismRibbonLayer.locations = restLocations
            CATransaction.commit()
            let settle = CABasicAnimation(keyPath: "locations")
            settle.fromValue = curLocs
            settle.toValue = restLocations
            settle.duration = 0.9
            settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
            prismRibbonLayer.add(settle, forKey: "prismRibbonSettle")
        }
    }

    private func stopPrismAnimations() {
        isPrismAnimating = false
        for pool in [prismPoolA, prismPoolB, prismPoolC] {
            pool.removeAnimation(forKey: "prismDriftX")
            pool.removeAnimation(forKey: "prismDriftY")
            pool.removeAnimation(forKey: "prismSettleX")
            pool.removeAnimation(forKey: "prismSettleY")
        }
        prismRibbonLayer.removeAnimation(forKey: "prismRibbonBreath")
        prismRibbonLayer.removeAnimation(forKey: "prismRibbonSettle")
    }

    private static func animateTrackTextSwap(on view: NSView) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.28
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "trackTextFade")

        let rise = CABasicAnimation(keyPath: "transform.translation.y")
        rise.fromValue = 6.0
        rise.toValue = 0.0
        rise.duration = 0.30
        rise.timingFunction = CAMediaTimingFunction(name: .easeOut)
        rise.isRemovedOnCompletion = true
        layer.add(rise, forKey: "trackTextRise")
    }

    private func startSeekRewindIfNeeded() {
        guard (activeRewindEvent != nil || activeVolumeGlideEvent != nil || glassTintAnimActive), window != nil else {
            stopSliderDisplayLink()
            return
        }
        guard rewindDisplayLink == nil else { return }
        let link = displayLink(target: rewindProxy, selector: #selector(RewindProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        rewindDisplayLink = link
    }

    private func stopSliderDisplayLink() {
        rewindDisplayLink?.invalidate()
        rewindDisplayLink = nil
    }

    private func stopSeekRewind() {
        activeRewindEvent = nil
        if activeVolumeGlideEvent == nil && !glassTintAnimActive {
            stopSliderDisplayLink()
        }
    }

    private func stopVolumeGlide() {
        activeVolumeGlideEvent = nil
        if activeRewindEvent == nil && !glassTintAnimActive {
            stopSliderDisplayLink()
        }
    }

    private func stepSeekRewind() {
        let now = CACurrentMediaTime()
        let liveMs = Double(playbackViewModel.interpolatedPositionMs)
        let durationMs = Double(playbackViewModel.displayedDurationMs ?? 0)
        let maxVal = max(1, durationMs)
        let liveFrac = durationMs > 0 ? min(1, max(0, liveMs / maxVal)) : 0
        if activeRewindEvent != nil {
            if !isSeeking, let evt = activeRewindEvent, let frac = evt.fraction(at: now, liveFraction: liveFrac) {
                let glideMs = frac * maxVal
                seekSlider.setRangeAndValue(min: 0, max: maxVal, value: glideMs)
                updateTimeLabelIfNeeded(shownMs: glideMs, durationMs: durationMs)
            } else {
                stopSeekRewind()
                if !isSeeking {
                    seekSlider.setRangeAndValue(min: 0, max: maxVal, value: min(max(0, liveMs), maxVal))
                    updateTimeLabelIfNeeded(shownMs: liveMs, durationMs: durationMs)
                }
            }
        }
        if activeVolumeGlideEvent != nil {
            if !isDraggingVolume, let evt = activeVolumeGlideEvent, let frac = evt.fraction(at: now) {
                let v = frac * 100
                volumeSlider.setRangeAndValue(min: 0, max: 100, value: v)
                volumeIcon.setVolume(v)
            } else {
                stopVolumeGlide()
                if !isDraggingVolume {
                    let v = playbackViewModel.sliderVolume * 100
                    volumeSlider.setRangeAndValue(min: 0, max: 100, value: v)
                    volumeIcon.setVolume(v)
                }
            }
        }
        if glassTintAnimActive {
            let rawT = min(1.0, max(0.0, (now - glassTintStartTime) / max(0.01, glassTintDuration)))
            let eased = CGFloat(rawT * rawT * (3.0 - 2.0 * rawT))
            let cur = (
                r: glassTintFrom.r + (glassTintTo.r - glassTintFrom.r) * eased,
                g: glassTintFrom.g + (glassTintTo.g - glassTintFrom.g) * eased,
                b: glassTintFrom.b + (glassTintTo.b - glassTintFrom.b) * eased,
                a: glassTintFrom.a + (glassTintTo.a - glassTintFrom.a) * eased,
            )
            glassTintCurrent = cur
            if rawT >= 1.0 {
                glassTintAnimActive = false
                applyNativeGlassTintRGBA(glassTintClearToNil ? nil : glassTintTo)
            } else {
                applyNativeGlassTintRGBA(cur)
            }
        }
        if activeRewindEvent == nil && activeVolumeGlideEvent == nil && !glassTintAnimActive {
            stopSliderDisplayLink()
        }
    }

    private func updateTimeLabelIfNeeded(shownMs: Double, durationMs: Double) {
        let durInt = Int(durationMs)
        let shouldAnimateDuration = (lastDisplayedDurationMs != nil && lastDisplayedDurationMs != durInt && durInt > 0)
        if durInt > 0 {
            lastDisplayedDurationMs = durInt
        }
        let sec = max(0, Int(shownMs) / 1000)
        let durSec = max(0, durInt / 1000)
        guard shouldAnimateDuration || sec != lastDisplayedSecond || durSec != lastDisplayedDurationSecond else { return }
        lastDisplayedSecond = sec
        lastDisplayedDurationSecond = durSec
        if shouldAnimateDuration && !timeLabel.isHidden {
            timeLabel.wantsLayer = true
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.24
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            timeLabel.layer?.add(fade, forKey: "durationFade")
        }
        timeLabel.stringValue = "\(formatTrackTime(milliseconds: Int(shownMs))) / \(formatTrackTime(milliseconds: Int(durationMs)))"
    }

    private func updateProgressUI() {
        let liveMs = Double(playbackViewModel.interpolatedPositionMs)
        let shownMs = isSeeking ? dragPositionMs : liveMs
        let durationMs = Double(playbackViewModel.displayedDurationMs ?? 0)
        let maxVal = max(1, durationMs)
        let liveFrac = durationMs > 0 ? min(1, max(0, liveMs / maxVal)) : 0

        if isSeeking {
            stopSeekRewind()
            if let evt = playbackViewModel.seekRewindEvent {
                lastHandledRewindEventId = evt.id
            }
            updateTimeLabelIfNeeded(shownMs: shownMs, durationMs: durationMs)
        } else {
            if let evt = playbackViewModel.seekRewindEvent, evt.id != lastHandledRewindEventId {
                lastHandledRewindEventId = evt.id
                if evt.fraction(at: CACurrentMediaTime(), liveFraction: liveFrac) != nil {
                    activeRewindEvent = evt
                    startSeekRewindIfNeeded()
                }
            }
            if activeRewindEvent != nil {
                stepSeekRewind()
            } else {
                seekSlider.setRangeAndValue(min: 0, max: maxVal, value: min(max(0, shownMs), maxVal))
                updateTimeLabelIfNeeded(shownMs: shownMs, durationMs: durationMs)
            }
        }
    }

    private func restartProgressTimerIfNeeded() {
        let shouldRun = playbackViewModel.isPlaying
            && !isSeeking
            && AppRenderLifecycle.shared.isWindowVisible
            && !AppRenderLifecycle.shared.isPanelReflowing
            && !windowState.isFullScreenPlayer
            && window != nil
        guard shouldRun else {
            progressTimer?.invalidate()
            progressTimer = nil
            return
        }
        // Poll just fast enough to catch every integer-pixel step native NSSlider can draw.
        let interval: TimeInterval = isHoveringSeek ? 0.1 : 0.25
        if let t = progressTimer, abs(t.timeInterval - interval) < 0.01 {
            return
        }
        progressTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateProgressUI()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    // MARK: - Actions

    @objc private func handleVolumeIconClick() {
        guard !playbackViewModel.sliderRefused else { return }
        let current = isDraggingVolume
            ? dragVolume
            : (activeVolumeGlideEvent.map { $0.toFraction * 100 } ?? (playbackViewModel.sliderVolume * 100))
        let target: Double
        if current > 0.1 {
            lastNonZeroVolume = current
            target = 0
        } else {
            target = max(20, lastNonZeroVolume)
        }
        let visualStart = activeVolumeGlideEvent?.fraction(at: CACurrentMediaTime()).map { $0 * 100 }
            ?? (isDraggingVolume ? dragVolume : playbackViewModel.sliderVolume * 100)
        stopVolumeGlide()
        dragVolume = target
        playbackViewModel.setVolumeFromSlider(target / 100, glideThumb: true, glideFrom: visualStart / 100)
        if let evt = playbackViewModel.volumeGlideEvent, evt.id != lastHandledVolumeGlideEventId {
            lastHandledVolumeGlideEventId = evt.id
            activeVolumeGlideEvent = evt
            startSeekRewindIfNeeded()
        }
    }

    private func togglePlayPause() {
        let nextPlaying = !(optimisticIsPlaying ?? playbackViewModel.isPlaying)
        optimisticGeneration &+= 1
        let gen = optimisticGeneration
        optimisticIsPlaying = nextPlaying
        if nextPlaying {
            playbackViewModel.resume()
        } else {
            playbackViewModel.pause()
        }
        refreshAll()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, self.optimisticGeneration == gen else { return }
            self.optimisticIsPlaying = nil
            self.refreshAll()
        }
    }

    private func presentTrackMenu() {
        if isMoreMenuOpen {
            LiquidGlassMenu.dismiss(animated: true)
            return
        }
        guard let track = playbackViewModel.currentTrack else { return }
        for btn in [shuffleBtn, prevBtn, playPauseBtn, nextBtn, repeatBtn, favoriteBtn, speakersBtn, sleepTimerBtn, fullscreenBtn, inspectorBtn] {
            btn.clearHover()
        }
        dismissDevicesPanel(animated: true)
        dismissSleepTimerPanel(animated: true)
        if playbackViewModel.isPlayingLocal, let localTrack = playbackViewModel.currentLocalTrack {
            let menu = NSMenu()
            menu.autoenablesItems = false

            let revealItem = ClosureMenuItem(title: String(localized: "local.action.show_in_finder")) {
                LocalLibraryStore.shared.revealInFinder(track: localTrack)
            }
            revealItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            menu.addItem(revealItem)

            let removeItem = ClosureMenuItem(title: String(localized: "local.action.remove")) { [weak self] in
                self?.playbackViewModel.stopLocalAndSwitchToSpotify()
                LocalLibraryStore.shared.removeTrack(id: localTrack.id)
            }
            removeItem.isDestructive = true
            removeItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            menu.addItem(removeItem)

            menu.addItem(.separator())

            let sleepTimer = SleepTimerController.shared
            let sleepItem = NSMenuItem(
                title: sleepTimer.isActive ? sleepTimer.statusLabel : String(localized: "sleep_timer.title"),
                action: nil,
                keyEquivalent: "",
            )
            sleepItem.image = NSImage(systemSymbolName: sleepTimer.isActive ? "moon.zzz.fill" : "moon", accessibilityDescription: nil)
            sleepItem.submenu = sleepTimer.buildAppKitMenu()
            menu.addItem(sleepItem)

            menu.addItem(.separator())
            addPlayerModeMenuItems(to: menu)

            isMoreMenuOpen = true
            refreshAll()
            LiquidGlassMenu.present(
                nsMenu: menu,
                relativeTo: moreBtn,
                edge: .top,
                alignTrailing: false,
                parentWindow: window,
                letPassAnchorClick: true,
            ) { [weak self] in
                self?.isMoreMenuOpen = false
                self?.refreshAll()
                self?.restoreHoverUnderCursor()
            }
            return
        }
        let menu = NSMenu()
        menu.autoenablesItems = false

        let playNext = ClosureMenuItem(title: String(localized: "track.menu.play_next")) { [weak self] in
            guard let vm = self?.playbackViewModel else { return }
            Task { await vm.addToQueue(uri: track.uri) }
        }
        playNext.image = NSImage(systemSymbolName: "text.line.first.and.arrowtriangle.forward", accessibilityDescription: nil)
        playNext.isEnabled = track.isPlayable
        menu.addItem(playNext)

        let startRadio = ClosureMenuItem(title: String(localized: "track.menu.start_radio")) { [weak self] in
            guard let self else { return }
            let vm = self.playbackViewModel
            let nav = self.navigationCoordinator
            Task {
                if let radioUri = await vm.playRadio(trackUri: track.uri),
                   let playlistId = SpotifyURI.id(from: radioUri, kind: "playlist")
                {
                    self.exitMiniPlayerIfNeeded()
                    nav.navigateToPlaylistSection(playlistId: playlistId)
                }
            }
        }
        startRadio.image = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: nil)
        startRadio.isEnabled = track.isPlayable
        menu.addItem(startRadio)

        menu.addItem(.separator())

        let isFav = session.store.isFavorite(track.id)
        let favItem = ClosureMenuItem(title: String(localized: isFav ? "track.menu.remove_from_favorites" : "track.menu.add_to_favorites")) { [weak self] in
            guard let self else { return }
            Task { await self.playbackViewModel.toggleCurrentTrackFavorite() }
        }
        favItem.image = NSImage(systemSymbolName: isFav ? "heart.slash" : "heart", accessibilityDescription: nil)
        menu.addItem(favItem)

        let addPlaylistItem = NSMenuItem(title: String(localized: "track.menu.add_to_playlist"), action: nil, keyEquivalent: "")
        addPlaylistItem.image = NSImage(systemSymbolName: "music.note.list", accessibilityDescription: nil)
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let delegate = PlaylistSubmenuDelegate(
            trackId: track.id,
            store: session.store,
            playlistService: session.playlistService,
            playbackViewModel: playbackViewModel,
            onNewPlaylist: { [weak self] in self?.presentNewPlaylistAlert(trackId: track.id) },
            onPlaylistAdded: { [weak self] in self?.showPlaylistAddedFeedback() },
        )
        submenu.delegate = delegate
        objc_setAssociatedObject(submenu, &PlaylistSubmenuDelegate.assocKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        addPlaylistItem.submenu = submenu
        menu.addItem(addPlaylistItem)

        menu.addItem(.separator())

        let goArtist = ClosureMenuItem(title: String(localized: "track.menu.go_to_artist")) { [weak self] in
            guard let self, let artistId = track.artistId else { return }
            self.exitMiniPlayerIfNeeded()
            self.navigationCoordinator.navigateToArtistSection(artistId: artistId)
        }
        goArtist.image = NSImage(systemSymbolName: "person.circle", accessibilityDescription: nil)
        goArtist.isEnabled = (track.artistId != nil)
        menu.addItem(goArtist)

        let goAlbum = ClosureMenuItem(title: String(localized: "track.menu.go_to_album")) { [weak self] in
            guard let self, let albumId = track.albumId else { return }
            self.exitMiniPlayerIfNeeded()
            self.navigationCoordinator.navigateToAlbumSection(albumId: albumId)
        }
        goAlbum.image = NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil)
        goAlbum.isEnabled = (track.albumId != nil)
        menu.addItem(goAlbum)

        menu.addItem(.separator())

        let shareURL = SpotifyURI.webURL(track.uri)
        let shareItem = ClosureMenuItem(title: String(localized: "action.share")) {
            if let shareURL { NSPasteboard.copy(shareURL) }
        }
        shareItem.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        shareItem.isEnabled = (shareURL != nil)
        menu.addItem(shareItem)

        menu.addItem(.separator())

        let sleepTimer = SleepTimerController.shared
        let sleepItem = NSMenuItem(
            title: sleepTimer.isActive ? sleepTimer.statusLabel : String(localized: "sleep_timer.title"),
            action: nil,
            keyEquivalent: "",
        )
        sleepItem.image = NSImage(systemSymbolName: sleepTimer.isActive ? "moon.zzz.fill" : "moon", accessibilityDescription: nil)
        sleepItem.submenu = sleepTimer.buildAppKitMenu()
        menu.addItem(sleepItem)

        menu.addItem(.separator())
        addPlayerModeMenuItems(to: menu)

        isMoreMenuOpen = true
        refreshAll()
        LiquidGlassMenu.present(
            nsMenu: menu,
            relativeTo: moreBtn,
            edge: .top,
            alignTrailing: false,
            parentWindow: window,
            letPassAnchorClick: true,
        ) { [weak self] in
            self?.isMoreMenuOpen = false
            self?.refreshAll()
            self?.restoreHoverUnderCursor()
        }
    }

    private func addPlayerModeMenuItems(to menu: NSMenu) {
        let isMini = windowState.isMiniPlayerMode
        let miniTitle = isMini ? String(localized: "mini_player.restore") : String(localized: "mini_player.menu")
        let miniItem = ClosureMenuItem(title: miniTitle) { [weak self] in
            self?.windowState.toggleMiniPlayerMode()
        }
        miniItem.liveID = "player.mini"
        miniItem.state = isMini ? .on : .off
        miniItem.image = NSImage(systemSymbolName: isMini ? "pip.exit" : "pip.enter", accessibilityDescription: nil)
        menu.addItem(miniItem)

        let floatingVisible = FloatingLyricsController.shared.isVisible
        let floatingItem = ClosureMenuItem(title: String(localized: "floating_lyrics.menu")) {
            FloatingLyricsController.shared.toggle()
        }
        floatingItem.liveID = "player.floating_lyrics"
        floatingItem.state = floatingVisible ? .on : .off
        floatingItem.image = NSImage(
            systemSymbolName: floatingVisible ? "captions.bubble.fill" : "captions.bubble",
            accessibilityDescription: nil,
        )
        menu.addItem(floatingItem)
    }

    private func presentDevicesMenu() {
        LiquidGlassMenu.dismiss()
        if devicesPanel != nil {
            dismissDevicesPanel(animated: true)
            return
        }
        for btn in [shuffleBtn, prevBtn, playPauseBtn, nextBtn, repeatBtn, favoriteBtn, moreBtn, sleepTimerBtn, fullscreenBtn, inspectorBtn] {
            btn.clearHover()
        }
        dismissSleepTimerPanel(animated: true)
        guard let parentWindow = window else { return }

        let host = NSHostingView(
            rootView: DevicesBarPopoverView(
                player: player,
                deviceService: session.deviceService,
                jamService: session.jamService,
                onOpenFullPage: { [weak self] in
                    self?.dismissDevicesPanel(animated: true)
                    self?.exitMiniPlayerIfNeeded()
                    self?.navigationCoordinator.selectNavigationItem(.speakers)
                },
                onOpenSettings: { [weak self] in
                    self?.dismissDevicesPanel(animated: true)
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                },
                onDismiss: { [weak self] in
                    self?.dismissDevicesPanel(animated: true)
                },
                onPreferredHeightChanged: { [weak self] nextHeight in
                    self?.updateDevicesPanelHeight(nextHeight)
                },
            ),
        )
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        let panelWidth = DevicesBarPopoverView.panelWidth
        let panelHeight = DevicesBarPopoverView.preferredHeight(
            deviceCount: player.devices.count,
            soloistIsSetUp: SoloistEngine.isSetUp,
        )
        let panelSize = NSSize(width: panelWidth, height: panelHeight)

        let btnInWindow = speakersBtn.convert(speakersBtn.bounds, to: nil)
        let btnScreen = parentWindow.convertToScreen(btnInWindow)
        let barInWindow = pillShadowView.convert(pillShadowView.bounds, to: nil)
        let barScreen = parentWindow.convertToScreen(barInWindow)

        var originX = (btnScreen.midX - panelSize.width * 0.5).rounded()
        var originY = (max(btnScreen.maxY, barScreen.maxY) + 12).rounded()

        let clampFrame = (parentWindow.screen?.visibleFrame ?? parentWindow.frame).insetBy(dx: 12, dy: 12)
        if originY + panelSize.height > clampFrame.maxY, barScreen.minY - 12 - panelSize.height >= clampFrame.minY {
            originY = (barScreen.minY - 12 - panelSize.height).rounded()
        }
        originX = max(clampFrame.minX, min(originX, clampFrame.maxX - panelSize.width))
        originY = max(clampFrame.minY, min(originY, clampFrame.maxY - panelSize.height))

        let targetFrame = NSRect(origin: NSPoint(x: originX, y: originY), size: panelSize)
        let startFrame = targetFrame.offsetBy(dx: 0, dy: -8)

        let isDark = (effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
        let panel = NSPanel(
            contentRect: startFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.transient, .moveToActiveSpace]

        let root = NSView(frame: NSRect(origin: .zero, size: panelSize))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor

        let corner: CGFloat = 22
        let bgView: NSView
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView(frame: root.bounds)
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = corner
            glass.appearance = panel.appearance
            glass.autoresizingMask = [.width, .height]
            bgView = glass
        } else {
            let vev = NSVisualEffectView(frame: root.bounds)
            vev.material = .hudWindow
            vev.blendingMode = .behindWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.cornerRadius = corner
            vev.layer?.cornerCurve = .continuous
            vev.layer?.masksToBounds = true
            vev.autoresizingMask = [.width, .height]
            bgView = vev
        }
        root.addSubview(bgView)

        let clipView = NSView(frame: root.bounds)
        clipView.wantsLayer = true
        clipView.layer?.backgroundColor = NSColor.clear.cgColor
        clipView.layer?.cornerRadius = corner
        clipView.layer?.cornerCurve = .continuous
        clipView.layer?.masksToBounds = true
        clipView.autoresizingMask = [.width, .height]
        root.addSubview(clipView)

        host.frame = clipView.bounds
        host.autoresizingMask = [.width, .height]
        clipView.addSubview(host)

        panel.contentView = root
        panel.alphaValue = 0
        parentWindow.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        devicesPanel = panel
        refreshAll()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(targetFrame, display: true)
        }

        devicesLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let panel = self.devicesPanel else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { // Escape
                    self.dismissDevicesPanel(animated: true)
                    return nil
                }
                return event
            }
            if event.window === panel {
                return event
            }
            let locInBtn = self.speakersBtn.convert(event.locationInWindow, from: nil)
            if event.window === self.window, self.speakersBtn.bounds.contains(locInBtn) {
                return event
            }
            self.dismissDevicesPanel(animated: true)
            return event
        }
        devicesOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.dismissDevicesPanel(animated: true)
            }
        }
    }

    private func dismissDevicesPanel(animated: Bool) {
        if let devicesLocalMonitor {
            NSEvent.removeMonitor(devicesLocalMonitor)
            self.devicesLocalMonitor = nil
        }
        if let devicesOutsideMonitor {
            NSEvent.removeMonitor(devicesOutsideMonitor)
            self.devicesOutsideMonitor = nil
        }
        guard let panel = devicesPanel else { return }
        devicesPanel = nil
        refreshAll()
        restoreHoverUnderCursor()
        let parent = panel.parent
        if animated {
            let exitFrame = panel.frame.offsetBy(dx: 0, dy: -6)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
                panel.animator().setFrame(exitFrame, display: true)
            }, completionHandler: {
                MainActor.assumeIsolated {
                    parent?.removeChildWindow(panel)
                    panel.orderOut(nil)
                }
            })
        } else {
            parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    private func updateDevicesPanelHeight(_ nextHeight: CGFloat) {
        guard let panel = devicesPanel, let parentWindow = window else { return }
        let clampedH = ceil(nextHeight)
        guard abs(panel.frame.height - clampedH) > 0.5 else { return }
        let clampFrame = (parentWindow.screen?.visibleFrame ?? parentWindow.frame).insetBy(dx: 12, dy: 12)
        let originY = max(clampFrame.minY, min(panel.frame.minY, clampFrame.maxY - clampedH))
        let targetFrame = NSRect(x: panel.frame.minX, y: originY, width: panel.frame.width, height: clampedH)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.30
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
        }
    }

    private func presentSleepTimerMenu() {
        LiquidGlassMenu.dismiss()
        if sleepTimerPanel != nil {
            dismissSleepTimerPanel(animated: true)
            return
        }
        for btn in [shuffleBtn, prevBtn, playPauseBtn, nextBtn, repeatBtn, favoriteBtn, moreBtn, speakersBtn, fullscreenBtn, inspectorBtn] {
            btn.clearHover()
        }
        dismissDevicesPanel(animated: true)
        guard let parentWindow = window else { return }

        let panelSize = NSSize(width: 268, height: 186)
        let btnInWindow = sleepTimerBtn.convert(sleepTimerBtn.bounds, to: nil)
        let btnScreen = parentWindow.convertToScreen(btnInWindow)
        let barInWindow = pillShadowView.convert(pillShadowView.bounds, to: nil)
        let barScreen = parentWindow.convertToScreen(barInWindow)

        var originX = (btnScreen.midX - panelSize.width * 0.5).rounded()
        var originY = (max(btnScreen.maxY, barScreen.maxY) + 12).rounded()

        let clampFrame = (parentWindow.screen?.visibleFrame ?? parentWindow.frame).insetBy(dx: 12, dy: 12)
        if originY + panelSize.height > clampFrame.maxY, barScreen.minY - 12 - panelSize.height >= clampFrame.minY {
            originY = (barScreen.minY - 12 - panelSize.height).rounded()
        }
        originX = max(clampFrame.minX, min(originX, clampFrame.maxX - panelSize.width))
        originY = max(clampFrame.minY, min(originY, clampFrame.maxY - panelSize.height))

        let targetFrame = NSRect(origin: NSPoint(x: originX, y: originY), size: panelSize)
        let startFrame = targetFrame.offsetBy(dx: 0, dy: -8)

        let isDark = (effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
        let panel = NSPanel(
            contentRect: startFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.transient, .moveToActiveSpace]

        let root = NSView(frame: NSRect(origin: .zero, size: panelSize))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor

        let corner: CGFloat = 22
        let bgView: NSView
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView(frame: root.bounds)
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = corner
            glass.appearance = panel.appearance
            glass.autoresizingMask = [.width, .height]
            bgView = glass
        } else {
            let vev = NSVisualEffectView(frame: root.bounds)
            vev.material = .hudWindow
            vev.blendingMode = .behindWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.cornerRadius = corner
            vev.layer?.cornerCurve = .continuous
            vev.layer?.masksToBounds = true
            vev.autoresizingMask = [.width, .height]
            bgView = vev
        }
        root.addSubview(bgView)

        let host = NSHostingView(
            rootView: SleepTimerBarPopoverView(
                sleepTimer: SleepTimerController.shared,
                onDismiss: { [weak self] in
                    self?.dismissSleepTimerPanel(animated: true)
                },
            ),
        )
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.frame = root.bounds
        host.autoresizingMask = [.width, .height]
        root.addSubview(host)

        panel.contentView = root
        panel.alphaValue = 0
        parentWindow.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        sleepTimerPanel = panel
        refreshAll()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(targetFrame, display: true)
        }

        sleepTimerLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let panel = self.sleepTimerPanel else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { // Escape
                    self.dismissSleepTimerPanel(animated: true)
                    return nil
                }
                return event
            }
            if event.window === panel {
                return event
            }
            let locInBtn = self.sleepTimerBtn.convert(event.locationInWindow, from: nil)
            if event.window === self.window, self.sleepTimerBtn.bounds.contains(locInBtn) {
                return event
            }
            self.dismissSleepTimerPanel(animated: true)
            return event
        }
        sleepTimerOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.dismissSleepTimerPanel(animated: true)
            }
        }
    }

    private func dismissSleepTimerPanel(animated: Bool) {
        if let sleepTimerLocalMonitor {
            NSEvent.removeMonitor(sleepTimerLocalMonitor)
            self.sleepTimerLocalMonitor = nil
        }
        if let sleepTimerOutsideMonitor {
            NSEvent.removeMonitor(sleepTimerOutsideMonitor)
            self.sleepTimerOutsideMonitor = nil
        }
        guard let panel = sleepTimerPanel else { return }
        sleepTimerPanel = nil
        refreshAll()
        restoreHoverUnderCursor()
        let parent = panel.parent
        if animated {
            let exitFrame = panel.frame.offsetBy(dx: 0, dy: -6)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
                panel.animator().setFrame(exitFrame, display: true)
            }, completionHandler: {
                MainActor.assumeIsolated {
                    parent?.removeChildWindow(panel)
                    panel.orderOut(nil)
                }
            })
        } else {
            parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    private func presentNewPlaylistAlert(trackId: String) {
        let service = session.playlistService
        let vm = playbackViewModel
        GlidifyDialogCenter.shared.presentNewPlaylist { [weak self] name in
            Task { @MainActor [weak self] in
                do {
                    let created = try await service.createPlaylist(name: name)
                    try await service.addTracksToPlaylist(playlistId: created.id, trackIds: [trackId])
                    self?.showPlaylistAddedFeedback()
                } catch {
                    vm.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func showPlaylistAddedFeedback() {
        showPlaylistAddedSuccess = true
        refreshAll()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.showPlaylistAddedSuccess = false
            self?.refreshAll()
        }
    }

    private func showErrorPopover(_ text: String) {
        if errorPopover == nil {
            let pop = NSPopover()
            pop.behavior = .transient
            let vc = NSViewController()
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 12)
            label.frame = NSRect(x: 12, y: 12, width: 280, height: 60)
            let size = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 280, height: 400)) ?? NSSize(width: 280, height: 40)
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 304, height: ceil(size.height) + 24))
            label.frame = NSRect(x: 12, y: 12, width: 280, height: ceil(size.height))
            container.addSubview(label)
            vc.view = container
            pop.contentViewController = vc
            errorPopover = pop
        }
        if errorPopover?.isShown != true {
            errorPopover?.show(relativeTo: errorLabel.bounds, of: errorLabel, preferredEdge: .minY)
        }
    }

    private func dismissErrorPopover() {
        errorPopover?.performClose(nil)
        errorPopover = nil
    }
}

// MARK: - Helper AppKit Controls

/// Pure CALayer dock-magnify icon button matching SwiftUI `BarControlButtonStyle` +
/// `DockMagnifyModifier` 1:1. Uses plain CALayers (NOT NSViewBackingLayer) because macOS 27
/// resets `NSView.layer.transform` back to identity on RunLoop layout flushes.
@MainActor
@Observable
private final class DockMorphSymbolModel {
    var symbolName = "play.fill"
    var pointSize: CGFloat = 23
    var weight: Font.Weight = .semibold
    var tint: Color = .primary
    var isEnabled = true
    var isPlayPause = false
    var isPlaying = false
}

private struct DockMorphSymbolContent: View {
    let model: DockMorphSymbolModel

    var body: some View {
        Group {
            if model.isPlayPause {
                PlayPauseMorphIcon(
                    isPlaying: model.isPlaying,
                    size: model.pointSize,
                    color: model.tint,
                )
            } else if model.symbolName == "repeat" || model.symbolName == "repeat.1" {
                ZStack {
                    Image(systemName: "repeat")
                        .font(.system(size: model.pointSize, weight: model.weight))
                        .opacity(model.symbolName == "repeat" ? 1 : 0)
                    Image(systemName: "repeat.1")
                        .font(.system(size: model.pointSize, weight: model.weight))
                        .opacity(model.symbolName == "repeat.1" ? 1 : 0)
                }
                .foregroundStyle(model.tint)
                .animation(.easeInOut(duration: 0.18), value: model.symbolName)
            } else {
                Image(systemName: model.symbolName)
                    .font(.system(size: model.pointSize, weight: model.weight))
                    .foregroundStyle(model.tint)
            }
        }
        .opacity(model.isEnabled ? 1.0 : 0.35)
        .animation(.easeInOut(duration: 0.20), value: model.weight)
        .animation(.easeInOut(duration: 0.20), value: model.tint)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private final class PassThroughSymbolHostView: NSHostingView<DockMorphSymbolContent> {
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

private final class JamCountBadgeView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var isShown = false
    private var lastCount = 0
    private var isHovered = false
    private var isPressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.labelColor.cgColor
        layer?.cornerRadius = 7.5
        layer?.borderWidth = 0
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.22
        layer?.shadowRadius = 2.5
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        alphaValue = 0

        label.font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold)
        label.textColor = .controlBackgroundColor
        label.alignment = .center
        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.drawsBackground = false
        addSubview(label)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height * 0.5
        label.frame = NSRect(x: 0, y: (bounds.height - 11) * 0.5, width: bounds.width, height: 11)
        if let layer {
            layer.position = CGPoint(x: frame.midX, y: frame.midY)
        }
    }

    func setInteraction(hovered: Bool, pressed: Bool) {
        guard isHovered != hovered || isPressed != pressed else { return }
        isHovered = hovered
        isPressed = pressed
        guard isShown, let layer else { return }
        let target: CATransform3D = if pressed {
            CATransform3DScale(CATransform3DMakeTranslation(-1.0, 1.0, 0), 0.88, 0.88, 1.0)
        } else if hovered {
            CATransform3DScale(CATransform3DMakeTranslation(1.2, -1.2, 0), 1.08, 1.08, 1.0)
        } else {
            CATransform3DIdentity
        }
        let current = layer.presentation()?.transform ?? layer.transform
        layer.transform = target
        if pressed {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = current
            anim.toValue = target
            anim.duration = 0.09
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(anim, forKey: "jamBadgeInteraction")
        } else {
            let anim = MotionTokens.caSpring(MotionTokens.hoverSpec, keyPath: "transform")
            anim.fromValue = current
            anim.toValue = target
            layer.add(anim, forKey: "jamBadgeInteraction")
        }
    }

    func setVisible(_ visible: Bool, count: Int, background: NSColor, foreground: NSColor) {
        let clamped = max(1, count)
        let text = clamped > 9 ? "9+" : "\(clamped)"
        let countChanged = (lastCount != clamped)
        lastCount = clamped

        layer?.backgroundColor = background.cgColor
        label.textColor = foreground
        LowercaseUI.setText(label, text)

        guard let layer else {
            isHidden = !visible
            alphaValue = visible ? 1 : 0
            return
        }

        if visible && !isShown {
            isShown = true
            isHidden = false
            layer.removeAllAnimations()
            alphaValue = 1
            let scale = MotionTokens.caSpring(MotionTokens.pillSpec, keyPath: "transform.scale")
            scale.fromValue = 0.35
            scale.toValue = 1.0
            layer.transform = CATransform3DIdentity
            layer.add(scale, forKey: "jamBadgePopIn")
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 0.16
            layer.opacity = 1.0
            layer.add(fade, forKey: "jamBadgeFadeIn")
        } else if !visible && isShown {
            isShown = false
            layer.removeAllAnimations()
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, !self.isShown else { return }
                self.isHidden = true
            }
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.0
            scale.toValue = 0.4
            scale.duration = 0.15
            scale.timingFunction = MotionTokens.timingEaseOut
            layer.add(scale, forKey: "jamBadgePopOut")
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1.0
            fade.toValue = 0.0
            fade.duration = 0.15
            layer.opacity = 0.0
            layer.add(fade, forKey: "jamBadgeFadeOut")
            CATransaction.commit()
        } else if visible && countChanged {
            let bounce = MotionTokens.caSpring(MotionTokens.pressSpec, keyPath: "transform.scale")
            bounce.fromValue = 1.24
            bounce.toValue = 1.0
            layer.transform = CATransform3DIdentity
            layer.add(bounce, forKey: "jamBadgeBounce")
        }
    }
}

private final class DockIconButton: NSView {
    private static let cgImageCache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.countLimit = 256
        SmartCacheManager.shared.registerMemoryTrimHandler {
            c.removeAllObjects()
        }
        return c
    }()

    private let useSymbolMorph: Bool
    private let scaleLayer = CALayer()
    private let bgLayer = CALayer()
    private let iconLayer = CALayer()
    private var morphModel: DockMorphSymbolModel?
    private var morphHostView: PassThroughSymbolHostView?
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    private var isActive = false
    private var isControlEnabled = true
    private var accentColor: NSColor = .controlAccentColor
    private var lastSymKey = ""
    private var lastSymbolID: ObjectIdentifier?
    private var lastSymbol: NSImage?
    private var lastMorphSymbolName: String?
    private var lastPointSize: CGFloat = 0
    private var lastWeight: NSFont.Weight = .regular
    private var lastTint: NSColor = .labelColor
    private var lastRenderedScale: CGFloat = 0
    private var lastBounceToken = 0
    var onClick: (() -> Void)?
    var onHoverStateChanged: ((Bool) -> Void)?
    var onPressStateChanged: ((Bool) -> Void)?

    init(size: CGFloat, useSymbolMorph: Bool = false) {
        self.useSymbolMorph = useSymbolMorph
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layer?.masksToBounds = false

        scaleLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        scaleLayer.masksToBounds = false
        layer?.addSublayer(scaleLayer)

        bgLayer.cornerRadius = size * 0.5
        bgLayer.backgroundColor = NSColor.clear.cgColor
        bgLayer.borderWidth = 0.75
        bgLayer.borderColor = NSColor.clear.cgColor
        scaleLayer.addSublayer(bgLayer)

        if useSymbolMorph {
            iconLayer.isHidden = true
            let model = DockMorphSymbolModel()
            let host = PassThroughSymbolHostView(rootView: DockMorphSymbolContent(model: model))
            host.sizingOptions = []
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.layer?.masksToBounds = false
            host.frame = bounds
            addSubview(host)
            morphModel = model
            morphHostView = host
        } else {
            iconLayer.contentsGravity = .center
            iconLayer.contentsScale = 2.0
            scaleLayer.addSublayer(iconLayer)
        }
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 2.0
        if lastPointSize > 0, abs(scale - lastRenderedScale) > 0.01 {
            refreshSymbolForCurrentScale()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshSymbolForCurrentScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        lastSymKey = ""
        refreshSymbolForCurrentScale()
        updateVisualState(animated: false)
    }

    private func refreshSymbolForCurrentScale() {
        guard lastPointSize > 0 else {
            iconLayer.contentsScale = window?.backingScaleFactor ?? 2.0
            lastSymKey = ""
            return
        }
        renderSymbol(
            symbol: lastSymbol,
            pointSize: lastPointSize,
            weight: lastWeight,
            tint: lastTint,
            scale: window?.backingScaleFactor ?? 2.0,
            animateSymbolTransition: false,
        )
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scaleLayer.bounds = bounds
        scaleLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        bgLayer.frame = scaleLayer.bounds
        bgLayer.cornerRadius = min(bounds.width, bounds.height) * 0.5
        iconLayer.frame = scaleLayer.bounds
        if let morphHostView {
            if morphHostView.frame != bounds {
                morphHostView.frame = bounds
            }
            morphHostView.layer?.transform = centeredMorphTransform()
        } else if lastPointSize > 0, abs(scale - lastRenderedScale) > 0.01 {
            refreshSymbolForCurrentScale()
        }
        scaleLayer.transform = targetTransform()
        CATransaction.commit()
    }

    private func targetTransform() -> CATransform3D {
        // Pure centered scaling (dy = 0) on morphing transport symbols eliminates vertical shift on click.
        let scale: CGFloat = useSymbolMorph
            ? (isPressed ? 0.95 : (isHovered ? 1.06 : 1.0))
            : (isPressed ? 0.88 : (isHovered ? 1.15 : 1.0))
        let dy: CGFloat = (!useSymbolMorph && isHovered && !isPressed) ? 1.5 : 0.0
        guard scale != 1.0 || dy != 0.0 else { return CATransform3DIdentity }
        var t = CATransform3DMakeTranslation(0, dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return t
    }

    private func centeredMorphTransform() -> CATransform3D {
        guard let host = morphHostView else { return CATransform3DIdentity }
        let scale: CGFloat = isPressed ? 0.95 : (isHovered ? 1.06 : 1.0)
        guard scale != 1.0 else { return CATransform3DIdentity }
        let cx = host.bounds.midX
        let cy = host.bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    private static func swiftUIWeight(from weight: NSFont.Weight) -> Font.Weight {
        switch weight {
        case .bold: .bold
        case .semibold: .semibold
        case .medium: .medium
        default: .regular
        }
    }

    func configure(
        symbol: NSImage?,
        symbolName: String? = nil,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        tint: NSColor,
        isActive: Bool,
        accentColor: NSColor,
        isEnabled: Bool,
        animateSymbolTransition: Bool = false,
        opticalOffsetX _: CGFloat = 0,
        bounceToken: Int = 0,
        bounceIsPositive: Bool = true,
    ) {
        let wasActive = self.isActive
        self.isActive = isActive
        self.accentColor = accentColor
        isControlEnabled = isEnabled
        lastSymbol = symbol
        lastPointSize = pointSize
        lastWeight = weight
        lastTint = tint

        if useSymbolMorph, let model = morphModel {
            let resolvedName = symbolName ?? lastMorphSymbolName ?? "play.fill"
            let isPP = (resolvedName == "play.fill" || resolvedName == "pause.fill")
            if model.isPlayPause != isPP {
                model.isPlayPause = isPP
            }
            if isPP {
                let targetPlaying = (resolvedName == "pause.fill")
                if model.isPlaying != targetPlaying {
                    model.isPlaying = targetPlaying
                }
            }
            if abs(model.pointSize - pointSize) > 0.01 {
                model.pointSize = pointSize
            }
            let mappedWeight = Self.swiftUIWeight(from: weight)
            if model.weight != mappedWeight {
                model.weight = mappedWeight
            }
            let mappedTint = Color(nsColor: tint)
            if model.tint != mappedTint {
                model.tint = mappedTint
            }
            if model.isEnabled != isEnabled {
                model.isEnabled = isEnabled
            }
            if model.symbolName != resolvedName {
                model.symbolName = resolvedName
            }
            lastMorphSymbolName = resolvedName
        } else {
            renderSymbol(
                symbol: symbol,
                pointSize: pointSize,
                weight: weight,
                tint: tint,
                scale: window?.backingScaleFactor ?? 2.0,
                animateSymbolTransition: animateSymbolTransition,
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            iconLayer.opacity = isEnabled ? 1.0 : 0.35
            CATransaction.commit()
            if bounceToken != lastBounceToken {
                lastBounceToken = bounceToken
                iconLayer.glidifyAddFavoriteBounce(isFavorited: bounceIsPositive)
            }
        }

        if !isHovered && !isPressed && (wasActive != isActive || window == nil) {
            updateVisualState(animated: window != nil)
        }
    }

    private func renderSymbol(
        symbol: NSImage?,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        tint: NSColor,
        scale: CGFloat,
        animateSymbolTransition: Bool,
    ) {
        var resolvedTint = tint
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedTint = tint.usingColorSpace(.sRGB) ?? tint
        }
        let tintRGB = resolvedTint
        let tintHex = String(
            format: "%02x%02x%02x%02x",
            Int((tintRGB.redComponent * 255).rounded()),
            Int((tintRGB.greenComponent * 255).rounded()),
            Int((tintRGB.blueComponent * 255).rounded()),
            Int((tintRGB.alphaComponent * 255).rounded()),
        )
        let symbolID = symbol.map(ObjectIdentifier.init)
        let symbolChanged = animateSymbolTransition && lastSymbolID != nil && lastSymbolID != symbolID
        let key = "\(symbolID.map(String.init(describing:)) ?? "nil")-\(Int((pointSize * 2).rounded()))-\(weight.rawValue)-\(tintHex)-\(Int((scale * 100).rounded()))"
        guard key != lastSymKey else { return }
        lastSymKey = key
        lastSymbolID = symbolID
        lastRenderedScale = scale

        let prev = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(prev) }
        iconLayer.contentsScale = scale
        if symbolChanged {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            iconLayer.add(fade, forKey: "symbolFade")
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let pop = CASpringAnimation(keyPath: "transform.scale")
                pop.fromValue = 0.72
                pop.toValue = 1.0
                pop.mass = 1.0
                pop.stiffness = 480
                pop.damping = 28
                pop.duration = pop.settlingDuration
                iconLayer.add(pop, forKey: "symbolPop")
            }
        }
        if let hit = Self.cgImageCache.object(forKey: key as NSString) {
            iconLayer.contents = hit
        } else if let symbol {
            let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
                .applying(NSImage.SymbolConfiguration(paletteColors: [resolvedTint]))
            if let img = symbol.withSymbolConfiguration(cfg) {
                var proposed = NSRect(origin: .zero, size: img.size)
                var renderedCG: CGImage?
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    renderedCG = img.cgImage(forProposedRect: &proposed, context: nil, hints: [
                        .ctm: NSAffineTransform(transform: AffineTransform(scale: scale)),
                    ])
                }
                if let cg = renderedCG {
                    Self.cgImageCache.setObject(cg, forKey: key as NSString)
                    iconLayer.contents = cg
                } else {
                    iconLayer.contents = img
                }
            }
        } else {
            iconLayer.contents = nil
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        guard isControlEnabled else { return }
        isHovered = true
        onHoverStateChanged?(true)
        updateVisualState(animated: true)
    }

    override func mouseExited(with _: NSEvent) {
        clearHover()
    }

    override func mouseDown(with _: NSEvent) {
        guard isControlEnabled else { return }
        isPressed = true
        onPressStateChanged?(true)
        updateVisualState(animated: true)
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        onPressStateChanged?(false)
        if !inside {
            isHovered = false
            onHoverStateChanged?(false)
        }
        updateVisualState(animated: true)
        if wasPressed, inside, isControlEnabled {
            onClick?()
        }
    }

    func forceHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateVisualState(animated: true)
    }

    func clearHover() {
        guard isHovered || isPressed else {
            // Guarantee no stale animated gray fill remains after dropped mouseExited events.
            let restingBg = (isActive ? accentColor.withAlphaComponent(0.14) : .clear).cgColor
            if bgLayer.backgroundColor != restingBg || bgLayer.animation(forKey: "bgColor") != nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                bgLayer.removeAnimation(forKey: "bgColor")
                bgLayer.backgroundColor = restingBg
                CATransaction.commit()
            }
            return
        }
        isHovered = false
        isPressed = false
        onPressStateChanged?(false)
        onHoverStateChanged?(false)
        updateVisualState(animated: true)
    }

    private func updateVisualState(animated: Bool) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var targetBg: CGColor = NSColor.clear.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg: NSColor = if isPressed {
                NSColor.labelColor.withAlphaComponent(0.18)
            } else if isHovered {
                isActive ? accentColor.withAlphaComponent(isDark ? 0.30 : 0.22) : NSColor.labelColor.withAlphaComponent(0.10)
            } else if isActive {
                accentColor.withAlphaComponent(isDark ? 0.24 : 0.16)
            } else {
                .clear
            }
            targetBg = bg.cgColor
        }
        let targetBorder = NSColor.clear.cgColor
        let t = targetTransform()

        if animated {
            let fromBg = bgLayer.presentation()?.backgroundColor ?? bgLayer.backgroundColor ?? NSColor.clear.cgColor
            let fromBorder = bgLayer.presentation()?.borderColor ?? bgLayer.borderColor ?? NSColor.clear.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bgLayer.removeAnimation(forKey: "bgColor")
            bgLayer.removeAnimation(forKey: "bgBorder")
            bgLayer.backgroundColor = targetBg
            bgLayer.borderColor = targetBorder
            CATransaction.commit()
            let bgAnim = CABasicAnimation(keyPath: "backgroundColor")
            bgAnim.fromValue = fromBg
            bgAnim.toValue = targetBg
            bgAnim.duration = isPressed ? 0.09 : 0.20
            bgAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bgLayer.add(bgAnim, forKey: "bgColor")

            let borderAnim = CABasicAnimation(keyPath: "borderColor")
            borderAnim.fromValue = fromBorder
            borderAnim.toValue = targetBorder
            borderAnim.duration = isPressed ? 0.09 : 0.20
            borderAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bgLayer.add(borderAnim, forKey: "bgBorder")

            // Calm press/release curve on morphing symbols so shrink/expand doesn't fight the symbol transition.
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = scaleLayer.presentation()?.transform ?? scaleLayer.transform
            spring.toValue = t
            spring.mass = 1
            spring.stiffness = useSymbolMorph ? MotionTokens.pillSpec.stiffness : MotionTokens.hoverSpec.stiffness
            spring.damping = useSymbolMorph ? MotionTokens.pillSpec.damping : MotionTokens.hoverSpec.damping
            spring.duration = spring.settlingDuration
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scaleLayer.transform = t
            CATransaction.commit()
            scaleLayer.add(spring, forKey: "dockLift")
            if let host = morphHostView {
                let mt = centeredMorphTransform()
                let mSpring = CASpringAnimation(keyPath: "transform")
                mSpring.fromValue = host.layer?.presentation()?.transform ?? host.layer?.transform ?? mt
                mSpring.toValue = mt
                mSpring.mass = 1
                mSpring.stiffness = MotionTokens.pillSpec.stiffness
                mSpring.damping = MotionTokens.pillSpec.damping
                mSpring.duration = mSpring.settlingDuration
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.layer?.transform = mt
                CATransaction.commit()
                host.layer?.add(mSpring, forKey: "morphDockLift")
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bgLayer.removeAnimation(forKey: "bgColor")
            bgLayer.removeAnimation(forKey: "bgBorder")
            bgLayer.backgroundColor = targetBg
            bgLayer.borderColor = targetBorder
            scaleLayer.transform = t
            morphHostView?.layer?.transform = centeredMorphTransform()
            CATransaction.commit()
        }
    }
}

/// Pure CALayer artwork button matching SwiftUI NowPlayingBarView artwork hover 1:1.
private final class DockArtworkButton: NSView {
    private let artLayer = CALayer()
    private let outgoingImageLayer = CALayer()
    private let imageLayer = CALayer()
    private let overlayLayer = CALayer()
    private let overlayIconLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var lastOverlayScale: CGFloat = 0
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        artLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        artLayer.cornerRadius = 6
        artLayer.cornerCurve = .continuous
        artLayer.masksToBounds = true
        layer?.addSublayer(artLayer)

        outgoingImageLayer.contentsGravity = .resizeAspectFill
        outgoingImageLayer.opacity = 0
        artLayer.addSublayer(outgoingImageLayer)

        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        artLayer.addSublayer(imageLayer)

        overlayLayer.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        overlayLayer.cornerRadius = 6
        overlayLayer.cornerCurve = .continuous
        overlayLayer.opacity = 0
        artLayer.addSublayer(overlayLayer)

        overlayIconLayer.contentsGravity = .center
        overlayLayer.addSublayer(overlayIconLayer)
        refreshOverlayIcon(scale: 2.0)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let s = window?.backingScaleFactor ?? 2.0
        if abs(s - lastOverlayScale) > 0.01 {
            refreshOverlayIcon(scale: s)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshOverlayIcon(scale: window?.backingScaleFactor ?? 2.0)
    }

    private func refreshOverlayIcon(scale: CGFloat) {
        let prev = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(prev) }
        lastOverlayScale = scale
        overlayIconLayer.contentsScale = scale
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let img = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        {
            var r = NSRect(origin: .zero, size: img.size)
            overlayIconLayer.contents = img.cgImage(forProposedRect: &r, context: nil, hints: [
                .ctm: NSAffineTransform(transform: AffineTransform(scale: scale)),
            ]) ?? img
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let s = window?.backingScaleFactor ?? 2.0
        artLayer.bounds = bounds
        artLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        outgoingImageLayer.frame = artLayer.bounds
        imageLayer.bounds = artLayer.bounds
        imageLayer.position = CGPoint(x: artLayer.bounds.midX, y: artLayer.bounds.midY)
        overlayLayer.frame = artLayer.bounds
        overlayIconLayer.frame = overlayLayer.bounds
        if abs(s - lastOverlayScale) > 0.01 {
            refreshOverlayIcon(scale: s)
        } else {
            overlayIconLayer.contentsScale = s
        }
        artLayer.transform = targetTransform()
        CATransaction.commit()
    }

    private func targetTransform() -> CATransform3D {
        let scale: CGFloat = isHovered ? 1.1 : 1.0
        let dy: CGFloat = isHovered ? 2.0 : 0.0
        guard scale != 1.0 || dy != 0.0 else { return CATransform3DIdentity }
        var t = CATransform3DMakeTranslation(0, dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return t
    }

    func setImage(_ image: NSImage?, animated: Bool = false) {
        let nextContents: Any?
        if let image {
            var r = NSRect(origin: .zero, size: image.size)
            nextContents = image.cgImage(forProposedRect: &r, context: nil, hints: nil) ?? image
        } else {
            nextContents = nil
        }

        let prevContents = imageLayer.contents
        if animated, prevContents != nil {
            let ease = CAMediaTimingFunction(name: .easeInEaseOut)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outgoingImageLayer.removeAllAnimations()
            imageLayer.removeAllAnimations()
            outgoingImageLayer.contents = prevContents
            outgoingImageLayer.opacity = 1
            imageLayer.contents = nextContents
            imageLayer.opacity = 1
            imageLayer.transform = CATransform3DIdentity
            CATransaction.commit()

            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1.0
            fadeOut.toValue = 0.0
            fadeOut.duration = 0.36
            fadeOut.timingFunction = ease
            outgoingImageLayer.opacity = 0
            outgoingImageLayer.add(fadeOut, forKey: "artOut")

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = 0.38
            fadeIn.timingFunction = ease
            imageLayer.add(fadeIn, forKey: "artIn")

            let scaleIn = CABasicAnimation(keyPath: "transform.scale")
            scaleIn.fromValue = 0.95
            scaleIn.toValue = 1.0
            scaleIn.duration = 0.40
            scaleIn.timingFunction = ease
            imageLayer.add(scaleIn, forKey: "artScaleIn")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outgoingImageLayer.removeAllAnimations()
            imageLayer.removeAllAnimations()
            outgoingImageLayer.contents = nil
            outgoingImageLayer.opacity = 0
            imageLayer.contents = nextContents
            imageLayer.opacity = 1
            imageLayer.transform = CATransform3DIdentity
            CATransaction.commit()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        applyHover()
    }

    override func mouseExited(with _: NSEvent) {
        clearHover()
    }

    func clearHover() {
        guard isHovered else { return }
        isHovered = false
        applyHover()
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    private func applyHover() {
        let t = targetTransform()
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.16)
        overlayLayer.opacity = isHovered ? 1.0 : 0.0
        CATransaction.commit()

        // Unified hover curve matching SwiftUI MotionTokens.hover.
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = artLayer.presentation()?.transform ?? artLayer.transform
        spring.toValue = t
        spring.mass = 1
        spring.stiffness = MotionTokens.hoverSpec.stiffness
        spring.damping = MotionTokens.hoverSpec.damping
        spring.duration = spring.settlingDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artLayer.transform = t
        CATransaction.commit()
        artLayer.add(spring, forKey: "artLift")
    }
}

/// Hosts a single native SwiftUI `Slider` leaf view so macOS 26/27 Tahoe renders its real
/// Liquid Glass thumb/knob and accent-tinted (white) track without dragging any bar chrome
/// or `TimelineView` into SwiftUI.
@MainActor
final class NativeLiquidGlassSliderHost: NSView {
    @MainActor
    @Observable
    final class Model {
        var minValue: Double = 0
        var maxValue: Double = 100
        var value: Double = 0
        var accent: Color = .white
        var isEnabled = true
    }

    private let model = Model()
    private let controlSize: ControlSize
    private let host: NSHostingView<AnyView>
    private let trackClickOverlay = TrackClickGlideOverlay()
    private var trackingArea: NSTrackingArea?
    var glidesOnTrackClick = false
    var onHoverChanged: ((Bool) -> Void)?
    var onEditingChanged: ((Bool) -> Void)?
    var onValueChanged: ((Double) -> Void)?
    var onTrackClick: ((Double) -> Void)?

    init(controlSize: ControlSize) {
        self.controlSize = controlSize
        host = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.masksToBounds = false
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.rootView = AnyView(
            SliderHostView(
                model: model,
                controlSize: controlSize,
                onEditingChanged: { [weak self] in self?.onEditingChanged?($0) },
                onValueChanged: { [weak self] in self?.onValueChanged?($0) },
            ),
        )
        addSubview(host)
        trackClickOverlay.owner = self
        addSubview(trackClickOverlay)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        if host.frame != bounds {
            host.frame = bounds
        }
        if trackClickOverlay.frame != bounds {
            trackClickOverlay.frame = bounds
        }
    }

    private var knobInset: CGFloat {
        switch controlSize {
        case .mini: 6
        case .small: 8
        default: 9
        }
    }

    fileprivate func value(forLocalX x: CGFloat) -> Double {
        let pad = knobInset
        let span = max(1, bounds.width - pad * 2)
        let frac = min(1, max(0, Double((x - pad) / span)))
        let upper = max(model.minValue + 1, model.maxValue)
        return model.minValue + (upper - model.minValue) * frac
    }

    fileprivate func thumbCenterX() -> CGFloat {
        let pad = knobInset
        let span = max(1, bounds.width - pad * 2)
        let upper = max(model.minValue + 1, model.maxValue)
        let frac = min(1, max(0, (model.value - model.minValue) / (upper - model.minValue)))
        return pad + span * CGFloat(frac)
    }

    fileprivate func shouldInterceptTrackClick(localPoint: NSPoint) -> Bool {
        guard glidesOnTrackClick, model.isEnabled, onTrackClick != nil else { return false }
        guard bounds.contains(localPoint) else { return false }
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown else { return false }
        return abs(localPoint.x - thumbCenterX()) > 12
    }

    private final class TrackClickGlideOverlay: NSView {
        weak var owner: NativeLiquidGlassSliderHost?
        private var downX: CGFloat = 0
        private var didStartDrag = false

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let owner else { return nil }
            let local = superview.map { convert(point, from: $0) } ?? point
            return owner.shouldInterceptTrackClick(localPoint: local) ? self : nil
        }

        override func mouseDown(with event: NSEvent) {
            guard let owner, owner.model.isEnabled else { return }
            let local = convert(event.locationInWindow, from: nil)
            downX = local.x
            didStartDrag = false
            let target = owner.value(forLocalX: local.x)
            owner.onTrackClick?(target)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let owner, owner.model.isEnabled else { return }
            let local = convert(event.locationInWindow, from: nil)
            if !didStartDrag {
                guard abs(local.x - downX) >= 3 else { return }
                didStartDrag = true
                owner.onEditingChanged?(true)
            }
            let val = owner.value(forLocalX: local.x)
            owner.model.value = val
            owner.onValueChanged?(val)
        }

        override func mouseUp(with event: NSEvent) {
            guard let owner else { return }
            if didStartDrag {
                didStartDrag = false
                let local = convert(event.locationInWindow, from: nil)
                let val = owner.value(forLocalX: local.x)
                owner.model.value = val
                owner.onValueChanged?(val)
                owner.onEditingChanged?(false)
            }
        }
    }

    func setAccent(_ color: Color) {
        if model.accent != color {
            model.accent = color
        }
    }

    func setEnabled(_ enabled: Bool) {
        if model.isEnabled != enabled {
            model.isEnabled = enabled
        }
    }

    func setRangeAndValue(min minVal: Double, max maxVal: Double, value val: Double) {
        if abs(model.minValue - minVal) > 0.5 { model.minValue = minVal }
        if abs(model.maxValue - maxVal) > 0.5 { model.maxValue = maxVal }
        let clamped = max(minVal, min(maxVal, val))
        if abs(model.value - clamped) > 0.25 { model.value = clamped }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with _: NSEvent) {
        onHoverChanged?(false)
    }

    private struct SliderHostView: View {
        let model: Model
        let controlSize: ControlSize
        let onEditingChanged: (Bool) -> Void
        let onValueChanged: (Double) -> Void

        var body: some View {
            let upper = max(model.minValue + 1, model.maxValue)
            Slider(
                value: Binding(
                    get: { max(model.minValue, min(upper, model.value)) },
                    set: { next in
                        model.value = next
                        onValueChanged(next)
                    },
                ),
                in: model.minValue ... upper,
                onEditingChanged: onEditingChanged,
            )
            .controlSize(controlSize)
            .tint(model.accent)
            .disabled(!model.isEnabled)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct SmoothVolumeSlider: NSViewRepresentable {
    let value: Double
    var range: ClosedRange<Double> = 0 ... 100
    var controlSize: ControlSize = .small
    var tint: Color = .white
    var isEnabled = true
    let onEditingChanged: (Bool) -> Void
    let onValueChanged: (Double) -> Void
    let onTrackClick: (Double) -> Void

    func makeNSView(context: Context) -> NativeLiquidGlassSliderHost {
        let host = NativeLiquidGlassSliderHost(controlSize: controlSize)
        host.glidesOnTrackClick = true
        host.onEditingChanged = { context.coordinator.parent.onEditingChanged($0) }
        host.onValueChanged = { context.coordinator.parent.onValueChanged($0) }
        host.onTrackClick = { context.coordinator.parent.onTrackClick($0) }
        host.setAccent(tint)
        host.setEnabled(isEnabled)
        host.setRangeAndValue(min: range.lowerBound, max: range.upperBound, value: value)
        return host
    }

    func updateNSView(_ nsView: NativeLiquidGlassSliderHost, context: Context) {
        context.coordinator.parent = self
        nsView.setAccent(tint)
        nsView.setEnabled(isEnabled)
        nsView.setRangeAndValue(min: range.lowerBound, max: range.upperBound, value: value)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator {
        var parent: SmoothVolumeSlider
        init(parent: SmoothVolumeSlider) {
            self.parent = parent
        }
    }
}

private final class HoverLinkLabel: NSTextField {
    private var trackingArea: NSTrackingArea?
    private var isClickable = false
    private var isHovered = false
    private var rawText = ""
    var onClick: (() -> Void)?

    private static let textInsetX: CGFloat = 2.0
    private var cachedGlyphWidth: CGFloat = 0
    private let underlineLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isEditable = false
        isSelectable = false
        isBezeled = false
        drawsBackground = false
        lineBreakMode = .byTruncatingTail
        maximumNumberOfLines = 1
        font = .systemFont(ofSize: 11.5)
        textColor = .secondaryLabelColor
        underlineLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        underlineLayer.opacity = 0
        underlineLayer.cornerRadius = 0.5
        layer?.addSublayer(underlineLayer)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func textHitRect() -> NSRect {
        let maxSpan = max(0, bounds.width - Self.textInsetX * 2)
        let w = min(maxSpan, max(0, cachedGlyphWidth))
        return NSRect(x: Self.textInsetX, y: 0, width: w, height: bounds.height)
    }

    override func layout() {
        super.layout()
        let rect = textHitRect()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        underlineLayer.position = CGPoint(x: rect.minX, y: max(0, bounds.height - 1.5))
        underlineLayer.bounds = CGRect(x: 0, y: 0, width: rect.width, height: 1.0)
        CATransaction.commit()
    }

    func configure(text: String, isClickable: Bool) {
        self.isClickable = isClickable
        guard rawText != text || (!isClickable && isHovered) else { return }
        rawText = text
        cachedGlyphWidth = (rawText as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5)]).width
        if !isClickable { isHovered = false }
        applyTextStyle(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func updateHover(at pt: NSPoint) {
        let next = isClickable && textHitRect().contains(pt)
        guard next != isHovered else { return }
        isHovered = next
        applyTextStyle(animated: true)
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with _: NSEvent) {
        guard isHovered else { return }
        isHovered = false
        applyTextStyle(animated: true)
    }

    override func mouseUp(with event: NSEvent) {
        if isClickable, textHitRect().contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    private func applyTextStyle(animated: Bool) {
        let lit = isHovered && isClickable
        let targetColor: NSColor = lit ? .labelColor : .secondaryLabelColor
        if animated, let layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = lit ? 0.16 : 0.14
            fade.timingFunction = CAMediaTimingFunction(name: lit ? .easeOut : .easeIn)
            layer.add(fade, forKey: "artistColorFade")
        }
        font = .systemFont(ofSize: 11.5)
        textColor = targetColor
        LowercaseUI.setText(self, rawText)

        let rect = textHitRect()
        underlineLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.90).cgColor
        let prevOp = underlineLayer.presentation()?.opacity ?? underlineLayer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        underlineLayer.position = CGPoint(x: rect.minX, y: max(0, bounds.height - 1.5))
        underlineLayer.bounds = CGRect(x: 0, y: 0, width: rect.width, height: 1.0)
        underlineLayer.opacity = lit ? 1.0 : 0.0
        CATransaction.commit()

        if animated {
            let opAnim = CABasicAnimation(keyPath: "opacity")
            opAnim.fromValue = prevOp
            opAnim.toValue = lit ? 1.0 : 0.0
            opAnim.duration = lit ? 0.16 : 0.14
            opAnim.timingFunction = CAMediaTimingFunction(name: lit ? .easeOut : .easeIn)
            underlineLayer.add(opAnim, forKey: "underlineOpacity")
        }
    }
}

/// SwiftUI wrapper around `AppKitNowPlayingBarView` for the ⌥⌘M mini-player window so it
/// shares every pure-AppKit control, Liquid Glass menu, popover, slider glide, and volume ramp
/// with the main bottom dock bar.
struct AppKitNowPlayingBarRepresentable: NSViewRepresentable {
    let session: LoggedInSession
    let player: PlayerModel
    let playbackViewModel: PlaybackViewModel
    let navigationCoordinator: NavigationCoordinator
    let windowState: WindowState
    var isMiniPlayerMode: Bool = false

    func makeNSView(context _: Context) -> AppKitNowPlayingBarView {
        AppKitNowPlayingBarView(
            session: session,
            player: player,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            windowState: windowState,
            isMiniPlayerMode: isMiniPlayerMode,
        )
    }

    func updateNSView(_ nsView: AppKitNowPlayingBarView, context _: Context) {
        nsView.needsLayout = true
    }
}
