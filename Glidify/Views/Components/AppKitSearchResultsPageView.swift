//
//  AppKitSearchResultsPageView.swift
//  Glidify
//
//  Native AppKit Search results document (TrackNSTableView + LiquidGlassMenu +
//  horizontal shelves / wrapping grids) hosted inside SearchResultsView's ScrollView.
//

import AppKit
import QuartzCore
import SwiftUI

struct AppKitSearchResultsBridge: NSViewRepresentable {
    let query: String
    let scope: SearchKind?
    let tracks: [Track]
    let artists: [Artist]
    let albums: [Album]
    let playlists: [Playlist]
    let currentRowId: String?
    let playingUri: String?
    let isPlaybackActive: Bool
    let favoriteTrackIds: Set<String>
    let uiScale: CGFloat
    let accentOption: AccentColorOption
    let colorScheme: ColorScheme
    let store: AppStore
    let trackService: TrackService
    let playlistService: PlaylistService
    let playbackViewModel: PlaybackViewModel
    let navigationCoordinator: NavigationCoordinator
    let onNewPlaylist: (String) -> Void

    final class Coordinator {
        var lastHeight: CGFloat = 0
        var lastWidth: CGFloat = 0
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> AppKitSearchResultsDocumentView {
        AppKitSearchResultsDocumentView(
            store: store,
            trackService: trackService,
            playlistService: playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            onNewPlaylist: onNewPlaylist,
        )
    }

    func updateNSView(_ nsView: AppKitSearchResultsDocumentView, context _: Context) {
        nsView.onNewPlaylist = onNewPlaylist
        nsView.configure(
            query: query,
            scope: scope,
            tracks: tracks,
            artists: artists,
            albums: albums,
            playlists: playlists,
            currentRowId: currentRowId,
            playingUri: playingUri,
            isPlaybackActive: isPlaybackActive,
            favoriteTrackIds: favoriteTrackIds,
            uiScale: uiScale,
            accentOption: accentOption,
            colorScheme: colorScheme,
        )
        DispatchQueue.main.async { [weak nsView] in
            nsView?.syncEnclosingScrollViewIfNeeded()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AppKitSearchResultsDocumentView, context: Context) -> CGSize? {
        let propW = max(20, proposal.width ?? nsView.bounds.width)
        let svW = nsView.enclosingScrollView?.contentView.bounds.width ?? 0
        let isSpeculative = svW > 20 && abs(propW - svW) > 0.5
        if isSpeculative, context.coordinator.lastHeight > 1 {
            return CGSize(width: propW, height: context.coordinator.lastHeight)
        }
        let targetW = svW > 20 ? svW : propW
        let h = max(1, nsView.layoutDocumentForWidth(targetW))
        context.coordinator.lastWidth = targetW
        context.coordinator.lastHeight = h
        return CGSize(width: propW, height: h)
    }
}

// MARK: - Native Document View

@MainActor
final class AppKitSearchResultsDocumentView: NSView {
    struct CardItem: Equatable {
        enum Kind: Equatable {
            case artist
            case album
            case playlist
        }

        let id: String
        let kind: Kind
        let title: String
        let subtitle: String
        let images: ImageSet
        let uri: String
    }

    private let store: AppStore
    private let trackService: TrackService
    private let playlistService: PlaylistService
    private let playbackViewModel: PlaybackViewModel
    private let navigationCoordinator: NavigationCoordinator
    var onNewPlaylist: ((String) -> Void)?

    private let tracksHeader = AppKitSectionHeaderView(title: SearchKind.tracks.title)
    private let tableView = TrackNSTableView()
    private var tableCoordinator: AppKitTrackTableRepresentable.Coordinator?

    private let artistsHeader = AppKitSectionHeaderView(title: SearchKind.artists.title)
    private let artistsShelf = AppKitSearchCardShelfView()
    private let artistsGrid = AppKitSearchCardGridView()

    private let albumsHeader = AppKitSectionHeaderView(title: SearchKind.albums.title)
    private let albumsShelf = AppKitSearchCardShelfView()
    private let albumsGrid = AppKitSearchCardGridView()

    private let playlistsHeader = AppKitSectionHeaderView(title: SearchKind.playlists.title)
    private let playlistsShelf = AppKitSearchCardShelfView()
    private let playlistsGrid = AppKitSearchCardGridView()
    private weak var observedScrollView: NSScrollView?

