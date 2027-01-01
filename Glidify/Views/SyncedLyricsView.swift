//
//  SyncedLyricsView.swift
//  Spotifly
//
//  Vitrine / Apple Music-style word-by-word karaoke lyrics panel
//

import AppKit
import SwiftUI
@preconcurrency import Translation

extension Notification.Name {
    static let dismissLyricInsight = Notification.Name("GlidifyDismissLyricInsight")
}

struct SyncedLyricsView: View {
    let track: Track?
    var compact: Bool = false
    var fontScale: CGFloat = 1.0
    var isHostVisible: Bool = true

    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(WindowState.self) private var windowState

    private let lyricsStore = LyricsStore.shared
    private let lyricsPrefs = LyricsPreferences.shared
    private let translationStore = LyricsTranslationStore.shared
    private let renderLifecycle = AppRenderLifecycle.shared

    private var isRenderActive: Bool {
        renderLifecycle.isWindowVisible
            && (compact ? (windowState.effectiveInspectorPresented && !windowState.isFullScreenPlayer) : isHostVisible)
    }

    @State private var resumeTask: Task<Void, Never>?
    @State private var lastScrolledLineId: String?
    @State private var activeIndex: Int?
    @State private var activeIndexTrackId: String?
    @State private var activeInsightLine: String?
    @State private var maxSubtitleWidth: CGFloat = 220
    @State private var offlineDownloadConfig: TranslationSession.Configuration?
    @State private var dualAnimStart: Date?
    @State private var dualAnimOpening: Bool = LyricsPreferences.shared.dualSubtitlesEnabled
    @State private var dualAnimStartHeight: CGFloat = LyricsPreferences.shared.dualSubtitlesEnabled ? 1.0 : 0.0
    @State private var dualAnimStartOpacity: Double = LyricsPreferences.shared.dualSubtitlesEnabled ? 1.0 : 0.0
    @State private var dualAnimDuration: Double = 0.44
    @State private var dualSettledEnabled: Bool = LyricsPreferences.shared.dualSubtitlesEnabled
    @State private var viewportHeight: CGFloat = 1
    @State private var dualLockedAnchorY: CGFloat = 0.36
    @State private var lastDualScrollHeight: CGFloat = LyricsPreferences.shared.dualSubtitlesEnabled ? 1.0 : 0.0
    @State private var lastDualScrollAnchorY: CGFloat = 0.36
    @State private var lineSlideStart: Date?
    @State private var lineSlideFromAnchorY: CGFloat = 0.36
    @State private var lastLineSlideDelta: CGFloat = 0
    @State private var lastLineSlideStartedAt: Date = .distantPast
    @State private var deferredDualReanchorTask: Task<Void, Never>?
    @State private var deferredTranslateTask: Task<Void, Never>?
    @State private var scrollActivity = LyricsScrollActivity()

    private var trackId: String? {
        track?.id
    }

    private var currentOffsetMs: Int {
        lyricsPrefs.offsetMs(for: trackId)
    }

