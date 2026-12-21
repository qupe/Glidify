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
    @Environment(PlaylistService.self) private var playlistService
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.libraryLeadingInset) private var libraryLeadingInset

    @State private var isLoadingAlbums = false
    @State private var failure: LoadFailure?
    /// The group picked, or nil for the first one with releases in it.
    @State private var pickedGroup: DiscographyGroup?
    @State private var showAllPopular = false
    @State private var showUnfollowConfirmation = false
    @State private var newPlaylistTrackId: String?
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
                    .transition(.opacity)
            } else if let failure {
                ScrollView {
                    InlineLoadError(failure: failure) { await loadArtist() }
                        .padding(.leading, libraryLeadingInset)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
                .transition(.opacity)
            } else {
                ScrollView {
                    DetailPageSkeleton(circularArtwork: true, showTrackRows: false, headerBottomExtraPadding: 10)
                        .padding(.leading, libraryLeadingInset)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: artist != nil)
        .task(id: artistId) {
            showAllPopular = false
            pickedGroup = nil
            await loadArtist()
        }
        .task(id: artist?.images) {
            let images = artist?.images
            let key = images?.variants.first?.url.absoluteString ?? ""
            guard !key.isEmpty, loadedPaletteKey != key else { return }
            let extracted = await DetailHeaderPaletteMemory.resolvePalette(for: images, section: .artists, scale: displayScale)
            guard !Task.isCancelled else { return }
            headerPalette = extracted
            loadedPaletteKey = key
        }
        .onChange(of: showUnfollowConfirmation) { _, show in
            guard show else { return }
            showUnfollowConfirmation = false
            GlidifyDialogCenter.shared.presentConfirm(
                title: String(localized: "artist.unfollow.title"),
                message: String(localized: "artist.unfollow.message \(artist?.name ?? "")"),
                actionTitle: String(localized: "artist.unfollow.action"),
                isDestructive: true,
                onConfirm: unfollowArtist,
            )
        }
        .onToolbarAction(.showArtistUnfollowConfirmation, addressedTo: artistId) {
            showUnfollowConfirmation = true
        }
        .newPlaylistPrompt(
            isPresented: Binding(
                get: { newPlaylistTrackId != nil },
                set: { if !$0 { newPlaylistTrackId = nil } },
            ),
            trackId: newPlaylistTrackId,
            onAdded: {},
        )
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
            .trackpadScrollOptimized()
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
    }

    @ViewBuilder
    private func popularSection(_ topTracks: [Track]) -> some View {
        let s = UIScaleState.shared.scale
        let visibleCount = showAllPopular ? topTracks.count : min(5, topTracks.count)
        let rows = topTracks.enumerated().map { index, track in
            TrackTableRow(id: track.id, number: index + 1, track: track)
        }
        let rowsRevision: Int = {
            var hasher = Hasher()
            hasher.combine(artistId)
            hasher.combine(rows.count)
            hasher.combine(store.artistAlbumIds[artistId]?.count ?? 0)
            for row in rows {
                let resolvedAlbum = !row.album.isEmpty
                    ? row.album
                    : (row.track.albumId.flatMap { store.albums[$0]?.name } ?? "")
                hasher.combine(row.id)
                hasher.combine(row.track.playCount)
                hasher.combine(row.track.isPlayable)
                hasher.combine(resolvedAlbum)
            }
            return hasher.finalize()
        }()
        let rowStride: CGFloat = (48 * s).rounded() + 2
        let fullTableHeight: CGFloat = CGFloat(rows.count) * rowStride
        let visibleTableHeight: CGFloat = CGFloat(visibleCount) * rowStride

        SectionHeader(title: Text("artist.popular")) {
            if topTracks.count > 5 {
                ClickableMetadataText(
                    text: showAllPopular ? String(localized: "artist.popular.show_less") : String(localized: "artist.popular.show_more"),
                    font: .subheadline.weight(.medium),
                    baseColor: .secondary,
                    hoverColor: .primary,
                ) {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                        showAllPopular.toggle()
                    }
                }
            }
        }

        // Keep all rows mounted at full height inside a top-aligned clipped frame so Show More /
        // Show Less glides open/closed smoothly without overflowing over the artist header.
        Color.clear
            .frame(height: max(0, visibleTableHeight))
            .overlay(alignment: .top) {
                AppKitTrackTableRepresentable(
                    rows: rows,
                    rowsRevision: rowsRevision,
                    columns: [.number, .plays],
                    currentSection: .artists,
                    selectionId: artistId,
                    sortable: false,
                    sortColumn: .number,
                    sortAscending: true,
                    isInListOrder: true,
                    currentRowId: nil,
                    playingUri: playbackViewModel.currentTrackUri,
                    isPlaybackActive: playbackViewModel.isPlaying,
                    favoriteTrackIds: store.favoriteTrackIds,
                    uiScale: s,
                    accentOption: AccentColorState.shared.option,
                    colorScheme: colorScheme,
                    selectedArtistId: navigationCoordinator.selectedArtistId,
                    selectedAlbumId: navigationCoordinator.selectedAlbumId,
                    scrollTriggerId: nil,
                    canReorder: false,
                    subtitleShowsAlbum: true,
                    maxVisibleRows: visibleCount,
                    store: store,
                    trackService: trackService,
                    playlistService: playlistService,
                    playbackViewModel: playbackViewModel,
                    navigationCoordinator: navigationCoordinator,
                    onPlayRow: { row in
                        Task { await playbackViewModel.play(uri: row.track.uri) }
                    },
                    onReorder: nil,
                    onNewPlaylist: { trackId in newPlaylistTrackId = trackId },
                )
                .frame(height: max(0, fullTableHeight))
            }
            .clipped()
            .padding(.vertical, 4)
            .task(id: topTracks.map(\.id)) {
                await trackService.ensureFavoriteStatuses(trackIds: topTracks.map(\.id))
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

        return DetailHeader(kind: String(localized: "detail.kind.artist"), title: artist.name) {
            Artwork.detailHeader(artist.images, shape: AnyShape(.circle), symbol: "person.fill")
                .shadow(color: .black.opacity(0.26), radius: 10, y: 4)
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