    private var currentQuery: String = ""
    private var currentScope: SearchKind?
    private var rows: [TrackTableRow] = []
    private var rowsRevision = 0
    private var artistItems: [CardItem] = []
    private var albumItems: [CardItem] = []
    private var playlistItems: [CardItem] = []
    private var lastLayoutKey = ""
    private var lastAppearanceDark: Bool?
    private var lastScale: CGFloat = 1.0
    private var uiScale: CGFloat = 1.0
    private var lastTransitionToken = ""
    private var pendingRevealAnimation = false
    private var pendingExtraTrackStartIndex: Int?
    private var scopeAnimToken: UInt64 = 0
    private var exitingRowsSnapshotView: NSImageView?
    private var lastNonTrackSectionsY: CGFloat = 0

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    init(
        store: AppStore,
        trackService: TrackService,
        playlistService: PlaylistService,
        playbackViewModel: PlaybackViewModel,
        navigationCoordinator: NavigationCoordinator,
        onNewPlaylist: @escaping (String) -> Void,
    ) {
        self.store = store
        self.trackService = trackService
        self.playlistService = playlistService
        self.playbackViewModel = playbackViewModel
        self.navigationCoordinator = navigationCoordinator
        self.onNewPlaylist = onNewPlaylist
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        configureAppKitTrackTableView(tableView)
        tableView.layer?.masksToBounds = false

        let dummyRep = makeRepresentable(
            rows: [],
            rowsRevision: 0,
            currentRowId: nil,
            playingUri: nil,
            isPlaybackActive: false,
            favoriteTrackIds: [],
            accentOption: AccentColorState.shared.option,
            colorScheme: .dark,
        )
        let coord = AppKitTrackTableRepresentable.Coordinator(parent: dummyRep)
        coord.tableView = tableView
        tableCoordinator = coord
        tableView.delegate = coord
        tableView.dataSource = coord
        tableView.target = coord
        tableView.action = #selector(AppKitTrackTableRepresentable.Coordinator.handleSingleClick)
        tableView.doubleAction = #selector(AppKitTrackTableRepresentable.Coordinator.handleDoubleClick)
        tableView.coordinator = coord

        for view: NSView in [
            artistsHeader, artistsShelf, artistsGrid,
            albumsHeader, albumsShelf, albumsGrid,
            playlistsHeader, playlistsShelf, playlistsGrid,
            tracksHeader, tableView,
        ] {
            addSubview(view)
        }

        let handleSelect: (CardItem) -> Void = { [weak self] item in
            self?.open(card: item)
        }
        let handleMenu: (CardItem, NSPoint, NSView) -> Void = { [weak self] item, screenPoint, _ in
            self?.presentCardMenu(for: item, at: screenPoint)
        }
        for shelf in [artistsShelf, albumsShelf, playlistsShelf] {
            shelf.onSelect = handleSelect
            shelf.onContextMenu = handleMenu
        }
        for grid in [artistsGrid, albumsGrid, playlistsGrid] {
            grid.onSelect = handleSelect
            grid.onContextMenu = handleMenu
        }
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if pendingRevealAnimation {
                pendingRevealAnimation = false
                if bounds.width > 20 {
                    _ = layoutDocumentForWidth(bounds.width)
                }
                animateSectionReveal()
            } else if let startIdx = pendingExtraTrackStartIndex {
                pendingExtraTrackStartIndex = nil
                animateExtraTrackRows(from: startIdx)
            }
            DispatchQueue.main.async { [weak self] in
                self?.syncEnclosingScrollViewIfNeeded()
            }
        }
    }

    func syncEnclosingScrollViewIfNeeded() {
        guard let enc = enclosingScrollView, enc !== observedScrollView else { return }
        observedScrollView = enc
        tableCoordinator?.attachScrollObservers(to: enc)
    }