    var body: some View {
        let _ = PerfProbe.recordRender("SyncedLyricsView")
        let state = lyricsStore.state(for: trackId)
        let transitionKey: String = switch state {
        case .idle, .loading: "loading"
        case .loaded: "loaded-\(trackId ?? "")"
        case .unavailable: "unavailable-\(trackId ?? "")"
        case .failed: "failed-\(trackId ?? "")"
        }

        ZStack {
            Group {
                switch state {
                case .idle, .loading:
                    loadingState
                case let .loaded(lyrics):
                    let dualRows = buildDualRows(for: lyrics)
                    TimelineView(.animation(minimumInterval: nil, paused: !isRenderActive || (dualAnimStart == nil && lineSlideStart == nil))) { context in
                        let revealState = currentDualRevealState(at: context.date)
                        lyricsScrollView(lyrics, dualRows: dualRows, revealState: revealState, frameDate: context.date)
                            .onChange(of: context.date) { _, newDate in
                                finalizeDualAnimIfCompleted(at: newDate)
                            }
                    }
                        .onAppear {
                            let enabled = lyricsPrefs.dualSubtitlesEnabled
                            dualAnimStart = nil
                            lineSlideStart = nil
                            lineSlideFromAnchorY = dualLockedAnchorY
                            lastDualScrollAnchorY = dualLockedAnchorY
                            dualAnimOpening = enabled
                            dualAnimStartHeight = enabled ? 1.0 : 0.0
                            dualAnimStartOpacity = enabled ? 1.0 : 0.0
                            dualSettledEnabled = enabled
                            syncActiveIndex(for: lyrics)
                            triggerDualSubtitlesIfNeeded(lyrics)
                        }
                        .onChange(of: lyricsPrefs.dualSubtitlesEnabled) { _, enabled in
                            deferredTranslateTask?.cancel()
                            if enabled {
                                triggerDualSubtitlesIfNeeded(lyrics)
                            }
                            animateDualReveal(enabled: enabled, lyrics: lyrics)
                        }
                        .onChange(of: trackId) { _, _ in
                            triggerDualSubtitlesIfNeeded(lyrics)
                        }
                        .onChange(of: lyricsPrefs.targetLanguageCode) { _, _ in
                            if lyricsPrefs.dualSubtitlesEnabled {
                                triggerDualSubtitlesIfNeeded(lyrics)
                            }
                        }
                case .unavailable:
                    emptyState(
                        symbol: "quote.bubble",
                        title: String(localized: "lyrics.unavailable"),
                    )
                case .failed:
                    VStack(spacing: 12) {
                        emptyState(
                            symbol: "wifi.exclamationmark",
                            title: String(localized: "lyrics.load_failed"),
                        )
                        if let track {
                            Button("common.try_again") {
                                Task {
                                    await lyricsStore.loadIfNeeded(
                                        trackId: track.id,
                                        imageURL: track.images.variants.first?.url,
                                        trackName: track.name,
                                        artistName: track.artistName,
                                        albumName: track.albumName,
                                        durationMs: track.durationMs,
                                        force: true,
                                    )
                                }
                            }
                            .buttonStyle(.bordered)
                            .tint(.white)
                        }
                    }
                }
            }
            .id(transitionKey)
            .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.26), value: transitionKey)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if !compact && maxSubtitleWidth < 300 {
                maxSubtitleWidth = 460
            }
        }
        .task(id: trackId) {
            // Do not wipe `activeIndex` here: outgoing lyrics stay frozen at their last line
            // during crossfade while incoming lyrics scope their own index via `activeIndexTrackId`.
            lastScrolledLineId = nil
            activeInsightLine = nil
            scrollActivity.isManualScrolling = false
            resumeTask?.cancel()
            deferredDualReanchorTask?.cancel()
            deferredTranslateTask?.cancel()
            let enabled = lyricsPrefs.dualSubtitlesEnabled
            dualAnimStart = nil
            lineSlideStart = nil
            lineSlideFromAnchorY = dualLockedAnchorY
            lastDualScrollAnchorY = dualLockedAnchorY
            lastLineSlideDelta = 0
            dualAnimOpening = enabled
            dualAnimStartHeight = enabled ? 1.0 : 0.0
            dualAnimStartOpacity = enabled ? 1.0 : 0.0
            dualSettledEnabled = enabled
            guard let track else { return }
            await lyricsStore.loadIfNeeded(
                trackId: track.id,
                imageURL: track.images.variants.first?.url,
                trackName: track.name,
                artistName: track.artistName,
                albumName: track.albumName,
                durationMs: track.durationMs,
            )
            if case let .loaded(loaded) = lyricsStore.state(for: track.id) {
                triggerDualSubtitlesIfNeeded(loaded)
                syncActiveIndex(for: loaded)
            }
        }
    }

    private func currentDualRevealState(at date: Date) -> DualRevealState {
        guard let start = dualAnimStart else {
            return dualSettledEnabled ? .shown : .hidden
        }
        let elapsed = max(0, date.timeIntervalSince(start))
        let t = min(1.0, elapsed / max(dualAnimDuration, 0.01))

        if dualAnimOpening {
            // Stage 1: row space smoothly glides open with quintic smootherstep (0 -> 78%);
            // Stage 2: text gently fades & settles in (18% -> 100%) without pushing lines abruptly.
            let ht = min(1.0, t / 0.78)
            let spaceEase = ht * ht * ht * (ht * (ht * 6.0 - 15.0) + 10.0)
            let heightFraction = dualAnimStartHeight + (1.0 - dualAnimStartHeight) * CGFloat(spaceEase)

            let tt = min(1.0, max(0.0, (t - 0.18) / 0.82))
            let textEase = tt * tt * (3.0 - 2.0 * tt)
            let opacity = dualAnimStartOpacity + (1.0 - dualAnimStartOpacity) * textEase

            return DualRevealState(
                heightFraction: heightFraction,
                textOpacity: opacity,
                offsetY: CGFloat(1.0 - textEase) * -6.0,
                isAnimating: t < 1.0,
            )
        } else {
            // Stage 1: text gently nudges back and dissolves (0 -> 45%); Stage 2: space glides shut (14% -> 100%).
            let tt = min(1.0, t / 0.45)
            let fadeEase = tt * tt * (3.0 - 2.0 * tt)
            let opacity = dualAnimStartOpacity * (1.0 - fadeEase)

            let ht = min(1.0, max(0.0, (t - 0.14) / 0.86))
            // Quintic smootherstep for zero-velocity start & velvet settle when collapsing.
            let smoother = ht * ht * ht * (ht * (ht * 6.0 - 15.0) + 10.0)
            let heightFraction = dualAnimStartHeight * CGFloat(1.0 - smoother)

            return DualRevealState(
                heightFraction: heightFraction,
                textOpacity: opacity,
                offsetY: CGFloat(fadeEase) * -6.0,
                isAnimating: t < 1.0,
            )
        }
    }

    private static func easeInOutCubic(_ t: Double) -> Double {
        if t < 0.5 {
            return 4.0 * t * t * t
        }
        return 1.0 - pow(-2.0 * t + 2.0, 3.0) / 2.0
    }

    private func currentLineSlideAnchorY(at date: Date) -> CGFloat {
        guard let start = lineSlideStart else { return dualLockedAnchorY }
        let elapsed = max(0, date.timeIntervalSince(start))
        let t = min(1.0, elapsed / max(MotionTokens.lyricsSlideDuration, 0.01))
        let eased = Self.easeInOutCubic(t)
        return lineSlideFromAnchorY + (dualLockedAnchorY - lineSlideFromAnchorY) * CGFloat(eased)
    }

    private func estimatedAnchorDelta(
        from oldIndex: Int,
        to newIndex: Int,
        lyrics: TrackLyrics,
        dualRows: [DualRowSnapshot],
        heightFraction: CGFloat,
        subtitleLineHeight: CGFloat,
    ) -> CGFloat {
        guard oldIndex != newIndex,
              oldIndex >= 0, oldIndex < lyrics.lines.count,
              newIndex >= 0, newIndex < lyrics.lines.count
        else { return 0 }
        let fontSize: CGFloat = compact ? 19 : (30 * fontScale).rounded()
        let subtitleFontSize: CGFloat = compact ? 12 : (15 * fontScale).rounded()
        let rowSpacing: CGFloat = compact ? 13 : 22
        let rowPaddingV: CGFloat = compact ? 8 : 12
        let width = max(120, maxSubtitleWidth)
        let topGap: CGFloat = compact ? 4 : 6

        func estRowHeight(_ idx: Int) -> CGFloat {
            let line = lyrics.lines[idx]
            if line.isInstrumental {
                return compact ? 26 : 36
            }
            let mainChars = CGFloat(max(line.rawText.count, 1))
            let mainLines = max(1, Int((mainChars * fontSize * 0.56 / width).rounded(.up)))
            var h = CGFloat(mainLines) * (fontSize * 1.22) + rowPaddingV
            if heightFraction > 0.001, idx < dualRows.count {
                let row = dualRows[idx]
                if (row.subtitle?.isEmpty == false) || row.showSkeleton {
                    let subChars = CGFloat(max((row.subtitle ?? "sample line").count, 1))
                    let subLines = max(1, Int((subChars * subtitleFontSize * 0.54 / width).rounded(.up)))
                    h += (CGFloat(subLines) * subtitleLineHeight + topGap) * heightFraction
                }
            }
            return h
        }

        let lo = min(oldIndex, newIndex)
        let hi = max(oldIndex, newIndex)
        var px = 0.5 * estRowHeight(lo) + 0.5 * estRowHeight(hi) + rowSpacing * CGFloat(hi - lo)
        if hi - lo > 1 {
            for mid in (lo + 1) ..< hi {
                px += estRowHeight(mid)
            }
        }
        let rawDelta = px / max(viewportHeight, 1)
        let clamped = min(rawDelta, 0.35)
        return newIndex > oldIndex ? clamped : -clamped
    }

    private func animateDualReveal(enabled: Bool, lyrics _: TrackLyrics) {
        let now = Date()
        let current = currentDualRevealState(at: now)
        if dualAnimStart == nil {
            dualLockedAnchorY = 0.36
        }
        // If a native lyricsSlide was already mid-flight when dual subtitles toggled,
        // hand its remaining offset smoothly to the frame-driven anchor so there is zero snap.
        if lineSlideStart == nil {
            let elapsed = now.timeIntervalSince(lastLineSlideStartedAt)
            if elapsed >= 0, elapsed < MotionTokens.lyricsSlideDuration, abs(lastLineSlideDelta) > 0.002 {
                let startY = min(0.88, max(0.06, dualLockedAnchorY + lastLineSlideDelta))
                lineSlideFromAnchorY = startY
                lastDualScrollAnchorY = currentLineSlideAnchorY(at: now)
                lineSlideStart = now.addingTimeInterval(-elapsed)
            }
        }
        dualAnimOpening = enabled
        dualAnimStartHeight = current.heightFraction
        dualAnimStartOpacity = current.textOpacity
        lastDualScrollHeight = current.heightFraction
        dualAnimDuration = enabled ? 0.48 : 0.42
        dualAnimStart = now
    }

    private func finalizeDualAnimIfCompleted(at date: Date) {
        let dualDone = dualAnimStart.map { date.timeIntervalSince($0) >= dualAnimDuration } ?? false
        let slideDone = lineSlideStart.map { date.timeIntervalSince($0) >= MotionTokens.lyricsSlideDuration } ?? false
        guard dualDone || slideDone else { return }
        let finalEnabled = dualAnimOpening
        DispatchQueue.main.async {
            if dualDone, let currentStart = dualAnimStart, date.timeIntervalSince(currentStart) >= dualAnimDuration {
                dualSettledEnabled = finalEnabled
                dualAnimStart = nil
            }
            if slideDone, let currentSlideStart = lineSlideStart, date.timeIntervalSince(currentSlideStart) >= MotionTokens.lyricsSlideDuration {
                lineSlideStart = nil
                lineSlideFromAnchorY = dualLockedAnchorY
                lastDualScrollAnchorY = dualLockedAnchorY
            }
        }
    }

    private func triggerDualSubtitlesIfNeeded(_ lyrics: TrackLyrics) {
        guard lyricsPrefs.dualSubtitlesEnabled, let track else { return }
        translationStore.ensureSongTranslated(trackId: track.id, lines: lyrics.lines, priorityIndex: activeIndex)
    }

    private func resolvedActiveIndex(for lyrics: TrackLyrics) -> Int? {
        activeIndexTrackId == lyrics.trackId ? activeIndex : nil
    }

    private func syncActiveIndex(for lyrics: TrackLyrics) {
        // Check live `playbackViewModel.currentTrackId` instead of value-copied `self.track?.id`,
        // which can still hold the previous track inside a `LyricsBoundaryScheduler` closure.
        guard lyrics.trackId == playbackViewModel.currentTrackId,
              !playbackViewModel.isAwaitingTrackSwitch
        else { return }
        guard lyrics.isSynced else {
            if activeIndex != nil || activeIndexTrackId != lyrics.trackId {
                activeIndexTrackId = lyrics.trackId
                activeIndex = nil
            }
            return
        }
        let posMs = max(0, Int(playbackViewModel.interpolatedPositionMs) + currentOffsetMs)
        let computed = lyrics.activeLineIndex(at: posMs)
        if activeIndexTrackId != lyrics.trackId || computed != activeIndex {
            activeIndexTrackId = lyrics.trackId
            activeIndex = computed
        }
    }

    private func openInsight(for lineText: String) {
        withAnimation(MotionTokens.pill) {
            activeInsightLine = lineText
        }
    }

    private func toggleInsight(for lineText: String) {
        withAnimation(MotionTokens.pill) {
            if activeInsightLine == lineText {
                activeInsightLine = nil
            } else {
                activeInsightLine = lineText
            }
        }
    }

    private func dismissInsight() {
        guard activeInsightLine != nil else { return }
        withAnimation(MotionTokens.pill) {
            activeInsightLine = nil
        }
    }

    private struct DualRowSnapshot {
        let subtitle: String?
        let showSkeleton: Bool
    }

    private func buildDualRows(for lyrics: TrackLyrics) -> [DualRowSnapshot] {
        // Keep rows alive while `dualSettledEnabled` is still true on frame 0 of closing
        // (before `onChange` sets `dualAnimStart`), preventing a 1-frame collapse/re-expand jump.
        guard lyricsPrefs.dualSubtitlesEnabled || dualSettledEnabled || dualAnimStart != nil else { return [] }
        let currentTrackId = track?.id
        return lyrics.lines.map { line in
            guard !line.isInstrumental else {
                return DualRowSnapshot(subtitle: nil, showSkeleton: false)
            }
            let subtitle = translationStore.translation(forLineText: line.rawText, trackId: currentTrackId)
            let showSkeleton = subtitle == nil
                && translationStore.shouldShowDualSkeleton(for: line.rawText, trackId: currentTrackId)
            return DualRowSnapshot(subtitle: subtitle, showSkeleton: showSkeleton)
        }
    }

    // MARK: - Synced Scroll View

    @ViewBuilder
    private func lyricsScrollView(_ lyrics: TrackLyrics, dualRows: [DualRowSnapshot], revealState: DualRevealState, frameDate: Date) -> some View {
        let dualEnabled = lyricsPrefs.dualSubtitlesEnabled
        let subtitleFontSize: CGFloat = compact ? 12 : (15 * fontScale).rounded()
        let subtitleLineHeight = Self.cachedSubtitleLineHeight(fontSize: subtitleFontSize)
        let isTrackCurrent = (lyrics.trackId == trackId
            && lyrics.trackId == playbackViewModel.currentTrackId
            && !playbackViewModel.isAwaitingTrackSwitch)
        let scopedActiveIndex = resolvedActiveIndex(for: lyrics)
        let isPlaybackAnimating = isRenderActive && isTrackCurrent && playbackViewModel.isPlaying
        let resolvedAboveActiveCount = dualRows.prefix(max(0, (scopedActiveIndex ?? 0) + 1)).reduce(0) { count, row in
            count + ((row.subtitle?.isEmpty == false) ? 1 : 0)
        }

        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView(.vertical, showsIndicators: false) {
                    let rowStack = Group {
                        Spacer().frame(height: compact ? 22 : 110)

                        ForEach(Array(lyrics.lines.enumerated()), id: \.element.id) { index, line in
                            let isLineActive = lyrics.isSynced && index == scopedActiveIndex
                            let dualRow = index < dualRows.count ? dualRows[index] : nil
                            let subtitle = revealState.isVisible ? dualRow?.subtitle : nil
                            let showDualSkeleton = revealState.isVisible && (dualRow?.showSkeleton ?? false)
                            let effectiveReveal = (!line.isInstrumental && (subtitle?.isEmpty == false || showDualSkeleton))
                                ? revealState
                                : .hidden
                            VitrineLyricLineRow(
                                line: line,
                                isActive: isLineActive,
                                isFrozen: !isTrackCurrent,
                                isPlaybackAnimating: isLineActive && isPlaybackAnimating,
                                distance: scopedActiveIndex.map { min(abs(index - $0), 3) } ?? 0,
                                isSynced: lyrics.isSynced,
                                compact: compact,
                                fontScale: fontScale,
                                offsetMs: currentOffsetMs,
                                maxSubtitleWidth: compact ? min(maxSubtitleWidth, 280) : maxSubtitleWidth,
                                subtitleLineHeight: subtitleLineHeight,
                                dualSubtitleText: subtitle,
                                showsDualSkeleton: showDualSkeleton,
                                dualRevealState: effectiveReveal,
                                scrollActivity: scrollActivity,
                                onTap: {
                                    if lyrics.isSynced {
                                        if index == scopedActiveIndex, !line.isInstrumental {
                                            toggleInsight(for: line.rawText)
                                        } else {
                                            scrollActivity.isManualScrolling = false
                                            resumeTask?.cancel()
                                            activeIndexTrackId = lyrics.trackId
                                            activeIndex = index
                                            playbackViewModel.seek(
                                                to: UInt32(max(0, line.startTimeMs - currentOffsetMs)),
                                                animate: true,
                                                immediate: true,
                                            )
                                        }
                                    } else if !line.isInstrumental {
                                        toggleInsight(for: line.rawText)
                                    }
                                },
                                onRequestInsight: {
                                    guard !line.isInstrumental else { return }
                                    toggleInsight(for: line.rawText)
                                },
                            )
                            .equatable()
                            .id(line.id)
                        }

                        if let provider = lyrics.providerName, !provider.isEmpty {
                            Text("lyrics.provider \(provider)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.40))
                                .padding(.top, compact ? 8 : 16)
                                .padding(.horizontal, 12)
                        }

                        Spacer().frame(height: compact ? 36 : 150)
                    }

                    // Keep typical songs eager so ultra-fast scroll avoids LazyVStack row
                    // creation/word-measurement churn; keep LazyVStack only for very long lyrics.
                    if lyrics.lines.count <= 150 {
                        VStack(
                            alignment: lyrics.isRtlLanguage ? .trailing : .leading,
                            spacing: compact ? 13 : 22,
                        ) {
                            rowStack
                        }
                        .padding(.horizontal, compact ? 8 : 16)
                        .background {
                            if activeInsightLine != nil {
                                Color.clear
                                    .contentShape(.rect)
                                    .onTapGesture { dismissInsight() }
                            }
                        }
                    } else {
                        LazyVStack(
                            alignment: lyrics.isRtlLanguage ? .trailing : .leading,
                            spacing: compact ? 13 : 22,
                        ) {
                            rowStack
                        }
                        .padding(.horizontal, compact ? 8 : 16)
                        .background {
                            if activeInsightLine != nil {
                                Color.clear
                                    .contentShape(.rect)
                                    .onTapGesture { dismissInsight() }
                            }
                        }
                    }
                }
                .background {
                    if activeInsightLine != nil {
                        Color.clear
                            .contentShape(.rect)
                            .onTapGesture { dismissInsight() }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .dismissLyricInsight)) { _ in
                    dismissInsight()
                }
                .coordinateSpace(name: "lyricsViewport")
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    let reserved = (compact ? 64 : 82) + (compact ? 24 : 44)
                    let width = min(max(size.width - CGFloat(reserved), 160), 640)
                    if abs(width - maxSubtitleWidth) > 12 {
                        maxSubtitleWidth = width
                    }
                    if abs(size.height - viewportHeight) > 4 {
                        viewportHeight = max(size.height, 1)
                    }
                }
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.12),
                            .init(color: .black, location: 0.86),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom,
                    ),
                )
                .accessibilityIdentifier("scroll.lyrics")
                .onScrollPhaseChange { _, newPhase in
                    let isActivelyScrolling = (newPhase == .interacting || newPhase == .decelerating)
                    scrollActivity.setActivelyScrolling(isActivelyScrolling)
                    if isActivelyScrolling {
                        pauseAutoScrollTemporarily()
                    }
                }
                .onChange(of: scopedActiveIndex, initial: true) { oldIndex, newIndex in
                    guard lyrics.isSynced, isTrackCurrent, !scrollActivity.isManualScrolling, let newIndex,
                          newIndex < lyrics.lines.count
                    else { return }
                    let lineId = lyrics.lines[newIndex].id
                    guard lineId != lastScrolledLineId else { return }
                    let isInitialJump = (oldIndex == nil || lastScrolledLineId == nil)
                    lastScrolledLineId = lineId
                    let delta = if let oldIndex {
                        estimatedAnchorDelta(
                            from: oldIndex,
                            to: newIndex,
                            lyrics: lyrics,
                            dualRows: dualRows,
                            heightFraction: revealState.heightFraction,
                            subtitleLineHeight: subtitleLineHeight,
                        )
                    } else {
                        CGFloat(0)
                    }
                    lastLineSlideDelta = delta
                    lastLineSlideStartedAt = Date()
                    if isInitialJump {
                        lineSlideStart = nil
                        lineSlideFromAnchorY = 0.36
                        lastDualScrollAnchorY = 0.36
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            proxy.scrollTo(lineId, anchor: UnitPoint(x: 0.5, y: 0.36))
                        }
                    } else if dualAnimStart != nil || lineSlideStart != nil {
                        // Drive the line slide smoothly via the active frame loop so it never
                        // fights the dual height expansion (zero ghosts/overlaps) and never snaps.
                        let now = Date()
                        let baseAnchor = currentLineSlideAnchorY(at: now)
                        let startY = min(0.88, max(0.06, baseAnchor + delta))
                        lineSlideFromAnchorY = startY
                        lineSlideStart = now
                        lastDualScrollAnchorY = startY
                        lastDualScrollHeight = revealState.heightFraction
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            proxy.scrollTo(lineId, anchor: UnitPoint(x: 0.5, y: startY))
                        }
                    } else {
                        withAnimation(MotionTokens.lyricsSlide) {
                            proxy.scrollTo(lineId, anchor: UnitPoint(x: 0.5, y: 0.36))
                        }
                    }
                }
                .onChange(of: scrollActivity.isManualScrolling) { wasManual, isManual in
                    if isManual {
                        lineSlideStart = nil
                        return
                    }
                    guard wasManual, lyrics.isSynced else { return }
                    let targetLineId: String? = if let activeIndex, activeIndex < lyrics.lines.count {
                        lyrics.lines[activeIndex].id
                    } else {
                        lyrics.lines.first?.id
                    }
                    if let targetLineId {
                        lastScrolledLineId = targetLineId
                        if dualAnimStart != nil {
                            let now = Date()
                            lineSlideFromAnchorY = lastDualScrollAnchorY
                            lineSlideStart = now
                        } else {
                            withAnimation(MotionTokens.lyricsSlide) {
                                proxy.scrollTo(targetLineId, anchor: UnitPoint(x: 0.5, y: 0.36))
                            }
                        }
                    }
                }
                .onChange(of: isRenderActive) { wasActive, active in
                    guard !wasActive, active, lyrics.isSynced, !scrollActivity.isManualScrolling else { return }
                    let posMs = max(0, Int(playbackViewModel.interpolatedPositionMs) + currentOffsetMs)
                    guard let liveIndex = lyrics.activeLineIndex(at: posMs), liveIndex < lyrics.lines.count else { return }
                    let lineId = lyrics.lines[liveIndex].id
                    activeIndex = liveIndex
                    lastScrolledLineId = lineId
                    lineSlideStart = nil
                    lineSlideFromAnchorY = 0.36
                    lastDualScrollAnchorY = 0.36
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        proxy.scrollTo(lineId, anchor: UnitPoint(x: 0.5, y: 0.36))
                    }
                }
                .onChange(of: frameDate) { _, newDate in
                    guard lyrics.isSynced, !scrollActivity.isManualScrolling,
                          (dualAnimStart != nil || lineSlideStart != nil),
                          let activeIndex, activeIndex < lyrics.lines.count
                    else { return }
                    let anchorY = currentLineSlideAnchorY(at: newDate)
                    let heightChanged = abs(revealState.heightFraction - lastDualScrollHeight) >= 0.0005
                        || revealState.heightFraction <= 0.001
                        || revealState.heightFraction >= 0.999
                    let anchorChanged = abs(anchorY - lastDualScrollAnchorY) >= 0.0005
                    guard heightChanged || anchorChanged else { return }
                    lastDualScrollHeight = revealState.heightFraction
                    lastDualScrollAnchorY = anchorY
                    let lineId = lyrics.lines[activeIndex].id
                    lastScrolledLineId = lineId
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        proxy.scrollTo(lineId, anchor: UnitPoint(x: 0.5, y: anchorY))
                    }
                }
                .onChange(of: resolvedAboveActiveCount) { oldCount, newCount in
                    // When async translations arrive above/at the active line after dual subtitles
                    // have settled, gently re-anchor so row growth never pushes the active line down.
                    guard newCount != oldCount,
                          dualSettledEnabled,
                          dualAnimStart == nil,
                          lineSlideStart == nil,
                          lyrics.isSynced,
                          !scrollActivity.isManualScrolling,
                          let idx = activeIndex,
                          idx < lyrics.lines.count
                    else { return }
                    deferredDualReanchorTask?.cancel()
                    let targetLineId = lyrics.lines[idx].id
                    deferredDualReanchorTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(80))
                        guard !Task.isCancelled,
                              !scrollActivity.isManualScrolling,
                              dualAnimStart == nil,
                              lineSlideStart == nil,
                              let currentIdx = activeIndex,
                              currentIdx < lyrics.lines.count,
                              lyrics.lines[currentIdx].id == targetLineId
                        else { return }
                        withAnimation(MotionTokens.lyricsSlide) {
                            proxy.scrollTo(targetLineId, anchor: UnitPoint(x: 0.5, y: 0.36))
                        }
                    }
                }

                VStack(spacing: 10) {
                    if dualEnabled, let pairToInstall = translationStore.applePackNeedsDownloadPair {
                        LyricsGlassActionButton(
                            titleKey: "lyrics.offline_download",
                            systemImage: "arrow.down.circle",
                        ) {
                            offlineDownloadConfig = TranslationSession.Configuration(
                                source: Locale.Language(identifier: pairToInstall.source),
                                target: Locale.Language(identifier: pairToInstall.target),
                            )
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }

                    if lyrics.isSynced {
                        // Isolated leaf view observes `scrollActivity.isManualScrolling` so scroll-start
                        // and clicking Sync never invalidate `SyncedLyricsView` or any lyric rows.
                        LyricsSyncButtonOverlay(scrollActivity: scrollActivity) {
                            resumeTask?.cancel()
                            scrollActivity.isManualScrolling = false
                        }
                    }

                    if let lineText = activeInsightLine {
                        FloatingLyricInsightCard(
                            track: track,
                            lineText: lineText,
                            compact: compact,
                            onClose: dismissInsight,
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                    }
                }
                .padding(.horizontal, compact ? 10 : 18)
                .padding(.bottom, compact ? 10 : 20)
                .animation(MotionTokens.pill, value: activeInsightLine)
                .animation(MotionTokens.pill, value: translationStore.applePackNeedsDownloadPair)
            }
        }
        .translationTask(offlineDownloadConfig) { session in
            do {
                try await session.prepareTranslation()
                let sourceId = offlineDownloadConfig?.source?.minimalIdentifier ?? "en"
                let targetId = offlineDownloadConfig?.target?.minimalIdentifier ?? lyricsPrefs.effectiveTargetLanguage
                let pair = TranslationLanguagePair(
                    source: LyricsLanguageCatalog.normalize(sourceId),
                    target: LyricsLanguageCatalog.normalize(targetId),
                )
                await MainActor.run {
                    translationStore.markApplePackInstalled(pair: pair)
                    offlineDownloadConfig = nil
                    triggerDualSubtitlesIfNeeded(lyrics)
                }
            } catch {
                await MainActor.run {
                    offlineDownloadConfig = nil
                }
            }
        }
        .background {
            // Isolate both `positionRevision` observation and boundary scheduling per `.id(transitionKey)`
            // instance so an outgoing crossfading track can never cancel the incoming track's scheduler.
            LyricsPositionObserver(
                lyrics: lyrics,
                isActive: isRenderActive,
                offsetMs: currentOffsetMs,
            ) {
                syncActiveIndex(for: lyrics)
            }
        }
    }

    private func pauseAutoScrollTemporarily() {
        if !scrollActivity.isManualScrolling {
            scrollActivity.isManualScrolling = true
        }
        resumeTask?.cancel()
        resumeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            scrollActivity.isManualScrolling = false
        }
    }

    // MARK: - Placeholders

    private var loadingState: some View {
        LyricsSkeleton(compact: compact)
    }

    private func emptyState(symbol: String, title: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.white.opacity(0.38))
            Text(title)
                .font(.title3.weight(.medium))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }
}

