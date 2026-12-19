//
//  LoggedInDetailRouterView.swift
//  Spotifly
//
//  Routes the logged-in detail column for three-column library sections.
//

import SwiftUI

struct LoggedInDetailRouterView: View {
    var animateTransitions = true

    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.displayScale) private var displayScale
    @Environment(\.libraryLeadingInset) private var libraryLeadingInset

    private let paletteMemory = DetailHeaderPaletteMemory.shared

    @State private var lastAlbumId: String?
    @State private var lastArtistId: String?
    @State private var lastPlaylistId: String?
    @State private var displayedSection: NavigationItem?
    @State private var contentOpacity: Double = 1.0
    @State private var transitionToken: UInt64 = 0

    private func entityImages(for section: NavigationItem?) -> ImageSet? {
        switch section {
        case .albums:
            let id = navigationCoordinator.selectedAlbumId ?? lastAlbumId
            return id.flatMap { store.albums[$0]?.images }
        case .artists:
            let id = navigationCoordinator.selectedArtistId ?? lastArtistId
            return id.flatMap { store.artists[$0]?.images }
        case .playlists:
            let id = navigationCoordinator.selectedPlaylistId ?? lastPlaylistId
            return id.flatMap { store.playlists[$0]?.images }
        default:
            return nil
        }
    }

    private func hasEntity(for section: NavigationItem?) -> Bool {
        switch section {
        case .albums: (navigationCoordinator.selectedAlbumId ?? lastAlbumId) != nil
        case .artists: (navigationCoordinator.selectedArtistId ?? lastArtistId) != nil
        case .playlists: (navigationCoordinator.selectedPlaylistId ?? lastPlaylistId) != nil
        default: false
        }
    }

    var body: some View {
        let currentSection = navigationCoordinator.selectedNavigationItem
        let targetSection: NavigationItem? = (currentSection == .albums || currentSection == .artists || currentSection == .playlists)
            ? currentSection
            : displayedSection
        let shownSection = displayedSection ?? targetSection
        // Backdrop resolves immediately for the target section so colors transition smoothly underneath
        // while the outgoing text fades out cleanly before the incoming view appears (zero double-text).
        let resolvedPalette = paletteMemory.cachedPalette(for: entityImages(for: targetSection), scale: displayScale)
            ?? paletteMemory.sectionPalette(for: targetSection)
            ?? ArtworkColorExtractor.defaultPalette

        ZStack(alignment: .top) {
            if hasEntity(for: targetSection) {
                DetailHeaderBackdrop(palette: resolvedPalette, animatePaletteChange: animateTransitions)
                    .frame(height: 315)
                    .padding(.leading, libraryLeadingInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(.all, edges: .top)
                    .allowsHitTesting(false)
            }

            // Two-phase sequential fade (0.08s out -> swap -> 0.16s in): only one table is ever
            // composited on GPU at a time and transparent text layers never overlap.
            ZStack {
                if let albumId = lastAlbumId {
                    let isActive = shownSection == .albums
                    AlbumDetailView(albumId: albumId)
                        .id("album:\(albumId)")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                } else if shownSection == .albums {
                    Text("empty.select_album")
                        .foregroundStyle(.secondary)
                        .padding(.leading, libraryLeadingInset)
                }

                if let artistId = lastArtistId {
                    let isActive = shownSection == .artists
                    ArtistDetailView(artistId: artistId)
                        .id("artist:\(artistId)")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                } else if shownSection == .artists {
                    Text("empty.select_artist")
                        .foregroundStyle(.secondary)
                        .padding(.leading, libraryLeadingInset)
                }

                if let playlistId = lastPlaylistId {
                    let isActive = shownSection == .playlists
                    PlaylistDetailView(playlistId: playlistId)
                        .id("playlist:\(playlistId)")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                } else if shownSection == .playlists {
                    Text("empty.select_playlist")
                        .foregroundStyle(.secondary)
                        .padding(.leading, libraryLeadingInset)
                }
            }
            .opacity(contentOpacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: navigationCoordinator.selectedNavigationItem, initial: true) { _, item in
            guard item == .albums || item == .artists || item == .playlists, let item else { return }
            transitionToken &+= 1
            let token = transitionToken
            guard animateTransitions, let current = displayedSection, current != item else {
                var tx = Transaction()
                tx.animation = nil
                withTransaction(tx) {
                    displayedSection = item
                    contentOpacity = 1.0
                }
                return
            }
            withAnimation(.easeOut(duration: 0.08)) {
                contentOpacity = 0.0
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(80))
                guard transitionToken == token else { return }
                var tx = Transaction()
                tx.animation = nil
                withTransaction(tx) {
                    displayedSection = item
                }
                withAnimation(.easeOut(duration: 0.16)) {
                    contentOpacity = 1.0
                }
            }
        }
        .onChange(of: navigationCoordinator.selectedAlbumId, initial: true) { _, id in
            if let id { lastAlbumId = id }
        }
        .onChange(of: navigationCoordinator.selectedArtistId, initial: true) { _, id in
            if let id { lastArtistId = id }
        }
        .onChange(of: navigationCoordinator.selectedPlaylistId, initial: true) { _, id in
            if let id { lastPlaylistId = id }
        }
    }
}
