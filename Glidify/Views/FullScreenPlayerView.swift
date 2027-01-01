//
//  FullScreenPlayerView.swift
//  Spotifly
//
//  Apple Music / Vitrine / Spicy-Lyrics-inspired expanded Now Playing view
//

import SwiftUI

struct FullScreenPlayerView: View {
    var isLayerHidden: Bool = false
    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(PlayerModel.self) private var player
    @Environment(WindowState.self) private var windowState
    @Environment(\.displayScale) private var displayScale

    @AppStorage("fullScreenShowLyrics") private var showLyrics = true
    @AppStorage("fullScreenCircularVisualizer") private var circularVisualizerEnabled = false
    @AppStorage("fullScreenVisualizerStyle") private var visualizerStyleRaw = CircularVisualizerStyle.bars.rawValue

    private var activeVisualizerStyle: CircularVisualizerStyle {
        CircularVisualizerStyle(rawValue: visualizerStyleRaw) ?? .bars
    }

    @State private var cachedArtImage: Image?
    @State private var cachedBlurredArtImage: Image?
    @State private var cachedArtURL: String?
    @State private var palette: [Color] = ArtworkColorExtractor.defaultPalette
    @State private var optimisticIsPlaying: Bool?
    @State private var optimisticGeneration = 0
    @State private var shuffleBounceCount = 0
    @State private var repeatBounceCount = 0
    @State private var favoriteBounceCount = 0
    @State private var activeMode: FullScreenPlayerMode = .lyrics
    @State private var lastNonTimerMode: FullScreenPlayerMode = .lyrics
    @State private var didInitializeMode = false
    @State private var didCompleteFirstLayout = false
    @State private var mountedModes: Set<FullScreenPlayerMode> = []
    @State private var snapGeneration: UInt64 = 0
    @State private var hasSnappedVisualForOpen = false

    private let lyricsStore = LyricsStore.shared
    private let lyricsPrefs = LyricsPreferences.shared
    private let renderLifecycle = AppRenderLifecycle.shared
    private let sleepTimer = SleepTimerController.shared
    private let audioSettings = AudioSettingsController.shared

    private var track: Track? {
        playbackViewModel.currentTrack
    }

    private var hasLyricsForTrack: Bool {
        guard let track else { return false }
        if LocalTrackURI.isLocal(track.uri) {
            return false
        }
        if case .unavailable = lyricsStore.state(for: track.id) {
            return false
        }
        return true
    }

    private var hasPlayback: Bool {
        playbackViewModel.currentTrackUri != nil
    }

    private var effectiveIsPlaying: Bool {
        optimisticIsPlaying ?? playbackViewModel.isPlaying
    }

    private var isPlayingOnThisMac: Bool {
        if playbackViewModel.isPlayingLocal {
            return true
        }
        if let activeId = player.activeDeviceId, !activeId.isEmpty {
            if let soloistId = SoloistEngine.shared.readyDeviceId {
                return activeId == soloistId
            }
            return false
        }
        return SoloistEngine.shared.isActiveDevice
    }

    private var showCircularVisualizer: Bool {
        circularVisualizerEnabled && isPlayingOnThisMac
    }

    private var isFullScreenVisible: Bool {
        windowState.isFullScreenPlayer || !isLayerHidden
    }

    private var isFullScreenActive: Bool {
        isFullScreenVisible && renderLifecycle.isWindowVisible
    }

    private var artworkTaskKey: String {
        let urlStr = track?.images.variants.first?.url.absoluteString ?? ""
        return "\(windowState.isFullScreenPlayer)|\(urlStr)"
    }

    private var lyricsTaskKey: String {
        "\(windowState.isFullScreenPlayer)|\(track?.id ?? "")"
    }

    private func syncVisualizerDemand() {
        let active = circularVisualizerEnabled
            && isFullScreenVisible
            && renderLifecycle.isWindowVisible
            && renderLifecycle.isAppActive
            && isPlayingOnThisMac
        let local = active && playbackViewModel.isPlayingLocal
        let soloist = active && !playbackViewModel.isPlayingLocal
        audioSettings.setVisualizerDemand(soloist: soloist, local: local)
    }

    private var isCurrentTrackFavorited: Bool {
        guard let trackId = playbackViewModel.currentTrackId else { return false }
        return store.isFavorite(trackId)
    }

    private func activeVisualState() -> (image: Image?, artKey: String?, blurred: Image?, palette: [Color]) {
        let targetURL = track?.images.url(for: 640, scale: displayScale)?.absoluteString
        let instant = CurrentTrackVisualCache.cachedVisual(for: track?.images, scale: displayScale)
        let resolved = resolvedImage
        let hasResolved = (resolved != nil)
        let activeImage = resolved ?? instant?.image
        // Never emit a new `artKey` while its image/palette are still nil — otherwise
        // SpicyMeshBackdrop fades to black `defaultPalette` and stops listening for the decoded image.
        let activeArtKey: String? = if hasResolved {
            cachedArtURL
        } else if instant != nil {
            instant?.key ?? targetURL
        } else {
            cachedArtURL
        }
        let activeBlurred: Image? = if hasResolved {
            cachedBlurredArtImage ?? activeImage
        } else if let instant {
            instant.blurred ?? instant.image
        } else {
            cachedBlurredArtImage ?? cachedArtImage
        }
        let activePalette: [Color] = if hasResolved {
            palette
        } else if let instant {
            instant.palette
        } else {
            palette
        }
        return (activeImage, activeArtKey, activeBlurred, activePalette)
    }

