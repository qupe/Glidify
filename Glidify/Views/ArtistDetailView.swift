//
//  ArtistDetailView.swift
//  Spotifly
//
//  Shows an artist and their discography, using normalized store
//

import SwiftUI

struct ArtistDetailView: View {
    let artistId: String

    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(AppStore.self) private var store
    @Environment(ArtistService.self) private var artistService
    @Environment(TrackService.self) private var trackService
    @Environment(\.displayScale) private var displayScale
    @Environment(\.libraryLeadingInset) private var libraryLeadingInset

    @State private var isLoadingAlbums = false
    @State private var failure: LoadFailure?
    /// The group picked, or nil for the first one with releases in it.
    @State private var pickedGroup: DiscographyGroup?
    @State private var showAllPopular = false
    @State private var showUnfollowConfirmation = false
    @State private var headerPalette: [Color] = DetailHeaderPaletteMemory.activePalette
    @State private var loadedPaletteKey: String?

    /// The artist from the store — the only copy. Whatever a load puts there shows
    /// up here, including a load whose original view was torn down mid-flight.
    private var artist: Artist? {
        store.artists[artistId]
    }

    var body: some View {
        let _ = PerfProbe.recordRender("ArtistDetailView")
        // A ZStack, not a Group: a Group hands its `.task` to each branch, so switching
        // between loading and the error started the load again, forever.
        ZStack {
            if let artist {
                artistContent(artist)
            } else if let failure {
                ScrollView {
                    InlineLoadError(failure: failure) { await loadArtist() }
                        .padding(.leading, libraryLeadingInset)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
            } else {
                ScrollView {
                    DetailPageSkeleton(circularArtwork: true, showTrackRows: false, headerBottomExtraPadding: 10)
                        .padding(.leading, libraryLeadingInset)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: artist != nil)
        .task(id: artistId) {
            await loadArtist()
        }
        .task(id: artist?.images) {
            let images = artist?.images
            let key = images?.variants.first?.url.absoluteString ?? ""
            guard !key.isEmpty, loadedPaletteKey != key else { return }
            let extracted = await DetailHeaderPaletteMemory.resolvePalette(for: images, scale: displayScale)
            guard !Task.isCancelled else { return }
            headerPalette = extracted
            loadedPaletteKey = key
        }
        .alert("artist.unfollow.title", isPresented: $showUnfollowConfirmation) {
            Button("action.cancel", role: .cancel) {}
            Button("artist.unfollow.action", role: .destructive) {
                unfollowArtist()
            }
        } message: {
            Text("artist.unfollow.message \(artist?.name ?? "")")
        }
        .onToolbarAction(.showArtistUnfollowConfirmation, addressedTo: artistId) {
            showUnfollowConfirmation = true
        }
    }

    private func artistContent(_ artist: Artist) -> some View {
        // Looked up once per redraw, for the picker's default and the grid.
        let topTracks = store.topTracks(forArtist: artistId) ?? []
        let releases = store.albums(forArtist: artistId) ?? []
        let group = pickedGroup ?? DiscographyGroup.allCases.first { group in releases.contains(where: group.contains) } ?? .albums

        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(artist)

                if !topTracks.isEmpty {
                    popularSection(topTracks)
                } else if isLoadingAlbums {
                    let s = UIScaleState.shared.scale
                    SectionHeader(title: Text("artist.popular")) {
                        SkeletonBone(cornerRadius: 6)
                            .frame(width: 74 * s, height: 14 * s)
                    }
                    TrackTableSkeleton(
                        rows: 5,
                        showArtwork: true,
                        columns: [.number, .plays],
                        showHeaderBar: false,
                        style: .artistPopular,
                    )
                }

                SectionHeader(title: Text("artist.discography")) {
                    Picker("artist.discography", selection: Binding(
                        get: { group },
                        set: { next in
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                pickedGroup = next
                            }
                        },
                    )) {
                        ForEach(DiscographyGroup.allCases, id: \.self) { group in
                            Text(group.title).tag(group)
                        }
                    }
                    .pickerStyle(.segmented)
                    // Never focused: a focused picker takes the space bar, which plays and pauses.
                    .focusable(false)
                    .labelsHidden()
                    .fixedSize()
                }

                if isLoadingAlbums {
                    CardGridSkeleton(count: 24, cardSize: 150)
                        .padding(.vertical, 8)
                } else if let failure, releases.isEmpty {
                    InlineLoadError(failure: failure) { await loadArtist() }
                } else {
                    // A failed follow or unfollow over the releases there are.
                    if let failure {
                        InlineLoadError(failure: failure) { await loadArtist() }
                            .padding(.bottom, 8)
                    }
                    releasesGrid(releases.filter(group.contains))
                        .id(group)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.985)).combined(with: .offset(y: 6)),
                            removal: .opacity,
                        ))
                        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: group)
                }
            }
            .padding(.leading, libraryLeadingInset)
            .animation(.spring(response: 0.36, dampingFraction: 0.88), value: isLoadingAlbums)
            .trackpadScrollOptimized()
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
    }

    @ViewBuilder
    private func popularSection(_ topTracks: [Track]) -> some View {
        let visibleCount = showAllPopular ? topTracks.count : min(5, topTracks.count)
        let shown = Array(topTracks.prefix(visibleCount))

        SectionHeader(title: Text("artist.popular")) {
            if topTracks.count > 5 {
                ClickableMetadataText(
                    text: showAllPopular ? String(localized: "artist.popular.show_less") : String(localized: "artist.popular.show_more"),
                    font: .subheadline.weight(.medium),
                    baseColor: .secondary,
                    hoverColor: .primary,
                ) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.84)) {
                        showAllPopular.toggle()
                    }
                }
            }
        }

        LazyVStack(spacing: 2) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, track in
                ArtistPopularTrackRow(
                    number: index + 1,
                    track: track,
                    onPlay: {
                        Task { await playbackViewModel.play(uri: track.uri) }
                    },
                )
            }
        }
        .padding(.horizontal, 16)
        .task(id: shown.map(\.id)) {
            await trackService.ensureFavoriteStatuses(trackIds: shown.map(\.id))
        }
    }

    /// The chosen group's releases, or a line saying there are none.
    @ViewBuilder
    private func releasesGrid(_ releases: [Album]) -> some View {
        if releases.isEmpty {
            Text("artist.discography.empty")
                .foregroundStyle(.secondary)
                .padding(.horizontal, 28)
        } else {
            CardGrid {
                ForEach(releases) { album in
                    AlbumCard(album: album, subtitle: album.releaseYear ?? "", size: 150)
                }
            }
        }
    }

    private func header(_ artist: Artist) -> some View {
        let isFollowed = store.userArtistIds.contains(artistId)
        let primaryGlow = headerPalette.first.map(ArtworkColorExtractor.luminousVariant) ?? ArtworkColorExtractor.defaultPalette[0]

        return DetailHeader(kind: String(localized: "detail.kind.artist"), title: artist.name) {
            Artwork.detailHeader(artist.images, shape: AnyShape(.circle), symbol: "person.fill")
                .shadow(color: primaryGlow.opacity(0.45), radius: 18, y: 6)
        } metadata: {
            EmptyView()
        } actions: {
            PlayAndShuffleButtons {
                Task { await playbackViewModel.play(uri: artist.uri) }
            }

            LibraryToggleButton(isOn: isFollowed, onTitle: "detail.following", offTitle: "detail.follow") {
                Task {
                    do {
                        try await artistService.followArtist(artistId: artistId)
                    } catch {
                        failure = LoadFailure(message: String(localized: "error.follow_artist \(error.localizedDescription)"))
                    }
                }
            } confirmRemoval: {
                showUnfollowConfirmation = true
            }
        }
        .padding(.bottom, 10)
    }

    private func loadArtist() async {
        // Only claim to be loading when the album list is actually missing —
        // a cached artist must not flash a spinner over their albums.
        isLoadingAlbums = store.artistAlbumIds[artistId] == nil
        failure = nil

        do {
            try await artistService.ensureArtistLoaded(artistId: artistId)
        } catch {
            // A cancellation is this view going away, not a failure: the load keeps
            // running and its result is in the store for whatever replaces us.
            if !isCancellation(error) {
                failure = LoadFailure(error)
            }
        }

        isLoadingAlbums = false
    }

    private func unfollowArtist() {
        Task {
            do {
                // The page stays, as the toggle it was: the list keeps showing the artist
                // selected while it is open.
                try await artistService.unfollowArtist(artistId: artistId)
            } catch {
                failure = LoadFailure(message: String(localized: "error.unfollow_artist \(error.localizedDescription)"))
            }
        }
    }
}

