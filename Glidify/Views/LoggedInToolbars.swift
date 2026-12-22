//
//  LoggedInToolbars.swift
//  Spotifly
//
//  Pure-SwiftUI Liquid Glass top bar confined to the detail/inspector pane so it never overlaps
//  the docked middle library column and animates context/history icons smoothly at native FPS.
//

import AppKit
import SwiftUI

enum TopBarPaneScope {
    case twoColumn
    case threeColumn
}

struct DetailTopBar: View {
    static let baseHeight: CGFloat = 44

    static func height(scale: CGFloat) -> CGFloat {
        (baseHeight * scale).rounded()
    }

    @Binding var searchText: String
    let leadingTrafficLightOffset: CGFloat
    let searchWidth: CGFloat
    var showSearchPill = true
    var showActionsPill = true
    var showCompactSidebarNav = true
    var paneScope: TopBarPaneScope?
    var animateSectionChanges = true
    var trailingSearchReservedWidth: CGFloat = 0
    var trailingActionsReservedWidth: CGFloat = 0
    var sidebarVisibleOverride: Bool?
    var inspectorPresentedOverride: Bool?
    var compactAlbumSort = false
    let onSubmitSearch: () -> Void

    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(WindowState.self) private var windowState
    @Environment(\.colorScheme) private var colorScheme

    private let scaleState = UIScaleState.shared

    private var effectiveSidebarVisible: Bool {
        sidebarVisibleOverride ?? windowState.isSidebarVisible
    }

    private var effectiveInspectorPresented: Bool {
        inspectorPresentedOverride ?? windowState.isInspectorPresented
    }

    private var showsQueueScrollButton: Bool {
        guard paneScope != .threeColumn else { return false }
        return navigationCoordinator.selectedNavigationItem == .queue
    }

    private var isAlbumsSection: Bool {
        guard paneScope != .twoColumn else { return false }
        return navigationCoordinator.selectedNavigationItem == .albums
    }

    private var isFilteringFavorites: Bool {
        guard paneScope != .threeColumn else { return false }
        return navigationCoordinator.selectedNavigationItem == .favorites
    }

    private var titleInfo: (id: String, text: Text)? {
        if paneScope == .twoColumn {
            return nil
        }
        if store.searchIsLoading || navigationCoordinator.displayedSearchQuery != nil {
            return nil
        }
        switch navigationCoordinator.selectedNavigationItem {
        case .playlists:
            if let playlistId = navigationCoordinator.selectedPlaylistId,
               let playlist = store.playlists[playlistId]
            {
                return ("playlist:\(playlistId):\(playlist.name)", Text(playlist.name))
            }
            return nil
        case .albums:
            if let albumId = navigationCoordinator.selectedAlbumId,
               let album = store.albums[albumId]
            {
                return ("album:\(albumId):\(album.name)", Text(album.name))
            }
            return nil
        case .artists:
            if let artistId = navigationCoordinator.selectedArtistId,
               let artist = store.artists[artistId]
            {
                return ("artist:\(artistId):\(artist.name)", Text(artist.name))
            }
            return nil
        case .startpage, .favorites, .queue, .speakers, .profile, .searchResults, .localFiles, nil:
            return nil
        }
    }

