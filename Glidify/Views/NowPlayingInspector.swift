//
//  NowPlayingInspector.swift
//  Spotifly
//
//  "Now Playing": the playing track large, and what comes next
//

import SwiftUI

/// The window's inspector: the playing track's cover, title, artist and album, and the next eight
/// tracks of the queue, each of which plays on a click.
struct NowPlayingInspector: View {
    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(PlayerModel.self) private var player
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(WindowState.self) private var windowState

    static let width: CGFloat = 350

    /// How many of the next tracks it lists.
    private static let upNextLimit = 14

    private let lyricsPrefs = LyricsPreferences.shared
    private let lyricsStore = LyricsStore.shared
    @State private var isHoveringArt = false
    @State private var panelSize: CGSize = CGSize(width: 350, height: 800)

    private var heroArtworkSize: CGFloat {
        let s = UIScaleState.shared.scale
        return min(max(panelSize.width - 56 * s, 256), 390 * s)
    }

    private var lyricsCardHeight: CGFloat {
        let s = UIScaleState.shared.scale
        return min(max(panelSize.height * 0.44, 420 * s), 640 * s)
    }

    var body: some View {
        let _ = PerfProbe.recordRender("NowPlayingInspector")
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("inspector.title")
                    .font(.headline)

                Spacer()

                if playbackViewModel.currentTrack != nil {
                    Button {
                        lyricsPrefs.dualSubtitlesEnabled.toggle()
                    } label: {
                        Image(systemName: lyricsPrefs.dualSubtitlesEnabled ? "captions.bubble.fill" : "captions.bubble")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(lyricsPrefs.dualSubtitlesEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            .padding(6)
                            .background(
                                Circle()
                                    .fill(lyricsPrefs.dualSubtitlesEnabled ? AnyShapeStyle(.tint.opacity(0.15)) : AnyShapeStyle(Color.primary.opacity(0.06))),
                            )
                    }
                    .buttonStyle(.plain)
                    .help("lyrics.dual_subtitles")
                    .accessibilityLabel("lyrics.dual_subtitles")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 48)

            if let track = playbackViewModel.currentTrack {
                let lyricsState = lyricsStore.state(for: track.id)
                let showInspectorLyrics = lyricsState != .unavailable

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        nowPlayingHero(track)

                        if showInspectorLyrics {
                            InspectorLyricsCard(track: track, isPlaying: playbackViewModel.isPlaying)
                                .frame(height: lyricsCardHeight)
                                .padding(.horizontal, 14)
                                .padding(.bottom, 16)
                                .transition(.opacity)
                        }

                        Divider()

                        upNext
                    }
                    .padding(.bottom, 18)
                    .animation(.easeInOut(duration: 0.25), value: showInspectorLyrics)
                    .background {
                        Color.clear
                            .contentShape(.rect)
                            .onTapGesture {
                                NotificationCenter.default.post(name: .dismissLyricInsight, object: nil)
                            }
                    }
                    .trackpadScrollOptimized()
                }
                .task(id: track.id) {
                    await lyricsStore.loadIfNeeded(
                        trackId: track.id,
                        imageURL: track.images.variants.first?.url,
                        trackName: track.name,
                        artistName: track.artistName,
                        albumName: track.albumName,
                        durationMs: track.durationMs,
                    )
                }
            } else {
                ContentUnavailableView("inspector.nothing_playing", systemImage: "music.note")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGSize.self) { proxy in
            CGSize(
                width: (proxy.size.width / 8).rounded() * 8,
                height: (proxy.size.height / 16).rounded() * 16,
            )
        } action: { newSize in
            if newSize.width > 0, newSize.height > 0, newSize != panelSize {
                panelSize = newSize
            }
        }
        // Opaque, as the handoff draws it: the glass let the page's covers bleed through.
        .background(.background)
    }

    private func nowPlayingHero(_ track: Track) -> some View {
        let heroSize = heroArtworkSize

        return VStack(alignment: .leading, spacing: 14) {
            Button {
                windowState.enterFullScreenPlayer()
            } label: {
                Artwork(
                    images: track.images,
                    size: heroSize,
                    shape: AnyShape(.rect(cornerRadius: 12)),
                    symbol: "music.note",
                    symbolFont: .system(size: 64),
                )
                .overlay {
                    if isHoveringArt {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(.black.opacity(0.36))
                            .overlay {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                    }
                }
                .scaleEffect(isHoveringArt ? 1.02 : 1.0)
                .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isHoveringArt)
            }
            .buttonStyle(.plain)
            .onHover { isHoveringArt = $0 }
            .help("full_screen_player.menu")

            VStack(alignment: .leading, spacing: 3) {
                Text(track.name)
                    .font(.title2.bold())
                if let artistId = track.artistId {
                    ClickableMetadataText(text: track.artistName, font: .body) {
                        navigationCoordinator.navigateToArtistSection(artistId: artistId)
                    }
                } else {
                    Text(track.artistName)
                        .foregroundStyle(.secondary)
                }
                if let albumName = track.albumName {
                    if let albumId = track.albumId {
                        ClickableMetadataText(
                            text: albumName,
                            font: .subheadline,
                            baseColor: Color.secondary.opacity(0.75),
                            hoverColor: .primary,
                        ) {
                            navigationCoordinator.navigateToAlbumSection(albumId: albumId)
                        }
                    } else {
                        Text(albumName)
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .lineLimit(1)
        }
        .frame(width: heroSize, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.bottom, 16)
    }

    /// The next tracks the store has metadata for, at most eight.
    private var upNextRows: ArraySlice<(entry: QueueEntry, track: Track, row: PlaybackViewModel.QueueRow)> {
        player.queueEntries.nextRows(in: store.tracks).prefix(Self.upNextLimit)
    }

    private var upNext: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("inspector.up_next")
                    .font(.headline)
                Spacer()
                Text(localizedNumberString("metadata.tracks", player.queueEntries.nextTracks.count))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            VStack(spacing: 2) {
                ForEach(upNextRows.enumerated().map { (id: $0.element.entry.uid ?? String($0.offset), next: $0.element) }, id: \.id) { item in
                    let next = item.next
                    Button {
                        if let message = next.track.unplayableMessage {
                            playbackViewModel.errorMessage = message
                        } else {
                            playbackViewModel.play(queueRow: next.row)
                        }
                    } label: {
                        UpNextRow(track: next.track)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
    }
}

private struct InspectorLyricsCard: View {
    let track: Track
    let isPlaying: Bool

    @Environment(\.displayScale) private var displayScale
    @Environment(WindowState.self) private var windowState
    @State private var palette: [Color] = ArtworkColorExtractor.defaultPalette
    @State private var artImage: Image?
    @State private var loadedURL: String?

    var body: some View {
        let activeMotion = isPlaying && AppRenderLifecycle.shared.isWindowVisible && !windowState.isFullScreenPlayer
        SyncedLyricsView(track: track, compact: true)
            .padding(.vertical, 6)
            .background {
                InspectorShimmerBackdrop(
                    palette: palette,
                    artImage: artImage,
                    artKey: loadedURL,
                    isPlaying: activeMotion,
                )
            }
            .clipShape(.rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 1)
            }
            .task(id: track.id) {
                await loadPalette()
            }
    }

    private func loadPalette() async {
        guard let url = track.images.url(for: 300, scale: displayScale) else {
            palette = ArtworkColorExtractor.defaultPalette
            artImage = nil
            loadedURL = nil
            return
        }
        let key = url.absoluteString
        guard loadedURL != key else { return }
        if let instant = CurrentTrackVisualCache.cachedVisual(for: track.images, scale: displayScale),
           let blurred = instant.blurred
        {
            withAnimation(.easeInOut(duration: 0.6)) {
                palette = instant.palette
                artImage = blurred
                loadedURL = key
            }
            return
        }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        let cachedVisual: (image: Image, blurred: Image?, palette: [Color])? = await Task.detached(priority: .userInitiated) {
            guard let cached = URLCache.shared.cachedResponse(for: request),
                  let thumb = decodeThumbnailImage(from: cached.data, maxPixelSize: 320)
            else { return nil }
            let blurred = ArtworkColorExtractor.makeBlurredBackdropImage(from: cached.data, radius: 10, saturation: 1.65)
            let pal = ArtworkColorExtractor.extractPalette(from: cached.data)
            return (thumb, blurred, pal)
        }.value
        if Task.isCancelled { return }
        if let cachedVisual {
            CurrentTrackVisualCache.store(image: cachedVisual.image, blurred: cachedVisual.blurred, palette: cachedVisual.palette, key: key)
            apply(image: cachedVisual.blurred ?? cachedVisual.image, palette: cachedVisual.palette, key: key)
            return
        }
        if let (data, response) = try? await URLSession.shared.data(for: request) {
            URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
            let decoded: (image: Image, blurred: Image?, palette: [Color])? = await Task.detached(priority: .userInitiated) {
                guard let thumb = decodeThumbnailImage(from: data, maxPixelSize: 320) else { return nil }
                let blurred = ArtworkColorExtractor.makeBlurredBackdropImage(from: data, radius: 10, saturation: 1.65)
                return (thumb, blurred, ArtworkColorExtractor.extractPalette(from: data))
            }.value
            if Task.isCancelled { return }
            if let decoded {
                CurrentTrackVisualCache.store(image: decoded.image, blurred: decoded.blurred, palette: decoded.palette, key: key)
                apply(image: decoded.blurred ?? decoded.image, palette: decoded.palette, key: key)
            }
        }
    }

    private func apply(image: Image, palette extracted: [Color], key: String) {
        withAnimation(.easeInOut(duration: 0.6)) {
            palette = extracted
            artImage = image
            loadedURL = key
        }
    }
}

private struct StaticInspectorBlurredArt: View, Equatable {
    let artImage: Image
    let artKey: String?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.artKey == rhs.artKey
    }

    var body: some View {
        artImage
            .resizable()
            .interpolation(.medium)
            .aspectRatio(contentMode: .fill)
    }
}

private struct InspectorShimmerBackdrop: View {
    let palette: [Color]
    let artImage: Image?
    let artKey: String?
    let isPlaying: Bool

    @State private var clock = BackdropPhaseClock(playRate: 0.85, pauseRate: 0.16)

    var body: some View {
        let c0 = palette.indices.contains(0) ? palette[0] : ArtworkColorExtractor.defaultPalette[0]
        let c1 = palette.indices.contains(1) ? palette[1] : ArtworkColorExtractor.defaultPalette[1]
        let c2 = palette.indices.contains(2) ? palette[2] : ArtworkColorExtractor.defaultPalette[2]
        let c3 = palette.indices.contains(3) ? palette[3] : ArtworkColorExtractor.defaultPalette[3]

        let l0 = ArtworkColorExtractor.luminousVariant(of: c0)
        let l1 = ArtworkColorExtractor.luminousVariant(of: c1)
        let l2 = ArtworkColorExtractor.luminousVariant(of: c2)
        let l3 = ArtworkColorExtractor.luminousVariant(of: c3)

        GeometryReader { geo in
            let minDim = min(geo.size.width, geo.size.height)

            TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !isPlaying)) { context in
                let t = clock.sample(at: context.date, isPlaying: isPlaying).phase

                ZStack {
                    Color(red: 0.04, green: 0.04, blue: 0.06)

                    LinearGradient(
                        colors: [c0.opacity(0.42), c3.opacity(0.35), Color.black.opacity(0.55)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing,
                    )

                    if let artImage {
                        StaticInspectorBlurredArt(artImage: artImage, artKey: artKey)
                            .equatable()
                            .scaleEffect(1.52)
                            .rotationEffect(.degrees(t * 14.0))
                            .offset(x: cos(t * 0.55) * 20, y: sin(t * 0.46) * 20)
                            .opacity(0.38)
                            .blendMode(.screen)
                    }

                    // Live GPU RadialGradient shimmer orbs over dark base
                    ZStack {
                        shimmerOrb(
                            color: l1,
                            diameter: minDim * 1.24,
                            opacity: 0.68,
                            x: geo.size.width * (0.28 + 0.34 * sin(t * 0.80)),
                            y: geo.size.height * (0.26 + 0.26 * cos(t * 0.64)),
                        )
                        shimmerOrb(
                            color: l2,
                            diameter: minDim * 1.32,
                            opacity: 0.66,
                            x: geo.size.width * (0.72 + 0.30 * cos(t * 0.68)),
                            y: geo.size.height * (0.68 + 0.26 * sin(t * 0.74)),
                        )
                        shimmerOrb(
                            color: l0,
                            diameter: minDim * 1.16,
                            opacity: 0.60,
                            x: geo.size.width * (0.50 + 0.36 * sin(t * 0.58 + 1.4)),
                            y: geo.size.height * (0.48 + 0.32 * cos(t * 0.66)),
                        )
                        shimmerOrb(
                            color: l3,
                            diameter: minDim * 1.08,
                            opacity: 0.56,
                            x: geo.size.width * (0.65 + 0.28 * cos(t * 0.86 + 2.1)),
                            y: geo.size.height * (0.22 + 0.24 * sin(t * 0.58)),
                        )
                    }
                    .blendMode(.screen)

                    LinearGradient(
                        colors: [Color.black.opacity(0.14), Color.black.opacity(0.32)],
                        startPoint: .top,
                        endPoint: .bottom,
                    )
                }
                .clipped()
            }
        }
    }

    private func shimmerOrb(color: Color, diameter: CGFloat, opacity: Double, x: CGFloat, y: CGFloat) -> some View {
        Circle()
            .fill(
                RadialGradient(
                    stops: [
                        .init(color: color.opacity(opacity), location: 0.0),
                        .init(color: color.opacity(opacity * 0.38), location: 0.48),
                        .init(color: .clear, location: 1.0),
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: diameter * 0.5,
                ),
            )
            .frame(width: diameter, height: diameter)
            .position(x: x, y: y)
    }
}

/// One of the next tracks: the cover, title over artist, and the duration.
private struct UpNextRow: View {
    let track: Track

    @State private var isHovering = false

    /// Built once rather than on every redraw, as `TrackRow`'s is.
    private static let artworkShape = AnyShape(.rect(cornerRadius: 4))

    var body: some View {
        HStack(spacing: 10) {
            Artwork(
                images: track.images,
                size: 32,
                shape: Self.artworkShape,
                symbol: "music.note",
                symbolFont: .caption,
            )
            .overlay {
                if isHovering && track.isPlayable {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.black.opacity(0.45))
                        .overlay {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.white)
                        }
                }
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(track.name)
                Text(track.artistName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(track.durationFormatted)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.primary.opacity(isHovering ? 0.08 : 0)),
        )
        .scaleEffect(isHovering ? 1.018 : 1.0)
        .offset(x: isHovering ? 3 : 0)
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .animation(.spring(response: 0.22, dampingFraction: 0.76), value: isHovering)
        // Dimmed, with the reason, as in every other list.
        .opacity(track.isPlayable ? 1 : 0.5)
        .help(ifAny: track.unplayableMessage)
    }
}