    var body: some View {
        let _ = PerfProbe.recordRender("FullScreenPlayerView")
        GeometryReader { geometry in
            if geometry.size.width > 1 && geometry.size.height > 1 {
            let s = UIScaleState.shared.scale
            let isWideEnoughForSplit = geometry.size.width >= 760
            let currentMode: FullScreenPlayerMode = didInitializeMode ? activeMode : (showLyrics ? .lyrics : .artwork)
            let effectiveMode: FullScreenPlayerMode = (currentMode == .lyrics && (!hasLyricsForTrack || !isWideEnoughForSplit))
                ? .artwork
                : currentMode
            let lyricsVisible = (effectiveMode == .lyrics && hasLyricsForTrack && isWideEnoughForSplit)
            let isEqualizerMode = (effectiveMode == .equalizer)
            let isSleepTimerMode = (effectiveMode == .sleepTimer)
            let showRightPane = (lyricsVisible || ((isEqualizerMode || isSleepTimerMode) && isWideEnoughForSplit))
            let artSize = showRightPane
                ? min(max(min(geometry.size.width * 0.28, geometry.size.height * 0.46) * min(s, 1.15), 220), 540)
                : min(max(min(geometry.size.width * 0.36, geometry.size.height * 0.52) * min(s, 1.15), 220), 600)
            let columnSpacing = min(max(geometry.size.width * 0.04, 36), 88)
            let outerPadding = min(max(geometry.size.width * 0.045, 40), 92)
            let rightPaneMaxWidth = min(max(geometry.size.width * 0.44, 480), 860)
            let lyricsFontScale = min(max(geometry.size.width / 1280, 1.0), 1.22) * s

            let visual = activeVisualState()
            let activeImage = visual.image
            let activeArtKey = visual.artKey
            let activeBlurred = visual.blurred
            let activePalette = visual.palette

            ZStack {
                SpicyMeshBackdrop(
                    palette: activePalette,
                    artImage: activeBlurred,
                    artKey: activeArtKey,
                    isPlaying: effectiveIsPlaying && isFullScreenActive,
                    isActive: isFullScreenVisible,
                    snapGeneration: snapGeneration,
                )
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(.rect)
                .onTapGesture {
                    NotificationCenter.default.post(name: .dismissLyricInsight, object: nil)
                }

                // Host lyrics/EQ/Sleep Timer BELOW playerColumn at constant width so artwork never
                // overlaps fading text and NSScrollView is never clipped by a shrinking slot.
                if isWideEnoughForSplit {
                    let splitArtSize = min(max(min(geometry.size.width * 0.28, geometry.size.height * 0.46) * min(s, 1.15), 220), 540)
                    let splitContentW = (splitArtSize + 40) + columnSpacing + rightPaneMaxWidth
                    let centeredRightPad = outerPadding + max(0, (geometry.size.width - outerPadding * 2 - splitContentW) * 0.5)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        ZStack {
                            if hasLyricsForTrack {
                                SyncedLyricsView(track: track, fontScale: lyricsFontScale, isHostVisible: isFullScreenVisible)
                                    .frame(width: rightPaneMaxWidth, height: geometry.size.height * 0.86)
                                    .opacity(lyricsVisible ? 1 : 0)
                                    .offset(x: lyricsVisible ? 0 : 24)
                                    .allowsHitTesting(lyricsVisible)
                            }

                            if mountedModes.contains(.equalizer) || isEqualizerMode {
                                EqualizerFullScreenInlineView(
                                    settings: audioSettings,
                                    palette: activePalette,
                                    isPlaying: effectiveIsPlaying && isFullScreenActive,
                                    isVisible: isEqualizerMode && isWideEnoughForSplit,
                                )
                                .frame(width: rightPaneMaxWidth, height: geometry.size.height)
                                .opacity(isEqualizerMode ? 1 : 0)
                                .offset(x: isEqualizerMode ? 0 : 24)
                                .allowsHitTesting(isEqualizerMode)
                            }

                            if mountedModes.contains(.sleepTimer) || isSleepTimerMode {
                                SleepTimerFullScreenInlineView(sleepTimer: sleepTimer) {
                                    selectMode(lastNonTimerMode)
                                }
                                .frame(width: rightPaneMaxWidth, height: geometry.size.height * 0.86)
                                .opacity(isSleepTimerMode ? 1 : 0)
                                .offset(x: isSleepTimerMode ? 0 : 24)
                                .allowsHitTesting(isSleepTimerMode)
                            }
                        }
                        .frame(width: rightPaneMaxWidth, height: geometry.size.height)
                        .padding(.trailing, centeredRightPad)
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .allowsHitTesting(showRightPane)
                    .animation(
                        showRightPane
                            ? .spring(response: 0.38, dampingFraction: 0.86)
                            : MotionTokens.fadeFast,
                        value: showRightPane,
                    )
                }

                // Artwork stays on top of the fading right pane so lyrics never paint across the cover.
                HStack(spacing: showRightPane ? columnSpacing : 0) {
                    VStack(spacing: 0) {
                        Spacer(minLength: 28)
                        playerColumn(
                            artSize: artSize,
                            image: activeImage,
                            artKey: activeArtKey,
                            palette: activePalette,
                        )
                        Spacer(minLength: 24)
                    }
                    .frame(maxWidth: showRightPane ? artSize + 40 : .infinity)
                    .opacity(((isSleepTimerMode || isEqualizerMode) && !isWideEnoughForSplit) ? 0 : 1)
                    .allowsHitTesting(!((isSleepTimerMode || isEqualizerMode) && !isWideEnoughForSplit))

                    if isWideEnoughForSplit {
                        Color.clear
                            .frame(width: showRightPane ? rightPaneMaxWidth : 0, height: 1)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, showRightPane ? outerPadding : 40)
                .frame(width: geometry.size.width, height: geometry.size.height)

                if !isWideEnoughForSplit {
                    if mountedModes.contains(.equalizer) || isEqualizerMode {
                        EqualizerFullScreenInlineView(
                            settings: audioSettings,
                            palette: activePalette,
                            isPlaying: effectiveIsPlaying && isFullScreenActive,
                            isVisible: isEqualizerMode && !isWideEnoughForSplit,
                        )
                        .frame(maxWidth: min(geometry.size.width - 48, 480), maxHeight: geometry.size.height)
                        .opacity(isEqualizerMode ? 1 : 0)
                        .scaleEffect(isEqualizerMode ? 1.0 : 0.97)
                        .allowsHitTesting(isEqualizerMode)
                    }

                    if mountedModes.contains(.sleepTimer) || isSleepTimerMode {
                        SleepTimerFullScreenInlineView(sleepTimer: sleepTimer) {
                            selectMode(lastNonTimerMode)
                        }
                        .opacity(isSleepTimerMode ? 1 : 0)
                        .scaleEffect(isSleepTimerMode ? 1.0 : 0.97)
                        .allowsHitTesting(isSleepTimerMode)
                    }
                }
            }
            .animation(.spring(response: 0.38, dampingFraction: 0.86), value: effectiveMode)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .overlay(alignment: .topTrailing) {
                topControls
                    .padding(.top, windowState.isNativeFullScreen ? 24 : 18)
                    .padding(.trailing, 20)
            }
            .transaction { tx in
                if !didCompleteFirstLayout {
                    tx.animation = nil
                }
            }
            .onAppear {
                if !didCompleteFirstLayout {
                    DispatchQueue.main.async {
                        didCompleteFirstLayout = true
                    }
                }
            }
            }
        }
        .ignoresSafeArea()
        // Hidden Esc shortcut handler: leaves Sleep Timer first before exiting full screen.
        .background {
            if windowState.isFullScreenPlayer {
                Button("") {
                    handleExitOrBack()
                }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            if !didInitializeMode {
                didInitializeMode = true
                let initial: FullScreenPlayerMode = showLyrics ? .lyrics : .artwork
                activeMode = initial
                lastNonTimerMode = initial
                mountedModes.insert(initial)
            }
            if windowState.isFullScreenPlayer {
                snapVisualStateForOpen()
            }
            syncVisualizerDemand()
        }
        .onDisappear {
            audioSettings.setVisualizerDemand(soloist: false, local: false)
        }
        .onChange(of: windowState.isFullScreenPlayer) { wasOpen, isOpen in
            syncVisualizerDemand()
            if !wasOpen && isOpen {
                snapVisualStateForOpen()
            }
        }
        .onChange(of: isLayerHidden) { _, _ in syncVisualizerDemand() }
        .onChange(of: circularVisualizerEnabled) { _, _ in syncVisualizerDemand() }
        .onChange(of: isPlayingOnThisMac) { _, _ in syncVisualizerDemand() }
        .onChange(of: playbackViewModel.isPlayingLocal) { _, _ in syncVisualizerDemand() }
        .onChange(of: renderLifecycle.isWindowVisible) { _, _ in syncVisualizerDemand() }
        .onChange(of: renderLifecycle.isAppActive) { _, _ in syncVisualizerDemand() }
        .task(id: windowState.isFullScreenPlayer) {
            guard windowState.isFullScreenPlayer else { return }
            // Pre-warm EQ and Sleep Timer well after the open fade settles so first open stays locked 60/120fps.
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, windowState.isFullScreenPlayer else { return }
            if !mountedModes.contains(.equalizer) {
                mountedModes.insert(.equalizer)
            }
            if !mountedModes.contains(.sleepTimer) {
                mountedModes.insert(.sleepTimer)
            }
        }
        .task(id: artworkTaskKey) {
            guard windowState.isFullScreenPlayer else { return }
            await loadArtworkIfNeeded()
        }
        .task(id: lyricsTaskKey) {
            guard windowState.isFullScreenPlayer, let track, !LocalTrackURI.isLocal(track.uri) else { return }
            await lyricsStore.loadIfNeeded(
                trackId: track.id,
                imageURL: track.images.variants.first?.url,
                trackName: track.name,
                artistName: track.artistName,
                albumName: track.albumName,
                durationMs: track.durationMs,
            )
        }
        .onChange(of: playbackViewModel.isPlaying) { _, newValue in
            if newValue == optimisticIsPlaying {
                optimisticIsPlaying = nil
            }
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Top Controls

    private func selectMode(_ mode: FullScreenPlayerMode) {
        if mode == .lyrics && !hasLyricsForTrack { return }
        mountedModes.insert(mode)
        if mode != .sleepTimer && mode != .equalizer {
            lastNonTimerMode = mode
            showLyrics = (mode == .lyrics)
        }
        activeMode = mode
    }

    private func handleExitOrBack() {
        windowState.exitFullScreenPlayer()
    }

    private var topControls: some View {
        let effectiveMode: FullScreenPlayerMode = (activeMode == .lyrics && !hasLyricsForTrack) ? .artwork : activeMode
        return FullScreenTopControlsBar(
            mode: effectiveMode,
            isHidden: isLayerHidden,
            hasLyrics: hasLyricsForTrack,
            dualLyricsEnabled: lyricsPrefs.dualSubtitlesEnabled,
            showVisualizerToggle: isPlayingOnThisMac,
            visualizerEnabled: circularVisualizerEnabled,
            visualizerStyle: activeVisualizerStyle,
            isSleepTimerActive: sleepTimer.isActive,
            isNativeFullScreen: windowState.isNativeFullScreen,
            sleepTimerTooltip: sleepTimer.isActive ? sleepTimer.statusLabel : String(localized: "sleep_timer.title"),
            onSelectMode: { selectMode($0) },
            onToggleDualLyrics: { lyricsPrefs.dualSubtitlesEnabled.toggle() },
            onToggleVisualizer: { circularVisualizerEnabled.toggle() },
            onSelectVisualizerStyle: { style in
                visualizerStyleRaw = style.rawValue
                if !circularVisualizerEnabled {
                    circularVisualizerEnabled = true
                }
            },
            onToggleNativeFullScreen: { windowState.toggleNativeFullScreen() },
            onExit: { handleExitOrBack() },
        )
    }

    // MARK: - Player Column

    private func playerColumn(
        artSize: CGFloat,
        image activeImage: Image?,
        artKey activeArtKey: String?,
        palette activePalette: [Color],
    ) -> some View {
        VStack(spacing: 24) {
            CircularVisualizerArtwork(
                image: activeImage,
                artKey: activeArtKey,
                size: artSize,
                palette: activePalette,
                isPlaying: effectiveIsPlaying,
                visualizerEnabled: showCircularVisualizer,
                style: activeVisualizerStyle,
                isAnimatingEnabled: isFullScreenActive,
                snapGeneration: snapGeneration,
            )
            .padding(.bottom, 12)

            VStack(spacing: 16) {
                trackHeader
                FullScreenProgress(width: artSize)
                transportControls
                FullScreenBottomRow()
            }
            .frame(width: artSize)
            .geometryGroup()
            .focusEffectDisabled()
        }
    }

    private var trackHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack(alignment: .leading) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(track?.name ?? String(localized: "inspector.nothing_playing"))
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track {
                        HStack(spacing: 6) {
                            if let artistId = track.artistId {
                                HoverLinkText(text: track.artistName) {
                                    windowState.exitFullScreenPlayer()
                                    navigationCoordinator.navigateToArtistSection(artistId: artistId)
                                }
                                .layoutPriority(1)
                            } else {
                                Text(track.artistName)
                                    .foregroundStyle(.white.opacity(0.68))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(1)
                            }

                            if let albumName = track.albumName, !albumName.isEmpty {
                                Text(verbatim: "—")
                                    .foregroundStyle(.white.opacity(0.45))
                                    .fixedSize()
                                    .layoutPriority(2)

                                if let albumId = track.albumId {
                                    HoverLinkText(text: albumName) {
                                        windowState.exitFullScreenPlayer()
                                        navigationCoordinator.navigateToAlbumSection(albumId: albumId)
                                    }
                                    .layoutPriority(0)
                                } else {
                                    Text(albumName)
                                        .foregroundStyle(.white.opacity(0.68))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .layoutPriority(0)
                                }
                            }
                        }
                        .font(.system(size: 15, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(track?.id ?? "empty")
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 6)),
                        removal: .opacity.combined(with: .offset(y: -6)),
                    ),
                )
            }
            .frame(maxWidth: .infinity, minHeight: 52, maxHeight: 52, alignment: .leading)
            .geometryGroup()
            .animation(MotionTokens.fadeSlow, value: track?.id)

            if track != nil {
                Button {
                    favoriteBounceCount += 1
                    Task {
                        await playbackViewModel.toggleCurrentTrackFavorite()
                    }
                } label: {
                    Image(systemName: isCurrentTrackFavorited ? "heart.fill" : "heart")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isCurrentTrackFavorited ? Color.white : .white.opacity(0.75))
                        .symbolEffect(.bounce, value: favoriteBounceCount)
                }
                .buttonStyle(PlayerControlButtonStyle(size: 36))
                .named(.favoriteToggle(isFavorited: isCurrentTrackFavorited))
            }
        }
    }

    // MARK: - Transport

    private var transportControls: some View {
        HStack(spacing: 24) {
            Button {
                playbackViewModel.toggleShuffle()
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 16, weight: playbackViewModel.isShuffleEnabled ? .bold : .regular))
                    .foregroundStyle(.white.opacity(playbackViewModel.isShuffleEnabled ? 1.0 : 0.54))
                    .animation(MotionTokens.fade, value: playbackViewModel.isShuffleEnabled)
            }
            .buttonStyle(PlayerControlButtonStyle(size: 38))
            .disabled(!hasPlayback || !playbackViewModel.canShuffle)
            .help(playbackViewModel.isShuffleEnabled ? "shuffle.disable" : "shuffle.enable")

            Button {
                playbackViewModel.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.white.opacity(hasPlayback ? 0.94 : 0.35))
            }
            .buttonStyle(PlayerControlButtonStyle(size: 48))
            .disabled(!hasPlayback)
            .named("menu.previous_track")

            Button {
                let nextPlaying = !effectiveIsPlaying
                optimisticGeneration += 1
                let gen = optimisticGeneration
                optimisticIsPlaying = nextPlaying
                if nextPlaying {
                    playbackViewModel.resume()
                } else {
                    playbackViewModel.pause()
                }
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    if optimisticGeneration == gen {
                        optimisticIsPlaying = nil
                    }
                }
            } label: {
                PlayPauseMorphIcon(
                    isPlaying: effectiveIsPlaying,
                    size: 32,
                    color: .white,
                )
            }
            .buttonStyle(PlayerControlButtonStyle(size: 64, baseFillOpacity: 0.14, hoverFillOpacity: 0.28))
            .named(effectiveIsPlaying ? "action.pause" : "action.play")

            Button {
                playbackViewModel.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.white.opacity(playbackViewModel.hasNext ? 0.94 : 0.35))
            }
            .buttonStyle(PlayerControlButtonStyle(size: 48))
            .disabled(!playbackViewModel.hasNext)
            .named("menu.next_track")

            let repeatMode = playbackViewModel.repeatMode
            Button {
                playbackViewModel.cycleRepeat()
            } label: {
                ZStack {
                    Image(systemName: "repeat")
                        .font(.system(size: 16, weight: repeatMode == .off ? .regular : .bold))
                        .opacity(repeatMode == .track ? 0 : 1)
                    Image(systemName: "repeat.1")
                        .font(.system(size: 16, weight: .bold))
                        .opacity(repeatMode == .track ? 1 : 0)
                }
                .foregroundStyle(.white.opacity(repeatMode == .off ? 0.54 : 1.0))
                .animation(.easeInOut(duration: 0.18), value: repeatMode)
            }
            .buttonStyle(PlayerControlButtonStyle(size: 38))
            .disabled(!hasPlayback || (repeatMode == .off && !playbackViewModel.canRepeat))
        }
    }

    // MARK: - Artwork Loading & Palette Extraction

    private var resolvedImage: Image? {
        guard let url = track?.images.url(for: 640, scale: displayScale)?.absoluteString else {
            return nil
        }
        return cachedArtURL == url ? cachedArtImage : nil
    }

    private func snapVisualStateForOpen() {
        let targetURL = track?.images.url(for: 640, scale: displayScale)?.absoluteString
        let allTrackURLs = Set(track?.images.variants.map { $0.url.absoluteString } ?? [])
        snapGeneration &+= 1
        if let instant = CurrentTrackVisualCache.cachedVisual(for: track?.images, scale: displayScale) {
            cachedArtImage = instant.image
            cachedBlurredArtImage = instant.blurred ?? instant.image
            cachedArtURL = (targetURL == nil || instant.key == targetURL) ? instant.key : nil
            palette = instant.palette
            // If only a 300px variant was warm-cached, still let `loadArtworkIfNeeded` upgrade to 640px cleanly.
            hasSnappedVisualForOpen = (targetURL == nil || instant.key == targetURL || allTrackURLs.contains(instant.key))
        } else if cachedArtURL != targetURL {
            cachedArtImage = nil
            cachedBlurredArtImage = nil
            cachedArtURL = nil
            palette = ArtworkColorExtractor.defaultPalette
            hasSnappedVisualForOpen = false
        } else {
            hasSnappedVisualForOpen = true
        }
    }

    private func applyVisual(image: Image, blurred: Image?, palette extracted: [Color], urlString: String) {
        CurrentTrackVisualCache.store(image: image, blurred: blurred, palette: extracted, key: urlString)
        // On reopen after a track change on the main page, snap immediately instead of crossfading
        // from the track that was open before fullscreen closed.
        if !hasSnappedVisualForOpen {
            snapGeneration &+= 1
            hasSnappedVisualForOpen = true
        }
        // Update atomically without a global 0.7s layout animation; SpicyMeshBackdrop (0.75s),
        // CoverArtworkCrossfadeView (0.42s), and the visualizer ring run their own transitions.
        cachedArtImage = image
        cachedBlurredArtImage = blurred
        cachedArtURL = urlString
        palette = extracted
    }

    private func loadArtworkIfNeeded() async {
        guard let url = track?.images.url(for: 640, scale: displayScale) else {
            withAnimation(.easeInOut(duration: 0.5)) {
                cachedArtImage = nil
                cachedBlurredArtImage = nil
                cachedArtURL = nil
                palette = ArtworkColorExtractor.defaultPalette
            }
            return
        }
        let urlString = url.absoluteString
        guard cachedArtURL != urlString else { return }

        if let instant = CurrentTrackVisualCache.cachedVisual(for: track?.images, scale: displayScale),
           instant.key == urlString,
           instant.blurred != nil
        {
            applyVisual(image: instant.image, blurred: instant.blurred, palette: instant.palette, urlString: urlString)
            return
        }

        let mediumURL = track?.images.mediumURL
        let fullData = await SmartArtworkStore.shared.cachedData(for: url)
        let medData: Data? = if fullData == nil, let mediumURL, mediumURL != url {
            await SmartArtworkStore.shared.cachedData(for: mediumURL)
        } else {
            nil
        }
        let cachedVisual: (image: Image, blurred: Image?, palette: [Color], isFull: Bool)? = await Task.detached(priority: .userInitiated) {
            if let fullData, let img = decodeThumbnailImage(from: fullData, maxPixelSize: 640) {
                let blurred = ArtworkColorExtractor.makeBlurredBackdropImage(from: fullData, radius: 68, saturation: 1.92)
                return (img, blurred, ArtworkColorExtractor.extractPalette(from: fullData), true)
            }
            if let medData, let mediumImg = decodeThumbnailImage(from: medData, maxPixelSize: 640) {
                let blurred = ArtworkColorExtractor.makeBlurredBackdropImage(from: medData, radius: 68, saturation: 1.92)
                return (mediumImg, blurred, ArtworkColorExtractor.extractPalette(from: medData), false)
            }
            return nil
        }.value
        if Task.isCancelled { return }
        if let cachedVisual {
            applyVisual(image: cachedVisual.image, blurred: cachedVisual.blurred, palette: cachedVisual.palette, urlString: urlString)
            if cachedVisual.isFull { return }
        }

        if let data = await SmartArtworkStore.shared.fetchData(for: url) {
            let decoded: (image: Image, blurred: Image?, palette: [Color])? = await Task.detached(priority: .userInitiated) {
                guard let img = decodeThumbnailImage(from: data, maxPixelSize: 640) else { return nil }
                let blurred = ArtworkColorExtractor.makeBlurredBackdropImage(from: data, radius: 68, saturation: 1.92)
                return (img, blurred, ArtworkColorExtractor.extractPalette(from: data))
            }.value
            if Task.isCancelled { return }
            if let decoded {
                applyVisual(image: decoded.image, blurred: decoded.blurred, palette: decoded.palette, urlString: urlString)
            }
        } else {
            debugLog("FullScreenPlayer", "Failed to load artwork for \(url)")
        }
    }
}