    var body: some View {
        let s = scaleState.scale
        let barHeight = Self.height(scale: s)
        let title = titleInfo
        let isSidebarVisible = effectiveSidebarVisible

        HStack(spacing: 10 * s) {
            HStack(spacing: 8 * s) {
                if showCompactSidebarNav {
                    CollapsingToolbarSlot(isVisible: !isSidebarVisible, width: 34 * s, height: 34 * s) {
                        Color.clear
                            .frame(width: 34 * s, height: 34 * s)
                    }

                    if !isSidebarVisible {
                        CompactSidebarTopBarNav(scale: s)
                            .transition(
                                .asymmetric(
                                    insertion: .move(edge: .leading)
                                        .combined(with: .scale(scale: 0.86, anchor: .leading))
                                        .combined(with: .opacity),
                                    removal: .move(edge: .leading)
                                        .combined(with: .scale(scale: 0.86, anchor: .leading))
                                        .combined(with: .opacity),
                                ),
                            )
                    }
                } else if !isSidebarVisible {
                    // Reserve space for the floating toggle button + CompactSidebarTopBarNav hosts.
                    Color.clear
                        .frame(width: 34 * s + 8 * s + CompactSidebarTopBarNav.width(scale: s), height: 1)
                        .allowsHitTesting(false)
                }

                CollapsingToolbarSlot(isVisible: showsQueueScrollButton, width: 34 * s, height: 34 * s, bleed: 6 * s) {
                    TopBarGlassCircleButton(title: "queue.scroll_to_current", systemImage: "scope", scale: s) {
                        NotificationCenter.default.post(name: .scrollToCurrentTrack, object: nil)
                    }
                }

                if isAlbumsSection {
                    AlbumSortPicker(scale: s, compact: compactAlbumSort)
                        .transition(.opacity)
                }

                if let title, !compactAlbumSort {
                    title.text
                        .font(.system(size: 14.5 * s, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .shadow(color: colorScheme == .dark ? .black.opacity(0.28) : .clear, radius: 3, x: 0, y: 1)
                        .id(title.id)
                        .transition(.opacity)
                }
            }
            .animation(animateSectionChanges ? .spring(response: 0.36, dampingFraction: 0.86) : nil, value: showCompactSidebarNav ? isSidebarVisible : false)
            .animation(animateSectionChanges ? .spring(response: 0.32, dampingFraction: 0.86) : nil, value: showsQueueScrollButton)
            .animation(animateSectionChanges ? .spring(response: 0.32, dampingFraction: 0.86) : nil, value: isAlbumsSection)
            .animation(animateSectionChanges ? .easeInOut(duration: 0.22) : nil, value: title?.id ?? "")

            Spacer(minLength: 10 * s)

            if showActionsPill {
                DetailTopBarActionsPill(scale: s, paneScope: paneScope, animateLayoutChanges: animateSectionChanges)
            } else {
                Color.clear
                    .frame(width: max(0, trailingActionsReservedWidth), height: 1)
                    .allowsHitTesting(false)
            }

            // Stays mounted across inspector toggles so ⌘F focus and in-progress queries persist.
            if showSearchPill {
                let isInspectorOpen = effectiveInspectorPresented
                TopBarSearchPill(
                    text: $searchText,
                    prompt: isFilteringFavorites
                        ? String(localized: "favorites.filter_prompt")
                        : String(localized: "search.prompt"),
                    scale: s,
                    onSubmit: onSubmitSearch,
                )
                .frame(width: searchWidth)
                .padding(.leading, isInspectorOpen ? 8 * s : 0)
                .animation(.spring(response: 0.34, dampingFraction: 0.88), value: isInspectorOpen)
            } else {
                Color.clear
                    .frame(width: max(0, trailingSearchReservedWidth), height: 1)
                    .allowsHitTesting(false)
            }
        }
        .padding(.leading, leadingTrafficLightOffset + 14 * s)
        .padding(.trailing, 12 * s)
        .padding(.top, 5 * s)
        .padding(.bottom, 5 * s)
        .frame(height: barHeight)
        .frame(maxWidth: .infinity)
        .background {
            WindowDragArea()
        }
    }
}

// MARK: - Compact Sidebar Items in Top Bar

struct CompactSidebarTopBarNav: View {
    static func width(scale: CGFloat) -> CGFloat {
        162 * scale
    }

    let scale: CGFloat

    @Environment(NavigationCoordinator.self) private var navigationCoordinator

    @State private var hoveredKey: String?

    private static let libraryItems: [NavigationItem] = [.startpage, .favorites, .playlists, .albums, .artists]

    private var selection: NavigationItem? {
        navigationCoordinator.selectedNavigationItem
    }

    var body: some View {
        HStack(spacing: 4 * scale) {
            ForEach(Self.libraryItems) { item in
                navButton(for: item)
            }
        }
        .padding(.horizontal, 8 * scale)
        .frame(height: 34 * scale)
        .glassEffect(.regular, in: .capsule)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: selection)
        .animation(.spring(response: 0.20, dampingFraction: 0.80), value: hoveredKey)
    }

    private func navButton(for item: NavigationItem) -> some View {
        let isSelected = selection == item
        let isHovered = hoveredKey == item.id

        return Button {
            navigationCoordinator.selectNavigationItem(item)
        } label: {
            Image(systemName: item.icon)
                .font(.system(size: 13 * scale, weight: isSelected ? .bold : .medium))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .opacity(isSelected ? 1.0 : (isHovered ? 0.92 : 0.62))
                .frame(width: 26 * scale, height: 26 * scale)
                .scaleEffect(isHovered ? 1.12 : (isSelected ? 1.05 : 1.0))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .help(item.title)
        .accessibilityLabel(item.title)
        .onHover { hovering in
            if hovering {
                hoveredKey = item.id
            } else if hoveredKey == item.id {
                hoveredKey = nil
            }
        }
    }
}

// MARK: - Window Drag Surface

/// Invisible hit-tested background region allowing native window dragging inside custom header bars.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context _: Context) -> DragNSView {
        DragNSView()
    }

