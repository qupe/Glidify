//
//  LoggedInDetailRouterView.swift
//  Spotifly
//
//  Routes the logged-in detail column for three-column library sections.
//

import SwiftUI

struct LoggedInDetailRouterView: View {
    var animateTransitions = true
    var rendersBackdrop = true

    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.displayScale) private var displayScale
    @Environment(\.libraryLeadingInset) private var libraryLeadingInset

    private let paletteMemory = DetailHeaderPaletteMemory.shared

    @State private var lastAlbumId: String?
    @State private var lastArtistId: String?
    @State private var lastPlaylistId: String?
    @State private var displayedSection: NavigationItem?
    @State private var outgoingSection: NavigationItem?
    @State private var incomingOpacity: Double = 1.0
    @State private var outgoingOpacity: Double = 0.0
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
            if rendersBackdrop && hasEntity(for: targetSection) {
                DetailHeaderBackdrop(palette: resolvedPalette, animatePaletteChange: animateTransitions)
                    .frame(height: 315)
                    .padding(.leading, libraryLeadingInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(.all, edges: .top)
                    .allowsHitTesting(false)
            }

            // Staggered overlapping dissolve: outgoing eases out quickly (0.13s) while incoming
            // flows in smoothly (0.24s, +0.03s delay) — no blink to black and no 100%-on-100% text clash.
            ZStack {
                if let albumId = lastAlbumId {
                    let isActive = shownSection == .albums
                    let isOutgoing = !isActive && outgoingSection == .albums
                    AlbumDetailView(albumId: albumId)
                        .id("album:\(albumId)")
                        .frozenWhenInactive(isActive || isOutgoing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                        .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                } else if shownSection == .albums {
                    Text("empty.select_album")
                        .foregroundStyle(.secondary)
                        .padding(.leading, libraryLeadingInset)
                        .opacity(incomingOpacity)
                        .zIndex(2)
                }

                if let artistId = lastArtistId {
                    let isActive = shownSection == .artists
                    let isOutgoing = !isActive && outgoingSection == .artists
                    ArtistDetailView(artistId: artistId)
                        .id("artist:\(artistId)")
                        .frozenWhenInactive(isActive || isOutgoing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                        .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                } else if shownSection == .artists {
                    Text("empty.select_artist")
                        .foregroundStyle(.secondary)
                        .padding(.leading, libraryLeadingInset)
                        .opacity(incomingOpacity)
                        .zIndex(2)
                }

                if let playlistId = lastPlaylistId {
                    let isActive = shownSection == .playlists
                    let isOutgoing = !isActive && outgoingSection == .playlists
                    PlaylistDetailView(playlistId: playlistId)
                        .id("playlist:\(playlistId)")
                        .frozenWhenInactive(isActive || isOutgoing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                        .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                } else if shownSection == .playlists {
                    Text("empty.select_playlist")
                        .foregroundStyle(.secondary)
                        .padding(.leading, libraryLeadingInset)
                        .opacity(incomingOpacity)
                        .zIndex(2)
                }
            }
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
                    outgoingSection = nil
                    displayedSection = item
                    outgoingOpacity = 0.0
                    incomingOpacity = 1.0
                }
                return
            }
            var tx = Transaction()
            tx.animation = nil
            withTransaction(tx) {
                outgoingSection = current
                outgoingOpacity = 1.0
                displayedSection = item
                incomingOpacity = 0.0
            }
            DispatchQueue.main.async {
                guard transitionToken == token else { return }
                withAnimation(.easeOut(duration: 0.13)) {
                    outgoingOpacity = 0.0
                }
                withAnimation(.easeInOut(duration: 0.24).delay(0.03)) {
                    incomingOpacity = 1.0
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard transitionToken == token else { return }
                var cleanup = Transaction()
                cleanup.animation = nil
                withTransaction(cleanup) {
                    outgoingSection = nil
                    outgoingOpacity = 0.0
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
