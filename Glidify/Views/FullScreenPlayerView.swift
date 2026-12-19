//
//  FullScreenPlayerView.swift
//  Spotifly
//
//  Apple Music / Vitrine / Spicy-Lyrics-inspired expanded Now Playing view
//

import SwiftUI

struct FullScreenPlayerView: View {
    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(PlayerModel.self) private var player
    @Environment(WindowState.self) private var windowState
    @Environment(\.displayScale) private var displayScale

    @AppStorage("fullScreenShowLyrics") private var showLyrics = true
    @AppStorage("fullScreenBeatPulse") private var beatPulseEnabled = true

    @State private var cachedArtImage: Image?
    @State private var cachedBlurredArtImage: Image?
    @State private var cachedArtURL: String?
    @State private var palette: [Color] = ArtworkColorExtractor.defaultPalette
    @State private var optimisticIsPlaying: Bool?
    @State private var optimisticGeneration = 0

    private let soloist = SoloistEngine.shared
    private let lyricsStore = LyricsStore.shared
    private let renderLifecycle = AppRenderLifecycle.shared

    private var track: Track? {
        playbackViewModel.currentTrack
    }

    private var hasLyricsForTrack: Bool {
        guard let track else { return false }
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

    private var isCurrentTrackFavorited: Bool {
        guard let trackId = playbackViewModel.currentTrackId else { return false }
        return store.isFavorite(trackId)
    }

    var body: some View {
        let _ = PerfProbe.recordRender("FullScreenPlayerView")
        GeometryReader { geometry in
            let s = UIScaleState.shared.scale
            let isWideEnoughForLyrics = geometry.size.width >= 760
            let lyricsVisible = showLyrics && hasLyricsForTrack && isWideEnoughForLyrics
            let artSize = lyricsVisible
                ? min(max(min(geometry.size.width * 0.28, geometry.size.height * 0.46) * min(s, 1.15), 220), 540)
                : min(max(min(geometry.size.width * 0.36, geometry.size.height * 0.52) * min(s, 1.15), 220), 600)
            let columnSpacing = min(max(geometry.size.width * 0.04, 36), 88)
            let outerPadding = min(max(geometry.size.width * 0.045, 40), 92)
            let lyricsMaxWidth = min(max(geometry.size.width * 0.44, 540), 860)
            let lyricsFontScale = min(max(geometry.size.width / 1280, 1.0), 1.22) * s

            let instant = CurrentTrackVisualCache.cachedVisual(for: track?.images, scale: displayScale)
            let activeImage = resolvedImage ?? instant?.image
            let activeBlurred = (cachedArtURL != nil ? cachedBlurredArtImage : nil) ?? instant?.blurred ?? activeImage
            let activePalette = cachedArtURL != nil ? palette : (instant?.palette ?? palette)

            ZStack {
                SpicyMeshBackdrop(
                    palette: activePalette,
                    artImage: activeBlurred,
                    artKey: cachedArtURL ?? instant?.key,
                    isPlaying: effectiveIsPlaying && renderLifecycle.isWindowVisible,
                )
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(.rect)
                .onTapGesture {
                    NotificationCenter.default.post(name: .dismissLyricInsight, object: nil)
                }

                HStack(spacing: lyricsVisible ? columnSpacing : 0) {
                    VStack(spacing: 0) {
                        Spacer(minLength: 28)
                        playerColumn(artSize: artSize)
                        Spacer(minLength: 24)
                    }
                    .frame(maxWidth: lyricsVisible ? artSize + 40 : .infinity)

                    if lyricsVisible {
                        SyncedLyricsView(track: track, fontScale: lyricsFontScale)
                            .frame(maxWidth: lyricsMaxWidth, maxHeight: geometry.size.height * 0.86)
                            .transition(.opacity.combined(with: .move(edge: .trailing)))
                    }
                }
                .padding(.horizontal, lyricsVisible ? outerPadding : 40)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .animation(.spring(response: 0.48, dampingFraction: 0.86), value: lyricsVisible)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea()
        .overlay(alignment: .topTrailing) {
            topControls
                .padding(.top, windowState.isNativeFullScreen ? 24 : 18)
                .padding(.trailing, 20)
        }
        .task(id: track?.images) {
            await loadArtworkIfNeeded()
        }
        .task(id: track?.id) {
            guard let track else { return }
            await lyricsStore.loadIfNeeded(
                trackId: track.id,
                imageURL: track.images.variants.first?.url,
                trackName: track.name,
                artistName: track.artistName,
                albumName: track.albumName,
                durationMs: track.durationMs,
            )
        }
        .onAppear {
            Task {
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                syncAudioTap()
            }
        }
        .onDisappear {
            AudioBeatMonitor.shared.stop()
        }
        .onChange(of: beatPulseEnabled) { _, _ in
            syncAudioTap()
        }
        .onChange(of: effectiveIsPlaying) { _, _ in
            syncAudioTap()
        }
        .onChange(of: soloist.readyDeviceId) { _, _ in
            syncAudioTap()
        }
        .onChange(of: renderLifecycle.isWindowVisible) { _, _ in
            syncAudioTap()
        }
        .onChange(of: playbackViewModel.isPlaying) { _, newValue in
            if newValue == optimisticIsPlaying {
                optimisticIsPlaying = nil
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func syncAudioTap() {
        if beatPulseEnabled, effectiveIsPlaying, player.isPlayingHere, renderLifecycle.isWindowVisible {
            AudioBeatMonitor.shared.startIfNeeded(for: soloist.runningProcessIdentifier)
        } else {
            AudioBeatMonitor.shared.stop()
        }
    }

    // MARK: - Top Controls

    private var topControls: some View {
        HStack(spacing: 10) {
            if showLyrics && hasLyricsForTrack {
                DualSubtitlesToggleButton()
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }

            let lyricsActive = showLyrics && hasLyricsForTrack
            Button {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                    showLyrics.toggle()
                }
            } label: {
                Image(systemName: lyricsActive ? "quote.bubble.fill" : "quote.bubble")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(
                        !hasLyricsForTrack
                            ? AnyShapeStyle(.white.opacity(0.28))
                            : (lyricsActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.white.opacity(0.9)))
                    )
            }
            .buttonStyle(PlayerControlButtonStyle(
                size: 34,
                baseFillOpacity: !hasLyricsForTrack ? 0.06 : (lyricsActive ? 0.22 : 0.12),
                hoverFillOpacity: hasLyricsForTrack ? 0.28 : 0.06,
            ))
            .disabled(!hasLyricsForTrack)
            .opacity(hasLyricsForTrack ? 1.0 : 0.60)
            .help(hasLyricsForTrack ? "full_screen_player.lyrics" : "lyrics.unavailable")
            .accessibilityLabel("full_screen_player.lyrics")

            Button {
                beatPulseEnabled.toggle()
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(beatPulseEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.white.opacity(0.65)))
            }
            .buttonStyle(PlayerControlButtonStyle(
                size: 34,
                baseFillOpacity: beatPulseEnabled ? 0.22 : 0.12,
                hoverFillOpacity: 0.28,
            ))
            .help("full_screen_player.beat_pulse")
            .accessibilityLabel("full_screen_player.beat_pulse")

            Button {
                windowState.toggleNativeFullScreen()
            } label: {
                Image(systemName: windowState.isNativeFullScreen
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .buttonStyle(PlayerControlButtonStyle(size: 34, baseFillOpacity: 0.12, hoverFillOpacity: 0.26))
            .help("full_screen_player.native_fullscreen")
            .accessibilityLabel("full_screen_player.native_fullscreen")

            Button {
                windowState.exitFullScreenPlayer()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .buttonStyle(PlayerControlButtonStyle(size: 34, baseFillOpacity: 0.12, hoverFillOpacity: 0.26))
            .keyboardShortcut(.cancelAction)
            .help("full_screen_player.exit")
            .accessibilityLabel("full_screen_player.exit")
        }
    }

    // MARK: - Player Column

    private func playerColumn(artSize: CGFloat) -> some View {
        VStack(spacing: 24) {
            BeatReactiveArtwork(
                image: cachedArtImage,
                artKey: cachedArtURL,
                size: artSize,
                glowColor: palette.first ?? .white,
                isPlaying: effectiveIsPlaying,
                beatPulseEnabled: beatPulseEnabled,
            )

            VStack(spacing: 16) {
                trackHeader
                FullScreenProgress(width: artSize)
                transportControls
                FullScreenBottomRow()
            }
            .frame(width: artSize)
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

                    if let track {
                        HStack(spacing: 6) {
                            if let artistId = track.artistId {
                                HoverLinkText(text: track.artistName) {
                                    windowState.exitFullScreenPlayer()
                                    navigationCoordinator.navigateToArtistSection(artistId: artistId)
                                }
                            } else {
                                Text(track.artistName)
                                    .foregroundStyle(.white.opacity(0.68))
                            }

                            if let albumName = track.albumName, !albumName.isEmpty {
                                Text(verbatim: "—")
                                    .foregroundStyle(.white.opacity(0.45))

                                if let albumId = track.albumId {
                                    HoverLinkText(text: albumName) {
                                        windowState.exitFullScreenPlayer()
                                        navigationCoordinator.navigateToAlbumSection(albumId: albumId)
                                    }
                                } else {
                                    Text(albumName)
                                        .foregroundStyle(.white.opacity(0.68))
                                }
                            }
                        }
                        .font(.system(size: 15, weight: .medium))
                        .lineLimit(1)
                    }
                }
                .id(track?.id ?? "empty")
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 8)),
                        removal: .opacity.combined(with: .offset(y: -8)),
                    ),
                )
            }
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .clipped()
            .animation(.easeInOut(duration: 0.32), value: track?.id)

            if track != nil {
                Button {
                    Task {
                        await playbackViewModel.toggleCurrentTrackFavorite()
                    }
                } label: {
                    Image(systemName: isCurrentTrackFavorited ? "heart.fill" : "heart")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isCurrentTrackFavorited ? Color.white : .white.opacity(0.75))
                        .symbolEffect(.bounce, value: isCurrentTrackFavorited)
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
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(playbackViewModel.isShuffleEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.white.opacity(0.78)))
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
                Image(systemName: effectiveIsPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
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
                Image(systemName: repeatMode == .track ? "repeat.1" : "repeat")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(repeatMode == .off ? AnyShapeStyle(.white.opacity(0.78)) : AnyShapeStyle(.tint))
                    .contentTransition(.symbolEffect(.replace))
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

    private func applyVisual(image: Image, blurred: Image?, palette extracted: [Color], urlString: String) {
        CurrentTrackVisualCache.store(image: image, blurred: blurred, palette: extracted, key: urlString)
        withAnimation(.easeInOut(duration: 0.7)) {
            cachedArtImage = image
            cachedBlurredArtImage = blurred
            cachedArtURL = urlString
            palette = extracted
        }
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

        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        let mediumURL = track?.images.mediumURL
        let cachedVisual: (image: Image, blurred: Image?, palette: [Color], isFull: Bool)? = await Task.detached(priority: .userInitiated) {
            if let cached = URLCache.shared.cachedResponse(for: request),
               let img = decodeThumbnailImage(from: cached.data, maxPixelSize: 640)
            {
                let blurred = ArtworkColorExtractor.makeBlurredBackdropImage(from: cached.data, radius: 68, saturation: 1.92)
                return (img, blurred, ArtworkColorExtractor.extractPalette(from: cached.data), true)
            }
            if let mediumURL, mediumURL != url,
               let mediumCached = URLCache.shared.cachedResponse(for: URLRequest(url: mediumURL)),
               let mediumImg = decodeThumbnailImage(from: mediumCached.data, maxPixelSize: 640)
            {
                let blurred = ArtworkColorExtractor.makeBlurredBackdropImage(from: mediumCached.data, radius: 68, saturation: 1.92)
                return (mediumImg, blurred, ArtworkColorExtractor.extractPalette(from: mediumCached.data), false)
            }
            return nil
        }.value
        if Task.isCancelled { return }
        if let cachedVisual {
            applyVisual(image: cachedVisual.image, blurred: cachedVisual.blurred, palette: cachedVisual.palette, urlString: urlString)
            if cachedVisual.isFull { return }
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
            let decoded: (image: Image, blurred: Image?, palette: [Color])? = await Task.detached(priority: .userInitiated) {
                guard let img = decodeThumbnailImage(from: data, maxPixelSize: 640) else { return nil }
                let blurred = ArtworkColorExtractor.makeBlurredBackdropImage(from: data, radius: 68, saturation: 1.92)
                return (img, blurred, ArtworkColorExtractor.extractPalette(from: data))
            }.value
            if Task.isCancelled { return }
            if let decoded {
                applyVisual(image: decoded.image, blurred: decoded.blurred, palette: decoded.palette, urlString: urlString)
            }
        } catch {
            debugLog("FullScreenPlayer", "Failed to load artwork: \(error)")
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

    @State private var clock = BackdropPhaseClock(playRate: 0.85, pauseRate: 0.16)
    @State private var transition = BackdropColorTransition(palette: ArtworkColorExtractor.defaultPalette, image: nil)

    var body: some View {
        let _ = PerfProbe.recordRender("SpicyMeshBackdrop")
        let active = isPlaying && AppRenderLifecycle.shared.isWindowVisible

        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !active)) { context in
            let rawEnergy = active ? (AudioBeatMonitor.shared.sampleLiveBeat()?.bass ?? 0.20) : 0.0
            let sample = clock.sample(at: context.date, isPlaying: active, rawEnergy: rawEnergy)
            let t = sample.phase
            let liveEnergy = sample.energy
            let blended = transition.sample(at: context.date)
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
            transition.snap(palette: palette, image: artImage)
        }
        .onChange(of: artKey) { _, _ in
            if active {
                transition.begin(toPalette: palette, toImage: artImage, duration: 0.75)
            } else {
                transition.snap(palette: palette, image: artImage)
            }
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

// MARK: - Beat-Reactive Artwork (Real CoreAudio Bass Tap + Connect Fallback)

private struct BeatReactiveArtwork: View {
    @Environment(PlaybackViewModel.self) private var playbackViewModel

    let image: Image?
    let artKey: String?
    let size: CGFloat
    let glowColor: Color
    let isPlaying: Bool
    let beatPulseEnabled: Bool

    private let renderLifecycle = AppRenderLifecycle.shared

    private static let fallbackBeatPeriodMs = 491.8

    var body: some View {
        let shouldAnimate = isPlaying && beatPulseEnabled && renderLifecycle.isWindowVisible
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { _ in
            let sample = shouldAnimate ? resolveBeat() : (kick: 0.0, bass: 0.0, beatIndex: 0)
            let kick = sample.kick
            let bass = sample.bass
            let idx = Double(sample.beatIndex)
            let shakeX = kick * 0.85 * sin(idx * 2.7)
            let shakeY = kick * 0.65 * cos(idx * 3.1)
            let tilt = kick * 0.24 * sin(idx * 1.9)
            let pulseScale = 1.0 + kick * 0.016 + bass * 0.005

            ZStack {
                Group {
                    if let image {
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        RoundedRectangle(cornerRadius: 14)
                            .fill(.white.opacity(0.08))
                            .overlay {
                                Image(systemName: "music.note")
                                    .font(.system(size: size * 0.22, weight: .light))
                                    .foregroundStyle(.white.opacity(0.35))
                            }
                    }
                }
                .id(artKey ?? "empty")
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
            .frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: 14))
            .animation(.easeInOut(duration: 0.55), value: artKey)
            .brightness(kick * 0.04)
            .shadow(color: .black.opacity(0.48), radius: 30, x: 0, y: 16)
            .background {
                // Keep the halo in .background so it never inflates layout height and never
                // pushes the title, artist and progress bar downward beneath the cover art.
                Circle()
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(color: glowColor.opacity(0.75), location: 0.0),
                                .init(color: glowColor.opacity(0.28), location: 0.52),
                                .init(color: .clear, location: 1.0),
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: size * 0.72,
                        ),
                    )
                    .frame(width: size * 1.44, height: size * 1.44)
                    .opacity(0.42 + 0.40 * kick + 0.16 * bass)
                    .scaleEffect(0.96 + 0.08 * kick)
                    .allowsHitTesting(false)
            }
            .scaleEffect(pulseScale)
            .offset(x: shakeX, y: shakeY)
            .rotationEffect(.degrees(tilt))
        }
        .scaleEffect(isPlaying ? 1.0 : 0.94)
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: isPlaying)
        .allowsHitTesting(false)
    }

    private func resolveBeat() -> (kick: Double, bass: Double, beatIndex: Int) {
        if let live = AudioBeatMonitor.shared.sampleLiveBeat() {
            return live
        }
        // Fallback when audio tap is unavailable or playing on a remote Connect device
        let pos = Double(playbackViewModel.interpolatedPositionMs)
        let beatFloat = pos / Self.fallbackBeatPeriodMs
        let phase = beatFloat - floor(beatFloat)
        let beatNumber = Int(floor(beatFloat))
        let isDownbeat = beatNumber % 4 == 0
        let kick = pow(max(0, 1.0 - phase), 3.8) * (isDownbeat ? 0.45 : 0.24)
        return (kick, kick * 0.4, beatNumber)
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
                .foregroundStyle(.white.opacity(isHovering ? 1.0 : 0.72))
                .underline(isHovering)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.14), value: isHovering)
    }
}