    func updateNSView(_: DragNSView, context _: Context) {}

    final class DragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    }
}

// MARK: - Leading Controls

struct TopBarGlassCircleButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let scale: CGFloat
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13.5 * scale, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 34 * scale, height: 34 * scale)
                .glassEffect(.regular, in: .circle)
                .contentShape(.circle)
                .scaleEffect(isHovered ? 1.07 : 1.0)
                .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isHovered)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .contentShape(.circle)
        .help(title)
        .accessibilityLabel(title)
        .onHover { isHovered = $0 }
    }
}

private struct AlbumSortPicker: View {
    let scale: CGFloat
    var compact = false
    @Environment(AlbumService.self) private var albumService
    @State private var isHovered = false

    var body: some View {
        Menu {
            ForEach(AlbumSort.allCases, id: \.self) { sort in
                Button {
                    Task { try? await albumService.setSort(sort) }
                } label: {
                    if albumService.sort == sort {
                        Label(sort.title, systemImage: "checkmark")
                    } else {
                        Text(sort.title)
                    }
                }
            }
        } label: {
            HStack(spacing: compact ? 0 : 5 * scale) {
                Text(albumService.sort.title)
                    .font(.system(size: 12.5 * scale, weight: .medium))
                    .lineLimit(1)
                    .frame(maxWidth: compact ? 0 : nil, alignment: .leading)
                    .opacity(compact ? 0 : 1)
                    .clipped()
                Image(systemName: compact ? "arrow.up.arrow.down" : "chevron.up.chevron.down")
                    .font(.system(size: (compact ? 12 : 10) * scale, weight: .semibold))
                    .foregroundStyle(compact ? .primary : .secondary)
            }
            .padding(.horizontal, compact ? 0 : 11 * scale)
            .frame(minWidth: 34 * scale, minHeight: 34 * scale, maxHeight: 34 * scale)
            .glassEffect(.regular, in: .capsule)
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isHovered)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .focusable(false)
        .focusEffectDisabled()
        .fixedSize()
        .help("library.sort")
        .onHover { isHovered = $0 }
    }
}

// MARK: - Trailing Actions Pill

private struct ActionsLayoutState: Equatable {
    let showCreatePlaylist: Bool
    let showEntityActions: Bool
}

private enum TopBarEntityContext {
    case album(Album)
    case artist(Artist)
    case playlist(Playlist)
}

struct DetailTopBarActionsPill: View {
    let scale: CGFloat
    var paneScope: TopBarPaneScope?
    var animateLayoutChanges = true
    @Environment(AppStore.self) private var store
    @Environment(PlaylistService.self) private var playlistService
    @Environment(ArtistService.self) private var artistService
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(PlaybackViewModel.self) private var playbackViewModel