// MARK: - Spicy-Lyrics-Inspired Dynamic 4x4 MeshGradient Backdrop

private struct StaticBlurredArtLayer: View, Equatable {
    let artImage: Image
    let artKey: String?
    let blurRadius: CGFloat

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.artKey == rhs.artKey && lhs.blurRadius == rhs.blurRadius
    }

    var body: some View {
        artImage
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
    }
}

private struct SpicyMeshBackdrop: View {
    let palette: [Color]
    let artImage: Image?
    let artKey: String?
    let isPlaying: Bool
    let isActive: Bool
    var snapGeneration: UInt64 = 0

    @State private var clock = BackdropPhaseClock(playRate: 0.85, pauseRate: 0.16)
    @State private var transition = BackdropColorTransition(palette: ArtworkColorExtractor.defaultPalette, image: nil)
    @State private var isTransitioning = false
    @State private var transitionEndTask: Task<Void, Never>?
    @State private var lastSnapGeneration: UInt64 = 0
    @State private var lastAppliedSignature: String = ""
    @State private var renderRevision: UInt64 = 0

    private var paletteSignature: Int {
        var hasher = Hasher()
        for color in palette {
            let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.black
            hasher.combine(Int((ns.redComponent * 255).rounded()))
            hasher.combine(Int((ns.greenComponent * 255).rounded()))
            hasher.combine(Int((ns.blueComponent * 255).rounded()))
        }
        return hasher.finalize()
    }

