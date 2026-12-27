//
//  FloatingLyricsController.swift
//  Glidify
//
//  Always-on-top, draggable Liquid Glass floating lyrics pill built in pure AppKit +
//  CoreAnimation (zero SwiftUI/NSHostingView overhead):
//  - Static NSGlassEffectView surface with no outer square halo or lock icon.
//  - Strict 3-slot (30pt each = 90pt) vertical reel:
//      * Normal mode: always shows 3 real lines (clamped cleanly at line 0 and the
//        last line so the pill never collapses to 2 lines).
//      * Dual mode (independent toggle for ⌥⌘L): translation sits dead-top (0..30pt),
//        active line dead-center (30..60pt), next line bottom (60..90pt).
//  - GPU-composited word-timed CAGradientLayer sweep (0% CPU, 120Hz ProMotion).
//  - Smooth track-change crossfade with stale-position protection on skips.
//

import AppKit
import Observation
import QuartzCore

@MainActor
@Observable
final class FloatingLyricsController {
    static let shared = FloatingLyricsController()

    private(set) var isVisible = false
    private(set) var isClickThrough = false
    private(set) var dualSubtitlesEnabled = false

    @ObservationIgnored private var panel: FloatingLyricsPanel?
    @ObservationIgnored private var contentView: FloatingLyricsGlassView?
    @ObservationIgnored private var isObserving = false
    @ObservationIgnored private var observationGeneration: UInt64 = 0
    @ObservationIgnored private var syncBoundaryTask: Task<Void, Never>?
    @ObservationIgnored private var moveObserver: NSObjectProtocol?
    @ObservationIgnored private var lyricsLoadTask: Task<Void, Never>?
    @ObservationIgnored private var hintClearTask: Task<Void, Never>?
    @ObservationIgnored private var showGeneration: UInt64 = 0

    @ObservationIgnored private var lastLoadedTrackId: String?
    @ObservationIgnored private var lastTrackPosMs: Int = 0
    @ObservationIgnored private var trackSwitchedAt: CFTimeInterval = 0
    @ObservationIgnored private var prevTrackPosBeforeSwitchMs: Int = 0

    @ObservationIgnored private var lastRenderedTrackId: String?
    @ObservationIgnored private var lastRenderedActiveIndex: Int = -1
    @ObservationIgnored private var lastRenderedWindowStart: Int = -1
    @ObservationIgnored private var lastRenderedDualEnabled: Bool = false
    @ObservationIgnored private var lastRenderedTranslationKey: String = ""
    @ObservationIgnored private var lastRenderedFallbackKey: String = ""
    @ObservationIgnored private var lastRenderedIsPlaying: Bool = false
    @ObservationIgnored private var lastRenderedPosMs: Int = 0
    @ObservationIgnored private var lastIsSynced = false
    @ObservationIgnored private var isUserResettingPosition = false

    private static let originXKey = "floatingLyrics.originX.v1"
    private static let originYKey = "floatingLyrics.originY.v1"
    private static let clickThroughKey = "floatingLyrics.clickThrough.v1"
    private static let dualSubtitlesKey = "floatingLyrics.dualSubtitles.v1"

    static let pillWidth: CGFloat = 560
    static let pillHeight: CGFloat = 106
    static let panelHeight: CGFloat = 166