    @State private var showNewPlaylist = false
    @State private var isHoveringHome = false
    @State private var isHoveringShare = false
    @State private var isHoveringMore = false

    // Retained across exit animations so ShareLink and Menu never lose identity mid-transition.
    @State private var cachedShareURL = URL(string: "https://open.spotify.com")!
    @State private var cachedContext: TopBarEntityContext?
    @State private var cachedShowCreatePlaylist = false

    private var isThreeColItem: Bool {
        let item = navigationCoordinator.selectedNavigationItem
        return item == .albums || item == .artists || item == .playlists
    }

    private var showCreatePlaylist: Bool {
        if paneScope == .twoColumn { return false }
        if paneScope == .threeColumn && !isThreeColItem { return cachedShowCreatePlaylist }
        return navigationCoordinator.selectedNavigationItem == .playlists
    }

    private var resolvedContext: TopBarEntityContext? {
        if paneScope == .twoColumn { return nil }
        if paneScope == .threeColumn && !isThreeColItem { return cachedContext }
        return switch navigationCoordinator.selectedNavigationItem {
        case .albums:
            navigationCoordinator.selectedAlbumId
                .flatMap { store.albums[$0] }
                .map(TopBarEntityContext.album)
        case .artists:
            navigationCoordinator.selectedArtistId
                .flatMap { store.artists[$0] }
                .map(TopBarEntityContext.artist)
        case .playlists:
            navigationCoordinator.selectedPlaylistId
                .flatMap { store.playlists[$0] }
                .map(TopBarEntityContext.playlist)
        default:
            nil
        }
    }

    private var activeURI: String? {
        switch resolvedContext {
        case .album(let album): album.uri
        case .artist(let artist): artist.uri
        case .playlist(let playlist): playlist.uri
        case nil: nil
        }
    }

    private var resolvedShareURL: URL? {
        activeURI.flatMap { SpotifyURI.webURL($0).flatMap(URL.init(string:)) }
    }

    private var layoutState: ActionsLayoutState {
        ActionsLayoutState(
            showCreatePlaylist: showCreatePlaylist,
            showEntityActions: resolvedContext != nil,
        )
    }

    private var showsLeadingDivider: Bool {
        layoutState.showCreatePlaylist || layoutState.showEntityActions
    }

    private var isOnStartpage: Bool {
        navigationCoordinator.selectedNavigationItem == .startpage
    }