    func configure(
        query: String,
        scope: SearchKind?,
        tracks: [Track],
        artists: [Artist],
        albums: [Album],
        playlists: [Playlist],
        currentRowId: String?,
        playingUri: String?,
        isPlaybackActive: Bool,
        favoriteTrackIds: Set<String>,
        uiScale: CGFloat,
        accentOption: AccentColorOption,
        colorScheme: ColorScheme,
    ) {
        let oldScope = currentScope
        let oldArtistItems = artistItems
        let oldAlbumItems = albumItems
        let oldPlaylistItems = playlistItems
        let isDark = colorScheme == .dark
        let scaleChanged = abs(lastScale - uiScale) > 0.001
        let appearanceChanged = (lastAppearanceDark != isDark)
        let scopeChanged = (oldScope != scope)
        let queryChanged = (currentQuery != query)
        self.uiScale = uiScale
        lastScale = uiScale
        lastAppearanceDark = isDark
        currentQuery = query
        currentScope = scope

        let isAllToTracks = !queryChanged && oldScope == nil && scope == .tracks && !oldRowCountZero(rows)
        let isTracksToAll = !queryChanged && oldScope == .tracks && scope == nil && !oldRowCountZero(rows)
        let oldRows = rows
        let oldRowCount = oldRows.count
        let newRows = tracks.enumerated().map { idx, track in
            TrackTableRow(id: track.id, number: idx + 1, track: track)
        }
        let newRev = Self.computeRowsRevision(rows: newRows)
        let rowsChanged = newRev != rowsRevision

        // Snapshot departing extra track rows (`5+`) right before shrinking the table on Songs → All
        // so they fade out smoothly while Artists/Albums/Playlists fade in underneath them.
        if isTracksToAll, oldRowCount > newRows.count, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window != nil {
            captureExitingExtraRowsSnapshot(from: newRows.count, to: oldRowCount)
        }

        rows = newRows
        rowsRevision = newRev

        let newArtists = artists.map {
            CardItem(id: $0.id, kind: .artist, title: $0.name, subtitle: "", images: $0.images, uri: $0.uri)
        }
        let newAlbums = albums.map {
            CardItem(id: $0.id, kind: .album, title: $0.name, subtitle: $0.artistName, images: $0.images, uri: $0.uri)
        }
        let newPlaylists = playlists.map {
            CardItem(
                id: $0.id,
                kind: .playlist,
                title: $0.name,
                subtitle: localizedTextString("metadata.by_owner", $0.ownerName),
                images: $0.images,
                uri: $0.uri,
            )
        }

        let artistsChanged = newArtists != oldArtistItems || scopeChanged || scaleChanged || appearanceChanged
        let albumsChanged = newAlbums != oldAlbumItems || scopeChanged || scaleChanged || appearanceChanged
        let playlistsChanged = newPlaylists != oldPlaylistItems || scopeChanged || scaleChanged || appearanceChanged
        artistItems = newArtists
        albumItems = newAlbums
        playlistItems = newPlaylists

        tracksHeader.setScale(uiScale)
        artistsHeader.setScale(uiScale)
        albumsHeader.setScale(uiScale)
        playlistsHeader.setScale(uiScale)

        let showTracks = !rows.isEmpty
        let showArtists = !artistItems.isEmpty
        let showAlbums = !albumItems.isEmpty
        let showPlaylists = !playlistItems.isEmpty
        let isOverview = (scope == nil)

        tracksHeader.isHidden = !showTracks
        tableView.isHidden = !showTracks

        if isAllToTracks && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window != nil {
            scopeAnimToken &+= 1
            let token = scopeAnimToken
            removeExitingSnapshot()
            let fadingOut: [NSView] = [artistsHeader, artistsShelf, albumsHeader, albumsShelf, playlistsHeader, playlistsShelf]
                .filter { !$0.isHidden }
            if !fadingOut.isEmpty {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    for v in fadingOut {
                        v.animator().alphaValue = 0.0
                    }
                } completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.scopeAnimToken == token else { return }
                        for v in fadingOut {
                            v.isHidden = true
                            v.alphaValue = 1.0
                        }
                    }
                }
            }
            artistsGrid.isHidden = true
            albumsGrid.isHidden = true
            playlistsGrid.isHidden = true
        } else {
            scopeAnimToken &+= 1
            for v: NSView in [artistsHeader, artistsShelf, artistsGrid, albumsHeader, albumsShelf, albumsGrid, playlistsHeader, playlistsShelf, playlistsGrid] {
                v.alphaValue = 1.0
            }
            artistsHeader.isHidden = !showArtists
            artistsShelf.isHidden = !(showArtists && isOverview)
            artistsGrid.isHidden = !(showArtists && !isOverview)

            albumsHeader.isHidden = !showAlbums
            albumsShelf.isHidden = !(showAlbums && isOverview)
            albumsGrid.isHidden = !(showAlbums && !isOverview)

            playlistsHeader.isHidden = !showPlaylists
            playlistsShelf.isHidden = !(showPlaylists && isOverview)
            playlistsGrid.isHidden = !(showPlaylists && !isOverview)
        }

        if let coord = tableCoordinator {
            let oldParent = coord.parent
            let rep = makeRepresentable(
                rows: rows,
                rowsRevision: rowsRevision,
                currentRowId: currentRowId,
                playingUri: playingUri,
                isPlaybackActive: isPlaybackActive,
                favoriteTrackIds: favoriteTrackIds,
                accentOption: accentOption,
                colorScheme: colorScheme,
            )
            let contextKey = "search#\(query)"
            let contextChanged = coord.lastContextKey != contextKey
            coord.lastContextKey = contextKey
            coord.parent = rep

            if rowsChanged || contextChanged {
                if contextChanged {
                    coord.selectedRowId = nil
                    coord.clearHover()
                }
                let sharedPrefixCount = min(oldRowCount, rows.count)
                let samePrefix = !contextChanged
                    && sharedPrefixCount > 0
                    && tableView.numberOfRows == oldRowCount
                    && (0 ..< sharedPrefixCount).allSatisfy { oldRows[$0].id == rows[$0].id }
                if samePrefix {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    tableView.beginUpdates()
                    if rows.count > oldRowCount {
                        tableView.insertRows(at: IndexSet(oldRowCount ..< rows.count), withAnimation: [])
                    } else if oldRowCount > rows.count {
                        tableView.removeRows(at: IndexSet(rows.count ..< oldRowCount), withAnimation: [])
                    }
                    tableView.endUpdates()
                    CATransaction.commit()
                    if oldParent.accentOption != accentOption
                        || oldParent.colorScheme != colorScheme
                        || oldParent.favoriteTrackIds != favoriteTrackIds
                        || scaleChanged
                    {
                        coord.reconfigureVisibleRows(reloadArtwork: false)
                    } else if oldParent.playingUri != playingUri || oldParent.isPlaybackActive != isPlaybackActive || oldParent.currentRowId != currentRowId {
                        coord.updatePlayingVisibleRows(oldCurrentRowId: oldParent.currentRowId, oldPlayingUri: oldParent.playingUri)
                    }
                } else {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    tableView.reloadData()
                    CATransaction.commit()
                }
            } else if oldParent.accentOption != accentOption
                || oldParent.colorScheme != colorScheme
                || oldParent.favoriteTrackIds != favoriteTrackIds
                || scaleChanged
            {
                coord.reconfigureVisibleRows(reloadArtwork: false)
            } else if oldParent.playingUri != playingUri || oldParent.isPlaybackActive != isPlaybackActive || oldParent.currentRowId != currentRowId {
                coord.updatePlayingVisibleRows(oldCurrentRowId: oldParent.currentRowId, oldPlayingUri: oldParent.playingUri)
            }
        }

        if queryChanged {
            artistsShelf.resetScroll()
            albumsShelf.resetScroll()
            playlistsShelf.resetScroll()
        }

        if artistsChanged && showArtists {
            if isOverview {
                artistsShelf.configure(items: artistItems, cardSize: 120, circular: true, scale: uiScale, isDark: isDark)
            } else {
                artistsGrid.configure(items: artistItems, circular: true, scale: uiScale, isDark: isDark)
            }
        }
        if albumsChanged && showAlbums {
            if isOverview {
                albumsShelf.configure(items: albumItems, cardSize: 140, circular: false, scale: uiScale, isDark: isDark)
            } else {
                albumsGrid.configure(items: albumItems, circular: false, scale: uiScale, isDark: isDark)
            }
        }
        if playlistsChanged && showPlaylists {
            if isOverview {
                playlistsShelf.configure(items: playlistItems, cardSize: 140, circular: false, scale: uiScale, isDark: isDark)
            } else {
                playlistsGrid.configure(items: playlistItems, circular: false, scale: uiScale, isDark: isDark)
            }
        }

        let transitionToken = "\(query)|\(scope?.rawValue ?? "all")"
        if transitionToken != lastTransitionToken {
            let wasAllForSameQuery = (lastTransitionToken == "\(query)|all")
            let wasTracksForSameQuery = (lastTransitionToken == "\(query)|tracks")
            let isSameTrackPrefix = !queryChanged && (scope == nil || scope == .tracks)
                && (wasAllForSameQuery || wasTracksForSameQuery)
            lastTransitionToken = transitionToken
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                if isSameTrackPrefix {
                    if wasAllForSameQuery && scope == .tracks && rows.count > oldRowCount {
                        if window != nil {
                            animateExtraTrackRows(from: oldRowCount)
                        } else {
                            pendingExtraTrackStartIndex = oldRowCount
                        }
                    } else if wasTracksForSameQuery && scope == nil && window != nil {
                        animateReturningOverviewSections()
                    }
                } else if window != nil {
                    pendingRevealAnimation = false
                    if bounds.width > 20 {
                        _ = layoutDocumentForWidth(bounds.width)
                    }
                    animateSectionReveal()
                } else {
                    pendingRevealAnimation = true
                }
            }
        }

        let nextLayoutKey = "\(rows.count)-\(artistItems.count)-\(albumItems.count)-\(playlistItems.count)-\(scope?.rawValue ?? "all")-\(Int((uiScale * 100).rounded()))"
        if nextLayoutKey != lastLayoutKey || rowsChanged || artistsChanged || albumsChanged || playlistsChanged {
            lastLayoutKey = nextLayoutKey
            needsLayout = true
            invalidateIntrinsicContentSize()
        }
    }

    private func oldRowCountZero(_ rows: [TrackTableRow]) -> Bool {
        rows.isEmpty
    }

    private func removeExitingSnapshot() {
        exitingRowsSnapshotView?.removeFromSuperview()
        exitingRowsSnapshotView = nil
    }

    private func captureExitingExtraRowsSnapshot(from startIndex: Int, to endIndex: Int) {
        removeExitingSnapshot()
        guard startIndex < endIndex, tableView.numberOfRows >= endIndex else { return }
        let startRect = tableView.rect(ofRow: startIndex)
        let lastVisibleIdx = min(endIndex - 1, startIndex + 16)
        let endRect = tableView.rect(ofRow: lastVisibleIdx)
        let sliceRect = NSRect(
            x: 0,
            y: startRect.minY,
            width: tableView.bounds.width,
            height: max(1, endRect.maxY - startRect.minY),
        )
        guard sliceRect.width > 10, sliceRect.height > 10,
              let rep = tableView.bitmapImageRepForCachingDisplay(in: sliceRect)
        else { return }
        tableView.cacheDisplay(in: sliceRect, to: rep)
        let img = NSImage(size: sliceRect.size)
        img.addRepresentation(rep)

        let snapView = NSImageView(image: img)
        snapView.wantsLayer = true
        snapView.frame = NSRect(
            x: tableView.frame.minX,
            y: tableView.frame.minY + sliceRect.minY,
            width: sliceRect.width,
            height: sliceRect.height,
        )
        addSubview(snapView, positioned: .below, relativeTo: artistsHeader)
        exitingRowsSnapshotView = snapView

        let token = scopeAnimToken &+ 1
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            snapView.animator().alphaValue = 0.0
        } completionHandler: { [weak self, weak snapView] in
            MainActor.assumeIsolated {
                guard let snapView else { return }
                snapView.removeFromSuperview()
                if self?.exitingRowsSnapshotView === snapView {
                    self?.exitingRowsSnapshotView = nil
                }
                _ = token
            }
        }
    }

    private func animateReturningOverviewSections() {
        let baseTime = CACurrentMediaTime()
        let sections: [NSView] = [artistsHeader, artistsShelf, albumsHeader, albumsShelf, playlistsHeader, playlistsShelf]
            .filter { !$0.isHidden }
        for (idx, view) in sections.enumerated() {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            let t = baseTime + Double(min(idx, 5)) * 0.025
            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 0.0
            opacity.toValue = 1.0
            opacity.duration = 0.24
            opacity.beginTime = t
            opacity.fillMode = .backwards
            opacity.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(opacity, forKey: "searchReturnFade")

            let slide = CASpringAnimation(keyPath: "transform.translation.y")
            slide.fromValue = 10.0
            slide.toValue = 0.0
            slide.mass = 1.0
            slide.stiffness = MotionTokens.panelSpec.stiffness
            slide.damping = MotionTokens.panelSpec.damping
            slide.duration = slide.settlingDuration
            slide.beginTime = t
            slide.fillMode = .backwards
            layer.add(slide, forKey: "searchReturnSlide")
        }
    }

    private func animateExtraTrackRows(from startIndex: Int) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        if bounds.width > 20 {
            _ = layoutDocumentForWidth(bounds.width)
        }
        tableView.layoutSubtreeIfNeeded()
        let baseTime = CACurrentMediaTime()
        let limit = min(rows.count, startIndex + 24)
        for r in startIndex ..< limit {
            guard let rowView = tableView.rowView(atRow: r, makeIfNecessary: false) else { continue }
            rowView.wantsLayer = true
            guard let layer = rowView.layer else { continue }
            let delay = Double(min(r - startIndex, 9)) * 0.020
            let t = baseTime + delay
            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 0.0
            opacity.toValue = 1.0
            opacity.duration = 0.22
            opacity.beginTime = t
            opacity.fillMode = .backwards
            opacity.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(opacity, forKey: "searchExtraRowFade")

            let slide = CASpringAnimation(keyPath: "transform.translation.y")
            slide.fromValue = 8.0
            slide.toValue = 0.0
            slide.mass = 1.0
            slide.stiffness = MotionTokens.panelSpec.stiffness
            slide.damping = MotionTokens.panelSpec.damping
            slide.duration = slide.settlingDuration
            slide.beginTime = t
            slide.fillMode = .backwards
            layer.add(slide, forKey: "searchExtraRowSlide")
        }
    }

    private func animateSectionReveal() {
        let baseTime = CACurrentMediaTime()
        let headersAndContainers: [NSView] = [
            tracksHeader, tableView,
            artistsHeader, artistsShelf,
            albumsHeader, albumsShelf,
            playlistsHeader, playlistsShelf,
        ]
        var order = 0
        for view in headersAndContainers where !view.isHidden {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            let delay = Double(min(order, 5)) * 0.045
            let t = baseTime + delay

            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 0.0
            opacity.toValue = 1.0
            opacity.duration = 0.26
            opacity.beginTime = t
            opacity.fillMode = .backwards
            opacity.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(opacity, forKey: "searchRevealFade")

            let slide = CASpringAnimation(keyPath: "transform.translation.y")
            slide.fromValue = 12.0
            slide.toValue = 0.0
            slide.mass = 1.0
            slide.stiffness = MotionTokens.panelSpec.stiffness
            slide.damping = MotionTokens.panelSpec.damping
            slide.duration = slide.settlingDuration
            slide.beginTime = t
            slide.fillMode = .backwards
            layer.add(slide, forKey: "searchRevealSlide")
            order += 1
        }
        // Match 2883aef: reveal scoped grids cleanly inside the outer SwiftUI crossfade.
        for grid in [artistsGrid, albumsGrid, playlistsGrid] where !grid.isHidden {
            grid.animateCardsReveal(baseTime: baseTime + 0.04)
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 20 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        _ = layoutDocumentForWidth(bounds.width)
        CATransaction.commit()
    }

    func layoutDocumentForWidth(_ W: CGFloat) -> CGFloat {
        let s = uiScale
        var y: CGFloat = 0

        if !rows.isEmpty {
            let hh = tracksHeader.preferredHeight(scale: s)
            let hf = NSRect(x: 0, y: y, width: W, height: hh)
            if tracksHeader.frame != hf { tracksHeader.frame = hf }
            y += hh

            let rowStride = (48 * s).rounded() + 2
            let tableH = CGFloat(rows.count) * rowStride
            let tf = NSRect(x: 0, y: y, width: W, height: tableH)
            if tableView.frame != tf { tableView.frame = tf }
            y += tableH
        }

        let isOverview = (currentScope == nil)

        if !artistItems.isEmpty {
            let hh = artistsHeader.preferredHeight(scale: s)
            let hf = NSRect(x: 0, y: y, width: W, height: hh)
            if artistsHeader.frame != hf { artistsHeader.frame = hf }
            y += hh

            if isOverview {
                let sh = artistsShelf.preferredHeight(scale: s)
                let sf = NSRect(x: 0, y: y, width: W, height: sh)
                if artistsShelf.frame != sf { artistsShelf.frame = sf }
                y += sh
            } else {
                let gh = artistsGrid.layoutForWidth(W)
                let gf = NSRect(x: 0, y: y, width: W, height: gh)
                if artistsGrid.frame != gf { artistsGrid.frame = gf }
                y += gh
            }
        }

        if !albumItems.isEmpty {
            let hh = albumsHeader.preferredHeight(scale: s)
            let hf = NSRect(x: 0, y: y, width: W, height: hh)
            if albumsHeader.frame != hf { albumsHeader.frame = hf }
            y += hh

            if isOverview {
                let sh = albumsShelf.preferredHeight(scale: s)
                let sf = NSRect(x: 0, y: y, width: W, height: sh)
                if albumsShelf.frame != sf { albumsShelf.frame = sf }
                y += sh
            } else {
                let gh = albumsGrid.layoutForWidth(W)
                let gf = NSRect(x: 0, y: y, width: W, height: gh)
                if albumsGrid.frame != gf { albumsGrid.frame = gf }
                y += gh
            }
        }

        if !playlistItems.isEmpty {
            let hh = playlistsHeader.preferredHeight(scale: s)
            let hf = NSRect(x: 0, y: y, width: W, height: hh)
            if playlistsHeader.frame != hf { playlistsHeader.frame = hf }
            y += hh

            if isOverview {
                let sh = playlistsShelf.preferredHeight(scale: s)
                let sf = NSRect(x: 0, y: y, width: W, height: sh)
                if playlistsShelf.frame != sf { playlistsShelf.frame = sf }
                y += sh
            } else {
                let gh = playlistsGrid.layoutForWidth(W)
                let gf = NSRect(x: 0, y: y, width: W, height: gh)
                if playlistsGrid.frame != gf { playlistsGrid.frame = gf }
                y += gh
            }
        }

        return max(1, y)
    }

    private func open(card: CardItem) {
        switch card.kind {
        case .artist:
            navigationCoordinator.navigateToArtistSection(artistId: card.id)
        case .album:
            navigationCoordinator.navigateToAlbumSection(albumId: card.id)
        case .playlist:
            navigationCoordinator.navigateToPlaylistSection(playlistId: card.id)
        }
    }

    private func presentCardMenu(for card: CardItem, at screenPoint: NSPoint) {
        guard let window else { return }
        var items: [LiquidGlassMenuItem] = []
        switch card.kind {
        case .artist:
            items.append(.action(
                title: String(localized: "track.menu.go_to_artist"),
                image: NSImage(systemSymbolName: "person.circle", accessibilityDescription: nil),
            ) { [weak self] in
                self?.open(card: card)
            })
        case .album:
            items.append(.action(
                title: String(localized: "track.menu.go_to_album"),
                image: NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil),
            ) { [weak self] in
                self?.open(card: card)
            })
        case .playlist:
            items.append(.action(
                title: String(localized: "action.play"),
                image: NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil),
            ) { [weak self] in
                guard let vm = self?.playbackViewModel else { return }
                Task { await vm.play(uri: card.uri) }
            })
        }
        if let shareURL = SpotifyURI.webURL(card.uri) {
            items.append(.separator)
            items.append(.action(
                title: String(localized: "action.share"),
                image: NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil),
            ) {
                NSPasteboard.copy(shareURL)
            })
        }
        LiquidGlassMenu.present(items: items, atScreenPoint: screenPoint, parentWindow: window)
    }

    private func makeRepresentable(
        rows: [TrackTableRow],
        rowsRevision: Int,
        currentRowId: String?,
        playingUri: String?,
        isPlaybackActive: Bool,
        favoriteTrackIds: Set<String>,
        accentOption: AccentColorOption,
        colorScheme: ColorScheme,
    ) -> AppKitTrackTableRepresentable {
        AppKitTrackTableRepresentable(
            rows: rows,
            rowsRevision: rowsRevision,
            columns: [.number],
            currentSection: .searchResults,
            selectionId: nil,
            sortable: false,
            sortColumn: .number,
            sortAscending: true,
            isInListOrder: true,
            currentRowId: currentRowId,
            playingUri: playingUri,
            isPlaybackActive: isPlaybackActive,
            favoriteTrackIds: favoriteTrackIds,
            uiScale: uiScale,
            accentOption: accentOption,
            colorScheme: colorScheme,
            selectedArtistId: navigationCoordinator.selectedArtistId,
            selectedAlbumId: navigationCoordinator.selectedAlbumId,
            scrollTriggerId: nil,
            canReorder: false,
            reorderMinRow: 0,
            store: store,
            trackService: trackService,
            playlistService: playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            onPlayRow: { [weak self] row in
                guard let self else { return }
                let vm = self.playbackViewModel
                Task { await vm.play(uri: row.track.uri) }
            },
            onReorder: nil,
            onNewPlaylist: { [weak self] trackId in
                self?.onNewPlaylist?(trackId)
            },
        )
    }

    private static func computeRowsRevision(rows: [TrackTableRow]) -> Int {
        var hasher = Hasher()
        hasher.combine(rows.count)
        for r in rows {
            hasher.combine(r.id)
            hasher.combine(r.number)
        }
        return hasher.finalize()
    }
}