// MARK: - Liquid Glass Floating Pill Button

/// Matches the Shuffle / In Library capsule buttons (`NSGlassEffectView.regular`, clear tint,
/// subtle white hover wash and gentle scale response).
private struct LyricsGlassActionButton: View {
    let titleKey: LocalizedStringKey
    let systemImage: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(titleKey)
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(.white.opacity(0.95))
            .padding(.horizontal, 15)
            .frame(height: 30)
            .contentShape(.capsule)
        }
        .buttonStyle(LyricsGlassActionButtonStyle(isHovered: isHovered))
        .onHover { isHovered = $0 }
        .animation(MotionTokens.hover, value: isHovered)
    }
}

private struct LyricsSyncButtonOverlay: View {
    let scrollActivity: LyricsScrollActivity
    let onSync: () -> Void

    var body: some View {
        let showSync = scrollActivity.isManualScrolling
        LyricsGlassActionButton(
            titleKey: "lyrics.sync_button",
            systemImage: "arrow.up.and.down.text.horizontal",
            action: onSync,
        )
        .opacity(showSync ? 1 : 0)
        .allowsHitTesting(showSync)
        .accessibilityHidden(!showSync)
        .animation(MotionTokens.fadeFast, value: showSync)
    }
}

@MainActor
private final class LyricsBoundaryScheduler {
    private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
    }

    func schedule(
        lyrics: TrackLyrics,
        isActive: Bool,
        isPlaying: Bool,
        offsetMs: Int,
        playbackViewModel: PlaybackViewModel,
        syncNow: @escaping @MainActor () -> Void,
    ) {
        task?.cancel()
        task = nil
        guard lyrics.isSynced, isActive, isPlaying else { return }
        task = Task { @MainActor [weak playbackViewModel] in
            while !Task.isCancelled,
                  let vm = playbackViewModel,
                  vm.isPlaying,
                  vm.currentTrackId == lyrics.trackId
            {
                // Sync BEFORE reading `msUntilNextLine` so if the MainActor delayed starting this
                // task across a line boundary (e.g. track start at ~300ms -> line 0 at 410ms),
                // we never skip that line and sleep 2s until the next one.
                syncNow()
                let posMs = max(0, Int(vm.interpolatedPositionMs) + offsetMs)
                guard let waitMs = lyrics.msUntilNextLine(after: posMs) else {
                    break
                }
                // Sleep precisely until the next line boundary (+10ms settle margin);
                // cap at 2s as a drift safety net while seeks/pauses cancel immediately via positionRevision.
                let sleepMs = min(waitMs + 10, 2000)
                do {
                    try await Task.sleep(for: .milliseconds(sleepMs))
                } catch {
                    break
                }
            }
        }
    }

    deinit {
        task?.cancel()
    }
}

private struct LyricsPositionObserver: View {
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    let lyrics: TrackLyrics
    let isActive: Bool
    let offsetMs: Int
    let onSync: () -> Void

    @State private var boundaryScheduler = LyricsBoundaryScheduler()

    private var scheduleKey: String {
        "\(lyrics.trackId)-\(lyrics.lines.count)-\(playbackViewModel.isPlaying)-\(playbackViewModel.currentTrackUri ?? "")-\(playbackViewModel.isAwaitingTrackSwitch)-\(isActive)-\(offsetMs)"
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: playbackViewModel.positionRevision) { _, _ in
                reschedule()
            }
            .task(id: scheduleKey) {
                reschedule()
            }
            .onDisappear {
                boundaryScheduler.cancel()
            }
    }

    private func reschedule() {
        onSync()
        boundaryScheduler.schedule(
            lyrics: lyrics,
            isActive: isActive,
            isPlaying: playbackViewModel.isPlaying,
            offsetMs: offsetMs,
            playbackViewModel: playbackViewModel,
            syncNow: onSync,
        )
    }
}

private struct LyricsGlassActionButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .glidifyGlassSurface(in: Capsule())
            .overlay(
                Capsule()
                    .fill(.white.opacity(configuration.isPressed ? 0.14 : (isHovered ? 0.08 : 0.0)))
                    .allowsHitTesting(false),
            )
            .scaleEffect(configuration.isPressed ? 0.97 : (isHovered ? 1.03 : 1.0))
            .animation(MotionTokens.press, value: configuration.isPressed)
    }
}

// MARK: - Vitrine Line Row

@Observable
private final class LyricsScrollActivity {
    /// Only read inside `LyricsSyncButtonOverlay.body` so toggling manual scroll never invalidates
    /// `SyncedLyricsView` or any `VitrineLyricLineRow`.
    var isManualScrolling = false
    @ObservationIgnored private(set) var isActivelyScrolling = false
    @ObservationIgnored private var hoveredLineId: String?
    @ObservationIgnored private var clearHoveredCallback: (() -> Void)?

    func setActivelyScrolling(_ active: Bool) {
        isActivelyScrolling = active
        if active, let clear = clearHoveredCallback {
            hoveredLineId = nil
            clearHoveredCallback = nil
            clear()
        }
    }

    func setHovered(lineId: String, clear: @escaping () -> Void) {
        if let prevId = hoveredLineId, prevId != lineId, let prevClear = clearHoveredCallback {
            prevClear()
        }
        hoveredLineId = lineId
        clearHoveredCallback = clear
    }

    func clearIfMatching(lineId: String) {
        guard hoveredLineId == lineId else { return }
        hoveredLineId = nil
        clearHoveredCallback = nil
    }
}