    private var backdropSignature: String {
        "\(artKey ?? "")|\(artImage != nil ? 1 : 0)|\(paletteSignature)"
    }

    var body: some View {
        let _ = PerfProbe.recordRender("SpicyMeshBackdrop")
        let active = isPlaying && isActive && AppRenderLifecycle.shared.isWindowVisible
        let running = active || (isTransitioning && isActive && AppRenderLifecycle.shared.isWindowVisible)

        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !running)) { context in
            let _ = renderRevision
            let sample = clock.sample(at: context.date, isPlaying: active, rawEnergy: 0.0)
            let t = sample.phase
            let liveEnergy = sample.energy
            // When settled, draw straight from live props so a paused backdrop can never stay frozen
            // on an older/default grey snapshot if `transition.snap` ran after the last Canvas draw.
            let blended: BackdropColorTransition.Sample = if isTransitioning {
                transition.sample(at: context.date)
            } else {
                BackdropColorTransition.Sample(
                    base: (0 ..< 4).map { idx in
                        palette.indices.contains(idx) ? palette[idx] : ArtworkColorExtractor.defaultPalette[idx]
                    },
                    luminous: (0 ..< 4).map { idx in
                        let c = palette.indices.contains(idx) ? palette[idx] : ArtworkColorExtractor.defaultPalette[idx]
                        return ArtworkColorExtractor.luminousVariant(of: c)
                    },
                    fromImage: nil,
                    toImage: artImage,
                    progress: 1.0,
                )
            }
            let c0 = blended.base[0]
            let c3 = blended.base[3]
            let l0 = blended.luminous[0]
            let l1 = blended.luminous[1]
            let l2 = blended.luminous[2]
            let l3 = blended.luminous[3]

            Canvas(opaque: true, rendersAsynchronously: false) { ctx, size in
                let w = size.width
                let h = size.height
                let minDim = min(w, h)
                let fullRect = CGRect(origin: .zero, size: size)

                // Solid opaque deep base so underlying UI never bleeds through and waves have contrast
                ctx.fill(Path(fullRect), with: .color(Color(red: 0.03, green: 0.03, blue: 0.05)))
                ctx.fill(
                    Path(fullRect),
                    with: .linearGradient(
                        Gradient(colors: [c0.opacity(0.45), c3.opacity(0.35), Color.black.opacity(0.65)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: w, y: h),
                    ),
                )

                if blended.progress < 1.0, let fromImg = blended.fromImage {
                    Self.drawArtLayers(in: &ctx, image: fromImg, size: size, phase: t, liveEnergy: liveEnergy, factor: 1.0 - blended.progress)
                }
                if let toImg = blended.toImage {
                    Self.drawArtLayers(in: &ctx, image: toImg, size: size, phase: t, liveEnergy: liveEnergy, factor: blended.progress)
                }

                // Broad, overlapping soft color lobes blending with the artwork waves
                var orbs = ctx
                orbs.blendMode = .screen
                Self.drawOrb(in: &orbs, color: l0, diameter: minDim * 1.38, opacity: 0.40 + 0.12 * liveEnergy, x: w * (0.24 + 0.24 * sin(t * 0.78)), y: h * (0.34 + 0.28 * cos(t * 0.62)))
                Self.drawOrb(in: &orbs, color: l1, diameter: minDim * 1.44, opacity: 0.44 + 0.12 * liveEnergy, x: w * (0.76 + 0.22 * cos(t * 0.68)), y: h * (0.38 + 0.30 * sin(t * 0.74)))
                Self.drawOrb(in: &orbs, color: l2, diameter: minDim * 1.32, opacity: 0.36 + 0.10 * liveEnergy, x: w * (0.50 + 0.36 * sin(t * 0.56 + 1.4)), y: h * (0.72 + 0.22 * cos(t * 0.70)))
                Self.drawOrb(in: &orbs, color: l3, diameter: minDim * 1.28, opacity: 0.32 + 0.10 * liveEnergy, x: w * (0.74 + 0.20 * sin(t * 0.88 + 2.6)), y: h * (0.24 + 0.28 * cos(t * 0.58)))

                // Light edge readability scrim keeping lyrics sharp without hiding waves
                ctx.fill(
                    Path(fullRect),
                    with: .linearGradient(
                        Gradient(colors: [Color.black.opacity(0.16), Color.black.opacity(0.22), Color.black.opacity(0.34)]),
                        startPoint: CGPoint(x: w * 0.5, y: 0),
                        endPoint: CGPoint(x: w * 0.5, y: h),
                    ),
                )
            }
        }
        .onAppear {
            lastSnapGeneration = snapGeneration
            lastAppliedSignature = backdropSignature
            transition.snap(palette: palette, image: artImage)
            renderRevision &+= 1
        }
        .onChange(of: snapGeneration) { _, newGen in
            lastSnapGeneration = newGen
            lastAppliedSignature = backdropSignature
            transitionEndTask?.cancel()
            transition.snap(palette: palette, image: artImage)
            isTransitioning = false
            renderRevision &+= 1
        }
        .onChange(of: backdropSignature) { _, newSig in
            guard newSig != lastAppliedSignature else { return }
            // Never crossfade to an empty dark frame while a real artwork URL is still decoding.
            if artImage == nil && artKey != nil && !lastAppliedSignature.isEmpty && lastAppliedSignature.contains("|1|") {
                return
            }
            lastAppliedSignature = newSig
            guard isActive, snapGeneration == lastSnapGeneration else {
                lastSnapGeneration = snapGeneration
                transitionEndTask?.cancel()
                transition.snap(palette: palette, image: artImage)
                isTransitioning = false
                return
            }
            transition.begin(toPalette: palette, toImage: artImage, duration: 0.75)
            // Keep TimelineView running briefly so paused track switches crossfade immediately instead of freezing.
            isTransitioning = true
            transitionEndTask?.cancel()
            transitionEndTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(850))
                guard !Task.isCancelled else { return }
                isTransitioning = false
            }
        }
        .onDisappear {
            transitionEndTask?.cancel()
            transitionEndTask = nil
            isTransitioning = false
        }
        .allowsHitTesting(false)
    }

    private static func drawArtLayers(in ctx: inout GraphicsContext, image: Image, size: CGSize, phase t: Double, liveEnergy: Double, factor: Double) {
        guard factor > 0.004 else { return }
        let w = size.width
        let h = size.height
        let resolved = ctx.resolve(image)
        let srcW = max(resolved.size.width, 1)
        let srcH = max(resolved.size.height, 1)
        let fillScale = max(w / srcW, h / srcH)
        let drawRect = CGRect(
            x: -srcW * fillScale * 0.5,
            y: -srcH * fillScale * 0.5,
            width: srcW * fillScale,
            height: srcH * fillScale,
        )

        var art1 = ctx
        art1.opacity = 0.64 * factor
        art1.translateBy(x: w * 0.5 + cos(t * 0.55) * 46, y: h * 0.5 + sin(t * 0.45) * 34)
        art1.rotate(by: .degrees(t * 14.0))
        let s1 = 1.58 + 0.03 * liveEnergy
        art1.scaleBy(x: s1, y: s1)
        art1.draw(resolved, in: drawRect)

        var art2 = ctx
        art2.blendMode = .screen
        art2.opacity = 0.40 * factor
        art2.translateBy(x: w * 0.5 + sin(t * 0.42) * 42, y: h * 0.5 + cos(t * 0.50) * 32)
        art2.rotate(by: .degrees(-t * 11.0 + 125.0))
        art2.scaleBy(x: 1.48, y: 1.48)
        art2.draw(resolved, in: drawRect)
    }

    private static func drawOrb(in ctx: inout GraphicsContext, color: Color, diameter: CGFloat, opacity: Double, x: CGFloat, y: CGFloat) {
        let clamped = min(0.95, opacity)
        let r = diameter * 0.5
        let rect = CGRect(x: x - r, y: y - r, width: diameter, height: diameter)
        ctx.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: color.opacity(clamped), location: 0.0),
                    .init(color: color.opacity(clamped * 0.38), location: 0.48),
                    .init(color: .clear, location: 1.0),
                ]),
                center: CGPoint(x: x, y: y),
                startRadius: 0,
                endRadius: r,
            ),
        )
    }
}

