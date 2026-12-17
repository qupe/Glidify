//
//  LoggedInDetailRouterView.swift
//  Spotifly
//
//  Routes the logged-in detail column for three-column library sections.
//

import SwiftUI

struct LoggedInDetailRouterView: View {
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.libraryLeadingInset) private var libraryLeadingInset

    private let paletteMemory = DetailHeaderPaletteMemory.shared

    private var hasDetailEntity: Bool {
        switch navigationCoordinator.selectedNavigationItem {
        case .albums: navigationCoordinator.selectedAlbumId != nil
        case .artists: navigationCoordinator.selectedArtistId != nil
        case .playlists: navigationCoordinator.selectedPlaylistId != nil
        default: false
        }
    }

    // Each branch used to pick between an `init(album:)` and an `init(albumId:)`
    // depending on whether the entity was in the store yet. Those are the two
    // branches of a `_ConditionalContent` and so have distinct structural
    // identities — `.id()` does not unify them — which meant that the moment the
    // entity landed in the store SwiftUI destroyed the view that was fetching it
    // and cancelled its `.task` mid-request. The detail views read the store
    // directly now, so one branch is all any of them needs.

    private var detailIdentity: String {
        switch navigationCoordinator.selectedNavigationItem {
        case .albums: "album:\(navigationCoordinator.selectedAlbumId ?? "none")"
        case .artists: "artist:\(navigationCoordinator.selectedArtistId ?? "none")"
        case .playlists: "playlist:\(navigationCoordinator.selectedPlaylistId ?? "none")"
        default: "other"
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            if hasDetailEntity {
                DetailHeaderBackdrop(palette: paletteMemory.activePalette)
                    .frame(height: 315)
                    .padding(.leading, libraryLeadingInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(.all, edges: .top)
                    .allowsHitTesting(false)
                    .transaction { $0.animation = nil }
            }

            ZStack {
                Group {
                    switch navigationCoordinator.selectedNavigationItem {
                    case .albums:
                        if let albumId = navigationCoordinator.selectedAlbumId {
                            AlbumDetailView(albumId: albumId)
                                .id(albumId)
                        } else {
                            Text("empty.select_album")
                                .foregroundStyle(.secondary)
                                .padding(.leading, libraryLeadingInset)
                        }

                    case .artists:
                        if let artistId = navigationCoordinator.selectedArtistId {
                            ArtistDetailView(artistId: artistId)
                                .id(artistId)
                        } else {
                            Text("empty.select_artist")
                                .foregroundStyle(.secondary)
                                .padding(.leading, libraryLeadingInset)
                        }

                    case .playlists:
                        if let playlistId = navigationCoordinator.selectedPlaylistId {
                            PlaylistDetailView(playlistId: playlistId)
                                .id(playlistId)
                        } else {
                            Text("empty.select_playlist")
                                .foregroundStyle(.secondary)
                                .padding(.leading, libraryLeadingInset)
                        }

                    default:
                        EmptyView()
                    }
                }
                .id(detailIdentity)
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeInOut(duration: 0.22), value: detailIdentity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