    var body: some View {
        let dialogOpen = GlidifyDialogCenter.shared.current != nil || showNewPlaylist
        HStack(spacing: 0) {
            CollapsingToolbarSlot(isVisible: layoutState.showCreatePlaylist, width: 30 * scale, height: 28 * scale, bleed: 6 * scale) {
                TopBarPillIconButton(
                    title: "playlist.new.title",
                    systemImage: "plus",
                    scale: scale,
                    resetHoverToken: dialogOpen,
                ) {
                    showNewPlaylist = true
                }
            }

            CollapsingToolbarSlot(isVisible: resolvedShareURL != nil, width: 30 * scale, height: 28 * scale, bleed: 6 * scale) {
                ShareLink(item: cachedShareURL) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 13 * scale, weight: .semibold))
                        .frame(width: 28 * scale, height: 28 * scale)
                        .background(
                            Circle()
                                .fill(Color.primary.opacity(isHoveringShare ? 0.12 : 0)),
                        )
                        .scaleEffect(isHoveringShare ? 1.06 : 1.0)
                        .animation(.easeOut(duration: 0.18), value: isHoveringShare)
                }
                .buttonStyle(.plain)
                .help("action.share")
                .accessibilityLabel("action.share")
                .onHover { isHoveringShare = $0 }
            }

            CollapsingToolbarSlot(isVisible: layoutState.showEntityActions, width: 30 * scale, height: 28 * scale, bleed: 6 * scale) {
                Menu {
                    if let context = resolvedContext ?? cachedContext {
                        moreMenuContent(for: context)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13 * scale, weight: .semibold))
                        .frame(width: 28 * scale, height: 28 * scale)
                        .background(
                            Circle()
                                .fill(Color.primary.opacity(isHoveringMore ? 0.12 : 0)),
                        )
                        .scaleEffect(isHoveringMore ? 1.06 : 1.0)
                        .animation(.easeOut(duration: 0.18), value: isHoveringMore)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help("action.more")
                .accessibilityLabel("action.more")
                .onHover { isHoveringMore = $0 }
            }

            CollapsingToolbarSlot(isVisible: showsLeadingDivider, width: 11 * scale, height: 28 * scale, bleed: 0) {
                Rectangle()
                    .fill(Color.primary.opacity(0.22))
                    .frame(width: 1, height: 14 * scale)
            }

            NavigationHistoryToolbarControl(scale: scale)

            Button {
                navigationCoordinator.selectNavigationItem(.startpage)
            } label: {
                ZStack {
                    Image(systemName: "house")
                        .opacity(isOnStartpage ? 0 : 1)
                    Image(systemName: "house.fill")
                        .opacity(isOnStartpage ? 1 : 0)
                }
                .font(.system(size: 13 * scale, weight: .semibold))
                .animation(.easeInOut(duration: 0.18), value: isOnStartpage)
                .frame(width: 28 * scale, height: 28 * scale)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(isHoveringHome && !isOnStartpage ? 0.12 : 0)),
                )
                .scaleEffect(isHoveringHome && !isOnStartpage ? 1.08 : 1.0)
                .animation(.easeOut(duration: 0.18), value: isHoveringHome)
            }
            .buttonStyle(.plain)
            .help("nav.startpage")
            .accessibilityLabel("nav.startpage")
            .disabled(isOnStartpage)
            .opacity(isOnStartpage ? 0.50 : 1.0)
            .onHover { isHoveringHome = $0 }
            .padding(.leading, 2 * scale)
        }
        .padding(.horizontal, 6 * scale)
        .frame(height: 34 * scale)
        .background {
            // Keep Liquid Glass in a sibling background layer so macOS 27 SDFLayer never offsets
            // trailing icons (e.g. Home) to the capsule's left edge during width collapse animations.
            Capsule()
                .fill(.clear)
                .glassEffect(.regular, in: .capsule)
        }
        .animation(animateLayoutChanges ? .spring(response: 0.34, dampingFraction: 0.86) : nil, value: layoutState)
        .onAppear {
            if let url = resolvedShareURL { cachedShareURL = url }
            if let ctx = resolvedContext { cachedContext = ctx }
            if paneScope != .twoColumn && isThreeColItem {
                cachedShowCreatePlaylist = navigationCoordinator.selectedNavigationItem == .playlists
            }
        }
        .onChange(of: resolvedShareURL) { _, newURL in
            if let newURL { cachedShareURL = newURL }
        }
        .onChange(of: activeURI) { _, _ in
            if let ctx = resolvedContext { cachedContext = ctx }
        }
        .onChange(of: navigationCoordinator.selectedNavigationItem) { _, item in
            if paneScope != .twoColumn && (item == .albums || item == .artists || item == .playlists) {
                cachedShowCreatePlaylist = item == .playlists
            }
        }
        .onChange(of: dialogOpen) { _, _ in
            isHoveringShare = false
            isHoveringMore = false
            isHoveringHome = false
        }
        .newPlaylistPrompt(isPresented: $showNewPlaylist, trackId: nil, onAdded: {}) { created in
            navigationCoordinator.selectPlaylist(created.id)
        }
    }

    @ViewBuilder
    private func moreMenuContent(for context: TopBarEntityContext) -> some View {
        let uri: String = switch context {
        case .album(let album): album.uri
        case .artist(let artist): artist.uri
        case .playlist(let playlist): playlist.uri
        }
        let canQueue: Bool = switch context {
        case .artist: false
        case .album, .playlist: true
        }

        Button("action.play", systemImage: "play.fill") {
            Task { await playbackViewModel.play(uri: uri) }
        }

        if canQueue {
            Button("track.menu.play_next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                Task { await playbackViewModel.addToQueue(uri: uri) }
            }
        }

        switch context {
        case .album(let album):
            Menu {
                PlaylistSubmenuContent(store: store, playlistService: playlistService) { playlistId in
                    addTracks(album.trackIds, toPlaylist: playlistId)
                }
            } label: {
                Label("track.menu.add_to_playlist", systemImage: "music.note.list")
            }
            .disabled(album.trackIds.isEmpty)

            Divider()

            if let artistId = album.artistId {
                Button("track.menu.go_to_artist", systemImage: "person") {
                    navigationCoordinator.navigateToArtistSection(artistId: artistId)
                }
            }

        case .artist(let artist):
            if store.userArtistIds.contains(artist.id) {
                Button("artist.menu.unfollow", systemImage: "person.badge.minus") {
                    NotificationCenter.default.post(name: .showArtistUnfollowConfirmation, object: artist.id)
                }
            } else {
                Button("artist.menu.follow", systemImage: "person.badge.plus") {
                    Task { try? await artistService.followArtist(artistId: artist.id) }
                }
            }

        case .playlist(let playlist):
            Divider()

            if playlist.ownerId == store.userId {
                Button("playlist.menu.edit_details", systemImage: "pencil") {
                    NotificationCenter.default.post(name: .showPlaylistEditDetails, object: playlist.id)
                }
                Button("playlist.menu.choose_cover", systemImage: "photo") {
                    NotificationCenter.default.post(name: .showPlaylistCoverPicker, object: playlist.id)
                }
                Button("playlist.menu.remove_cover") {
                    NotificationCenter.default.post(name: .showPlaylistRemoveCoverConfirmation, object: playlist.id)
                }
                Button("playlist.menu.delete", systemImage: "trash", role: .destructive) {
                    NotificationCenter.default.post(name: .showPlaylistDeleteConfirmation, object: playlist.id)
                }
            } else if store.userPlaylistIds.contains(playlist.id) {
                Button("playlist.menu.unfollow", systemImage: "minus.circle") {
                    NotificationCenter.default.post(name: .showPlaylistUnfollowConfirmation, object: playlist.id)
                }
            } else {
                Button("playlist.menu.follow", systemImage: "plus.circle") {
                    Task { try? await playlistService.followPlaylist(playlistId: playlist.id) }
                }
            }
        }

        Divider()

        Button("action.copy_link", systemImage: "link") {
            if let link = SpotifyURI.webURL(uri) {
                NSPasteboard.copy(link)
            }
        }
    }

    private func addTracks(_ trackIds: [String], toPlaylist playlistId: String) {
        Task {
            do {
                try await playlistService.addTracksToPlaylist(playlistId: playlistId, trackIds: trackIds)
            } catch {
                playbackViewModel.errorMessage = String(localized: "error.add_to_playlist \(error.localizedDescription)")
            }
        }
    }
}