private struct VitrineLyricLineRow: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line.id == rhs.line.id
            && lhs.isActive == rhs.isActive
            && lhs.isFrozen == rhs.isFrozen
            && lhs.isPlaybackAnimating == rhs.isPlaybackAnimating
            && lhs.distance == rhs.distance
            && lhs.isSynced == rhs.isSynced
            && lhs.compact == rhs.compact
            && lhs.fontScale == rhs.fontScale
            && lhs.offsetMs == rhs.offsetMs
            && lhs.maxSubtitleWidth == rhs.maxSubtitleWidth
            && lhs.subtitleLineHeight == rhs.subtitleLineHeight
            && lhs.dualSubtitleText == rhs.dualSubtitleText
            && lhs.showsDualSkeleton == rhs.showsDualSkeleton
            && lhs.dualRevealState == rhs.dualRevealState
    }
    let line: TimedLyricLine
    let isActive: Bool
    var isFrozen: Bool = false
    let isPlaybackAnimating: Bool
    let distance: Int
    let isSynced: Bool
    let compact: Bool
    var fontScale: CGFloat = 1.0
    var offsetMs: Int = 0
    let maxSubtitleWidth: CGFloat
    let subtitleLineHeight: CGFloat
    let dualSubtitleText: String?
    let showsDualSkeleton: Bool
    let dualRevealState: DualRevealState
    let scrollActivity: LyricsScrollActivity
    let onTap: () -> Void
    let onRequestInsight: () -> Void

    @State private var isHovering = false

    private var fontSize: CGFloat {
        compact ? 19 : (30 * fontScale).rounded()
    }

    private var unsyncedFontSize: CGFloat {
        compact ? 15 : (22 * fontScale).rounded()
    }

    private var inactiveOpacity: Double {
        if !isSynced { return 0.9 }
        if isHovering { return 0.92 }
        switch distance {
        case 1: return 0.50
        case 2: return 0.36
        default: return 0.28
        }
    }

    var body: some View {
        let _ = PerfProbe.recordRender("VitrineLyricLineRow")
        Button(action: onTap) {
            VStack(alignment: line.isRtl ? .trailing : .leading, spacing: 0) {
                Group {
                    if line.isInstrumental {
                        if isActive {
                            ActiveBreakDotsLine(
                                startMs: line.startTimeMs,
                                endMs: line.endTimeMs,
                                fontSize: fontSize,
                                offsetMs: offsetMs,
                                isPlaybackAnimating: isPlaybackAnimating,
                            )
                            .padding(.vertical, compact ? 4 : 8)
                            .allowsHitTesting(false)
                        } else {
                            VitrineBreakDots(
                                isActive: false,
                                positionMs: line.startTimeMs,
                                startMs: line.startTimeMs,
                                endMs: line.endTimeMs,
                                fontSize: fontSize,
                            )
                            .padding(.vertical, compact ? 4 : 8)
                        }
                    } else if !line.words.isEmpty && isSynced {
                        // Active and inactive states share the exact same AppKit/CoreAnimation word
                        // layout so word coordinates, wrapping, baseline, and height never jump.
                        ActiveKaraokeWordLine(
                            words: line.words,
                            fontSize: fontSize,
                            isRtl: line.isRtl,
                            offsetMs: offsetMs,
                            isActive: isActive,
                            isFrozen: isFrozen,
                            inactiveOpacity: inactiveOpacity,
                            isPlaybackAnimating: isPlaybackAnimating,
                        )
                        .allowsHitTesting(false)
                    } else {
                        Text(line.rawText)
                            .font(.system(size: isSynced ? fontSize : unsyncedFontSize, weight: .bold))
                            .foregroundStyle(.white)
                            .opacity(isActive ? 1.0 : inactiveOpacity)
                            .animation(MotionTokens.fadeFast, value: inactiveOpacity)
                            .multilineTextAlignment(line.isRtl ? .trailing : .leading)
                            .lineSpacing(2)
                    }
                }

                if !line.isInstrumental, dualRevealState.isVisible, (dualSubtitleText?.isEmpty == false || showsDualSkeleton) {
                    let dualOpacity: Double = if isActive || !isSynced {
                        0.88
                    } else if isHovering {
                        0.82
                    } else {
                        inactiveOpacity * 0.88
                    }
                    let subtitleFontSize: CGFloat = compact ? 12 : (15 * fontScale).rounded()

                    DualSubtitleFadeContainer(
                        dualSubtitleText: dualSubtitleText,
                        showsDualSkeleton: showsDualSkeleton,
                        dualRevealState: dualRevealState,
                        sourceText: line.rawText,
                        maxWidth: maxSubtitleWidth,
                        fontSize: subtitleFontSize,
                        lineHeight: subtitleLineHeight,
                        topGap: compact ? 4 : 6,
                        isRtl: line.isRtl,
                        opacity: dualOpacity,
                    )
                    .animation(.easeOut(duration: 0.24), value: isActive)
                }
            }
            .frame(maxWidth: .infinity, alignment: line.isRtl ? .trailing : .leading)
            // Keep trailing room reserved permanently so hover badges never re-wrap long lines.
            .padding(.leading, line.isRtl && isSynced ? (compact ? 64 : 82) : (compact ? 8 : 12))
            .padding(.trailing, !line.isRtl && isSynced ? (compact ? 64 : 82) : (compact ? 8 : 12))
            .padding(.vertical, compact ? 4 : 6)
            .background(
                RoundedRectangle(cornerRadius: compact ? 9 : 12)
                    .fill(.white.opacity(isHovering && isSynced ? 0.08 : 0.0)),
            )
            .contentShape(.rect(cornerRadius: compact ? 9 : 12))
        }
        .buttonStyle(.plain)
        .overlay(alignment: line.isRtl ? .leading : .trailing) {
            if isHovering && !line.isInstrumental {
                HStack(spacing: 4) {
                    Button(action: onRequestInsight) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 24, height: 22)
                            .background(.white.opacity(0.18), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .help("lyrics.tooltip.translation")

                    if isSynced {
                        Text(verbatim: formatTrackTime(milliseconds: line.startTimeMs))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.white.opacity(0.14), in: .capsule)
                    }
                }
                .padding(.horizontal, compact ? 4 : 8)
                .transition(.opacity)
            }
        }
        .onHover { hovering in
            if hovering {
                guard !scrollActivity.isActivelyScrolling else { return }
                scrollActivity.setHovered(lineId: line.id) {
                    isHovering = false
                }
                if !isHovering { isHovering = true }
            } else {
                scrollActivity.clearIfMatching(lineId: line.id)
                if isHovering { isHovering = false }
            }
        }
        .animation(MotionTokens.fadeFast, value: isHovering)
    }
}

// MARK: - Minimal Liquid Glass Translation, Genius & Word Breakdown Card

private struct FloatingLyricInsightCard: View {
    let track: Track?
    let lineText: String
    let compact: Bool
    let onClose: () -> Void

    @Environment(\.openSettings) private var openSettings

    private let translationStore = LyricsTranslationStore.shared
    private let geniusStore = GeniusStore.shared
    private let wordStore = WordInsightStore.shared
    private let prefs = LyricsPreferences.shared

    @State private var translatedLine: String?
    @State private var isTranslatingLine = false
    @State private var translatedAnnotation: String?
    @State private var isTranslatingAnnotation = false
    @State private var selectedWordToken: String?
    @State private var detectedLineSource: String = "en"
    @State private var detectedAnnotationSource: String = "en"

    private var targetLanguage: String {
        prefs.effectiveTargetLanguage
    }

    private var geniusState: GeniusLookupState {
        guard let track else { return .notFound }
        return geniusStore.state(for: track.id)
    }

    private var wordTokens: [String] {
        WordInsightStore.tokenizeWords(from: lineText)
    }

    var body: some View {
        let isLineAlreadyTarget = LyricsTranslationStore.isLikelyTargetScriptFast(lineText, target: targetLanguage)
            || (detectedLineSource == targetLanguage && !isTranslatingLine)
        VStack(alignment: .leading, spacing: compact ? 7 : 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    if isLineAlreadyTarget {
                        Text(verbatim: lineText)
                            .font(.system(size: compact ? 13 : 15, weight: .semibold))
                            .foregroundStyle(.white)
                    } else {
                        if let translated = translatedLine ?? translationStore.translation(forLineText: lineText, trackId: track?.id, targetCode: targetLanguage) {
                            Text(verbatim: translated)
                                .font(.system(size: compact ? 13.5 : 15.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .fixedSize(horizontal: false, vertical: true)
                                .transition(.opacity)
                        } else if isTranslatingLine {
                            InsightTextSkeleton(lines: 1)
                        } else {
                            Text("lyrics.tooltip.translation_unavailable")
                                .font(.system(size: compact ? 12.5 : 14))
                                .foregroundStyle(.white.opacity(0.6))
                        }

                        interactiveWordTokensRow
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.70))
                        .frame(width: 24, height: 24)
                        .background(.white.opacity(0.10), in: .circle)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
            }

            if let token = selectedWordToken {
                WordBreakdownPanel(
                    wordToken: token,
                    lineText: lineText,
                    sourceCode: detectedLineSource,
                    targetCode: targetLanguage,
                    compact: compact,
                    onClose: {
                        withAnimation(MotionTokens.pill) {
                            selectedWordToken = nil
                        }
                    },
                )
                .id("\(token)-\(targetLanguage)")
                .transition(.asymmetric(
                    insertion: .opacity
                        .combined(with: .offset(y: 6))
                        .combined(with: .scale(scale: 0.985, anchor: .top)),
                    removal: .opacity.combined(with: .offset(y: -4)),
                ))
            }

            geniusFooter
        }
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.vertical, compact ? 10 : 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glidifyGlassSurface(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .modifier(InsightCardFallbackShadow())
        .contentShape(.rect(cornerRadius: 18))
        // Consume internal background taps so empty-space dismiss only closes on clicks outside the card.
        .onTapGesture {}
        .animation(MotionTokens.panel, value: selectedWordToken)
        .animation(MotionTokens.panel, value: geniusState)
        .task(id: "\(track?.id ?? "")|\(lineText)|\(targetLanguage)") {
            selectedWordToken = nil
            translatedAnnotation = nil
            translatedLine = nil
            await loadInsights()
        }
        .onChange(of: prefs.translateGeniusAnnotations) { _, enabled in
            if enabled {
                Task { await translateActiveAnnotationIfNeeded() }
            }
        }
    }

    @ViewBuilder
    private var interactiveWordTokensRow: some View {
        let tokens = wordTokens
        if tokens.isEmpty {
            Text(verbatim: lineText)
                .font(.system(size: compact ? 11 : 12))
                .foregroundStyle(.white.opacity(0.46))
        } else {
            WordWrapLayout(
                spaceWidth: compact ? 4 : 5,
                lineSpacing: 4,
                isRtl: false,
                joinedFlags: Array(repeating: false, count: tokens.count),
            ) {
                ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                    let cleanToken = WordInsightStore.sanitizeWord(token)
                    let isSelected = selectedWordToken?.caseInsensitiveCompare(cleanToken) == .orderedSame
                    ClickableInsightWordChip(
                        displayToken: token,
                        isSelected: isSelected,
                        compact: compact,
                    ) {
                        withAnimation(MotionTokens.pill) {
                            if isSelected {
                                selectedWordToken = nil
                            } else {
                                selectedWordToken = cleanToken
                            }
                        }
                        if !isSelected {
                            Task {
                                await wordStore.lookupIfNeeded(
                                    word: cleanToken,
                                    inLine: lineText,
                                    sourceCode: detectedLineSource,
                                    targetCode: targetLanguage,
                                )
                            }
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var geniusFooter: some View {
        switch geniusState {
        case .missingToken:
            HStack(spacing: 8) {
                Button {
                    openSettings()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Genius: \(String(localized: "soloist.open_settings"))")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.76))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.10), in: .capsule)
                }
                .buttonStyle(.plain)

                if let track, let webURL = GeniusStore.webSearchURL(trackName: track.name, artistName: track.artistName) {
                    Link(destination: webURL) {
                        Text("Genius ↗")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }

        case .idle, .loading:
            InsightTextSkeleton(lines: 2)

        case let .loaded(knowledge):
            let referent = knowledge.bestReferent(forLine: lineText)
            let rawBody = referent?.annotation ?? knowledge.songDescription
            if let rawBody, !rawBody.isEmpty {
                let cacheKey = referent.map { "genius-ref-\($0.id)" } ?? "genius-song-\(knowledge.songId)"
                let sameAsTarget = detectedAnnotationSource == targetLanguage
                let isShowingTranslation = !sameAsTarget && prefs.translateGeniusAnnotations && translatedAnnotation != nil
                let displayBody = isShowingTranslation ? (translatedAnnotation ?? rawBody) : rawBody
                let langKey = isShowingTranslation ? targetLanguage : detectedAnnotationSource
                let targetBadge = LyricsLanguageCatalog.shortBadge(for: targetLanguage)
                let sourceBadge = LyricsLanguageCatalog.shortBadge(for: detectedAnnotationSource)

                VStack(alignment: .leading, spacing: 6) {
                    ScrollView(.vertical, showsIndicators: false) {
                        ZStack(alignment: .topLeading) {
                            Text(verbatim: displayBody)
                                .font(.system(size: compact ? 11.5 : 12.5))
                                .foregroundStyle(.white.opacity(0.84))
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id("\(cacheKey)-\(langKey)")
                                .transition(.asymmetric(
                                    insertion: .opacity
                                        .combined(with: .offset(y: 6))
                                        .combined(with: .scale(scale: 0.985, anchor: .topLeading)),
                                    removal: .opacity
                                        .combined(with: .offset(y: -5)),
                                ))
                        }
                        .animation(MotionTokens.panel, value: langKey)
                    }
                    .frame(maxHeight: compact ? 64 : 104)

                    HStack(spacing: 8) {
                        if !sameAsTarget {
                            Button {
                                withAnimation(MotionTokens.panel) {
                                    prefs.translateGeniusAnnotations.toggle()
                                }
                            } label: {
                                Text(verbatim: prefs.translateGeniusAnnotations ? targetBadge : sourceBadge)
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white.opacity(prefs.translateGeniusAnnotations ? 0.95 : 0.65))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.white.opacity(prefs.translateGeniusAnnotations ? 0.22 : 0.10), in: .capsule)
                            }
                            .buttonStyle(.plain)

                            if isTranslatingAnnotation && prefs.translateGeniusAnnotations {
                                HStack(spacing: 5) {
                                    ProgressView().controlSize(.mini).tint(.white.opacity(0.65))
                                    Text("lyrics.tooltip.translating")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.white.opacity(0.50))
                                }
                                .transition(.opacity)
                            }
                        }

                        Spacer()

                        if let url = referent?.url ?? knowledge.songURL {
                            Link(destination: url) {
                                Text("Genius ↗")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.56))
                            }
                        }
                    }
                }
            } else {
                Text("lyrics.tooltip.genius_no_annotation")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.48))
            }

        case .notFound:
            EmptyView()

        case let .failed(message):
            Text(verbatim: message)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
        }
    }

    private func loadInsights() async {
        let src = LyricsTranslationStore.detectLanguageCode(lineText)
        let tgt = targetLanguage
        detectedLineSource = src
        isTranslatingLine = src != tgt
        async let lineTask = src != tgt
            ? translationStore.ensureLineTranslated(lineText, sourceHint: src, targetCode: tgt)
            : nil
        async let geniusTask: Void = {
            guard let track else { return }
            await geniusStore.loadIfNeeded(trackId: track.id, trackName: track.name, artistName: track.artistName)
        }()

        let lineResult = await lineTask
        withAnimation(MotionTokens.fadeFast) {
            translatedLine = lineResult
            isTranslatingLine = false
        }

        _ = await geniusTask
        await translateActiveAnnotationIfNeeded()
    }

    private func translateActiveAnnotationIfNeeded() async {
        guard let track,
              case let .loaded(knowledge) = geniusStore.state(for: track.id)
        else { return }

        let referent = knowledge.bestReferent(forLine: lineText)
        guard let body = referent?.annotation ?? knowledge.songDescription else { return }
        let src = LyricsTranslationStore.detectLanguageCode(body)
        let tgt = targetLanguage
        detectedAnnotationSource = src
        guard prefs.translateGeniusAnnotations, src != tgt else { return }

        let cacheKey = referent.map { "genius-ref-\($0.id)" } ?? "genius-song-\(knowledge.songId)"
        if let cached = translationStore.translatedAnnotation(forKey: cacheKey, source: src, target: tgt) {
            withAnimation(MotionTokens.panel) {
                translatedAnnotation = cached
            }
            return
        }
        isTranslatingAnnotation = true
        let translated = await translationStore.ensureLongTextTranslated(body, cacheKey: cacheKey, sourceHint: src, targetCode: tgt)
        withAnimation(MotionTokens.panel) {
            translatedAnnotation = translated
            isTranslatingAnnotation = false
        }
    }
}

private struct ClickableInsightWordChip: View {
    let displayToken: String
    let isSelected: Bool
    let compact: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: displayToken)
                .font(.system(size: compact ? 11.5 : 12.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(.white.opacity(isSelected ? 1.0 : (isHovering ? 0.90 : 0.62)))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.white.opacity(isSelected ? 0.24 : (isHovering ? 0.12 : 0.05))),
                )
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(.white.opacity(0.32), lineWidth: 0.75)
                    }
                }
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovering ? 1.03 : 1.0)
        .onHover { isHovering = $0 }
        .animation(MotionTokens.hover, value: isHovering)
        .animation(MotionTokens.hover, value: isSelected)
    }
}

