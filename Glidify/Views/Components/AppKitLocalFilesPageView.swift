//
//  AppKitLocalFilesPageView.swift
//  Glidify
//
//  Pure-AppKit Local Files page reusing Album's exact AppKitDetailHeaderView (Liquid Glass
//  capsule buttons with spring hover/press), AppKitTrackColumnHeaderBar, and TrackNSTableView
//  (exact hover highlight, rounded pill selection, play overlay, artwork fade-in, context menu).
//

import AppKit
import Observation
import QuartzCore
import SwiftUI

@MainActor
@Observable
private final class LocalFilesFilterModel {
    var text = ""
    var scale: CGFloat = 1.0
}

private struct LocalFilesSearchPillBridge: View {
    @Bindable var model: LocalFilesFilterModel
    let onTextChanged: (String) -> Void

    var body: some View {
        TopBarSearchPill(
            text: $model.text,
            prompt: String(localized: "local.filter_placeholder"),
            scale: model.scale,
            isGlobalToolbar: false,
            onSubmit: {},
        )
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .onChange(of: model.text) { _, newValue in
            onTextChanged(newValue)
        }
    }
}

@MainActor
final class AppKitLocalFilesPageView: NSView, AppKitScrollHostedPage {
    private let store: AppStore
    private let trackService: TrackService
    private let playlistService: PlaylistService
    private let playbackViewModel: PlaybackViewModel
    private let navigationCoordinator: NavigationCoordinator
    private let library = LocalLibraryStore.shared

    private let headerView = AppKitDetailHeaderView()
    private let filterContainer = NSView()
    private let filterModel = LocalFilesFilterModel()
    private var filterPillHost: NSHostingView<LocalFilesSearchPillBridge>!
    private let rescanButton = AppKitCapsuleButton()
    private let columnHeaderView = AppKitTrackColumnHeaderBar()
    private let tableDivider = NSView()
    private let tableView = TrackNSTableView()

    // Empty state views (FlippedView so top->bottom coordinates match macOS layout)
    private let emptyContainer = FlippedView()
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptySubtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let emptyAddFolderBtn = AppKitCapsuleButton()
    private let emptyAddFilesBtn = AppKitCapsuleButton()

    // Drag-and-drop highlight overlay
    private let dropOverlay = NSView()
    private let dropOverlayBorder = CAShapeLayer()
    private let dropLabel = NSTextField(labelWithString: "")

    private weak var observedScrollView: NSScrollView?
    private var lastReportedHeight: CGFloat = 0
    private var isInLayoutPass = false
    var onHeightInvalidated: (() -> Void)?