// MARK: - Horizontal Card Shelf ("All" overview)

@MainActor
private final class AppKitSearchCardShelfView: NSView {
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private var cards: [AppKitSearchCardView] = []
    private var items: [AppKitSearchResultsDocumentView.CardItem] = []
    private var cardSize: CGFloat = 140
    private var circular = false
    private var uiScale: CGFloat = 1.0
    var onSelect: ((AppKitSearchResultsDocumentView.CardItem) -> Void)?
    var onContextMenu: ((AppKitSearchResultsDocumentView.CardItem, NSPoint, NSView) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.usesPredominantAxisScrolling = true
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = docView
        addSubview(scrollView)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        items: [AppKitSearchResultsDocumentView.CardItem],
        cardSize: CGFloat,
        circular: Bool,
        scale s: CGFloat,
        isDark: Bool,
    ) {
        self.items = items
        self.cardSize = cardSize
        self.circular = circular
        self.uiScale = s
        while cards.count < items.count {
            let card = AppKitSearchCardView()
            card.onTap = { [weak self] item in self?.onSelect?(item) }
            card.onContextMenu = { [weak self] item, pt, view in self?.onContextMenu?(item, pt, view) }
            docView.addSubview(card)
            cards.append(card)
        }
        for i in 0 ..< cards.count {
            if i < items.count {
                cards[i].isHidden = false
                cards[i].configure(item: items[i], size: cardSize, circular: circular, scale: s, isDark: isDark)
            } else {
                cards[i].isHidden = true
            }
        }
        needsLayout = true
    }