// MARK: - Native Liquid Glass Progress Bar

private struct FullScreenProgress: View {
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    let width: CGFloat

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var dragPositionMs: Double = 0

    var body: some View {
        TimelineView(.animation(minimumInterval: isHovering ? 0.1 : 0.5, paused: !playbackViewModel.isPlaying || isDragging || !AppRenderLifecycle.shared.isWindowVisible)) { _ in
            let liveMs = Double(playbackViewModel.interpolatedPositionMs)
            let displayedMs = isDragging ? dragPositionMs : liveMs
            let durationMs = Double(max(playbackViewModel.displayedDurationMs ?? 0, 1))
            let elapsed = formatTrackTime(milliseconds: Int(displayedMs))
            let remaining = formatTrackTime(milliseconds: max(0, Int(durationMs) - Int(displayedMs)))

            VStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: { min(displayedMs, durationMs) },
                        set: { newValue in
                            dragPositionMs = newValue
                            if !isDragging {
                                playbackViewModel.seek(to: UInt32(newValue))
                            }
                        },
                    ),
                    in: 0 ... durationMs,
                    onEditingChanged: { editing in
                        if editing {
                            dragPositionMs = liveMs
                            isDragging = true
                        } else {
                            let target = UInt32(dragPositionMs)
                            isDragging = false
                            playbackViewModel.seek(to: target)
                        }
                    },
                )
                .controlSize(.small)
                .tint(.white.opacity(isHovering || isDragging ? 1.0 : 0.88))

