//
//  AppKitPanelShell.swift
//  Glidify
//
//  Native AppKit panel shell for LoggedInView (Sidebar / Library / Center / Inspector)
//  plus floating TopBarSearchPill, sidebar toggle, and NowPlayingBarView hosts.
//
//  All hosted SwiftUI rootViews are mounted ONCE and driven by an @Observable shell state
//  so toggling panels never replaces NSHostingView.rootView (preserving DetailTopBar's
//  CompactSidebarTopBarNav slide-in/out transitions and ⌘F focus).
//  Sliding panels animate purely via explicit GPU CABasicAnimation on position/opacity
//  (never allowsImplicitAnimation = true, which cascaded into child SwiftUI layers).
//

import AppKit
import Observation
import QuartzCore
import SwiftUI

enum AppKitPanelMetrics {
    static let sidebarMinWidth: CGFloat = 200
    static let sidebarMaxWidth: CGFloat = 380
    static let libraryMinWidth: CGFloat = 84
    static let libraryMaxWidth: CGFloat = 420
    static let dividerWidth: CGFloat = 7
    static let paneFadeOutDuration: CFTimeInterval = 0.09
    static let paneFadeInDuration: CFTimeInterval = 0.18
    static let paneFadeInDelay: CFTimeInterval = 0.09
    static let compactNavFadeDuration: CFTimeInterval = 0.20
    static let crossfadeCurve = CAMediaTimingFunction(name: .easeOut)
    static let fadeInCurve = CAMediaTimingFunction(name: .easeInEaseOut)
    static let floatingBleed: CGFloat = 4

    struct SpringSpec {
        let stiffness: CGFloat
        let damping: CGFloat

        // Exact equivalents of main (bc549ee) SwiftUI springs.
        static let sidebar = SpringSpec(stiffness: 304.62, damping: 30.02)   // .spring(response: 0.36, dampingFraction: 0.86)
        static let library = SpringSpec(stiffness: 385.53, damping: 34.56)   // .spring(response: 0.32, dampingFraction: 0.88)
        static let inspector = SpringSpec(stiffness: 341.51, damping: 32.52) // .spring(response: 0.34, dampingFraction: 0.88)
    }
}

@MainActor
@Observable
final class AppKitPanelShellState {
    var isSidebarVisible: Bool
    var isThreeColumn: Bool
    var hasMountedTwoCol: Bool
    var hasMountedThreeCol: Bool
    var isInspectorPresented: Bool
    var mountedLibrarySections: Set<NavigationItem>
    var activeNavigationItem: NavigationItem?
    var lastLibrarySection: NavigationItem?
    var animateThreeColSwitch = true
    var animateTwoColSwitch = true
    var uiScale: CGFloat
    var inspectorTier: AppKitPanelShellView.InspectorTier = .regular
    var isFilteringFavorites: Bool
    var favoritesFilter = ""

    init(
        isSidebarVisible: Bool,
        isThreeColumn: Bool,
        isInspectorPresented: Bool,
        mountedLibrarySections: Set<NavigationItem>,
        activeNavigationItem: NavigationItem?,
        uiScale: CGFloat,
        isFilteringFavorites: Bool,
    ) {
        self.isSidebarVisible = isSidebarVisible
        self.isThreeColumn = isThreeColumn
        self.hasMountedTwoCol = !isThreeColumn
        self.hasMountedThreeCol = isThreeColumn
        self.isInspectorPresented = isInspectorPresented
        self.mountedLibrarySections = mountedLibrarySections
        self.activeNavigationItem = activeNavigationItem
        self.lastLibrarySection = isThreeColumn ? activeNavigationItem : nil
        self.uiScale = uiScale
        self.isFilteringFavorites = isFilteringFavorites
    }

    var resolvedInspectorWidth: CGFloat {
        inspectorTier.baseWidth * uiScale
    }

    var resolvedSearchWidth: CGFloat {
        if isInspectorPresented {
            return max(260 * uiScale, resolvedInspectorWidth - 24 * uiScale)
        }
        return (inspectorTier == .regular ? 226 : 268) * uiScale
    }

    var maxSearchWidth: CGFloat {
        max(430 * uiScale, resolvedSearchWidth)
    }
}

// MARK: - SwiftUI Bridge

struct AppKitPanelShellRepresentable: NSViewRepresentable {
    let session: LoggedInSession
    let navigationCoordinator: NavigationCoordinator
    let windowState: WindowState
    let player: PlayerModel
    let playbackViewModel: PlaybackViewModel

