//
//  LoggedInContentRouterView.swift
//  Spotifly
//
//  Routes the main logged-in content column based on coordinator state.
//

import SwiftUI

struct LoggedInContentRouterView: View {
    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(SearchService.self) private var searchService
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.displayScale) private var displayScale

    let onLogout: () -> Void
    /// The toolbar field's text, which filters Favorites while it shows.
    var favoritesFilter = ""

    @State private var startpagePalette: [Color] = DetailHeaderPaletteMemory.activePalette
    @State private var loadedStartpageArtworkKey: String?

    private var resolvedStartpagePalette: [Color]? {
        guard let track = playbackViewModel.currentTrack else { return nil }
        if let visual = CurrentTrackVisualCache.cachedVisual(for: track.images, scale: displayScale) {
            return visual.palette
        }
        return loadedStartpageArtworkKey != nil ? startpagePalette : ArtworkColorExtractor.defaultPalette
    }

    private var activeBackdropPalette: [Color]? {
        guard !store.searchIsLoading, navigationCoordinator.displayedSearchQuery == nil else {
            return nil
        }
        switch navigationCoordinator.selectedNavigationItem {
        case .favorites:
            return FavoritesListView.pinkBackdropPalette
        case .startpage:
            return resolvedStartpagePalette
        default:
            return nil
        }
    }

    /// The route's section's page, or a search's.
    ///
    /// Not a `NavigationStack`: the split view's detail column takes its pushes over and drops
    /// everything `LoggedInView` lays around the router, the now-playing bar among it. A search's
    /// all-tracks page is drawn here from the search's own results, so the search's state governs
    /// both of its pages.
    private var routeIdentity: String {
        if store.searchIsLoading {
            return "search:loading"
        }
        if let query = navigationCoordinator.displayedSearchQuery {
            return "search:\(query):\(String(describing: navigationCoordinator.current.searchScope))"
        }
        return String(describing: navigationCoordinator.selectedNavigationItem)
    }

    var body: some View {
        ZStack(alignment: .top) {
            DetailHeaderBackdrop(palette: activeBackdropPalette ?? ArtworkColorExtractor.defaultPalette)
                .opacity(activeBackdropPalette == nil ? 0 : 1)
                .animation(.easeInOut(duration: 0.30), value: activeBackdropPalette != nil)
                .frame(height: 315)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea(.all, edges: .top)
                .allowsHitTesting(false)

            ZStack {
                Group {
                    if store.searchIsLoading {
                        SearchResultsSkeleton()
                    } else if let query = navigationCoordinator.displayedSearchQuery,
                              let searchResults = store.searchResults(for: query)
                    {
                        SearchResultsView(query: query, searchResults: searchResults, scope: navigationCoordinator.current.searchScope)
                    } else if let query = navigationCoordinator.displayedSearchQuery,
                              let failure = store.searchFailure(for: query)
                    {
                        InlineLoadError(failure: failure) { await searchService.search(query: query) }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        contentView
                    }
                }
                .id(routeIdentity)
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .animation(.easeInOut(duration: 0.22), value: routeIdentity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: playbackViewModel.currentTrack?.images) {
            let images = playbackViewModel.currentTrack?.images
            let key = images?.variants.first?.url.absoluteString ?? ""
            guard !key.isEmpty else {
                loadedStartpageArtworkKey = nil
                return
            }
            guard loadedStartpageArtworkKey != key else { return }
            let extracted = await DetailHeaderPaletteMemory.resolvePalette(for: images, scale: displayScale)
            guard !Task.isCancelled else { return }
            startpagePalette = extracted
            loadedStartpageArtworkKey = key
        }
    }

    @ViewBuilder
    private var contentView: some View {
        switch navigationCoordinator.selectedNavigationItem {
        case .startpage:
            StartpageView()

        case .favorites:
            FavoritesListView(filter: favoritesFilter)

        case .playlists:
            PlaylistsListView()

        case .albums:
            AlbumsListView()

        case .artists:
            ArtistsListView()

        case .queue:
            QueueListView()

        case .speakers:
            SpeakersView()

        case .profile:
            // Drawn whether or not the profile loaded. `onLogout` is the app's logout, which
            // also stops playback — and which is the only way to clear a revoked grant from
            // inside the app, so it must not be gated on a request that the same revoked grant
            // would have failed.
            UserProfileView(userProfile: store.userProfile, onLogout: onLogout)

        case .searchResults:
            // The search page before a search; a query's results are drawn above.
            SearchHomeView()

        case .none:
            Text("empty.select_item")
                .foregroundStyle(.secondary)
        }
    }
}