private struct WordBreakdownPanel: View {
    let wordToken: String
    let lineText: String
    let sourceCode: String
    let targetCode: String
    let compact: Bool
    let onClose: () -> Void

    private let wordStore = WordInsightStore.shared
    private let dictionaryStore = OfflineDictionaryStore.shared
    @Environment(\.openSettings) private var openSettings

    private var offlineDictPairId: String? {
        FreeDictLanguageMap.pairId(from: sourceCode, to: targetCode)
    }

    private var canDownloadOfflineDict: Bool {
        guard let pairId = offlineDictPairId else { return false }
        return !dictionaryStore.isInstalled(pairId: pairId)
            && dictionaryStore.pairInfo(for: pairId) != nil
    }

    private var insight: WordInsightResult? {
        wordStore.result(for: wordToken, inLine: lineText, sourceCode: sourceCode, targetCode: targetCode)
    }

    private var isLoading: Bool {
        wordStore.isLoading(word: wordToken, inLine: lineText, sourceCode: sourceCode, targetCode: targetCode)
    }

    private var didFail: Bool {
        wordStore.didFail(word: wordToken, inLine: lineText, sourceCode: sourceCode, targetCode: targetCode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: insight?.lookupWord ?? wordToken.lowercased())
                    .font(.system(size: compact ? 12.5 : 13.5, weight: .bold))
                    .foregroundStyle(.white)

                if let phonetic = insight?.phonetic, !phonetic.isEmpty {
                    Text(verbatim: phonetic)
                        .font(.system(size: compact ? 11 : 11.5))
                        .foregroundStyle(.white.opacity(0.58))
                }

                if let pos = insight?.contextualPOS, !pos.isEmpty {
                    Text(verbatim: pos)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.84))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.14), in: .capsule)
                }

                if let lemma = insight?.lemma,
                   lemma.caseInsensitiveCompare(wordToken) != .orderedSame,
                   lemma.caseInsensitiveCompare(insight?.lookupWord ?? "") != .orderedSame
                {
                    Text(verbatim: "← \(lemma)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.52))
                }

                Spacer(minLength: 8)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 18, height: 18)
                        .background(.white.opacity(0.08), in: .circle)
                }
                .buttonStyle(.plain)
            }

            if let insight {
                VStack(alignment: .leading, spacing: 6) {
                    if !insight.translations.isEmpty {
                        Text(verbatim: insight.translations.joined(separator: "  •  "))
                            .font(.system(size: compact ? 12 : 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        HStack(spacing: 8) {
                            Text("lyrics.tooltip.translation_unavailable")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.white.opacity(0.52))
                            if canDownloadOfflineDict {
                                Button {
                                    openSettings()
                                } label: {
                                    Text("lyrics.settings.dictionary_download")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.88))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(.white.opacity(0.14), in: .capsule)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !insight.senses.isEmpty || !insight.corpusExamples.isEmpty {
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 7) {
                                ForEach(insight.senses) { sense in
                                    VStack(alignment: .leading, spacing: 2.5) {
                                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                                            if !sense.partOfSpeech.isEmpty {
                                                Text(verbatim: sense.partOfSpeech)
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(.white.opacity(0.54))
                                            }
                                            Text(verbatim: sense.definitionTranslated ?? sense.definitionSource)
                                                .font(.system(size: compact ? 11 : 11.5))
                                                .foregroundStyle(.white.opacity(0.84))
                                                .fixedSize(horizontal: false, vertical: true)
                                        }

                                        if sense.definitionTranslated != nil, !sense.definitionSource.isEmpty {
                                            Text(verbatim: sense.definitionSource)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.white.opacity(0.45))
                                                .fixedSize(horizontal: false, vertical: true)
                                        }

                                        if let example = sense.example {
                                            VStack(alignment: .leading, spacing: 1.5) {
                                                Text(verbatim: "“\(example.sourceText)”")
                                                    .font(.system(size: 10.5).italic())
                                                    .foregroundStyle(.white.opacity(0.76))
                                                    .fixedSize(horizontal: false, vertical: true)
                                                if let exTr = example.translatedText {
                                                    Text(verbatim: exTr)
                                                        .font(.system(size: 10.5))
                                                        .foregroundStyle(.white.opacity(0.52))
                                                        .fixedSize(horizontal: false, vertical: true)
                                                }
                                            }
                                            .padding(.leading, 8)
                                            .overlay(alignment: .leading) {
                                                Rectangle()
                                                    .fill(.white.opacity(0.22))
                                                    .frame(width: 2)
                                            }
                                            .padding(.top, 1)
                                        }

                                        if !sense.synonyms.isEmpty {
                                            Text(verbatim: "≈ \(sense.synonyms.joined(separator: ", "))")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.white.opacity(0.48))
                                                .lineLimit(1)
                                        }
                                    }
                                }

                                if insight.senses.allSatisfy({ $0.example == nil }), !insight.corpusExamples.isEmpty {
                                    ForEach(insight.corpusExamples) { ex in
                                        VStack(alignment: .leading, spacing: 1.5) {
                                            Text(verbatim: "“\(ex.sourceText)”")
                                                .font(.system(size: 10.5).italic())
                                                .foregroundStyle(.white.opacity(0.76))
                                                .fixedSize(horizontal: false, vertical: true)
                                            if let exTr = ex.translatedText {
                                                Text(verbatim: exTr)
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(.white.opacity(0.52))
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                        .padding(.leading, 8)
                                        .overlay(alignment: .leading) {
                                            Rectangle()
                                                .fill(.white.opacity(0.22))
                                                .frame(width: 2)
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: compact ? 105 : 150)
                    }
                }
                .transition(.opacity)
            } else if isLoading {
                InsightTextSkeleton(lines: 2)
            } else if didFail {
                HStack(spacing: 8) {
                    Text("lyrics.tooltip.translation_unavailable")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.56))
                    if canDownloadOfflineDict {
                        Button {
                            openSettings()
                        } label: {
                            Text("lyrics.settings.dictionary_download")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.88))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.white.opacity(0.14), in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                    Button("common.try_again") {
                        Task {
                            await wordStore.lookupIfNeeded(
                                word: wordToken,
                                inLine: lineText,
                                sourceCode: sourceCode,
                                targetCode: targetCode,
                                forceRetry: true,
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.14), in: .capsule)
                }
            } else {
                InsightTextSkeleton(lines: 2)
                    .task {
                        await wordStore.lookupIfNeeded(
                            word: wordToken,
                            inLine: lineText,
                            sourceCode: sourceCode,
                            targetCode: targetCode,
                        )
                    }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.08), in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.white.opacity(0.10), lineWidth: 0.6)
        }
        .animation(MotionTokens.pill, value: insight != nil)
    }
}

// MARK: - Word-by-Word Flow & Sweep (Vitrine KaraokeLines)

/// Unified word-by-word lyric line backed by pure CoreAnimation (`CATextLayer` + lazy
/// `CAGradientLayer` mask). Both active and inactive states share the exact same layout engine
/// and font line metrics so words never shift, re-wrap, or overlap when focus changes, while
/// word sweeps and critically damped lifts run at 60/120 Hz on WindowServer GPU with zero
/// `TimelineView` or `AttributeGraph` ticks.
struct ActiveKaraokeWordLine: View {
    let words: [TimedLyricWord]
    let fontSize: CGFloat
    let isRtl: Bool
    let offsetMs: Int
    let isActive: Bool
    var isFrozen: Bool = false
    let inactiveOpacity: Double
    let isPlaybackAnimating: Bool
    private let joinedFlags: [Bool]

    @Environment(PlaybackViewModel.self) private var playbackViewModel

    init(
        words: [TimedLyricWord],
        fontSize: CGFloat,
        isRtl: Bool,
        offsetMs: Int,
        isActive: Bool,
        isFrozen: Bool = false,
        inactiveOpacity: Double,
        isPlaybackAnimating: Bool,
    ) {
        self.words = words
        self.fontSize = fontSize
        self.isRtl = isRtl
        self.offsetMs = offsetMs
        self.isActive = isActive
        self.isFrozen = isFrozen
        self.inactiveOpacity = inactiveOpacity
        self.isPlaybackAnimating = isPlaybackAnimating
        self.joinedFlags = words.contains(where: \.joined) ? words.map(\.joined) : []
    }

    var body: some View {
        // Inactive or fading-out (frozen) lines intentionally avoid subscribing to
        // `positionRevision` / `isPlaying` so seeks/skips never hijack outgoing lyrics.
        let observePosition = isActive && !isFrozen
        let rev: UInt64 = observePosition ? playbackViewModel.positionRevision : 0
        // Read `isPlaying` directly alongside `positionRevision` so resuming never fires a
        // transient `playing=false` reschedule before the parent row re-renders.
        let livePlaying = observePosition ? (playbackViewModel.isPlaying && AppRenderLifecycle.shared.isWindowVisible) : isPlaybackAnimating
        let readPos: () -> Double = observePosition
            ? { [playbackViewModel] in Double(playbackViewModel.interpolatedPositionMs) }
            : { 0 }
        AppKitKaraokeLineRepresentable(
            words: words,
            joinedFlags: joinedFlags,
            fontSize: fontSize,
            isRtl: isRtl,
            offsetMs: offsetMs,
            isActive: isActive,
            isFrozen: isFrozen,
            inactiveOpacity: inactiveOpacity,
            isPlaybackAnimating: livePlaying,
            positionRevision: rev,
            readPositionMs: readPos,
        )
    }
}

private struct InsightCardFallbackShadow: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            // Native Liquid Glass casts its own continuous rounded shadow; layering a SwiftUI
            // `.shadow` on top creates a clipped rectangular bounding box around the card.
            content
        } else {
            content.shadow(color: .black.opacity(0.28), radius: 14, y: 6)
        }
    }
}

private struct AppKitKaraokeLineRepresentable: NSViewRepresentable {
    let words: [TimedLyricWord]
    let joinedFlags: [Bool]
    let fontSize: CGFloat
    let isRtl: Bool
    let offsetMs: Int
    let isActive: Bool
    let isFrozen: Bool
    let inactiveOpacity: Double
    let isPlaybackAnimating: Bool
    let positionRevision: UInt64
    let readPositionMs: () -> Double

    func makeNSView(context _: Context) -> AppKitKaraokeLineView {
        let view = AppKitKaraokeLineView()
        view.readLivePositionMs = readPositionMs
        view.configure(
            words: words,
            joinedFlags: joinedFlags,
            fontSize: fontSize,
            isRtl: isRtl,
            offsetMs: offsetMs,
            isActive: isActive,
            isFrozen: isFrozen,
            inactiveOpacity: inactiveOpacity,
            isPlaybackAnimating: isPlaybackAnimating,
            positionRevision: positionRevision,
            positionMs: max(0, readPositionMs() + Double(offsetMs)),
        )
        return view
    }