    let isSidebarVisible: Bool
    let isThreeColumn: Bool
    let isInspectorPresented: Bool
    let mountedLibrarySections: Set<NavigationItem>
    let activeNavigationItem: NavigationItem?
    let initialSidebarWidth: CGFloat
    let initialLibraryWidth: CGFloat
    let uiScale: CGFloat
    let isFilteringFavorites: Bool
    @Binding var searchText: String
    let onSubmitSearch: () -> Void
    let onLogout: () -> Void
    let onCommitSidebarWidth: (CGFloat) -> Void
    let onCommitLibraryWidth: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: AppKitPanelShellView, context _: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 1024, height: 680))
    }

    func makeNSView(context: Context) -> AppKitPanelShellView {
        var initialMounted = mountedLibrarySections
        if isThreeColumn,
           let activeNavigationItem,
           activeNavigationItem == .albums || activeNavigationItem == .playlists || activeNavigationItem == .artists
        {
            initialMounted.insert(activeNavigationItem)
        }
        let shellState = AppKitPanelShellState(
            isSidebarVisible: isSidebarVisible,
            isThreeColumn: isThreeColumn,
            isInspectorPresented: isInspectorPresented,
            mountedLibrarySections: initialMounted,
            activeNavigationItem: activeNavigationItem,
            uiScale: uiScale,
            isFilteringFavorites: isFilteringFavorites,
        )
        shellState.favoritesFilter = isFilteringFavorites ? searchText : ""

        let shell = AppKitPanelShellView(
            sidebarWidth: initialSidebarWidth,
            libraryWidth: initialLibraryWidth,
            isSidebarVisible: isSidebarVisible,
            isThreeColumn: isThreeColumn,
            isInspectorPresented: isInspectorPresented,
            uiScale: uiScale,
        )
        shell.onCommitSidebarWidth = { [weak coordinator = context.coordinator] w in
            coordinator?.parent.onCommitSidebarWidth(w)
        }
        shell.onCommitLibraryWidth = { [weak coordinator = context.coordinator] w in
            coordinator?.parent.onCommitLibraryWidth(w)
        }
        context.coordinator.shell = shell
        context.coordinator.shellState = shellState
        context.coordinator.installPersistentHosts(in: shell, state: shellState)
        shell.layoutPanels(animated: false)
        return shell
    }

    func updateNSView(_ shell: AppKitPanelShellView, context: Context) {
        let coordinator = context.coordinator
        let old = coordinator.parent
        coordinator.parent = self
        guard let state = coordinator.shellState else { return }

        let visibilityChanged = old.isSidebarVisible != isSidebarVisible
            || old.isThreeColumn != isThreeColumn
            || old.isInspectorPresented != isInspectorPresented
        let switchedPane = old.isThreeColumn != isThreeColumn
        let scaleChanged = abs(old.uiScale - uiScale) > 0.001

        // Disable inner router crossfades when entering from the opposite pane so the previous
        // section (e.g. Playlists) never ghosts inside threeColGroupView while fading in over Favorites.
        if switchedPane {
            state.animateThreeColSwitch = false
            state.animateTwoColSwitch = false
        } else if old.activeNavigationItem != activeNavigationItem {
            state.animateThreeColSwitch = isThreeColumn
            state.animateTwoColSwitch = !isThreeColumn
        }

        // Update @Observable shellState in place so NO NSHostingView.rootView is ever replaced.
        if state.isSidebarVisible != isSidebarVisible { state.isSidebarVisible = isSidebarVisible }
        if state.isThreeColumn != isThreeColumn { state.isThreeColumn = isThreeColumn }
        if isThreeColumn && !state.hasMountedThreeCol { state.hasMountedThreeCol = true }
        if !isThreeColumn && !state.hasMountedTwoCol { state.hasMountedTwoCol = true }
        if state.isInspectorPresented != isInspectorPresented { state.isInspectorPresented = isInspectorPresented }
        var effectiveMounted = mountedLibrarySections
        if isThreeColumn,
           let activeNavigationItem,
           activeNavigationItem == .albums || activeNavigationItem == .playlists || activeNavigationItem == .artists
        {
            // Insert synchronously so libraryHost never slides out blank on first visit to a section.
            effectiveMounted.insert(activeNavigationItem)
        }
        if state.mountedLibrarySections != effectiveMounted { state.mountedLibrarySections = effectiveMounted }
        if state.activeNavigationItem != activeNavigationItem { state.activeNavigationItem = activeNavigationItem }
        if isThreeColumn, let activeNavigationItem, state.lastLibrarySection != activeNavigationItem {
            state.lastLibrarySection = activeNavigationItem
        }
        if abs(state.uiScale - uiScale) > 0.001 { state.uiScale = uiScale }
        if state.isFilteringFavorites != isFilteringFavorites { state.isFilteringFavorites = isFilteringFavorites }
        let nextFavFilter = isFilteringFavorites ? searchText : ""
        if state.favoritesFilter != nextFavFilter { state.favoritesFilter = nextFavFilter }

        shell.uiScale = uiScale
        shell.isSidebarVisible = isSidebarVisible
        shell.isThreeColumn = isThreeColumn
        shell.isInspectorPresented = isInspectorPresented

        if visibilityChanged {
            shell.layoutPanels(animated: true)
        } else if scaleChanged {
            shell.layoutPanels(animated: false)
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator {
        var parent: AppKitPanelShellRepresentable
        weak var shell: AppKitPanelShellView?
        var shellState: AppKitPanelShellState?

        init(parent: AppKitPanelShellRepresentable) {
            self.parent = parent
        }

        func installPersistentHosts(in shell: AppKitPanelShellView, state: AppKitPanelShellState) {
            shell.onTierChanged = { [weak state, weak shell] newTier in
                guard let state, let shell, state.inspectorTier != newTier else { return }
                state.inspectorTier = newTier
                shell.layoutPanels(animated: false)
            }
            state.inspectorTier = shell.inspectorTier

            let navBinding = Binding<NavigationItem?>(
                get: { [weak nav = parent.navigationCoordinator] in nav?.selectedNavigationItem },
                set: { [weak nav = parent.navigationCoordinator] in nav?.selectedNavigationItem = $0 },
            )
            let searchBinding = parent.$searchText
            let onSubmit = parent.onSubmitSearch
            let onLogout = parent.onLogout
            let toggleAction: () -> Void = { [weak ws = parent.windowState] in
                ws?.toggleSidebar()
            }

            shell.backdropHost.rootView = inject(
                AppKitUnifiedBackdropView(),
            )
            shell.twoColHost.rootView = inject(
                AppKitTwoColPaneView(
                    state: state,
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                    onLogout: onLogout,
                ),
            )
            shell.threeColHost.rootView = inject(
                AppKitThreeColPaneView(
                    state: state,
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                ),
            )
            shell.libraryHost.rootView = inject(
                AppKitLibraryPaneView(state: state),
            )
            shell.sidebarHost.rootView = inject(
                AppKitSidebarPaneView(
                    state: state,
                    selection: navBinding,
                    store: parent.session.store,
                ),
            )
            shell.inspectorHost.rootView = inject(
                AppKitInspectorPaneView(state: state),
            )
            shell.nowPlayingBarHost.rootView = inject(
                NowPlayingBarView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom),
            )
            shell.searchHost.rootView = inject(
                AppKitFloatingSearchView(
                    state: state,
                    searchText: searchBinding,
                    onSubmit: onSubmit,
                ),
            )
            shell.compactNavHost.rootView = inject(
                AppKitFloatingCompactNavView(state: state),
            )
            shell.toggleButtonHost.rootView = inject(
                AppKitFloatingToggleButtonView(
                    state: state,
                    action: toggleAction,
                ),
            )
        }

        private func inject<V: View>(_ view: V) -> AnyView {
            AnyView(
                view
                    .environment(session: parent.session)
                    .environment(parent.navigationCoordinator)
                    .environment(parent.windowState)
                    .environment(parent.player)
                    .environment(parent.playbackViewModel),
            )
        }
    }
}

// MARK: - Persistent Hosted Pane Views

