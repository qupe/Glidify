//
//  AppKitFavoritesPageView.swift
//  Glidify
//
//  Pure-AppKit Favorites (Liked Songs) page hosted inside AppKitFavoritesMatchedScrollHost,
//  eliminating SwiftUI TrackTable cold-mount overhead during 2-col <-> 3-col tab switches.
//

import AppKit
import Observation
import QuartzCore
import SwiftUI

@MainActor
final class AppKitFavoritesPageView: NSView, AppKitScrollHostedPage {
    private static var cachedHeartArtwork: [Int: NSImage] = [:]

    private static func heartArtwork(size: CGFloat) -> NSImage {
        let key = Int(size.rounded())
        if let hit = cachedHeartArtwork[key] { return hit }
        let side = CGFloat(key)
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: 10 * (side / 132.0), yRadius: 10 * (side / 132.0))
            path.addClip()
            if let gradient = NSGradient(
                starting: NSColor(srgbRed: 1.0, green: 0.56, blue: 0.64, alpha: 1.0),
                ending: NSColor(srgbRed: 0.88, green: 0.14, blue: 0.37, alpha: 1.0),
            ) {
                gradient.draw(in: rect, angle: -45)
            }
            let symSize = 54.0 * (side / 132.0)
            let cfg = NSImage.SymbolConfiguration(pointSize: symSize, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
            if let heart = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg)
            {
                let hSize = heart.size
                let drawRect = NSRect(
                    x: (rect.width - hSize.width) * 0.5,
                    y: (rect.height - hSize.height) * 0.5,
                    width: hSize.width,
                    height: hSize.height,
                )
                heart.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
            return true
        }
        img.isTemplate = false
        cachedHeartArtwork[key] = img
        return img
    }

    private let session: LoggedInSession
    private let playbackViewModel: PlaybackViewModel
    private let navigationCoordinator: NavigationCoordinator

    private let headerView = AppKitDetailHeaderView()
    private let inlineErrorLabel = NSTextField(labelWithString: "")
    private let inlineRetryButton = NSButton()
    private let columnHeaderView = AppKitTrackColumnHeaderBar()
    private let tableDivider = NSView()
    private let tableView = TrackNSTableView()
    private let statusIcon = NSImageView()
    private let statusTitle = NSTextField(labelWithString: "")
    private let statusDetail = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton()
    private weak var observedScrollView: NSScrollView?
    private var lastReportedHeight: CGFloat = 0
    private var isInLayoutPass = false
    var onHeightInvalidated: (() -> Void)?

    private var tableCoordinator: AppKitTrackTableRepresentable.Coordinator?
    private var rawRows: [TrackTableRow] = []
    private var displayedRows: [TrackTableRow] = []
    private var rowsRevision = 0
    private var filterText = ""
    private var sortColumn: TrackTableSortColumn = .number
    private var sortAscending = true
    private var loadTask: Task<Void, Never>?
    private var loadAllTask: Task<Void, Never>?
    private var isObserving = false
    private var needsRefreshWhenVisible = false
    private var observationGeneration: UInt64 = 0
    private var scrollCurrentObserver: NSObjectProtocol?
    private var lastDocumentWidth: CGFloat = 0
    private var uiScale: CGFloat = 1.0
    private var showingInlineError = false
    private var statusMode: StatusMode = .none

    private enum StatusMode {
        case none
        case loading
        case error
        case empty
    }

    var onNewPlaylist: ((String) -> Void)?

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
        addSubview(inlineErrorLabel)
        addSubview(inlineRetryButton)
        addSubview(columnHeaderView)
        addSubview(tableDivider)
        addSubview(tableView)
        addSubview(statusIcon)
        addSubview(statusTitle)
        addSubview(statusDetail)
        addSubview(retryButton)

        for label in [inlineErrorLabel, statusTitle, statusDetail] {
            label.isEditable = false
            label.isSelectable = false
            label.isBezeled = false
            label.drawsBackground = false
        }
        inlineErrorLabel.textColor = .secondaryLabelColor
        inlineErrorLabel.font = .systemFont(ofSize: 12.5)
        inlineErrorLabel.lineBreakMode = .byTruncatingTail
        inlineErrorLabel.isHidden = true

        inlineRetryButton.title = String(localized: "action.try_again")
        inlineRetryButton.bezelStyle = .rounded
        inlineRetryButton.target = self
        inlineRetryButton.action = #selector(handleRetryPagination)
        inlineRetryButton.isHidden = true

        statusIcon.contentTintColor = .secondaryLabelColor
        statusIcon.imageScaling = .scaleProportionallyUpOrDown
        statusIcon.isHidden = true

        statusTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        statusTitle.textColor = .labelColor
        statusTitle.alignment = .center
        statusTitle.isHidden = true

        statusDetail.font = .systemFont(ofSize: 13)
        statusDetail.textColor = .secondaryLabelColor
        statusDetail.alignment = .center
        statusDetail.maximumNumberOfLines = 3
        statusDetail.isHidden = true

        retryButton.title = String(localized: "action.try_again")
        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(handleRetryInitial)
        retryButton.isHidden = true

        headerView.onPlay = { [weak self] in self?.playFavorites(shuffled: false) }
        headerView.onShuffle = { [weak self] in self?.playFavorites(shuffled: true) }

        columnHeaderView.onSortClick = { [weak self] col in
            guard let self else { return }
            if self.sortColumn == col {
                self.sortAscending.toggle()
            } else {
                self.sortColumn = col
                self.sortAscending = true
            }
            self.recomputeDisplayedRows()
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
            triggerLoadsIfNeeded()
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

    func updateFilter(_ filter: String) {
        guard filterText != filter else { return }
        filterText = filter
        recomputeDisplayedRows()
        refresh(forceReload: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        refresh(forceReload: false)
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
        let padX = 28 * s

        var y: CGFloat = 0
        if statusMode == .error || statusMode == .empty {
            headerView.isHidden = true
            inlineErrorLabel.isHidden = true
            inlineRetryButton.isHidden = true
            columnHeaderView.isHidden = true
            tableDivider.isHidden = true
            tableView.isHidden = true

            statusIcon.isHidden = false
            statusTitle.isHidden = false
            statusDetail.isHidden = false
            retryButton.isHidden = (statusMode != .error)

            let viewH = max(360, enclosingScrollView?.contentSize.height ?? 500)
            let centerY = max(120, viewH * 0.42)
            let iconSize: CGFloat = 36
            let iconFrame = NSRect(x: (W - iconSize) * 0.5, y: centerY - 56, width: iconSize, height: iconSize)
            if statusIcon.frame != iconFrame { statusIcon.frame = iconFrame }
            let titleFrame = NSRect(x: padX, y: centerY - 10, width: max(80, W - padX * 2), height: 24)
            if statusTitle.frame != titleFrame { statusTitle.frame = titleFrame }
            statusDetail.preferredMaxLayoutWidth = min(420, max(120, W - padX * 2))
            let dFit = statusDetail.sizeThatFits(NSSize(width: statusDetail.preferredMaxLayoutWidth, height: 80))
            let detailFrame = NSRect(x: (W - statusDetail.preferredMaxLayoutWidth) * 0.5, y: centerY + 18, width: statusDetail.preferredMaxLayoutWidth, height: ceil(dFit.height))
            if statusDetail.frame != detailFrame { statusDetail.frame = detailFrame }
            if statusMode == .error {
                let bw: CGFloat = 116
                let btnFrame = NSRect(x: (W - bw) * 0.5, y: detailFrame.maxY + 14, width: bw, height: 28)
                if retryButton.frame != btnFrame { retryButton.frame = btnFrame }
            }
            return viewH
        }

        headerView.isHidden = false
        statusTitle.isHidden = true
        statusDetail.isHidden = true
        retryButton.isHidden = true

        let headerH = headerView.preferredHeight(width: W, scale: s)
        let headerFrame = NSRect(x: 0, y: 0, width: W, height: headerH)
        if headerView.frame != headerFrame { headerView.frame = headerFrame }
        y += headerH

        if statusMode == .loading {
            inlineErrorLabel.isHidden = true
            inlineRetryButton.isHidden = true
            columnHeaderView.isHidden = true
            tableDivider.isHidden = true
            tableView.isHidden = true
            statusIcon.isHidden = true
            statusTitle.isHidden = false
            statusTitle.font = .systemFont(ofSize: 13)
            statusTitle.textColor = .secondaryLabelColor
            statusTitle.stringValue = String(localized: "loading.tracks")
            let tf = NSRect(x: padX, y: y + 36, width: max(80, W - padX * 2), height: 20)
            if statusTitle.frame != tf { statusTitle.frame = tf }
            return y + 120
        }

        statusIcon.isHidden = true
        if showingInlineError {
            inlineErrorLabel.isHidden = false
            inlineRetryButton.isHidden = false
            let bw: CGFloat = 104
            let lw = max(60, W - padX * 2 - bw - 12)
            let lf = NSRect(x: padX, y: y + 6, width: lw, height: 18)
            if inlineErrorLabel.frame != lf { inlineErrorLabel.frame = lf }
            let bf = NSRect(x: padX + lw + 12, y: y + 1, width: bw, height: 26)
            if inlineRetryButton.frame != bf { inlineRetryButton.frame = bf }
            y += 36
        } else {
            inlineErrorLabel.isHidden = true
            inlineRetryButton.isHidden = true
        }

        let colHeaderH = (28 * s).rounded()
        let hairline = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)
        let rowStride = (48 * s).rounded() + 2
        let tableH = CGFloat(displayedRows.count) * rowStride

        columnHeaderView.isHidden = false
        tableDivider.isHidden = false
        tableView.isHidden = false

        let chFrame = NSRect(x: 0, y: y, width: W, height: colHeaderH)
        if columnHeaderView.frame != chFrame { columnHeaderView.frame = chFrame }
        y += colHeaderH
        let tdFrame = NSRect(x: 0, y: y, width: W, height: hairline)
        if tableDivider.frame != tdFrame { tableDivider.frame = tdFrame }
        y += hairline + 8
        let tf = NSRect(x: 0, y: y, width: W, height: tableH)
        if tableView.frame != tf { tableView.frame = tf }
        y += tableH + 32
        return y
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
        loadAllTask?.cancel()
        if let scrollCurrentObserver {
            NotificationCenter.default.removeObserver(scrollCurrentObserver)
            self.scrollCurrentObserver = nil
        }
    }

    func flushPendingRefreshIfNeeded() {
        guard needsRefreshWhenVisible else { return }
        needsRefreshWhenVisible = false
        triggerLoadsIfNeeded()
        refresh(forceReload: false)
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            let s = self.session.store
            _ = s.favoriteTracks.count
            _ = s.favoriteTrackIds
            _ = s.favoriteAddedAt.count
            _ = s.favoritesPagination.isLoading
            _ = s.favoritesPagination.isLoaded
            _ = s.favoritesPagination.hasMore
            _ = s.favoritesPagination.total
            _ = s.favoritesPagination.failure?.message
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
                self.triggerLoadsIfNeeded()
                self.refresh(forceReload: false)
                self.observeNext(generation: generation)
            }
        }
    }

    private func triggerLoadsIfNeeded() {
        let store = session.store
        if store.favoriteTracks.isEmpty && !store.favoritesPagination.isLoading && store.favoritesPagination.failure == nil && loadTask == nil {
            loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                try? await self.session.trackService.loadFavorites(forceRefresh: false)
                self.loadTask = nil
                self.refresh(forceReload: false)
            }
        }
        if store.favoritesPagination.hasMore && store.favoritesPagination.isLoaded && loadAllTask == nil {
            loadAllTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.session.trackService.loadAllFavorites()
                self.loadAllTask = nil
                self.refresh(forceReload: false)
            }
        }
    }

    private func recomputeDisplayedRows() {
        let query = filterText.trimmingCharacters(in: .whitespaces)
        var filtered = query.isEmpty ? rawRows : rawRows.filter {
            $0.track.name.localizedStandardContains(query)
                || $0.track.artistName.localizedStandardContains(query)
                || $0.album.localizedStandardContains(query)
        }
        if !(sortColumn == .number && sortAscending) {
            filtered.sort { lhs, rhs in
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
        displayedRows = filtered
    }

    private func refresh(forceReload: Bool) {
        let store = session.store
        let tracks = store.favoriteTracks
        let pagination = store.favoritesPagination
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme: ColorScheme = isDark ? .dark : .light
        let accentOption = AccentColorState.shared.option
        let accentNS = NSColor(accentOption.resolvedColor(for: colorScheme))
        let contrastFG = NSColor(accentOption.contrastingForeground(for: colorScheme))
        let scale = UIScaleState.shared.scale

        if pagination.isLoading && tracks.isEmpty {
            statusMode = .loading
        } else if let failure = pagination.failure, tracks.isEmpty {
            statusMode = .error
            statusIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            statusTitle.font = .systemFont(ofSize: 17, weight: .semibold)
            statusTitle.textColor = .labelColor
            LowercaseUI.setText(statusTitle, String(localized: "error.load_favorites"))
            LowercaseUI.setText(statusDetail, failure.message)
        } else if tracks.isEmpty {
            statusMode = .empty
            statusIcon.image = NSImage(systemSymbolName: "heart", accessibilityDescription: nil)
            statusTitle.font = .systemFont(ofSize: 17, weight: .semibold)
            statusTitle.textColor = .labelColor
            LowercaseUI.setText(statusTitle, String(localized: "empty.no_favorites"))
            LowercaseUI.setText(statusDetail, String(localized: "empty.no_favorites.description"))
        } else {
            statusMode = .none
        }

        if statusMode == .none, let failure = pagination.failure {
            showingInlineError = true
            LowercaseUI.setText(inlineErrorLabel, failure.message)
        } else {
            showingInlineError = false
        }

        let artSize = (132 * scale).rounded()
        let pinkShadow = NSColor(srgbRed: 0.94, green: 0.24, blue: 0.48, alpha: 1.0)
        headerView.configure(.init(
            kind: String(localized: "detail.kind.playlist"),
            title: String(localized: "nav.favorites"),
            metadata: metadataLine(
                localizedNumberString("metadata.tracks", max(pagination.total, tracks.count)),
                totalDuration(of: tracks),
            ),
            images: ImageSet(pathfinderSources: nil),
            placeholderSymbol: "heart.fill",
            customArtwork: Self.heartArtwork(size: artSize),
            customArtworkKey: "favorites-heart-\(Int(artSize))",
            customShadowColor: pinkShadow,
            playEnabled: !tracks.isEmpty,
            shuffleEnabled: !tracks.isEmpty,
            showLibraryButton: false,
            scale: scale,
            accentColor: accentNS,
            accentForeground: contrastFG,
            isDark: isDark,
        ))
        columnHeaderView.configure(
            columns: [.number, .album, .added],
            sortable: true,
            sortColumn: sortColumn,
            sortAscending: sortAscending,
            scale: scale,
            isDark: isDark,
        )

        let newRawRows = tracks.enumerated().map { idx, track in
            TrackTableRow(id: track.id, number: idx + 1, track: track, addedAt: store.favoriteAddedAt[track.id])
        }
        var hasher = Hasher()
        hasher.combine(newRawRows.count)
        hasher.combine(filterText)
        hasher.combine(sortColumn)
        hasher.combine(sortAscending)
        let count = newRawRows.count
        if count > 0 {
            let step = max(1, count / 16)
            var i = 0
            while i < count {
                let r = newRawRows[i]
                hasher.combine(r.id)
                hasher.combine(r.number)
                hasher.combine(r.addedAt)
                hasher.combine(r.track.isPlayable)
                i += step
            }
            let last = newRawRows[count - 1]
            hasher.combine(last.id)
            hasher.combine(last.number)
        }
        let nextRev = hasher.finalize()
        let rowsChanged = forceReload || nextRev != rowsRevision

        let oldCoordParent = tableCoordinator?.parent
        if rowsChanged {
            rawRows = newRawRows
            recomputeDisplayedRows()
            rowsRevision = nextRev
        }

        if let coord = tableCoordinator {
            let rep = makeRepresentable(
                rows: displayedRows,
                rowsRevision: nextRev,
                accentOption: accentOption,
                colorScheme: colorScheme,
            )
            let contextChanged = coord.lastContextKey != "favorites#"
            coord.lastContextKey = "favorites#"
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
        accentOption: AccentColorOption = AccentColorState.shared.option,
        colorScheme: ColorScheme = .dark,
    ) -> AppKitTrackTableRepresentable {
        AppKitTrackTableRepresentable(
            rows: rows,
            rowsRevision: rowsRevision,
            columns: [.number, .album, .added],
            currentSection: .favorites,
            selectionId: nil,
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
                guard let self else { return }
                Task {
                    await self.playbackViewModel.play(
                        uri: LikedSongs.uri,
                        trackIndex: row.number - 1,
                        startingAtUri: row.track.uri,
                    )
                }
            },
            onReorder: nil,
            onNewPlaylist: { [weak self] trackId in
                self?.onNewPlaylist?(trackId)
            },
        )
    }

    private func playFavorites(shuffled: Bool) {
        let tracks = session.store.favoriteTracks
        guard !tracks.isEmpty else { return }
        if shuffled {
            let uris = tracks.map(\.uri)
            Task { await playbackViewModel.playShuffled(uri: LikedSongs.uri, trackUris: uris) }
        } else {
            Task { await playbackViewModel.play(uri: LikedSongs.uri) }
        }
    }

    @objc private func handleRetryInitial() {
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.session.trackService.loadFavorites(forceRefresh: true)
            self.loadTask = nil
            self.refresh(forceReload: false)
        }
    }

    @objc private func handleRetryPagination() {
        loadAllTask?.cancel()
        loadAllTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.session.trackService.loadAllFavorites()
            self.loadAllTask = nil
            self.refresh(forceReload: false)
        }
    }
}