    func updateNSView(_ nsView: AppKitKaraokeLineView, context _: Context) {
        nsView.readLivePositionMs = readPositionMs
        nsView.configure(
            words: words,
            joinedFlags: joinedFlags,
            fontSize: fontSize,
            isRtl: isRtl,
            offsetMs: offsetMs,
            isActive: isActive,
            isFrozen: isFrozen,
            inactiveOpacity: inactiveOpacity,
            isPlaybackAnimating: isPlaybackAnimating,
            positionRevision: positionRevision,
            positionMs: max(0, readPositionMs() + Double(offsetMs)),
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AppKitKaraokeLineView, context _: Context) -> CGSize? {
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 1 {
            nsView.lastProposedWidth = proposedWidth
            let size = nsView.wrappedSize(for: proposedWidth)
            return CGSize(width: proposedWidth, height: size.height)
        }
        let fallback = nsView.lastProposedWidth > 1 ? nsView.lastProposedWidth : .infinity
        return nsView.wrappedSize(for: fallback)
    }
}

@MainActor
private final class AppKitKaraokeLineView: NSView {
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let solidWhiteCG = CGColor(colorSpace: srgbSpace, components: [1, 1, 1, 1]) ?? NSColor.white.cgColor
    // Must stay white RGB at alpha 0 so the sweep gradient never interpolates through dark gray.
    private static let clearWhiteCG = CGColor(colorSpace: srgbSpace, components: [1, 1, 1, 0]) ?? NSColor.white.withAlphaComponent(0).cgColor

    private final class WordLayers {
        let word: TimedLyricWord
        let attr: NSAttributedString
        let container: CALayer
        let dimText: CATextLayer
        var litGradient: CAGradientLayer?
        var litMask: CATextLayer?
        let naturalSize: CGSize
        private let layerFrame: CGRect
        private let isRtl: Bool
        private var currentScale: CGFloat
        var pausedSweepProgress: Double?
        var pausedLiftY: CGFloat?

        init(word: TimedLyricWord, font: NSFont, lineHeight: CGFloat, isRtl: Bool, scale: CGFloat, dimOpacity: Float) {
            self.word = word
            self.isRtl = isRtl
            self.currentScale = scale
            self.attr = NSAttributedString(
                string: word.text,
                attributes: [
                    .font: font,
                    .foregroundColor: NSColor.white,
                ],
            )
            let line = CTLineCreateWithAttributedString(attr)
            let rawW = CTLineGetTypographicBounds(line, nil, nil, nil)
            // Share one constant font lineHeight across every word so accented glyphs never shift baselines.
            let size = CGSize(width: ceil(rawW), height: lineHeight)
            self.naturalSize = size
            self.layerFrame = CGRect(x: 0, y: 0, width: size.width + 2, height: size.height + 2)

            container = CALayer()
            container.anchorPoint = .zero
            container.bounds = CGRect(origin: .zero, size: size)
            container.masksToBounds = false

            dimText = CATextLayer()
            dimText.string = attr
            dimText.contentsScale = scale
            dimText.isWrapped = false
            dimText.truncationMode = .none
            dimText.alignmentMode = .left
            dimText.opacity = dimOpacity
            dimText.frame = layerFrame

            container.addSublayer(dimText)
        }

        @discardableResult
        func ensureLitLayers() -> CAGradientLayer {
            if let existing = litGradient {
                return existing
            }
            let mask = CATextLayer()
            mask.string = attr
            mask.contentsScale = currentScale
            mask.isWrapped = false
            mask.truncationMode = .none
            mask.alignmentMode = .left
            mask.frame = layerFrame

            let gradient = CAGradientLayer()
            gradient.type = .axial
            gradient.colors = [
                AppKitKaraokeLineView.solidWhiteCG,
                AppKitKaraokeLineView.solidWhiteCG,
                AppKitKaraokeLineView.clearWhiteCG,
                AppKitKaraokeLineView.clearWhiteCG,
            ]
            gradient.locations = AppKitKaraokeLineView.sweepLocations(for: 0)
            gradient.startPoint = isRtl ? CGPoint(x: 1, y: 0.5) : CGPoint(x: 0, y: 0.5)
            gradient.endPoint = isRtl ? CGPoint(x: 0, y: 0.5) : CGPoint(x: 1, y: 0.5)
            gradient.frame = layerFrame
            gradient.mask = mask
            gradient.opacity = 0

            container.addSublayer(gradient)
            litMask = mask
            litGradient = gradient
            return gradient
        }

        func setScale(_ scale: CGFloat) {
            currentScale = scale
            dimText.contentsScale = scale
            litMask?.contentsScale = scale
        }
    }

    private static let liftAmount: CGFloat = 2.5
    private static let floatMinMs: Double = 700
    private static let floatLeadMs: Double = 80
    private static let feather: Double = 0.28
    private static let glowFromMs: Double = 900
    private static let glowFadeMs: Double = 450
    private static let deactivateDuration: CFTimeInterval = 0.24
    private static let dimOpacityActive: Float = 0.30

    private var wordLayers: [WordLayers] = []
    private var lineKey = ""
    private var joinedFlags: [Bool] = []
    private var fontSize: CGFloat = 19
    private var isRtl = false
    private var offsetMs = 0
    private var isActive = false
    private var isFrozen = false
    private var hasConfiguredOnce = false
    private var lastInactiveOpacity: Double = -1
    private var isPlaybackAnimating = false
    private var pausedFromPlayback = false
    private var pausedAtMediaTime: CFTimeInterval = 0
    private var pausedReportedPosMs: Double = -1
    private var lastPositionRevision: UInt64 = .max
    private var lastScheduledPosMs: Double = -1
    private var lastLaidOutWidth: CGFloat = -1
    private var cachedMeasureWidth: CGFloat = -1
    private var cachedFrames: [CGRect] = []
    private var cachedTotalSize: CGSize = .zero
    var lastProposedWidth: CGFloat = -1
    var readLivePositionMs: (() -> Double)?

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        cachedTotalSize.height > 0 ? cachedTotalSize : NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        let scale = window?.backingScaleFactor ?? 2.0
        for item in wordLayers {
            item.setScale(scale)
        }
        if isActive && !isFrozen && lastScheduledPosMs >= 0 {
            let livePos = readLivePositionMs.map { max(0, $0() + Double(offsetMs)) } ?? lastScheduledPosMs
            rescheduleAnimations(at: livePos, fadeInCompleted: false)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in wordLayers {
            item.setScale(scale)
        }
        CATransaction.commit()
    }

    func configure(
        words: [TimedLyricWord],
        joinedFlags: [Bool],
        fontSize: CGFloat,
        isRtl: Bool,
        offsetMs: Int,
        isActive: Bool,
        isFrozen: Bool,
        inactiveOpacity: Double,
        isPlaybackAnimating: Bool,
        positionRevision: UInt64,
        positionMs: Double,
    ) {
        let nextKey = "\(words.count)|\(words.first?.id ?? -1)|\(words.last?.id ?? -1)|\(Int((fontSize * 10).rounded()))|\(isRtl ? 1 : 0)"
        let needsRebuild = (nextKey != lineKey || wordLayers.count != words.count)
        let activeChanged = (!hasConfiguredOnce || self.isActive != isActive)
        let wasActiveBefore = self.isActive
        let wasPlaybackAnimating = self.isPlaybackAnimating
        let unfroze = (self.isFrozen && !isFrozen)
        let posRevChanged = (self.lastPositionRevision != positionRevision)
        let inactiveOpacityChanged = (!isActive && abs(lastInactiveOpacity - inactiveOpacity) > 0.005)
        let needsReschedule = isActive && !isFrozen && (
            needsRebuild
                || activeChanged
                || unfroze
                || wasPlaybackAnimating != isPlaybackAnimating
                || self.offsetMs != offsetMs
                || posRevChanged
        )

        self.hasConfiguredOnce = true
        self.joinedFlags = joinedFlags
        self.fontSize = fontSize
        self.isRtl = isRtl
        self.offsetMs = offsetMs
        self.isActive = isActive
        self.isFrozen = isFrozen
        self.lastInactiveOpacity = inactiveOpacity
        self.isPlaybackAnimating = isPlaybackAnimating
        self.lastPositionRevision = positionRevision
        if isActive && !isFrozen {
            self.lastScheduledPosMs = positionMs
        }

        if needsRebuild {
            lineKey = nextKey
            cachedMeasureWidth = -1
            lastLaidOutWidth = -1
            pausedFromPlayback = false
            pausedReportedPosMs = -1
            rebuildLayers(
                for: words,
                fontSize: fontSize,
                isRtl: isRtl,
                initialDimOpacity: isActive ? Self.dimOpacityActive : Float(inactiveOpacity),
            )
            invalidateIntrinsicContentSize()
            if bounds.width > 1 {
                applyLayout(for: bounds.width)
            }
        }

        if isFrozen {
            // Leave existing GPU sweep/lift animations running uninterrupted while outgoing lyrics
            // crossfade out; simply skip rescheduling so the next track's `0ms` never hijacks them.
            return
        }

        if isActive {
            if activeChanged && !needsRebuild {
                animateDimOpacity(to: Self.dimOpacityActive, duration: 0.20)
            }
            if needsReschedule {
                if !isPlaybackAnimating && wasPlaybackAnimating && !needsRebuild && !activeChanged {
                    // Freeze right on the live GPU presentation frame so pause never snaps backward/forward.
                    pauseInPlace(reportedPosMs: positionMs)
                } else if !isPlaybackAnimating && pausedFromPlayback && posRevChanged
                    && (CACurrentMediaTime() - pausedAtMediaTime) < 0.9
                    && abs(positionMs - pausedReportedPosMs) <= 700
                {
                    // Absorb late remote Connect position echo right after pausing so letters stay put.
                } else {
                    let driftMs = positionMs - pausedReportedPosMs
                    let resumeFromPaused = isPlaybackAnimating && !wasPlaybackAnimating && pausedFromPlayback
                        && abs(driftMs) <= 900
                    if isPlaybackAnimating {
                        pausedFromPlayback = false
                    } else if posRevChanged {
                        pausedFromPlayback = false
                    }
                    rescheduleAnimations(
                        at: positionMs,
                        fadeInCompleted: activeChanged && !wasActiveBefore,
                        resumeFromPaused: resumeFromPaused,
                        resumeAnchorPosMs: resumeFromPaused ? pausedReportedPosMs : nil,
                    )
                }
            }
        } else if activeChanged && wasActiveBefore && !needsRebuild {
            pausedFromPlayback = false
            transitionToInactive(targetOpacity: Float(inactiveOpacity))
        } else if inactiveOpacityChanged && !needsRebuild {
            animateDimOpacity(to: Float(inactiveOpacity), duration: 0.16)
        }
    }

    private func pauseInPlace(reportedPosMs: Double) {
        let now = layer?.convertTime(CACurrentMediaTime(), from: nil) ?? CACurrentMediaTime()
        let coastDuration: CFTimeInterval = 0.14
        let coastTiming = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        pausedFromPlayback = true
        pausedAtMediaTime = CACurrentMediaTime()
        pausedReportedPosMs = reportedPosMs
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in wordLayers {
            if let lit = item.litGradient {
                // Read exact progress from the running sweep clock so pausing never rolls back,
                // then coast forward a hair with easeOut instead of slamming dead in 1 frame.
                let runningSweep = lit.animation(forKey: "karaokeSweep") as? CAKeyframeAnimation
                let exactP: Double? = if let sweep = runningSweep, sweep.duration > 0.001 {
                    min(1.0, max(0.0, (now - sweep.beginTime) / sweep.duration))
                } else {
                    nil
                }
                let startLoc: [NSNumber] = exactP.map { Self.sweepLocations(for: $0) }
                    ?? (lit.presentation()?.locations ?? lit.locations ?? Self.sweepLocations(for: 0))
                let liveOpacity = lit.presentation()?.opacity ?? lit.opacity
                lit.removeAllAnimations()

                if let pNow = exactP, let sweep = runningSweep, pNow > 0.002, pNow < 0.995 {
                    let deltaP = min(0.065, 0.032 / max(sweep.duration, 0.18))
                    let settleP = min(1.0, pNow + deltaP)
                    let endLoc = Self.sweepLocations(for: settleP)
                    lit.locations = endLoc
                    let coast = CABasicAnimation(keyPath: "locations")
                    coast.fromValue = startLoc
                    coast.toValue = endLoc
                    coast.duration = coastDuration
                    coast.timingFunction = coastTiming
                    lit.add(coast, forKey: "pauseCoast")
                    item.pausedSweepProgress = settleP
                } else {
                    lit.locations = startLoc
                    item.pausedSweepProgress = exactP ?? Self.progressFromLocations(startLoc)
                }

                // Keep paused active words richly lit instead of freezing a mid-fade opacity < 1.
                let targetOpacity: Float = (Double(item.word.endTimeMs) - Double(item.word.startTimeMs) >= Self.glowFromMs && reportedPosMs >= Double(item.word.endTimeMs) + Self.glowFadeMs)
                    ? 0.94
                    : 1.0
                lit.opacity = targetOpacity
                if abs(liveOpacity - targetOpacity) > 0.01 {
                    let opSettle = CABasicAnimation(keyPath: "opacity")
                    opSettle.fromValue = liveOpacity
                    opSettle.toValue = targetOpacity
                    opSettle.duration = coastDuration
                    opSettle.timingFunction = coastTiming
                    lit.add(opSettle, forKey: "pauseOpacitySettle")
                }
            }
            let liveTransform = item.container.presentation()?.transform ?? item.container.transform
            let liveY = liveTransform.m42
            item.container.removeAllAnimations()
            item.container.transform = liveTransform
            item.pausedLiftY = liveY
        }
        CATransaction.commit()
    }