private struct AppKitSidebarPaneView: View {
    let state: AppKitPanelShellState
    @Binding var selection: NavigationItem?
    let store: AppStore

    var body: some View {
        let barH = DetailTopBar.height(scale: state.uiScale)
        SidebarView(selection: $selection, userProfile: store.userProfile)
            .padding(.top, barH)
            .layoutFirewall()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                AppKitSidebarVisualEffectBackground()
                    .ignoresSafeArea(.all)
            }
            .overlay(alignment: .topLeading) {
                WindowDragArea()
                    .frame(height: barH)
            }
    }
}

private struct AppKitLibraryPaneView: View {
    let state: AppKitPanelShellState

    var body: some View {
        let s = state.uiScale
        let dockClearance = NowPlayingBarView.barClearance(scale: s)
        let topDragH = state.isSidebarVisible ? 10 * s : DetailTopBar.height(scale: s)
        // Keep last library section solid during slide-out instead of fading to blank mid-slide.
        let activeSec = state.isThreeColumn ? state.activeNavigationItem : state.lastLibrarySection

        VStack(spacing: 0) {
            WindowDragArea()
                .frame(height: topDragH)

            AppKitLibraryColumnRouterView(
                activeSection: activeSec,
                mountedSections: state.mountedLibrarySections,
                animateTransitions: state.animateThreeColSwitch,
            )
            .layoutFirewall()
            .frame(maxHeight: .infinity)
            .clipped()
            .contentMargins(.bottom, dockClearance)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background, ignoresSafeAreaEdges: .all)
    }
}

private struct AppKitTwoColPaneView: View {
    let state: AppKitPanelShellState
    @Binding var searchText: String
    let onSubmitSearch: () -> Void
    let onLogout: () -> Void

