//
//  AppKitPlaylistPageView.swift
//  Glidify
//
//  Pure-AppKit Playlist detail page (NSScrollView + AppKitDetailHeaderView +
//  sortable AppKitTrackColumnHeaderBar + TrackNSTableView with drag-to-reorder).
//

import AppKit
import Observation
import ObjectiveC.runtime
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppKitPlaylistPageView: NSView, AppKitScrollHostedPage {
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
    private var playlistId: String?
    private var isLoading = false
    private var failureMessage: String?
    private var rawRows: [TrackTableRow] = []
    private var displayedRows: [TrackTableRow] = []
    private var rowsRevision = 0
    private var lastLoadedPlaylistId: String?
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
    private var observers: [NSObjectProtocol] = []
    private var lastDocumentWidth: CGFloat = 0
    private var reorderAnimationUntil: CFTimeInterval = 0
    private var needsRefreshAfterReorder = false

    private var uiScale: CGFloat = 1.0

    var onNewPlaylist: ((String) -> Void)?
    var onPlaylistSelectionChanged: ((String?) -> Void)?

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

        headerView.onPlay = { [weak self] in self?.playPlaylist(shuffled: false) }
        headerView.onShuffle = { [weak self] in self?.playPlaylist(shuffled: true) }
        headerView.onToggleLibrary = { [weak self] in self?.toggleFollow() }
        headerView.onAddTracks = { [weak self] in
            guard let id = self?.playlistId else { return }
            NotificationCenter.default.post(name: .showPlaylistAddTracks, object: id)
        }
        headerView.onArtworkClick = nil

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

        let dummyRep = makeRepresentable(rows: [], rowsRevision: 0, isOwner: false)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        refresh(forceReload: false)
    }

    func setInsets(barHeight _: CGFloat, dockClearance _: CGFloat, uiScale: CGFloat) {
        setPageScale(uiScale)
    }

    func updatePlaylist(id: String?) {
        guard playlistId != id else { return }
        playlistId = id
        lastLoadedPlaylistId = nil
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
            let needsLoad = session.store.playlists[id]?.tracksLoaded != true
            isLoading = needsLoad
            refresh(forceReload: true)
            loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.session.playlistService.ensurePlaylistLoaded(playlistId: id)
                    self.failureMessage = nil
                } catch {
                    if !isCancellation(error) {
                        self.failureMessage = LoadFailure(error).message
                    }
                }
                guard !Task.isCancelled, self.playlistId == id else { return }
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
            headerView.frame = NSRect(x: 0, y: 0, width: W, height: headerH)
            if wasHeaderSkeletonVisible && !headerView.isHidden {
                headerSkeleton.frame = NSRect(x: 0, y: 0, width: W, height: headerH)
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
            columnHeaderView.frame = NSRect(x: 0, y: y, width: W, height: colHeaderH)
            y += colHeaderH
            tableDivider.frame = NSRect(x: 0, y: y, width: W, height: hairline)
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
                rowCount: 16,
                showArtwork: true,
                showNumber: true,
                showHeaderBar: true,
                showAlbumColumn: true,
                showPlaysColumn: false,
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
                statusLabel.stringValue = failureMessage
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

    // MARK: - Reactive Observation & Toolbar Actions

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        let gen = observationGeneration

        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .scrollToCurrentTrack, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    self.scrollToCurrentTrack()
                }
            },
            nc.addObserver(forName: .showPlaylistEditDetails, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? String
                MainActor.assumeIsolated {
                    guard let self, target == self.playlistId else { return }
                    self.presentEditDetailsAlert()
                }
            },
            nc.addObserver(forName: .showPlaylistCoverPicker, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? String
                MainActor.assumeIsolated {
                    guard let self, target == self.playlistId else { return }
                    self.presentCoverPicker()
                }
            },
            nc.addObserver(forName: .showPlaylistRemoveCoverConfirmation, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? String
                MainActor.assumeIsolated {
                    guard let self, target == self.playlistId else { return }
                    self.presentRemoveCoverAlert()
                }
            },
            nc.addObserver(forName: .showPlaylistDeleteConfirmation, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? String
                MainActor.assumeIsolated {
                    guard let self, target == self.playlistId else { return }
                    self.presentDeleteAlert()
                }
            },
            nc.addObserver(forName: .showPlaylistUnfollowConfirmation, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? String
                MainActor.assumeIsolated {
                    guard let self, target == self.playlistId else { return }
                    self.presentUnfollowAlert()
                }
            },
        ]
        observeNext(generation: gen)
    }

    private func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
        loadTask?.cancel()
        favoriteTask?.cancel()
        paletteTask?.cancel()
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers = []
    }

    func flushPendingRefreshIfNeeded() {
        guard needsRefreshWhenVisible else { return }
        needsRefreshWhenVisible = false
        let nextId = navigationCoordinator.selectedPlaylistId
        if nextId != playlistId {
            updatePlaylist(id: nextId)
        } else {
            refresh(forceReload: false)
        }
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            let navPlaylistId = self.navigationCoordinator.selectedPlaylistId
            if let navPlaylistId {
                _ = self.session.store.playlists[navPlaylistId]
                _ = self.session.store.userPlaylistIds.contains(navPlaylistId)
                _ = self.session.store.tracks.count
            }
            _ = self.session.store.favoriteTrackIds
            _ = self.playbackViewModel.currentTrackUri
            _ = self.playbackViewModel.isPlaying
            _ = AccentColorState.shared.option
            _ = UIScaleState.shared.scale
            _ = self.navigationCoordinator.selectedArtistId
            _ = self.navigationCoordinator.selectedAlbumId
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                if self.isEffectivelyHidden {
                    self.needsRefreshWhenVisible = true
                    self.observeNext(generation: generation)
                    return
                }
                let nextId = self.navigationCoordinator.selectedPlaylistId
                if nextId != self.playlistId {
                    self.updatePlaylist(id: nextId)
                    self.onPlaylistSelectionChanged?(nextId)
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
            let ordered: Bool = switch sortColumn {
            case .number: lhs.number < rhs.number
            case .title: lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            case .album: lhs.album.localizedCaseInsensitiveCompare(rhs.album) == .orderedAscending
            case .added: lhs.addedSortKey < rhs.addedSortKey
            case .plays: (lhs.track.playCount ?? -1) < (rhs.track.playCount ?? -1)
            case .duration: lhs.durationMs < rhs.durationMs
            }
            return sortAscending ? ordered : !ordered
        }
    }

    private func refresh(forceReload: Bool) {
        if !forceReload, CACurrentMediaTime() < reorderAnimationUntil {
            needsRefreshAfterReorder = true
            return
        }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme: ColorScheme = isDark ? .dark : .light
        let accentOption = AccentColorState.shared.option
        let accentNS = NSColor(accentOption.resolvedColor(for: colorScheme))
        let contrastFG = NSColor(accentOption.contrastingForeground(for: colorScheme))
        let scale = UIScaleState.shared.scale

        guard let id = playlistId, let playlist = session.store.playlists[id] else {
            rawRows = []
            displayedRows = []
            rowsRevision = 0
            headerView.isHidden = true
            if let coord = tableCoordinator {
                coord.parent = makeRepresentable(rows: [], rowsRevision: 0, isOwner: false, accentOption: accentOption, colorScheme: colorScheme)
                tableView.reloadData()
            }
            let h = layoutDocumentForWidth(bounds.width)
            notifyHeightIfNeeded(h)
            return
        }

        headerView.isHidden = false
        let isOwner = playlist.ownerId == session.store.userId
        let isFollowed = session.store.userPlaylistIds.contains(id)
        let paired = playlist.items.compactMap { item in
            session.store.tracks[item.trackId].map { (item, $0) }
        }
        let tracks = paired.map(\.1)

        let tracksPending = tracks.isEmpty && (isLoading || !playlist.tracksLoaded) && failureMessage == nil

        headerView.onArtworkClick = isOwner ? { [weak self] in self?.presentEditDetailsAlert() } : nil
        headerView.configure(.init(
            kind: isOwner || !isFollowed ? String(localized: "detail.kind.playlist") : String(localized: "detail.kind.followed_playlist"),
            title: playlist.name,
            descriptionText: playlist.description,
            metadata: tracksPending ? nil : metadataLine(
                localizedTextString("metadata.by_owner", playlist.ownerName),
                localizedNumberString("metadata.tracks", tracks.count),
                tracks.isEmpty ? nil : totalDuration(of: tracks),
            ),
            metadataIsLoading: tracksPending,
            images: playlist.images,
            placeholderSymbol: "music.note.list",
            playEnabled: !tracks.isEmpty,
            shuffleEnabled: !tracks.isEmpty,
            showLibraryButton: !isOwner,
            libraryTitle: String(localized: isFollowed ? "detail.in_library" : "detail.add_to_library"),
            librarySymbol: isFollowed ? "checkmark" : "plus",
            showAddTracksButton: isOwner,
            addTracksTitle: String(localized: "playlist.add_tracks.button"),
            scale: scale,
            accentColor: accentNS,
            accentForeground: contrastFG,
            isDark: isDark,
        ))
        columnHeaderView.configure(
            columns: [.number, .album],
            sortable: true,
            sortColumn: sortColumn,
            sortAscending: sortAscending,
            scale: scale,
            isDark: isDark,
        )

        let artKey = playlist.images.variants.first?.url.absoluteString ?? ""
        if !artKey.isEmpty, lastResolvedPaletteKey != artKey {
            lastResolvedPaletteKey = artKey
            let displayScale = window?.backingScaleFactor ?? 2.0
            let images = playlist.images
            paletteTask?.cancel()
            paletteTask = Task { @MainActor [weak self] in
                _ = await DetailHeaderPaletteMemory.resolvePalette(for: images, section: .playlists, scale: displayScale)
                _ = self
            }
        }

        let newRawRows = paired.enumerated().map { idx, pair in
            TrackTableRow(id: pair.0.uid, number: idx + 1, track: pair.1, itemUid: pair.0.uid)
        }
        let nextRev = computeRowsRevision(playlistId: id, rows: newRawRows)
        let rowsChanged = forceReload || nextRev != rowsRevision || lastLoadedPlaylistId != id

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
        lastLoadedPlaylistId = id

        if let coord = tableCoordinator {
            let rep = makeRepresentable(
                rows: displayedRows,
                rowsRevision: nextRev,
                isOwner: isOwner,
                accentOption: accentOption,
                colorScheme: colorScheme,
            )
            let contextChanged = coord.lastContextKey != "playlists#\(id)"
            coord.lastContextKey = "playlists#\(id)"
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
                    || old.selectedAlbumId != rep.selectedAlbumId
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
        isOwner: Bool,
        accentOption: AccentColorOption = AccentColorState.shared.option,
        colorScheme: ColorScheme = .dark,
    ) -> AppKitTrackTableRepresentable {
        AppKitTrackTableRepresentable(
            rows: rows,
            rowsRevision: rowsRevision,
            columns: [.number, .album],
            currentSection: .playlists,
            selectionId: playlistId,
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
            canReorder: isOwner,
            store: session.store,
            trackService: session.trackService,
            playlistService: session.playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            onPlayRow: { [weak self] row in
                guard let self, let id = self.playlistId, let playlist = self.session.store.playlists[id] else { return }
                if let msg = row.track.unplayableMessage {
                    self.playbackViewModel.errorMessage = msg
                    return
                }
                Task {
                    await self.playbackViewModel.play(uri: playlist.uri, trackIndex: row.number - 1, startingAtUri: row.track.uri)
                }
            },
            onReorder: isOwner ? { [weak self] uid, index in
                self?.move(uid: uid, toInsertionIndex: index)
            } : nil,
            onNewPlaylist: { [weak self] trackId in
                self?.onNewPlaylist?(trackId)
            },
        )
    }

    // MARK: - Actions & Native Sheets

    @objc private func handleRetry() {
        guard let id = playlistId else { return }
        isLoading = true
        failureMessage = nil
        refresh(forceReload: false)
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.playlistService.reloadPlaylistTracks(playlistId: id)
                self.failureMessage = nil
            } catch {
                if !isCancellation(error) {
                    self.failureMessage = LoadFailure(error).message
                }
            }
            guard !Task.isCancelled, self.playlistId == id else { return }
            self.isLoading = false
            self.refresh(forceReload: true)
        }
    }

    private func playPlaylist(shuffled: Bool) {
        guard let id = playlistId, let playlist = session.store.playlists[id] else { return }
        let uris = rawRows.map(\.track.uri)
        Task {
            if shuffled {
                await playbackViewModel.playShuffled(uri: playlist.uri, trackUris: uris)
            } else {
                await playbackViewModel.play(uri: playlist.uri)
            }
        }
    }

    private func toggleFollow() {
        guard let id = playlistId else { return }
        if session.store.userPlaylistIds.contains(id) {
            presentUnfollowAlert()
        } else {
            updating { try await self.session.playlistService.followPlaylist(playlistId: id) }
        }
    }

    private func computeRowsRevision(playlistId id: String, rows list: [TrackTableRow]) -> Int {
        var hasher = Hasher()
        hasher.combine(id)
        hasher.combine(list.count)
        hasher.combine(sortColumn)
        hasher.combine(sortAscending)
        let count = list.count
        if count > 0 {
            let step = max(1, count / 16)
            var i = 0
            while i < count {
                let r = list[i]
                hasher.combine(r.id)
                hasher.combine(r.number)
                hasher.combine(r.track.playCount)
                hasher.combine(r.track.isPlayable)
                i += step
            }
            let last = list[count - 1]
            hasher.combine(last.id)
            hasher.combine(last.number)
        }
        return hasher.finalize()
    }

    private func move(uid: String, toInsertionIndex index: Int) {
        guard let id = playlistId,
              let items = session.store.playlists[id]?.items,
              let from = items.firstIndex(where: { $0.uid == uid }),
              index != from, index != from + 1
        else { return }
        let beforeUid = index < items.count ? items[index].uid : nil
        let destination = index > from ? index - 1 : index
        var expectedUids = items.map(\.uid)
        let movedUid = expectedUids.remove(at: from)
        expectedUids.insert(movedUid, at: destination)

        let canAnimateInPlace = sortColumn == .number
            && sortAscending
            && from < displayedRows.count
            && destination < displayedRows.count
            && tableView.numberOfRows == displayedRows.count

        reorderAnimationUntil = CACurrentMediaTime() + 0.50
        needsRefreshAfterReorder = false
        session.playlistService.previewMove(playlistId: id, fromIndex: from, toIndex: destination)

        if canAnimateInPlace, let coord = tableCoordinator {
            // 1. Snapshot vertical origins before swapping into final layout.
            var oldYById: [String: CGFloat] = [:]
            let visible = tableView.rows(in: tableView.visibleRect)
            if visible.length > 0 {
                for r in visible.location ..< min(displayedRows.count, visible.location + visible.length) {
                    oldYById[displayedRows[r].id] = tableView.rect(ofRow: r).minY
                }
            }
            oldYById[uid] = tableView.rect(ofRow: from).minY

            // 2. Commit new order immediately (zero flicker, exact row numbers).
            let movedRow = displayedRows.remove(at: from)
            displayedRows.insert(movedRow, at: destination)
            displayedRows = displayedRows.enumerated().map { idx, row in
                TrackTableRow(
                    id: row.id,
                    number: idx + 1,
                    track: row.track,
                    addedAt: row.addedAt,
                    itemUid: row.itemUid,
                    isDimmed: row.isDimmed,
                    tag: row.tag,
                )
            }
            rawRows = displayedRows
            let nextRev = computeRowsRevision(playlistId: id, rows: rawRows)
            rowsRevision = nextRev
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let colorScheme: ColorScheme = isDark ? .dark : .light
            let accentOption = AccentColorState.shared.option
            let accentCG = (NSColor(accentOption.resolvedColor(for: colorScheme)).usingColorSpace(.sRGB) ?? NSColor.white).cgColor
            let isOwner = session.store.playlists[id]?.ownerId == session.store.userId
            coord.parent = makeRepresentable(
                rows: displayedRows,
                rowsRevision: nextRev,
                isOwner: isOwner,
                accentOption: accentOption,
                colorScheme: colorScheme,
            )

            tableView.hideDropIndicator()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tableView.reloadData()
            tableView.layoutSubtreeIfNeeded()
            CATransaction.commit()

            // 3. Juicy spring FLIP animations on every displaced row + landing pop on the dropped track.
            let newVisible = tableView.rows(in: tableView.visibleRect)
            if newVisible.length > 0 {
                for r in newVisible.location ..< min(displayedRows.count, newVisible.location + newVisible.length) {
                    let rowId = displayedRows[r].id
                    guard let oldY = oldYById[rowId],
                          let rowView = tableView.rowView(atRow: r, makeIfNecessary: false)
                    else { continue }
                    let newY = tableView.rect(ofRow: r).minY
                    let deltaY = oldY - newY
                    let isDropped = (rowId == uid)
                    guard abs(deltaY) > 0.5 || isDropped else { continue }

                    rowView.wantsLayer = true
                    guard let layer = rowView.layer else { continue }

                    if abs(deltaY) > 0.5 {
                        let spring = CASpringAnimation(keyPath: "transform.translation.y")
                        spring.fromValue = deltaY
                        spring.toValue = 0
                        spring.mass = isDropped ? 0.92 : 0.82
                        spring.stiffness = isDropped ? 360 : 420
                        spring.damping = isDropped ? 22 : 26
                        spring.initialVelocity = isDropped ? 1.5 : 0
                        spring.duration = spring.settlingDuration
                        layer.add(spring, forKey: "reorderSpringY")
                    }

                    if isDropped {
                        let cx = layer.bounds.midX
                        let cy = layer.bounds.midY
                        var popStart = CATransform3DIdentity
                        popStart = CATransform3DTranslate(popStart, cx, cy, 0)
                        popStart = CATransform3DScale(popStart, 1.022, 1.045, 1)
                        popStart = CATransform3DTranslate(popStart, -cx, -cy, 0)
                        let pop = CASpringAnimation(keyPath: "transform")
                        pop.fromValue = popStart
                        pop.toValue = CATransform3DIdentity
                        pop.mass = 0.8
                        pop.stiffness = 390
                        pop.damping = 21
                        pop.duration = pop.settlingDuration
                        layer.add(pop, forKey: "reorderPop")

                        let flash = CAKeyframeAnimation(keyPath: "backgroundColor")
                        let peak = NSColor(cgColor: accentCG)?.withAlphaComponent(0.16).cgColor ?? accentCG
                        let clear = NSColor.clear.cgColor
                        flash.values = [peak, peak, clear]
                        flash.keyTimes = [0, 0.22, 1.0]
                        flash.duration = 0.44
                        flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        layer.add(flash, forKey: "reorderFlash")
                    }
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) { [weak self] in
                guard let self else { return }
                self.reorderAnimationUntil = 0
                if self.needsRefreshAfterReorder {
                    self.needsRefreshAfterReorder = false
                    self.refresh(forceReload: false)
                }
            }
        } else {
            reorderAnimationUntil = 0
            refresh(forceReload: true)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.playlistService.movePlaylistItem(playlistId: id, uid: uid, beforeUid: beforeUid)
                let serverUids = self.session.store.playlists[id]?.items.map(\.uid) ?? []
                if serverUids != expectedUids {
                    self.reorderAnimationUntil = 0
                    self.refresh(forceReload: true)
                }
            } catch {
                guard !isCancellation(error) else { return }
                debugLog("PlaylistReorder", "Failed to reorder: \(error)")
                do {
                    try await self.session.playlistService.reloadPlaylistTracks(playlistId: id)
                } catch {
                    self.failureMessage = String(localized: "error.reorder_tracks \(error.localizedDescription)")
                }
                self.reorderAnimationUntil = 0
                self.refresh(forceReload: true)
            }
        }
    }

    private func updating(_ change: @escaping () async throws -> Void) {
        Task { @MainActor [weak self] in
            do {
                try await change()
            } catch {
                self?.failureMessage = String(localized: "error.update_playlist \(error.localizedDescription)")
                self?.playbackViewModel.errorMessage = self?.failureMessage
            }
        }
    }

    private func presentEditDetailsAlert() {
        guard let id = playlistId, let playlist = session.store.playlists[id] else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "playlist.edit_details.title")
        alert.informativeText = String(localized: "playlist.edit_details.message")
        alert.addButton(withTitle: String(localized: "playlist.edit_details.save"))
        alert.addButton(withTitle: String(localized: "action.cancel"))

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 96))

        let preview = NSImageView(frame: NSRect(x: 0, y: 24, width: 68, height: 68))
        preview.wantsLayer = true
        preview.layer?.cornerRadius = 8
        preview.layer?.cornerCurve = .continuous
        preview.layer?.masksToBounds = true
        preview.imageScaling = .scaleProportionallyUpOrDown
        let placeholder = AppKitArtworkCache.placeholder(size: 68, cornerRadius: 8, isDark: isDark, symbolName: "music.note.list")
        preview.image = placeholder
        if let url = playlist.images.mediumURL ?? playlist.images.variants.first?.url {
            if let hit = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: 136) {
                preview.image = hit
            } else {
                Task { @MainActor [weak preview] in
                    if let loaded = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: 136) {
                        preview?.image = loaded
                    }
                }
            }
        }
        container.addSubview(preview)

        var pendingCoverURL: URL?
        var removeCoverRequested = false

        let changeCoverBtn = NSButton(title: String(localized: "playlist.edit_details.change_cover"), target: nil, action: nil)
        changeCoverBtn.bezelStyle = .rounded
        changeCoverBtn.controlSize = .small
        changeCoverBtn.frame = NSRect(x: 80, y: 0, width: 130, height: 22)
        let removeCoverBtn = NSButton(title: String(localized: "playlist.remove_cover.action"), target: nil, action: nil)
        removeCoverBtn.bezelStyle = .rounded
        removeCoverBtn.controlSize = .small
        removeCoverBtn.frame = NSRect(x: 218, y: 0, width: 100, height: 22)
        removeCoverBtn.isEnabled = !playlist.images.isEmpty

        let actionProxy = EditPlaylistCoverActionProxy(
            onPick: { [weak preview, weak removeCoverBtn] in
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.image]
                panel.allowsMultipleSelection = false
                panel.canChooseDirectories = false
                if panel.runModal() == .OK, let url = panel.url {
                    pendingCoverURL = url
                    removeCoverRequested = false
                    if let img = NSImage(contentsOf: url) {
                        preview?.image = img
                    }
                    removeCoverBtn?.isEnabled = true
                }
            },
            onRemove: { [weak preview, weak removeCoverBtn] in
                pendingCoverURL = nil
                removeCoverRequested = true
                preview?.image = placeholder
                removeCoverBtn?.isEnabled = false
            },
        )
        changeCoverBtn.target = actionProxy
        changeCoverBtn.action = #selector(EditPlaylistCoverActionProxy.pick)
        removeCoverBtn.target = actionProxy
        removeCoverBtn.action = #selector(EditPlaylistCoverActionProxy.remove)
        container.addSubview(changeCoverBtn)
        container.addSubview(removeCoverBtn)

        let nameField = NSTextField(frame: NSRect(x: 80, y: 66, width: 256, height: 24))
        nameField.placeholderString = String(localized: "playlist.edit_details.name")
        nameField.stringValue = playlist.name
        let descField = NSTextField(frame: NSRect(x: 80, y: 34, width: 256, height: 24))
        descField.placeholderString = String(localized: "playlist.edit_details.description")
        descField.stringValue = playlist.description ?? ""
        container.addSubview(nameField)
        container.addSubview(descField)
        alert.accessoryView = container

        // Retain proxy for the lifetime of the alert modal.
        objc_setAssociatedObject(alert, &EditPlaylistCoverActionProxy.assocKey, actionProxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let originalDesc = playlist.description ?? ""
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let trimmedName = nameField.stringValue.trimmingCharacters(in: .whitespaces)
            let descChanged = descField.stringValue != originalDesc
            let nameChanged = !trimmedName.isEmpty && trimmedName != playlist.name
            let coverToSet = pendingCoverURL
            let shouldRemoveCover = removeCoverRequested
            self.updating {
                if nameChanged || descChanged {
                    try await self.session.playlistService.updatePlaylistDetails(
                        playlistId: id,
                        name: trimmedName.isEmpty ? nil : trimmedName,
                        description: descChanged ? descField.stringValue : nil,
                    )
                }
                if let coverToSet {
                    try await self.session.playlistService.changePlaylistCover(playlistId: id, imageAt: coverToSet)
                } else if shouldRemoveCover {
                    try await self.session.playlistService.removePlaylistCover(playlistId: id)
                }
            }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(alert.runModal())
        }
    }

    private func presentCoverPicker() {
        guard let id = playlistId else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.updating {
                try await self.session.playlistService.changePlaylistCover(playlistId: id, imageAt: url)
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(panel.runModal())
        }
    }

    private func presentRemoveCoverAlert() {
        guard let id = playlistId else { return }
        presentDestructiveAlert(
            title: String(localized: "playlist.remove_cover.title"),
            message: String(localized: "playlist.remove_cover.message"),
            actionTitle: String(localized: "playlist.remove_cover.action"),
        ) { [weak self] in
            self?.updating {
                try await self?.session.playlistService.removePlaylistCover(playlistId: id)
            }
        }
    }

    private func presentDeleteAlert() {
        guard let id = playlistId, let playlist = session.store.playlists[id] else { return }
        presentDestructiveAlert(
            title: String(localized: "playlist.delete.title"),
            message: String(localized: "playlist.delete.message \(playlist.name)"),
            actionTitle: String(localized: "playlist.delete.action"),
        ) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.playlistService.deletePlaylist(playlistId: id)
                    self.navigationCoordinator.clearPlaylistSelection()
                } catch {
                    self.playbackViewModel.errorMessage = String(localized: "error.delete_playlist \(error.localizedDescription)")
                }
            }
        }
    }

    private func presentUnfollowAlert() {
        guard let id = playlistId, let playlist = session.store.playlists[id] else { return }
        presentDestructiveAlert(
            title: String(localized: "playlist.unfollow.title"),
            message: String(localized: "playlist.unfollow.message \(playlist.name)"),
            actionTitle: String(localized: "playlist.unfollow.action"),
        ) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.playlistService.unfollowPlaylist(playlistId: id)
                    self.navigationCoordinator.clearPlaylistSelection()
                } catch {
                    self.playbackViewModel.errorMessage = String(localized: "error.unfollow_playlist \(error.localizedDescription)")
                }
            }
        }
    }

    private func presentDestructiveAlert(title: String, message: String, actionTitle: String, onConfirm: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: actionTitle)
        alert.addButton(withTitle: String(localized: "action.cancel"))
        alert.buttons.first?.hasDestructiveAction = true
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { onConfirm() }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(alert.runModal())
        }
    }
}

@MainActor
private final class EditPlaylistCoverActionProxy: NSObject {
    nonisolated(unsafe) static var assocKey: UInt8 = 0
    let onPick: () -> Void
    let onRemove: () -> Void

    init(onPick: @escaping () -> Void, onRemove: @escaping () -> Void) {
        self.onPick = onPick
        self.onRemove = onRemove
    }

    @objc func pick() {
        onPick()
    }

    @objc func remove() {
        onRemove()
    }
}
