//
//  AppKitAlbumPageView.swift
//  Glidify
//
//  Pure-AppKit Album detail page (NSScrollView + AppKitDetailHeaderView + TrackNSTableView)
//  mounted directly in AppKitPanelShellView with zero NSHostingView overhead.
//

import AppKit
import Observation
import QuartzCore
import SwiftUI

@MainActor
final class AppKitAlbumPageView: NSView, AppKitScrollHostedPage {
    private let session: LoggedInSession
    private let playbackViewModel: PlaybackViewModel
    private let navigationCoordinator: NavigationCoordinator

    private let headerView = AppKitDetailHeaderView()
    private let headerSkeleton = AppKitDetailHeaderSkeletonView()
    private let columnHeaderView = AppKitTrackColumnHeaderBar()
    private let tableDivider = NSView()
    private let tableView = TrackNSTableView()
    private let tableSkeleton = AppKitTrackTableSkeletonView()
    private let crossfader = AppKitSkeletonCrossfader()
    private let statusLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton()
    private weak var observedScrollView: NSScrollView?
    private var lastReportedHeight: CGFloat = 0
    private var isInLayoutPass = false
    var onHeightInvalidated: (() -> Void)?

    private var tableCoordinator: AppKitTrackTableRepresentable.Coordinator?
    private var albumId: String?
    var currentAlbumId: String? { albumId }
    private var isLoading = false
    private var failureMessage: String?
    private var rawRows: [TrackTableRow] = []
    private var displayedRows: [TrackTableRow] = []
    private var rowsRevision = 0
    private var lastLoadedAlbumId: String?
    private var lastFavoriteHash = 0
    private var lastResolvedPaletteKey: String?
    private var sortColumn: TrackTableSortColumn = .number
    private var sortAscending = true
    private var loadTask: Task<Void, Never>?
    private var favoriteTask: Task<Void, Never>?
    private var paletteTask: Task<Void, Never>?
    private var isObserving = false
    private var needsRefreshWhenVisible = false
    private var observationGeneration: UInt64 = 0
    private var scrollCurrentObserver: NSObjectProtocol?
    private var lastDocumentWidth: CGFloat = 0

    private var uiScale: CGFloat = 1.0

