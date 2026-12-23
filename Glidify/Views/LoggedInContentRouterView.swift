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
    @Environment(\.colorScheme) private var colorScheme

    let onLogout: () -> Void
    /// The toolbar field's text, which filters Favorites while it shows.
    var favoritesFilter = ""
    var animateTransitions = true
    var rendersBackdrop = true
    /// When true, Startpage/Favorites/Queue are rendered by native AppKit hosts in AppKitPanelShell.
    /// Freeze the outgoing SwiftUI page (e.g. Speakers/Profile/Search) instead of swapping to EmptyView
    /// or mounting a duplicate SwiftUI Startpage during the shell's GPU crossfade.
    var usesNativeTwoColHosts = false

    private enum ContentSlot: Equatable {
        case startpage
        case favorites
        case searchActive
        case other(String)
    }

    @State private var startpagePalette: [Color] = DetailHeaderPaletteMemory.activePalette
    @State private var loadedStartpageArtworkKey: String?
    @State private var searchPalette: [Color]?
    @State private var loadedSearchArtworkKey: String?
    @State private var hasMountedStartpage = false
    @State private var hasMountedFavorites = false
    @State private var displayedSlot: ContentSlot?
    @State private var outgoingSlot: ContentSlot?
    @State private var frozenOtherNavItem: NavigationItem?
    @State private var frozenOtherRoute: String?
    @State private var incomingOpacity: Double = 1.0
    @State private var outgoingOpacity: Double = 0.0
    @State private var transitionToken: UInt64 = 0

    private var resolvedStartpagePalette: [Color]? {
        guard let track = playbackViewModel.currentTrack else { return nil }
        if let visual = CurrentTrackVisualCache.cachedVisual(for: track.images, scale: displayScale) {
            return visual.palette
        }
        return loadedStartpageArtworkKey != nil ? startpagePalette : ArtworkColorExtractor.defaultPalette
    }

    private var currentSearchTopArtwork: ImageSet? {
        guard !store.searchIsLoading,
              let query = navigationCoordinator.displayedSearchQuery,
              let results = store.searchResults(for: query)
        else { return nil }
        return SearchBackdropHelper.topArtwork(
            for: results,
            scope: navigationCoordinator.current.searchScope,
            store: store,
        )
    }

    private func backdropPalette(for slot: ContentSlot) -> [Color]? {
        switch slot {
        case .favorites:
            FavoritesListView.pinkBackdropPalette
        case .startpage:
            resolvedStartpagePalette
        case .searchActive:
            if let topArt = currentSearchTopArtwork {
                DetailHeaderPaletteMemory.shared.cachedPalette(for: topArt, scale: displayScale)
                    ?? (loadedSearchArtworkKey == topArt.variants.first?.url.absoluteString ? searchPalette : nil)
            } else {
                nil
            }
        case .other(let route):
            if route.contains("localFiles") {
                LocalFilesView.localBackdropPalette
            } else if route == "queue" {
                resolvedStartpagePalette
            } else if route == "profile" {
                if let url = store.userProfile?.imageURL,
                   let cached = DetailHeaderPaletteMemory.shared.cachedPalette(for: url)
                {
                    cached
                } else {
                    DetailHeaderPaletteMemory.shared.sectionPalette(for: .profile) ?? UserProfileView.fallbackPalette(for: colorScheme)
                }
            } else {
                nil
            }
        }
    }

    /// The route's section's page, or a search's.
    ///
    /// Keep all active search states under one identity so `SearchResultsView` (and its Liquid Glass
    /// scope pill) persists across loading → loaded → scope switches with smooth in-place transitions.
    private var routeIdentity: String {
        if store.searchIsLoading || navigationCoordinator.displayedSearchQuery != nil {
            return "search:active"
        }
        return String(describing: navigationCoordinator.selectedNavigationItem)
    }

    var body: some View {
        let activeRoute = routeIdentity
        let navItem = navigationCoordinator.selectedNavigationItem
        let isThreeColTarget = navItem == .albums || navItem == .artists || navItem == .playlists
        let isSearching = store.searchIsLoading || navigationCoordinator.displayedSearchQuery != nil
        let isTargetStartpage = !isSearching && navItem == .startpage
        let isTargetFavorites = !isSearching && navItem == .favorites
        let targetSlot: ContentSlot = if isSearching {
            .searchActive
        } else if isTargetStartpage {
            .startpage
        } else if isTargetFavorites {
            .favorites
        } else {
            .other(activeRoute)
        }
        let shownSlot = displayedSlot ?? targetSlot
        // When leaving 2-col for Albums/Playlists/Artists, freeze the backdrop on shownSlot so
        // Favorites' / Startpage's gradient stays alive while fading out instead of cutting on frame 0.
        let activeBackdropPalette = backdropPalette(for: isThreeColTarget ? shownSlot : targetSlot)

        ZStack(alignment: .top) {
            if rendersBackdrop {
                DetailHeaderBackdrop(palette: activeBackdropPalette ?? ArtworkColorExtractor.defaultPalette, animatePaletteChange: animateTransitions)
                    .opacity(activeBackdropPalette == nil ? 0 : 1)
                    .animation(animateTransitions ? .easeInOut(duration: 0.30) : nil, value: activeBackdropPalette != nil)
                    .frame(height: 315)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(.all, edges: .top)
                    .allowsHitTesting(false)
            }

            // Staggered overlapping dissolve without .scaleEffect: no blink to black, no 100%-on-100%
            // text clash, and Startpage's Liquid Glass QuickPickTiles never re-rasterize under scale.
            let isStartpageShown = shownSlot == .startpage
            let isStartpageOutgoing = !isStartpageShown && outgoingSlot == .startpage
            let isFavoritesShown = shownSlot == .favorites
            let isFavoritesOutgoing = !isFavoritesShown && outgoingSlot == .favorites
            let isSearchShown = shownSlot == .searchActive
            let isSearchOutgoing = !isSearchShown && outgoingSlot == .searchActive
            let isOtherShown: Bool = {
                if case .other = shownSlot { return true }
                return false
            }()
            let isOtherOutgoing: Bool = {
                if !isOtherShown, case .other = outgoingSlot { return true }
                return false
            }()
            let showOther = isOtherShown || isOtherOutgoing
            let showSearch = isSearchShown || isSearchOutgoing

            ZStack {
                if hasMountedStartpage {
                    StartpageView()
                        .frozenWhenInactive(isStartpageShown || isStartpageOutgoing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isStartpageShown ? incomingOpacity : (isStartpageOutgoing ? outgoingOpacity : 0))
                        .zIndex(isStartpageShown ? 2 : (isStartpageOutgoing ? 1 : 0))
                        .allowsHitTesting(isStartpageShown)
                        .accessibilityHidden(!isStartpageShown)
                }

                if hasMountedFavorites {
                    FavoritesListView(filter: favoritesFilter)
                        .frozenWhenInactive(isFavoritesShown || isFavoritesOutgoing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isFavoritesShown ? incomingOpacity : (isFavoritesOutgoing ? outgoingOpacity : 0))
                        .zIndex(isFavoritesShown ? 2 : (isFavoritesOutgoing ? 1 : 0))
                        .allowsHitTesting(isFavoritesShown)
                        .accessibilityHidden(!isFavoritesShown)
                }

                if showSearch {
                    let activeQuery = navigationCoordinator.displayedSearchQuery ?? ""
                    SearchResultsView(
                        query: activeQuery,
                        isLoading: store.searchIsLoading,
                        searchResults: store.searchIsLoading ? nil : store.searchResults(for: activeQuery),
                        failure: store.searchIsLoading ? nil : store.searchFailure(for: activeQuery),
                        scope: navigationCoordinator.current.searchScope,
                    )
                    .id("search:active")
                    .opacity(isSearchShown ? incomingOpacity : outgoingOpacity)
                    .zIndex(isSearchShown ? 2 : 1)
                    .allowsHitTesting(isSearchShown)
                    .accessibilityHidden(!isSearchShown)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if showOther {
                    otherContentView(for: frozenOtherNavItem ?? navItem)
                        .id(frozenOtherRoute ?? activeRoute)
                        .opacity(isOtherShown ? incomingOpacity : outgoingOpacity)
                        .zIndex(isOtherShown ? 2 : 1)
                        .allowsHitTesting(isOtherShown)
                        .accessibilityHidden(!isOtherShown)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: targetSlot, initial: true) { _, next in
                let isNativeHostTarget = isThreeColTarget
                    || (usesNativeTwoColHosts && !isSearching && (navItem == .startpage || navItem == .favorites || navItem == .queue))
                guard !isNativeHostTarget else { return }
                if !usesNativeTwoColHosts {
                    if next == .startpage, !hasMountedStartpage { hasMountedStartpage = true }
                    if next == .favorites, !hasMountedFavorites { hasMountedFavorites = true }
                }
                if case .other = next, !isSearching {
                    frozenOtherNavItem = navItem
                    frozenOtherRoute = activeRoute
                }
                transitionToken &+= 1
                let token = transitionToken
                let shouldAnimate = animateTransitions
                    || (displayedSlot != nil && (displayedSlot == .searchActive || next == .searchActive))
                guard shouldAnimate, let current = displayedSlot, current != next else {
                    var tx = Transaction()
                    tx.animation = nil
                    withTransaction(tx) {
                        outgoingSlot = nil
                        displayedSlot = next
                        outgoingOpacity = 0.0
                        incomingOpacity = 1.0
                    }
                    return
                }
                var tx = Transaction()
                tx.animation = nil
                withTransaction(tx) {
                    outgoingSlot = current
                    outgoingOpacity = 1.0
                    displayedSlot = next
                    incomingOpacity = 0.0
                }
                DispatchQueue.main.async {
                    guard transitionToken == token else { return }
                    withAnimation(.easeInOut(duration: 0.26)) {
                        outgoingOpacity = 0.0
                        incomingOpacity = 1.0
                    }
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(310))
                    guard transitionToken == token else { return }
                    var cleanup = Transaction()
                    cleanup.animation = nil
                    withTransaction(cleanup) {
                        outgoingSlot = nil
                        outgoingOpacity = 0.0
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: rendersBackdrop ? playbackViewModel.currentTrack?.images : nil) {
            guard rendersBackdrop else { return }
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
        .task(id: rendersBackdrop ? currentSearchTopArtwork : nil) {
            guard rendersBackdrop else { return }
            let images = currentSearchTopArtwork
            let key = images?.variants.first?.url.absoluteString ?? ""
            guard !key.isEmpty else {
                searchPalette = nil
                loadedSearchArtworkKey = nil
                return
            }
            if let cached = DetailHeaderPaletteMemory.shared.cachedPalette(for: images, scale: displayScale) {
                searchPalette = cached
                loadedSearchArtworkKey = key
                return
            }
            let extracted = await DetailHeaderPaletteMemory.resolvePalette(for: images, scale: displayScale)
            guard !Task.isCancelled else { return }
            searchPalette = extracted
            loadedSearchArtworkKey = key
        }
    }

    @ViewBuilder
    private func otherContentView(for item: NavigationItem?) -> some View {
        switch item {
        case .queue:
            QueueListView()

        case .speakers:
            SpeakersView()

        case .localFiles:
            LocalFilesView()

        case .profile:
            // Drawn whether or not the profile loaded. `onLogout` is the app's logout, which
            // also stops playback — and which is the only way to clear a revoked grant from
            // inside the app, so it must not be gated on a request that the same revoked grant
            // would have failed.
            UserProfileView(userProfile: store.userProfile, onLogout: onLogout)

        case .searchResults:
            // The search page before a search; a query's results are drawn above.
            SearchHomeView()

        case .startpage, .favorites, .playlists, .albums, .artists, .none:
            EmptyView()
        }
    }
}