    func resetScroll() {
        let clip = scrollView.contentView
        guard abs(clip.bounds.origin.x) > 0.5 else { return }
        clip.setBoundsOrigin(NSPoint(x: 0, y: clip.bounds.origin.y))
        scrollView.reflectScrolledClipView(clip)
    }

    func preferredHeight(scale s: CGFloat) -> CGFloat {
        let side = (cardSize * s).rounded()
        let textH = (17 * s).rounded() + (circular ? 0 : 2 + (15 * s).rounded())
        return side + 8 + textH + 24 * s
    }

    override func layout() {
        super.layout()
        if scrollView.frame != bounds { scrollView.frame = bounds }
        let s = uiScale
        let padX = 28 * s
        let padY = 12 * s
        let gap = 16 * s
        let side = (cardSize * s).rounded()
        let ch = max(40, bounds.height - padY * 2)
        for i in 0 ..< items.count {
            let f = NSRect(x: padX + CGFloat(i) * (side + gap), y: padY, width: side, height: ch)
            if cards[i].frame != f { cards[i].frame = f }
        }
        let docW = padX * 2 + CGFloat(items.count) * side + CGFloat(max(0, items.count - 1)) * gap
        let docFrame = NSRect(x: 0, y: 0, width: max(bounds.width, docW), height: bounds.height)
        if docView.frame != docFrame { docView.frame = docFrame }
    }
}