    var body: some View {
        let s = state.uiScale
        let trafficClearance: CGFloat = !state.isSidebarVisible ? 80 : 0
        let dockClearance = NowPlayingBarView.barClearance(scale: s)
        let searchW = state.resolvedSearchWidth
        let reservedTrailing: CGFloat = state.isInspectorPresented ? 0 : searchW

        Group {
            if state.hasMountedTwoCol {
                LoggedInContentRouterView(
                    onLogout: onLogout,
                    favoritesFilter: state.favoritesFilter,
                    animateTransitions: state.animateTwoColSwitch,
                    rendersBackdrop: false,
                )
                    .layoutFirewall()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear
            }
        }
        .contentMargins(.bottom, dockClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaBar(edge: .top, spacing: 0) {
            DetailTopBar(
                searchText: $searchText,
                leadingTrafficLightOffset: trafficClearance,
                searchWidth: searchW,
                showSearchPill: false,
                showCompactSidebarNav: false,
                paneScope: .twoColumn,
                animateSectionChanges: state.animateTwoColSwitch,
                trailingSearchReservedWidth: reservedTrailing,
                onSubmitSearch: onSubmitSearch,
            )
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}

private struct AppKitThreeColPaneView: View {
    let state: AppKitPanelShellState
    @Binding var searchText: String
    let onSubmitSearch: () -> Void

    var body: some View {
        let s = state.uiScale
        let dockClearance = NowPlayingBarView.barClearance(scale: s)
        let searchW = state.resolvedSearchWidth
        let reservedTrailing: CGFloat = state.isInspectorPresented ? 0 : searchW

        Group {
            if state.hasMountedThreeCol {
                LoggedInDetailRouterView(animateTransitions: state.animateThreeColSwitch, rendersBackdrop: false)
                    .layoutFirewall()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear
            }
        }
        .contentMargins(.bottom, dockClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaBar(edge: .top, spacing: 0) {
            DetailTopBar(
                searchText: $searchText,
                leadingTrafficLightOffset: 0,
                searchWidth: searchW,
                showSearchPill: false,
                showCompactSidebarNav: false,
                paneScope: .threeColumn,
                animateSectionChanges: state.animateThreeColSwitch,
                trailingSearchReservedWidth: reservedTrailing,
                onSubmitSearch: onSubmitSearch,
            )
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// Single persistent ambient gradient host using the original single-layer DetailHeaderBackdrop
/// underneath both panes so 2-col <-> 3-col transitions morph colors continuously with zero blink.
private struct AppKitUnifiedBackdropView: View {
    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.displayScale) private var displayScale

    private let paletteMemory = DetailHeaderPaletteMemory.shared

    @State private var startpagePalette: [Color] = DetailHeaderPaletteMemory.activePalette
    @State private var loadedStartpageArtworkKey: String?

    private var resolvedStartpagePalette: [Color]? {
        guard let track = playbackViewModel.currentTrack else { return nil }
        if let visual = CurrentTrackVisualCache.cachedVisual(for: track.images, scale: displayScale) {
            return visual.palette
        }
        return loadedStartpageArtworkKey != nil ? startpagePalette : ArtworkColorExtractor.defaultPalette
    }

    private var activePalette: [Color]? {
        guard !store.searchIsLoading, navigationCoordinator.displayedSearchQuery == nil else {
            return nil
        }
        switch navigationCoordinator.selectedNavigationItem {
        case .favorites:
            return FavoritesListView.pinkBackdropPalette
        case .startpage:
            return resolvedStartpagePalette
        case .albums:
            guard let id = navigationCoordinator.selectedAlbumId else { return nil }
            return paletteMemory.cachedPalette(for: store.albums[id]?.images, scale: displayScale)
                ?? paletteMemory.sectionPalette(for: .albums)
                ?? ArtworkColorExtractor.defaultPalette
        case .artists:
            guard let id = navigationCoordinator.selectedArtistId else { return nil }
            return paletteMemory.cachedPalette(for: store.artists[id]?.images, scale: displayScale)
                ?? paletteMemory.sectionPalette(for: .artists)
                ?? ArtworkColorExtractor.defaultPalette
        case .playlists:
            guard let id = navigationCoordinator.selectedPlaylistId else { return nil }
            return paletteMemory.cachedPalette(for: store.playlists[id]?.images, scale: displayScale)
                ?? paletteMemory.sectionPalette(for: .playlists)
                ?? ArtworkColorExtractor.defaultPalette
        default:
            return nil
        }
    }

    var body: some View {
        let palette = activePalette
        DetailHeaderBackdrop(palette: palette ?? ArtworkColorExtractor.defaultPalette, animatePaletteChange: true)
            .opacity(palette == nil ? 0 : 1)
            .animation(.easeInOut(duration: 0.35), value: palette != nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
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
}

private struct AppKitInspectorPaneView: View {
    let state: AppKitPanelShellState

    var body: some View {
        let barH = DetailTopBar.height(scale: state.uiScale)
        HStack(spacing: 0) {
            Divider()
                .padding(.top, barH)

            VStack(spacing: 0) {
                WindowDragArea()
                    .frame(height: barH)
                NowPlayingInspector()
                    .layoutFirewall()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.windowBackgroundColor), ignoresSafeAreaEdges: .all)
    }
}

private struct AppKitFloatingSearchView: View {
    let state: AppKitPanelShellState
    @Binding var searchText: String
    let onSubmit: () -> Void

    var body: some View {
        let prompt = state.isFilteringFavorites
            ? String(localized: "favorites.filter_prompt")
            : String(localized: "search.prompt")
        TopBarSearchPill(
            text: $searchText,
            prompt: prompt,
            scale: state.uiScale,
            onSubmit: onSubmit,
        )
        .frame(width: state.resolvedSearchWidth)
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: state.resolvedSearchWidth)
        .padding(AppKitPanelMetrics.floatingBleed)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct AppKitFloatingCompactNavView: View {
    let state: AppKitPanelShellState

    var body: some View {
        CompactSidebarTopBarNav(scale: state.uiScale)
            .padding(AppKitPanelMetrics.floatingBleed)
    }
}

private struct AppKitFloatingToggleButtonView: View {
    let state: AppKitPanelShellState
    let action: () -> Void

    var body: some View {
        TopBarGlassCircleButton(
            title: "sidebar.toggle",
            systemImage: "sidebar.left",
            scale: state.uiScale,
            action: action,
        )
        .padding(AppKitPanelMetrics.floatingBleed)
    }
}

// MARK: - AppKit Panel Container View

final class AppKitPanelShellView: NSView {
    enum InspectorTier: Equatable {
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

        var baseWidth: CGFloat {
            switch self {
            case .regular: NowPlayingInspector.width
            case .large: 390
            case .ultraWide: 430
            }
        }
    }

    let backdropHost = NonHitTestingHostingView(rootView: AnyView(EmptyView()))
    let twoColHost = NSHostingView(rootView: AnyView(EmptyView()))
    // Plain group container so libraryHost + divider + threeColHost crossfade as ONE seamless surface
    // with zero vertical guillotine seam cutting across twoColHost.
    let threeColGroupView = FlippedPanelGroupView()
    let threeColHost = NSHostingView(rootView: AnyView(EmptyView()))
    let libraryHost = NSHostingView(rootView: AnyView(EmptyView()))
    let libraryDivider = AppKitResizeDividerView()
    let sidebarHost = NSHostingView(rootView: AnyView(EmptyView()))
    let sidebarDivider = AppKitResizeDividerView()
    let inspectorHost = NSHostingView(rootView: AnyView(EmptyView()))
    let nowPlayingBarHost = NSHostingView(rootView: AnyView(EmptyView()))
    let searchHost = TrailingPassThroughHostingView(rootView: AnyView(EmptyView()))
    let compactNavHost = NSHostingView(rootView: AnyView(EmptyView()))
    let toggleButtonHost = NSHostingView(rootView: AnyView(EmptyView()))

    var sidebarWidth: CGFloat
    var libraryWidth: CGFloat
    var isSidebarVisible: Bool
    var isThreeColumn: Bool
    var hasMountedTwoCol: Bool
    var hasMountedThreeCol: Bool
    var isInspectorPresented: Bool
    var uiScale: CGFloat
    var inspectorTier: InspectorTier = .regular

    var onCommitSidebarWidth: ((CGFloat) -> Void)?
    var onCommitLibraryWidth: ((CGFloat) -> Void)?
    var onTierChanged: ((InspectorTier) -> Void)?

    private var animationGeneration: UInt64 = 0
    private var lastReportedTier: InspectorTier = .regular
    private var lastLayoutThreeColumn: Bool
    private let cursorLockKey = NSObject()

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }

    init(
        sidebarWidth: CGFloat,
        libraryWidth: CGFloat,
        isSidebarVisible: Bool,
        isThreeColumn: Bool,
        isInspectorPresented: Bool,
        uiScale: CGFloat,
    ) {
        self.sidebarWidth = sidebarWidth
        self.libraryWidth = libraryWidth
        self.isSidebarVisible = isSidebarVisible
        self.isThreeColumn = isThreeColumn
        self.lastLayoutThreeColumn = isThreeColumn
        self.hasMountedTwoCol = !isThreeColumn
        self.hasMountedThreeCol = isThreeColumn
        self.isInspectorPresented = isInspectorPresented
        self.uiScale = uiScale
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.masksToBounds = true

        let hosts: [NSHostingView<AnyView>] = [
            backdropHost,
            twoColHost,
            threeColHost,
            libraryHost,
            sidebarHost,
            inspectorHost,
            nowPlayingBarHost,
            searchHost,
            compactNavHost,
            toggleButtonHost,
        ]
        for host in hosts {
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.sizingOptions = []
        }

        // Disable safe-area insets on edge/floating hosts so buttons align to exact window Y=5pt.
        // Keep default safeAreaRegions ONLY on twoColHost / threeColHost for Tahoe's native 44pt NSScrollPocket.
        backdropHost.safeAreaRegions = []
        sidebarHost.safeAreaRegions = []
        libraryHost.safeAreaRegions = []
        inspectorHost.safeAreaRegions = []
        nowPlayingBarHost.safeAreaRegions = []
        searchHost.safeAreaRegions = []
        compactNavHost.safeAreaRegions = []
        toggleButtonHost.safeAreaRegions = []

        threeColGroupView.wantsLayer = true
        threeColGroupView.layer?.backgroundColor = NSColor.clear.cgColor
        threeColGroupView.layer?.masksToBounds = true
        threeColGroupView.layer?.allowsGroupOpacity = true

        // Clip sliding panels; keep floating glass buttons/pills unclipped for hover/focus scale.
        backdropHost.layer?.masksToBounds = true
        twoColHost.layer?.masksToBounds = true
        threeColHost.layer?.masksToBounds = true
        libraryHost.layer?.masksToBounds = true
        sidebarHost.layer?.masksToBounds = true
        inspectorHost.layer?.masksToBounds = true
        nowPlayingBarHost.layer?.masksToBounds = false
        searchHost.layer?.masksToBounds = false
        compactNavHost.layer?.masksToBounds = false
        toggleButtonHost.layer?.masksToBounds = false

        // Composite libraryHost + libraryDivider + threeColHost inside threeColGroupView.
        threeColGroupView.addSubview(threeColHost)
        threeColGroupView.addSubview(libraryHost)
        threeColGroupView.addSubview(libraryDivider)

        // Z-order bottom -> top. backdropHost sits persistently underneath both panes so gradients
        // morph smoothly across Startpage / Favorites / Albums / Playlists / Artists with zero blink.
        addSubview(backdropHost)
        addSubview(twoColHost)
        addSubview(threeColGroupView)
        addSubview(compactNavHost)
        addSubview(sidebarHost)
        addSubview(sidebarDivider)
        addSubview(inspectorHost)
        addSubview(nowPlayingBarHost)
        addSubview(searchHost)
        addSubview(toggleButtonHost)

        wireDividers()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func wireDividers() {
        sidebarDivider.onDragDelta = { [weak self] startVal, delta in
            guard let self else { return }
            let s = max(0.5, self.uiScale)
            let raw = startVal + delta / s
            self.sidebarWidth = min(AppKitPanelMetrics.sidebarMaxWidth, max(AppKitPanelMetrics.sidebarMinWidth, raw))
            self.layoutPanels(animated: false)
        }
        sidebarDivider.currentValue = { [weak self] in self?.sidebarWidth ?? 232 }
        sidebarDivider.onDragEnded = { [weak self] in
            guard let self else { return }
            self.onCommitSidebarWidth?(self.sidebarWidth)
        }

        libraryDivider.onDragDelta = { [weak self] startVal, delta in
            guard let self else { return }
            let s = max(0.5, self.uiScale)
            let raw = startVal + delta / s
            self.libraryWidth = min(AppKitPanelMetrics.libraryMaxWidth, max(AppKitPanelMetrics.libraryMinWidth, raw))
            self.layoutPanels(animated: false)
        }
        libraryDivider.currentValue = { [weak self] in self?.libraryWidth ?? 260 }
        libraryDivider.onDragEnded = { [weak self] in
            guard let self else { return }
            self.onCommitLibraryWidth?(self.libraryWidth)
        }
    }

    func resolvedInspectorWidth() -> CGFloat {
        inspectorTier.baseWidth * uiScale
    }

    func resolvedSearchWidth() -> CGFloat {
        let s = uiScale
        if isInspectorPresented {
            return max(260 * s, resolvedInspectorWidth() - 24 * s)
        }
        return (inspectorTier == .regular ? 226 : 268) * s
    }

    private func scaledSidebarWidth() -> CGFloat {
        let s = uiScale
        return min(AppKitPanelMetrics.sidebarMaxWidth * s, max(AppKitPanelMetrics.sidebarMinWidth * s, sidebarWidth * s))
    }

    private func scaledLibraryWidth() -> CGFloat {
        let s = uiScale
        return min(AppKitPanelMetrics.libraryMaxWidth * s, max(AppKitPanelMetrics.libraryMinWidth * s, libraryWidth * s))
    }

    override func resizeSubviews(withOldSize _: NSSize) {
        layoutPanels(animated: false)
    }

    func layoutPanels(animated: Bool) {
        let W = bounds.width
        let H = bounds.height
        guard W > 20, H > 20 else { return }

        let s = uiScale
        let divW = AppKitPanelMetrics.dividerWidth
        let barH = DetailTopBar.height(scale: s)
        let bleed = AppKitPanelMetrics.floatingBleed

        let sidebarW = scaledSidebarWidth()
        let sidebarTotalW = sidebarW + divW
        let sidebarLeadX: CGFloat = isSidebarVisible ? 0 : -sidebarTotalW
        let sidebarEndX: CGFloat = isSidebarVisible ? sidebarTotalW : 0

        let contentRegionW = max(1, W - sidebarEndX)
        let newTier = InspectorTier(width: contentRegionW)
        if newTier != lastReportedTier {
            lastReportedTier = newTier
            inspectorTier = newTier
            if !animated {
                DispatchQueue.main.async { [weak self] in
                    self?.onTierChanged?(newTier)
                }
            }
        }

        let libraryW = scaledLibraryWidth()
        let libraryTotalW = libraryW + divW

        let inspW = resolvedInspectorWidth()
        let inspTotalW = inspW + 1
        let inspLeadX: CGFloat = isInspectorPresented ? (W - inspTotalW) : W
        let inspVisibleW: CGFloat = isInspectorPresented ? inspTotalW : 0

        let groupW = max(120, W - sidebarEndX - inspVisibleW)
        let backdropFrame = NSRect(x: sidebarEndX, y: 0, width: groupW, height: 315)
        let twoColFrame = NSRect(x: sidebarEndX, y: 0, width: groupW, height: H)
        let threeColGroupFrame = twoColFrame

        // Coordinates local to threeColGroupView.
        let libraryFrame = NSRect(x: 0, y: 0, width: libraryW, height: H)
        let libraryDivFrame = NSRect(x: libraryW, y: 0, width: divW, height: H)
        let threeColFrame = NSRect(x: libraryTotalW, y: 0, width: max(120, groupW - libraryTotalW), height: H)

        let sidebarFrame = NSRect(x: sidebarLeadX, y: 0, width: sidebarW, height: H)
        let sidebarDivFrame = NSRect(x: sidebarLeadX + sidebarW, y: 0, width: divW, height: H)

        let inspectorFrame = NSRect(x: inspLeadX, y: 0, width: inspTotalW, height: H)

        let barRegionW = max(240, W - sidebarEndX - inspVisibleW)
        let barPillMaxW = min(max(NowPlayingBarView.maxBarWidth * s, barRegionW * 0.66), 1180 * s)
        let barHostW = min(barRegionW, barPillMaxW + 40 * s)
        let barHostH = (72 * s).rounded() + 14 * s
        let barFrame = NSRect(
            x: sidebarEndX + (barRegionW - barHostW) * 0.5,
            y: H - barHostH,
            width: barHostW,
            height: barHostH,
        )

        let searchW = resolvedSearchWidth()
        let maxSearchW = max(430 * s, searchW)
        let searchH = 34 * s
        let searchY = max(5, (barH - searchH) * 0.5)
        let searchFrame = NSRect(
            x: W - 12 * s - maxSearchW - bleed,
            y: searchY - bleed,
            width: maxSearchW + bleed * 2,
            height: searchH + bleed * 2,
        )
        searchHost.activeTrailingWidth = searchW + bleed * 2

        let toggleX: CGFloat = if isSidebarVisible {
            max(84, sidebarW - 46 * s)
        } else if isThreeColumn {
            libraryW + divW + 14 * s
        } else {
            80 + 14 * s
        }
        let toggleSize = 34 * s
        let toggleY = max(5, (barH - toggleSize) * 0.5)
        let toggleFrame = NSRect(
            x: toggleX - bleed,
            y: toggleY - bleed,
            width: toggleSize + bleed * 2,
            height: toggleSize + bleed * 2,
        )

        let compactBaseX: CGFloat = (isThreeColumn ? libraryTotalW : 80) + (14 + 34 + 8) * s
        let compactX: CGFloat = isSidebarVisible ? (compactBaseX - 18 * s) : compactBaseX
        let compactW = CompactSidebarTopBarNav.width(scale: s)
        let compactFrame = NSRect(
            x: compactX - bleed,
            y: toggleY - bleed,
            width: compactW + bleed * 2,
            height: toggleSize + bleed * 2,
        )

        if !animated {
            animationGeneration &+= 1
            lastLayoutThreeColumn = isThreeColumn
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for v: NSView in [sidebarHost, sidebarDivider, threeColGroupView, libraryHost, libraryDivider, inspectorHost, twoColHost, nowPlayingBarHost, searchHost, compactNavHost, toggleButtonHost] {
                v.layer?.removeAnimation(forKey: "panelPos")
                v.layer?.removeAnimation(forKey: "panelAlpha")
                v.layer?.removeAnimation(forKey: "panelTransform")
            }
            sidebarHost.isHidden = !isSidebarVisible
            sidebarDivider.isHidden = !isSidebarVisible
            sidebarHost.alphaValue = isSidebarVisible ? 1 : 0
            sidebarDivider.alphaValue = isSidebarVisible ? 1 : 0
            sidebarHost.frame = sidebarFrame
            sidebarDivider.frame = sidebarDivFrame

            inspectorHost.isHidden = !isInspectorPresented
            inspectorHost.alphaValue = isInspectorPresented ? 1 : 0
            inspectorHost.frame = inspectorFrame

            // Keep both warm content hosts at their fixed column geometry so 2-col <-> 3-col never resizes either one.
            backdropHost.frame = backdropFrame
            twoColHost.frame = twoColFrame
            twoColHost.alphaValue = 1
            twoColHost.isHidden = isThreeColumn

            threeColGroupView.frame = threeColGroupFrame
            libraryHost.isHidden = false
            libraryDivider.isHidden = false
            threeColHost.isHidden = false
            libraryHost.alphaValue = 1
            libraryDivider.alphaValue = 1
            threeColHost.alphaValue = 1
            libraryHost.frame = libraryFrame
            libraryDivider.frame = libraryDivFrame
            libraryHost.layer?.transform = isThreeColumn ? CATransform3DIdentity : leadingScaleTransform(scale: 0.97, width: libraryW)
            threeColHost.frame = threeColFrame
            threeColGroupView.alphaValue = isThreeColumn ? 1 : 0
            threeColGroupView.isHidden = !isThreeColumn

            nowPlayingBarHost.frame = barFrame
            searchHost.frame = searchFrame
            compactNavHost.frame = compactFrame
            compactNavHost.alphaValue = isSidebarVisible ? 0 : 1
            compactNavHost.layer?.transform = isSidebarVisible ? leadingScaleTransform(scale: 0.86, width: compactW + bleed * 2) : CATransform3DIdentity
            compactNavHost.isHidden = isSidebarVisible
            toggleButtonHost.frame = toggleFrame
            CATransaction.commit()
            return
        }

        // Pure WindowServer GPU springs matching main (bc549ee) — ZERO per-frame SwiftUI width reflow.
        animationGeneration &+= 1
        let gen = animationGeneration
        let switchedPane = lastLayoutThreeColumn != isThreeColumn
        lastLayoutThreeColumn = isThreeColumn
        let fadeOutDuration = AppKitPanelMetrics.paneFadeOutDuration
        let fadeInDuration = AppKitPanelMetrics.paneFadeInDuration
        let fadeTiming = AppKitPanelMetrics.crossfadeCurve

        if isSidebarVisible {
            sidebarHost.isHidden = false
            sidebarDivider.isHidden = false
        }
        if isInspectorPresented {
            inspectorHost.isHidden = false
        }
        if !isSidebarVisible {
            compactNavHost.isHidden = false
        }

        let lockKey = ObjectIdentifier(cursorLockKey)
        ScrollCursorLock.shared.setScrolling(true, key: lockKey, window: window)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == gen else { return }
                self.sidebarHost.isHidden = !self.isSidebarVisible
                self.sidebarDivider.isHidden = !self.isSidebarVisible
                self.inspectorHost.isHidden = !self.isInspectorPresented
                self.compactNavHost.isHidden = self.isSidebarVisible
                if !switchedPane {
                    self.twoColHost.isHidden = self.isThreeColumn
                    self.threeColGroupView.isHidden = !self.isThreeColumn
                    ScrollCursorLock.shared.setScrolling(false, key: lockKey, window: self.window)
                }
            }
        }

        animateSpringPosition(sidebarHost, toFrame: sidebarFrame, spec: .sidebar)
        animateSpringPosition(sidebarDivider, toFrame: sidebarDivFrame, spec: .sidebar)
        animateSpringPosition(inspectorHost, toFrame: inspectorFrame, spec: .inspector)
        animateSpringPosition(toggleButtonHost, toFrame: toggleFrame, spec: .sidebar)
        animateSpringPosition(nowPlayingBarHost, toFrame: barFrame, spec: .inspector)
        if searchHost.frame != searchFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            searchHost.frame = searchFrame
            CATransaction.commit()
        }
        animateCompactNav(
            compactNavHost,
            toFrame: compactFrame,
            toAlpha: isSidebarVisible ? 0 : 1,
            toScale: isSidebarVisible ? 0.86 : 1.0,
            posSpec: .sidebar,
            fadeDuration: AppKitPanelMetrics.compactNavFadeDuration,
            fadeTiming: fadeTiming,
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        libraryHost.isHidden = false
        libraryDivider.isHidden = false
        threeColHost.isHidden = false
        libraryHost.layer?.removeAnimation(forKey: "panelTransform")
        libraryHost.layer?.transform = CATransform3DIdentity
        if libraryHost.frame != libraryFrame { libraryHost.frame = libraryFrame }
        if libraryDivider.frame != libraryDivFrame { libraryDivider.frame = libraryDivFrame }
        if threeColHost.frame != threeColFrame { threeColHost.frame = threeColFrame }
        if backdropHost.frame != backdropFrame { backdropHost.frame = backdropFrame }
        if twoColHost.frame != twoColFrame { twoColHost.frame = twoColFrame }
        if threeColGroupView.frame != threeColGroupFrame { threeColGroupView.frame = threeColGroupFrame }
        CATransaction.commit()

        if switchedPane {
            // Sequential fade over the continuous backdropHost (0.09s out -> 0.18s in):
            // outgoing content clears completely BEFORE incoming content appears (zero row bleed-through,
            // zero horizontal rail gap) while the single-layer gradient glows & morphs continuously behind.
            let outgoing: NSView = isThreeColumn ? twoColHost : threeColGroupView
            let incoming: NSView = isThreeColumn ? threeColGroupView : twoColHost
            let outStartAlpha = outgoing.layer?.presentation()?.opacity ?? outgoing.layer?.opacity ?? 1
            let now = CACurrentMediaTime()

            outgoing.layer?.removeAnimation(forKey: "panelAlpha")
            incoming.layer?.removeAnimation(forKey: "panelAlpha")
            libraryHost.layer?.removeAnimation(forKey: "panelTransform")
            libraryHost.layer?.removeAnimation(forKey: "panelAlpha")
            libraryDivider.layer?.removeAnimation(forKey: "panelAlpha")

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outgoing.isHidden = false
            incoming.isHidden = false
            outgoing.alphaValue = 0
            outgoing.layer?.opacity = 0
            incoming.alphaValue = 1
            incoming.layer?.opacity = 1
            libraryHost.layer?.transform = CATransform3DIdentity
            libraryHost.alphaValue = 1
            libraryHost.layer?.opacity = 1
            libraryDivider.alphaValue = 1
            libraryDivider.layer?.opacity = 1
            CATransaction.commit()

            let outAnim = CABasicAnimation(keyPath: "opacity")
            outAnim.fromValue = outStartAlpha
            outAnim.toValue = Float(0)
            outAnim.duration = fadeOutDuration
            outAnim.timingFunction = fadeTiming
            outgoing.layer?.add(outAnim, forKey: "panelAlpha")

            let inAnim = CABasicAnimation(keyPath: "opacity")
            inAnim.fromValue = Float(0)
            inAnim.toValue = Float(1)
            inAnim.beginTime = now + AppKitPanelMetrics.paneFadeInDelay
            inAnim.duration = fadeInDuration
            inAnim.timingFunction = AppKitPanelMetrics.fadeInCurve
            inAnim.fillMode = .backwards
            incoming.layer?.add(inAnim, forKey: "panelAlpha")

            let settleMs = Int((AppKitPanelMetrics.paneFadeInDelay + fadeInDuration + 0.05) * 1000)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(settleMs))
                guard let self, self.animationGeneration == gen else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                outgoing.isHidden = true
                outgoing.alphaValue = 1
                outgoing.layer?.opacity = 1
                CATransaction.commit()
                ScrollCursorLock.shared.setScrolling(false, key: lockKey, window: self.window)
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            twoColHost.layer?.removeAnimation(forKey: "panelAlpha")
            threeColGroupView.layer?.removeAnimation(forKey: "panelAlpha")
            libraryDivider.layer?.removeAnimation(forKey: "panelAlpha")
            libraryHost.layer?.removeAnimation(forKey: "panelTransform")
            libraryHost.layer?.transform = CATransform3DIdentity
            libraryDivider.alphaValue = 1
            libraryDivider.layer?.opacity = 1
            twoColHost.alphaValue = 1
            twoColHost.layer?.opacity = 1
            threeColGroupView.alphaValue = 1
            threeColGroupView.layer?.opacity = 1
            twoColHost.isHidden = isThreeColumn
            threeColGroupView.isHidden = !isThreeColumn
            CATransaction.commit()
        }

        CATransaction.commit()
    }

    private func leadingScaleTransform(scale: CGFloat, width: CGFloat) -> CATransform3D {
        let tx = -width * (1.0 - scale) * 0.5
        var t = CATransform3DMakeTranslation(tx, 0, 0)
        t = CATransform3DScale(t, scale, scale, 1.0)
        return t
    }

    private func makeSpring(keyPath: String, from: Any, to: Any, spec: AppKitPanelMetrics.SpringSpec) -> CASpringAnimation {
        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = 1.0
        anim.stiffness = spec.stiffness
        anim.damping = spec.damping
        anim.initialVelocity = 0
        anim.fromValue = from
        anim.toValue = to
        anim.duration = anim.settlingDuration
        return anim
    }

    private func animateCompactNav(
        _ view: NSView,
        toFrame targetFrame: NSRect,
        toAlpha targetAlpha: CGFloat,
        toScale: CGFloat,
        posSpec: AppKitPanelMetrics.SpringSpec,
        fadeDuration: CFTimeInterval,
        fadeTiming: CAMediaTimingFunction,
    ) {
        guard let layer = view.layer else {
            view.frame = targetFrame
            view.alphaValue = targetAlpha
            return
        }
        let startPos = layer.presentation()?.position ?? layer.position
        let startAlpha = layer.presentation()?.opacity ?? layer.opacity
        let startTransform = layer.presentation()?.transform ?? layer.transform
        layer.removeAnimation(forKey: "panelPos")
        layer.removeAnimation(forKey: "panelAlpha")
        layer.removeAnimation(forKey: "panelTransform")

        let endTransform = toScale == 1.0 ? CATransform3DIdentity : leadingScaleTransform(scale: toScale, width: targetFrame.width)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.frame = targetFrame
        view.alphaValue = targetAlpha
        let endPos = layer.position
        let endAlpha = Float(targetAlpha)
        layer.opacity = endAlpha
        layer.transform = endTransform
        CATransaction.commit()

        if abs(startPos.x - endPos.x) > 0.25 || abs(startPos.y - endPos.y) > 0.25 {
            let posAnim = makeSpring(keyPath: "position", from: NSValue(point: startPos), to: NSValue(point: endPos), spec: posSpec)
            layer.add(posAnim, forKey: "panelPos")
        }
        if abs(startAlpha - endAlpha) > 0.005 {
            let fadeAnim = CABasicAnimation(keyPath: "opacity")
            fadeAnim.fromValue = startAlpha
            fadeAnim.toValue = endAlpha
            fadeAnim.duration = fadeDuration
            fadeAnim.timingFunction = fadeTiming
            layer.add(fadeAnim, forKey: "panelAlpha")
        }
        let transformAnim = makeSpring(
            keyPath: "transform",
            from: NSValue(caTransform3D: startTransform),
            to: NSValue(caTransform3D: endTransform),
            spec: posSpec,
        )
        layer.add(transformAnim, forKey: "panelTransform")
    }

    private func animateSpringPosition(
        _ view: NSView,
        toFrame targetFrame: NSRect,
        spec: AppKitPanelMetrics.SpringSpec,
    ) {
        guard let layer = view.layer else {
            view.frame = targetFrame
            return
        }
        let startPos = layer.presentation()?.position ?? layer.position
        layer.removeAnimation(forKey: "panelPos")
        layer.removeAnimation(forKey: "panelAlpha")

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.alphaValue = 1
        view.frame = targetFrame
        let endPos = layer.position
        CATransaction.commit()

        if abs(startPos.x - endPos.x) > 0.25 || abs(startPos.y - endPos.y) > 0.25 {
            let anim = makeSpring(keyPath: "position", from: NSValue(point: startPos), to: NSValue(point: endPos), spec: spec)
            layer.add(anim, forKey: "panelPos")
        }
    }
}

// MARK: - Flipped Group Container

final class FlippedPanelGroupView: NSView {
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }
}

final class NonHitTestingHostingView: NSHostingView<AnyView> {
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

final class TrailingPassThroughHostingView: NSHostingView<AnyView> {
    var activeTrailingWidth: CGFloat = 240

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard local.x >= bounds.width - activeTrailingWidth else { return nil }
        return super.hitTest(point)
    }
}

// MARK: - Native Resize Divider

final class AppKitResizeDividerView: NSView {
    var currentValue: (() -> CGFloat)?
    var onDragDelta: ((_ startValue: CGFloat, _ deltaX: CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?

    private let lineLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var dragStartWindowX: CGFloat?
    private var dragStartValue: CGFloat = 0
    private var isHovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.masksToBounds = true
        layer?.addSublayer(lineLayer)
        updateLineColor()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.frame = CGRect(x: floor((bounds.width - 1) * 0.5), y: 0, width: 1, height: bounds.height)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLineColor()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovering = true
        updateLineColor()
    }

    override func mouseExited(with _: NSEvent) {
        isHovering = false
        updateLineColor()
    }

    override func mouseDown(with event: NSEvent) {
        dragStartWindowX = event.locationInWindow.x
        dragStartValue = currentValue?() ?? 232
        updateLineColor()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startX = dragStartWindowX else { return }
        onDragDelta?(dragStartValue, event.locationInWindow.x - startX)
    }

    override func mouseUp(with _: NSEvent) {
        dragStartWindowX = nil
        updateLineColor()
        onDragEnded?()
    }

    private func updateLineColor() {
        let active = isHovering || dragStartWindowX != nil
        let sep = NSColor.separatorColor.usingColorSpace(.sRGB) ?? NSColor.separatorColor
        let color = active
            ? NSColor.labelColor.withAlphaComponent(0.28)
            : sep.withAlphaComponent(sep.alphaComponent * 0.65)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.backgroundColor = color.cgColor
        CATransaction.commit()
    }
}

// MARK: - Hosted Subview Helpers

private struct AppKitLibraryColumnRouterView: View {
    let activeSection: NavigationItem?
    let mountedSections: Set<NavigationItem>
    var animateTransitions = true

    @State private var displayedSection: NavigationItem?
    @State private var outgoingSection: NavigationItem?
    @State private var incomingOpacity: Double = 1.0
    @State private var outgoingOpacity: Double = 0.0
    @State private var transitionToken: UInt64 = 0

    var body: some View {
        let shown = displayedSection ?? activeSection
        ZStack {
            if mountedSections.contains(.playlists) {
                let isActive = shown == .playlists
                let isOutgoing = !isActive && outgoingSection == .playlists
                PlaylistsListView(isActive: isActive)
                    .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                    .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
            if mountedSections.contains(.albums) {
                let isActive = shown == .albums
                let isOutgoing = !isActive && outgoingSection == .albums
                AlbumsListView(isActive: isActive)
                    .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                    .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
            if mountedSections.contains(.artists) {
                let isActive = shown == .artists
                let isOutgoing = !isActive && outgoingSection == .artists
                ArtistsListView(isActive: isActive)
                    .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                    .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
        }
        .onChange(of: activeSection, initial: true) { _, next in
            guard let next else { return }
            transitionToken &+= 1
            let token = transitionToken
            guard animateTransitions, let current = displayedSection, current != next else {
                var tx = Transaction()
                tx.animation = nil
                withTransaction(tx) {
                    outgoingSection = nil
                    displayedSection = next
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
                displayedSection = next
                incomingOpacity = 0.0
            }
            DispatchQueue.main.async {
                guard transitionToken == token else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    outgoingOpacity = 0.0
                }
                withAnimation(.easeInOut(duration: 0.22).delay(0.03)) {
                    incomingOpacity = 1.0
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(270))
                guard transitionToken == token else { return }
                var cleanup = Transaction()
                cleanup.animation = nil
                withTransaction(cleanup) {
                    outgoingSection = nil
                    outgoingOpacity = 0.0
                }
            }
        }
    }
}

private struct AppKitSidebarVisualEffectBackground: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_: NSVisualEffectView, context _: Context) {}
}