// MARK: - Clickable Metadata Link

private struct HoverLinkText: View {
    let text: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.white.opacity(isHovering ? 1.0 : 0.72))
                .overlay(alignment: .bottomLeading) {
                    Rectangle()
                        .fill(.white.opacity(0.90))
                        .frame(height: 1.0)
                        .opacity(isHovering ? 1.0 : 0.0)
                        .offset(y: 0.5)
                }
        }
        .buttonStyle(.plain)
        .frame(minWidth: 0, alignment: .leading)
        .clipped()
        .onHover { isHovering = $0 }
        .animation(MotionTokens.fadeFast, value: isHovering)
    }
}

// MARK: - Native Liquid Glass Progress Bar

private struct FullScreenProgress: View {
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    let width: CGFloat

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var editStartedAt: CFTimeInterval = 0
    @State private var editStartMs: Double = 0
    @State private var dragPositionMs: Double = 0
    @State private var isRewindAnimating = false
    @State private var cancelledRewindId: UInt64 = 0
    @State private var rewindClearTask: Task<Void, Never>?

    var body: some View {
        let evt = playbackViewModel.seekRewindEvent
        TimelineView(
            .animation(
                minimumInterval: isRewindAnimating ? (1.0 / 60.0) : (isHovering ? 0.1 : 0.25),
                paused: (!playbackViewModel.isPlaying && !isRewindAnimating) || isDragging || !AppRenderLifecycle.shared.isWindowVisible,
            ),
        ) { _ in
            let liveMs = Double(playbackViewModel.interpolatedPositionMs)
            let displayedMs = isDragging ? dragPositionMs : liveMs
            let durationMs = Double(max(playbackViewModel.displayedDurationMs ?? 0, 1))
            let liveFrac = min(1, max(0, liveMs / durationMs))
            let rewindFrac = (isDragging || evt?.id == cancelledRewindId)
                ? nil
                : evt?.fraction(at: CACurrentMediaTime(), liveFraction: liveFrac)
            let sliderMs = rewindFrac.map { $0 * durationMs } ?? displayedMs
            let elapsed = formatTrackTime(milliseconds: Int(sliderMs))
            let remaining = formatTrackTime(milliseconds: max(0, Int(durationMs) - Int(sliderMs)))

            VStack(spacing: 6) {
                SmoothVolumeSlider(
                    value: min(max(0, sliderMs), durationMs),
                    range: 0 ... durationMs,
                    controlSize: .small,
                    tint: .white.opacity(isHovering || isDragging ? 1.0 : 0.88),
                    isEnabled: durationMs > 1,
                    onEditingChanged: { editing in
                        if editing {
                            rewindClearTask?.cancel()
                            cancelledRewindId = playbackViewModel.seekRewindEvent?.id ?? 0
                            isRewindAnimating = false
                            editStartedAt = CACurrentMediaTime()
                            editStartMs = liveMs
                            dragPositionMs = liveMs
                            isDragging = true
                        } else {
                            let target = UInt32(max(0, dragPositionMs))
                            isDragging = false
                            playbackViewModel.seek(to: target, animate: false, immediate: true)
                        }
                    },
                    onValueChanged: { newValue in
                        dragPositionMs = newValue
                        if !isDragging {
                            playbackViewModel.seek(to: UInt32(max(0, newValue)), animate: true, immediate: true)
                        }
                    },
                    onTrackClick: { target in
                        let clamped = max(0, min(durationMs, target))
                        guard abs(clamped - sliderMs) > 80 else { return }
                        rewindClearTask?.cancel()
                        cancelledRewindId = 0
                        dragPositionMs = clamped
                        playbackViewModel.seek(
                            to: UInt32(clamped),
                            animate: true,
                            animateFromMs: sliderMs,
                            immediate: true,
                        )
                    },
                )
                .frame(height: 18)

                FullScreenTimeLabels(
                    elapsed: elapsed,
                    remaining: remaining,
                    opacity: isHovering || isDragging ? 0.92 : 0.62,
                )
                .equatable()
            }
            .frame(width: width)
            .onHover { isHovering = $0 }
            .animation(MotionTokens.fadeFast, value: isHovering)
        }
        .onChange(of: playbackViewModel.seekRewindEvent?.id, initial: true) { _, _ in
            rewindClearTask?.cancel()
            guard !isDragging,
                  let evt = playbackViewModel.seekRewindEvent,
                  evt.id != cancelledRewindId,
                  evt.fraction(at: CACurrentMediaTime()) != nil
            else {
                isRewindAnimating = false
                return
            }
            isRewindAnimating = true
            let waitMs = Int((evt.duration + 0.04) * 1000)
            rewindClearTask = Task {
                try? await Task.sleep(for: .milliseconds(waitMs))
                if !Task.isCancelled {
                    isRewindAnimating = false
                }
            }
        }
        .onDisappear {
            rewindClearTask?.cancel()
            isRewindAnimating = false
        }
    }
}