    var onNewPlaylist: ((String) -> Void)?
    var onAlbumSelectionChanged: ((String?) -> Void)?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }

    init(
        session: LoggedInSession,
        playbackViewModel: PlaybackViewModel,
        navigationCoordinator: NavigationCoordinator,
    ) {
        self.session = session
        self.playbackViewModel = playbackViewModel
        self.navigationCoordinator = navigationCoordinator
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        configureAppKitTrackTableView(tableView)
        addSubview(headerView)
        addSubview(headerSkeleton)
        addSubview(columnHeaderView)
        addSubview(tableDivider)
        addSubview(tableView)
        addSubview(tableSkeleton)
        addSubview(statusLabel)
        addSubview(retryButton)

        statusLabel.isEditable = false
        statusLabel.isSelectable = false
        statusLabel.isBezeled = false
        statusLabel.drawsBackground = false
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.alignment = .center
        statusLabel.isHidden = true

        retryButton.title = String(localized: "action.try_again")
        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(handleRetry)
        retryButton.isHidden = true

        headerView.onPlay = { [weak self] in self?.playAlbum(shuffled: false) }
        headerView.onShuffle = { [weak self] in self?.playAlbum(shuffled: true) }
        headerView.onToggleLibrary = { [weak self] in self?.toggleLibrary() }
        headerView.onLeadingLinkClick = { [weak self] artistId in
            self?.navigationCoordinator.navigateToArtistSection(artistId: artistId)
        }

        columnHeaderView.onSortClick = { [weak self] col in
            guard let self else { return }
            if self.sortColumn == col {
                self.sortAscending.toggle()
            } else {
                self.sortColumn = col
                self.sortAscending = true
            }
            self.recomputeSortedRows()
            self.refresh(forceReload: true)
        }

        let dummyRep = makeRepresentable(rows: [], rowsRevision: 0)
        let coord = AppKitTrackTableRepresentable.Coordinator(parent: dummyRep)
        coord.tableView = tableView
        tableCoordinator = coord
        tableView.delegate = coord
        tableView.dataSource = coord
        tableView.target = coord
        tableView.action = #selector(AppKitTrackTableRepresentable.Coordinator.handleSingleClick)
        tableView.doubleAction = #selector(AppKitTrackTableRepresentable.Coordinator.handleDoubleClick)
        tableView.coordinator = coord
        updateColors()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startObservingIfNeeded()
            syncEnclosingScrollViewIfNeeded()
            refresh(forceReload: false)
        } else {
            stopObserving()
        }
    }

    func syncEnclosingScrollViewIfNeeded() {
        guard let enc = enclosingScrollView, enc !== observedScrollView else { return }
        observedScrollView = enc
        tableCoordinator?.attachScrollObservers(to: enc)
    }

    func setPageScale(_ uiScale: CGFloat) {
        guard abs(self.uiScale - uiScale) > 0.001 else { return }
        self.uiScale = uiScale
        needsLayout = true
        refresh(forceReload: false)
    }

    func setInsets(barHeight _: CGFloat, dockClearance _: CGFloat, uiScale: CGFloat) {
        setPageScale(uiScale)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        refresh(forceReload: false)
    }

    func updateAlbum(id: String?) {
        guard albumId != id else { return }
        albumId = id
        lastLoadedAlbumId = nil
        failureMessage = nil
        lastResolvedPaletteKey = nil
        sortColumn = .number
        sortAscending = true
        loadTask?.cancel()
        favoriteTask?.cancel()
        paletteTask?.cancel()
        crossfader.cancelAll(restoring: [headerView, headerSkeleton, columnHeaderView, tableDivider, tableView, tableSkeleton])
        if let enc = enclosingScrollView {
            enc.contentView.scroll(to: NSPoint(x: 0, y: -enc.contentInsets.top))
            enc.reflectScrolledClipView(enc.contentView)
        }

        if let id {
            let needsLoad = session.store.albums[id]?.tracksLoaded != true
            isLoading = needsLoad
            refresh(forceReload: true)
            loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.session.albumService.ensureAlbumLoaded(albumId: id)
                    self.failureMessage = nil
                } catch {
                    if !isCancellation(error) {
                        self.failureMessage = LoadFailure(error).message
                    }
                }
                guard !Task.isCancelled, self.albumId == id else { return }
                self.isLoading = false
                self.refresh(forceReload: false)
            }
        } else {
            isLoading = false
            refresh(forceReload: true)
        }
    }

    func scrollToCurrentTrack() {
        guard let uri = playbackViewModel.currentTrackUri,
              let idx = displayedRows.firstIndex(where: { $0.track.uri == uri })
        else { return }
        let rowRect = tableView.rect(ofRow: idx)
        tableView.scrollToVisible(rowRect)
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
        isInLayoutPass = true
        defer { isInLayoutPass = false }
        lastDocumentWidth = W
        let s = uiScale
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let wasHeaderSkeletonVisible = !headerSkeleton.isHidden && !crossfader.isFadingOut(headerSkeleton)
        let wasTableSkeletonVisible = !tableSkeleton.isHidden && !crossfader.isFadingOut(tableSkeleton)
        let showHeaderSkeleton = headerView.isHidden && isLoading && failureMessage == nil
        let headerH: CGFloat
        if showHeaderSkeleton {
            headerSkeleton.isHidden = false
            headerSkeleton.alphaValue = 1
            headerSkeleton.configure(circularArtwork: false, scale: s, isDark: isDark)
            headerH = headerSkeleton.preferredHeight(scale: s)
            headerSkeleton.frame = NSRect(x: 0, y: 0, width: W, height: headerH)
        } else {
            headerH = headerView.preferredHeight(width: W, scale: s)
            let headerFrame = NSRect(x: 0, y: 0, width: W, height: headerH)
            if headerView.frame != headerFrame { headerView.frame = headerFrame }
            if wasHeaderSkeletonVisible && !headerView.isHidden {
                headerSkeleton.frame = headerFrame
                crossfader.crossfade(from: headerSkeleton, to: [headerView])
            } else if !crossfader.isFadingOut(headerSkeleton) {
                headerSkeleton.isHidden = true
            }
        }
        let colHeaderH = (28 * s).rounded()
        let hairline = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)
        let rowStride = (48 * s).rounded() + 2
        let tableH = CGFloat(displayedRows.count) * rowStride
        let showTable = !displayedRows.isEmpty
        let showSkeleton = displayedRows.isEmpty && isLoading && failureMessage == nil
        let showError = displayedRows.isEmpty && failureMessage != nil
        var bodyH: CGFloat = 0
        var y = headerH

        if showTable {
            columnHeaderView.isHidden = false
            tableDivider.isHidden = false
            tableView.isHidden = false
            statusLabel.isHidden = true
            retryButton.isHidden = true

            let tableTop = y
            let chFrame = NSRect(x: 0, y: y, width: W, height: colHeaderH)
            if columnHeaderView.frame != chFrame { columnHeaderView.frame = chFrame }
            y += colHeaderH
            let tdFrame = NSRect(x: 0, y: y, width: W, height: hairline)
            if tableDivider.frame != tdFrame { tableDivider.frame = tdFrame }
            y += hairline + 8
            let tableFrame = NSRect(x: 0, y: y, width: W, height: tableH)
            if tableView.frame != tableFrame {
                tableView.frame = tableFrame
            }
            if wasTableSkeletonVisible {
                tableSkeleton.frame = NSRect(x: 0, y: tableTop, width: W, height: tableSkeleton.preferredHeight(scale: s))
                crossfader.crossfade(from: tableSkeleton, to: [columnHeaderView, tableDivider, tableView])
            } else if !crossfader.isFadingOut(tableSkeleton) {
                tableSkeleton.isHidden = true
            }
            bodyH = colHeaderH + hairline + 8 + tableH + 8
        } else if showSkeleton {
            columnHeaderView.isHidden = true
            tableDivider.isHidden = true
            tableView.isHidden = true
            tableSkeleton.isHidden = false
            tableSkeleton.alphaValue = 1
            statusLabel.isHidden = true
            retryButton.isHidden = true
            tableSkeleton.configure(
                rowCount: 12,
                showArtwork: true,
                showNumber: true,
                showHeaderBar: true,
                showAlbumColumn: false,
                showPlaysColumn: true,
                showDurationColumn: true,
                scale: s,
                isDark: isDark,
            )
            let skelH = tableSkeleton.preferredHeight(scale: s)
            tableSkeleton.frame = NSRect(x: 0, y: y, width: W, height: skelH)
            bodyH = skelH + 8
        } else {
            columnHeaderView.isHidden = true
            tableDivider.isHidden = true
            tableView.isHidden = true
            if !crossfader.isFadingOut(tableSkeleton) {
                tableSkeleton.isHidden = true
            }
            statusLabel.isHidden = !showError
            retryButton.isHidden = !showError
            if showError, let failureMessage {
                LowercaseUI.setText(statusLabel, failureMessage)
                let sz = statusLabel.fittingSize
                let lw = min(W - 56, sz.width)
                statusLabel.frame = NSRect(x: (W - lw) * 0.5, y: y + 28, width: lw, height: sz.height)
                let bw: CGFloat = 110
                retryButton.frame = NSRect(x: (W - bw) * 0.5, y: y + 28 + sz.height + 12, width: bw, height: 30)
                bodyH = 120
            }
        }
        return headerH + bodyH + 24
    }

    private func notifyHeightIfNeeded(_ height: CGFloat) {
        guard !isInLayoutPass, abs(height - lastReportedHeight) > 0.5 else { return }
        lastReportedHeight = height
        onHeightInvalidated?()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        tableDivider.wantsLayer = true
        tableDivider.layer?.backgroundColor = (isDark ? NSColor.white : NSColor.black)
            .withAlphaComponent(isDark ? 0.10 : 0.08)
            .cgColor
    }

    // MARK: - Reactive Observation

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        let gen = observationGeneration
        scrollCurrentObserver = NotificationCenter.default.addObserver(
            forName: .scrollToCurrentTrack,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHidden else { return }
                self.scrollToCurrentTrack()
            }
        }
        observeNext(generation: gen)
    }

    private func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
        loadTask?.cancel()
        favoriteTask?.cancel()
        paletteTask?.cancel()
        if let scrollCurrentObserver {
            NotificationCenter.default.removeObserver(scrollCurrentObserver)
            self.scrollCurrentObserver = nil
        }
    }

    func flushPendingRefreshIfNeeded() {
        guard needsRefreshWhenVisible else { return }
        needsRefreshWhenVisible = false
        let nextAlbumId = navigationCoordinator.selectedAlbumId
        if nextAlbumId != albumId {
            updateAlbum(id: nextAlbumId)
        } else {
            refresh(forceReload: false)
        }
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            let navAlbumId = self.navigationCoordinator.selectedAlbumId
            if let navAlbumId {
                _ = self.session.store.albums[navAlbumId]
                _ = self.session.store.userAlbumIds.contains(navAlbumId)
                _ = self.session.store.tracks.count
            }
            _ = self.session.store.favoriteTrackIds
            _ = self.playbackViewModel.currentTrackUri
            _ = self.playbackViewModel.isPlaying
            _ = AccentColorState.shared.option
            _ = UIScaleState.shared.scale
            _ = self.navigationCoordinator.selectedArtistId
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                if self.isEffectivelyHidden {
                    self.needsRefreshWhenVisible = true
                    self.observeNext(generation: generation)
                    return
                }
                let nextAlbumId = self.navigationCoordinator.selectedAlbumId
                if nextAlbumId != self.albumId {
                    self.updateAlbum(id: nextAlbumId)
                    self.onAlbumSelectionChanged?(nextAlbumId)
                } else {
                    self.refresh(forceReload: false)
                }
                self.observeNext(generation: generation)
            }
        }
    }

    private func recomputeSortedRows() {
        guard !(sortColumn == .number && sortAscending) else {
            displayedRows = rawRows
            return
        }
        displayedRows = rawRows.sorted { lhs, rhs in
            let comparison: ComparisonResult = switch sortColumn {
            case .number:
                lhs.number == rhs.number ? .orderedSame : (lhs.number < rhs.number ? .orderedAscending : .orderedDescending)
            case .title:
                lhs.title.localizedCaseInsensitiveCompare(rhs.title)
            case .album:
                lhs.album.localizedCaseInsensitiveCompare(rhs.album)
            case .added:
                lhs.addedSortKey == rhs.addedSortKey ? .orderedSame : (lhs.addedSortKey < rhs.addedSortKey ? .orderedAscending : .orderedDescending)
            case .plays: {
                let lp = lhs.track.playCount ?? -1
                let rp = rhs.track.playCount ?? -1
                return lp == rp ? .orderedSame : (lp < rp ? .orderedAscending : .orderedDescending)
            }()
            case .duration:
                lhs.durationMs == rhs.durationMs ? .orderedSame : (lhs.durationMs < rhs.durationMs ? .orderedAscending : .orderedDescending)
            }
            if comparison == .orderedSame {
                return lhs.number < rhs.number
            }
            return sortAscending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }

    private func refresh(forceReload: Bool) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme: ColorScheme = isDark ? .dark : .light
        let accentOption = AccentColorState.shared.option
        let accentNS = NSColor(accentOption.resolvedColor(for: colorScheme))
        let contrastFG = NSColor(accentOption.contrastingForeground(for: colorScheme))
        let scale = UIScaleState.shared.scale

        guard let id = albumId, let album = session.store.albums[id] else {
            rawRows = []
            displayedRows = []
            rowsRevision = 0
            headerView.isHidden = true
            if let coord = tableCoordinator {
                coord.parent = makeRepresentable(rows: [], rowsRevision: 0, accentOption: accentOption, colorScheme: colorScheme)
                tableView.reloadData()
            }
            let h = layoutDocumentForWidth(bounds.width)
            notifyHeightIfNeeded(h)
            return
        }

        headerView.isHidden = false
        let tracks = album.trackIds.compactMap { session.store.tracks[$0] }
        let isSaved = session.store.userAlbumIds.contains(id)
        let totalPlays = tracks.compactMap(\.playCount).reduce(0, +)
        let playsSummary = totalPlays > 0 ? totalPlays.formatted(.number) + " " + String(localized: "table.plays").lowercased() : nil
        let tracksPending = tracks.isEmpty && (isLoading || !album.tracksLoaded) && failureMessage == nil
        let rest = metadataLine(
            localizedNumberString("metadata.tracks", album.trackCount),
            tracks.isEmpty ? nil : totalDuration(of: tracks),
            playsSummary,
        )

        if !album.images.isEmpty {
            headerView.artworkTooltip = nil
            headerView.onArtworkClick = { [weak self] in
                guard let self else { return }
                ArtworkLightbox.present(
                    title: album.name,
                    subtitle: album.artistName,
                    images: album.images,
                    placeholderImage: self.headerView.artworkImage,
                    sourceView: self.headerView.artworkAnchorView,
                )
            }
        } else {
            headerView.onArtworkClick = nil
        }
        headerView.configure(.init(
            kind: album.releaseYear.map { String(localized: "detail.kind.album \($0)") } ?? String(localized: "detail.kind.album"),
            title: album.name,
            leadingLinkTitle: album.artistName,
            leadingLinkId: album.artistId,
            metadata: tracksPending ? nil : "\(String(localized: "metadata.separator")) \(rest)",
            metadataIsLoading: tracksPending,
            images: album.images,
            placeholderSymbol: "music.note",
            playEnabled: !tracks.isEmpty,
            shuffleEnabled: !tracks.isEmpty,
            libraryEnabled: !tracksPending,
            libraryTitle: String(localized: isSaved ? "detail.in_library" : "detail.add_to_library"),
            librarySymbol: isSaved ? "checkmark" : "plus",
            scale: scale,
            accentColor: accentNS,
            accentForeground: contrastFG,
            isDark: isDark,
        ))
        columnHeaderView.configure(
            columns: [.number, .plays],
            sortable: true,
            sortColumn: sortColumn,
            sortAscending: sortAscending,
            scale: scale,
            isDark: isDark,
        )

        let artKey = album.images.variants.first?.url.absoluteString ?? ""
        if !artKey.isEmpty, lastResolvedPaletteKey != artKey {
            lastResolvedPaletteKey = artKey
            let displayScale = window?.backingScaleFactor ?? 2.0
            let images = album.images
            paletteTask?.cancel()
            paletteTask = Task { @MainActor [weak self] in
                _ = await DetailHeaderPaletteMemory.resolvePalette(for: images, section: .albums, scale: displayScale)
                _ = self
            }
        }

        let newRawRows = tracks.enumerated().map { idx, track in
            TrackTableRow(id: "\(idx)", number: idx + 1, track: track)
        }
        var hasher = Hasher()
        hasher.combine(id)
        hasher.combine(newRawRows.count)
        hasher.combine(sortColumn)
        hasher.combine(sortAscending)
        for r in newRawRows {
            hasher.combine(r.track.id)
            hasher.combine(r.track.playCount)
            hasher.combine(r.track.isPlayable)
        }
        let nextRev = hasher.finalize()
        let rowsChanged = forceReload || nextRev != rowsRevision || lastLoadedAlbumId != id

        if rowsChanged {
            let trackIds = tracks.map(\.id)
            let favHash = trackIds.hashValue
            if favHash != lastFavoriteHash && !trackIds.isEmpty {
                lastFavoriteHash = favHash
                favoriteTask?.cancel()
                favoriteTask = Task { @MainActor [weak self] in
                    await self?.session.trackService.ensureFavoriteStatuses(trackIds: trackIds)
                }
            }
        }

        let oldCoordParent = tableCoordinator?.parent
        rawRows = newRawRows
        recomputeSortedRows()
        rowsRevision = nextRev
        lastLoadedAlbumId = id

        if let coord = tableCoordinator {
            let rep = makeRepresentable(rows: displayedRows, rowsRevision: nextRev, accentOption: accentOption, colorScheme: colorScheme)
            let contextChanged = coord.lastContextKey != "albums#\(id)"
            coord.lastContextKey = "albums#\(id)"
            coord.parent = rep

            if rowsChanged {
                if contextChanged {
                    coord.selectedRowId = nil
                    coord.clearHover()
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                }
                tableView.reloadData()
                if contextChanged {
                    CATransaction.commit()
                }
            } else if let old = oldCoordParent {
                if old.accentOption != accentOption
                    || old.colorScheme != colorScheme
                    || old.favoriteTrackIds != rep.favoriteTrackIds
                    || old.selectedArtistId != rep.selectedArtistId
                {
                    coord.reconfigureVisibleRows(reloadArtwork: false)
                } else if old.playingUri != rep.playingUri || old.isPlaybackActive != rep.isPlaybackActive {
                    coord.updatePlayingVisibleRows(oldCurrentRowId: old.currentRowId, oldPlayingUri: old.playingUri)
                }
            }
        }

        if bounds.width > 20 {
            let h = layoutDocumentForWidth(bounds.width)
            notifyHeightIfNeeded(h)
        }
    }

    private func makeRepresentable(
        rows: [TrackTableRow],
        rowsRevision: Int,
        accentOption: AccentColorOption = AccentColorState.shared.option,
        colorScheme: ColorScheme = .dark,
    ) -> AppKitTrackTableRepresentable {
        AppKitTrackTableRepresentable(
            rows: rows,
            rowsRevision: rowsRevision,
            columns: [.number, .plays],
            currentSection: .albums,
            selectionId: albumId,
            sortable: true,
            sortColumn: sortColumn,
            sortAscending: sortAscending,
            isInListOrder: sortColumn == .number && sortAscending,
            currentRowId: nil,
            playingUri: playbackViewModel.currentTrackUri,
            isPlaybackActive: playbackViewModel.isPlaying,
            favoriteTrackIds: session.store.favoriteTrackIds,
            uiScale: uiScale,
            accentOption: accentOption,
            colorScheme: colorScheme,
            selectedArtistId: navigationCoordinator.selectedArtistId,
            selectedAlbumId: navigationCoordinator.selectedAlbumId,
            scrollTriggerId: nil,
            canReorder: false,
            store: session.store,
            trackService: session.trackService,
            playlistService: session.playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            onPlayRow: { [weak self] row in
                guard let self, let id = self.albumId, let album = self.session.store.albums[id] else { return }
                if let msg = row.track.unplayableMessage {
                    self.playbackViewModel.errorMessage = msg
                    return
                }
                Task {
                    await self.playbackViewModel.play(uri: album.uri, trackIndex: row.number - 1, startingAtUri: row.track.uri)
                }
            },
            onReorder: nil,
            onNewPlaylist: { [weak self] trackId in
                self?.onNewPlaylist?(trackId)
            },
        )
    }

    // MARK: - Actions

    @objc private func handleRetry() {
        guard let id = albumId else { return }
        lastLoadedAlbumId = nil
        let target = id
        albumId = nil
        updateAlbum(id: target)
    }

    private func playAlbum(shuffled: Bool) {
        guard let id = albumId, let album = session.store.albums[id] else { return }
        let uris = rawRows.map(\.track.uri)
        Task {
            if shuffled {
                await playbackViewModel.playShuffled(uri: album.uri, trackUris: uris)
            } else {
                await playbackViewModel.play(uri: album.uri)
            }
        }
    }

    private func toggleLibrary() {
        guard let id = albumId, let album = session.store.albums[id] else { return }
        let isSaved = session.store.userAlbumIds.contains(id)
        if isSaved {
            GlidifyDialogCenter.shared.presentConfirm(
                title: String(localized: "album.remove.title"),
                message: String(localized: "album.remove.message \(album.name)"),
                actionTitle: String(localized: "album.remove.action"),
                isDestructive: true,
            ) { [weak self] in
                guard let self else { return }
                Task {
                    do {
                        try await self.session.albumService.removeAlbumFromLibrary(albumId: id)
                    } catch {
                        self.playbackViewModel.errorMessage = String(localized: "error.remove_album \(error.localizedDescription)")
                    }
                }
            }
        } else {
            Task {
                do {
                    try await session.albumService.saveAlbumToLibrary(albumId: id)
                } catch {
                    playbackViewModel.errorMessage = String(localized: "error.save_album \(error.localizedDescription)")
                }
            }
        }
    }
}