    private static func progressFromLocations(_ locations: [NSNumber]?) -> Double? {
        guard let locations, locations.count >= 3 else { return nil }
        let edgeStart = locations[1].doubleValue
        let edgeEnd = locations[2].doubleValue
        if edgeEnd <= 0.0001 { return 0.0 }
        if edgeStart >= 0.9999 { return 1.0 }
        let rawStart: Double = if edgeStart > 0.0001 && edgeEnd < 0.9999 {
            0.5 * (edgeStart + (edgeEnd - feather))
        } else if edgeEnd < 0.9999 {
            edgeEnd - feather
        } else {
            edgeStart
        }
        return min(1.0, max(0.0, (rawStart + feather) / (1.0 + feather)))
    }

    private func rebuildLayers(for words: [TimedLyricWord], fontSize: CGFloat, isRtl: Bool, initialDimOpacity: Float) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for old in wordLayers {
            old.container.removeFromSuperlayer()
        }
        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let lineHeight = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        var built: [WordLayers] = []
        built.reserveCapacity(words.count)
        for word in words {
            let item = WordLayers(
                word: word,
                font: font,
                lineHeight: lineHeight,
                isRtl: isRtl,
                scale: scale,
                dimOpacity: initialDimOpacity,
            )
            layer?.addSublayer(item.container)
            built.append(item)
        }
        wordLayers = built
        CATransaction.commit()
    }

    func wrappedSize(for maxWidth: CGFloat) -> CGSize {
        computeLayout(maxWidth: maxWidth)
        return cachedTotalSize
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1 else { return }
        let width = (lastProposedWidth > 1 && abs(bounds.width - lastProposedWidth) <= 1.5)
            ? lastProposedWidth
            : bounds.width
        applyLayout(for: width)
    }

    private func applyLayout(for width: CGFloat) {
        guard abs(lastLaidOutWidth - width) > 0.5 else { return }
        lastLaidOutWidth = width
        computeLayout(maxWidth: width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, item) in wordLayers.enumerated() where index < cachedFrames.count {
            let frame = cachedFrames[index]
            let x = isRtl ? (width - frame.maxX) : frame.minX
            item.container.position = CGPoint(x: x, y: frame.minY)
        }
        CATransaction.commit()
    }

    private func computeLayout(maxWidth: CGFloat) {
        guard abs(cachedMeasureWidth - maxWidth) > 0.5 || cachedFrames.count != wordLayers.count else {
            return
        }
        let spaceWidth = fontSize * 0.26
        let lineSpacing: CGFloat = 2
        var frames: [CGRect] = []
        frames.reserveCapacity(wordLayers.count)

        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for index in wordLayers.indices {
            let size = wordLayers[index].naturalSize
            let isJoined = index < joinedFlags.count ? joinedFlags[index] : false
            let lead = (x > 0 && !isJoined) ? spaceWidth : 0
            if x > 0 && x + lead + size.width > maxWidth + 0.5 {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            let actualLead = (x > 0 && !isJoined) ? spaceWidth : 0
            x += actualLead
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width
            rowHeight = max(rowHeight, size.height)
            maxUsedWidth = max(maxUsedWidth, x)
        }

        cachedMeasureWidth = maxWidth
        cachedFrames = frames
        cachedTotalSize = CGSize(width: maxUsedWidth, height: wordLayers.isEmpty ? 0 : (y + rowHeight))
    }

    private func animateDimOpacity(to target: Float, duration: CFTimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in wordLayers {
            let live = item.dimText.presentation()?.opacity ?? item.dimText.opacity
            item.dimText.removeAnimation(forKey: "dimFade")
            item.dimText.opacity = target
            if abs(live - target) > 0.005 {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = live
                anim.toValue = target
                anim.duration = duration
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                item.dimText.add(anim, forKey: "dimFade")
            }
        }
        CATransaction.commit()
    }

    private func transitionToInactive(targetOpacity: Float) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for item in wordLayers {
            // Freeze lit mask progress at its live frame while smoothly dissolving out to avoid a flash.
            if let lit = item.litGradient {
                let liveLoc = lit.presentation()?.locations ?? lit.locations
                let liveOpacity = lit.presentation()?.opacity ?? lit.opacity
                lit.removeAllAnimations()
                lit.locations = liveLoc
                lit.opacity = 0.0
                if liveOpacity > 0.005 {
                    let fadeOut = CABasicAnimation(keyPath: "opacity")
                    fadeOut.fromValue = liveOpacity
                    fadeOut.toValue = 0.0
                    fadeOut.duration = Self.deactivateDuration
                    fadeOut.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    lit.add(fadeOut, forKey: "litFadeOut")
                }
            }

            let liveDim = item.dimText.presentation()?.opacity ?? item.dimText.opacity
            item.dimText.removeAnimation(forKey: "dimFade")
            item.dimText.opacity = targetOpacity
            if abs(liveDim - targetOpacity) > 0.005 {
                let dimAnim = CABasicAnimation(keyPath: "opacity")
                dimAnim.fromValue = liveDim
                dimAnim.toValue = targetOpacity
                dimAnim.duration = Self.deactivateDuration
                dimAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                item.dimText.add(dimAnim, forKey: "dimFade")
            }

            let liveY = item.container.presentation()?.transform.m42 ?? item.container.transform.m42
            item.container.removeAllAnimations()
            item.container.transform = CATransform3DIdentity
            if abs(liveY) > 0.05 {
                let settle = CABasicAnimation(keyPath: "transform.translation.y")
                settle.fromValue = liveY
                settle.toValue = 0.0
                settle.duration = Self.deactivateDuration
                settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
                item.container.add(settle, forKey: "settleLift")
            }
        }

        CATransaction.commit()
    }

    private func rescheduleAnimations(
        at posMs: Double,
        fadeInCompleted: Bool,
        resumeFromPaused: Bool = false,
        resumeAnchorPosMs: Double? = nil,
    ) {
        let now = layer?.convertTime(CACurrentMediaTime(), from: nil) ?? CACurrentMediaTime()
        let k1 = Self.feather / (1.0 + Self.feather)
        let k2 = 1.0 / (1.0 + Self.feather)
        let locKeyframes: [[NSNumber]] = [
            [0.0, 0.0, 0.0, 1.0],
            [0.0, 0.0, NSNumber(value: Self.feather), 1.0],
            [0.0, NSNumber(value: 1.0 - Self.feather), 1.0, 1.0],
            [0.0, 1.0, 1.0, 1.0],
        ]
        // When resuming from a pre-paused launch state, remote Connect can jump +300..800ms ahead.
        // Instead of snapping 2 short words white in 1 frame, sweep through them cleanly at catch-up speed.
        let catchUpFromMs: Double? = if let anchor = resumeAnchorPosMs, (posMs - anchor) > 220 {
            anchor
        } else {
            nil
        }
        var catchUpCursorSec: Double = 0

        if !isPlaybackAnimating {
            pausedFromPlayback = true
            pausedAtMediaTime = CACurrentMediaTime()
            pausedReportedPosMs = posMs
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for item in wordLayers {
            let lit = item.ensureLitLayers()
            // If resumed mid-brake (rapid double-tap Space), continue from the live coast frame.
            let liveCoastP: Double? = (resumeFromPaused && lit.animation(forKey: "pauseCoast") != nil)
                ? Self.progressFromLocations(lit.presentation()?.locations)
                : nil
            let savedSweepP = resumeFromPaused ? (liveCoastP ?? item.pausedSweepProgress) : nil
            let savedLiftY = resumeFromPaused ? item.pausedLiftY : nil
            item.pausedSweepProgress = nil
            item.pausedLiftY = nil
            lit.removeAllAnimations()
            item.container.removeAllAnimations()

            let startMs = Double(item.word.startTimeMs)
            let endMs = Double(item.word.endTimeMs)
            let spanMs = max(endMs - startMs, 1)
            let spanSec = spanMs / 1000.0
            let liftDurSec = max(spanMs, Self.floatMinMs) / 1000.0

            let sweepProgress = min(max((posMs - startMs) / spanMs, 0), 1)
            let effectivePosMs: Double = if let savedSweepP, savedSweepP > 0.001, savedSweepP < 0.999 {
                startMs + savedSweepP * spanMs
            } else {
                posMs
            }
            let xLift = max(0, effectivePosMs - startMs + Self.floatLeadMs) / max(spanMs, Self.floatMinMs) * 5.0
            let exactLift = Self.liftAmount * CGFloat(1.0 - (1.0 + xLift) * exp(-xLift))

            guard isPlaybackAnimating else {
                lit.locations = Self.sweepLocations(for: sweepProgress)
                lit.opacity = 1.0
                item.container.transform = CATransform3DMakeTranslation(0, -exactLift, 0)
                item.pausedSweepProgress = sweepProgress
                item.pausedLiftY = -exactLift
                continue
            }

            // Drive catch-up words strictly sequentially through one moving cursor so two words
            // never sweep or lift simultaneously when resuming from a stale paused anchor.
            var scheduledLiftDelaySec: Double?
            if (savedSweepP ?? sweepProgress) >= 0.999 && (resumeFromPaused || posMs >= endMs) {
                lit.locations = [0.0, 1.0, 1.0, 1.0]
            } else if let catchUpFromMs,
                      (savedSweepP ?? 0) < 0.999,
                      endMs > catchUpFromMs,
                      startMs < posMs
            {
                let startP = savedSweepP ?? min(1.0, max(0.0, (catchUpFromMs - startMs) / spanMs))
                let remFrac = max(0.05, 1.0 - startP)
                let remSec = max(0.07, spanSec * remFrac * 0.35)
                let fullCompressed = remSec / remFrac
                let wordBeginSec = catchUpCursorSec
                lit.locations = Self.sweepLocations(for: startP)
                let sweep = CAKeyframeAnimation(keyPath: "locations")
                sweep.values = locKeyframes
                sweep.keyTimes = [0.0, NSNumber(value: k1), NSNumber(value: k2), 1.0]
                sweep.calculationMode = .linear
                sweep.duration = fullCompressed
                sweep.beginTime = now + wordBeginSec - startP * fullCompressed
                sweep.fillMode = .both
                sweep.isRemovedOnCompletion = false
                lit.add(sweep, forKey: "karaokeSweep")
                scheduledLiftDelaySec = max(0.0, wordBeginSec - 0.03)
                catchUpCursorSec += remSec
            } else if let savedSweepP, savedSweepP > 0.001, savedSweepP < 0.999 {
                // Resume right from the frozen subpixel so unpausing never jumps forward/backward.
                lit.locations = Self.sweepLocations(for: savedSweepP)
                let sweep = CAKeyframeAnimation(keyPath: "locations")
                sweep.values = locKeyframes
                sweep.keyTimes = [0.0, NSNumber(value: k1), NSNumber(value: k2), 1.0]
                sweep.calculationMode = .linear
                sweep.duration = spanSec
                sweep.beginTime = now - savedSweepP * spanSec
                sweep.fillMode = .both
                sweep.isRemovedOnCompletion = false
                lit.add(sweep, forKey: "karaokeSweep")
            } else if posMs >= endMs {
                lit.locations = [0.0, 1.0, 1.0, 1.0]
            } else {
                let normalDelay = (startMs - effectivePosMs) / 1000.0
                let delaySec = catchUpFromMs != nil ? max(catchUpCursorSec, normalDelay) : normalDelay
                lit.locations = [0.0, 0.0, 0.0, 1.0]
                let sweep = CAKeyframeAnimation(keyPath: "locations")
                sweep.values = locKeyframes
                sweep.keyTimes = [0.0, NSNumber(value: k1), NSNumber(value: k2), 1.0]
                sweep.calculationMode = .linear
                sweep.duration = spanSec
                sweep.beginTime = now + delaySec
                sweep.fillMode = .both
                sweep.isRemovedOnCompletion = false
                lit.add(sweep, forKey: "karaokeSweep")
                if catchUpFromMs != nil && catchUpCursorSec > normalDelay {
                    scheduledLiftDelaySec = max(0.0, delaySec - 0.03)
                }
            }

            // Subtle shimmer fade on long held words (>= 900 ms).
            if spanMs >= Self.glowFromMs && posMs < endMs + Self.glowFadeMs {
                lit.opacity = 1.0
                if fadeInCompleted && posMs >= endMs {
                    let fadeIn = CABasicAnimation(keyPath: "opacity")
                    fadeIn.fromValue = 0.0
                    fadeIn.toValue = 1.0
                    fadeIn.duration = 0.18
                    fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    lit.add(fadeIn, forKey: "litFadeIn")
                }
                let settle = CABasicAnimation(keyPath: "opacity")
                settle.fromValue = 1.0
                settle.toValue = 0.94
                settle.duration = Self.glowFadeMs / 1000.0
                settle.beginTime = now + (endMs - effectivePosMs) / 1000.0
                settle.fillMode = .both
                settle.isRemovedOnCompletion = false
                lit.add(settle, forKey: "karaokeGlowFade")
            } else {
                let targetOp: Float = (spanMs >= Self.glowFromMs && posMs >= endMs + Self.glowFadeMs) ? 0.94 : 1.0
                lit.opacity = targetOp
                if fadeInCompleted && posMs > startMs {
                    let fadeIn = CABasicAnimation(keyPath: "opacity")
                    fadeIn.fromValue = 0.0
                    fadeIn.toValue = targetOp
                    fadeIn.duration = 0.18
                    fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    lit.add(fadeIn, forKey: "litFadeIn")
                }
            }

            // 2. Critically damped GPU vertical lift (`omega = 5/T` -> exact `1 - (1+x)*exp(-x)`).
            let liftDelaySec = scheduledLiftDelaySec ?? ((startMs - Self.floatLeadMs - effectivePosMs) / 1000.0)
            let omega = 5.0 / liftDurSec
            let spring = CASpringAnimation(keyPath: "transform.translation.y")
            spring.mass = 1.0
            spring.stiffness = omega * omega
            spring.damping = 2.0 * omega
            spring.initialVelocity = 0.0
            spring.toValue = -Double(Self.liftAmount)
            if let savedLiftY, savedLiftY < -0.05 {
                if savedLiftY <= -Self.liftAmount + 0.05 {
                    item.container.transform = CATransform3DMakeTranslation(0, -Self.liftAmount, 0)
                } else {
                    // Continue smoothly upward from the paused height instead of dropping back to 0.
                    spring.fromValue = Double(savedLiftY)
                    spring.duration = spring.settlingDuration
                    spring.fillMode = .both
                    spring.isRemovedOnCompletion = false
                    spring.beginTime = now
                    item.container.transform = CATransform3DMakeTranslation(0, -Self.liftAmount, 0)
                    item.container.add(spring, forKey: "karaokeLift")
                }
            } else {
                spring.fromValue = 0.0
                spring.duration = spring.settlingDuration
                spring.fillMode = .both
                spring.isRemovedOnCompletion = false
                let liftElapsed = -liftDelaySec
                if liftElapsed >= spring.settlingDuration {
                    item.container.transform = CATransform3DMakeTranslation(0, -Self.liftAmount, 0)
                } else {
                    item.container.transform = CATransform3DIdentity
                    spring.beginTime = now + liftDelaySec
                    item.container.add(spring, forKey: "karaokeLift")
                }
            }
        }

        CATransaction.commit()
    }

    private static func sweepLocations(for progress: Double) -> [NSNumber] {
        let p = min(1.0, max(0.0, progress))
        let rawStart = p * (1.0 + feather) - feather
        let edgeStart = min(1.0, max(0.0, rawStart))
        let edgeEnd = min(1.0, max(0.0, rawStart + feather))
        return [0.0, NSNumber(value: edgeStart), NSNumber(value: edgeEnd), 1.0]
    }
}

struct ActiveBreakDotsLine: View {
    let startMs: Int
    let endMs: Int
    let fontSize: CGFloat
    let offsetMs: Int
    let isPlaybackAnimating: Bool

