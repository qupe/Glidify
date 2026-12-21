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
    var animateTransitions = true
    var rendersBackdrop = true
    /// When true, Startpage/Favorites/Queue are rendered by native AppKit hosts in AppKitPanelShell.
    /// Freeze the outgoing SwiftUI page (e.g. Speakers/Profile/Search) instead of swapping to EmptyView
    /// or mounting a duplicate SwiftUI Startpage during the shell's GPU crossfade.
    var usesNativeTwoColHosts = false

    private enum ContentSlot: Equatable {
        case startpage
        case favorites
        case other(String)
    }

    @State private var startpagePalette: [Color] = DetailHeaderPaletteMemory.activePalette
    @State private var loadedStartpageArtworkKey: String?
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

    private func backdropPalette(for slot: ContentSlot) -> [Color]? {
        switch slot {
        case .favorites:
            FavoritesListView.pinkBackdropPalette
        case .startpage:
            resolvedStartpagePalette
        case .other:
            nil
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
        let activeRoute = routeIdentity
        let navItem = navigationCoordinator.selectedNavigationItem
        let isThreeColTarget = navItem == .albums || navItem == .artists || navItem == .playlists
        let isSearching = store.searchIsLoading || navigationCoordinator.displayedSearchQuery != nil
        let isTargetStartpage = !isSearching && navItem == .startpage
        let isTargetFavorites = !isSearching && navItem == .favorites
        let targetSlot: ContentSlot = isTargetStartpage ? .startpage : (isTargetFavorites ? .favorites : .other(activeRoute))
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
            let isOtherShown: Bool = {
                if case .other = shownSlot { return true }
                return false
            }()
            let isOtherOutgoing: Bool = {
                if !isOtherShown, case .other = outgoingSlot { return true }
                return false
            }()
            let showOther = isOtherShown || isOtherOutgoing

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

                if showOther {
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
                            otherContentView(for: frozenOtherNavItem ?? navItem)
                        }
                    }
                    .id(isSearching ? activeRoute : (frozenOtherRoute ?? activeRoute))
                    .opacity(isOtherShown ? incomingOpacity : outgoingOpacity)
                    .zIndex(isOtherShown ? 2 : 1)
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
                guard animateTransitions, let current = displayedSlot, current != next else {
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
    }

    @ViewBuilder
    private func otherContentView(for item: NavigationItem?) -> some View {
        switch item {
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

        case .startpage, .favorites, .playlists, .albums, .artists, .none:
            EmptyView()
        }
    }
}
