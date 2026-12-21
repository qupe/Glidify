//
//  AlbumDetailView.swift
//  Spotifly
//
//  Shows details for an album with track list, using normalized store
//

import SwiftUI

struct AlbumDetailView: View {
    let albumId: String

    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(AppStore.self) private var store
    @Environment(AlbumService.self) private var albumService
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.displayScale) private var displayScale
    @Environment(\.libraryLeadingInset) private var libraryLeadingInset

    @State private var isLoading = false
    @State private var failure: LoadFailure?
    @State private var showRemoveConfirmation = false
    @State private var headerPalette: [Color] = DetailHeaderPaletteMemory.activePalette
    @State private var loadedPaletteKey: String?

    /// The album from the store — the only copy. Whatever a load puts there shows
    /// up here, including a load whose original view was torn down mid-flight.
    private var album: Album? {
        store.albums[albumId]
    }

    /// Tracks from the store for this album
    private var tracks: [Track] {
        album?.trackIds.compactMap { store.tracks[$0] } ?? []
    }

    var body: some View {
        let _ = PerfProbe.recordRender("AlbumDetailView")
        // A ZStack, not a Group: a Group hands its `.task` to each branch, so switching
        // between loading and the error started the load again, forever.
        ZStack {
            if let album {
                albumContent(album)
                    .transition(.opacity)
            } else if let failure {
                ScrollView {
                    InlineLoadError(failure: failure) { await loadAlbum() }
                        .padding(.leading, libraryLeadingInset)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
                .transition(.opacity)
            } else {
                ScrollView {
                    DetailPageSkeleton(
                        circularArtwork: false,
                        showTrackRows: true,
                        columns: [.number, .plays],
                        headerBottomExtraPadding: 10,
                    )
                    .padding(.leading, libraryLeadingInset)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: album != nil)
        .task(id: albumId) {
            await loadAlbum()
        }
        .task(id: album?.images) {
            let images = album?.images
            let key = images?.variants.first?.url.absoluteString ?? ""
            guard !key.isEmpty, loadedPaletteKey != key else { return }
            let extracted = await DetailHeaderPaletteMemory.resolvePalette(for: images, section: .albums, scale: displayScale)
            guard !Task.isCancelled else { return }
            headerPalette = extracted
            loadedPaletteKey = key
        }
        .onChange(of: showRemoveConfirmation) { _, show in
            guard show else { return }
            showRemoveConfirmation = false
            GlidifyDialogCenter.shared.presentConfirm(
                title: String(localized: "album.remove.title"),
                message: String(localized: "album.remove.message \(album?.name ?? "")"),
                actionTitle: String(localized: "album.remove.action"),
                isDestructive: true,
                onConfirm: removeFromLibrary,
            )
        }
    }

    @ViewBuilder
    private func albumContent(_ album: Album) -> some View {
        // Looked up once per redraw, for the header and the table both.
        let tracks = tracks
        let contentPhase = tracks.isEmpty ? (isLoading ? "loading" : (failure != nil ? "error" : "empty")) : "loaded"

        ZStack {
            if isLoading, tracks.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        header(album, tracks: tracks)
                        TrackTableSkeleton(
                            rows: 26,
                            showArtwork: true,
                            columns: [.number, .plays],
                            showHeaderBar: true,
                            style: .trackTable,
                        )
                    }
                    .padding(.leading, libraryLeadingInset)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
                .transition(.opacity)
            } else if let failure, tracks.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        header(album, tracks: tracks)
                        InlineLoadError(failure: failure) { await loadAlbum() }
                    }
                    .padding(.leading, libraryLeadingInset)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
                .transition(.opacity)
            } else {
                TrackTable(
                    rows: tracks.enumerated().map { TrackTableRow(id: "\($0.offset)", number: $0.offset + 1, track: $0.element) },
                    columns: [.number, .plays],
                    currentSection: .albums,
                    selectionId: albumId,
                    // An album is read in its own order.
                    sortable: false,
                    play: { row in
                        Task {
                            await playbackViewModel.play(uri: album.uri, trackIndex: row.number - 1, startingAtUri: row.track.uri)
                        }
                    },
                    header: {
                        header(album, tracks: tracks)
                        // A failed save or removal over the tracks there are.
                        if let failure {
                            InlineLoadError(failure: failure) { await loadAlbum() }
                                .padding(.bottom, 8)
                        }
                    },
                )
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: contentPhase)
    }

    private func header(_ album: Album, tracks: [Track]) -> some View {
        let isSaved = store.userAlbumIds.contains(albumId)

        return DetailHeader(
            kind: album.releaseYear.map { String(localized: "detail.kind.album \($0)") } ?? String(localized: "detail.kind.album"),
            title: album.name,
        ) {
            Artwork.detailHeader(album.images, symbol: "music.note")
                .shadow(color: .black.opacity(0.26), radius: 10, y: 4)
        } metadata: {
            HStack(spacing: 4) {
                // Only an album that names its artist can offer the way to them.
                if let artistId = album.artistId {
                    ClickableMetadataText(
                        text: album.artistName,
                        font: .body.weight(.semibold),
                        baseColor: .primary.opacity(0.88),
                        hoverColor: .primary,
                    ) {
                        navigationCoordinator.navigateToArtistSection(artistId: artistId)
                    }
                } else {
                    Text(album.artistName)
                }
                // After the artist: the count, length, and total plays once the tracks are in.
                let totalPlays = tracks.compactMap(\.playCount).reduce(0, +)
                let playsSummary = totalPlays > 0 ? totalPlays.formatted(.number) + " " + String(localized: "table.plays").lowercased() : nil
                Text(verbatim: "\(String(localized: "metadata.separator")) " + metadataLine(
                    localizedNumberString("metadata.tracks", album.trackCount),
                    tracks.isEmpty ? nil : totalDuration(of: tracks),
                    playsSummary,
                ))
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .lineLimit(1)
        } actions: {
            PlayAndShuffleButtons {
                Task { await playbackViewModel.play(uri: album.uri) }
            } shuffle: {
                Task { await playbackViewModel.playShuffled(uri: album.uri, trackUris: tracks.map(\.uri)) }
            }
            .disabled(tracks.isEmpty)

            LibraryToggleButton(isOn: isSaved) {
                Task {
                    do {
                        try await albumService.saveAlbumToLibrary(albumId: albumId)
                    } catch {
                        failure = LoadFailure(message: String(localized: "error.save_album \(error.localizedDescription)"))
                    }
                }
            } confirmRemoval: {
                showRemoveConfirmation = true
            }
        }
        .padding(.bottom, 10)
    }

    private func loadAlbum() async {
        // Only claim to be loading when the track list is actually missing —
        // a cached album must not flash a spinner over its tracks.
        isLoading = album?.tracksLoaded != true
        failure = nil

        do {
            try await albumService.ensureAlbumLoaded(albumId: albumId)
        } catch {
            // A cancellation is this view going away, not a failure: the load keeps
            // running and its result is in the store for whatever replaces us.
            if !isCancellation(error) {
                failure = LoadFailure(error)
            }
        }

        isLoading = false
    }

    private func removeFromLibrary() {
        Task {
            do {
                // The page stays, as the toggle it was: the list keeps showing the album
                // selected while it is open.
                try await albumService.removeAlbumFromLibrary(albumId: albumId)
            } catch {
                failure = LoadFailure(message: String(localized: "error.remove_album \(error.localizedDescription)"))
            }
        }
    }
}