                HStack {
                    Text(verbatim: elapsed)
                    Spacer()
                    Text(verbatim: "-\(remaining)")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(isHovering || isDragging ? 0.92 : 0.62))
            }
            .frame(width: width)
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.15), value: isHovering)
        }
    }
}

// MARK: - Native Liquid Glass Volume & Device Row

private struct FullScreenBottomRow: View {
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(PlayerModel.self) private var player

    @State private var isHoveringVolume = false
    @State private var isDraggingVolume = false
    @State private var dragVolume: Double = 0

    var body: some View {
        HStack(spacing: 14) {
            let liveVolume = playbackViewModel.sliderVolume * 100
            let displayedVolume = isDraggingVolume ? dragVolume : liveVolume
            let refused = playbackViewModel.sliderRefused

            HStack(spacing: 8) {
                Image(systemName: displayedVolume == 0 ? "speaker.fill" : (displayedVolume < 50 ? "speaker.wave.1.fill" : "speaker.wave.3.fill"))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(isHoveringVolume || isDraggingVolume ? 0.95 : 0.65))
                    .frame(width: 16)

                Slider(
                    value: Binding(
                        get: { displayedVolume },
                        set: { newValue in
                            dragVolume = newValue
                            playbackViewModel.setVolumeFromSlider(newValue / 100)
                        },
                    ),
                    in: 0 ... 100,
                    onEditingChanged: { editing in
                        playbackViewModel.setVolumeDragging(editing)
                        if editing {
                            dragVolume = liveVolume
                            isDraggingVolume = true
                        } else {
                            isDraggingVolume = false
                            playbackViewModel.setVolumeFromSlider(dragVolume / 100)
                        }
                    },
                )
                .controlSize(.small)
                .tint(.white.opacity(isHoveringVolume || isDraggingVolume ? 1.0 : 0.85))
                .disabled(refused)
            }
            .frame(maxWidth: 180)
            .onHover { isHoveringVolume = $0 }
            .animation(.easeOut(duration: 0.15), value: isHoveringVolume)

            Spacer()

            if let device = player.activeDevice {
                Label(device.name, systemImage: "hifispeaker.2")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.10), in: .capsule)
            }
        }
    }
}

// MARK: - Interactive Hover/Press Button Style

private struct DualSubtitlesToggleButton: View {
    private let lyricsPrefs = LyricsPreferences.shared

    var body: some View {
        let enabled = lyricsPrefs.dualSubtitlesEnabled
        Button {
            lyricsPrefs.dualSubtitlesEnabled.toggle()
        } label: {
            Image(systemName: enabled ? "captions.bubble.fill" : "captions.bubble")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.white.opacity(0.85)))
        }
        .buttonStyle(PlayerControlButtonStyle(
            size: 34,
            baseFillOpacity: enabled ? 0.22 : 0.12,
            hoverFillOpacity: 0.28,
        ))
        .help("lyrics.dual_subtitles")
        .accessibilityLabel("lyrics.dual_subtitles")
    }
}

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
            .scaleEffect(configuration.isPressed ? 0.92 : (isHovering ? 1.07 : 1.0))
            .contentShape(.circle)
            .focusable(false)
            .focusEffectDisabled()
            .onHover { isHovering = $0 }
            .animation(.spring(response: 0.2, dampingFraction: 0.72), value: isHovering)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