private struct CollapsingToolbarSlot<Content: View>: View {
    let isVisible: Bool
    let width: CGFloat
    let height: CGFloat
    var bleed: CGFloat = 6
    @ViewBuilder var content: () -> Content

    var body: some View {
        // Reserve bleed around the clipped collapse box (cancelled by negative layout padding)
        // so hover circles and Liquid Glass rims never clip flat on top/bottom/sides.
        content()
            .frame(width: width, height: height)
            .padding(bleed)
            .scaleEffect(isVisible ? 1.0 : 0.68)
            .opacity(isVisible ? 1.0 : 0.0)
            .frame(width: isVisible ? width + bleed * 2 : 0, height: height + bleed * 2)
            .clipped()
            .padding(.horizontal, isVisible ? -bleed : 0)
            .padding(.vertical, -bleed)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
    }
}

private struct TopBarPillIconButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let scale: CGFloat
    var resetHoverToken = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button {
            isHovered = false
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 13 * scale, weight: .semibold))
                .frame(width: 28 * scale, height: 28 * scale)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(isHovered ? 0.12 : 0)),
                )
                .scaleEffect(isHovered ? 1.06 : 1.0)
                .animation(.easeOut(duration: 0.18), value: isHovered)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .help(title)
        .accessibilityLabel(title)
        .onHover { isHovered = $0 && !resetHoverToken }
        .onChange(of: resetHoverToken) { _, _ in
            isHovered = false
        }
    }
}