// MARK: - Responsive Wrapping Grid (Artists / Albums / Playlists scopes)

@MainActor
private final class AppKitSearchCardGridView: NSView {
    private var cards: [AppKitSearchCardView] = []
    private var items: [AppKitSearchResultsDocumentView.CardItem] = []
    private var circular = false
    private var uiScale: CGFloat = 1.0
    private var isDark = true
    var onSelect: ((AppKitSearchResultsDocumentView.CardItem) -> Void)?
    var onContextMenu: ((AppKitSearchResultsDocumentView.CardItem, NSPoint, NSView) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        items: [AppKitSearchResultsDocumentView.CardItem],
        circular: Bool,
        scale s: CGFloat,
        isDark: Bool,
    ) {
        self.items = items
        self.circular = circular
        self.uiScale = s
        self.isDark = isDark
        while cards.count < items.count {
            let card = AppKitSearchCardView()
            card.onTap = { [weak self] item in self?.onSelect?(item) }
            card.onContextMenu = { [weak self] item, pt, view in self?.onContextMenu?(item, pt, view) }
            addSubview(card)
            cards.append(card)
        }
        for i in 0 ..< cards.count {
            if i < items.count {
                cards[i].isHidden = false
                cards[i].configure(item: items[i], size: 156, circular: circular, scale: s, isDark: isDark)
            } else {
                cards[i].isHidden = true
            }
        }
        needsLayout = true
    }

