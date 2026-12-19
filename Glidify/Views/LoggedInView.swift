//
//  LoggedInView.swift
//  Spotifly
//
//  Created by Ralph von der Heyden on 30.12.25.
//

import AppKit
import SwiftUI

struct LoggedInView: View {
    /// The store and services, which outlive this window; see `LoggedInSession`.
    let session: LoggedInSession
    let onLogout: () -> Void

    @Environment(WindowState.self) private var windowState
    @Environment(PlayerModel.self) private var player

    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.openSettings) private var openSettings

    /// Where this window is, which goes with it.
    @State private var navigationCoordinator: NavigationCoordinator
    private let debugPrefs = DebugHUDPreferences.shared

    private var currentDebugContextLabel: String {
        if windowState.isFullScreenPlayer { return "FullScreen" }
        if navigationCoordinator.displayedSearchQuery != nil { return "Search" }
        switch navigationCoordinator.selectedNavigationItem {
        case .startpage: return "Startpage"
        case .favorites: return "Favorites"
        case .playlists: return "Playlists"
        case .albums: return "Albums"
        case .artists: return "Artists"
        case .queue: return "Queue"
        case .speakers: return "Speakers"
        case .profile: return "Profile"
        case .searchResults: return "Search"
        case .none: return "Home"
        }
    }

    init(session: LoggedInSession, onLogout: @escaping () -> Void) {
        self.session = session
        self.onLogout = onLogout
        _navigationCoordinator = State(initialValue: NavigationCoordinator(store: session.store))
    }

    private nonisolated enum InspectorWidthTier: Equatable {
        case regular
        case large
        case ultraWide

        init(width: CGFloat) {
            if width >= 1860 {
                self = .ultraWide
            } else if width >= 1460 {
                self = .large
            } else {
                self = .regular
            }
        }
    }

    static let panelAnimation: Animation = .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)

    @State private var searchText = ""
    @State private var inspectorWidthTier: InspectorWidthTier = .regular
    @State private var mountedLibrarySections: Set<NavigationItem> = []
    private let scaleState = UIScaleState.shared

    /// Tiered inspector width avoids re-laying out LoggedInView on every frame of sidebar animation.
    private var responsiveInspectorWidth: CGFloat {
        let s = scaleState.scale
        let base: CGFloat = switch inspectorWidthTier {
        case .regular: NowPlayingInspector.width
        case .large: 390
        case .ultraWide: 430
        }
        return base * s
    }

    private var responsiveSearchWidth: CGFloat {
        let s = scaleState.scale
        if windowState.isInspectorPresented {
            return max(260 * s, responsiveInspectorWidth - 24 * s)
        }
        return (inspectorWidthTier == .regular ? 226 : 268) * s
    }

    /// Preferred sidebar & inner library column widths persisted cleanly across launches and tab switches.
    @AppStorage("sidebarColumnWidth") private var persistedSidebarWidth: Double = 232
    @State private var sidebarWidth: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: "sidebarColumnWidth")
        return (saved >= 200 && saved <= 380) ? CGFloat(saved) : 232
    }()
    @AppStorage("libraryColumnWidth") private var persistedLibraryWidth: Double = 260
    @State private var libraryWidth: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: "libraryColumnWidth")
        return (saved >= 84 && saved <= 480) ? CGFloat(saved) : 260
    }()
    private static let sidebarMinWidth: CGFloat = 200
    private static let sidebarMaxWidth: CGFloat = 380
    private static let libraryMinWidth: CGFloat = 84
    private static let libraryMaxWidth: CGFloat = 420

    private func scaledSidebarWidth(scale s: CGFloat) -> CGFloat {
        min(Self.sidebarMaxWidth * s, max(Self.sidebarMinWidth * s, sidebarWidth * s))
    }

    private func sidebarToggleLeadingX(scale s: CGFloat) -> CGFloat {
        if windowState.isSidebarVisible {
            return max(84, scaledSidebarWidth(scale: s) - 46 * s)
        }
        if navigationCoordinator.needsThreeColumnLayout {
            let scaledLibraryWidth = min(Self.libraryMaxWidth * s, max(Self.libraryMinWidth * s, libraryWidth * s))
            return scaledLibraryWidth + SidebarResizeDivider.totalWidth + 14 * s
        }
        return 80 + 14 * s
    }

    var body: some View {
        let s = scaleState.scale
        ZStack(alignment: .topLeading) {
            if windowState.isMiniPlayerMode {
                NowPlayingBarView()
            } else {
                let sidebarTotalWidth = scaledSidebarWidth(scale: s) + SidebarResizeDivider.totalWidth
                HStack(spacing: 0) {
                    HStack(spacing: 0) {
                        SidebarView(
                            selection: $navigationCoordinator.selectedNavigationItem,
                            userProfile: session.store.userProfile,
                        )
                        .padding(.top, DetailTopBar.height(scale: s))
                        .layoutFirewall()
                        .frame(width: scaledSidebarWidth(scale: s))
                        .background {
                            SidebarVisualEffectBackground()
                                .ignoresSafeArea(.all)
                        }
                        .overlay(alignment: .topLeading) {
                            WindowDragArea()
                                .frame(height: DetailTopBar.height(scale: s))
                                .ignoresSafeArea(.container, edges: .top)
                        }

                        SidebarResizeDivider(
                            width: $sidebarWidth,
                            minWidth: Self.sidebarMinWidth,
                            maxWidth: Self.sidebarMaxWidth,
                            onCommit: { newWidth in
                                persistedSidebarWidth = Double(newWidth)
                            },
                        )
                    }
                    .frame(width: sidebarTotalWidth)
                    .frame(width: windowState.isSidebarVisible ? sidebarTotalWidth : 0, alignment: .trailing)
                    .opacity(windowState.isSidebarVisible ? 1 : 0)
                    .clipped()
            .animation(Self.panelAnimation, value: windowState.isSidebarVisible)
                    .allowsHitTesting(windowState.isSidebarVisible)
                    .accessibilityHidden(!windowState.isSidebarVisible)
                    .ignoresSafeArea(.container, edges: .top)
                    .zIndex(2)

                    contentRegion
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .zIndex(0)
                }
                .onChange(of: navigationCoordinator.selectedNavigationItem, initial: true) { old, new in
                    if new == .playlists || new == .albums || new == .artists, let new {
                        mountedLibrarySections.insert(new)
                    }
                    if new == .favorites {
                        searchText = ""
                    } else if old == .favorites {
                        searchText = navigationCoordinator.displayedSearchQuery ?? ""
                    }
                }
                .onChange(of: windowState.isInspectorPresented) { _, _ in
                    let win = NSApp.mainWindow ?? NSApp.keyWindow
                    let key = ObjectIdentifier(windowState)
                    ScrollCursorLock.shared.setScrolling(true, key: key, window: win)
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(320))
                        ScrollCursorLock.shared.setScrolling(false, key: key, window: win)
                    }
                }
                .onChange(of: searchText) { _, newValue in handleSearchTextChange(newValue) }
                .onChange(of: navigationCoordinator.displayedSearchQuery) { _, query in
                    if let query {
                        if query != searchText {
                            searchText = query
                        }
                    } else if navigationCoordinator.selectedNavigationItem == .searchResults {
                        searchText = ""
                    }
                }
                .allowsHitTesting(!windowState.isFullScreenPlayer)
                .accessibilityHidden(windowState.isFullScreenPlayer)
            }

            if !windowState.isFullScreenPlayer && !windowState.isMiniPlayerMode {
                let toggleX = sidebarToggleLeadingX(scale: s)
                let toggleY = max(5, (DetailTopBar.height(scale: s) - 34 * s) / 2)

                TopBarGlassCircleButton(
                    title: "sidebar.toggle",
                    systemImage: "sidebar.left",
                    scale: s,
                ) {
                    windowState.toggleSidebar()
                }
                .offset(x: toggleX, y: toggleY)
                .animation(Self.panelAnimation, value: windowState.isSidebarVisible)
                .animation(Self.panelAnimation, value: navigationCoordinator.needsThreeColumnLayout)
                .ignoresSafeArea(.container, edges: .top)
                .zIndex(5)
            }

            if windowState.isFullScreenPlayer {
                FullScreenPlayerView()
                    .layoutFirewall()
                    .ignoresSafeArea(.all)
                    .zIndex(10)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: debugPrefs.side == .trailing ? .topTrailing : .topLeading) {
            if debugPrefs.isPerformanceHUDEnabled && !windowState.isMiniPlayerMode {
                DebugPerformanceOverlay(
                    activeContext: currentDebugContextLabel,
                    inspectorOpen: windowState.isInspectorPresented,
                    sidebarOpen: windowState.isSidebarVisible,
                    isPlaying: playbackViewModel.isPlaying,
                    uiScale: s,
                    entitySummaryProvider: {
                        "T:\(session.store.tracks.count) A:\(session.store.albums.count) P:\(session.store.playlists.count)"
                    },
                    trackLabel: playbackViewModel.currentTrack.map { "\($0.artistName) - \($0.name)" } ?? "None",
                )
                .padding(.top, windowState.isFullScreenPlayer ? 64 : 52)
                .padding(.horizontal, 12)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: debugPrefs.side == .trailing ? .topTrailing : .topLeading)))
            }
        }
        .frame(
            minWidth: windowState.isMiniPlayerMode ? nil : 820,
            minHeight: windowState.isMiniPlayerMode ? nil : 540,
        )
        .background(
            WindowChromeConfigurator(),
        )
        .animation(.easeOut(duration: 0.22), value: windowState.isFullScreenPlayer)
        .background(windowState.isMiniPlayerMode ? Color(NSColor.windowBackgroundColor) : Color.clear)
        .background(MouseNavigationButtons(coordinator: navigationCoordinator))
        // Inside the environment below, so the modifier reads the services from it.
        .modifier(LoggedInLifecycleModifier())
        .onAppear {
            PerfBenchRunner.startIfRequested(
                store: session.store,
                coordinator: navigationCoordinator,
                windowState: windowState,
                playbackViewModel: playbackViewModel,
            )
        }
        .environment(session: session)
        .environment(navigationCoordinator)
        // Scene values, which the menu sees whenever the window is key, whatever has focus
        // inside it. The Navigate menu's ⌘1–⌘4, ⌘[ and ⌘] are the only registration of those
        // shortcuts.
        .focusedSceneValue(\.navigationCoordinator, navigationCoordinator)
        .focusedSceneValue(\.homeService, session.homeService)
        .focusedSceneValue(\.sectionRefreshAction, refreshAction(for: navigationCoordinator.selectedNavigationItem))
        .onChange(of: session.store.searchCacheEvictionRevision) {
            navigationCoordinator.invalidateUnviewableRoutes()
        }
        // A failed search's page goes with its failure, from the history too.
        .onChange(of: session.store.failedSearch?.query) {
            navigationCoordinator.invalidateUnviewableRoutes()
        }
        .onChange(of: session.store.deletedEntitySelections) {
            navigationCoordinator.invalidateUnviewableRoutes()
        }
    }

    /// Side-by-side layout with a warmly mounted middle library column that slides cleanly
    /// without destroying/rebuilding library lists on every section change.
    private var contentRegion: some View {
        let threeCol = navigationCoordinator.needsThreeColumnLayout
        let s = scaleState.scale
        let scaledLibraryWidth = min(Self.libraryMaxWidth * s, max(Self.libraryMinWidth * s, libraryWidth * s))
        let libraryTotalWidth = scaledLibraryWidth + SidebarResizeDivider.totalWidth
        let trafficClearance: CGFloat = (!windowState.isSidebarVisible && !threeCol) ? 80 : 0
        let dockClearance = NowPlayingBarView.barClearance(scale: s)
        let inspW = responsiveInspectorWidth
        let inspectorTotalWidth = inspW + 1

        return HStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    WindowDragArea()
                        .frame(height: windowState.isSidebarVisible ? 10 * s : DetailTopBar.height(scale: s))

                    LibraryColumnRouterView(
                        activeSection: threeCol ? navigationCoordinator.selectedNavigationItem : nil,
                        mountedSections: mountedLibrarySections,
                    )
                    .layoutFirewall()
                    .frame(maxHeight: .infinity)
                    .clipped()
                    .contentMargins(.bottom, dockClearance)
                }
                .frame(width: scaledLibraryWidth)
                .background(.background, ignoresSafeAreaEdges: .all)

                SidebarResizeDivider(
                    width: $libraryWidth,
                    minWidth: Self.libraryMinWidth,
                    maxWidth: Self.libraryMaxWidth,
                    onCommit: { newWidth in
                        persistedLibraryWidth = Double(newWidth)
                    },
                )
            }
            .frame(width: libraryTotalWidth)
            .frame(width: threeCol ? libraryTotalWidth : 0, alignment: .trailing)
            .opacity(threeCol ? 1 : 0)
            .clipped()
            .animation(Self.panelAnimation, value: threeCol)
            .allowsHitTesting(threeCol)
            .accessibilityHidden(!threeCol)

            HStack(spacing: 0) {
                ZStack {
                    if threeCol {
                        LoggedInDetailRouterView()
                            .layoutFirewall()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(.opacity)
                    } else {
                        contentRouter
                            .layoutFirewall()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.22), value: threeCol)
                .contentMargins(.bottom, dockClearance)
                .layoutPriority(1)

                HStack(spacing: 0) {
                    Divider()
                    NowPlayingInspector()
                        .layoutFirewall()
                        .frame(width: inspW)
                        .frame(maxHeight: .infinity)
                }
                .frame(width: inspectorTotalWidth)
                .frame(width: windowState.isInspectorPresented ? inspectorTotalWidth : 0, alignment: .leading)
                .opacity(windowState.isInspectorPresented ? 1 : 0)
                .clipped()
                .animation(Self.panelAnimation, value: windowState.isInspectorPresented)
                .allowsHitTesting(windowState.isInspectorPresented)
                .accessibilityHidden(!windowState.isInspectorPresented)
            }
            .safeAreaBar(edge: .top, spacing: 0) {
                DetailTopBar(
                    searchText: $searchText,
                    leadingTrafficLightOffset: trafficClearance,
                    searchWidth: responsiveSearchWidth,
                    onSubmitSearch: {
                        if !isFilteringFavorites {
                            performSearch()
                        }
                    },
                )
            }
            .background(Color(NSColor.windowBackgroundColor), ignoresSafeAreaEdges: .all)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .onGeometryChange(for: InspectorWidthTier.self) { proxy in
                InspectorWidthTier(width: proxy.size.width)
            } action: { tier in
                if tier != inspectorWidthTier {
                    inspectorWidthTier = tier
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .overlay(alignment: .bottom) {
            NowPlayingBarView()
                .padding(.trailing, windowState.isInspectorPresented ? inspectorTotalWidth : 0)
                .animation(Self.panelAnimation, value: windowState.isInspectorPresented)
        }
        .alert(
            "soloist.set_up_title",
            isPresented: Bindable(playbackViewModel).needsSoloist,
        ) {
            Button("soloist.open_settings") {
                openSettings()
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("soloist.set_up_message")
        }
    }

    private var contentRouter: some View {
        LoggedInContentRouterView(onLogout: onLogout, favoritesFilter: isFilteringFavorites ? searchText : "")
    }

    private var isFilteringFavorites: Bool {
        navigationCoordinator.selectedNavigationItem == .favorites
    }

    private func performSearch() {
        let query = searchText
        Task {
            debugLog("Search", "Starting search for: \(query)")
            await session.searchService.search(query: query)
            debugLog("Search", "After search - results: \(session.store.searchResults(for: query) != nil), error: \(session.store.failedSearch?.failure.message ?? "nil")")
            // The page opens for a failure too, to say so. The field can be cleared while the
            // request is in flight, which already left the results view; do not navigate back
            // into it behind the user.
            if !searchText.isEmpty {
                navigationCoordinator.navigateToSearchResults(query: query)
            }
        }
    }

    private func handleSearchTextChange(_ newValue: String) {
        guard newValue.isEmpty else { return }
        session.searchService.clearFailure()

        if navigationCoordinator.displayedSearchQuery != nil {
            navigationCoordinator.showSearchHome()
        }
    }

    /// What the toolbar's refresh button does in a section, or nil where there is nothing to
    /// fetch again, and so no button: the queue and Speakers are pushed by the player and the
    /// cluster. One switch for both, so a section cannot show a button that does nothing.
    ///
    /// The same load as pull-to-refresh and Try again. The service resets the paging, and the
    /// first page replaces the list, so the old one stays on screen until the answer arrives.
    /// The selection stays: one past the first page, or opened from elsewhere, is shown as the
    /// section's ephemeral entry, as after any other load.
    private func refreshAction(for section: NavigationItem?) -> (@MainActor () async -> Void)? {
        switch section {
        case .playlists:
            {
                try? await session.playlistService.loadUserPlaylists(forceRefresh: true)
            }

        case .albums:
            {
                try? await session.albumService.loadUserAlbums(forceRefresh: true)
            }

        case .artists:
            {
                try? await session.artistService.loadUserArtists(forceRefresh: true)
            }

        case .favorites:
            {
                try? await session.trackService.loadFavorites(forceRefresh: true)
            }

        case .startpage:
            {
                await session.homeService.refresh()
            }

        case .searchResults, .queue, .speakers, .profile, nil:
            nil
        }
    }
}

private struct LibraryColumnRouterView: View {
    let activeSection: NavigationItem?
    let mountedSections: Set<NavigationItem>

    var body: some View {
        ZStack {
            if mountedSections.contains(.playlists) {
                let isActive = activeSection == .playlists
                PlaylistsListView(isActive: isActive)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
            if mountedSections.contains(.albums) {
                let isActive = activeSection == .albums
                AlbumsListView(isActive: isActive)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
            if mountedSections.contains(.artists) {
                let isActive = activeSection == .artists
                ArtistsListView(isActive: isActive)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
        }
        .animation(.easeOut(duration: 0.16), value: activeSection)
    }
}

/// Configures native transparent window chrome cleanly once per window without adding an
/// AppKit `NSToolbar` (which intercepts top-bar clicks or triggers titlebar height resizes).
private struct WindowChromeConfigurator: NSViewRepresentable {
    final class Coordinator {
        weak var configuredWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.configuredWindow == nil else { return }
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            AppRenderLifecycle.shared.attach(to: window)
            guard coordinator.configuredWindow !== window else { return }
            coordinator.configuredWindow = window
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.titleVisibility = .hidden
            window.toolbar = nil
        }
    }
}

/// Native translucent macOS `.sidebar` background behind our pure-SwiftUI collapsible sidebar.
private struct SidebarVisualEffectBackground: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_: NSVisualEffectView, context _: Context) {}
}

/// Draggable vertical divider for resizing the docked navigation or library column smoothly.
private struct SidebarResizeDivider: View {
    static let totalWidth: CGFloat = 7
    @Binding var width: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let onCommit: (CGFloat) -> Void

    @State private var dragStartWidth: CGFloat?
    @State private var isHovering = false
    @State private var hasPushedCursor = false

    var body: some View {
        Rectangle()
            .fill(isHovering || dragStartWidth != nil ? Color.primary.opacity(0.28) : Color(NSColor.separatorColor).opacity(0.65))
            .frame(width: 1)
            .frame(width: 7)
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                if hovering {
                    if !hasPushedCursor {
                        NSCursor.resizeLeftRight.push()
                        CursorSetCoalescer.invalidate()
                        hasPushedCursor = true
                    }
                } else if dragStartWidth == nil, hasPushedCursor {
                    NSCursor.pop()
                    CursorSetCoalescer.invalidate()
                    hasPushedCursor = false
                }
            }
            .gesture(
                // Use .global coordinates so moving the divider itself never shifts the drag origin.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStartWidth ?? width
                        if dragStartWidth == nil {
                            dragStartWidth = start
                        }
                        width = min(maxWidth, max(minWidth, start + value.translation.width))
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                        if !isHovering, hasPushedCursor {
                            NSCursor.pop()
                            CursorSetCoalescer.invalidate()
                            hasPushedCursor = false
                        }
                        onCommit(width)
                    },
            )
    }
}