private struct NavigationHistoryToolbarControl: View {
    let scale: CGFloat
    @Environment(NavigationCoordinator.self) private var navigationCoordinator

    @State private var isHoveringBack = false
    @State private var isHoveringForward = false

    private var hideSeparator: Bool {
        (isHoveringBack && navigationCoordinator.canNavigateBackward)
            || (isHoveringForward && navigationCoordinator.canNavigateForward)
    }

    var body: some View {
        HStack(spacing: 1) {
            Button {
                navigationCoordinator.navigateBackward()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13 * scale, weight: .semibold))
                    .frame(width: 28 * scale, height: 28 * scale)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(isHoveringBack && navigationCoordinator.canNavigateBackward ? 0.12 : 0)),
                    )
                    .scaleEffect(isHoveringBack && navigationCoordinator.canNavigateBackward ? 1.08 : 1.0)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .focusEffectDisabled()
            .help(navigationCoordinator.backNavigationTitle.map { "nav.back_to \($0)" } ?? "nav.back")
            .disabled(!navigationCoordinator.canNavigateBackward)
            .opacity(navigationCoordinator.canNavigateBackward ? 1.0 : 0.42)
            .onHover { isHoveringBack = $0 }
            .animation(.easeOut(duration: 0.18), value: isHoveringBack)

            Rectangle()
                .fill(Color.primary)
                .frame(width: 1, height: 13 * scale)
                .opacity(hideSeparator ? 0 : 0.24)
                .animation(.easeInOut(duration: 0.22), value: hideSeparator)

            Button {
                navigationCoordinator.navigateForward()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13 * scale, weight: .semibold))
                    .frame(width: 28 * scale, height: 28 * scale)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(isHoveringForward && navigationCoordinator.canNavigateForward ? 0.12 : 0)),
                    )
                    .scaleEffect(isHoveringForward && navigationCoordinator.canNavigateForward ? 1.08 : 1.0)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .focusEffectDisabled()
            .help(navigationCoordinator.forwardNavigationTitle.map { "nav.forward_to \($0)" } ?? "nav.forward")
            .disabled(!navigationCoordinator.canNavigateForward)
            .opacity(navigationCoordinator.canNavigateForward ? 1.0 : 0.42)
            .onHover { isHoveringForward = $0 }
            .animation(.easeOut(duration: 0.18), value: isHoveringForward)
        }
    }
}

// MARK: - Search Capsule

/// Smooth Liquid Glass search capsule backed by `GlidifyToolbarSearchTextField` so ⌘F
/// (`focusToolbarSearchField`) and click-outside resignation (`endSearchEditing`) work natively
/// without AppKit `NSSearchFieldCell` icon/placeholder overlap or focus-snap glitches.
struct TopBarSearchPill: View {
    @Binding var text: String
    let prompt: String
    let scale: CGFloat
    var isGlobalToolbar = true
    let onSubmit: () -> Void

    @State private var isHovered = false
    @State private var isFocused = false
    @State private var localFocusToken = 0

