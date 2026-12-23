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
    static let paneFadeOutDuration: CFTimeInterval = 0.26
    static let paneFadeInDuration: CFTimeInterval = 0.26
    static let paneFadeInDelay: CFTimeInterval = 0.0
    static let paneSwitchFadeDuration: CFTimeInterval = 0.30
    static let compactNavFadeDuration: CFTimeInterval = 0.20
    static let crossfadeCurve = CAMediaTimingFunction(name: .easeInEaseOut)
    static let fadeInCurve = CAMediaTimingFunction(name: .easeInEaseOut)
    static let floatingBleed: CGFloat = 4

    struct SpringSpec {
        let stiffness: CGFloat
        let damping: CGFloat

        // Exact equivalents of main (bc549ee) SwiftUI springs.
        static let sidebar = SpringSpec(stiffness: 304.62, damping: 30.02)   // .spring(response: 0.36, dampingFraction: 0.86)
        static let library = SpringSpec(stiffness: 385.53, damping: 34.56)   // .spring(response: 0.32, dampingFraction: 0.88)
        static let inspector = SpringSpec(stiffness: 341.51, damping: 32.52) // .spring(response: 0.34, dampingFraction: 0.88)

        /// Analytic damped harmonic oscillator matching CASpringAnimation (mass = 1).
        func sample(from start: CGFloat, to target: CGFloat, velocity v0: CGFloat, elapsed t: CFTimeInterval) -> (value: CGFloat, velocity: CGFloat, settled: Bool) {
            let x0 = start - target
            if abs(x0) < 0.25 && abs(v0) < 1.0 {
                return (target, 0, true)
            }
            let w0 = sqrt(stiffness)
            let zeta = damping / (2.0 * w0)
            let dt = CGFloat(max(0, t))
            let x: CGFloat
            let v: CGFloat
            if zeta < 0.9999 {
                let wd = w0 * sqrt(max(0.0001, 1.0 - zeta * zeta))
                let decay = exp(-zeta * w0 * dt)
                let a = x0
                let b = (v0 + zeta * w0 * x0) / wd
                let cosT = cos(wd * dt)
                let sinT = sin(wd * dt)
                x = decay * (a * cosT + b * sinT)
                v = decay * ((-zeta * w0 * a + wd * b) * cosT + (-zeta * w0 * b - wd * a) * sinT)
            } else {
                let decay = exp(-w0 * dt)
                let c1 = x0
                let c2 = v0 + w0 * x0
                x = (c1 + c2 * dt) * decay
                v = (c2 - w0 * (c1 + c2 * dt)) * decay
            }
            let settled = abs(x) < 0.25 && abs(v) < 1.5
            return settled ? (target, 0, true) : (target + x, v, false)
        }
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
    var pendingNewPlaylistTrackId: String?
    var trailingReservedWidthOverride: CGFloat?
    var searchWidthOverride: CGFloat?
    var isTopBarCompact = false
    var actionsPillWidth: CGFloat = 104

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
        if let searchWidthOverride { return searchWidthOverride }
        if isInspectorPresented {
            return max(260 * uiScale, resolvedInspectorWidth - 24 * uiScale)
        }
        return (inspectorTier == .regular ? 226 : 268) * uiScale
    }

    func resolvedTrailingSearchReservedWidth() -> CGFloat {
        if let trailingReservedWidthOverride { return trailingReservedWidthOverride }
        return isInspectorPresented ? 0 : resolvedSearchWidth
    }

    var maxSearchWidth: CGFloat {
        max(430 * uiScale, resolvedSearchWidth)
    }

    func sync(from source: AppKitPanelShellState) {
        if isSidebarVisible != source.isSidebarVisible { isSidebarVisible = source.isSidebarVisible }
        if isThreeColumn != source.isThreeColumn { isThreeColumn = source.isThreeColumn }
        if hasMountedTwoCol != source.hasMountedTwoCol { hasMountedTwoCol = source.hasMountedTwoCol }
        if hasMountedThreeCol != source.hasMountedThreeCol { hasMountedThreeCol = source.hasMountedThreeCol }
        if isInspectorPresented != source.isInspectorPresented { isInspectorPresented = source.isInspectorPresented }
        if mountedLibrarySections != source.mountedLibrarySections { mountedLibrarySections = source.mountedLibrarySections }
        if activeNavigationItem != source.activeNavigationItem { activeNavigationItem = source.activeNavigationItem }
        if lastLibrarySection != source.lastLibrarySection { lastLibrarySection = source.lastLibrarySection }
        if animateThreeColSwitch != source.animateThreeColSwitch { animateThreeColSwitch = source.animateThreeColSwitch }
        if animateTwoColSwitch != source.animateTwoColSwitch { animateTwoColSwitch = source.animateTwoColSwitch }
        if abs(uiScale - source.uiScale) > 0.001 { uiScale = source.uiScale }
        if inspectorTier != source.inspectorTier { inspectorTier = source.inspectorTier }
        if isFilteringFavorites != source.isFilteringFavorites { isFilteringFavorites = source.isFilteringFavorites }
        if favoritesFilter != source.favoritesFilter { favoritesFilter = source.favoritesFilter }
        if isTopBarCompact != source.isTopBarCompact { isTopBarCompact = source.isTopBarCompact }
        if abs(actionsPillWidth - source.actionsPillWidth) > 0.5 { actionsPillWidth = source.actionsPillWidth }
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
    let userWantsSidebar: Bool
    let userWantsInspector: Bool
    let isSidebarAutoCollapsed: Bool
    let isInspectorAutoCollapsed: Bool
    let suspendSidebarAuto: Bool
    let suspendInspectorAuto: Bool
    let manualSidebarOverrideWidth: CGFloat
    let manualInspectorOverrideWidth: CGFloat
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
        let initialNativeTwoCol: AppKitPanelShellView.NativeTwoColKind? = if !isThreeColumn, navigationCoordinator.displayedSearchQuery == nil {
            switch activeNavigationItem {
            case .startpage: .startpage
            case .favorites: .favorites
            case .queue: .queue
            default: nil
            }
        } else {
            nil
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
        shellState.hasMountedTwoCol = !isThreeColumn && initialNativeTwoCol == nil
        shellState.hasMountedThreeCol = false
        shellState.favoritesFilter = isFilteringFavorites ? searchText : ""

        let shell = AppKitPanelShellView(
            sidebarWidth: initialSidebarWidth,
            libraryWidth: initialLibraryWidth,
            isSidebarVisible: isSidebarVisible,
            isThreeColumn: isThreeColumn,
            isInspectorPresented: isInspectorPresented,
            uiScale: uiScale,
        )
        shell.userWantsSidebar = userWantsSidebar
        shell.userWantsInspector = userWantsInspector
        shell.isSidebarAutoCollapsed = isSidebarAutoCollapsed
        shell.isInspectorAutoCollapsed = isInspectorAutoCollapsed
        shell.suspendSidebarAuto = suspendSidebarAuto
        shell.suspendInspectorAuto = suspendInspectorAuto
        shell.manualSidebarOverrideWidth = manualSidebarOverrideWidth
        shell.manualInspectorOverrideWidth = manualInspectorOverrideWidth
        shell.onAutoCollapseChanged = { [weak ws = windowState] sideAuto, inspAuto, clearSideSuspend, clearInspSuspend, width in
            ws?.applyAutoCollapse(
                sidebarAutoCollapsed: sideAuto,
                inspectorAutoCollapsed: inspAuto,
                clearSidebarSuspend: clearSideSuspend,
                clearInspectorSuspend: clearInspSuspend,
                width: width,
            )
        }
        shell.onWindowWidthChanged = { [weak ws = windowState] width in
            guard let ws, abs(ws.lastLayoutWidth - width) > 0.5 else { return }
            ws.lastLayoutWidth = width
        }
        shell.onCommitSidebarWidth = { [weak coordinator = context.coordinator] w in
            coordinator?.parent.onCommitSidebarWidth(w)
        }
        shell.onCommitLibraryWidth = { [weak coordinator = context.coordinator] w in
            coordinator?.parent.onCommitLibraryWidth(w)
        }
        let initialPrompt = isFilteringFavorites
            ? String(localized: "favorites.filter_prompt")
            : String(localized: "search.prompt")
        shell.searchPillView.update(text: searchText, prompt: initialPrompt, scale: uiScale)
        shell.searchPillView.onTextChanged = { [weak coordinator = context.coordinator] newValue in
            guard let coordinator else { return }
            if coordinator.parent.searchText != newValue {
                coordinator.parent.searchText = newValue
            }
        }
        shell.searchPillView.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSubmitSearch()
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

        let visibilityChanged = shell.isSidebarVisible != isSidebarVisible
            || shell.isThreeColumn != isThreeColumn
            || shell.isInspectorPresented != isInspectorPresented
            || old.isSidebarVisible != isSidebarVisible
            || old.isThreeColumn != isThreeColumn
            || old.isInspectorPresented != isInspectorPresented
        let switchedPane = old.isThreeColumn != isThreeColumn
        let scaleChanged = abs(old.uiScale - uiScale) > 0.001

        let nextNativeTwoCol: AppKitPanelShellView.NativeTwoColKind? = if !isThreeColumn, navigationCoordinator.displayedSearchQuery == nil {
            switch activeNavigationItem {
            case .startpage: .startpage
            case .favorites: .favorites
            case .queue: .queue
            default: nil
            }
        } else {
            nil
        }
        let oldNativeTwoCol = shell.activeNativeTwoCol
        let nativeTwoColChanged = oldNativeTwoCol != nextNativeTwoCol
        let enteringTwoColFromNative = !switchedPane && oldNativeTwoCol != nil && nextNativeTwoCol == nil
        let leavingTwoColToNative = !switchedPane && oldNativeTwoCol == nil && nextNativeTwoCol != nil

        // Disable inner router crossfades when entering or leaving a native two-col page or
        // switching panes so SwiftUI never fights the shell's GPU crossfade.
        let nextAnimateThreeCol: Bool? = switchedPane ? false : (old.activeNavigationItem != activeNavigationItem ? isThreeColumn : nil)
        let nextAnimateTwoCol: Bool? = (switchedPane || enteringTwoColFromNative || leavingTwoColToNative) ? false : (old.activeNavigationItem != activeNavigationItem ? !isThreeColumn : nil)

        shell.activeNativeTwoCol = nextNativeTwoCol
        var effectiveMounted = mountedLibrarySections
        if isThreeColumn,
           let activeNavigationItem,
           activeNavigationItem == .albums || activeNavigationItem == .playlists || activeNavigationItem == .artists
        {
            // Insert synchronously so libraryHost never slides out blank on first visit to a section.
            effectiveMounted.insert(activeNavigationItem)
        }
        let nextFavFilter = isFilteringFavorites ? searchText : ""
        shell.nativeFavoritesPageView?.updateFilter(nextFavFilter)

        let selectedAlbumId = navigationCoordinator.selectedAlbumId
        let selectedPlaylistId = navigationCoordinator.selectedPlaylistId
        let selectedArtistId = navigationCoordinator.selectedArtistId

        let nextNativeDetail: AppKitPanelShellView.NativeDetailKind? = if isThreeColumn {
            switch activeNavigationItem {
            case .albums: selectedAlbumId != nil ? .album : nil
            case .playlists: selectedPlaylistId != nil ? .playlist : nil
            case .artists: selectedArtistId != nil ? .artist : nil
            default: nil
            }
        } else {
            nil
        }

        let oldNativeDetail = shell.activeNativeDetail
        let nativeDetailChanged = oldNativeDetail != nextNativeDetail
        shell.activeNativeDetail = nextNativeDetail
        if isThreeColumn {
            let canCrossfadeInPlace = !switchedPane && !nativeDetailChanged
            if activeNavigationItem == .albums {
                if canCrossfadeInPlace,
                   let oldId = shell.nativeAlbumPageView?.currentAlbumId,
                   selectedAlbumId != nil,
                   oldId != selectedAlbumId
                {
                    shell.crossfadeActiveDetailIfNeeded(kind: .album)
                }
                shell.nativeAlbumPageView?.updateAlbum(id: selectedAlbumId)
            } else if activeNavigationItem == .playlists {
                if canCrossfadeInPlace,
                   let oldId = shell.nativePlaylistPageView?.currentPlaylistId,
                   selectedPlaylistId != nil,
                   oldId != selectedPlaylistId
                {
                    shell.crossfadeActiveDetailIfNeeded(kind: .playlist)
                }
                shell.nativePlaylistPageView?.updatePlaylist(id: selectedPlaylistId)
            } else if activeNavigationItem == .artists {
                if canCrossfadeInPlace,
                   let oldId = shell.nativeArtistPageView?.currentArtistId,
                   selectedArtistId != nil,
                   oldId != selectedArtistId
                {
                    shell.crossfadeActiveDetailIfNeeded(kind: .artist)
                }
                shell.nativeArtistPageView?.updateArtist(id: selectedArtistId)
            }
        }

        // Defer all @Observable state writes out of updateNSView / NSDisplayCycle to avoid
        // AppKit's `_postWindowNeedsUpdateConstraints` SIGTRAP when NSHostingView.layout() runs.
        // Preserve pending animate flags across coalesced updateNSView calls in the same tick;
        // otherwise a second update with old == new cancels the first block and leaves animate* = false.
        if let nextAnimateThreeCol { coordinator.pendingAnimateThreeCol = nextAnimateThreeCol }
        if let nextAnimateTwoCol { coordinator.pendingAnimateTwoCol = nextAnimateTwoCol }
        coordinator.syncGeneration &+= 1
        let syncGen = coordinator.syncGeneration
        let targetSidebarVisible = isSidebarVisible
        let targetThreeColumn = isThreeColumn
        let targetInspectorPresented = isInspectorPresented
        let targetActiveNav = activeNavigationItem
        let targetUiScale = uiScale
        let targetIsFilteringFav = isFilteringFavorites
        let targetMounted = effectiveMounted
        let targetNeedsTwoColMount = !isThreeColumn && nextNativeTwoCol == nil
        let targetNeedsThreeColMount = isThreeColumn && nextNativeDetail == nil
        DispatchQueue.main.async { [weak coordinator, weak state] in
            guard let coordinator, let state, coordinator.syncGeneration == syncGen else { return }
            if let anim3 = coordinator.pendingAnimateThreeCol {
                state.animateThreeColSwitch = anim3
                coordinator.pendingAnimateThreeCol = nil
            }
            if let anim2 = coordinator.pendingAnimateTwoCol {
                state.animateTwoColSwitch = anim2
                coordinator.pendingAnimateTwoCol = nil
            }
            if state.isSidebarVisible != targetSidebarVisible { state.isSidebarVisible = targetSidebarVisible }
            if state.isThreeColumn != targetThreeColumn { state.isThreeColumn = targetThreeColumn }
            if targetNeedsTwoColMount && !state.hasMountedTwoCol { state.hasMountedTwoCol = true }
            if targetThreeColumn && !state.hasMountedThreeCol { state.hasMountedThreeCol = true }
            if state.isInspectorPresented != targetInspectorPresented { state.isInspectorPresented = targetInspectorPresented }
            if state.mountedLibrarySections != targetMounted { state.mountedLibrarySections = targetMounted }
            if state.activeNavigationItem != targetActiveNav { state.activeNavigationItem = targetActiveNav }
            if targetThreeColumn, let targetActiveNav, state.lastLibrarySection != targetActiveNav {
                state.lastLibrarySection = targetActiveNav
            }
            if abs(state.uiScale - targetUiScale) > 0.001 { state.uiScale = targetUiScale }
            if state.isFilteringFavorites != targetIsFilteringFav { state.isFilteringFavorites = targetIsFilteringFav }
            if state.favoritesFilter != nextFavFilter { state.favoritesFilter = nextFavFilter }

            for paneState in [coordinator.nativeStartpageState, coordinator.twoColState, coordinator.threeColState, coordinator.nativeDetailState].compactMap({ $0 }) {
                if paneState.isSidebarVisible != targetSidebarVisible { paneState.isSidebarVisible = targetSidebarVisible }
                if paneState.isInspectorPresented != targetInspectorPresented { paneState.isInspectorPresented = targetInspectorPresented }
                if abs(paneState.uiScale - targetUiScale) > 0.001 { paneState.uiScale = targetUiScale }
            }
            if !targetThreeColumn {
                if nextNativeTwoCol != nil {
                    coordinator.nativeStartpageState?.sync(from: state)
                } else {
                    coordinator.twoColState?.sync(from: state)
                }
            } else if targetNeedsThreeColMount {
                if !state.hasMountedThreeCol { state.hasMountedThreeCol = true }
                coordinator.threeColState?.sync(from: state)
            } else {
                coordinator.nativeDetailState?.sync(from: state)
            }
        }

        let nextPrompt = isFilteringFavorites
            ? String(localized: "favorites.filter_prompt")
            : String(localized: "search.prompt")
        shell.searchPillView.update(text: searchText, prompt: nextPrompt, scale: uiScale)
        shell.uiScale = uiScale
        shell.userWantsSidebar = userWantsSidebar
        shell.userWantsInspector = userWantsInspector
        shell.isSidebarAutoCollapsed = isSidebarAutoCollapsed
        shell.isInspectorAutoCollapsed = isInspectorAutoCollapsed
        shell.suspendSidebarAuto = suspendSidebarAuto
        shell.suspendInspectorAuto = suspendInspectorAuto
        shell.manualSidebarOverrideWidth = manualSidebarOverrideWidth
        shell.manualInspectorOverrideWidth = manualInspectorOverrideWidth
        shell.isSidebarVisible = isSidebarVisible
        shell.isThreeColumn = isThreeColumn
        shell.isInspectorPresented = isInspectorPresented

        if visibilityChanged {
            shell.layoutPanels(animated: true)
        } else if scaleChanged {
            shell.layoutPanels(animated: false)
        } else if nativeDetailChanged {
            if isThreeColumn {
                shell.transitionNativeDetail(from: oldNativeDetail, to: nextNativeDetail)
            } else {
                shell.layoutPanels(animated: false)
            }
        } else if nativeTwoColChanged && !isThreeColumn {
            shell.transitionTwoColMode(from: oldNativeTwoCol, to: nextNativeTwoCol)
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator {
        var parent: AppKitPanelShellRepresentable
        weak var shell: AppKitPanelShellView?
        var shellState: AppKitPanelShellState?
        var twoColState: AppKitPanelShellState?
        var threeColState: AppKitPanelShellState?
        var nativeStartpageState: AppKitPanelShellState?
        var nativeDetailState: AppKitPanelShellState?
        var syncGeneration: UInt64 = 0
        var pendingAnimateThreeCol: Bool?
        var pendingAnimateTwoCol: Bool?

        init(parent: AppKitPanelShellRepresentable) {
            self.parent = parent
        }

        func installPersistentHosts(in shell: AppKitPanelShellView, state: AppKitPanelShellState) {
            let twoState = AppKitPanelShellState(
                isSidebarVisible: state.isSidebarVisible,
                isThreeColumn: state.isThreeColumn,
                isInspectorPresented: state.isInspectorPresented,
                mountedLibrarySections: state.mountedLibrarySections,
                activeNavigationItem: state.activeNavigationItem,
                uiScale: state.uiScale,
                isFilteringFavorites: state.isFilteringFavorites,
            )
            twoState.sync(from: state)
            let threeState = AppKitPanelShellState(
                isSidebarVisible: state.isSidebarVisible,
                isThreeColumn: state.isThreeColumn,
                isInspectorPresented: state.isInspectorPresented,
                mountedLibrarySections: state.mountedLibrarySections,
                activeNavigationItem: state.activeNavigationItem,
                uiScale: state.uiScale,
                isFilteringFavorites: state.isFilteringFavorites,
            )
            threeState.sync(from: state)
            let startState = AppKitPanelShellState(
                isSidebarVisible: state.isSidebarVisible,
                isThreeColumn: state.isThreeColumn,
                isInspectorPresented: state.isInspectorPresented,
                mountedLibrarySections: state.mountedLibrarySections,
                activeNavigationItem: state.activeNavigationItem,
                uiScale: state.uiScale,
                isFilteringFavorites: state.isFilteringFavorites,
            )
            startState.sync(from: state)
            let detailState = AppKitPanelShellState(
                isSidebarVisible: state.isSidebarVisible,
                isThreeColumn: state.isThreeColumn,
                isInspectorPresented: state.isInspectorPresented,
                mountedLibrarySections: state.mountedLibrarySections,
                activeNavigationItem: state.activeNavigationItem,
                uiScale: state.uiScale,
                isFilteringFavorites: state.isFilteringFavorites,
            )
            detailState.sync(from: state)
            twoColState = twoState
            threeColState = threeState
            nativeStartpageState = startState
            nativeDetailState = detailState

            shell.onTierChanged = { [weak state, weak twoState, weak threeState, weak startState, weak detailState, weak shell] newTier in
                guard let state, let shell, state.inspectorTier != newTier else { return }
                state.inspectorTier = newTier
                if !shell.isThreeColumn {
                    if shell.activeNativeTwoCol != nil {
                        startState?.inspectorTier = newTier
                    } else {
                        twoState?.inspectorTier = newTier
                    }
                } else if shell.activeNativeDetail != nil {
                    detailState?.inspectorTier = newTier
                } else {
                    threeState?.inspectorTier = newTier
                }
                shell.layoutPanels(animated: false)
            }
            shell.onUpdateReflowTopBar = { [weak state, weak twoState, weak threeState, weak startState, weak detailState, weak shell] reserved, searchW, compactTop in
                if let state {
                    if state.searchWidthOverride != searchW {
                        state.searchWidthOverride = searchW
                    }
                    if state.isTopBarCompact != compactTop {
                        state.isTopBarCompact = compactTop
                    }
                }
                guard let shell else { return }
                let activePaneState: AppKitPanelShellState? = if !shell.isThreeColumn {
                    shell.activeNativeTwoCol != nil ? startState : twoState
                } else if shell.activeNativeDetail != nil {
                    detailState
                } else {
                    threeState
                }
                if let activePaneState {
                    if activePaneState.trailingReservedWidthOverride != reserved {
                        activePaneState.trailingReservedWidthOverride = reserved
                    }
                    if activePaneState.isTopBarCompact != compactTop {
                        activePaneState.isTopBarCompact = compactTop
                    }
                }
                if reserved == nil {
                    for s in [twoState, threeState, startState, detailState] {
                        if let s, s.trailingReservedWidthOverride != nil {
                            s.trailingReservedWidthOverride = nil
                        }
                    }
                }
                for s in [twoState, threeState, startState, detailState] {
                    if let s, s.isTopBarCompact != compactTop {
                        s.isTopBarCompact = compactTop
                    }
                }
            }
            state.inspectorTier = shell.inspectorTier
            twoState.inspectorTier = shell.inspectorTier
            threeState.inspectorTier = shell.inspectorTier
            startState.inspectorTier = shell.inspectorTier
            detailState.inspectorTier = shell.inspectorTier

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
                    state: twoState,
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                    onLogout: onLogout,
                ),
            )
            shell.threeColHost.rootView = inject(
                AppKitThreeColPaneView(
                    state: threeState,
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                ),
            )
            let albumPrompt = AppKitPagePromptState()
            let albumHeight = AppKitPageHeightState()
            let nativeAlbum = AppKitAlbumPageView(
                session: parent.session,
                playbackViewModel: parent.playbackViewModel,
                navigationCoordinator: parent.navigationCoordinator,
            )
            nativeAlbum.onHeightInvalidated = { [weak albumHeight] in
                Task { @MainActor in albumHeight?.version &+= 1 }
            }
            nativeAlbum.onNewPlaylist = { [weak albumPrompt] trackId in
                albumPrompt?.trackId = trackId
            }
            nativeAlbum.onAlbumSelectionChanged = { [weak shell, weak state, weak threeState, weak nav = parent.navigationCoordinator] albumId in
                guard let shell, let nav, shell.isThreeColumn, nav.selectedNavigationItem == .albums else { return }
                let nextKind: AppKitPanelShellView.NativeDetailKind? = albumId != nil ? .album : nil
                let oldKind = shell.activeNativeDetail
                if oldKind != nextKind {
                    shell.activeNativeDetail = nextKind
                    if nextKind == nil, let state {
                        if !state.hasMountedThreeCol { state.hasMountedThreeCol = true }
                        threeState?.sync(from: state)
                    }
                    shell.transitionNativeDetail(from: oldKind, to: nextKind)
                }
            }
            nativeAlbum.updateAlbum(id: parent.navigationCoordinator.selectedAlbumId)

            let playlistPrompt = AppKitPagePromptState()
            let playlistHeight = AppKitPageHeightState()
            let nativePlaylist = AppKitPlaylistPageView(
                session: parent.session,
                playbackViewModel: parent.playbackViewModel,
                navigationCoordinator: parent.navigationCoordinator,
            )
            nativePlaylist.onHeightInvalidated = { [weak playlistHeight] in
                Task { @MainActor in playlistHeight?.version &+= 1 }
            }
            nativePlaylist.onNewPlaylist = { [weak playlistPrompt] trackId in
                playlistPrompt?.trackId = trackId
            }
            nativePlaylist.onPlaylistSelectionChanged = { [weak shell, weak state, weak threeState, weak nav = parent.navigationCoordinator] playlistId in
                guard let shell, let nav, shell.isThreeColumn, nav.selectedNavigationItem == .playlists else { return }
                let nextKind: AppKitPanelShellView.NativeDetailKind? = playlistId != nil ? .playlist : nil
                let oldKind = shell.activeNativeDetail
                if oldKind != nextKind {
                    shell.activeNativeDetail = nextKind
                    if nextKind == nil, let state {
                        if !state.hasMountedThreeCol { state.hasMountedThreeCol = true }
                        threeState?.sync(from: state)
                    }
                    shell.transitionNativeDetail(from: oldKind, to: nextKind)
                }
            }
            nativePlaylist.updatePlaylist(id: parent.navigationCoordinator.selectedPlaylistId)

            let artistPrompt = AppKitPagePromptState()
            let artistHeight = AppKitPageHeightState()
            let nativeArtist = AppKitArtistPageView(
                session: parent.session,
                playbackViewModel: parent.playbackViewModel,
                navigationCoordinator: parent.navigationCoordinator,
            )
            nativeArtist.onHeightInvalidated = { [weak artistHeight] in
                Task { @MainActor in artistHeight?.version &+= 1 }
            }
            nativeArtist.onNewPlaylist = { [weak artistPrompt] trackId in
                artistPrompt?.trackId = trackId
            }
            nativeArtist.onArtistSelectionChanged = { [weak shell, weak state, weak threeState, weak nav = parent.navigationCoordinator] artistId in
                guard let shell, let nav, shell.isThreeColumn, nav.selectedNavigationItem == .artists else { return }
                let nextKind: AppKitPanelShellView.NativeDetailKind? = artistId != nil ? .artist : nil
                let oldKind = shell.activeNativeDetail
                if oldKind != nextKind {
                    shell.activeNativeDetail = nextKind
                    if nextKind == nil, let state {
                        if !state.hasMountedThreeCol { state.hasMountedThreeCol = true }
                        threeState?.sync(from: state)
                    }
                    shell.transitionNativeDetail(from: oldKind, to: nextKind)
                }
            }
            nativeArtist.updateArtist(id: parent.navigationCoordinator.selectedArtistId)

            shell.nativeAlbumPageView = nativeAlbum
            shell.nativePlaylistPageView = nativePlaylist
            shell.nativeArtistPageView = nativeArtist
            shell.nativeAlbumHost.rootView = inject(
                AppKitFavoritesMatchedScrollHost(
                    page: nativeAlbum,
                    heightState: albumHeight,
                    state: detailState,
                    paneScope: .threeColumn,
                    accessibilityId: "scroll.trackTable.albums",
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                    newPlaylistTrackId: Binding(get: { albumPrompt.trackId }, set: { albumPrompt.trackId = $0 }),
                ),
            )
            shell.nativePlaylistHost.rootView = inject(
                AppKitFavoritesMatchedScrollHost(
                    page: nativePlaylist,
                    heightState: playlistHeight,
                    state: detailState,
                    paneScope: .threeColumn,
                    accessibilityId: "scroll.trackTable.playlists",
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                    newPlaylistTrackId: Binding(get: { playlistPrompt.trackId }, set: { playlistPrompt.trackId = $0 }),
                ),
            )
            shell.nativeArtistHost.rootView = inject(
                AppKitFavoritesMatchedScrollHost(
                    page: nativeArtist,
                    heightState: artistHeight,
                    state: detailState,
                    paneScope: .threeColumn,
                    accessibilityId: "scroll.artistDetail",
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                    newPlaylistTrackId: Binding(get: { artistPrompt.trackId }, set: { artistPrompt.trackId = $0 }),
                ),
            )

            shell.activeNativeDetail = if parent.isThreeColumn {
                switch parent.activeNavigationItem {
                case .albums: parent.navigationCoordinator.selectedAlbumId != nil ? .album : nil
                case .playlists: parent.navigationCoordinator.selectedPlaylistId != nil ? .playlist : nil
                case .artists: parent.navigationCoordinator.selectedArtistId != nil ? .artist : nil
                default: nil
                }
            } else {
                nil
            }

            let startPrompt = AppKitPagePromptState()
            let startHeight = AppKitPageHeightState()
            let nativeStartpage = AppKitStartpageView(
                session: parent.session,
                playbackViewModel: parent.playbackViewModel,
                navigationCoordinator: parent.navigationCoordinator,
            )
            nativeStartpage.onHeightInvalidated = { [weak startHeight] in
                Task { @MainActor in startHeight?.version &+= 1 }
            }
            let favoritesPrompt = AppKitPagePromptState()
            let favoritesHeight = AppKitPageHeightState()
            let nativeFavorites = AppKitFavoritesPageView(
                session: parent.session,
                playbackViewModel: parent.playbackViewModel,
                navigationCoordinator: parent.navigationCoordinator,
            )
            nativeFavorites.onHeightInvalidated = { [weak favoritesHeight] in
                Task { @MainActor in favoritesHeight?.version &+= 1 }
            }
            nativeFavorites.onNewPlaylist = { [weak favoritesPrompt] trackId in
                favoritesPrompt?.trackId = trackId
            }
            nativeFavorites.updateFilter(state.favoritesFilter)

            let queuePrompt = AppKitPagePromptState()
            let queueHeight = AppKitPageHeightState()
            let nativeQueue = AppKitQueuePageView(
                session: parent.session,
                player: parent.player,
                playbackViewModel: parent.playbackViewModel,
                navigationCoordinator: parent.navigationCoordinator,
            )
            nativeQueue.onHeightInvalidated = { [weak queueHeight] in
                Task { @MainActor in queueHeight?.version &+= 1 }
            }
            nativeQueue.onNewPlaylist = { [weak queuePrompt] trackId in
                queuePrompt?.trackId = trackId
            }

            shell.nativeStartpageView = nativeStartpage
            shell.nativeFavoritesPageView = nativeFavorites
            shell.nativeQueuePageView = nativeQueue
            shell.activeNativeTwoCol = if !parent.isThreeColumn, parent.navigationCoordinator.displayedSearchQuery == nil {
                switch parent.activeNavigationItem {
                case .startpage: .startpage
                case .favorites: .favorites
                case .queue: .queue
                default: nil
                }
            } else {
                nil
            }
            shell.nativeStartpageHost.rootView = inject(
                AppKitFavoritesMatchedScrollHost(
                    page: nativeStartpage,
                    heightState: startHeight,
                    state: startState,
                    paneScope: .twoColumn,
                    accessibilityId: "scroll.startpage",
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                    newPlaylistTrackId: Binding(get: { startPrompt.trackId }, set: { startPrompt.trackId = $0 }),
                ),
            )
            shell.nativeFavoritesHost.rootView = inject(
                AppKitFavoritesMatchedScrollHost(
                    page: nativeFavorites,
                    heightState: favoritesHeight,
                    state: startState,
                    paneScope: .twoColumn,
                    accessibilityId: "scroll.trackTable.favorites",
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                    newPlaylistTrackId: Binding(get: { favoritesPrompt.trackId }, set: { favoritesPrompt.trackId = $0 }),
                ),
            )
            shell.nativeQueueHost.rootView = inject(
                AppKitFavoritesMatchedScrollHost(
                    page: nativeQueue,
                    heightState: queueHeight,
                    state: startState,
                    paneScope: .twoColumn,
                    accessibilityId: "scroll.trackTable.queue",
                    searchText: searchBinding,
                    onSubmitSearch: onSubmit,
                    newPlaylistTrackId: Binding(get: { queuePrompt.trackId }, set: { queuePrompt.trackId = $0 }),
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
            let nativeBar = AppKitNowPlayingBarView(
                session: parent.session,
                player: parent.player,
                playbackViewModel: parent.playbackViewModel,
                navigationCoordinator: parent.navigationCoordinator,
                windowState: parent.windowState,
            )
            shell.installNowPlayingBar(nativeBar)
            // Warm the shared TrackTableRowCellView pool smoothly after startup so first visit
            // to Albums/Playlists/Artists/Favorites/Queue avoids ~16ms synchronous cell creation.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                TrackTableRowCellPool.schedulePrewarm(targetCount: 48)
            }
            shell.actionsHost.rootView = inject(
                AppKitFloatingActionsView(
                    state: state,
                    onWidthChanged: { [weak shell, weak state] measured in
                        let bleed = AppKitPanelMetrics.floatingBleed
                        shell?.actionsHost.activeTrailingWidth = max(60, measured) + bleed * 2
                        DispatchQueue.main.async { [weak state] in
                            guard let state, abs(state.actionsPillWidth - measured) > 1.0 else { return }
                            state.actionsPillWidth = measured
                        }
                    },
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
        let baseTopH: CGFloat = 10 * s
        let extraTopH: CGFloat = max(0, DetailTopBar.height(scale: s) - baseTopH)
        let shiftY: CGFloat = state.isSidebarVisible ? 0 : extraTopH
        // Keep last library section solid during slide-out instead of fading to blank mid-slide.
        let activeSec = state.isThreeColumn ? state.activeNavigationItem : state.lastLibrarySection

        // Pure GPU offset avoids resizing AppKitLibraryList's NSScrollView height every frame
        // when toggling the left sidebar. Static extra bottom clearance keeps last item scrollable.
        ZStack(alignment: .top) {
            AppKitLibraryColumnRouterView(
                activeSection: activeSec,
                mountedSections: state.mountedLibrarySections,
                animateTransitions: state.animateThreeColSwitch,
            )
            .layoutFirewall()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentMargins(.bottom, dockClearance + extraTopH)
            .offset(y: baseTopH + shiftY)
            .animation(.spring(response: 0.36, dampingFraction: 0.86), value: state.isSidebarVisible)

            WindowDragArea()
                .frame(height: baseTopH + shiftY)
                .background(.background)
                .allowsHitTesting(true)
                .animation(.spring(response: 0.36, dampingFraction: 0.86), value: state.isSidebarVisible)
        }
        .clipped()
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
        let reservedTrailing: CGFloat = state.resolvedTrailingSearchReservedWidth()

        Group {
            if state.hasMountedTwoCol {
                LoggedInContentRouterView(
                    onLogout: onLogout,
                    favoritesFilter: state.favoritesFilter,
                    animateTransitions: state.animateTwoColSwitch,
                    rendersBackdrop: false,
                    usesNativeTwoColHosts: true,
                )
                    .layoutFirewall()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear
            }
        }
        .contentMargins(.bottom, dockClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glidifySafeAreaBarTop {
            DetailTopBar(
                searchText: $searchText,
                leadingTrafficLightOffset: trafficClearance,
                searchWidth: searchW,
                showSearchPill: false,
                showActionsPill: false,
                showCompactSidebarNav: false,
                paneScope: .twoColumn,
                animateSectionChanges: state.animateTwoColSwitch,
                trailingSearchReservedWidth: reservedTrailing,
                trailingActionsReservedWidth: state.actionsPillWidth,
                sidebarVisibleOverride: state.isSidebarVisible,
                inspectorPresentedOverride: state.isInspectorPresented,
                compactAlbumSort: state.isTopBarCompact,
                onSubmitSearch: onSubmitSearch,
            )
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}

private struct AppKitTwoColTopBarOnlyView: View {
    let state: AppKitPanelShellState
    @Binding var searchText: String
    let onSubmitSearch: () -> Void

    var body: some View {
        let trafficClearance: CGFloat = !state.isSidebarVisible ? 80 : 0
        let searchW = state.resolvedSearchWidth
        let reservedTrailing: CGFloat = state.resolvedTrailingSearchReservedWidth()
        DetailTopBar(
            searchText: $searchText,
            leadingTrafficLightOffset: trafficClearance,
            searchWidth: searchW,
            showSearchPill: false,
            showActionsPill: false,
            showCompactSidebarNav: false,
            paneScope: .twoColumn,
            animateSectionChanges: state.animateTwoColSwitch,
            trailingSearchReservedWidth: reservedTrailing,
            trailingActionsReservedWidth: state.actionsPillWidth,
            sidebarVisibleOverride: state.isSidebarVisible,
            inspectorPresentedOverride: state.isInspectorPresented,
            onSubmitSearch: onSubmitSearch,
        )
    }
}

private struct AppKitThreeColTopBarOnlyView: View {
    let state: AppKitPanelShellState
    @Binding var searchText: String
    let onSubmitSearch: () -> Void

    var body: some View {
        let searchW = state.resolvedSearchWidth
        let reservedTrailing: CGFloat = state.resolvedTrailingSearchReservedWidth()
        DetailTopBar(
            searchText: $searchText,
            leadingTrafficLightOffset: 0,
            searchWidth: searchW,
            showSearchPill: false,
            showActionsPill: false,
            showCompactSidebarNav: false,
            paneScope: .threeColumn,
            animateSectionChanges: state.animateThreeColSwitch,
            trailingSearchReservedWidth: reservedTrailing,
            trailingActionsReservedWidth: state.actionsPillWidth,
            sidebarVisibleOverride: state.isSidebarVisible,
            inspectorPresentedOverride: state.isInspectorPresented,
            onSubmitSearch: onSubmitSearch,
        )
        .newPlaylistPrompt(
            isPresented: Binding(
                get: { state.pendingNewPlaylistTrackId != nil },
                set: { if !$0 { state.pendingNewPlaylistTrackId = nil } },
            ),
            trackId: state.pendingNewPlaylistTrackId,
            onAdded: {},
        )
    }
}

private struct AppKitThreeColPaneView: View {
    @Environment(AppStore.self) private var store
    let state: AppKitPanelShellState
    @Binding var searchText: String
    let onSubmitSearch: () -> Void

    var body: some View {
        let s = state.uiScale
        let dockClearance = NowPlayingBarView.barClearance(scale: s)
        let searchW = state.resolvedSearchWidth
        let reservedTrailing: CGFloat = state.resolvedTrailingSearchReservedWidth()

        Group {
            if state.hasMountedThreeCol {
                // Non-nil album/artist/playlist selections always render in native AppKit hosts;
                // never mount legacy SwiftUI detail views (TrackTable/Button churn) inside threeColHost.
                // Reuse the exact native AppKit skeleton views so handing off to native*Host never
                // jumps height, row metrics, or discography columns. Show "Select..." only when
                // the list actually finished loading empty (or failed) so it never flashes mid-fade.
                Group {
                    switch state.activeNavigationItem {
                    case .albums:
                        let isEmpty = store.albumsPagination.isLoaded && store.userAlbumIds.isEmpty
                        let hasError = store.albumsPagination.failure != nil
                        if !isEmpty && !hasError {
                            ScrollView {
                                AppKitThreeColSkeletonBridge(mode: .albums, scale: s)
                                    .frame(maxWidth: .infinity)
                            }
                            .scrollDisabled(true)
                            .glidifyScrollEdgeHardTop()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Text("empty.select_album")
                        }
                    case .artists:
                        let isEmpty = store.artistsPagination.isLoaded && store.userArtistIds.isEmpty
                        let hasError = store.artistsPagination.failure != nil
                        if !isEmpty && !hasError {
                            ScrollView {
                                AppKitThreeColSkeletonBridge(mode: .artists, scale: s)
                                    .frame(maxWidth: .infinity)
                            }
                            .scrollDisabled(true)
                            .glidifyScrollEdgeHardTop()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Text("empty.select_artist")
                        }
                    case .playlists:
                        let isEmpty = store.playlistsPagination.isLoaded && store.userPlaylistIds.isEmpty
                        let hasError = store.playlistsPagination.failure != nil
                        if !isEmpty && !hasError {
                            ScrollView {
                                AppKitThreeColSkeletonBridge(mode: .playlists, scale: s)
                                    .frame(maxWidth: .infinity)
                            }
                            .scrollDisabled(true)
                            .glidifyScrollEdgeHardTop()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Text("empty.select_playlist")
                        }
                    default:
                        Color.clear
                    }
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear
            }
        }
        .contentMargins(.bottom, dockClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glidifySafeAreaBarTop {
            DetailTopBar(
                searchText: $searchText,
                leadingTrafficLightOffset: 0,
                searchWidth: searchW,
                showSearchPill: false,
                showActionsPill: false,
                showCompactSidebarNav: false,
                paneScope: .threeColumn,
                animateSectionChanges: state.animateThreeColSwitch,
                trailingSearchReservedWidth: reservedTrailing,
                trailingActionsReservedWidth: state.actionsPillWidth,
                sidebarVisibleOverride: state.isSidebarVisible,
                inspectorPresentedOverride: state.isInspectorPresented,
                compactAlbumSort: state.isTopBarCompact,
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
    @Environment(\.colorScheme) private var colorScheme

    private let paletteMemory = DetailHeaderPaletteMemory.shared

    @State private var startpagePalette: [Color] = DetailHeaderPaletteMemory.activePalette
    @State private var loadedStartpageArtworkKey: String?
    @State private var searchPalette: [Color]?
    @State private var loadedSearchArtworkKey: String?
    @State private var profilePalette: [Color]?
    @State private var lastVisiblePalette: [Color] = ArtworkColorExtractor.defaultPalette
    @State private var animatePaletteMorph = true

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

    private var resolvedStartpagePalette: [Color]? {
        guard let track = playbackViewModel.currentTrack else { return nil }
        if let visual = CurrentTrackVisualCache.cachedVisual(for: track.images, scale: displayScale) {
            return visual.palette
        }
        return loadedStartpageArtworkKey != nil ? startpagePalette : ArtworkColorExtractor.defaultPalette
    }

    private var activePalette: [Color]? {
        if store.searchIsLoading {
            return nil
        }
        if navigationCoordinator.displayedSearchQuery != nil {
            guard let topArt = currentSearchTopArtwork else { return nil }
            if let cached = paletteMemory.cachedPalette(for: topArt, scale: displayScale) {
                return cached
            }
            let key = topArt.variants.first?.url.absoluteString ?? ""
            return loadedSearchArtworkKey == key ? searchPalette : nil
        }
        switch navigationCoordinator.selectedNavigationItem {
        case .favorites:
            return FavoritesListView.pinkBackdropPalette
        case .localFiles:
            return LocalFilesView.localBackdropPalette
        case .startpage, .queue:
            return resolvedStartpagePalette
        case .profile:
            if let url = store.userProfile?.imageURL,
               let cached = paletteMemory.cachedPalette(for: url)
            {
                return cached
            }
            return profilePalette ?? paletteMemory.sectionPalette(for: .profile) ?? UserProfileView.fallbackPalette(for: colorScheme)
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
        let displayedPalette = palette ?? lastVisiblePalette
        DetailHeaderBackdrop(palette: displayedPalette, animatePaletteChange: animatePaletteMorph)
            .opacity(palette == nil ? 0 : 1)
            .animation(.easeInOut(duration: 0.30), value: palette != nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
            .onChange(of: palette, initial: true) { oldValue, newValue in
                guard let newValue else { return }
                if oldValue == nil {
                    animatePaletteMorph = false
                    lastVisiblePalette = newValue
                    DispatchQueue.main.async {
                        animatePaletteMorph = true
                    }
                } else if newValue != lastVisiblePalette {
                    animatePaletteMorph = true
                    lastVisiblePalette = newValue
                }
            }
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
            .task(id: currentSearchTopArtwork) {
                let images = currentSearchTopArtwork
                let key = images?.variants.first?.url.absoluteString ?? ""
                guard !key.isEmpty else {
                    searchPalette = nil
                    loadedSearchArtworkKey = nil
                    return
                }
                if let cached = paletteMemory.cachedPalette(for: images, scale: displayScale) {
                    searchPalette = cached
                    loadedSearchArtworkKey = key
                    return
                }
                let extracted = await DetailHeaderPaletteMemory.resolvePalette(for: images, scale: displayScale)
                guard !Task.isCancelled else { return }
                searchPalette = extracted
                loadedSearchArtworkKey = key
            }
            .task(id: store.userProfile?.imageURL) {
                guard let url = store.userProfile?.imageURL else {
                    profilePalette = nil
                    return
                }
                if let cached = paletteMemory.cachedPalette(for: url) {
                    profilePalette = cached
                    return
                }
                let extracted = await paletteMemory.resolve(for: url, section: .profile)
                guard !Task.isCancelled else { return }
                profilePalette = extracted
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

/// Pure-AppKit Liquid Glass capsule backing the global top-bar search field so panel-slide
/// width transitions run synchronously inside `CADisplayLink`'s `CATransaction` with zero
/// SwiftUI layout lag or macOS 27 `SDFLayer` offset glitches.
@MainActor
final class AppKitTopBarSearchPillView: NSView, NSTextFieldDelegate {
    var onTextChanged: ((String) -> Void)?
    var onSubmit: (() -> Void)?

    private let bleed = AppKitPanelMetrics.floatingBleed
    private let pillView = NSView()
    private let glassView: NSView
    private let contentView = NSView()
    private let borderLayer = CALayer()
    private let iconView = NSImageView()
    private let placeholderField = NSTextField(labelWithString: "")
    private let textField = GlidifyToolbarSearchTextField()
    private let clearButton = NSButton()
    private var trackingArea: NSTrackingArea?

    private var uiScale: CGFloat = 1.0
    private var currentPrompt = ""
    private var isHovered = false
    private var isFocused = false
    private var appliedScale: CGFloat = 1.0
    private var hasText = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = nil
            glass.wantsLayer = true
            glassView = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.masksToBounds = true
            glassView = vev
        }
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        pillView.wantsLayer = true
        pillView.layer?.backgroundColor = NSColor.clear.cgColor
        pillView.layer?.masksToBounds = false
        pillView.setAccessibilityRole(.group)
        addSubview(pillView)

        pillView.addSubview(glassView)

        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView.layer?.masksToBounds = true
        pillView.addSubview(contentView)

        borderLayer.backgroundColor = NSColor.clear.cgColor
        borderLayer.borderWidth = 1
        borderLayer.borderColor = NSColor.clear.cgColor
        borderLayer.cornerCurve = .continuous
        pillView.layer?.addSublayer(borderLayer)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.wantsLayer = true
        contentView.addSubview(iconView)

        placeholderField.isEditable = false
        placeholderField.isSelectable = false
        placeholderField.isBordered = false
        placeholderField.drawsBackground = false
        placeholderField.lineBreakMode = .byTruncatingTail
        placeholderField.usesSingleLineMode = true
        placeholderField.maximumNumberOfLines = 1
        placeholderField.wantsLayer = true
        placeholderField.alphaValue = 0.78
        contentView.addSubview(placeholderField)

        textField.isBordered = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.lineBreakMode = .byTruncatingHead
        textField.usesSingleLineMode = true
        textField.textColor = .labelColor
        textField.delegate = self
        textField.onFocusChange = { [weak self] focused in
            self?.setFocused(focused)
        }
        contentView.addSubview(textField)

        clearButton.isBordered = false
        clearButton.imagePosition = .imageOnly
        clearButton.wantsLayer = true
        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.contentTintColor = .secondaryLabelColor
        clearButton.alphaValue = 0
        clearButton.isHidden = true
        clearButton.setAccessibilityLabel("Clear")
        contentView.addSubview(clearButton)

        applyFontsAndSymbols()
        updateVisualState(animated: false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutPill()
    }

    override func layout() {
        super.layout()
        layoutPill()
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
        isHovered = true
        updateVisualState(animated: true)
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        updateVisualState(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        let local = pillView.convert(event.locationInWindow, from: nil)
        guard pillView.bounds.contains(local) else {
            super.mouseDown(with: event)
            return
        }
        if !clearButton.isHidden, clearButton.frame.contains(clearButton.superview?.convert(event.locationInWindow, from: nil) ?? .zero) {
            clearClicked()
            return
        }
        window?.makeFirstResponder(textField)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisualState(animated: false)
    }

    func update(text: String, prompt: String, scale: CGFloat) {
        let scaleChanged = abs(uiScale - scale) > 0.001
        if scaleChanged {
            uiScale = scale
            applyFontsAndSymbols()
        }
        if currentPrompt != prompt {
            currentPrompt = prompt
            placeholderField.stringValue = prompt
            textField.setAccessibilityLabel(prompt)
        }
        if textField.stringValue != text {
            textField.stringValue = text
            let nextHasText = !text.isEmpty
            if nextHasText != hasText {
                hasText = nextHasText
                updateTextPresence(animated: true)
            }
        }
        if scaleChanged {
            layoutPill()
        }
    }

    func layoutPill() {
        let insetBounds = bounds.insetBy(dx: bleed, dy: bleed)
        guard insetBounds.width > 1, insetBounds.height > 1 else { return }

        let prevDisable = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(prevDisable) }

        if appliedScale != 1.0, let layer = pillView.layer {
            layer.transform = CATransform3DIdentity
            pillView.frame = insetBounds
            layer.transform = centeredScaleTransform(appliedScale, size: insetBounds.size)
        } else {
            pillView.frame = insetBounds
        }

        let w = insetBounds.width
        let h = insetBounds.height
        let r = h * 0.5
        glassView.frame = NSRect(x: 0, y: 0, width: w, height: h)
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.cornerRadius = r
        } else {
            glassView.layer?.cornerRadius = r
            glassView.layer?.cornerCurve = .continuous
        }
        contentView.frame = NSRect(x: 0, y: 0, width: w, height: h)
        borderLayer.frame = CGRect(x: 0, y: 0, width: w, height: h)
        borderLayer.cornerRadius = r

        let s = uiScale
        let padX = 11 * s
        let iconBox = 16 * s
        let gap = 7 * s
        let clearSize = 18 * s
        let iconY = (h - iconBox) * 0.5
        iconView.frame = NSRect(x: padX, y: iconY, width: iconBox, height: iconBox)

        let trailingReserve = hasText ? (clearSize + gap) : 0
        let fieldX = padX + iconBox + gap
        let fieldW = max(12, w - fieldX - padX - trailingReserve)
        let font = textField.font ?? .systemFont(ofSize: 13 * s)
        let lineH = ceil(font.ascender - font.descender + font.leading) + 2
        let fieldY = ((h - lineH) * 0.5).rounded()
        textField.frame = NSRect(x: fieldX, y: fieldY, width: fieldW, height: lineH)

        let phOffset: CGFloat = isFocused ? 2 * s : 0
        placeholderField.frame = NSRect(x: fieldX + phOffset, y: fieldY, width: max(12, fieldW - phOffset), height: lineH)
        clearButton.frame = NSRect(x: w - padX - clearSize, y: (h - clearSize) * 0.5, width: clearSize, height: clearSize)
    }

    private func applyFontsAndSymbols() {
        let s = uiScale
        let font = NSFont.systemFont(ofSize: 13 * s)
        textField.font = font
        placeholderField.font = font
        let cfg = NSImage.SymbolConfiguration(pointSize: 13 * s, weight: .medium)
        iconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        let clearCfg = NSImage.SymbolConfiguration(pointSize: 13 * s, weight: .regular)
        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(clearCfg)
    }

    private func setFocused(_ focused: Bool) {
        if focused, let editor = textField.currentEditor() as? NSTextView {
            editor.insertionPointColor = .labelColor
        }
        guard isFocused != focused else { return }
        isFocused = focused
        updateVisualState(animated: true)
    }

    private func updateVisualState(animated: Bool) {
        let targetScale: CGFloat = isFocused ? 1.018 : (isHovered ? 1.008 : 1.0)
        let borderAlpha: CGFloat = isFocused ? 0.22 : (isHovered ? 0.10 : 0.0)
        let borderColor = resolvedBorderColor(alpha: borderAlpha)
        let iconColor: NSColor = isFocused ? NSColor.labelColor.withAlphaComponent(0.68) : .secondaryLabelColor
        let phAlpha: CGFloat = hasText ? 0 : (isFocused ? 0.50 : 0.78)
        let phOffset: CGFloat = isFocused ? 2 * uiScale : 0

        iconView.contentTintColor = iconColor

        if !animated {
            let prev = CATransaction.disableActions()
            CATransaction.setDisableActions(true)
            borderLayer.borderColor = borderColor
            if let layer = pillView.layer {
                layer.transform = targetScale == 1.0 ? CATransform3DIdentity : centeredScaleTransform(targetScale, size: pillView.bounds.size)
            }
            appliedScale = targetScale
            placeholderField.alphaValue = phAlpha
            placeholderField.frame.origin.x = textField.frame.minX + phOffset
            CATransaction.setDisableActions(prev)
            return
        }

        if let layer = pillView.layer, abs(targetScale - appliedScale) > 0.0005 {
            let startTransform = layer.presentation()?.transform ?? layer.transform
            let endTransform = targetScale == 1.0 ? CATransform3DIdentity : centeredScaleTransform(targetScale, size: pillView.bounds.size)
            layer.removeAnimation(forKey: "pillScale")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = endTransform
            CATransaction.commit()

            let spring = CASpringAnimation(keyPath: "transform")
            spring.mass = 1.0
            spring.stiffness = isFocused ? 460 : 380
            spring.damping = isFocused ? 36 : 34
            spring.fromValue = NSValue(caTransform3D: startTransform)
            spring.toValue = NSValue(caTransform3D: endTransform)
            spring.duration = spring.settlingDuration
            layer.add(spring, forKey: "pillScale")
            appliedScale = targetScale
        }

        let startBorder = borderLayer.presentation()?.borderColor ?? borderLayer.borderColor ?? NSColor.clear.cgColor
        borderLayer.removeAnimation(forKey: "borderColor")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.borderColor = borderColor
        CATransaction.commit()
        let borderAnim = CABasicAnimation(keyPath: "borderColor")
        borderAnim.fromValue = startBorder
        borderAnim.toValue = borderColor
        borderAnim.duration = 0.18
        borderAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        borderLayer.add(borderAnim, forKey: "borderColor")

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            placeholderField.animator().alphaValue = phAlpha
            placeholderField.animator().frame.origin.x = textField.frame.minX + phOffset
        }
    }

    private func updateTextPresence(animated: Bool) {
        let phAlpha: CGFloat = hasText ? 0 : (isFocused ? 0.50 : 0.78)
        let s = uiScale
        let padX = 11 * s
        let iconBox = 16 * s
        let gap = 7 * s
        let clearSize = 18 * s
        let w = max(1, pillView.bounds.width)
        let trailingReserve = hasText ? (clearSize + gap) : 0
        let fieldX = padX + iconBox + gap
        let fieldW = max(12, w - fieldX - padX - trailingReserve)
        textField.frame.size.width = fieldW

        if hasText {
            clearButton.isHidden = false
        }
        if !animated {
            placeholderField.alphaValue = phAlpha
            clearButton.alphaValue = hasText ? 1 : 0
            clearButton.isHidden = !hasText
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            placeholderField.animator().alphaValue = phAlpha
            clearButton.animator().alphaValue = hasText ? 1 : 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.hasText else { return }
                self.clearButton.isHidden = true
            }
        })
    }

    private func resolvedBorderColor(alpha: CGFloat) -> CGColor {
        guard alpha > 0.001 else { return NSColor.clear.cgColor }
        var resolved: CGColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor.labelColor.withAlphaComponent(alpha).cgColor
        }
        return resolved
    }

    private func centeredScaleTransform(_ scale: CGFloat, size: CGSize) -> CATransform3D {
        let cx = size.width * 0.5
        let cy = size.height * 0.5
        var t = CATransform3DMakeTranslation(cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    @objc private func clearClicked() {
        textField.stringValue = ""
        hasText = false
        updateTextPresence(animated: true)
        onTextChanged?("")
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        if let field = obj.object as? NSTextField,
           let editor = field.currentEditor() as? NSTextView
        {
            editor.insertionPointColor = .labelColor
        }
        setFocused(true)
    }

    func controlTextDidEndEditing(_: Notification) {
        setFocused(false)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        let value = field.stringValue
        let nextHasText = !value.isEmpty
        if nextHasText != hasText {
            hasText = nextHasText
            updateTextPresence(animated: true)
        }
        onTextChanged?(value)
    }

    func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let value = textField.stringValue
            onTextChanged?(value)
            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onSubmit?()
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if !textField.stringValue.isEmpty {
                clearClicked()
            } else {
                window?.makeFirstResponder(nil)
                setFocused(false)
            }
            return true
        }
        return false
    }
}

private struct AppKitFloatingActionsView: View {
    let state: AppKitPanelShellState
    let onWidthChanged: (CGFloat) -> Void

    var body: some View {
        DetailTopBarActionsPill(scale: state.uiScale, paneScope: nil, animateLayoutChanges: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                onWidthChanged(newWidth)
            }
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

    let backdropClipView = NonHitTestingFlippedClipView()
    let backdropHost = NonHitTestingHostingView(rootView: AnyView(EmptyView()))
    private var backdropBaseW: CGFloat = 0
    let twoColHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    let threeColHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    var nativeAlbumPageView: AppKitAlbumPageView?
    let nativeAlbumHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    enum NativeDetailKind: Equatable {
        case album
        case playlist
        case artist
    }

    enum NativeTwoColKind: Equatable {
        case startpage
        case favorites
        case queue
    }

    var nativePlaylistPageView: AppKitPlaylistPageView?
    let nativePlaylistHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    var nativeArtistPageView: AppKitArtistPageView?
    let nativeArtistHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    var nativeStartpageView: AppKitStartpageView?
    let nativeStartpageHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    var nativeFavoritesPageView: AppKitFavoritesPageView?
    let nativeFavoritesHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    var nativeQueuePageView: AppKitQueuePageView?
    let nativeQueueHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    var activeNativeDetail: NativeDetailKind?
    var activeNativeTwoCol: NativeTwoColKind?
    private weak var lastDisplayedContentView: NSView?
    private weak var fadingOutContentView: NSView?
    private let liveResizeLockKey = NSObject()
    private var liveResizeObservers: [NSObjectProtocol] = []
    private var nativeFadeGeneration: UInt64 = 0
    // Unified drawer locking libraryHost + libraryDivider together with zero gap as it slides in/out.
    let libraryDrawerView = FlippedPanelGroupView()
    let libraryHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    let libraryDivider = AppKitResizeDividerView()
    let sidebarHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    let sidebarDivider = AppKitResizeDividerView()
    let inspectorHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    var nowPlayingBarView = NSView()
    let searchPillView = AppKitTopBarSearchPillView()
    let actionsHost = TrailingPassThroughHostingView(rootView: AnyView(EmptyView()))
    let compactNavHost = ProfiledHostingView(rootView: AnyView(EmptyView()))
    let toggleButtonHost = ProfiledHostingView(rootView: AnyView(EmptyView()))

    var sidebarWidth: CGFloat
    var libraryWidth: CGFloat
    var isSidebarVisible: Bool
    var isThreeColumn: Bool
    var hasMountedTwoCol: Bool
    var hasMountedThreeCol: Bool
    var isInspectorPresented: Bool
    var userWantsSidebar: Bool = true
    var userWantsInspector: Bool = false
    var isSidebarAutoCollapsed = false
    var isInspectorAutoCollapsed = false
    var suspendSidebarAuto = false
    var suspendInspectorAuto = false
    var manualSidebarOverrideWidth: CGFloat = 0
    var manualInspectorOverrideWidth: CGFloat = 0
    var uiScale: CGFloat
    var inspectorTier: InspectorTier = .regular

    var onCommitSidebarWidth: ((CGFloat) -> Void)?
    var onCommitLibraryWidth: ((CGFloat) -> Void)?
    var onTierChanged: ((InspectorTier) -> Void)?
    var onUpdateReflowTopBar: ((CGFloat?, CGFloat?, Bool) -> Void)?
    var onAutoCollapseChanged: ((Bool, Bool, Bool, Bool, CGFloat) -> Void)?
    var onWindowWidthChanged: ((CGFloat) -> Void)?
    private var lastReflowReservedW: CGFloat?
    private var lastReflowSearchW: CGFloat?
    private var lastTopBarCompact = false
    private var currentClampedSearchW: CGFloat?
    private var pendingTopBarUpdate: (reserved: CGFloat?, searchW: CGFloat?, compactTop: Bool)?
    private var topBarUpdateScheduled = false
    private var pendingReflowFlag: Bool?
    private var reflowFlagScheduled = false
    private var pendingAutoCollapse: (sideAuto: Bool, inspAuto: Bool, clearSide: Bool, clearInsp: Bool, width: CGFloat)?
    private var autoCollapseScheduled = false
    private var lastNotifiedAutoWidth: CGFloat = 0

    private var animationGeneration: UInt64 = 0
    private var lastReportedTier: InspectorTier = .regular
    private var lastLayoutThreeColumn: Bool
    private let cursorLockKey = NSObject()

    // Display-synced edge spring so the active page glides smoothly WITH sliding side panels
    // (hidden warm slots stay frozen via FrozenWhenInactiveLayout, backdrop stays at static union).
    private final class EdgeSpringProxy: NSObject {
        weak var owner: AppKitPanelShellView?
        @objc func tick(_ link: CADisplayLink) {
            owner?.stepContentReflow(link)
        }
    }

    private struct EdgeSpring {
        var start: CGFloat
        var target: CGFloat
        var velocity: CGFloat
        var current: CGFloat
        var spec: AppKitPanelMetrics.SpringSpec
        var startTime: CFTimeInterval
    }

    private var contentDisplayLink: CADisplayLink?
    private lazy var edgeSpringProxy = EdgeSpringProxy()
    private var leftEdgeSpring: EdgeSpring?
    private var rightEdgeSpring: EdgeSpring?
    private var reflowContentIsThreeColumn = false
    private var reflowLibraryTotalW: CGFloat = 0
    private var reflowTargetBackdropFrame: NSRect = .zero
    private var reflowTargetTwoColFrame: NSRect = .zero
    private var reflowTargetThreeColFrame: NSRect = .zero
    private var reflowSidebarW: CGFloat = 0
    private var reflowDivW: CGFloat = 0
    private var reflowInspTotalW: CGFloat = 0
    private var reflowClosedSearchW: CGFloat = 0
    private var reflowOpenSearchW: CGFloat = 0
    private var reflowSearchY: CGFloat = 5
    private var reflowSearchH: CGFloat = 34
    private var reflowTargetSidebarFrame: NSRect = .zero
    private var reflowTargetSidebarDivFrame: NSRect = .zero
    private var reflowTargetLibraryDrawerFrame: NSRect = .zero
    private var reflowTargetInspectorFrame: NSRect = .zero
    private var reflowTargetBarFrame: NSRect = .zero
    private var reflowTargetToggleFrame: NSRect = .zero
    private var reflowTargetActionsFrame: NSRect = .zero
    private var reflowTargetSearchFrame: NSRect = .zero
    private var reflowGeneration: UInt64 = 0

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
        updateAppearanceColors()
        layer?.masksToBounds = true

        let profileNames: [(ProfiledHostingView, String)] = [
            (backdropHost, "backdrop"), (twoColHost, "twoCol"), (threeColHost, "threeCol"),
            (nativeStartpageHost, "start"), (nativeFavoritesHost, "fav"), (nativeQueueHost, "queue"),
            (nativeAlbumHost, "album"), (nativePlaylistHost, "playlist"), (nativeArtistHost, "artist"),
            (libraryHost, "library"), (sidebarHost, "sidebar"), (inspectorHost, "inspector"),
            (actionsHost, "actions"), (compactNavHost, "compactNav"),
            (toggleButtonHost, "toggle"),
        ]
        for (h, n) in profileNames { h.profileName = n }

        let hosts: [NSHostingView<AnyView>] = [
            backdropHost,
            twoColHost,
            nativeStartpageHost,
            nativeFavoritesHost,
            nativeQueueHost,
            threeColHost,
            nativeAlbumHost,
            nativePlaylistHost,
            nativeArtistHost,
            libraryHost,
            sidebarHost,
            inspectorHost,
            actionsHost,
            compactNavHost,
            toggleButtonHost,
        ]
        for host in hosts {
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.sizingOptions = []
        }

        // Disable safe-area insets on edge/floating hosts so buttons align to exact window Y=5pt.
        // Keep default safeAreaRegions on content hosts (twoColHost/threeColHost and native page
        // scroll hosts) for Tahoe's native 44pt NSScrollPocket blur bar matching Favorites verbatim.
        backdropHost.safeAreaRegions = []
        sidebarHost.safeAreaRegions = []
        libraryHost.safeAreaRegions = []
        inspectorHost.safeAreaRegions = []
        actionsHost.safeAreaRegions = []
        compactNavHost.safeAreaRegions = []
        toggleButtonHost.safeAreaRegions = []

        libraryDrawerView.wantsLayer = true
        libraryDrawerView.layer?.backgroundColor = NSColor.clear.cgColor
        libraryDrawerView.layer?.masksToBounds = true

        backdropClipView.wantsLayer = true
        backdropClipView.layer?.backgroundColor = NSColor.clear.cgColor
        backdropClipView.layer?.masksToBounds = true
        // Clip sliding panels; keep floating glass buttons/pills unclipped for hover/focus scale.
        backdropHost.layer?.masksToBounds = false
        twoColHost.layer?.masksToBounds = true
        nativeStartpageHost.layer?.masksToBounds = true
        nativeFavoritesHost.layer?.masksToBounds = true
        nativeQueueHost.layer?.masksToBounds = true
        threeColHost.layer?.masksToBounds = true
        nativeAlbumHost.layer?.masksToBounds = true
        nativePlaylistHost.layer?.masksToBounds = true
        nativeArtistHost.layer?.masksToBounds = true
        // Avoid allocating full-window group-opacity offscreen Metal surfaces during 0.11–0.22s
        // crossfades (stops RB::SharedSurfaceGroup::wait_for_allocations / wait_for_synchronize).
        for v: NSView in [twoColHost, nativeStartpageHost, nativeFavoritesHost, nativeQueueHost, threeColHost, nativeAlbumHost, nativePlaylistHost, nativeArtistHost] {
            v.layer?.allowsGroupOpacity = false
        }
        libraryHost.layer?.masksToBounds = true
        sidebarHost.layer?.masksToBounds = true
        inspectorHost.layer?.masksToBounds = true
        actionsHost.layer?.masksToBounds = false
        compactNavHost.layer?.masksToBounds = false
        toggleButtonHost.layer?.masksToBounds = false

        // Lock libraryHost + libraryDivider inside libraryDrawerView so they slide as one solid piece.
        libraryDrawerView.addSubview(libraryHost)
        libraryDrawerView.addSubview(libraryDivider)

        // Z-order bottom -> top. backdropHost stays underneath both panes at constant window width
        // inside backdropClipView so panel slides scale it on GPU without mask reallocation flicker;
        // libraryDrawerView sits below sidebarHost so it slides cleanly out from under the sidebar.
        backdropClipView.addSubview(backdropHost)
        addSubview(backdropClipView)
        addSubview(twoColHost)
        addSubview(nativeStartpageHost)
        addSubview(nativeFavoritesHost)
        addSubview(nativeQueueHost)
        addSubview(threeColHost)
        addSubview(nativeAlbumHost)
        addSubview(nativePlaylistHost)
        addSubview(nativeArtistHost)
        addSubview(libraryDrawerView)
        addSubview(compactNavHost)
        addSubview(sidebarHost)
        addSubview(sidebarDivider)
        addSubview(inspectorHost)
        addSubview(nowPlayingBarView)
        addSubview(searchPillView)
        addSubview(actionsHost)
        addSubview(toggleButtonHost)

        wireDividers()
        edgeSpringProxy.owner = self
    }

    private var allNativeDetailViews: [NSView] {
        [nativeAlbumHost, nativePlaylistHost, nativeArtistHost]
    }

    private func nativeView(for kind: NativeDetailKind?) -> NSView? {
        switch kind {
        case .album: nativeAlbumHost
        case .playlist: nativePlaylistHost
        case .artist: nativeArtistHost
        case nil: nil
        }
    }

    private var activeNativeView: NSView? {
        isThreeColumn ? nativeView(for: activeNativeDetail) : nil
    }

    private var shouldShowNativeAlbum: Bool {
        activeNativeView != nil
    }

    private var allNativeTwoColViews: [NSView] {
        [nativeStartpageHost, nativeFavoritesHost, nativeQueueHost]
    }

    private func nativeTwoColView(for kind: NativeTwoColKind?) -> NSView? {
        switch kind {
        case .startpage: nativeStartpageHost
        case .favorites: nativeFavoritesHost
        case .queue: nativeQueueHost
        case nil: nil
        }
    }

    private var activeNativeTwoColView: NSView? {
        isThreeColumn ? nil : nativeTwoColView(for: activeNativeTwoCol)
    }

    private var activeTwoColContentView: NSView {
        nativeTwoColView(for: activeNativeTwoCol) ?? twoColHost
    }

    private func setNativeInsets(barHeight: CGFloat, dockClearance: CGFloat, uiScale: CGFloat) {
        nativeAlbumPageView?.setInsets(barHeight: barHeight, dockClearance: dockClearance, uiScale: uiScale)
        nativePlaylistPageView?.setInsets(barHeight: barHeight, dockClearance: dockClearance, uiScale: uiScale)
        nativeArtistPageView?.setInsets(barHeight: barHeight, dockClearance: dockClearance, uiScale: uiScale)
        nativeStartpageView?.setInsets(barHeight: barHeight, dockClearance: dockClearance, uiScale: uiScale)
        nativeFavoritesPageView?.setInsets(barHeight: barHeight, dockClearance: dockClearance, uiScale: uiScale)
        nativeQueuePageView?.setInsets(barHeight: barHeight, dockClearance: dockClearance, uiScale: uiScale)
    }

    func installNowPlayingBar(_ bar: AppKitNowPlayingBarView) {
        let oldFrame = nowPlayingBarView.frame
        nowPlayingBarView.removeFromSuperview()
        bar.frame = oldFrame
        addSubview(bar, positioned: .below, relativeTo: searchPillView)
        nowPlayingBarView = bar
    }

    private func flushPendingRefresh(for view: NSView) {
        if view === nativeAlbumHost {
            nativeAlbumPageView?.flushPendingRefreshIfNeeded()
        } else if view === nativePlaylistHost {
            nativePlaylistPageView?.flushPendingRefreshIfNeeded()
        } else if view === nativeArtistHost {
            nativeArtistPageView?.flushPendingRefreshIfNeeded()
        } else if view === nativeStartpageHost {
            nativeStartpageView?.flushPendingRefreshIfNeeded()
        } else if view === nativeFavoritesHost {
            nativeFavoritesPageView?.flushPendingRefreshIfNeeded()
        } else if view === nativeQueueHost {
            nativeQueuePageView?.flushPendingRefreshIfNeeded()
        }
    }

    private func parkedOriginX() -> CGFloat {
        max(1600, bounds.width) + 200
    }

    private func parkedLibraryOriginX(width: CGFloat) -> CGFloat {
        -max(width, 500) - 200
    }

    private func setContentHostParked(_ view: NSView, parked: Bool) {
        if view.isHidden { view.isHidden = false }
        if let ph = view as? ProfiledHostingView, ph.isParkedInactive != parked {
            ph.isParkedInactive = parked
        }
        if parked {
            let px = parkedOriginX()
            if abs(view.frame.minX - px) > 0.5 {
                view.setFrameOrigin(NSPoint(x: px, y: 0))
            }
        }
        if view.alphaValue != 1 { view.alphaValue = 1 }
        if view.layer?.opacity != 1 { view.layer?.opacity = 1 }
    }

    private func isContentHostActive(_ view: NSView) -> Bool {
        guard !view.isHidden else { return false }
        if let ph = view as? ProfiledHostingView, ph.isParkedInactive { return false }
        return true
    }

    private func currentHostOpacity(_ view: NSView) -> Float {
        if view.isHidden { return 0 }
        if let ph = view as? ProfiledHostingView, ph.isParkedInactive {
            return view.layer?.animation(forKey: "panelAlpha") != nil ? (view.layer?.presentation()?.opacity ?? 0) : 0
        }
        return view.layer?.presentation()?.opacity ?? view.layer?.opacity ?? 1
    }

    private func syncContentVisibility() {
        let activeThree = activeNativeView
        let activeTwo = activeNativeTwoColView
        if let activeThree { flushPendingRefresh(for: activeThree) }
        if let activeTwo { flushPendingRefresh(for: activeTwo) }
        let hideTwoCol = isThreeColumn || activeTwo != nil
        setContentHostParked(twoColHost, parked: hideTwoCol)
        for v in allNativeTwoColViews {
            setContentHostParked(v, parked: v !== activeTwo)
        }
        let hideThreeCol = !isThreeColumn || activeThree != nil
        setContentHostParked(threeColHost, parked: hideThreeCol)
        for v in allNativeDetailViews {
            setContentHostParked(v, parked: v !== activeThree)
        }
        if isThreeColumn {
            lastDisplayedContentView = activeThree ?? threeColHost
        } else {
            lastDisplayedContentView = activeTwo ?? twoColHost
        }
    }

    private func allContentHosts() -> [NSView] {
        [twoColHost, nativeStartpageHost, nativeFavoritesHost, nativeQueueHost, threeColHost, nativeAlbumHost, nativePlaylistHost, nativeArtistHost]
    }

    private func performCrossfade(
        outgoing rawOutgoing: NSView,
        incoming: NSView,
        targetFrame: NSRect,
        duration: CFTimeInterval,
    ) {
        // When a real page (e.g. Startpage) is still mid-fade into the empty threeColHost
        // placeholder and the first selection arrives, keep crossfading directly from that
        // outgoing page instead of parking it instantly (which looked like a 1-frame vanish).
        let outgoing: NSView = {
            if rawOutgoing === threeColHost,
               let prevOut = fadingOutContentView,
               prevOut !== incoming,
               prevOut.layer?.animation(forKey: "panelAlpha") != nil,
               currentHostOpacity(prevOut) > 0.02
            {
                return prevOut
            }
            return rawOutgoing
        }()

        nativeFadeGeneration &+= 1
        let gen = nativeFadeGeneration
        let outStartAlpha = currentHostOpacity(outgoing)
        let inStartAlpha = currentHostOpacity(incoming)

        for v in allContentHosts() {
            v.layer?.removeAnimation(forKey: "panelAlpha")
            if v !== outgoing && v !== incoming {
                setContentHostParked(v, parked: true)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flushPendingRefresh(for: incoming)
        applyFrame(incoming, targetFrame)
        outgoing.isHidden = false
        incoming.isHidden = false
        (outgoing as? ProfiledHostingView)?.isParkedInactive = true
        (incoming as? ProfiledHostingView)?.isParkedInactive = false
        outgoing.alphaValue = 0
        outgoing.layer?.opacity = 0
        incoming.alphaValue = 1
        incoming.layer?.opacity = 1

        lastDisplayedContentView = incoming
        fadingOutContentView = outgoing

        // Leave beginTime unset (0) and add inside the same CATransaction so CoreAnimation
        // latches both curves to the actual render-commit timestamp (never eaten by cold stalls).
        let outAnim = CABasicAnimation(keyPath: "opacity")
        outAnim.fromValue = outStartAlpha
        outAnim.toValue = Float(0)
        outAnim.duration = duration
        outAnim.timingFunction = AppKitPanelMetrics.crossfadeCurve
        outgoing.layer?.add(outAnim, forKey: "panelAlpha")

        let inAnim = CABasicAnimation(keyPath: "opacity")
        inAnim.fromValue = inStartAlpha
        inAnim.toValue = Float(1)
        inAnim.duration = duration
        inAnim.timingFunction = AppKitPanelMetrics.fadeInCurve
        incoming.layer?.add(inAnim, forKey: "panelAlpha")
        CATransaction.commit()

        let settleMs = Int((duration + 0.06) * 1000)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(settleMs))
            guard let self, self.nativeFadeGeneration == gen else { return }
            self.fadingOutContentView = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.setContentHostParked(outgoing, parked: true)
            self.syncContentVisibility()
            CATransaction.commit()
        }
    }

    /// Pure GPU crossfade between native AppKit two-column pages (Startpage, Favorites, Queue) and SwiftUI twoColHost.
    func transitionTwoColMode(from oldKind: NativeTwoColKind?, to newKind: NativeTwoColKind?) {
        let outgoing: NSView = nativeTwoColView(for: oldKind) ?? twoColHost
        let incoming: NSView = nativeTwoColView(for: newKind) ?? twoColHost
        guard outgoing !== incoming else {
            layoutPanels(animated: false)
            return
        }
        let barH = DetailTopBar.height(scale: uiScale)
        let dock = NowPlayingBarView.barClearance(scale: uiScale)
        setNativeInsets(barHeight: barH, dockClearance: dock, uiScale: uiScale)

        let refFrame = outgoing.frame
        let fallbackX = isSidebarVisible ? (scaledSidebarWidth() + AppKitPanelMetrics.dividerWidth) : 0
        let fallbackW = max(120, bounds.width - fallbackX - (isInspectorPresented ? resolvedInspectorWidth() + 1 : 0))
        let targetFrame = (refFrame.width > 20 && refFrame.minX < bounds.width && refFrame.minX >= 0)
            ? refFrame
            : NSRect(x: fallbackX, y: 0, width: fallbackW, height: bounds.height)
        performCrossfade(
            outgoing: outgoing,
            incoming: incoming,
            targetFrame: targetFrame,
            duration: AppKitPanelMetrics.paneFadeInDuration,
        )
    }

    /// Crossfade inside the fixed-height native detail host so resizing document views never jump vertically.
    func crossfadeActiveDetailIfNeeded(kind: NativeDetailKind) {
        guard let host = nativeView(for: kind),
              !host.isHidden,
              host.window != nil,
              let layer = host.layer
        else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.22
        fade.timingFunction = AppKitPanelMetrics.crossfadeCurve
        layer.removeAnimation(forKey: "detailEntitySwitchFade")
        layer.add(fade, forKey: "detailEntitySwitchFade")
    }

    /// Pure GPU crossfade between native AppKit detail pages (Albums <-> Playlists <-> Artists <-> threeColHost).
    func transitionNativeDetail(from oldKind: NativeDetailKind?, to newKind: NativeDetailKind?) {
        let outgoing: NSView = oldKind.flatMap { nativeView(for: $0) } ?? threeColHost
        let incoming: NSView = newKind.flatMap { nativeView(for: $0) } ?? threeColHost
        guard outgoing !== incoming else {
            layoutPanels(animated: false)
            return
        }
        let barH = DetailTopBar.height(scale: uiScale)
        let dock = NowPlayingBarView.barClearance(scale: uiScale)
        setNativeInsets(barHeight: barH, dockClearance: dock, uiScale: uiScale)

        let sidebarEndX = isSidebarVisible ? (scaledSidebarWidth() + AppKitPanelMetrics.dividerWidth) : 0
        let libTotalW = scaledLibraryWidth() + AppKitPanelMetrics.dividerWidth
        let inspTotalW = isInspectorPresented ? (resolvedInspectorWidth() + 1) : 0
        let targetFrame = (outgoing.frame.width > 20 && outgoing.frame.minX < bounds.width && outgoing.frame.minX >= 0)
            ? outgoing.frame
            : NSRect(x: sidebarEndX + libTotalW, y: 0, width: max(120, bounds.width - sidebarEndX - libTotalW - inspTotalW), height: bounds.height)
        performCrossfade(
            outgoing: outgoing,
            incoming: incoming,
            targetFrame: targetFrame,
            duration: AppKitPanelMetrics.paneFadeInDuration,
        )
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        for obs in liveResizeObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        liveResizeObservers.removeAll()
        if let prevWin = window {
            ScrollCursorLock.shared.setScrolling(false, key: ObjectIdentifier(liveResizeLockKey), window: prevWin)
        }
        if newWindow == nil {
            stopContentReflow()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
        guard let window else { return }
        let nc = NotificationCenter.default
        let key = ObjectIdentifier(liveResizeLockKey)
        liveResizeObservers = [
            nc.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated {
                    ScrollCursorLock.shared.setScrolling(true, key: key, window: window)
                }
            },
            nc.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated {
                    ScrollCursorLock.shared.setScrolling(false, key: key, window: window)
                }
            },
        ]
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        let prev = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
        CATransaction.setDisableActions(prev)
    }

    private func scheduleTopBarUpdate(reserved: CGFloat?, searchW: CGFloat?, compactTop: Bool? = nil) {
        let resolvedCompact = compactTop ?? lastTopBarCompact
        pendingTopBarUpdate = (reserved, searchW, resolvedCompact)
        guard !topBarUpdateScheduled else { return }
        topBarUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.topBarUpdateScheduled = false
            guard let next = self.pendingTopBarUpdate else { return }
            self.pendingTopBarUpdate = nil
            self.onUpdateReflowTopBar?(next.reserved, next.searchW, next.compactTop)
        }
    }

    private func scheduleAutoCollapse(sideAuto: Bool, inspAuto: Bool, clearSide: Bool, clearInsp: Bool, width: CGFloat) {
        let flagsChanged = sideAuto != isSidebarAutoCollapsed
            || inspAuto != isInspectorAutoCollapsed
            || clearSide
            || clearInsp
        guard flagsChanged else {
            if abs(width - lastNotifiedAutoWidth) > 0.5 {
                lastNotifiedAutoWidth = width
                onWindowWidthChanged?(width)
            }
            return
        }
        lastNotifiedAutoWidth = width
        onWindowWidthChanged?(width)
        pendingAutoCollapse = (sideAuto, inspAuto, clearSide, clearInsp, width)
        guard !autoCollapseScheduled else { return }
        autoCollapseScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.autoCollapseScheduled = false
            guard let next = self.pendingAutoCollapse else { return }
            self.pendingAutoCollapse = nil
            self.onAutoCollapseChanged?(next.sideAuto, next.inspAuto, next.clearSide, next.clearInsp, next.width)
        }
    }

    private func resolveAutoCollapse(width W: CGFloat) -> (sideAuto: Bool, inspAuto: Bool, clearSide: Bool, clearInsp: Bool) {
        let s = uiScale
        let divW = AppKitPanelMetrics.dividerWidth
        let sbTotal = scaledSidebarWidth() + divW
        let libTotal = isThreeColumn ? (scaledLibraryWidth() + divW) : 0
        let inspTotal = resolvedInspectorWidth() + 1
        let hysteresis: CGFloat = 36 * s

        // Only the right panel (Inspector) auto-collapses on narrow windows;
        // the left sidebar stays under explicit user control.
        let minCenterWithInsp: CGFloat = (isThreeColumn ? 560 : 680) * s

        let clearSide = suspendSidebarAuto
        var clearInsp = false

        let effInspSuspend = suspendInspectorAuto && !(W < manualInspectorOverrideWidth - 24)
        if suspendInspectorAuto && !effInspSuspend { clearInsp = true }

        var nextInspAuto = false
        if userWantsInspector {
            let base = userWantsSidebar ? sbTotal : 0
            let collapseAt = base + libTotal + inspTotal + minCenterWithInsp
            let restoreAt = collapseAt + hysteresis
            if effInspSuspend {
                nextInspAuto = false
                if W >= restoreAt { clearInsp = true }
            } else {
                nextInspAuto = isInspectorAutoCollapsed ? (W < restoreAt) : (W < collapseAt)
            }
        }

        return (false, nextInspAuto, clearSide, clearInsp)
    }

    private func effectiveLibraryWidth(
        windowWidth W: CGFloat,
        sidebarEndX: CGFloat,
        inspectorVisibleW: CGFloat,
        sidebarVisible: Bool,
    ) -> CGFloat {
        let s = uiScale
        let preferred = scaledLibraryWidth()
        let minLib = AppKitPanelMetrics.libraryMinWidth * s
        let divW = AppKitPanelMetrics.dividerWidth
        // Keep enough room in the center pane for top-bar controls + search pill without overlapping.
        let desiredCenter: CGFloat = (sidebarVisible ? 520 : 640) * s
        let maxAllowed = max(minLib, W - sidebarEndX - inspectorVisibleW - divW - desiredCenter)
        return min(preferred, maxAllowed)
    }

    private func clampedSearchWidth(
        windowWidth W: CGFloat,
        paneWidth: CGFloat,
        sidebarVisible: Bool,
        inspectorOpen: Bool,
        compactTop: Bool,
    ) -> CGFloat {
        let s = uiScale
        let base = resolvedSearchWidth()
        if inspectorOpen {
            let actionsMin: CGFloat = (isThreeColumn ? 176 : 108) * s
            let leadingMin: CGFloat = sidebarVisible ? 14 * s : ((isThreeColumn ? 0 : 80) + 218 * s)
            return max(120 * s, min(base, W - leadingMin - actionsMin - 24 * s))
        }
        let leadingOccupied: CGFloat = if sidebarVisible {
            14 * s
        } else {
            (isThreeColumn ? 0 : 80) + 218 * s
        }
        let sortExtra: CGFloat = isThreeColumn ? (compactTop ? 42 * s : 132 * s) : 0
        let actionsEstimate: CGFloat = isThreeColumn ? 196 * s : 118 * s
        let available = paneWidth - leadingOccupied - sortExtra - actionsEstimate - 28 * s
        return max(110 * s, min(base, available))
    }

    private func scheduleReflowFlag(_ reflowing: Bool) {
        pendingReflowFlag = reflowing
        guard !reflowFlagScheduled else { return }
        reflowFlagScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reflowFlagScheduled = false
            guard let next = self.pendingReflowFlag else { return }
            self.pendingReflowFlag = nil
            if AppRenderLifecycle.shared.isPanelReflowing != next {
                AppRenderLifecycle.shared.isPanelReflowing = next
            }
        }
    }

    private func alignToPixel(_ value: CGFloat) -> CGFloat {
        let scale = window?.backingScaleFactor ?? 2.0
        return (value * scale).rounded() / scale
    }

    private func stopContentReflow() {
        contentDisplayLink?.invalidate()
        contentDisplayLink = nil
        leftEdgeSpring = nil
        rightEdgeSpring = nil
        if lastReflowReservedW != nil || lastReflowSearchW != nil {
            lastReflowReservedW = nil
            lastReflowSearchW = nil
            scheduleTopBarUpdate(reserved: isInspectorPresented ? nil : currentClampedSearchW, searchW: currentClampedSearchW, compactTop: lastTopBarCompact)
        }
        if AppRenderLifecycle.shared.isPanelReflowing || pendingReflowFlag == true {
            scheduleReflowFlag(false)
        }
        nativeStartpageView?.endPanelReflow()
    }

    private func stepContentReflow(_: CADisplayLink) {
        let now = CACurrentMediaTime()
        let H = bounds.height
        guard H > 20, var left = leftEdgeSpring, var right = rightEdgeSpring else {
            stopContentReflow()
            return
        }

        let leftSample = left.spec.sample(from: left.start, to: left.target, velocity: left.velocity, elapsed: now - left.startTime)
        let rightSample = right.spec.sample(from: right.start, to: right.target, velocity: right.velocity, elapsed: now - right.startTime)
        left.current = leftSample.value
        right.current = rightSample.value
        leftEdgeSpring = left
        rightEdgeSpring = right

        let bothSettled = (leftSample.settled && rightSample.settled)
            || (now - min(left.startTime, right.startTime) > 0.72)

        // Avoid nested CATransaction.begin()/commit() inside CADisplayLink: on macOS 27 Tahoe
        // committing inside the tick triggers an eager NSDisplayCycleFlush + full layout pass.
        let prevDisableActions = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(prevDisableActions) }
        if bothSettled {
            applyFrame(sidebarHost, reflowTargetSidebarFrame)
            applyFrame(sidebarDivider, reflowTargetSidebarDivFrame)
            applyFrame(libraryDrawerView, reflowTargetLibraryDrawerFrame)
            applyFrame(inspectorHost, reflowTargetInspectorFrame)
            applyFrame(nowPlayingBarView, reflowTargetBarFrame)
            applyFrame(searchPillView, reflowTargetSearchFrame)
            applyFrame(actionsHost, reflowTargetActionsFrame)
            applyFrame(toggleButtonHost, reflowTargetToggleFrame)
            applyBackdropFrame(reflowTargetBackdropFrame)
            if let native = activeNativeView {
                applyFrame(native, reflowTargetThreeColFrame)
            } else if isThreeColumn {
                applyFrame(threeColHost, reflowTargetThreeColFrame)
            } else if let nativeTwo = activeNativeTwoColView {
                applyFrame(nativeTwo, reflowTargetTwoColFrame)
            } else {
                applyFrame(twoColHost, reflowTargetTwoColFrame)
            }
            sidebarHost.isHidden = !isSidebarVisible
            sidebarDivider.isHidden = !isSidebarVisible
            // Keep inspectorHost and libraryDrawerView unhidden offscreen (clipped by shell masksToBounds)
            // so reopening avoids RenderBox IOSurface reallocation stalls (wait_for_allocations).
            inspectorHost.isHidden = false
            libraryDrawerView.isHidden = false
            libraryHost.isParkedInactive = !isThreeColumn
            if libraryDrawerView.alphaValue != 1 { libraryDrawerView.alphaValue = 1 }
            if libraryDrawerView.layer?.opacity != 1 { libraryDrawerView.layer?.opacity = 1 }
            if !isThreeColumn {
                libraryDrawerView.setFrameOrigin(NSPoint(x: parkedLibraryOriginX(width: libraryDrawerView.frame.width), y: 0))
            }
            syncContentVisibility()
        } else {
            let groupX = alignToPixel(left.current)
            let rightX = alignToPixel(right.current)
            let groupW = max(120, rightX - groupX)
            let barRegionW = max(240, groupW)
            let barHostW = reflowTargetBarFrame.width
            let barHostH = reflowTargetBarFrame.height

            // Weld sliding panel edges, ambient top backdrop, and active content host together in the
            // exact same CATransaction so nothing snaps or tears on busy frames.
            let sbLeadX = groupX - reflowSidebarW - reflowDivW
            applyFrame(sidebarHost, NSRect(x: sbLeadX, y: 0, width: reflowSidebarW, height: H))
            applyFrame(sidebarDivider, NSRect(x: sbLeadX + reflowSidebarW, y: 0, width: reflowDivW, height: H))
            if !libraryHost.isParkedInactive || reflowContentIsThreeColumn {
                applyFrame(libraryDrawerView, NSRect(x: groupX, y: 0, width: reflowLibraryTotalW, height: H))
            }
            applyFrame(inspectorHost, NSRect(x: rightX, y: 0, width: reflowInspTotalW, height: H))
            applyBackdropFrame(NSRect(x: groupX, y: 0, width: groupW, height: 315))
            applyFrame(nowPlayingBarView, NSRect(x: alignToPixel(groupX + (barRegionW - barHostW) * 0.5), y: H - barHostH, width: barHostW, height: barHostH))

            // Keep raw spring overshoot intact (no hard [0, 1] clamp) so actionsHost and
            // searchPillView settle without a velocity kink, in the exact same CATransaction.
            let s = uiScale
            let bleed = AppKitPanelMetrics.floatingBleed
            let rawP = reflowInspTotalW > 1 ? (bounds.width - rightX) / reflowInspTotalW : (isInspectorPresented ? 1 : 0)
            let inspProgress = min(1.06, max(-0.06, rawP))
            let searchW = alignToPixel(max(110 * s, reflowClosedSearchW + (reflowOpenSearchW - reflowClosedSearchW) * inspProgress))
            let searchX = alignToPixel(bounds.width - 12 * s - searchW)
            applyFrame(
                searchPillView,
                NSRect(
                    x: searchX - bleed,
                    y: reflowSearchY - bleed,
                    width: searchW + bleed * 2,
                    height: reflowSearchH + bleed * 2,
                ),
            )

            let reservedSearchW = reflowClosedSearchW * (1 - inspProgress)
            let actionsGapW = (10 * s) * (1 - inspProgress)
            let liveActionsTrailingX = alignToPixel(rightX - 12 * s - reservedSearchW - actionsGapW)
            applyFrame(
                actionsHost,
                NSRect(
                    x: liveActionsTrailingX - reflowTargetActionsFrame.width + bleed,
                    y: reflowTargetActionsFrame.minY,
                    width: reflowTargetActionsFrame.width,
                    height: reflowTargetActionsFrame.height,
                ),
            )

            if reflowContentIsThreeColumn {
                let tcFrame = NSRect(x: groupX + reflowLibraryTotalW, y: 0, width: max(120, groupW - reflowLibraryTotalW), height: H)
                if let native = activeNativeView {
                    applyFrame(native, tcFrame)
                } else {
                    applyFrame(threeColHost, tcFrame)
                }
            } else {
                let twoFrame = NSRect(x: groupX, y: 0, width: groupW, height: H)
                if let nativeTwo = activeNativeTwoColView {
                    applyFrame(nativeTwo, twoFrame)
                } else {
                    applyFrame(twoColHost, twoFrame)
                }
            }
        }

        // Defer cursor-rect rebuild slightly so the settle frame doesn't hitch by ~25ms.
        if bothSettled {
            let lockKey = ObjectIdentifier(cursorLockKey)
            let gen = reflowGeneration
            stopContentReflow()
            if animationGeneration == gen {
                let win = window
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    guard let self, self.contentDisplayLink == nil else { return }
                    ScrollCursorLock.shared.setScrolling(false, key: lockKey, window: win)
                }
            }
        }
    }

    private func startContentReflow(
        targetLeft: CGFloat,
        targetRight: CGFloat,
        targetBackdropFrame: NSRect,
        targetTwoColFrame: NSRect,
        targetThreeColFrame: NSRect,
        libraryTotalW: CGFloat,
        generation: UInt64,
    ) {
        let now = CACurrentMediaTime()
        let activeHost: NSView = isThreeColumn ? (activeNativeView ?? threeColHost) : activeTwoColContentView
        let curLeft: CGFloat = leftEdgeSpring?.current ?? (isThreeColumn ? activeHost.frame.minX - libraryTotalW : activeHost.frame.minX)
        let curRight: CGFloat = rightEdgeSpring?.current ?? activeHost.frame.maxX
        let curLeftVel: CGFloat = if let s = leftEdgeSpring {
            s.spec.sample(from: s.start, to: s.target, velocity: s.velocity, elapsed: now - s.startTime).velocity
        } else {
            0
        }
        let curRightVel: CGFloat = if let s = rightEdgeSpring {
            s.spec.sample(from: s.start, to: s.target, velocity: s.velocity, elapsed: now - s.startTime).velocity
        } else {
            0
        }

        let leftMoved = abs(curLeft - targetLeft) > 0.5 || abs(curLeftVel) > 1.0
        let rightMoved = abs(curRight - targetRight) > 0.5 || abs(curRightVel) > 1.0
        guard leftMoved || rightMoved else {
            stopContentReflow()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            applyBackdropFrame(targetBackdropFrame)
            if let native = activeNativeView {
                applyFrame(native, targetThreeColFrame)
            } else if isThreeColumn {
                applyFrame(threeColHost, targetThreeColFrame)
            } else if let nativeTwo = activeNativeTwoColView {
                applyFrame(nativeTwo, targetTwoColFrame)
            } else {
                applyFrame(twoColHost, targetTwoColFrame)
            }
            syncContentVisibility()
            CATransaction.commit()
            return
        }

        leftEdgeSpring = EdgeSpring(start: curLeft, target: targetLeft, velocity: curLeftVel, current: curLeft, spec: .sidebar, startTime: now)
        rightEdgeSpring = EdgeSpring(start: curRight, target: targetRight, velocity: curRightVel, current: curRight, spec: .inspector, startTime: now)
        reflowContentIsThreeColumn = isThreeColumn
        reflowLibraryTotalW = libraryTotalW
        reflowTargetBackdropFrame = targetBackdropFrame
        reflowTargetTwoColFrame = targetTwoColFrame
        reflowTargetThreeColFrame = targetThreeColFrame
        reflowGeneration = generation

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Clear any leftover GPU position springs so stepContentReflow owns every panel frame cleanly.
        for v: NSView in [sidebarHost, sidebarDivider, libraryDrawerView, inspectorHost, nowPlayingBarView, actionsHost] {
            v.layer?.removeAnimation(forKey: "panelPos")
            v.layer?.removeAnimation(forKey: "panelAlpha")
            v.alphaValue = 1
        }
        // Never resize backdropHost or the hidden opposite pane during panel toggles;
        // backdropClipView + GPU scaleX updates smoothly on every stepContentReflow tick.
        CATransaction.commit()

        if rightMoved {
            // Update DetailTopBar's trailing truncation reservation once per toggle (never per frame)
            // so Tahoe's .safeAreaBar never re-layouts 60-120x/s during the panel slide.
            if !isInspectorPresented {
                lastReflowReservedW = reflowClosedSearchW
                lastReflowSearchW = reflowClosedSearchW
                scheduleTopBarUpdate(reserved: reflowClosedSearchW, searchW: reflowClosedSearchW, compactTop: lastTopBarCompact)
            } else {
                lastReflowReservedW = 0
                lastReflowSearchW = reflowOpenSearchW
            }
        }
        if !isThreeColumn && activeNativeTwoColView === nativeStartpageHost {
            nativeStartpageView?.beginPanelReflow(targetWidth: targetTwoColFrame.width)
        } else {
            nativeStartpageView?.endPanelReflow()
        }
        scheduleReflowFlag(true)
        if contentDisplayLink == nil {
            let link = displayLink(target: edgeSpringProxy, selector: #selector(EdgeSpringProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            contentDisplayLink = link
        }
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
        return min(AppKitPanelMetrics.sidebarMaxWidth * s, max(AppKitPanelMetrics.sidebarMinWidth * s, sidebarWidth * s)).rounded()
    }

    private func scaledLibraryWidth() -> CGFloat {
        let s = uiScale
        return min(AppKitPanelMetrics.libraryMaxWidth * s, max(AppKitPanelMetrics.libraryMinWidth * s, libraryWidth * s)).rounded()
    }

    private func applyFrame(_ view: NSView, _ target: NSRect) {
        let cur = view.frame
        if cur == target { return }
        if cur.size == target.size {
            view.setFrameOrigin(target.origin)
        } else {
            view.frame = target
        }
    }

    private func applyBackdropFrame(_ target: NSRect) {
        let baseW = max(120, bounds.width)
        // Grow backdropHost only when window gets wider than ever seen so live resize drags
        // scale strictly on the GPU with zero SwiftUI layout or Metal mask reallocations.
        if backdropBaseW < baseW - 0.5 || abs(backdropHost.bounds.height - 315) > 0.5 {
            backdropBaseW = baseW
            backdropHost.layer?.transform = CATransform3DIdentity
            backdropHost.frame = NSRect(x: 0, y: 0, width: baseW, height: 315)
        }
        applyFrame(backdropClipView, target)
        let sx = max(0.01, target.width / max(1, backdropBaseW))
        if let layer = backdropHost.layer {
            let ax = layer.anchorPoint.x
            let tx = -backdropBaseW * (1.0 - sx) * ax
            let nextTransform = abs(sx - 1.0) < 0.0005
                ? CATransform3DIdentity
                : CATransform3DConcat(CATransform3DMakeScale(sx, 1.0, 1.0), CATransform3DMakeTranslation(tx, 0, 0))
            if !CATransform3DEqualToTransform(layer.transform, nextTransform) {
                layer.transform = nextTransform
            }
        }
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

        // Evaluate adaptive panel auto-collapse (right -> left) before computing frames so
        // live resizes never flash an overlapping frame even before SwiftUI's next update.
        let adaptive = resolveAutoCollapse(width: W)
        let effSidebarVisible = userWantsSidebar && !adaptive.sideAuto
        let effInspectorPresented = userWantsInspector && !adaptive.inspAuto
        if !animated {
            scheduleAutoCollapse(
                sideAuto: adaptive.sideAuto,
                inspAuto: adaptive.inspAuto,
                clearSide: adaptive.clearSide,
                clearInsp: adaptive.clearInsp,
                width: W,
            )
            isSidebarAutoCollapsed = adaptive.sideAuto
            isInspectorAutoCollapsed = adaptive.inspAuto
            if adaptive.clearSide { suspendSidebarAuto = false }
            if adaptive.clearInsp { suspendInspectorAuto = false }
            isSidebarVisible = effSidebarVisible
            isInspectorPresented = effInspectorPresented
        }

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

        let inspW = resolvedInspectorWidth()
        let inspTotalW = inspW + 1
        let inspLeadX: CGFloat = isInspectorPresented ? (W - inspTotalW) : W
        let inspVisibleW: CGFloat = isInspectorPresented ? inspTotalW : 0

        let libraryW = effectiveLibraryWidth(
            windowWidth: W,
            sidebarEndX: sidebarEndX,
            inspectorVisibleW: inspVisibleW,
            sidebarVisible: isSidebarVisible,
        )
        let libraryTotalW = libraryW + divW

        let groupW = max(120, W - sidebarEndX - inspVisibleW)
        let backdropFrame = NSRect(x: sidebarEndX, y: 0, width: groupW, height: 315)
        let twoColFrame = NSRect(x: sidebarEndX, y: 0, width: groupW, height: H)
        let threeColFrame = NSRect(x: sidebarEndX + libraryTotalW, y: 0, width: max(120, groupW - libraryTotalW), height: H)
        let libraryDrawerX: CGFloat = isThreeColumn ? sidebarEndX : (sidebarEndX - libraryTotalW)
        let libraryDrawerFrame = NSRect(x: libraryDrawerX, y: 0, width: libraryTotalW, height: H)

        // Coordinates local to libraryDrawerView.
        let libraryFrame = NSRect(x: 0, y: 0, width: libraryW, height: H)
        let libraryDivFrame = NSRect(x: libraryW, y: 0, width: divW, height: H)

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

        let activePaneW = isThreeColumn ? threeColFrame.width : twoColFrame.width
        let compactTop = isThreeColumn && (isSidebarVisible ? activePaneW < 590 * s : activePaneW < 780 * s)
        let searchW = clampedSearchWidth(
            windowWidth: W,
            paneWidth: activePaneW,
            sidebarVisible: isSidebarVisible,
            inspectorOpen: isInspectorPresented,
            compactTop: compactTop,
        )
        let baseSearchW = resolvedSearchWidth()
        let searchOverride: CGFloat? = abs(searchW - baseSearchW) > 0.5 ? searchW : nil
        let prevOverride = currentClampedSearchW
        let compactChanged = compactTop != lastTopBarCompact
        let overrideChanged = switch (prevOverride, searchOverride) {
        case (nil, nil): false
        case let (a?, b?): abs(a - b) > 0.5
        default: true
        }
        currentClampedSearchW = searchOverride
        lastTopBarCompact = compactTop
        if (overrideChanged || compactChanged) && contentDisplayLink == nil {
            let reservedOverride: CGFloat? = isInspectorPresented ? nil : searchOverride
            scheduleTopBarUpdate(reserved: reservedOverride, searchW: searchOverride, compactTop: compactTop)
        }
        let searchH = 34 * s
        let searchY = max(5, (barH - searchH) * 0.5)
        let alignedSearchW = alignToPixel(searchW)
        let searchX = alignToPixel(W - 12 * s - alignedSearchW)
        let searchFrame = NSRect(
            x: searchX - bleed,
            y: searchY - bleed,
            width: alignedSearchW + bleed * 2,
            height: searchH + bleed * 2,
        )

        let actionsTrailingX = isInspectorPresented
            ? (W - inspTotalW - 12 * s)
            : (W - 12 * s - searchW - 10 * s)
        let maxActionsW = 240 * s
        let actionsFrame = NSRect(
            x: actionsTrailingX - maxActionsW - bleed,
            y: searchY - bleed,
            width: maxActionsW + bleed * 2,
            height: searchH + bleed * 2,
        )

        let toggleX: CGFloat = if isSidebarVisible {
            max(84, sidebarW - 46 * s)
        } else if isThreeColumn {
            max(80, libraryW) + divW + 14 * s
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

        let compactBaseX: CGFloat = (isThreeColumn ? (max(80, libraryW) + divW) : 80) + (14 + 34 + 8) * s
        let compactX: CGFloat = isSidebarVisible ? (compactBaseX - 18 * s) : compactBaseX
        let compactW = CompactSidebarTopBarNav.width(scale: s)
        let compactFrame = NSRect(
            x: compactX - bleed,
            y: toggleY - bleed,
            width: compactW + bleed * 2,
            height: toggleSize + bleed * 2,
        )

        if !animated {
            stopContentReflow()
            animationGeneration &+= 1
            lastLayoutThreeColumn = isThreeColumn
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for v: NSView in [sidebarHost, sidebarDivider, libraryDrawerView, libraryHost, libraryDivider, inspectorHost, twoColHost, threeColHost, nowPlayingBarView, searchPillView, actionsHost, compactNavHost, toggleButtonHost] {
                if v.layer?.animationKeys()?.isEmpty == false {
                    v.layer?.removeAnimation(forKey: "panelPos")
                    v.layer?.removeAnimation(forKey: "panelAlpha")
                    v.layer?.removeAnimation(forKey: "panelTransform")
                }
            }
            if sidebarHost.isHidden != !isSidebarVisible { sidebarHost.isHidden = !isSidebarVisible }
            if sidebarDivider.isHidden != !isSidebarVisible { sidebarDivider.isHidden = !isSidebarVisible }
            if isSidebarVisible {
                if sidebarHost.alphaValue != 1 { sidebarHost.alphaValue = 1 }
                if sidebarDivider.alphaValue != 1 { sidebarDivider.alphaValue = 1 }
                applyFrame(sidebarHost, sidebarFrame)
                applyFrame(sidebarDivider, sidebarDivFrame)
            } else {
                if sidebarHost.alphaValue != 0 { sidebarHost.alphaValue = 0 }
                if sidebarDivider.alphaValue != 0 { sidebarDivider.alphaValue = 0 }
            }

            if inspectorHost.isHidden { inspectorHost.isHidden = false }
            if inspectorHost.alphaValue != 1 { inspectorHost.alphaValue = 1 }
            applyFrame(inspectorHost, inspectorFrame)

            // During live resize, only lay out the visible content host; hidden hosts sync when shown.
            nativeFadeGeneration &+= 1
            applyBackdropFrame(backdropFrame)
            let activeNative = activeNativeView
            setNativeInsets(barHeight: barH, dockClearance: NowPlayingBarView.barClearance(scale: s), uiScale: s)
            syncContentVisibility()
            if isThreeColumn {
                if let native = activeNative {
                    if native.alphaValue != 1 { native.alphaValue = 1 }
                    if native.layer?.opacity != 1 { native.layer?.opacity = 1 }
                    applyFrame(native, threeColFrame)
                } else {
                    if threeColHost.alphaValue != 1 { threeColHost.alphaValue = 1 }
                    applyFrame(threeColHost, threeColFrame)
                }
                if libraryDrawerView.isHidden { libraryDrawerView.isHidden = false }
                if libraryHost.isParkedInactive { libraryHost.isParkedInactive = false }
                if libraryDrawerView.alphaValue != 1 { libraryDrawerView.alphaValue = 1 }
                if libraryDrawerView.layer?.opacity != 1 { libraryDrawerView.layer?.opacity = 1 }
                if libraryHost.isHidden { libraryHost.isHidden = false }
                if libraryDivider.isHidden { libraryDivider.isHidden = false }
                if libraryHost.alphaValue != 1 { libraryHost.alphaValue = 1 }
                if libraryDivider.alphaValue != 1 { libraryDivider.alphaValue = 1 }
                applyFrame(libraryDrawerView, libraryDrawerFrame)
                applyFrame(libraryHost, libraryFrame)
                applyFrame(libraryDivider, libraryDivFrame)
            } else {
                if let nativeTwo = activeNativeTwoColView {
                    if nativeTwo.alphaValue != 1 { nativeTwo.alphaValue = 1 }
                    if nativeTwo.layer?.opacity != 1 { nativeTwo.layer?.opacity = 1 }
                    applyFrame(nativeTwo, twoColFrame)
                } else {
                    if twoColHost.alphaValue != 1 { twoColHost.alphaValue = 1 }
                    applyFrame(twoColHost, twoColFrame)
                }
                if libraryDrawerView.isHidden { libraryDrawerView.isHidden = false }
                if !libraryHost.isParkedInactive { libraryHost.isParkedInactive = true }
                if libraryDrawerView.alphaValue != 1 { libraryDrawerView.alphaValue = 1 }
                if libraryDrawerView.layer?.opacity != 1 { libraryDrawerView.layer?.opacity = 1 }
                let px = parkedLibraryOriginX(width: libraryTotalW)
                if abs(libraryDrawerView.frame.minX - px) > 0.5 {
                    libraryDrawerView.setFrameOrigin(NSPoint(x: px, y: 0))
                }
            }

            applyFrame(nowPlayingBarView, barFrame)
            applyFrame(searchPillView, searchFrame)
            applyFrame(actionsHost, actionsFrame)
            if compactNavHost.isHidden != isSidebarVisible { compactNavHost.isHidden = isSidebarVisible }
            if !isSidebarVisible {
                applyFrame(compactNavHost, compactFrame)
                if compactNavHost.alphaValue != 1 { compactNavHost.alphaValue = 1 }
                if let layer = compactNavHost.layer, !CATransform3DIsIdentity(layer.transform) {
                    layer.transform = CATransform3DIdentity
                }
            } else if compactNavHost.alphaValue != 0 {
                compactNavHost.alphaValue = 0
                compactNavHost.layer?.transform = leadingScaleTransform(scale: 0.86, width: compactW + bleed * 2)
            }
            applyFrame(toggleButtonHost, toggleFrame)
            CATransaction.commit()
            return
        }

        // Pure WindowServer GPU springs matching main (bc549ee) — ZERO per-frame SwiftUI width reflow.
        animationGeneration &+= 1
        let gen = animationGeneration
        let switchedPane = lastLayoutThreeColumn != isThreeColumn
        lastLayoutThreeColumn = isThreeColumn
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
        if switchedPane || isThreeColumn {
            libraryDrawerView.isHidden = false
            libraryHost.isParkedInactive = false
            if libraryDrawerView.alphaValue != 1 { libraryDrawerView.alphaValue = 1 }
            if libraryDrawerView.layer?.opacity != 1 { libraryDrawerView.layer?.opacity = 1 }
        }

        let lockKey = ObjectIdentifier(cursorLockKey)
        ScrollCursorLock.shared.setScrolling(true, key: lockKey, window: window)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == gen else { return }
                self.compactNavHost.isHidden = self.isSidebarVisible
                if switchedPane || self.contentDisplayLink == nil {
                    self.sidebarHost.isHidden = !self.isSidebarVisible
                    self.sidebarDivider.isHidden = !self.isSidebarVisible
                    self.inspectorHost.isHidden = false
                    self.libraryDrawerView.isHidden = false
                    self.libraryHost.isParkedInactive = !self.isThreeColumn
                    self.libraryDrawerView.alphaValue = 1
                    self.libraryDrawerView.layer?.opacity = 1
                    if !self.isThreeColumn {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self.libraryDrawerView.setFrameOrigin(NSPoint(x: self.parkedLibraryOriginX(width: self.libraryDrawerView.frame.width), y: 0))
                        CATransaction.commit()
                    }
                }
                if !switchedPane {
                    self.syncContentVisibility()
                    if self.contentDisplayLink == nil {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self.applyBackdropFrame(backdropFrame)
                        CATransaction.commit()
                        ScrollCursorLock.shared.setScrolling(false, key: lockKey, window: self.window)
                    }
                }
            }
        }

        if switchedPane {
            stopContentReflow()
            let wasLibraryParked = isThreeColumn && (
                libraryDrawerView.frame.minX < sidebarEndX - libraryTotalW - 1
                    || libraryDrawerView.frame.minX > bounds.width
            )
            let libraryStartFrame: NSRect? = wasLibraryParked
                ? NSRect(x: sidebarEndX - libraryTotalW, y: 0, width: libraryTotalW, height: H)
                : nil
            let barMovedBySidebar = abs(sidebarHost.frame.minX - sidebarFrame.minX) > 1
            animateSpringPosition(sidebarHost, toFrame: sidebarFrame, spec: .sidebar)
            animateSpringPosition(sidebarDivider, toFrame: sidebarDivFrame, spec: .sidebar)
            animateSpringPosition(libraryDrawerView, toFrame: libraryDrawerFrame, fromFrame: libraryStartFrame, spec: .library)
            animateSpringPosition(inspectorHost, toFrame: inspectorFrame, spec: .inspector)
            animateSpringPosition(toggleButtonHost, toFrame: toggleFrame, spec: .library)
            animateSpringPosition(actionsHost, toFrame: actionsFrame, spec: .inspector)
            animateSpringPosition(nowPlayingBarView, toFrame: barFrame, spec: barMovedBySidebar ? .sidebar : .inspector)
        } else {
            animateSpringPosition(toggleButtonHost, toFrame: toggleFrame, spec: .sidebar)
        }
        if switchedPane {
            if searchPillView.frame != searchFrame {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                applyFrame(searchPillView, searchFrame)
                CATransaction.commit()
            }
        }
        animateCompactNav(
            compactNavHost,
            toFrame: compactFrame,
            toAlpha: isSidebarVisible ? 0 : 1,
            toScale: isSidebarVisible ? 0.86 : 1.0,
            posSpec: switchedPane ? .library : .sidebar,
            fadeDuration: AppKitPanelMetrics.compactNavFadeDuration,
            fadeTiming: fadeTiming,
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        libraryHost.isHidden = false
        libraryDivider.isHidden = false
        libraryHost.alphaValue = 1
        libraryDivider.alphaValue = 1
        if libraryHost.frame != libraryFrame { libraryHost.frame = libraryFrame }
        if libraryDivider.frame != libraryDivFrame { libraryDivider.frame = libraryDivFrame }
        CATransaction.commit()

        nativeFadeGeneration &+= 1
        let fadeGen = nativeFadeGeneration
        if switchedPane {
            let activeNative = activeNativeView
            let showNative = activeNative != nil
            let activeTwo = activeNativeTwoColView
            setNativeInsets(barHeight: barH, dockClearance: NowPlayingBarView.barClearance(scale: s), uiScale: s)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if isThreeColumn {
                if !showNative {
                    applyFrame(threeColHost, threeColFrame)
                } else if let native = activeNative {
                    applyFrame(native, threeColFrame)
                }
            } else {
                if let nativeTwo = activeTwo {
                    applyFrame(nativeTwo, twoColFrame)
                } else {
                    applyFrame(twoColHost, twoColFrame)
                }
            }
            applyBackdropFrame(backdropFrame)
            CATransaction.commit()

            // Simultaneous pure-GPU crossfade over continuous backdropHost while libraryDrawerView
            // glides smoothly in/out from the left edge as one solid piece (no blank dip, no slide).
            let prevVisibleNative = allNativeDetailViews.first(where: { isContentHostActive($0) })
            let prevVisibleTwo = allNativeTwoColViews.first(where: { isContentHostActive($0) })
            let fallbackOutgoing: NSView = isThreeColumn ? (prevVisibleTwo ?? twoColHost) : (prevVisibleNative ?? threeColHost)
            let incoming: NSView = isThreeColumn ? (activeNative ?? threeColHost) : (activeTwo ?? twoColHost)
            let outgoing: NSView = lastDisplayedContentView.flatMap({ $0 !== incoming ? $0 : nil }) ?? fallbackOutgoing
            let outStartAlpha = currentHostOpacity(outgoing)
            let inStartAlpha = currentHostOpacity(incoming)

            for v in allContentHosts() { v.layer?.removeAnimation(forKey: "panelAlpha") }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for v in allContentHosts() where v !== outgoing && v !== incoming {
                setContentHostParked(v, parked: true)
            }
            outgoing.isHidden = false
            flushPendingRefresh(for: incoming)
            incoming.isHidden = false
            (outgoing as? ProfiledHostingView)?.isParkedInactive = true
            (incoming as? ProfiledHostingView)?.isParkedInactive = false
            outgoing.alphaValue = 0
            outgoing.layer?.opacity = 0
            incoming.alphaValue = 1
            incoming.layer?.opacity = 1

            lastDisplayedContentView = incoming
            fadingOutContentView = outgoing
            let duration = AppKitPanelMetrics.paneSwitchFadeDuration

            // Leave beginTime unset (0) and add inside the same CATransaction so cold first-launch
            // layout/display stalls never consume the crossfade duration before frame 1 renders.
            let outAnim = CABasicAnimation(keyPath: "opacity")
            outAnim.fromValue = outStartAlpha
            outAnim.toValue = Float(0)
            outAnim.duration = duration
            outAnim.timingFunction = fadeTiming
            outgoing.layer?.add(outAnim, forKey: "panelAlpha")

            let inAnim = CABasicAnimation(keyPath: "opacity")
            inAnim.fromValue = inStartAlpha
            inAnim.toValue = Float(1)
            inAnim.duration = duration
            inAnim.timingFunction = AppKitPanelMetrics.fadeInCurve
            incoming.layer?.add(inAnim, forKey: "panelAlpha")
            CATransaction.commit()

            let settleMs = Int((duration + 0.06) * 1000)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(settleMs))
                guard let self else { return }
                if self.animationGeneration == gen {
                    ScrollCursorLock.shared.setScrolling(false, key: lockKey, window: self.window)
                }
                guard self.animationGeneration == gen, self.nativeFadeGeneration == fadeGen else { return }
                self.fadingOutContentView = nil
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.setContentHostParked(outgoing, parked: true)
                self.syncContentVisibility()
                CATransaction.commit()
            }
        } else {
            setNativeInsets(barHeight: barH, dockClearance: NowPlayingBarView.barClearance(scale: s), uiScale: s)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            twoColHost.layer?.removeAnimation(forKey: "panelAlpha")
            threeColHost.layer?.removeAnimation(forKey: "panelAlpha")
            for v in allNativeTwoColViews {
                v.layer?.removeAnimation(forKey: "panelAlpha")
                v.alphaValue = 1
                v.layer?.opacity = 1
            }
            for v in allNativeDetailViews {
                v.layer?.removeAnimation(forKey: "panelAlpha")
                v.alphaValue = 1
                v.layer?.opacity = 1
            }
            twoColHost.alphaValue = 1
            twoColHost.layer?.opacity = 1
            threeColHost.alphaValue = 1
            threeColHost.layer?.opacity = 1
            syncContentVisibility()
            CATransaction.commit()

            reflowSidebarW = sidebarW
            reflowDivW = divW
            reflowInspTotalW = inspTotalW
            let closedPaneW = isThreeColumn
                ? max(120, W - sidebarEndX - libraryTotalW)
                : max(120, W - sidebarEndX)
            let closedBaseSearchW = (inspectorTier == .regular ? 226 : 268) * s
            let closedLeadingOccupied: CGFloat = isSidebarVisible ? 14 * s : ((isThreeColumn ? 0 : 80) + 218 * s)
            let closedSortExtra: CGFloat = isThreeColumn ? (compactTop ? 42 * s : 132 * s) : 0
            let closedActionsEst: CGFloat = isThreeColumn ? 196 * s : 118 * s
            reflowClosedSearchW = max(110 * s, min(closedBaseSearchW, closedPaneW - closedLeadingOccupied - closedSortExtra - closedActionsEst - 28 * s))
            let openBaseSearchW = max(260 * s, resolvedInspectorWidth() - 24 * s)
            let openActionsMin: CGFloat = (isThreeColumn ? 176 : 108) * s
            let openLeadingMin: CGFloat = isSidebarVisible ? 14 * s : ((isThreeColumn ? 0 : 80) + 218 * s)
            reflowOpenSearchW = max(120 * s, min(openBaseSearchW, W - openLeadingMin - openActionsMin - 24 * s))
            reflowSearchY = searchY
            reflowSearchH = searchH
            reflowTargetSidebarFrame = sidebarFrame
            reflowTargetSidebarDivFrame = sidebarDivFrame
            reflowTargetLibraryDrawerFrame = libraryDrawerFrame
            reflowTargetInspectorFrame = inspectorFrame
            reflowTargetBarFrame = barFrame
            reflowTargetToggleFrame = toggleFrame
            reflowTargetActionsFrame = actionsFrame
            reflowTargetSearchFrame = searchFrame

            startContentReflow(
                targetLeft: sidebarEndX,
                targetRight: W - inspVisibleW,
                targetBackdropFrame: backdropFrame,
                targetTwoColFrame: twoColFrame,
                targetThreeColFrame: threeColFrame,
                libraryTotalW: libraryTotalW,
                generation: gen,
            )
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
        fromFrame: NSRect? = nil,
        spec: AppKitPanelMetrics.SpringSpec,
    ) {
        guard let layer = view.layer else {
            view.frame = targetFrame
            return
        }
        let startPos: NSPoint
        if let fromFrame {
            layer.removeAnimation(forKey: "panelPos")
            layer.removeAnimation(forKey: "panelAlpha")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view.frame = fromFrame
            startPos = layer.position
            CATransaction.commit()
        } else {
            startPos = layer.presentation()?.position ?? layer.position
            layer.removeAnimation(forKey: "panelPos")
            layer.removeAnimation(forKey: "panelAlpha")
        }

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

/// Bench-only per-host layout() timing (enabled by PerfBenchRunner during measured phases).
@MainActor
enum HostLayoutProfiler {
    static var enabled = false
    private static var totals: [String: (count: Int, ms: Double, maxMs: Double)] = [:]

    static func reset() { totals.removeAll() }

    static func record(_ name: String, _ ms: Double) {
        var e = totals[name] ?? (0, 0, 0)
        e.count += 1
        e.ms += ms
        e.maxMs = max(e.maxMs, ms)
        totals[name] = e
    }

    static func summary() -> String {
        totals.sorted { $0.value.ms > $1.value.ms }
            .map { String(format: "%@:n=%d,sum=%.0f,max=%.1f", $0.key, $0.value.count, $0.value.ms, $0.value.maxMs) }
            .joined(separator: " ")
    }
}

class ProfiledHostingView: NSHostingView<AnyView> {
    var profileName = "host"
    var isParkedInactive = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isParkedInactive else { return nil }
        return super.hitTest(point)
    }

    override func accessibilityChildren() -> [Any]? {
        isParkedInactive ? [] : super.accessibilityChildren()
    }

    override func layout() {
        guard HostLayoutProfiler.enabled else {
            super.layout()
            return
        }
        let t0 = CACurrentMediaTime()
        super.layout()
        let ms = (CACurrentMediaTime() - t0) * 1000
        if ms >= 0.5 {
            HostLayoutProfiler.record(isHidden || isParkedInactive ? profileName + "(hidden)" : profileName, ms)
        }
    }
}

final class NonHitTestingHostingView: ProfiledHostingView {
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

final class NonHitTestingFlippedClipView: NSView {
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

final class TrailingPassThroughHostingView: ProfiledHostingView {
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
        layer?.masksToBounds = true
        layer?.addSublayer(lineLayer)
        updateAppearanceColors()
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
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        let prev = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
        CATransaction.setDisableActions(prev)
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
        var resolvedColor: CGColor = NSColor.separatorColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let sep = NSColor.separatorColor.usingColorSpace(.sRGB) ?? NSColor.separatorColor
            let color = active
                ? NSColor.labelColor.withAlphaComponent(0.28)
                : sep.withAlphaComponent(sep.alphaComponent * 0.65)
            resolvedColor = color.cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.backgroundColor = resolvedColor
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
    @State private var drawerWidth: CGFloat = 0

    var body: some View {
        let shown = displayedSection ?? activeSection
        ZStack {
            if mountedSections.contains(.playlists) {
                let isActive = shown == .playlists
                let isOutgoing = !isActive && outgoingSection == .playlists
                PlaylistsListView(isActive: isActive)
                    .frozenWhenInactive(isActive || isOutgoing)
                    .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                    .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
            if mountedSections.contains(.albums) {
                let isActive = shown == .albums
                let isOutgoing = !isActive && outgoingSection == .albums
                AlbumsListView(isActive: isActive)
                    .frozenWhenInactive(isActive || isOutgoing)
                    .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                    .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
            if mountedSections.contains(.artists) {
                let isActive = shown == .artists
                let isOutgoing = !isActive && outgoingSection == .artists
                ArtistsListView(isActive: isActive)
                    .frozenWhenInactive(isActive || isOutgoing)
                    .opacity(isActive ? incomingOpacity : (isOutgoing ? outgoingOpacity : 0))
                    .zIndex(isActive ? 2 : (isOutgoing ? 1 : 0))
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
        }
        .environment(\.libraryDrawerWidth, drawerWidth)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            if newWidth > 10, abs(newWidth - drawerWidth) > 0.5 {
                drawerWidth = newWidth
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