    private var tableCoordinator: AppKitTrackTableRepresentable.Coordinator?
    private var filteredTracks: [LocalTrack] = []
    private var rows: [TrackTableRow] = []
    private var rowsRevision = 0
    private var filterQuery = ""
    private var isObserving = false
    private var observationGeneration: UInt64 = 0
    private var uiScale: CGFloat = 1.0
    private var foldersPopover: NSPopover?
    private var isDropActive = false

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }

    private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.includesUnit = true
        return f
    }()

    init(
        store: AppStore,
        trackService: TrackService,
        playlistService: PlaylistService,
        playbackViewModel: PlaybackViewModel,
        navigationCoordinator: NavigationCoordinator,
    ) {
        self.store = store
        self.trackService = trackService
        self.playlistService = playlistService
        self.playbackViewModel = playbackViewModel
        self.navigationCoordinator = navigationCoordinator
        super.init(frame: .zero)

        let pillView = LocalFilesSearchPillBridge(model: filterModel) { [weak self] newValue in
            guard let self, self.filterQuery != newValue else { return }
            self.filterQuery = newValue
            self.refresh(forceReload: true)
        }
        let host = NSHostingView(rootView: pillView)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.masksToBounds = false
        filterPillHost = host

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        registerForDraggedTypes([.fileURL])

        configureAppKitTrackTableView(tableView)
        addSubview(headerView)
        addSubview(filterContainer)
        filterContainer.addSubview(filterPillHost)
        filterContainer.addSubview(rescanButton)
        addSubview(columnHeaderView)
        addSubview(tableDivider)
        addSubview(tableView)
        addSubview(emptyContainer)
        addSubview(dropOverlay)

        filterContainer.wantsLayer = true
        filterContainer.layer?.masksToBounds = false

        rescanButton.target = self
        rescanButton.action = #selector(handleRescan)

        headerView.onPlay = { [weak self] in
            guard let self, let first = self.filteredTracks.first else { return }
            self.playbackViewModel.playLocal(track: first, in: self.filteredTracks, shuffled: false)
        }
        headerView.onShuffle = { [weak self] in
            guard let self, !self.filteredTracks.isEmpty else { return }
            self.playbackViewModel.playLocalShuffled(in: self.filteredTracks)
        }
        headerView.onAddTracks = { [weak self] in
            self?.library.presentAddFilesOrFoldersPanel()
        }
        headerView.onToggleLibrary = { [weak self] in
            self?.toggleFoldersPopover()
        }

        // Empty state
        emptyContainer.wantsLayer = true
        emptyIconView.image = NSImage(systemSymbolName: "music.note.house", accessibilityDescription: nil)
        emptyIconView.symbolConfiguration = .init(pointSize: 34, weight: .light)
        emptyIconView.contentTintColor = .secondaryLabelColor.withAlphaComponent(0.62)
        LowercaseUI.setText(emptyTitleLabel, String(localized: "local.empty_title"))
        emptyTitleLabel.font = .systemFont(ofSize: 18, weight: .semibold)
        emptyTitleLabel.alignment = .center
        emptyTitleLabel.textColor = .labelColor.withAlphaComponent(0.92)
        LowercaseUI.setText(emptySubtitleLabel, String(localized: "local.empty_subtitle"))
        emptySubtitleLabel.font = .systemFont(ofSize: 12.5)
        emptySubtitleLabel.alignment = .center
        emptySubtitleLabel.textColor = .secondaryLabelColor.withAlphaComponent(0.85)
        emptySubtitleLabel.maximumNumberOfLines = 2
        for lbl in [emptyTitleLabel, emptySubtitleLabel] {
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.isBezeled = false
            lbl.drawsBackground = false
        }
        emptyAddFolderBtn.target = self
        emptyAddFolderBtn.action = #selector(handleAddFolder)
        emptyAddFilesBtn.target = self
        emptyAddFilesBtn.action = #selector(handleAddFiles)
        for v: NSView in [emptyIconView, emptyTitleLabel, emptySubtitleLabel, emptyAddFolderBtn, emptyAddFilesBtn] {
            emptyContainer.addSubview(v)
        }

        // Drag overlay
        dropOverlay.wantsLayer = true
        dropOverlay.isHidden = true
        dropOverlay.layer?.cornerRadius = 16
        dropOverlayBorder.fillColor = NSColor.clear.cgColor
        dropOverlayBorder.lineWidth = 2.0
        dropOverlayBorder.lineDashPattern = [8, 6]
        dropOverlay.layer?.addSublayer(dropOverlayBorder)
        LowercaseUI.setText(dropLabel, String(localized: "local.drop_hint"))
        dropLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        dropLabel.alignment = .center
        dropLabel.isEditable = false
        dropLabel.isSelectable = false
        dropLabel.isBezeled = false
        dropLabel.drawsBackground = false
        dropOverlay.addSubview(dropLabel)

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
        refresh(forceReload: true)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        refresh(forceReload: false)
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
        let s = uiScale
        let padX = (28 * s).rounded()

        let headerH = headerView.preferredHeight(width: W, scale: s)
        headerView.frame = NSRect(x: 0, y: 0, width: W, height: headerH)
        var y = headerH

        let hasAnyTracks = !library.tracks.isEmpty
        var bodyH: CGFloat = 0

        if hasAnyTracks {
            emptyContainer.isHidden = true
            filterContainer.isHidden = false
            let filterH = (42 * s).rounded()
            filterContainer.frame = NSRect(x: 0, y: y, width: W, height: filterH)
            filterModel.scale = s
            let fieldW = min(340 * s, max(180, W - padX * 2 - (library.folders.isEmpty ? 0 : 122 * s)))
            let pillH = (40 * s).rounded()
            filterPillHost.frame = NSRect(x: padX - 6, y: ((filterH - pillH) * 0.5).rounded(), width: fieldW + 12, height: pillH)
            if !library.folders.isEmpty {
                rescanButton.isHidden = false
                let btnW = rescanButton.preferredWidth()
                rescanButton.frame = NSRect(x: W - padX - btnW, y: ((filterH - (30 * s).rounded()) * 0.5).rounded(), width: btnW, height: (30 * s).rounded())
            } else {
                rescanButton.isHidden = true
            }
            y += filterH + (10 * s).rounded()

            if !rows.isEmpty {
                columnHeaderView.isHidden = false
                tableDivider.isHidden = false
                tableView.isHidden = false

                let colHeaderH = (28 * s).rounded()
                let hairline = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)
                let rowStride = (48 * s).rounded() + 2
                let tableH = CGFloat(rows.count) * rowStride

                columnHeaderView.frame = NSRect(x: 0, y: y, width: W, height: colHeaderH)
                y += colHeaderH
                tableDivider.frame = NSRect(x: 0, y: y, width: W, height: hairline)
                y += hairline + 8
                tableView.frame = NSRect(x: 0, y: y, width: W, height: tableH)
                bodyH = filterH + (10 * s).rounded() + colHeaderH + hairline + 8 + tableH + 24
            } else {
                columnHeaderView.isHidden = true
                tableDivider.isHidden = true
                tableView.isHidden = true
                bodyH = filterH + 64
            }
        } else {
            filterContainer.isHidden = true
            columnHeaderView.isHidden = true
            tableDivider.isHidden = true
            tableView.isHidden = true
            emptyContainer.isHidden = false

            let emptyH: CGFloat = 210 * s
            emptyContainer.frame = NSRect(x: 0, y: y + 36 * s, width: W, height: emptyH)
            let iconY: CGFloat = 12 * s
            emptyIconView.frame = NSRect(x: (W - 44 * s) * 0.5, y: iconY, width: 44 * s, height: 38 * s)
            let titleSz = emptyTitleLabel.fittingSize
            let titleY = iconY + 38 * s + 14 * s
            emptyTitleLabel.frame = NSRect(x: padX, y: titleY, width: W - padX * 2, height: titleSz.height)
            let subW = min(380 * s, W - padX * 2)
            let subSz = emptySubtitleLabel.sizeThatFits(NSSize(width: subW, height: 60))
            let subY = titleY + titleSz.height + 6 * s
            emptySubtitleLabel.frame = NSRect(x: (W - subW) * 0.5, y: subY, width: subW, height: subSz.height)
            let btnY = subY + subSz.height + 20 * s
            let fW = emptyAddFolderBtn.preferredWidth()
            let aW = emptyAddFilesBtn.preferredWidth()
            let gap: CGFloat = 10 * s
            let totalBtnW = fW + gap + aW
            emptyAddFolderBtn.frame = NSRect(x: (W - totalBtnW) * 0.5, y: btnY, width: fW, height: (32 * s).rounded())
            emptyAddFilesBtn.frame = NSRect(x: (W - totalBtnW) * 0.5 + fW + gap, y: btnY, width: aW, height: (32 * s).rounded())
            bodyH = emptyH + 52 * s
        }

        let totalH = headerH + bodyH + 24
        let overlayRect = NSRect(x: 12, y: 12, width: max(0, W - 24), height: max(0, totalH - 24))
        dropOverlay.frame = overlayRect
        dropOverlayBorder.frame = dropOverlay.bounds
        dropOverlayBorder.path = CGPath(roundedRect: dropOverlay.bounds, cornerWidth: 16, cornerHeight: 16, transform: nil)
        let dlSz = dropLabel.fittingSize
        dropLabel.frame = NSRect(x: (overlayRect.width - dlSz.width) * 0.5, y: min(140, overlayRect.height * 0.4), width: dlSz.width, height: dlSz.height)
        return totalH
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
        let accent = NSColor(AccentColorState.shared.option.resolvedColor(for: isDark ? .dark : .light))
        dropOverlay.layer?.backgroundColor = accent.withAlphaComponent(0.10).cgColor
        dropOverlayBorder.strokeColor = accent.withAlphaComponent(0.85).cgColor
        dropLabel.textColor = .labelColor
    }

    private static var cachedLocalArtwork: [Int: NSImage] = [:]

    private static func localFilesArtwork(size: CGFloat) -> NSImage {
        let key = Int(size.rounded())
        if let hit = cachedLocalArtwork[key] { return hit }
        let side = CGFloat(key)
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: 10 * (side / 132.0), yRadius: 10 * (side / 132.0))
            path.addClip()
            if let gradient = NSGradient(
                starting: NSColor(srgbRed: 0.36, green: 0.365, blue: 0.38, alpha: 1.0),
                ending: NSColor(srgbRed: 0.24, green: 0.245, blue: 0.26, alpha: 1.0),
            ) {
                gradient.draw(in: rect, angle: -45)
            }
            let symSize = 54.0 * (side / 132.0)
            let cfg = NSImage.SymbolConfiguration(pointSize: symSize, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white.withAlphaComponent(0.90)]))
            if let sym = NSImage(systemSymbolName: "internaldrive.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg)
            {
                let sSize = sym.size
                let drawRect = NSRect(
                    x: (rect.width - sSize.width) * 0.5,
                    y: (rect.height - sSize.height) * 0.5,
                    width: sSize.width,
                    height: sSize.height,
                )
                sym.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
            return true
        }
        img.isTemplate = false
        cachedLocalArtwork[key] = img
        return img
    }

    // MARK: - Observation

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        observeNext(generation: observationGeneration)
    }

    private func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            _ = self.library.tracks
            _ = self.library.folders
            _ = self.library.isScanning
            _ = self.playbackViewModel.currentTrackUri
            _ = self.playbackViewModel.isPlaying
            _ = AccentColorState.shared.option
            _ = UIScaleState.shared.scale
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                self.refresh(forceReload: false)
                self.observeNext(generation: generation)
            }
        }
    }

    // MARK: - Refresh

    private func refresh(forceReload: Bool) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme: ColorScheme = isDark ? .dark : .light
        let accentOption = AccentColorState.shared.option
        let accentNS = NSColor(accentOption.resolvedColor(for: colorScheme))
        let contrastFG = NSColor(accentOption.contrastingForeground(for: colorScheme))
        let scale = UIScaleState.shared.scale

        let q = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [LocalTrack] = if q.isEmpty {
            library.tracks
        } else {
            library.tracks.filter {
                $0.title.localizedCaseInsensitiveContains(q)
                    || $0.artist.localizedCaseInsensitiveContains(q)
                    || $0.album.localizedCaseInsensitiveContains(q)
                    || $0.formatLabel.localizedCaseInsensitiveContains(q)
            }
        }
        filteredTracks = filtered

        let count = library.tracks.count
        let mins = max(0, library.totalDurationMs / 60_000)
        let sizeStr = Self.sizeFormatter.string(fromByteCount: library.totalSizeBytes)
        let metaText = String(localized: "local.summary \(count) \(mins) \(sizeStr)")

        let artSize = (132 * scale).rounded()
        let greyShadow = NSColor(srgbRed: 0.24, green: 0.25, blue: 0.28, alpha: 1.0)
        headerView.configure(.init(
            kind: String(localized: "local.eyebrow"),
            title: String(localized: "nav.local_files"),
            metadata: metaText,
            metadataIsLoading: library.isScanning && library.tracks.isEmpty,
            images: .empty,
            placeholderSymbol: "internaldrive.fill",
            customArtwork: Self.localFilesArtwork(size: artSize),
            customArtworkKey: "local-files-grey-icon-\(Int(artSize))",
            customShadowColor: greyShadow,
            playEnabled: !filtered.isEmpty,
            shuffleEnabled: !filtered.isEmpty,
            showLibraryButton: !library.folders.isEmpty,
            libraryEnabled: true,
            libraryTitle: String(localized: "local.folders_count \(library.folders.count)"),
            librarySymbol: "folder",
            showAddTracksButton: true,
            addTracksEnabled: true,
            addTracksTitle: String(localized: "local.add_files"),
            scale: scale,
            accentColor: accentNS,
            accentForeground: contrastFG,
            isDark: isDark,
        ))

        let primaryFill = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.16 : 0.10)
        let primaryHover = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.24 : 0.15)
        let secondaryHover = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.08 : 0.05)

        rescanButton.configure(
            title: String(localized: "local.rescan"),
            symbol: "arrow.clockwise",
            fill: .clear,
            hoverFill: secondaryHover,
            foreground: .labelColor,
            border: .clear,
            isDark: isDark,
            scale: scale * 0.92,
        )
        rescanButton.alphaValue = library.isScanning ? 0.45 : 1.0

        emptyAddFolderBtn.configure(
            title: String(localized: "local.add_folder"),
            symbol: "folder.badge.plus",
            fill: primaryFill,
            hoverFill: primaryHover,
            foreground: .labelColor,
            border: .clear,
            isDark: isDark,
            scale: scale,
        )
        emptyAddFilesBtn.configure(
            title: String(localized: "local.add_files"),
            symbol: "plus",
            fill: .clear,
            hoverFill: secondaryHover,
            foreground: .labelColor,
            border: .clear,
            isDark: isDark,
            scale: scale,
        )

        columnHeaderView.configure(
            columns: [.number, .album],
            sortable: false,
            sortColumn: .number,
            sortAscending: true,
            scale: scale,
            isDark: isDark,
        )

        let newRows = filtered.enumerated().map { idx, track in
            TrackTableRow(id: track.id, number: idx + 1, track: track.asTrack)
        }
        var hasher = Hasher()
        hasher.combine(newRows.count)
        for r in newRows {
            hasher.combine(r.track.id)
            hasher.combine(r.track.name)
            hasher.combine(r.track.artistName)
            hasher.combine(r.track.images.variants.first?.url)
        }
        let nextRev = hasher.finalize()
        let rowsChanged = forceReload || nextRev != rowsRevision

        let oldParent = tableCoordinator?.parent
        rows = newRows
        rowsRevision = nextRev

        if let coord = tableCoordinator {
            let rep = makeRepresentable(rows: newRows, rowsRevision: nextRev, accentOption: accentOption, colorScheme: colorScheme)
            coord.lastContextKey = "localFiles"
            coord.parent = rep
            if rowsChanged {
                tableView.reloadData()
            } else if let old = oldParent {
                if old.accentOption != accentOption || old.colorScheme != colorScheme {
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
            columns: [.number, .album],
            currentSection: .localFiles,
            selectionId: "local",
            sortable: false,
            sortColumn: .number,
            sortAscending: true,
            isInListOrder: true,
            currentRowId: nil,
            playingUri: playbackViewModel.currentTrackUri,
            isPlaybackActive: playbackViewModel.isPlaying,
            favoriteTrackIds: [],
            uiScale: uiScale,
            accentOption: accentOption,
            colorScheme: colorScheme,
            selectedArtistId: nil,
            selectedAlbumId: nil,
            scrollTriggerId: nil,
            canReorder: false,
            store: store,
            trackService: trackService,
            playlistService: playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            onPlayRow: { [weak self] row in
                guard let self, let local = self.library.track(forId: row.track.id) else { return }
                if self.playbackViewModel.isPlayingLocal,
                   self.playbackViewModel.currentLocalTrack?.id == local.id
                {
                    if self.playbackViewModel.isPlaying {
                        self.playbackViewModel.pause()
                    } else {
                        self.playbackViewModel.resume()
                    }
                } else {
                    self.playbackViewModel.playLocal(track: local, in: self.filteredTracks, shuffled: false)
                }
            },
            onReorder: nil,
            onNewPlaylist: { _ in },
        )
    }

    @objc private func handleRescan() {
        guard !library.isScanning else { return }
        library.rescanAllFolders()
    }

    @objc private func handleAddFolder() {
        library.presentAddFolderPanel()
    }

    @objc private func handleAddFiles() {
        library.presentAddFilesOrFoldersPanel()
    }

    // MARK: - Folders Popover

    private func toggleFoldersPopover() {
        if let existing = foldersPopover, existing.isShown {
            existing.close()
            foldersPopover = nil
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        let root = LocalFoldersPopoverSwiftUIView(library: library)
        popover.contentViewController = NSHostingController(rootView: root)
        popover.show(relativeTo: headerView.bounds, of: headerView, preferredEdge: .maxY)
        foldersPopover = popover
    }

    // MARK: - Drag & Drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasFileURLs(in: sender.draggingPasteboard) else { return [] }
        setDropOverlayVisible(true)
        return .copy
    }

    override func draggingExited(_: NSDraggingInfo?) {
        setDropOverlayVisible(false)
    }

    override func draggingEnded(_: NSDraggingInfo) {
        setDropOverlayVisible(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropOverlayVisible(false)
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        library.addURLs(urls)
        return true
    }

    private func hasFileURLs(in pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    private func setDropOverlayVisible(_ visible: Bool) {
        guard isDropActive != visible else { return }
        isDropActive = visible
        dropOverlay.isHidden = !visible
    }
}

private struct LocalFoldersPopoverSwiftUIView: View {
    let library: LocalLibraryStore

    private static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.includesUnit = true
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("local.folders_title")
                    .font(.headline)
                Spacer()
                Button {
                    library.presentAddFolderPanel()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
            }
            Divider()
            ForEach(library.folders) { folder in
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: folder.displayName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(verbatim: "\(library.trackCount(inFolder: folder.id)) · \(Self.formatter.string(fromByteCount: library.sizeBytes(inFolder: folder.id)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 10)
                    Button {
                        library.revealInFinder(folder: folder)
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    Button {
                        library.rescanFolder(id: folder.id)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    Button(role: .destructive) {
                        library.removeFolder(id: folder.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 300, maxWidth: 380)
    }
}