    private init() {
        let defaults = UserDefaults.standard
        isClickThrough = defaults.bool(forKey: Self.clickThroughKey)
        dualSubtitlesEnabled = defaults.bool(forKey: Self.dualSubtitlesKey)
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        ensurePanel()
        guard let panel, let contentView else { return }
        if !isVisible {
            isVisible = true
            LiquidGlassMenu.updateLiveRow(
                id: "player.floating_lyrics",
                image: NSImage(systemSymbolName: "captions.bubble.fill", accessibilityDescription: nil),
                isChecked: true,
            )
            showGeneration &+= 1
            let gen = showGeneration
            resetRenderCache()
            startObservingIfNeeded()
            refreshContent()
            restartTimerIfNeeded()

            panel.ignoresMouseEvents = isClickThrough
            panel.alphaValue = 0
            contentView.prepareForOpen()
            panel.orderFrontRegardless()
            AppShortcutStore.shared.setFloatingLyricsHotKeyActive(true)

            CATransaction.flush()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self, weak panel] in
                guard let self, let panel, self.isVisible, self.showGeneration == gen else { return }
                self.contentView?.playOpenAnimation()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.28
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    panel.animator().alphaValue = 1.0
                }
            }
            if isClickThrough {
                showHint(String(localized: "floating_lyrics.click_through_hint"))
            }
            return
        }
        startObservingIfNeeded()
        if isClickThrough {
            showHint(String(localized: "floating_lyrics.click_through_hint"))
        }
        refreshContent()
        restartTimerIfNeeded()
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        LiquidGlassMenu.updateLiveRow(
            id: "player.floating_lyrics",
            image: NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: nil),
            isChecked: false,
        )
        showGeneration &+= 1
        let gen = showGeneration
        AppShortcutStore.shared.setFloatingLyricsHotKeyActive(false)
        stopObserving()
        hintClearTask?.cancel()
        hintClearTask = nil
        contentView?.setHint(nil)
        contentView?.playCloseAnimation()
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isVisible, self.showGeneration == gen else { return }
                self.panel?.orderOut(nil)
            }
        }
    }

    func setClickThrough(_ enabled: Bool) {
        guard isClickThrough != enabled else { return }
        isClickThrough = enabled
        UserDefaults.standard.set(enabled, forKey: Self.clickThroughKey)
        panel?.ignoresMouseEvents = enabled
        contentView?.setClickThrough(enabled)
        if enabled && isVisible {
            showHint(String(localized: "floating_lyrics.click_through_hint"))
        } else {
            clearHint()
        }
    }

    func toggleClickThrough() {
        setClickThrough(!isClickThrough)
    }

    func setDualSubtitlesEnabled(_ enabled: Bool) {
        guard dualSubtitlesEnabled != enabled else { return }
        dualSubtitlesEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.dualSubtitlesKey)
        contentView?.setDualEnabled(enabled)
        refreshContent()
    }

    func toggleDualSubtitles() {
        setDualSubtitlesEnabled(!dualSubtitlesEnabled)
    }

    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: Self.originXKey)
        UserDefaults.standard.removeObject(forKey: Self.originYKey)
        guard let panel else { return }
        isUserResettingPosition = true
        defer { isUserResettingPosition = false }
        panel.setFrameOrigin(defaultOrigin(for: panel.frame.size))
    }

    private func resetRenderCache() {
        lastRenderedTrackId = nil
        lastRenderedActiveIndex = -1
        lastRenderedWindowStart = -1
        lastRenderedTranslationKey = ""
        lastRenderedFallbackKey = ""
        lastRenderedPosMs = 0
    }

    // MARK: - Panel Setup

    private func ensurePanel() {
        if panel != nil { return }
        let size = NSSize(width: Self.pillWidth, height: Self.panelHeight)
        let origin = persistedOrDefaultOrigin(for: size)
        let panel = FloatingLyricsPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.ignoresMouseEvents = isClickThrough

        let view = FloatingLyricsGlassView(frame: NSRect(origin: .zero, size: size))
        view.setClickThrough(isClickThrough)
        view.setDualEnabled(dualSubtitlesEnabled)
        view.onToggleDual = { [weak self] in self?.toggleDualSubtitles() }
        view.onToggleLock = { [weak self] in self?.toggleClickThrough() }
        view.onClose = { [weak self] in self?.hide() }
        view.onContextMenu = { [weak self] screenPoint in
            self?.presentContextMenu(at: screenPoint)
        }
        panel.contentView = view

        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, !self.isUserResettingPosition else { return }
                UserDefaults.standard.set(Double(panel.frame.origin.x), forKey: Self.originXKey)
                UserDefaults.standard.set(Double(panel.frame.origin.y), forKey: Self.originYKey)
            }
        }

        self.panel = panel
        self.contentView = view
    }

    private func defaultOrigin(for size: NSSize) -> NSPoint {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(
            x: (screen.midX - size.width * 0.5).rounded(),
            y: (screen.minY + 34).rounded(),
        )
    }

    private func persistedOrDefaultOrigin(for size: NSSize) -> NSPoint {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.originXKey) != nil,
              defaults.object(forKey: Self.originYKey) != nil
        else {
            return defaultOrigin(for: size)
        }
        let saved = NSPoint(
            x: defaults.double(forKey: Self.originXKey),
            y: defaults.double(forKey: Self.originYKey),
        )
        let probe = NSRect(origin: saved, size: size)
        if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(probe) }) {
            return saved
        }
        return defaultOrigin(for: size)
    }

    private func presentContextMenu(at screenPoint: NSPoint) {
        guard let panel else { return }
        let dualOn = dualSubtitlesEnabled
        let items: [LiquidGlassMenuItem] = [
            .action(
                title: String(localized: "lyrics.dual_subtitles"),
                image: NSImage(systemSymbolName: dualOn ? "captions.bubble.fill" : "captions.bubble", accessibilityDescription: nil),
                isChecked: dualOn,
            ) { [weak self] in
                self?.toggleDualSubtitles()
            },
            .action(
                title: String(localized: "floating_lyrics.click_through"),
                image: NSImage(systemSymbolName: isClickThrough ? "lock.fill" : "lock.open", accessibilityDescription: nil),
                isChecked: isClickThrough,
            ) { [weak self] in
                self?.toggleClickThrough()
            },
            .separator,
            .action(
                title: String(localized: "floating_lyrics.reset_position"),
                image: NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil),
            ) { [weak self] in
                self?.resetPosition()
            },
            .action(
                title: String(localized: "floating_lyrics.close"),
                image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil),
            ) { [weak self] in
                self?.hide()
            },
        ]
        LiquidGlassMenu.present(items: items, atScreenPoint: screenPoint, parentWindow: panel)
    }

    private func showHint(_ text: String) {
        contentView?.setHint(text)
        hintClearTask?.cancel()
        hintClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2400))
            guard !Task.isCancelled else { return }
            self?.clearHint()
        }
    }

    private func clearHint() {
        hintClearTask?.cancel()
        hintClearTask = nil
        contentView?.setHint(nil)
    }

    // MARK: - Observation & Line-Change Poll

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        observeNext(generation: observationGeneration)
    }

    private func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
        syncBoundaryTask?.cancel()
        syncBoundaryTask = nil
        lyricsLoadTask?.cancel()
        lyricsLoadTask = nil
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            let vm = PlaybackViewModel.shared
            let tid = vm.currentTrackId
            _ = vm.currentTrackUri
            _ = vm.isPlaying
            _ = vm.positionRevision
            _ = LyricsStore.shared.state(for: tid)
            _ = LyricsPreferences.shared.targetLanguageCode
            _ = LyricsPreferences.shared.globalOffsetMs
            _ = LyricsPreferences.shared.perTrackOffsetsMs
            _ = LyricsTranslationStore.shared.lineTranslations.count
            _ = LyricsTranslationStore.shared.activeSongTrackIds
            _ = LyricsTranslationStore.shared.detectedSourceByTrackId.count
            _ = LyricsTranslationStore.shared.targetLanguageRevision
            _ = LyricsTranslationStore.shared.failedLines.count
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                self.refreshContent()
                self.restartTimerIfNeeded()
                self.observeNext(generation: generation)
            }
        }
    }

    private func restartTimerIfNeeded() {
        syncBoundaryTask?.cancel()
        syncBoundaryTask = nil
        guard isVisible, PlaybackViewModel.shared.isPlaying, lastIsSynced else { return }

        syncBoundaryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, self.isVisible {
                let vm = PlaybackViewModel.shared
                guard vm.isPlaying, self.lastIsSynced else { break }

                let sleepMs: Int
                if (CACurrentMediaTime() - self.trackSwitchedAt) < 0.85 {
                    // Stay responsive during the 0.75s stale-timestamp guard right after a track switch.
                    sleepMs = 80
                } else if let track = vm.currentTrack,
                          case let .loaded(lyrics) = LyricsStore.shared.state(for: track.id),
                          lyrics.isSynced
                {
                    let offsetMs = LyricsPreferences.shared.offsetMs(for: track.id)
                    let rawPosMs = max(0, Int(vm.interpolatedPositionMs) + offsetMs)
                    let posMs = self.sanitizedPositionMs(for: track.id, rawMs: rawPosMs)
                    guard let waitMs = lyrics.msUntilNextLine(after: posMs) else {
                        break
                    }
                    sleepMs = min(waitMs + 10, 2000)
                } else {
                    break
                }

                do {
                    try await Task.sleep(for: .milliseconds(sleepMs))
                } catch {
                    break
                }
                guard !Task.isCancelled, self.isVisible else { break }
                self.refreshContent()
            }
        }
    }

    private func ensureLyricsLoaded(for track: Track) {
        guard track.id != lastLoadedTrackId else { return }
        if lastLoadedTrackId != nil {
            prevTrackPosBeforeSwitchMs = lastTrackPosMs
            trackSwitchedAt = CACurrentMediaTime()
        }
        lastLoadedTrackId = track.id
        lyricsLoadTask?.cancel()
        guard !LocalTrackURI.isLocal(track.uri) else { return }
        lyricsLoadTask = Task { @MainActor in
            await LyricsStore.shared.loadIfNeeded(
                trackId: track.id,
                imageURL: track.images.variants.first?.url,
                trackName: track.name,
                artistName: track.artistName,
                albumName: track.albumName,
                durationMs: track.durationMs,
            )
        }
    }

    private func sanitizedPositionMs(for trackId: String, rawMs: Int) -> Int {
        // Right after switching tracks, Spotify can momentarily echo the previous track's
        // playback timestamp before resetting to 0:00 — guard so new songs never flash mid-song lines.
        let sinceSwitch = CACurrentMediaTime() - trackSwitchedAt
        if trackId == lastLoadedTrackId,
           sinceSwitch < 0.75,
           prevTrackPosBeforeSwitchMs > 4_000,
           rawMs > 2_500,
           abs(rawMs - prevTrackPosBeforeSwitchMs) < 2_500
        {
            return 0
        }
        lastTrackPosMs = rawMs
        return rawMs
    }

    private func refreshContent() {
        guard isVisible, let contentView else { return }
        let vm = PlaybackViewModel.shared
        let prefs = LyricsPreferences.shared
        let trStore = LyricsTranslationStore.shared
        let dualOn = dualSubtitlesEnabled
        let isPlaying = vm.isPlaying

        guard let track = vm.currentTrack else {
            lastLoadedTrackId = nil
            lastIsSynced = false
            let key = "empty"
            if lastRenderedFallbackKey != key {
                lastRenderedFallbackKey = key
                resetRenderCache()
                lastRenderedFallbackKey = key
                contentView.showFallback(title: String(localized: "inspector.nothing_playing"), subtitle: nil, crossfade: true)
            }
            return
        }

        let isNewTrackId = (track.id != lastRenderedTrackId)
        ensureLyricsLoaded(for: track)
        let state = LyricsStore.shared.state(for: track.id)

        guard case let .loaded(lyrics) = state, lyrics.isSynced, !lyrics.lines.isEmpty else {
            lastIsSynced = false
            let sub: String? = {
                if case let .loaded(lyrics) = state {
                    return lyrics.lines.first(where: { !$0.isInstrumental })?.rawText ?? track.artistName
                }
                return track.artistName
            }()
            let key = "\(track.id)|\(track.name)|\(sub ?? "")"
            if lastRenderedFallbackKey != key {
                let shouldFade = !lastRenderedFallbackKey.isEmpty || lastRenderedTrackId != nil
                resetRenderCache()
                lastRenderedFallbackKey = key
                lastRenderedTrackId = track.id
                contentView.showFallback(title: track.name, subtitle: sub, crossfade: shouldFade)
            }
            return
        }

        lastIsSynced = true
        let cameFromFallback = !lastRenderedFallbackKey.isEmpty
        lastRenderedFallbackKey = ""

        let offsetMs = prefs.offsetMs(for: track.id)
        let rawPosMs = max(0, Int(vm.interpolatedPositionMs) + offsetMs)
        let posMs = sanitizedPositionMs(for: track.id, rawMs: rawPosMs)
        let lines = lyrics.lines
        let activeIdx = lyrics.activeLineIndex(at: posMs) ?? 0

        if dualOn {
            trStore.ensureSongTranslated(trackId: track.id, lines: lines, priorityIndex: activeIdx)
        }

        // Compute the 3 displayed lines carefully:
        // - Normal mode (3 lines): clamp window so line 0 shows [0*, 1, 2] and the last line
        //   shows [n-3, n-2, n-1*] — always 3 balanced lines when the song has >= 3 lines.
        // - Dual mode (translation + cur + next): translation occupies slot 0 (top), active line
        //   always sits dead-center in slot 1, and next line sits in slot 2 (empty on last line).
        let windowStart: Int
        let displayIndices: [Int?]
        if dualOn {
            windowStart = activeIdx - 1
            displayIndices = [
                nil,
                lines.indices.contains(activeIdx) ? activeIdx : nil,
                lines.indices.contains(activeIdx + 1) ? activeIdx + 1 : nil,
            ]
        } else if lines.count >= 3 {
            let ws = max(0, min(activeIdx - 1, lines.count - 3))
            windowStart = ws
            displayIndices = [ws, ws + 1, ws + 2]
        } else if lines.count == 2 {
            windowStart = 0
            displayIndices = [0, 1, nil]
        } else {
            windowStart = 0
            displayIndices = [nil, 0, nil]
        }

        let currentLine = lines[activeIdx]
        let curTranslation: String? = (dualOn && !currentLine.isInstrumental)
            ? trStore.translation(forLineText: currentLine.rawText, trackId: track.id)
            : nil

        let trKey = "\(dualOn ? 1 : 0)|\(activeIdx)|\(curTranslation ?? "")"
        let isSameTrack = !isNewTrackId && !cameFromFallback
        let indexChanged = (lastRenderedActiveIndex != activeIdx)
        let dualChanged = (lastRenderedDualEnabled != dualOn)
        let playStateChanged = (lastRenderedIsPlaying != isPlaying)
        let largeJump = isSameTrack && abs(posMs - lastRenderedPosMs) > 900
        let translationChanged = (lastRenderedTranslationKey != trKey)

        guard !isSameTrack || indexChanged || dualChanged || playStateChanged || largeJump || translationChanged else {
            lastRenderedPosMs = posMs
            return
        }

        // Slide only when the 3-line window actually shifts down by 1 row on the same track.
        let shouldSlideReel = isSameTrack
            && !dualChanged
            && windowStart == lastRenderedWindowStart + 1
            && indexChanged
        let shouldRestartSweep = !isSameTrack || indexChanged || playStateChanged || largeJump || dualChanged
        let shouldCrossfade = isNewTrackId || cameFromFallback
        let playStateOnlyChange = isSameTrack && !indexChanged && !dualChanged && !largeJump && !shouldCrossfade && playStateChanged

        lastRenderedTrackId = track.id
        lastRenderedActiveIndex = activeIdx
        lastRenderedWindowStart = windowStart
        lastRenderedDualEnabled = dualOn
        lastRenderedTranslationKey = trKey
        lastRenderedIsPlaying = isPlaying
        lastRenderedPosMs = posMs

        let slotLines: [TimedLyricLine?] = displayIndices.map { $0.map { lines[$0] } }
        let incomingLine: TimedLyricLine? = {
            let incomingIdx = dualOn ? (activeIdx + 2) : (windowStart + 2)
            return lines.indices.contains(incomingIdx) ? lines[incomingIdx] : nil
        }()
        let activeSlot = dualOn ? 1 : (displayIndices.firstIndex(of: activeIdx) ?? 1)
        let offsetMsCopy = offsetMs

        contentView.renderSynced(
            slotLines: slotLines,
            incomingLine: incomingLine,
            activeSlot: activeSlot,
            activeLine: currentLine,
            currentTranslation: curTranslation,
            dualEnabled: dualOn,
            isRtl: lyrics.isRtlLanguage,
            posMs: Double(posMs),
            livePosMsProvider: {
                Double(max(0, Int(PlaybackViewModel.shared.interpolatedPositionMs) + offsetMsCopy))
            },
            isPlaying: isPlaying,
            slideReelUp: shouldSlideReel,
            dualChanged: dualChanged && isSameTrack,
            restartSweep: shouldRestartSweep,
            crossfade: shouldCrossfade,
            playStateOnlyChange: playStateOnlyChange,
        )
    }
}