private struct ArtistPopularTrackRow: View {
    let number: Int
    let track: Track
    let onPlay: () -> Void

    @Environment(AppStore.self) private var store
    @Environment(TrackService.self) private var trackService
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.colorScheme) private var colorScheme

    @State private var isHovering = false
    @State private var isHoveringHeart = false
    @State private var showNewPlaylistDialog = false

    private var isPlaying: Bool {
        track.uri == playbackViewModel.currentTrackUri
    }

    private var accentColor: Color {
        AccentColorState.shared.option.resolvedColor(for: colorScheme)
    }

    private static let artworkShape = AnyShape(.rect(cornerRadius: 5))

    var body: some View {
        let s = UIScaleState.shared.scale
        let isFavorite = store.isFavorite(track.id)

        HStack(spacing: 12 * s) {
            Group {
                if isHovering && track.isPlayable {
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11 * s, weight: .semibold))
                            .foregroundStyle(.tint)
                            .frame(width: 24 * s, height: 24 * s)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                } else if isPlaying {
                    Image(systemName: "waveform")
                        .foregroundStyle(.tint)
                        .symbolEffect(.variableColor.iterative, isActive: playbackViewModel.isPlaying)
                } else {
                    Text(number, format: .number)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .frame(width: 26 * s, alignment: .trailing)

            ZStack {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture(count: 2) {
                        if track.isPlayable {
                            onPlay()
                        } else if let msg = track.unplayableMessage {
                            playbackViewModel.errorMessage = msg
                        }
                    }

                HStack(spacing: 12 * s) {
                    Artwork(images: track.images, size: (38 * s).rounded(), shape: Self.artworkShape, symbol: "music.note", symbolFont: .caption)
                        .scaleEffect(isHovering ? 1.06 : 1.0)
                        .animation(.spring(response: 0.24, dampingFraction: 0.76), value: isHovering)
                        .allowsHitTesting(false)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.name)
                            .fontWeight(isPlaying ? .medium : .regular)
                            .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                            .lineLimit(1)
                            .allowsHitTesting(false)

                        if let albumId = track.albumId, let albumName = track.albumName {
                            ClickableMetadataText(text: albumName, font: .subheadline) {
                                navigationCoordinator.navigateToAlbumSection(albumId: albumId)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let playCount = track.playCount {
                        Text(playCount, format: .number)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(width: 124 * s, alignment: .trailing)
                            .allowsHitTesting(false)

                        Spacer(minLength: 16 * s)
                            .frame(maxWidth: .infinity)
                    }

                    Text(track.durationFormatted)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(width: 48 * s, alignment: .trailing)
                        .allowsHitTesting(false)
                }
            }

            HStack(spacing: 8 * s) {
                Button {
                    Task {
                        do {
                            try await trackService.toggleFavorite(trackId: track.id)
                        } catch {
                            playbackViewModel.errorMessage = String(localized: "error.update_favorite \(error.localizedDescription)")
                        }
                    }
                } label: {
                    Image(systemName: isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 13))
                        .foregroundStyle(isFavorite ? Color.red : Color.secondary)
                        .frame(width: 24, height: 24)
                        .scaleEffect(isHoveringHeart ? 1.18 : 1.0)
                        .animation(.spring(response: 0.22, dampingFraction: 0.7), value: isHoveringHeart)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { isHoveringHeart = $0 }
                .opacity(isFavorite || isHovering ? 1 : 0.45)

                Menu {
                    TrackContextMenu(
                        track: track,
                        currentSection: .artists,
                        selectionId: track.artistId,
                        itemUid: nil,
                        showNewPlaylistDialog: $showNewPlaylistDialog,
                    )
                } label: {
                    Label("action.more", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(.rect)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .opacity(isHovering ? 1 : 0.45)
            }
            .frame(width: 56, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isPlaying ? accentColor.opacity(isHovering ? 0.14 : 0.08) : (isHovering ? Color.primary.opacity(0.065) : .clear)),
        )
        .scaleEffect(isHovering ? 1.011 : 1.0)
        .offset(x: isHovering ? 3 : 0)
        .contentShape(.rect(cornerRadius: 8))
        .onHover { isHovering = $0 }
        .animation(.spring(response: 0.24, dampingFraction: 0.76), value: isHovering)
        .contextMenu {
            TrackContextMenu(
                track: track,
                currentSection: .artists,
                selectionId: track.artistId,
                itemUid: nil,
                showNewPlaylistDialog: $showNewPlaylistDialog,
            )
        }
        .newPlaylistPrompt(isPresented: $showNewPlaylistDialog, trackId: track.id, onAdded: {})
    }
}

/// The handoff's three groups of a discography. Spotify types a release `ALBUM`, `SINGLE`, `EP`
/// or `COMPILATION` (measured for Green Day on 2026-10-21), and files EPs under singles. A
/// release of no type or another one counts as an album, so every release is in some group.
private enum DiscographyGroup: CaseIterable {
    case albums
    case singles
    case compilations

    func contains(_ album: Album) -> Bool {
        switch self {
        case .albums: !Self.singles.contains(album) && !Self.compilations.contains(album)
        case .singles: album.albumType == "single" || album.albumType == "ep"
        case .compilations: album.albumType == "compilation"
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .albums: "artist.discography.albums"
        case .singles: "artist.discography.singles"
        case .compilations: "artist.discography.compilations"
        }
    }
}