    var body: some View {
        HStack(spacing: 7 * scale) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13 * scale, weight: .medium))
                .foregroundStyle(isFocused ? Color.primary.opacity(0.68) : Color.secondary)
                .scaleEffect(isFocused ? 1.04 : 1.0)

            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(prompt)
                        .font(.system(size: 13 * scale))
                        .foregroundStyle(.secondary.opacity(isFocused ? 0.50 : 0.78))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .allowsHitTesting(false)
                        .offset(x: isFocused ? 2 * scale : 0)
                        .transition(.opacity.combined(with: .offset(x: 4)))
                }

                SearchTextFieldRepresentable(
                    text: $text,
                    isFocused: $isFocused,
                    fontSize: 13 * scale,
                    isGlobalToolbar: isGlobalToolbar,
                    focusToken: localFocusToken,
                    onSubmit: onSubmit,
                )
                .frame(height: 20 * scale)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !text.isEmpty {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        text = ""
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13 * scale))
                        .foregroundStyle(.secondary)
                        .frame(width: 18 * scale, height: 18 * scale)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.72)))
            }
        }
        .padding(.horizontal, 11 * scale)
        .frame(height: 34 * scale)
        .tint(Color.primary)
        .contentShape(.capsule)
        .background {
            // Keep Liquid Glass in a sibling background layer so macOS 27 SDFLayer never offsets
            // icons or text during width changes.
            Capsule()
                .fill(.clear)
                .glassEffect(.regular, in: .capsule)
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(isFocused ? 0.22 : (isHovered ? 0.10 : 0.0)), lineWidth: 1)
        }
        .scaleEffect(isFocused ? 1.018 : (isHovered ? 1.008 : 1.0))
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: isFocused)
        .animation(.easeOut(duration: 0.18), value: isHovered)
        .animation(.easeOut(duration: 0.16), value: text.isEmpty)
        .onHover { isHovered = $0 }
        .onTapGesture {
            if isGlobalToolbar {
                focusToolbarSearchField()
            } else {
                localFocusToken &+= 1
            }
        }
    }
}

private struct SearchTextFieldRepresentable: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let fontSize: CGFloat
    let isGlobalToolbar: Bool
    let focusToken: Int
    let onSubmit: () -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchTextFieldRepresentable
        var lastFocusToken = 0

        init(_ parent: SearchTextFieldRepresentable) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            if let field = obj.object as? NSTextField,
               let editor = field.currentEditor() as? NSTextView
            {
                editor.insertionPointColor = NSColor.labelColor
            }
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = true
            }
        }

        func controlTextDidEndEditing(_: Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = false
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let trimmed = parent.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parent.onSubmit()
                }
                return true
            }
                if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                    if !parent.text.isEmpty {
                        withAnimation(.easeOut(duration: 0.16)) {
                            parent.text = ""
                        }
                    } else {
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        parent.isFocused = false
                    }
                    return true
                }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> GlidifyBaseSearchTextField {
        let field: GlidifyBaseSearchTextField = isGlobalToolbar ? GlidifyToolbarSearchTextField() : GlidifyLocalSearchTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingHead
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: fontSize)
        field.textColor = .labelColor
        field.delegate = context.coordinator
        field.onFocusChange = { [weak coordinator = context.coordinator] focused in
            DispatchQueue.main.async {
                guard let coordinator else { return }
                if coordinator.parent.isFocused != focused {
                    coordinator.parent.isFocused = focused
                }
            }
        }
        return field
    }

    func updateNSView(_ field: GlidifyBaseSearchTextField, context: Context) {
        context.coordinator.parent = self
        field.onFocusChange = { [weak coordinator = context.coordinator] focused in
            DispatchQueue.main.async {
                guard let coordinator else { return }
                if coordinator.parent.isFocused != focused {
                    coordinator.parent.isFocused = focused
                }
            }
        }
        if abs((field.font?.pointSize ?? 13) - fontSize) > 0.25 {
            field.font = .systemFont(ofSize: fontSize)
        }
        if field.stringValue != text {
            field.stringValue = text
        }
        if !isGlobalToolbar, focusToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
            }
        }
        let currentlyFocused = (field.window?.firstResponder as? NSText)?.delegate === field
        if currentlyFocused, let editor = field.currentEditor() as? NSTextView {
            editor.insertionPointColor = .labelColor
        }
        if isFocused != currentlyFocused {
            DispatchQueue.main.async {
                self.isFocused = currentlyFocused
            }
        }
    }
}