// MARK: - Panel & Pure AppKit Glass View

private final class FlippedLyricsView: NSView {
    override var isFlipped: Bool { true }
}

private final class FloatingLyricsPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class FloatingLyricsGlassView: NSView {
    var onToggleDual: (() -> Void)?
    var onToggleLock: (() -> Void)?
    var onClose: (() -> Void)?
    var onContextMenu: ((NSPoint) -> Void)?

    private let pillContainer = FlippedLyricsView()
    private let bgView: NSView
    private let tintOverlay = FlippedLyricsView()

    // Fixed 90pt viewport (3 x 30pt slots, soft vertical edge fade matching SyncedLyricsView).
    private let viewportView = FlippedLyricsView()
    private let viewportMask = CAGradientLayer()
    private let reelContainer = FlippedLyricsView()
    private var slots: [KaraokeLineSlot] = [
        KaraokeLineSlot(), // 0: y = 0..30 (top)
        KaraokeLineSlot(), // 1: y = 30..60 (center)
        KaraokeLineSlot(), // 2: y = 60..90 (bottom)
        KaraokeLineSlot(), // 3: y = 60..90 (hidden incoming row inside viewport bounds)
    ]

    // Top translation slot (0..30pt) used strictly when dualEnabled == true (pure crossfade).
    private let translationHost = FlippedLyricsView()
    private var trLabelCur = NSTextField(labelWithString: "")
    private var trLabelIncoming = NSTextField(labelWithString: "")
    private let trSkeletonView = FlippedLyricsView()
    private var displayedTranslation: String = ""
    private var isSkeletonShown = false

    // Fallback (loading / unavailable / no track)
    private let fallbackHost = FlippedLyricsView()
    private let fallbackTitle = NSTextField(labelWithString: "")
    private let fallbackSubtitle = NSTextField(labelWithString: "")

    // Hover controls (completely hidden in click-through mode — zero lock icon).
    private let controlsStack = FlippedLyricsView()
    private let dualBtn = PillButton()
    private let lockBtn = PillButton()
    private let closeBtn = PillButton()

    // Temporary click-through hint strictly below the pill (never moves the pill).
    private let hintPill = FlippedLyricsView()
    private let hintBg: NSView
    private let hintTint = FlippedLyricsView()
    private let hintLabel = NSTextField(labelWithString: "")

    private var trackingArea: NSTrackingArea?
    private var isClickThrough = false
    private var dualEnabled = false
    private var isShowingSynced = false
    private var currentActiveSlot = 1
    private var isSliding = false
    private var slideGeneration: UInt64 = 0
    private var pendingCommit: (() -> Void)?

    private static let cornerRadius: CGFloat = 24
    private static let padX: CGFloat = 24
    private static let slotHeight: CGFloat = 30
    private static let viewportHeight: CGFloat = slotHeight * 3 // 90pt
    private static let pillTopY: CGFloat = 24
    private static let pillHeight: CGFloat = FloatingLyricsController.pillHeight // 106pt
    // Exact timings copied 1-to-1 from SyncedLyricsView.swift (.easeInOut(0.42) scroll, .easeOut(0.18) fade, 0.50 inactive).
    private static let slideDuration: CFTimeInterval = MotionTokens.lyricsSlideDuration
    private static let opacityFadeDuration: CFTimeInterval = 0.18
    private static let translationFadeDuration: CFTimeInterval = 0.28
    private static let inactiveOpacity: Float = 0.50