    func animateCardsReveal(baseTime: CFTimeInterval) {
        for i in 0 ..< min(items.count, cards.count) {
            let card = cards[i]
            guard !card.isHidden else { continue }
            card.wantsLayer = true
            guard let layer = card.layer else { continue }
            let delay = Double(min(i, 12)) * 0.018
            let t = baseTime + delay
            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 0.0
            opacity.toValue = 1.0
            opacity.duration = 0.24
            opacity.beginTime = t
            opacity.fillMode = .backwards
            opacity.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(opacity, forKey: "searchCardRevealFade")

            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = 10.0
            slide.toValue = 0.0
            slide.duration = 0.30
            slide.beginTime = t
            slide.fillMode = .backwards
            slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            layer.add(slide, forKey: "searchCardRevealSlide")
        }
    }

    func layoutForWidth(_ W: CGFloat) -> CGFloat {
        let s = uiScale
        let padX = 28 * s
        let padY = 10 * s
        let gap = 18 * s
        let availW = max(120, W - padX * 2)
        let minColW = 156 * s
        let maxColW = 196 * s
        let cols = max(1, Int(floor((availW + gap) / (minColW + gap))))
        let rawCardW = (availW - CGFloat(cols - 1) * gap) / CGFloat(cols)
        let cardW = min(maxColW, max(minColW * 0.75, rawCardW)).rounded(.down)
        let textH = (17 * s).rounded() + (circular ? 0 : 2 + (15 * s).rounded())
        let cardH = cardW + 8 + textH

        for i in 0 ..< items.count {
            let col = i % cols
            let row = i / cols
            let x = padX + CGFloat(col) * (cardW + gap)
            let y = padY + CGFloat(row) * (cardH + gap)
            let f = NSRect(x: x, y: y, width: cardW, height: cardH)
            if cards[i].frame != f { cards[i].frame = f }
            cards[i].updateArtworkSize(cardW)
        }

        let rowCount = items.isEmpty ? 0 : ((items.count + cols - 1) / cols)
        return padY * 2 + CGFloat(rowCount) * cardH + CGFloat(max(0, rowCount - 1)) * gap
    }

    override func layout() {
        super.layout()
        guard bounds.width > 20 else { return }
        _ = layoutForWidth(bounds.width)
    }
}

// MARK: - Native Card Cell