/// Draws elapsed and remaining timestamps in one atomic Canvas leaf so SwiftUI never spawns
/// ghost/interpolated `Text` copies when `TimelineView` ticks during mode-switch animations.
private struct FullScreenTimeLabels: View, Equatable {
    let elapsed: String
    let remaining: String
    let opacity: Double

    var body: some View {
        Canvas { context, size in
            let font = Font.caption.monospacedDigit()
            let left = context.resolve(Text(verbatim: elapsed).font(font).foregroundStyle(.white))
            let right = context.resolve(Text(verbatim: "-\(remaining)").font(font).foregroundStyle(.white))
            context.draw(left, at: CGPoint(x: 0, y: size.height * 0.5), anchor: .leading)
            context.draw(right, at: CGPoint(x: size.width, y: size.height * 0.5), anchor: .trailing)
        }
        .frame(height: 15)
        .opacity(opacity)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(elapsed) / -\(remaining)")
    }
}

// MARK: - Native Liquid Glass Volume & Device Row

private struct FullScreenBottomRow: View {
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(PlayerModel.self) private var player

    @State private var isHoveringVolume = false
    @State private var isDraggingVolume = false
    @State private var dragVolume: Double = 0
    @State private var lastNonZeroVolume: Double = 50
    @State private var isVolumeAnimating = false
    @State private var cancelledVolumeGlideId: UInt64 = 0
    @State private var volumeGlideClearTask: Task<Void, Never>?