    private static func makeSlideAnimation(from: CGFloat, to: CGFloat) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: "transform.translation.y")
        anim.fromValue = from
        anim.toValue = to
        anim.duration = slideDuration
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        return anim
    }

    private static func makeOpacityAnimation(from: Float, to: Float, duration: CFTimeInterval = opacityFadeDuration, timing: CAMediaTimingFunctionName = .easeOut) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: timing)
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        return anim
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    override init(frame frameRect: NSRect) {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = Self.cornerRadius
            glass.wantsLayer = true
            bgView = glass

            let hg = NSGlassEffectView()
            hg.style = .regular
            hg.tintColor = nil
            hg.cornerRadius = 12
            hg.wantsLayer = true
            hintBg = hg
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .behindWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.cornerRadius = Self.cornerRadius
            vev.layer?.cornerCurve = .continuous
            vev.layer?.masksToBounds = true
            bgView = vev

            let hv = NSVisualEffectView()
            hv.material = .hudWindow
            hv.blendingMode = .behindWindow
            hv.state = .active
            hv.wantsLayer = true
            hv.layer?.cornerRadius = 12
            hv.layer?.cornerCurve = .continuous
            hv.layer?.masksToBounds = true
            hintBg = hv
        }

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        pillContainer.wantsLayer = true
        pillContainer.layer?.isOpaque = false
        pillContainer.layer?.backgroundColor = NSColor.clear.cgColor
        pillContainer.layer?.masksToBounds = false
        addSubview(pillContainer)

        pillContainer.addSubview(bgView)

        tintOverlay.wantsLayer = true
        tintOverlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.26).cgColor
        tintOverlay.layer?.cornerRadius = Self.cornerRadius
        tintOverlay.layer?.cornerCurve = .continuous
        tintOverlay.layer?.borderWidth = 0.75
        tintOverlay.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        pillContainer.addSubview(tintOverlay)

        viewportView.wantsLayer = true
        viewportView.layer?.masksToBounds = true
        viewportMask.type = .axial
        viewportMask.colors = [
            NSColor.clear.cgColor,
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.clear.cgColor,
        ]
        viewportMask.locations = [0.0, 0.06, 0.94, 1.0]
        viewportMask.startPoint = CGPoint(x: 0.5, y: 0.0)
        viewportMask.endPoint = CGPoint(x: 0.5, y: 1.0)
        viewportView.layer?.mask = viewportMask
        pillContainer.addSubview(viewportView)

        reelContainer.wantsLayer = true
        reelContainer.layer?.masksToBounds = false
        viewportView.addSubview(reelContainer)

        for slot in slots {
            reelContainer.addSubview(slot)
        }

        translationHost.wantsLayer = true
        translationHost.layer?.masksToBounds = true
        translationHost.alphaValue = 0
        viewportView.addSubview(translationHost)

        for label in [trLabelCur, trLabelIncoming] {
            label.font = .systemFont(ofSize: 12.5, weight: .semibold)
            label.textColor = NSColor.white.withAlphaComponent(0.84)
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.isEditable = false
            label.isSelectable = false
            label.drawsBackground = false
            label.isBezeled = false
            label.wantsLayer = true
            label.layer?.opacity = 0
            translationHost.addSubview(label)
        }
        trSkeletonView.wantsLayer = true
        trSkeletonView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        trSkeletonView.layer?.cornerRadius = 3.5
        trSkeletonView.layer?.opacity = 0
        translationHost.addSubview(trSkeletonView)

        fallbackHost.wantsLayer = true
        viewportView.addSubview(fallbackHost)

        fallbackTitle.font = .systemFont(ofSize: 15.5, weight: .bold)
        fallbackTitle.textColor = NSColor.white.withAlphaComponent(0.95)
        fallbackTitle.alignment = .center
        fallbackTitle.lineBreakMode = .byTruncatingTail
        fallbackTitle.maximumNumberOfLines = 1
        fallbackTitle.isEditable = false
        fallbackTitle.isSelectable = false
        fallbackTitle.drawsBackground = false
        fallbackTitle.isBezeled = false
        fallbackHost.addSubview(fallbackTitle)

        fallbackSubtitle.font = .systemFont(ofSize: 12.5, weight: .medium)
        fallbackSubtitle.textColor = NSColor.white.withAlphaComponent(0.54)
        fallbackSubtitle.alignment = .center
        fallbackSubtitle.lineBreakMode = .byTruncatingTail
        fallbackSubtitle.maximumNumberOfLines = 1
        fallbackSubtitle.isEditable = false
        fallbackSubtitle.isSelectable = false
        fallbackSubtitle.drawsBackground = false
        fallbackSubtitle.isBezeled = false
        fallbackHost.addSubview(fallbackSubtitle)

        controlsStack.wantsLayer = true
        controlsStack.alphaValue = 0
        pillContainer.addSubview(controlsStack)

        dualBtn.setSymbol("captions.bubble", active: false)
        dualBtn.toolTip = String(localized: "lyrics.dual_subtitles")
        dualBtn.onClick = { [weak self] in self?.onToggleDual?() }

        lockBtn.setSymbol("lock.open", active: false)
        lockBtn.toolTip = String(localized: "floating_lyrics.click_through")
        lockBtn.onClick = { [weak self] in self?.onToggleLock?() }

        closeBtn.setSymbol("xmark", active: false)
        closeBtn.toolTip = String(localized: "floating_lyrics.close")
        closeBtn.onClick = { [weak self] in self?.onClose?() }

        controlsStack.addSubview(dualBtn)
        controlsStack.addSubview(lockBtn)
        controlsStack.addSubview(closeBtn)

        hintPill.wantsLayer = true
        hintPill.alphaValue = 0
        addSubview(hintPill)
        hintPill.addSubview(hintBg)

        hintTint.wantsLayer = true
        hintTint.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        hintTint.layer?.cornerRadius = 12
        hintTint.layer?.cornerCurve = .continuous
        hintPill.addSubview(hintTint)

        hintLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        hintLabel.alignment = .center
        hintLabel.isEditable = false
        hintLabel.isSelectable = false
        hintLabel.drawsBackground = false
        hintLabel.isBezeled = false
        hintPill.addSubview(hintLabel)

        layoutPillGeometry()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isClickThrough else { return nil }
        let local = convert(point, from: superview)
        guard pillContainer.frame.contains(local) else { return nil }
        let inPill = pillContainer.convert(local, from: self)
        if controlsStack.alphaValue > 0.1, controlsStack.frame.insetBy(dx: -4, dy: -4).contains(inPill) {
            return super.hitTest(point)
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let window else { return }
        onContextMenu?(window.convertPoint(toScreen: event.locationInWindow))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: pillContainer.frame,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        guard !isClickThrough else { return }
        setControlsVisible(true)
    }

    override func mouseExited(with _: NSEvent) {
        setControlsVisible(false)
    }

    private func centeredPillTransform(scale: CGFloat, translateY: CGFloat) -> CATransform3D {
        let cx = pillContainer.bounds.midX
        let cy = pillContainer.bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy + translateY, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    func prepareForOpen() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillContainer.layer?.removeAnimation(forKey: "pillOpenTransform")
        pillContainer.layer?.transform = centeredPillTransform(scale: 0.95, translateY: 8)
        pillContainer.alphaValue = 0
        CATransaction.commit()
    }

    func playOpenAnimation() {
        let startTransform = centeredPillTransform(scale: 0.95, translateY: 8)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillContainer.layer?.transform = CATransform3DIdentity
        pillContainer.alphaValue = 1.0
        CATransaction.commit()

        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = startTransform
        anim.toValue = CATransform3DIdentity
        anim.duration = 0.28
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        pillContainer.layer?.add(anim, forKey: "pillOpenTransform")
    }

    func playCloseAnimation() {
        let endTransform = centeredPillTransform(scale: 0.96, translateY: 6)
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = CATransform3DIdentity
        anim.toValue = endTransform
        anim.duration = 0.18
        anim.timingFunction = CAMediaTimingFunction(name: .easeIn)
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        pillContainer.layer?.add(anim, forKey: "pillOpenTransform")
    }

    func setClickThrough(_ enabled: Bool) {
        isClickThrough = enabled
        if enabled {
            setControlsVisible(false)
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            tintOverlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(enabled ? 0.22 : 0.26).cgColor
            tintOverlay.layer?.borderColor = NSColor.white.withAlphaComponent(enabled ? 0.18 : 0.14).cgColor
        }
    }

    func setDualEnabled(_ enabled: Bool) {
        dualEnabled = enabled
        dualBtn.setSymbol(enabled ? "captions.bubble.fill" : "captions.bubble", active: enabled)
    }

    func setHint(_ text: String?) {
        if let text, !text.isEmpty {
            hintLabel.stringValue = text
            let w = min(bounds.width - 24, ceil(hintLabel.fittingSize.width) + 26)
            let h: CGFloat = 24
            hintPill.frame = NSRect(x: ((bounds.width - w) * 0.5).rounded(), y: Self.pillTopY + Self.pillHeight + 8, width: w, height: h)
            hintBg.frame = hintPill.bounds
            hintTint.frame = hintPill.bounds
            hintLabel.frame = NSRect(x: 12, y: (h - 14) * 0.5, width: w - 24, height: 14)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                hintPill.animator().alphaValue = 1.0
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                hintPill.animator().alphaValue = 0.0
            }
        }
    }

    private func setControlsVisible(_ visible: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            controlsStack.animator().alphaValue = visible ? 1.0 : 0.0
        }
    }

    override func layout() {
        super.layout()
        layoutPillGeometry()
    }

    private func layoutPillGeometry() {
        let W = bounds.width
        pillContainer.frame = NSRect(x: 0, y: Self.pillTopY, width: W, height: Self.pillHeight)
        bgView.frame = pillContainer.bounds
        tintOverlay.frame = pillContainer.bounds

        let vpW = max(80, W - Self.padX * 2)
        let vpY = ((Self.pillHeight - Self.viewportHeight) * 0.5).rounded()
        viewportView.frame = NSRect(x: Self.padX, y: vpY, width: vpW, height: Self.viewportHeight)
        viewportMask.frame = viewportView.bounds
        reelContainer.frame = viewportView.bounds
        // slots[0..2] occupy y=0,30,60; slots[3] also lives at y=60 (opacity 0 at rest)
        // so AppKit always paints its backing store eagerly instead of culling off-screen text.
        slots[0].frame = NSRect(x: 0, y: 0, width: vpW, height: Self.slotHeight)
        slots[1].frame = NSRect(x: 0, y: Self.slotHeight, width: vpW, height: Self.slotHeight)
        slots[2].frame = NSRect(x: 0, y: Self.slotHeight * 2, width: vpW, height: Self.slotHeight)
        slots[3].frame = NSRect(x: 0, y: Self.slotHeight * 2, width: vpW, height: Self.slotHeight)

        translationHost.frame = NSRect(x: 0, y: 0, width: vpW, height: Self.slotHeight)
        trLabelCur.frame = NSRect(x: 6, y: (Self.slotHeight - 17) * 0.5, width: max(20, vpW - 12), height: 17)
        trLabelIncoming.frame = NSRect(x: 6, y: (Self.slotHeight - 17) * 0.5, width: max(20, vpW - 12), height: 17)
        trSkeletonView.frame = NSRect(x: (vpW - 140) * 0.5, y: (Self.slotHeight - 7) * 0.5, width: 140, height: 7)

        fallbackHost.frame = viewportView.bounds
        fallbackTitle.frame = NSRect(x: 0, y: (Self.viewportHeight - 40) * 0.5, width: vpW, height: 22)
        fallbackSubtitle.frame = NSRect(x: 0, y: (Self.viewportHeight - 40) * 0.5 + 23, width: vpW, height: 17)

        let btnSz: CGFloat = 22
        let gap: CGFloat = 3
        let stackW = btnSz * 3 + gap * 2
        controlsStack.frame = NSRect(x: W - stackW - 11, y: 9, width: stackW, height: btnSz)
        dualBtn.frame = NSRect(x: 0, y: 0, width: btnSz, height: btnSz)
        lockBtn.frame = NSRect(x: btnSz + gap, y: 0, width: btnSz, height: btnSz)
        closeBtn.frame = NSRect(x: (btnSz + gap) * 2, y: 0, width: btnSz, height: btnSz)
    }

    private func addViewportFade() {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.20
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        viewportView.layer?.add(fade, forKey: "viewportSwap")
    }

    func showFallback(title: String, subtitle: String?, crossfade: Bool) {
        finishPendingSlideImmediately()
        if crossfade { addViewportFade() }
        isShowingSynced = false
        displayedTranslation = ""
        isSkeletonShown = false
        reelContainer.isHidden = true
        translationHost.alphaValue = 0
        trLabelCur.layer?.removeAnimation(forKey: "trFade")
        trLabelIncoming.layer?.removeAnimation(forKey: "trFade")
        trLabelCur.stringValue = ""
        trLabelCur.layer?.opacity = 0
        trLabelIncoming.stringValue = ""
        trLabelIncoming.layer?.opacity = 0
        trSkeletonView.layer?.removeAnimation(forKey: "skelFade")
        trSkeletonView.layer?.opacity = 0
        fallbackHost.isHidden = false
        fallbackTitle.stringValue = title
        fallbackSubtitle.stringValue = subtitle ?? ""
        fallbackSubtitle.isHidden = (subtitle?.isEmpty ?? true)
        for slot in slots { slot.stopSweep() }
    }

    private func finishPendingSlideImmediately() {
        slideGeneration &+= 1
        isSliding = false
        for slot in slots {
            slot.layer?.removeAnimation(forKey: "slotSlide")
            slot.layer?.removeAnimation(forKey: "slotOpacity")
            slot.layer?.transform = CATransform3DIdentity
        }
        trLabelCur.layer?.removeAnimation(forKey: "trFade")
        trLabelIncoming.layer?.removeAnimation(forKey: "trFade")
        let pending = pendingCommit
        pendingCommit = nil
        pending?()
    }

    func renderSynced(
        slotLines: [TimedLyricLine?],
        incomingLine: TimedLyricLine?,
        activeSlot: Int,
        activeLine: TimedLyricLine,
        currentTranslation: String?,
        dualEnabled: Bool,
        isRtl: Bool,
        posMs: Double,
        livePosMsProvider _: @escaping () -> Double,
        isPlaying: Bool,
        slideReelUp: Bool,
        dualChanged: Bool,
        restartSweep: Bool,
        crossfade: Bool,
        playStateOnlyChange: Bool = false,
    ) {
        self.dualEnabled = dualEnabled
        isShowingSynced = true
        fallbackHost.isHidden = true
        reelContainer.isHidden = false

        let vpW = max(80, viewportView.bounds.width)
        let scale = window?.backingScaleFactor ?? 2.0

        // Flush any unfinished slide cleanly before starting a new transition.
        if slideReelUp && isSliding {
            finishPendingSlideImmediately()
        }

        // Top dual subtitle updates independently via pure crossfade (no vertical slide).
        updateTranslation(
            text: currentTranslation,
            isRtl: isRtl,
            dualEnabled: dualEnabled,
            showSkeleton: dualEnabled && !activeLine.isInstrumental && (currentTranslation?.isEmpty ?? true),
            crossfade: !crossfade,
            animateHostToggle: dualChanged,
        )

        if slideReelUp && !dualChanged && !crossfade {
            slideGeneration &+= 1
            let gen = slideGeneration
            isSliding = true

            // Keep slots[3] inside viewport bounds at opacity 0 before animating so AppKit
            // renders its glyphs eagerly. All 4 slots move by exact slotHeight (30pt) with
            // SyncedLyricsView's .easeInOut(duration: 0.42) curve.
            let nextIncoming = slotLines.count > 2 ? slotLines[2] : incomingLine
            let nextIncomingOpacity: Float = nextIncoming != nil ? Self.inactiveOpacity : 0.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            slots[3].frame = NSRect(x: 0, y: Self.slotHeight * 2, width: vpW, height: Self.slotHeight)
            slots[3].setLine(nextIncoming, isRtl: isRtl, scale: scale, width: vpW, isActive: false, opacity: 0.0)
            slots[3].forcePaint()
            CATransaction.commit()

            // Slot 0 (outgoing top): glides up 30pt & fades out
            let s0From = slots[0].currentVisualOpacity()
            slots[0].layer?.removeAnimation(forKey: "slotSlide")
            slots[0].layer?.add(Self.makeSlideAnimation(from: 0, to: -Self.slotHeight), forKey: "slotSlide")
            slots[0].animateOpacity(from: s0From, to: 0.0, duration: Self.opacityFadeDuration)

            // Slot 1 (outgoing active): glides up 30pt & smoothly dissolves to inactive 0.50 (or 0 in dual mode)
            slots[1].layer?.removeAnimation(forKey: "slotSlide")
            slots[1].layer?.add(Self.makeSlideAnimation(from: 0, to: -Self.slotHeight), forKey: "slotSlide")
            slots[1].demoteFromActive(toOpacity: dualEnabled ? 0.0 : Self.inactiveOpacity, duration: Self.opacityFadeDuration)

            // Slot 2 (incoming active): promotes immediately with zero frame-0 brightness dip
            // and begins the word-1 karaoke sweep at t = 0 while gliding up 30pt into center.
            slots[2].layer?.removeAnimation(forKey: "slotSlide")
            slots[2].promoteToActiveAndStartSweep(for: activeLine, at: posMs, isPlaying: isPlaying, width: vpW, scale: scale, duration: Self.opacityFadeDuration)
            slots[2].layer?.add(Self.makeSlideAnimation(from: 0, to: -Self.slotHeight), forKey: "slotSlide")

            // Slot 3 (incoming next line): glides up exact 30pt into bottom slot & fades in softly
            slots[3].layer?.removeAnimation(forKey: "slotSlide")
            slots[3].layer?.add(Self.makeSlideAnimation(from: Self.slotHeight, to: 0), forKey: "slotSlide")
            slots[3].animateOpacity(from: 0.0, to: nextIncomingOpacity, duration: 0.24)

            currentActiveSlot = 1

            // Ring-buffer rotation on completion: formerly slots[2] becomes slots[1] in place,
            // so its text, bright layer, and active karaoke sweep never tear down or flicker.
            let rotateWork: () -> Void = { [weak self] in
                self?.rotateSlotsAfterSlide(vpW: vpW, dualEnabled: dualEnabled, bottomOpacity: nextIncomingOpacity)
            }
            pendingCommit = rotateWork

            DispatchQueue.main.asyncAfter(deadline: .now() + Self.slideDuration) { [weak self] in
                guard let self, self.slideGeneration == gen else { return }
                self.isSliding = false
                let work = self.pendingCommit
                self.pendingCommit = nil
                work?()
            }
            return
        }

        // Translation-only update: keep current slots & sweep completely untouched.
        if !restartSweep && !dualChanged && !crossfade {
            return
        }

        // Play/Pause on the same line: freeze/resume the GPU sweep mask in place instead of
        // tearing down and rebuilding all four text slots.
        if playStateOnlyChange, !isSliding, slots.indices.contains(currentActiveSlot),
           slots[currentActiveSlot].displayedLineId == activeLine.id
        {
            slots[currentActiveSlot].pauseOrResumeSweep(
                for: activeLine,
                at: posMs,
                isPlaying: isPlaying,
                width: vpW,
                scale: scale,
            )
            return
        }

        // Smooth edge focus shift (e.g. line 0->1 or n-2->n-1 in clamped 3-line normal mode)
        // when the window itself stays stationary on the same track.
        if !crossfade && !dualChanged && !isSliding && restartSweep && activeSlot != currentActiveSlot,
           slots.indices.contains(currentActiveSlot), slots.indices.contains(activeSlot),
           slotLines[activeSlot]?.id == slots[activeSlot].displayedLineId
        {
            let prev = currentActiveSlot
            let next = activeSlot
            currentActiveSlot = next
            slots[prev].demoteFromActive(toOpacity: (dualEnabled && prev == 0) ? 0.0 : Self.inactiveOpacity, duration: Self.opacityFadeDuration)
            slots[next].promoteToActiveAndStartSweep(for: activeLine, at: posMs, isPlaying: isPlaying, width: vpW, scale: scale, duration: Self.opacityFadeDuration)
            return
        }

        slideGeneration &+= 1
        isSliding = false
        pendingCommit = nil
        if crossfade { addViewportFade() }
        commitSyncedState(
            slotLines: slotLines,
            activeSlot: activeSlot,
            activeLine: activeLine,
            isRtl: isRtl,
            posMs: posMs,
            isPlaying: isPlaying,
            vpW: vpW,
            scale: scale,
            dualEnabled: dualEnabled,
        )
    }

    private func rotateSlotsAfterSlide(vpW: CGFloat, dualEnabled: Bool, bottomOpacity: Float) {
        let recycled = slots.removeFirst()
        slots.append(recycled)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for slot in slots {
            slot.layer?.removeAnimation(forKey: "slotSlide")
            slot.layer?.removeAnimation(forKey: "slotOpacity")
            slot.layer?.transform = CATransform3DIdentity
        }
        // Slot 0: settled top inactive row
        slots[0].frame = NSRect(x: 0, y: 0, width: vpW, height: Self.slotHeight)
        slots[0].settleAsInactive(opacity: dualEnabled ? 0.0 : Self.inactiveOpacity)

        // Slot 1: formerly slot 2 — keep active text & in-flight sweepMask completely untouched!
        slots[1].frame = NSRect(x: 0, y: Self.slotHeight, width: vpW, height: Self.slotHeight)
        slots[1].layer?.opacity = 1.0

        // Slot 2: formerly slot 3 — settled bottom inactive row
        slots[2].frame = NSRect(x: 0, y: Self.slotHeight * 2, width: vpW, height: Self.slotHeight)
        slots[2].settleAsInactive(opacity: bottomOpacity)

        // Slot 3: recycled old top row parked cleanly inside viewport at opacity 0
        slots[3].frame = NSRect(x: 0, y: Self.slotHeight * 2, width: vpW, height: Self.slotHeight)
        slots[3].settleAsInactive(opacity: 0.0)
        CATransaction.commit()
    }

    private func commitSyncedState(
        slotLines: [TimedLyricLine?],
        activeSlot: Int,
        activeLine _: TimedLyricLine,
        isRtl: Bool,
        posMs: Double,
        isPlaying: Bool,
        vpW: CGFloat,
        scale: CGFloat,
        dualEnabled: Bool,
    ) {
        currentActiveSlot = activeSlot
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< slots.count {
            slots[i].layer?.removeAnimation(forKey: "slotSlide")
            slots[i].layer?.removeAnimation(forKey: "slotOpacity")
            slots[i].layer?.transform = CATransform3DIdentity
        }
        slots[0].frame = NSRect(x: 0, y: 0, width: vpW, height: Self.slotHeight)
        slots[1].frame = NSRect(x: 0, y: Self.slotHeight, width: vpW, height: Self.slotHeight)
        slots[2].frame = NSRect(x: 0, y: Self.slotHeight * 2, width: vpW, height: Self.slotHeight)
        slots[3].frame = NSRect(x: 0, y: Self.slotHeight * 2, width: vpW, height: Self.slotHeight)

        for i in 0 ..< 3 {
            let line = i < slotLines.count ? slotLines[i] : nil
            let isActive = (i == activeSlot && line != nil)
            let opacity: Float = (dualEnabled && i == 0) ? 0.0 : (line == nil ? 0.0 : (isActive ? 1.0 : Self.inactiveOpacity))
            slots[i].setLine(line, isRtl: isRtl, scale: scale, width: vpW, isActive: isActive, opacity: opacity)
            if isActive, let line {
                slots[i].startWordSweep(for: line, at: posMs, isPlaying: isPlaying, width: vpW, scale: scale, fadeInIfNoSweep: false)
            }
        }
        slots[3].setLine(nil, isRtl: isRtl, scale: scale, width: vpW, isActive: false, opacity: 0.0)
        CATransaction.commit()
    }

    private func updateTranslation(
        text: String?,
        isRtl: Bool,
        dualEnabled: Bool,
        showSkeleton: Bool,
        crossfade: Bool,
        animateHostToggle: Bool,
    ) {
        let dir: NSWritingDirection = isRtl ? .rightToLeft : .leftToRight
        let vpW = max(80, viewportView.bounds.width)
        let labelFrame = NSRect(x: 6, y: (Self.slotHeight - 17) * 0.5, width: max(20, vpW - 12), height: 17)
        trLabelCur.frame = labelFrame
        trLabelIncoming.frame = labelFrame

        let targetHostAlpha: CGFloat = (dualEnabled && isShowingSynced) ? 1.0 : 0.0
        if animateHostToggle {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Self.translationFadeDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                translationHost.animator().alphaValue = targetHostAlpha
            }
        } else if !dualEnabled {
            translationHost.alphaValue = targetHostAlpha
        } else if targetHostAlpha > 0 {
            translationHost.alphaValue = targetHostAlpha
        }

        // Preserve old translation text while toggling dual mode off so it fades out cleanly.
        if !dualEnabled && animateHostToggle {
            return
        }

        let targetText = dualEnabled ? (text ?? "") : ""
        if targetText != displayedTranslation {
            displayedTranslation = targetText
            let targetOpacity: Float = targetText.isEmpty ? 0.0 : 1.0

            if crossfade {
                let outgoing = trLabelCur
                let incoming = trLabelIncoming
                let outgoingAlpha = outgoing.layer?.presentation()?.opacity ?? outgoing.layer?.opacity ?? 0.0

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                incoming.baseWritingDirection = dir
                incoming.stringValue = targetText
                incoming.layer?.removeAnimation(forKey: "trFade")
                incoming.layer?.opacity = 0.0
                outgoing.layer?.removeAnimation(forKey: "trFade")
                CATransaction.commit()

                outgoing.layer?.add(Self.makeOpacityAnimation(from: outgoingAlpha, to: 0.0, duration: Self.translationFadeDuration, timing: .easeInEaseOut), forKey: "trFade")
                incoming.layer?.add(Self.makeOpacityAnimation(from: 0.0, to: targetOpacity, duration: Self.translationFadeDuration, timing: .easeInEaseOut), forKey: "trFade")

                trLabelCur = incoming
                trLabelIncoming = outgoing
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                trLabelCur.layer?.removeAnimation(forKey: "trFade")
                trLabelIncoming.layer?.removeAnimation(forKey: "trFade")
                trLabelCur.baseWritingDirection = dir
                trLabelCur.stringValue = targetText
                trLabelCur.layer?.opacity = targetOpacity
                trLabelIncoming.stringValue = ""
                trLabelIncoming.layer?.opacity = 0.0
                CATransaction.commit()
            }
        }

        if showSkeleton != isSkeletonShown {
            isSkeletonShown = showSkeleton
            let targetSkel: Float = showSkeleton ? 1.0 : 0.0
            if crossfade {
                let from = trSkeletonView.layer?.presentation()?.opacity ?? trSkeletonView.layer?.opacity ?? 0.0
                trSkeletonView.layer?.removeAnimation(forKey: "skelFade")
                trSkeletonView.layer?.add(Self.makeOpacityAnimation(from: from, to: targetSkel, duration: 0.22, timing: .easeInEaseOut), forKey: "skelFade")
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                trSkeletonView.layer?.removeAnimation(forKey: "skelFade")
                trSkeletonView.layer?.opacity = targetSkel
                CATransaction.commit()
            }
        }
    }
}