@MainActor
private final class AppKitSearchCardView: NSView {
    private let artView = AppKitAspectFillImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var currentItem: AppKitSearchResultsDocumentView.CardItem?
    private var currentArtKey: String?
    private var artTask: Task<Void, Never>?
    private var circular = false
    private var isDark = true
    private var lastArtSide: CGFloat = 140
    private var cachedTitleH: CGFloat = 17
    private var cachedSubtitleH: CGFloat = 15
    private var isHovered = false
    var onTap: ((AppKitSearchResultsDocumentView.CardItem) -> Void)?
    var onContextMenu: ((AppKitSearchResultsDocumentView.CardItem, NSPoint, NSView) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        addSubview(artView)
        for l in [titleLabel, subtitleLabel] {
            l.isEditable = false
            l.isSelectable = false
            l.isBezeled = false
            l.drawsBackground = false
            l.usesSingleLineMode = true
            l.lineBreakMode = .byTruncatingTail
            addSubview(l)
        }
        titleLabel.textColor = .labelColor
        subtitleLabel.textColor = .secondaryLabelColor
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        item: AppKitSearchResultsDocumentView.CardItem,
        size: CGFloat,
        circular: Bool,
        scale s: CGFloat,
        isDark: Bool,
    ) {
        currentItem = item
        self.circular = circular
        self.isDark = isDark

        let artSide = (size * s).rounded()
        lastArtSide = artSide
        let radius = circular ? artSide * 0.5 : 8
        artView.isCircular = circular
        artView.cornerCurve = circular ? .circular : .continuous
        artView.cornerRadius = radius

        let tFont = NSFont.systemFont(ofSize: 13 * s, weight: .semibold)
        let sFont = NSFont.systemFont(ofSize: 11.5 * s, weight: .regular)
        titleLabel.font = tFont
        LowercaseUI.setText(titleLabel, item.title)
        titleLabel.alignment = circular ? .center : .left
        subtitleLabel.font = sFont
        LowercaseUI.setText(subtitleLabel, item.subtitle)
        subtitleLabel.alignment = circular ? .center : .left
        subtitleLabel.isHidden = circular || item.subtitle.isEmpty
        cachedTitleH = ceil(tFont.boundingRectForFont.height)
        cachedSubtitleH = ceil(sFont.boundingRectForFont.height)

        loadArtworkIfNeeded(for: item, artSide: artSide, radius: radius, isDark: isDark)
        needsLayout = true
    }

    func updateArtworkSize(_ side: CGFloat) {
        guard abs(side - lastArtSide) > 1.0, let item = currentItem else { return }
        lastArtSide = side
        let radius = circular ? side * 0.5 : 8
        artView.cornerRadius = radius
        loadArtworkIfNeeded(for: item, artSide: side, radius: radius, isDark: isDark)
    }

    private func loadArtworkIfNeeded(for item: AppKitSearchResultsDocumentView.CardItem, artSide: CGFloat, radius: CGFloat, isDark: Bool) {
        let backingScale = window?.backingScaleFactor ?? 2.0
        let targetPx = max(128, min(512, Int((artSide * backingScale).rounded(.up))))
        let url = item.images.url(for: artSide, scale: backingScale)
        let key = "\(url?.absoluteString ?? "ph")#\(targetPx)#\(circular ? "c" : "r")#\(isDark ? 1 : 0)"
        guard currentArtKey != key else { return }
        currentArtKey = key
        artTask?.cancel()

        let symName: String = switch item.kind {
        case .artist: "person.circle.fill"
        case .album: "music.note"
        case .playlist: "music.note.list"
        }
        let ph = AppKitArtworkCache.placeholder(
            size: artSide,
            cornerRadius: radius,
            isDark: isDark,
            symbolName: symName,
            circular: circular,
        )
        if let url {
            if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: targetPx) {
                artView.image = cached
            } else {
                artView.image = ph
                artTask = Task { @MainActor [weak self] in
                    let img = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: targetPx)
                    guard !Task.isCancelled, let self, self.currentArtKey == key, let img else { return }
                    if let layer = self.artView.layer {
                        let fade = CATransition()
                        fade.type = .fade
                        fade.duration = 0.16
                        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        layer.add(fade, forKey: "cardArtFade")
                    }
                    self.artView.image = img
                }
            }
        } else {
            artView.image = ph
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        artView.frame = NSRect(x: 0, y: 0, width: w, height: w)
        titleLabel.frame = NSRect(x: 0, y: w + 8, width: w, height: cachedTitleH)
        subtitleLabel.frame = NSRect(x: 0, y: w + 8 + cachedTitleH + 2, width: w, height: cachedSubtitleH)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        animateScale(1.03)
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        animateScale(1.0)
    }

    override func mouseDown(with _: NSEvent) {
        animateScale(0.97)
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        animateScale(bounds.contains(local) ? 1.03 : 1.0)
        if bounds.contains(local), let item = currentItem {
            onTap?(item)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let item = currentItem, let win = window else {
            super.rightMouseDown(with: event)
            return
        }
        let screenPoint = win.convertPoint(toScreen: event.locationInWindow)
        onContextMenu?(item, screenPoint, self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isHovered = false
        }
    }

    private func animateScale(_ target: CGFloat) {
        guard let layer else { return }
        let cx = bounds.midX
        let cy = bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DScale(t, target, target, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = t
            CATransaction.commit()
            return
        }
        let current = layer.presentation()?.transform ?? layer.transform
        let anim = CASpringAnimation(keyPath: "transform")
        anim.fromValue = current
        anim.toValue = t
        anim.mass = 1.0
        anim.stiffness = MotionTokens.hoverSpec.stiffness
        anim.damping = MotionTokens.hoverSpec.damping
        anim.duration = anim.settlingDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = t
        CATransaction.commit()
        layer.add(anim, forKey: "cardHoverScale")
    }
}
