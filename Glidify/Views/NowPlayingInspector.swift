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
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(WindowState.self) private var windowState

    static let width: CGFloat = 350

    /// How many of the next tracks it lists.
    static let upNextLimit = 14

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

                if let track = playbackViewModel.currentTrack,
                   !LocalTrackURI.isLocal(track.uri),
                   lyricsStore.state(for: track.id) != .unavailable
                {
                    InspectorDualSubtitlesButton()
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 48)

            if let track = playbackViewModel.currentTrack {
                let isLocal = LocalTrackURI.isLocal(track.uri)
                let lyricsState = isLocal ? .unavailable : lyricsStore.state(for: track.id)
                // Keep the lyrics card mounted while fullscreen covers the window so `Up Next` never
                // jumps upward mid-transition; rendering and polling stay paused via `isFullScreenPlayer`.
                let showInspectorLyrics = !isLocal && lyricsState != .unavailable

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        nowPlayingHero(track)

                        if showInspectorLyrics {
                            InspectorLyricsCard(track: track, isPlaying: playbackViewModel.isPlaying)
                                .frame(minWidth: 0, maxWidth: .infinity)
                                .frame(height: lyricsCardHeight)
                                .clipped()
                                .padding(.horizontal, 14)
                                .padding(.bottom, 16)
                                .transition(.opacity)
                        }

                        Divider()

                        InspectorUpNextSection(limit: Self.upNextLimit)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 18)
                    .animation(MotionTokens.fade, value: showInspectorLyrics)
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
                    guard !LocalTrackURI.isLocal(track.uri) else { return }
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
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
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
                InspectorHeroArtwork(images: track.images, size: heroSize)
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
                    .animation(MotionTokens.hover, value: isHoveringArt)
            }
            .buttonStyle(.plain)
            .onHover { isHoveringArt = $0 }
            .help("full_screen_player.menu")

            ZStack(alignment: .leading) {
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
                .id(track.id)
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 6)),
                        removal: .opacity.combined(with: .offset(y: -6)),
                    ),
                )
            }
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
            .clipped()
            .lineLimit(1)
            .animation(MotionTokens.fadeSlow, value: track.id)
        }
        .frame(width: heroSize, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.bottom, 16)
    }
}

/// Isolated child view so `store.tracks` / queue mutations never invalidate the hero cover or lyrics card.
private struct InspectorUpNextSection: View {
    let limit: Int
    @Environment(AppStore.self) private var store
    @Environment(PlayerModel.self) private var player
    @Environment(PlaybackViewModel.self) private var playbackViewModel

    var body: some View {
        let rows = player.queueEntries.nextRows(in: store.tracks, limit: limit)
            .enumerated()
            .map { (id: $0.element.entry.uid ?? String($0.offset), next: $0.element) }
        let queueSignature = rows.map(\.id).joined(separator: "|")

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("inspector.up_next")
                    .font(.headline)
                Spacer()
                Text(localizedNumberString("metadata.tracks", player.queueEntries.nextTracks.count))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(MotionTokens.fade, value: player.queueEntries.nextTracks.count)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            ZStack(alignment: .topLeading) {
                VStack(spacing: 2) {
                    ForEach(rows, id: \.id) { item in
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
                .id(queueSignature)
                .transition(.opacity)
            }
            .padding(.horizontal, 14)
            .animation(MotionTokens.fade, value: queueSignature)
        }
    }
}

private struct InspectorLyricsCard: View {
    let track: Track
    let isPlaying: Bool

    @Environment(\.displayScale) private var displayScale
    @Environment(WindowState.self) private var windowState
    @State private var palette: [Color] = ArtworkColorExtractor.defaultPalette
    @State private var artCGImage: CGImage?
    @State private var loadedURL: String?