// MARK: - Native AppKit Karaoke Slot (Optical Vertical Centering + GPU Gradient Sweep)

@MainActor
private final class KaraokeLineSlot: NSView {
    private let baseLabel = NSTextField(labelWithString: "")
    private let brightLabel = NSTextField(labelWithString: "")
    private let sweepMask = CAGradientLayer()
    private(set) var displayedLineId: String?

    private static let fontSize: CGFloat = 15.5
    private static let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
    // Exact SyncedLyricsView constants: dimAlpha = 0.30, distance-1 inactiveOpacity = 0.50.
    private static let activeDimOpacity: Float = 0.30
    private static let inactiveTextOpacity: Float = 0.50

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        for label in [baseLabel, brightLabel] {
            label.font = Self.font
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.isEditable = false
            label.isSelectable = false
            label.drawsBackground = false
            label.isBezeled = false
            label.wantsLayer = true
            addSubview(label)
        }
        // Keep baseLabel pure white and animate only layer.opacity (0.50 <-> 0.30)
        // so promoting/demoting never suffers a frame-0 brightness snap.
        baseLabel.textColor = .white
        baseLabel.layer?.opacity = Self.inactiveTextOpacity
        brightLabel.textColor = NSColor.white.withAlphaComponent(0.98)
        brightLabel.layer?.opacity = 0.0