    var body: some View {
        let evt = playbackViewModel.volumeGlideEvent
        return TimelineView(
            .animation(
                minimumInterval: 1.0 / 60.0,
                paused: !isVolumeAnimating || isDraggingVolume || !AppRenderLifecycle.shared.isWindowVisible,
            ),
        ) { _ in
            HStack(spacing: 14) {
                let liveVolume = playbackViewModel.sliderVolume * 100
                let activeGlide = (isDraggingVolume || evt?.id == cancelledVolumeGlideId) ? nil : evt
                let glideFrac = activeGlide?.fraction(at: CACurrentMediaTime())
                let displayedVolume = isDraggingVolume ? dragVolume : (glideFrac.map { $0 * 100 } ?? liveVolume)
                let refused = playbackViewModel.sliderRefused

                HStack(spacing: 8) {
                    Button {
                        guard !refused else { return }
                        let currentTarget = glideFrac != nil ? ((activeGlide?.toFraction ?? 0) * 100) : displayedVolume
                        let target: Double
                        if currentTarget > 0.1 {
                            lastNonZeroVolume = currentTarget
                            target = 0
                        } else {
                            target = max(20, lastNonZeroVolume)
                        }
                        volumeGlideClearTask?.cancel()
                        cancelledVolumeGlideId = 0
                        dragVolume = target
                        playbackViewModel.setVolumeFromSlider(target / 100, glideThumb: true, glideFrom: displayedVolume / 100)
                    } label: {
                        VolumeSpeakerGlyph(volumePercent: displayedVolume, pointSize: 11.5, weight: .regular)
                            .foregroundStyle(.white.opacity(refused ? 0.35 : (isHoveringVolume || isDraggingVolume ? 0.95 : 0.65)))
                            .frame(width: 21, height: 18, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(refused)

                    SmoothVolumeSlider(
                        value: displayedVolume,
                        range: 0 ... 100,
                        controlSize: .small,
                        tint: .white.opacity(isHoveringVolume || isDraggingVolume ? 1.0 : 0.85),
                        isEnabled: !refused,
                        onEditingChanged: { editing in
                            playbackViewModel.setVolumeDragging(editing)
                            if editing {
                                volumeGlideClearTask?.cancel()
                                cancelledVolumeGlideId = playbackViewModel.volumeGlideEvent?.id ?? 0
                                isVolumeAnimating = false
                                dragVolume = displayedVolume
                                isDraggingVolume = true
                            } else {
                                isDraggingVolume = false
                                playbackViewModel.setVolumeFromSlider(dragVolume / 100, glideThumb: false)
                            }
                        },
                        onValueChanged: { newValue in
                            volumeGlideClearTask?.cancel()
                            cancelledVolumeGlideId = playbackViewModel.volumeGlideEvent?.id ?? 0
                            isVolumeAnimating = false
                            dragVolume = newValue
                            if newValue > 2 { lastNonZeroVolume = newValue }
                            playbackViewModel.setVolumeFromSlider(newValue / 100, glideThumb: false)
                        },
                        onTrackClick: { target in
                            let clamped = max(0, min(100, target))
                            guard abs(clamped - displayedVolume) > 0.2 else { return }
                            volumeGlideClearTask?.cancel()
                            cancelledVolumeGlideId = 0
                            dragVolume = clamped
                            if clamped > 2 { lastNonZeroVolume = clamped }
                            playbackViewModel.setVolumeFromSlider(
                                clamped / 100,
                                glideThumb: true,
                                glideFrom: displayedVolume / 100,
                            )
                        },
                    )
                    .frame(height: 18)
                }
                .frame(maxWidth: 180)
                .onHover { isHoveringVolume = $0 }
                .animation(MotionTokens.fadeFast, value: isHoveringVolume)

                Spacer()

                FullScreenDeviceBadge(device: player.activeDevice)
            }
        }
        .onChange(of: playbackViewModel.volumeGlideEvent?.id, initial: true) { _, _ in
            volumeGlideClearTask?.cancel()
            guard !isDraggingVolume,
                  let evt = playbackViewModel.volumeGlideEvent,
                  evt.id != cancelledVolumeGlideId,
                  evt.fraction(at: CACurrentMediaTime()) != nil
            else {
                isVolumeAnimating = false
                return
            }
            isVolumeAnimating = true
            let waitMs = Int((evt.duration + 0.04) * 1000)
            volumeGlideClearTask = Task {
                try? await Task.sleep(for: .milliseconds(waitMs))
                if !Task.isCancelled {
                    isVolumeAnimating = false
                }
            }
        }
        .onDisappear {
            volumeGlideClearTask?.cancel()
            isVolumeAnimating = false
        }
    }
}

// MARK: - Smooth Morphing Device Badge

private struct FullScreenDeviceBadge: View {
    let device: Device?

    @State private var displayedDevice: Device?

    init(device: Device?) {
        self.device = device
        self._displayedDevice = State(initialValue: device)
    }

    var body: some View {
        Group {
            if let displayedDevice {
                HStack(spacing: 6) {
                    Image(systemName: "hifispeaker.2")
                        .font(.caption.weight(.medium))
                    ZStack {
                        Text(displayedDevice.name)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .id(displayedDevice.id)
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    }
                }
                .foregroundStyle(.white.opacity(0.78))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.white.opacity(0.10), in: .capsule)
                .clipShape(.capsule)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .onChange(of: device?.id) { _, _ in
            withAnimation(MotionTokens.panel) {
                displayedDevice = device
            }
        }
        .onChange(of: device?.name) { _, _ in
            withAnimation(MotionTokens.panel) {
                displayedDevice = device
            }
        }
    }
}

// MARK: - Interactive Hover/Press Button Style

private struct PlayerControlButtonStyle: ButtonStyle {
    let size: CGFloat
    var baseFillOpacity: Double = 0
    var hoverFillOpacity: Double = 0.16

    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .background(
                Circle()
                    .fill(.white.opacity(
                        configuration.isPressed
                            ? hoverFillOpacity + 0.08
                            : (isHovering ? hoverFillOpacity : baseFillOpacity)
                    )),
            )
            .scaleEffect(configuration.isPressed ? 0.95 : (isHovering ? 1.06 : 1.0))
            .contentShape(.circle)
            .focusable(false)
            .focusEffectDisabled()
            .onHover { isHovering = $0 }
            .animation(MotionTokens.pill, value: isHovering)
            .animation(.easeInOut(duration: 0.14), value: configuration.isPressed)
    }
}