    var body: some View {
        let activeMotion = isPlaying && AppRenderLifecycle.shared.isWindowVisible && windowState.effectiveInspectorPresented && !windowState.isFullScreenPlayer
        SyncedLyricsView(track: track, compact: true)
            .padding(.vertical, 6)
            .background {
                InspectorShimmerBackdrop(
                    palette: palette,
                    artCGImage: artCGImage,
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
            artCGImage = nil
            loadedURL = nil
            return
        }
        let key = url.absoluteString
        guard loadedURL != key else { return }
        if let instant = CurrentTrackVisualCache.cachedVisual(for: track.images, scale: displayScale),
           let blurredCG = CurrentTrackVisualCache.cachedBlurredCGImage(for: instant.key)
        {
            palette = instant.palette
            artCGImage = blurredCG
            loadedURL = key
            return
        }
        if let cachedData = await SmartArtworkStore.shared.cachedData(for: url) {
            let cachedVisual: (image: Image, blurred: Image?, blurredCG: CGImage?, palette: [Color])? = await Task.detached(priority: .userInitiated) {
                guard let thumb = decodeThumbnailImage(from: cachedData, maxPixelSize: 320) else { return nil }
                let blurredCG = ArtworkColorExtractor.makeBlurredBackdropCGImage(from: cachedData, radius: 44, saturation: 1.65)
                let pal = ArtworkColorExtractor.extractPalette(from: cachedData)
                return (thumb, blurredCG.map { Image(decorative: $0, scale: 1.0) }, blurredCG, pal)
            }.value
            if Task.isCancelled { return }
            if let cachedVisual {
                CurrentTrackVisualCache.store(image: cachedVisual.image, blurred: cachedVisual.blurred, blurredCGImage: cachedVisual.blurredCG, palette: cachedVisual.palette, key: key)
                apply(image: cachedVisual.blurredCG, palette: cachedVisual.palette, key: key)
                return
            }
        }
        if let data = await SmartArtworkStore.shared.fetchData(for: url) {
            let decoded: (image: Image, blurred: Image?, blurredCG: CGImage?, palette: [Color])? = await Task.detached(priority: .userInitiated) {
                guard let thumb = decodeThumbnailImage(from: data, maxPixelSize: 320) else { return nil }
                let blurredCG = ArtworkColorExtractor.makeBlurredBackdropCGImage(from: data, radius: 44, saturation: 1.65)
                return (thumb, blurredCG.map { Image(decorative: $0, scale: 1.0) }, blurredCG, ArtworkColorExtractor.extractPalette(from: data))
            }.value
            if Task.isCancelled { return }
            if let decoded {
                CurrentTrackVisualCache.store(image: decoded.image, blurred: decoded.blurred, blurredCGImage: decoded.blurredCG, palette: decoded.palette, key: key)
                apply(image: decoded.blurredCG, palette: decoded.palette, key: key)
            }
        }
    }

    private func apply(image: CGImage?, palette extracted: [Color], key: String) {
        palette = extracted
        artCGImage = image
        loadedURL = key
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
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
    }
}

private struct InspectorHeroArtwork: View {
    let images: ImageSet
    let size: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var displayedImage: Image?
    @State private var displayedKey: String?

    var body: some View {
        ZStack {
            Group {
                if let displayedImage {
                    displayedImage
                        .resizable()
                        .scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .overlay {
                            Image(systemName: "music.note")
                                .font(.system(size: 64))
                                .foregroundStyle(.secondary.opacity(0.45))
                        }
                }
            }
            .id(displayedKey ?? "empty")
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .animation(.easeInOut(duration: 0.42), value: displayedKey)
        .task(id: images) {
            guard let url = images.url(for: size, scale: displayScale) else {
                withAnimation(MotionTokens.fadeSlow) {
                    displayedImage = nil
                    displayedKey = nil
                }
                return
            }
            let key = url.absoluteString
            guard key != displayedKey else { return }
            let maxPx = max(256, Int((size * displayScale).rounded()))
            if let hit = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: maxPx) {
                withAnimation(displayedKey == nil ? nil : .easeInOut(duration: 0.42)) {
                    displayedImage = Image(nsImage: hit)
                    displayedKey = key
                }
                return
            }
            if let loaded = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: maxPx),
               !Task.isCancelled
            {
                withAnimation(displayedKey == nil ? nil : .easeInOut(duration: 0.42)) {
                    displayedImage = Image(nsImage: loaded)
                    displayedKey = key
                }
            }
        }
    }
}

private struct InspectorShimmerBackdrop: View {
    let palette: [Color]
    let artCGImage: CGImage?
    let artKey: String?
    let isPlaying: Bool

    var body: some View {
        AppKitMeshBackdropRepresentable(
            style: .inspector,
            palette: palette,
            artCGImage: artCGImage,
            artKey: artKey,
            isMotionActive: isPlaying,
        )
        .allowsHitTesting(false)
    }
}

private struct InspectorDualSubtitlesButton: View {
    private let lyricsPrefs = LyricsPreferences.shared
    @State private var isHovered = false

    var body: some View {
        let enabled = lyricsPrefs.dualSubtitlesEnabled
        Button {
            lyricsPrefs.dualSubtitlesEnabled.toggle()
        } label: {
            Image(systemName: enabled ? "captions.bubble.fill" : "captions.bubble")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(isHovered ? .primary : .secondary))
                .contentTransition(.symbolEffect(.replace))
                .padding(6)
                .background(
                    Circle()
                        .fill(
                            enabled
                                ? AnyShapeStyle(.tint.opacity(isHovered ? 0.22 : 0.15))
                                : AnyShapeStyle(Color.primary.opacity(isHovered ? 0.12 : 0.06)),
                        ),
                )
                .scaleEffect(isHovered ? 1.06 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(MotionTokens.hover, value: isHovered)
        .animation(MotionTokens.fadeFast, value: enabled)
        .help("lyrics.dual_subtitles")
        .accessibilityLabel("lyrics.dual_subtitles")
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
        .animation(MotionTokens.hover, value: isHovering)
        // Dimmed, with the reason, as in every other list.
        .opacity(track.isPlayable ? 1 : 0.5)
        .help(ifAny: track.unplayableMessage)
    }
}