        sweepMask.type = .axial
        sweepMask.anchorPoint = CGPoint(x: 0, y: 0.5)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let textH = ceil(Self.font.ascender - Self.font.descender) + 2
        let y = ((bounds.height - textH) * 0.5).rounded()
        let rect = NSRect(x: 0, y: y, width: bounds.width, height: textH)
        baseLabel.frame = rect
        brightLabel.frame = rect
    }

    func currentVisualOpacity() -> Float {
        layer?.presentation()?.opacity ?? layer?.opacity ?? 1.0
    }

    func setLine(_ line: TimedLyricLine?, isRtl: Bool, scale _: CGFloat, width _: CGFloat, isActive: Bool, opacity: Float) {
        displayedLineId = line?.id
        let text = line.map { $0.isInstrumental ? "• • •" : $0.rawText } ?? ""
        let dir: NSWritingDirection = isRtl ? .rightToLeft : .leftToRight
        baseLabel.baseWritingDirection = dir
        brightLabel.baseWritingDirection = dir
        baseLabel.stringValue = text
        brightLabel.stringValue = text

        layer?.removeAnimation(forKey: "slotOpacity")
        baseLabel.layer?.removeAnimation(forKey: "labelOpacity")
        brightLabel.layer?.removeAnimation(forKey: "labelOpacity")
        layer?.opacity = opacity
        if isActive {
            baseLabel.layer?.opacity = Self.activeDimOpacity
            brightLabel.layer?.opacity = 1.0
        } else {
            stopSweep()
            baseLabel.layer?.opacity = 1.0
            brightLabel.layer?.opacity = 0.0
        }
    }

    func settleAsInactive(opacity: Float) {
        stopSweep()
        baseLabel.layer?.removeAnimation(forKey: "labelOpacity")
        brightLabel.layer?.removeAnimation(forKey: "labelOpacity")
        baseLabel.layer?.opacity = 1.0
        brightLabel.layer?.opacity = 0.0
        layer?.opacity = opacity
    }

    func forcePaint() {
        baseLabel.displayIfNeeded()
        brightLabel.displayIfNeeded()
    }

    func promoteToActiveAndStartSweep(for line: TimedLyricLine, at posMs: Double, isPlaying: Bool, width: CGFloat, scale: CGFloat, duration: CFTimeInterval) {
        let startLayerOpacity = currentVisualOpacity()
        let startBaseOpacity = baseLabel.layer?.presentation()?.opacity ?? baseLabel.layer?.opacity ?? 1.0
        let startEffectiveBase = startLayerOpacity * startBaseOpacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAnimation(forKey: "slotOpacity")
        layer?.opacity = 1.0
        baseLabel.layer?.removeAnimation(forKey: "labelOpacity")
        brightLabel.layer?.removeAnimation(forKey: "labelOpacity")
        baseLabel.layer?.opacity = Self.activeDimOpacity
        brightLabel.layer?.opacity = 1.0
        brightLabel.displayIfNeeded()
        CATransaction.commit()

        let baseAnim = CABasicAnimation(keyPath: "opacity")
        baseAnim.fromValue = max(0.0, min(1.0, startEffectiveBase))
        baseAnim.toValue = Self.activeDimOpacity
        baseAnim.duration = duration
        baseAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        baseLabel.layer?.add(baseAnim, forKey: "labelOpacity")

        startWordSweep(for: line, at: posMs, isPlaying: isPlaying, width: width, scale: scale, fadeInIfNoSweep: true)
    }

    func demoteFromActive(toOpacity: Float, duration: CFTimeInterval) {
        let startLayerOpacity = currentVisualOpacity()
        let startBrightOpacity = brightLabel.layer?.presentation()?.opacity ?? brightLabel.layer?.opacity ?? 0.0
        let startBaseOpacity = baseLabel.layer?.presentation()?.opacity ?? baseLabel.layer?.opacity ?? Self.activeDimOpacity

        layer?.removeAnimation(forKey: "slotOpacity")
        baseLabel.layer?.removeAnimation(forKey: "labelOpacity")
        brightLabel.layer?.removeAnimation(forKey: "labelOpacity")

        if toOpacity <= 0.001 {
            animateOpacity(from: startLayerOpacity, to: 0.0, duration: duration)
            return
        }

        // Crossfade bright karaoke layer out and base white layer from 0.30 -> 0.50 with zero snap.
        let brightAnim = CABasicAnimation(keyPath: "opacity")
        brightAnim.fromValue = startBrightOpacity
        brightAnim.toValue = 0.0
        brightAnim.duration = duration
        brightAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        brightAnim.fillMode = .forwards
        brightAnim.isRemovedOnCompletion = false
        brightLabel.layer?.add(brightAnim, forKey: "labelOpacity")

        let baseAnim = CABasicAnimation(keyPath: "opacity")
        baseAnim.fromValue = startBaseOpacity
        baseAnim.toValue = toOpacity
        baseAnim.duration = duration
        baseAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        baseAnim.fillMode = .forwards
        baseAnim.isRemovedOnCompletion = false
        baseLabel.layer?.add(baseAnim, forKey: "labelOpacity")
    }

    func animateOpacity(from: Float, to: Float, duration: CFTimeInterval) {
        layer?.removeAnimation(forKey: "slotOpacity")
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        layer?.add(anim, forKey: "slotOpacity")
    }

    func stopSweep() {
        sweepMask.removeAllAnimations()
        brightLabel.layer?.mask = nil
    }

    /// Freezes the active GPU sweep at its live presentation position on Pause, or resumes
    /// smoothly on Play, without rebuilding text layout or jumping backward.
    func pauseOrResumeSweep(for line: TimedLyricLine, at posMs: Double, isPlaying: Bool, width: CGFloat, scale: CGFloat) {
        if !isPlaying {
            guard sweepMask.animation(forKey: "karaokeSweep") != nil else { return }
            let frozenPos = sweepMask.presentation()?.position ?? sweepMask.position
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sweepMask.position = frozenPos
            sweepMask.removeAnimation(forKey: "karaokeSweep")
            CATransaction.commit()
        } else {
            startWordSweep(for: line, at: posMs, isPlaying: true, width: width, scale: scale, fadeInIfNoSweep: false)
        }
    }

    /// Drives the word-timed glowing sweep purely via a GPU `CAKeyframeAnimation` on a
    /// `CAGradientLayer` mask (0% CPU during playback, native 120Hz ProMotion smoothness).
    func startWordSweep(for line: TimedLyricLine, at posMs: Double, isPlaying: Bool, width: CGFloat, scale: CGFloat, fadeInIfNoSweep: Bool) {
        sweepMask.removeAllAnimations()
        guard !line.isInstrumental, !line.words.isEmpty else {
            brightLabel.layer?.mask = nil
            if fadeInIfNoSweep {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 0.0
                anim.toValue = 1.0
                anim.duration = 0.18
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                brightLabel.layer?.add(anim, forKey: "labelOpacity")
            } else {
                brightLabel.layer?.opacity = 1.0
            }
            return
        }

        let startMs = Double(line.words[0].startTimeMs)
        let endMs = Double(max(line.words[0].startTimeMs + 1, line.words[line.words.count - 1].endTimeMs))
        let totalDurationSec = (endMs - startMs) / 1000.0
        guard totalDurationSec > 0.05 else {
            brightLabel.layer?.mask = nil
            brightLabel.layer?.opacity = 1.0
            return
        }

        let rawWidth = ceil((line.rawText as NSString).size(withAttributes: [.font: Self.font]).width)
        let textW = min(width, max(12, rawWidth))
        let textStartX = max(0, (width - textW) * 0.5)
        let textH = max(18, brightLabel.bounds.height)
        let feather: CGFloat = max(18, min(32, textW * 0.14))
        let maskW = textW + feather

        var weights: [Double] = []
        var totalWeight = 0.0
        weights.reserveCapacity(line.words.count)
        for word in line.words {
            let w = Double(max(1, word.text.count)) + (word.joined ? 0.0 : 0.6)
            weights.append(w)
            totalWeight += w
        }
        guard totalWeight > 0 else {
            brightLabel.layer?.mask = nil
            return
        }

        func maskX(for progress: Double) -> CGFloat {
            let p = max(0, min(1, progress))
            if line.isRtl {
                return textStartX + textW - CGFloat(p) * maskW
            } else {
                return textStartX - maskW + CGFloat(p) * maskW
            }
        }

        var keyTimes: [NSNumber] = [0.0]
        var values: [CGFloat] = [maskX(for: 0.0)]
        var passed = 0.0
        for (i, word) in line.words.enumerated() {
            let wEnd = Double(max(word.startTimeMs + 1, word.endTimeMs))
            passed += weights[i]
            let kt = min(1.0, max(0.0, (wEnd - startMs) / (endMs - startMs)))
            if kt > keyTimes.last!.doubleValue + 0.001 {
                keyTimes.append(NSNumber(value: kt))
                values.append(maskX(for: passed / totalWeight))
            }
        }
        if keyTimes.last!.doubleValue < 1.0 {
            keyTimes.append(1.0)
            values.append(maskX(for: 1.0))
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sweepMask.contentsScale = scale
        sweepMask.bounds = CGRect(x: 0, y: 0, width: maskW, height: textH)
        if line.isRtl {
            sweepMask.startPoint = CGPoint(x: 1, y: 0.5)
            sweepMask.endPoint = CGPoint(x: 0, y: 0.5)
        } else {
            sweepMask.startPoint = CGPoint(x: 0, y: 0.5)
            sweepMask.endPoint = CGPoint(x: 1, y: 0.5)
        }
        let solidStop = Double(textW / maskW)
        sweepMask.colors = [NSColor.white.cgColor, NSColor.white.cgColor, NSColor.clear.cgColor]
        sweepMask.locations = [0.0, NSNumber(value: max(0.1, min(0.95, solidStop))), 1.0]
        brightLabel.layer?.mask = sweepMask

        let currentFrac = min(1.0, max(0.0, (posMs - startMs) / (endMs - startMs)))
        sweepMask.position = CGPoint(x: interpolate(keyTimes: keyTimes, values: values, at: currentFrac), y: textH * 0.5)
        CATransaction.commit()

        guard isPlaying, posMs < endMs else {
            if posMs >= endMs {
                brightLabel.layer?.mask = nil
            }
            return
        }

        let anim = CAKeyframeAnimation(keyPath: "position.x")
        anim.keyTimes = keyTimes
        anim.values = values
        anim.duration = totalDurationSec
        anim.beginTime = CACurrentMediaTime() - (posMs - startMs) / 1000.0
        anim.fillMode = .both
        anim.isRemovedOnCompletion = false
        anim.calculationMode = .linear
        sweepMask.add(anim, forKey: "karaokeSweep")
    }

    private func interpolate(keyTimes: [NSNumber], values: [CGFloat], at t: Double) -> CGFloat {
        guard keyTimes.count == values.count, !values.isEmpty else { return 0 }
        if t <= keyTimes[0].doubleValue { return values[0] }
        for i in 1 ..< keyTimes.count {
            let t1 = keyTimes[i].doubleValue
            if t <= t1 {
                let t0 = keyTimes[i - 1].doubleValue
                let span = max(0.0001, t1 - t0)
                let f = CGFloat((t - t0) / span)
                return values[i - 1] + (values[i] - values[i - 1]) * f
            }
        }
        return values[values.count - 1]
    }
}

// MARK: - Compact Hover Pill Button

private final class PillButton: NSView {
    var onClick: (() -> Void)?

    private let iconView = NSImageView()
    private let bgLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isActive = false
    private var wasPressed = false

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        bgLayer.cornerRadius = 11
        bgLayer.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        layer?.addSublayer(bgLayer)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.82)
        addSubview(iconView)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbol(_ name: String, active: Bool) {
        isActive = active
        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        updateTint()
    }

    private func updateTint() {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        if isActive {
            bgLayer.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.30 : 0.22).cgColor
            iconView.contentTintColor = .white
        } else {
            bgLayer.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.20 : 0.10).cgColor
            iconView.contentTintColor = NSColor.white.withAlphaComponent(isHovered ? 0.96 : 0.80)
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        bgLayer.frame = bounds
        bgLayer.cornerRadius = bounds.height * 0.5
        iconView.frame = bounds.insetBy(dx: 4, dy: 4)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        updateTint()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        updateTint()
    }

    override func mouseDown(with _: NSEvent) {
        wasPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        guard wasPressed else { return }
        wasPressed = false
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onClick?()
        }
    }
}