    @Environment(PlaybackViewModel.self) private var playbackViewModel

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaybackAnimating)) { _ in
            VitrineBreakDots(
                isActive: true,
                positionMs: max(0, Int(playbackViewModel.interpolatedPositionMs) + offsetMs),
                startMs: startMs,
                endMs: endMs,
                fontSize: fontSize,
            )
        }
    }
}

struct StaticKaraokeWordFlow: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fontSize == rhs.fontSize
            && lhs.isRtl == rhs.isRtl
            && lhs.words.count == rhs.words.count
            && lhs.words.first?.id == rhs.words.first?.id
            && lhs.words.last?.id == rhs.words.last?.id
    }

    let words: [TimedLyricWord]
    let fontSize: CGFloat
    let isRtl: Bool

    var body: some View {
        let joinedFlags = words.contains(where: \.joined) ? words.map(\.joined) : []
        WordWrapLayout(
            spaceWidth: fontSize * 0.26,
            lineSpacing: 2,
            isRtl: isRtl,
            joinedFlags: joinedFlags,
            fontSize: fontSize,
        ) {
            ForEach(words) { word in
                Text(word.text)
                    .font(.system(size: fontSize, weight: .bold))
            }
        }
        .foregroundStyle(.white)
    }
}

/// Custom SwiftUI Layout that wraps word views onto rows, respecting `joined` flags
/// (no space before CJK syllables or split tokens) and RTL alignment.
private struct WordWrapLayout: Layout {
    struct Cache {
        var sizes: [CGSize] = []
        var maxWidth: CGFloat = -1
        var cachedFontSize: CGFloat = -1
        var frames: [CGRect] = []
        var totalSize: CGSize = .zero
    }

    let spaceWidth: CGFloat
    let lineSpacing: CGFloat
    let isRtl: Bool
    let joinedFlags: [Bool]
    var fontSize: CGFloat = 0

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: subviews.map { $0.sizeThatFits(.unspecified) }, cachedFontSize: fontSize)
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        if cache.sizes.count != subviews.count || abs(cache.cachedFontSize - fontSize) > 0.1 {
            cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
            cache.cachedFontSize = fontSize
            cache.maxWidth = -1
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        ensureLayout(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        if let proposedWidth = proposal.width {
            return CGSize(width: min(cache.totalSize.width, proposedWidth), height: cache.totalSize.height)
        }
        return cache.totalSize
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        ensureLayout(maxWidth: bounds.width, subviews: subviews, cache: &cache)
        for (index, subview) in subviews.enumerated() where index < cache.frames.count {
            let frame = cache.frames[index]
            let x = isRtl ? (bounds.maxX - frame.maxX) : (bounds.minX + frame.minX)
            subview.place(
                at: CGPoint(x: x, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size),
            )
        }
    }

    private func ensureLayout(maxWidth: CGFloat, subviews: Subviews, cache: inout Cache) {
        if cache.sizes.count != subviews.count || abs(cache.cachedFontSize - fontSize) > 0.1 {
            cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
            cache.cachedFontSize = fontSize
            cache.maxWidth = -1
        }
        guard abs(cache.maxWidth - maxWidth) > 0.5 || cache.frames.count != subviews.count else {
            return
        }
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)

        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for index in 0 ..< cache.sizes.count {
            let size = cache.sizes[index]
            let isJoined = index < joinedFlags.count ? joinedFlags[index] : false
            let lead = (x > 0 && !isJoined) ? spaceWidth : 0

            if x > 0 && x + lead + size.width > maxWidth {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }

            let actualLead = x > 0 && !isJoined ? spaceWidth : 0
            x += actualLead
            let rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
            frames.append(rect)
            x += size.width
            rowHeight = max(rowHeight, size.height)
            maxUsedWidth = max(maxUsedWidth, x)
        }

        cache.maxWidth = maxWidth
        cache.frames = frames
        cache.totalSize = CGSize(width: maxUsedWidth, height: cache.sizes.isEmpty ? 0 : (y + rowHeight))
    }
}

// MARK: - Vitrine Instrumental Dots

struct VitrineBreakDots: View {
    let isActive: Bool
    let positionMs: Int
    let startMs: Int
    let endMs: Int
    let fontSize: CGFloat

    var body: some View {
        let dotSize = fontSize * 0.50
        let dotGap = fontSize * 0.27
        let span = max(endMs - startMs, 1)
        let progress = isActive ? min(max(Double(positionMs - startMs) / Double(span), 0), 1) : 0
        let breath = isActive ? (0.85 + 0.27 * (0.5 + 0.5 * sin(Double(positionMs) / 636.0))) : 0.85

        HStack(spacing: dotGap) {
            ForEach(0 ..< 3, id: \.self) { idx in
                let segStart = Double(idx) / 3.0
                let segEnd = Double(idx + 1) / 3.0
                let rawFill = isActive ? min(max((progress - segStart) / (segEnd - segStart), 0), 1) : 0
                let easedFill = rawFill * rawFill * (3.0 - 2.0 * rawFill)
                let wave = isActive
                    ? (0.92 + 0.14 * (0.5 + 0.5 * sin(Double(positionMs) / 420.0 - Double(idx) * 0.85)))
                    : 0.88
                let opacity = isActive ? (0.28 + 0.68 * easedFill) : 0.25
                let scale = isActive ? (wave * (0.94 + 0.14 * easedFill)) : breath * 0.90

                Circle()
                    .fill(.white.opacity(opacity))
                    .shadow(color: .white.opacity(0.45 * easedFill), radius: 5 * easedFill)
                    .frame(width: dotSize, height: dotSize)
                    .scaleEffect(scale)
            }
        }
    }
}

// MARK: - Dual Subtitle Fade-In & Smart Skeleton

private struct DualHeightScaleLayout: Layout {
    struct Cache {
        var width: CGFloat = -1
        var contentKey: String = ""
        var natural: CGSize = .zero
    }

    let fraction: CGFloat
    let contentKey: String

    func makeCache(subviews _: Subviews) -> Cache { Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        if fraction <= 0.001 {
            return CGSize(width: proposal.width ?? 0, height: 0)
        }
        let propWidth = proposal.width ?? -1
        if cache.width < 0 || abs(cache.width - propWidth) > 0.5 || cache.contentKey != contentKey {
            cache.width = propWidth
            cache.contentKey = contentKey
            cache.natural = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        }
        let natural = cache.natural
        let clampedWidth = proposal.width.map { min(natural.width, $0) } ?? natural.width
        if fraction >= 0.999 {
            return CGSize(width: clampedWidth, height: natural.height)
        }
        // Keep exact continuous height so 30+ rows above the active line never step together.
        return CGSize(width: clampedWidth, height: natural.height * fraction)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard let subview = subviews.first, fraction > 0.001 else { return }
        if cache.width < 0 || abs(cache.width - bounds.width) > 0.5 || cache.contentKey != contentKey {
            cache.width = bounds.width
            cache.contentKey = contentKey
            cache.natural = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        }
        let natural = cache.natural
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: natural.width, height: natural.height),
        )
    }
}

private extension SyncedLyricsView {
    static var cachedLineHeights: [CGFloat: CGFloat] = [:]

    static func cachedSubtitleLineHeight(fontSize: CGFloat) -> CGFloat {
        if let hit = cachedLineHeights[fontSize] { return hit }
        let nsFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let computed = ceil(nsFont.ascender - nsFont.descender + nsFont.leading)
        cachedLineHeights[fontSize] = computed
        return computed
    }
}

private struct DualRevealState: Equatable {
    let heightFraction: CGFloat
    let textOpacity: Double
    let offsetY: CGFloat
    let isAnimating: Bool

    var isVisible: Bool {
        heightFraction > 0.001 || textOpacity > 0.001
    }

    static let shown = DualRevealState(
        heightFraction: 1.0,
        textOpacity: 1.0,
        offsetY: 0,
        isAnimating: false,
    )

    static let hidden = DualRevealState(
        heightFraction: 0.0,
        textOpacity: 0.0,
        offsetY: 0,
        isAnimating: false,
    )
}

private struct DualSubtitleFadeContainer: View {
    let dualSubtitleText: String?
    let showsDualSkeleton: Bool
    let dualRevealState: DualRevealState
    let sourceText: String
    let maxWidth: CGFloat
    let fontSize: CGFloat
    let lineHeight: CGFloat
    let topGap: CGFloat
    let isRtl: Bool
    let opacity: Double

    var body: some View {
        let contentKey = dualSubtitleText ?? (showsDualSkeleton ? "__skeleton__" : "")
        DualHeightScaleLayout(fraction: dualRevealState.heightFraction, contentKey: contentKey) {
            ZStack(alignment: isRtl ? .trailing : .leading) {
                if let dualSubtitleText, !dualSubtitleText.isEmpty {
                    Text(dualSubtitleText)
                        .font(.system(size: fontSize, weight: .semibold))
                        .foregroundStyle(.white.opacity(opacity))
                        .multilineTextAlignment(isRtl ? .trailing : .leading)
                        .transition(.opacity)
                } else if showsDualSkeleton {
                    DualSubtitleSkeleton(
                        sourceText: sourceText,
                        maxWidth: maxWidth,
                        fontSize: fontSize,
                        lineHeight: lineHeight,
                        isRtl: isRtl,
                        opacity: opacity,
                    )
                    .equatable()
                    .transition(.opacity)
                }
            }
            .padding(.top, topGap)
            .opacity(dualRevealState.textOpacity)
            .offset(y: dualRevealState.offsetY)
            .animation(MotionTokens.fade, value: dualSubtitleText != nil)
        }
        .clipped()
        .transaction { tx in
            if dualRevealState.isAnimating {
                tx.animation = nil
            }
        }
    }
}

private struct DualSubtitleSkeleton: View, Equatable {
    let sourceText: String
    let maxWidth: CGFloat
    let fontSize: CGFloat
    let lineHeight: CGFloat
    let isRtl: Bool
    let opacity: Double

    var body: some View {
        let targetLang = LyricsPreferences.shared.effectiveTargetLanguage
        let widths = LyricsTranslationEstimator.estimateLineWidths(
            for: sourceText,
            maxWidth: maxWidth,
            fontSize: fontSize,
            targetLanguage: targetLang,
        )
        let barHeight = max(8, (fontSize * 0.62).rounded())

        VStack(alignment: isRtl ? .trailing : .leading, spacing: 0) {
            ForEach(Array(widths.enumerated()), id: \.offset) { _, width in
                Capsule()
                    .fill(.white.opacity(max(0.09, min(0.20, opacity * 0.24))))
                    .frame(width: min(width, maxWidth), height: barHeight)
                    .frame(height: lineHeight, alignment: .center)
            }
        }
        .accessibilityHidden(true)
    }
}
