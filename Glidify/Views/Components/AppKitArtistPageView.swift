//
//  AppKitArtistPageView.swift
//  Glidify
//
//  Pure-AppKit Artist detail page (circular header + clipped animated Popular TrackNSTableView
//  + deterministic single-pass AppKitDiscographyGridView with zero LazyVGrid row pop-in).
//

import AppKit
import Observation
import QuartzCore
import SwiftUI

@MainActor
final class AppKitArtistPageView: NSView, AppKitScrollHostedPage {
    private enum DiscographyGroup: Int, CaseIterable {
        case albums = 0
        case singles = 1
        case compilations = 2

        func contains(_ album: Album) -> Bool {
            switch self {
            case .albums: !Self.singles.contains(album) && !Self.compilations.contains(album)
            case .singles: album.albumType == "single" || album.albumType == "ep"
            case .compilations: album.albumType == "compilation"
            }
        }

        var title: String {
            switch self {
            case .albums: String(localized: "artist.discography.albums")
            case .singles: String(localized: "artist.discography.singles")
            case .compilations: String(localized: "artist.discography.compilations")
            }
        }
    }

    private let session: LoggedInSession
    private let playbackViewModel: PlaybackViewModel
    private let navigationCoordinator: NavigationCoordinator

    private let headerView = AppKitDetailHeaderView()
    private let headerSkeleton = AppKitDetailHeaderSkeletonView()
    private let showMoreButton = NSButton()
    private lazy var popularHeaderView = AppKitSectionHeaderView(title: String(localized: "artist.popular"), trailing: showMoreButton)
    private let popularClipView = FlippedView()
    private let tableView = TrackNSTableView()
    private let popularSkeleton = AppKitTrackTableSkeletonView()
    private let groupControl = AppKitNativeSegmentedControl(
        labels: DiscographyGroup.allCases.map(\.title),
        style: .glassPill,
    )
    private lazy var discographyHeaderView = AppKitSectionHeaderView(title: String(localized: "artist.discography"), trailing: groupControl)
    private let discographyGrid = AppKitDiscographyGridView()
    private let discographySkeleton = AppKitCardGridSkeletonView()
    private let crossfader = AppKitSkeletonCrossfader()
    private let emptyDiscographyLabel = NSTextField(labelWithString: String(localized: "artist.discography.empty"))
    private let statusLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton()
    private weak var observedScrollView: NSScrollView?
    private var lastReportedHeight: CGFloat = 0
    private var isInLayoutPass = false
    var onHeightInvalidated: (() -> Void)?

    private var tableCoordinator: AppKitTrackTableRepresentable.Coordinator?
    private var artistId: String?
    var currentArtistId: String? { artistId }
    private var isLoadingAlbums = false
    private var failureMessage: String?
    private var showAllPopular = false
    private var pickedGroup: DiscographyGroup?
    private var rows: [TrackTableRow] = []
    private var rowsRevision = 0
    private var lastLoadedArtistId: String?
    private var lastFavoriteHash = 0
    private var lastResolvedPaletteKey: String?
    private var lastReleasesKey = ""
    private var discographyFadeGen: UInt64 = 0
    private var isDiscographyFadingEmpty = false
    private var isDiscographyFadingIn = false
    private var loadTask: Task<Void, Never>?
    private var favoriteTask: Task<Void, Never>?
    private var paletteTask: Task<Void, Never>?
    private var isObserving = false
    private var needsRefreshWhenVisible = false
    private var observationGeneration: UInt64 = 0
    private var observers: [NSObjectProtocol] = []
    private var lastDocumentWidth: CGFloat = 0

    // Display-synced smooth height animation for Show More / Show Less
    private final class AnimProxy: NSObject {
        weak var owner: AppKitArtistPageView?
        @objc func tick(_ link: CADisplayLink) {
            owner?.stepPopularHeight(link)
        }
    }

    private lazy var animProxy = AnimProxy()
    private var heightLink: CADisplayLink?
    private var currentPopularHeight: CGFloat = 0
    private var animStartHeight: CGFloat = 0
    private var animTargetHeight: CGFloat = 0
    private var animStartTime: CFTimeInterval = 0
    private var animDuration: CFTimeInterval = 0.28

    private var uiScale: CGFloat = 1.0

    var onNewPlaylist: ((String) -> Void)?
    var onArtistSelectionChanged: ((String?) -> Void)?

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

        showMoreButton.isBordered = false
        showMoreButton.refusesFirstResponder = true
        showMoreButton.target = self
        showMoreButton.action = #selector(handleToggleShowAll)

        groupControl.onSelect = { [weak self] idx in
            guard let self, let next = DiscographyGroup(rawValue: idx) else { return }
            self.pickedGroup = next
            self.refresh(forceReload: false, animateGrid: true)
        }
        groupControl.onSizeChanged = { [weak self] in
            self?.discographyHeaderView.needsLayout = true
        }

        popularClipView.wantsLayer = true
        popularClipView.layer?.masksToBounds = true
        popularClipView.addSubview(tableView)

        discographyGrid.onOpenAlbum = { [weak self] albumId in
            self?.navigationCoordinator.navigateToAlbumSection(albumId: albumId)
        }

        emptyDiscographyLabel.isEditable = false
        emptyDiscographyLabel.isSelectable = false
        emptyDiscographyLabel.isBezeled = false
        emptyDiscographyLabel.drawsBackground = false
        emptyDiscographyLabel.textColor = .secondaryLabelColor
        emptyDiscographyLabel.font = .systemFont(ofSize: 13)
        emptyDiscographyLabel.wantsLayer = true
        emptyDiscographyLabel.isHidden = true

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

        addSubview(headerView)
        addSubview(headerSkeleton)
        addSubview(popularHeaderView)
        addSubview(popularClipView)
        addSubview(popularSkeleton)
        addSubview(discographyHeaderView)
        addSubview(discographyGrid)
        addSubview(discographySkeleton)
        addSubview(emptyDiscographyLabel)
        addSubview(statusLabel)
        addSubview(retryButton)

        headerView.onPlay = { [weak self] in self?.playArtist() }
        headerView.onToggleLibrary = { [weak self] in self?.toggleFollow() }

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
        animProxy.owner = self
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
            refresh(forceReload: false, animateGrid: false)
        } else {
            stopHeightAnimation()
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
        refresh(forceReload: false, animateGrid: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        refresh(forceReload: false, animateGrid: false)
    }

    func setInsets(barHeight _: CGFloat, dockClearance _: CGFloat, uiScale: CGFloat) {
        setPageScale(uiScale)
    }

    func updateArtist(id: String?) {
        guard artistId != id else { return }
        stopHeightAnimation()
        artistId = id
        lastLoadedArtistId = nil
        failureMessage = nil
        lastResolvedPaletteKey = nil
        lastReleasesKey = ""
        showAllPopular = false
        pickedGroup = nil
        currentPopularHeight = 0
        loadTask?.cancel()
        favoriteTask?.cancel()
        paletteTask?.cancel()
        cancelDiscographyFade()
        crossfader.cancelAll(restoring: [headerView, headerSkeleton, popularClipView, popularSkeleton, showMoreButton, discographyGrid, discographySkeleton, emptyDiscographyLabel])
        if let enc = enclosingScrollView {
            enc.contentView.scroll(to: NSPoint(x: 0, y: -enc.contentInsets.top))
            enc.reflectScrolledClipView(enc.contentView)
        }

        if let id {
            let needsLoad = session.store.artistAlbumIds[id] == nil
            isLoadingAlbums = needsLoad
            refresh(forceReload: true, animateGrid: false)
            loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.session.artistService.ensureArtistLoaded(artistId: id)
                    self.failureMessage = nil
                } catch {
                    if !isCancellation(error) {
                        self.failureMessage = LoadFailure(error).message
                    }
                }
                guard !Task.isCancelled, self.artistId == id else { return }
                self.isLoadingAlbums = false
                self.refresh(forceReload: false, animateGrid: true)
            }
        } else {
            isLoadingAlbums = false
            refresh(forceReload: true, animateGrid: false)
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

    private func targetPopularHeight(scale s: CGFloat) -> CGFloat {
        let rowStride = (48 * s).rounded() + 2
        let visibleCount = showAllPopular ? rows.count : min(5, rows.count)
        return CGFloat(visibleCount) * rowStride
    }

    func layoutDocumentForWidth(_ W: CGFloat) -> CGFloat {
        isInLayoutPass = true
        defer { isInLayoutPass = false }
        lastDocumentWidth = W
        let s = uiScale
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let wasHeaderSkeletonVisible = !headerSkeleton.isHidden && !crossfader.isFadingOut(headerSkeleton)
        let wasPopularSkeletonVisible = !popularSkeleton.isHidden && !crossfader.isFadingOut(popularSkeleton)
        let wasDiscographySkeletonVisible = !discographySkeleton.isHidden && !crossfader.isFadingOut(discographySkeleton)
        let showHeaderSkeleton = headerView.isHidden && isLoadingAlbums && failureMessage == nil
        let headerH: CGFloat
        if showHeaderSkeleton {
            headerSkeleton.isHidden = false
            headerSkeleton.alphaValue = 1
            headerSkeleton.configure(circularArtwork: true, scale: s, isDark: isDark)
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
        let rowStride = (48 * s).rounded() + 2
        let fullTableH = CGFloat(rows.count) * rowStride
        let showPopular = !rows.isEmpty
        let showPopularSkeleton = rows.isEmpty && isLoadingAlbums && failureMessage == nil
        if heightLink == nil {
            currentPopularHeight = showPopular ? targetPopularHeight(scale: s) : 0
        }

        var y = headerH

        if showPopular {
            popularHeaderView.isHidden = false
            popularClipView.isHidden = false
            let ph = popularHeaderView.preferredHeight(scale: s)
            popularHeaderView.frame = NSRect(x: 0, y: y, width: W, height: ph)
            y += ph + 4
            popularClipView.frame = NSRect(x: 0, y: y, width: W, height: max(0, currentPopularHeight))
            let tf = NSRect(x: 0, y: 0, width: W, height: fullTableH)
            if tableView.frame != tf {
                tableView.frame = tf
            }
            if wasPopularSkeletonVisible {
                popularSkeleton.frame = NSRect(x: 0, y: y, width: W, height: popularSkeleton.preferredHeight(scale: s))
                let targets: [NSView] = showMoreButton.isHidden ? [popularClipView] : [popularClipView, showMoreButton]
                crossfader.crossfade(from: popularSkeleton, to: targets)
            } else if !crossfader.isFadingOut(popularSkeleton) {
                popularSkeleton.isHidden = true
            }
            y += max(0, currentPopularHeight) + 4
        } else if showPopularSkeleton {
            popularHeaderView.isHidden = false
            popularClipView.isHidden = true
            popularSkeleton.isHidden = false
            popularSkeleton.alphaValue = 1
            showMoreButton.isHidden = true
            let ph = popularHeaderView.preferredHeight(scale: s)
            popularHeaderView.frame = NSRect(x: 0, y: y, width: W, height: ph)
            y += ph + 4
            popularSkeleton.configure(
                rowCount: 5,
                showArtwork: true,
                showNumber: true,
                showHeaderBar: false,
                showAlbumColumn: true,
                showPlaysColumn: true,
                showDurationColumn: true,
                scale: s,
                isDark: isDark,
            )
            let psh = popularSkeleton.preferredHeight(scale: s)
            popularSkeleton.frame = NSRect(x: 0, y: y, width: W, height: psh)
            y += psh + 4
        } else {
            popularHeaderView.isHidden = true
            popularClipView.isHidden = true
            if !crossfader.isFadingOut(popularSkeleton) {
                popularSkeleton.isHidden = true
            }
        }

        let dh = discographyHeaderView.preferredHeight(scale: s)
        discographyHeaderView.frame = NSRect(x: 0, y: y, width: W, height: dh)
        y += dh

        let filteredCount = discographyGrid.itemCount
        if isDiscographyFadingEmpty {
            discographyGrid.isHidden = false
            emptyDiscographyLabel.isHidden = false
            statusLabel.isHidden = true
            retryButton.isHidden = true
            if !crossfader.isFadingOut(discographySkeleton) {
                discographySkeleton.isHidden = true
            }
            let gridH = discographyGrid.preferredHeight(width: W, scale: s)
            let gf = NSRect(x: 0, y: y, width: W, height: gridH)
            if discographyGrid.frame != gf {
                discographyGrid.frame = gf
            }
            emptyDiscographyLabel.frame = NSRect(x: 28 * s, y: y + 8, width: max(40, W - 56 * s), height: 22)
            y += max(40, gridH)
        } else if filteredCount > 0 {
            discographyGrid.isHidden = false
            if !isDiscographyFadingIn {
                emptyDiscographyLabel.isHidden = true
            } else {
                emptyDiscographyLabel.frame = NSRect(x: 28 * s, y: y + 8, width: max(40, W - 56 * s), height: 22)
            }
            statusLabel.isHidden = true
            retryButton.isHidden = true
            let gridH = discographyGrid.preferredHeight(width: W, scale: s)
            let gf = NSRect(x: 0, y: y, width: W, height: gridH)
            if discographyGrid.frame != gf {
                discographyGrid.frame = gf
            }
            if wasDiscographySkeletonVisible {
                discographySkeleton.frame = NSRect(x: 0, y: y, width: W, height: discographySkeleton.preferredHeight(width: W, scale: s))
                crossfader.crossfade(from: discographySkeleton, to: [discographyGrid])
            } else if !crossfader.isFadingOut(discographySkeleton) {
                discographySkeleton.isHidden = true
            }
            y += gridH
        } else if isLoadingAlbums && failureMessage == nil {
            discographyGrid.isHidden = true
            discographySkeleton.isHidden = false
            discographySkeleton.alphaValue = 1
            emptyDiscographyLabel.isHidden = true
            statusLabel.isHidden = true
            retryButton.isHidden = true
            discographySkeleton.configure(count: 12, scale: s, isDark: isDark)
            let skelH = discographySkeleton.preferredHeight(width: W, scale: s)
            discographySkeleton.frame = NSRect(x: 0, y: y, width: W, height: skelH)
            y += skelH
        } else if failureMessage != nil {
            discographyGrid.isHidden = true
            if !crossfader.isFadingOut(discographySkeleton) {
                discographySkeleton.isHidden = true
            }
            emptyDiscographyLabel.isHidden = true
            statusLabel.isHidden = false
            retryButton.isHidden = false
            LowercaseUI.setText(statusLabel, failureMessage ?? "")
            let sz = statusLabel.fittingSize
            let lw = min(W - 56, sz.width)
            statusLabel.frame = NSRect(x: (W - lw) * 0.5, y: y + 24, width: lw, height: sz.height)
            y += 24 + sz.height + 16
            let bw: CGFloat = 110
            retryButton.frame = NSRect(x: (W - bw) * 0.5, y: y, width: bw, height: 30)
            y += 42
        } else {
            discographyGrid.isHidden = true
            if !crossfader.isFadingOut(discographySkeleton) {
                discographySkeleton.isHidden = true
            }
            emptyDiscographyLabel.isHidden = false
            statusLabel.isHidden = true
            retryButton.isHidden = true
            emptyDiscographyLabel.frame = NSRect(x: 28 * s, y: y + 8, width: max(40, W - 56 * s), height: 22)
            y += 40
        }

        return y + 28
    }

    private func cancelDiscographyFade() {
        discographyFadeGen &+= 1
        isDiscographyFadingEmpty = false
        isDiscographyFadingIn = false
        discographyGrid.layer?.removeAnimation(forKey: "discographyFade")
        emptyDiscographyLabel.layer?.removeAnimation(forKey: "discographyFade")
        discographyGrid.alphaValue = 1
        discographyGrid.layer?.opacity = 1
        emptyDiscographyLabel.alphaValue = 1
        emptyDiscographyLabel.layer?.opacity = 1
    }

    private func startDiscographyFadeToEmpty(scale s: CGFloat, isDark: Bool) {
        discographyFadeGen &+= 1
        let gen = discographyFadeGen
        let duration: CFTimeInterval = 0.22
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)

        let gridStart: Float = discographyGrid.isHidden
            ? 0
            : (discographyGrid.layer?.presentation()?.opacity ?? discographyGrid.layer?.opacity ?? 1)
        let emptyStart: Float = emptyDiscographyLabel.isHidden
            ? 0
            : (emptyDiscographyLabel.layer?.presentation()?.opacity ?? emptyDiscographyLabel.layer?.opacity ?? 0)

        isDiscographyFadingEmpty = true
        isDiscographyFadingIn = false
        discographyGrid.layer?.removeAnimation(forKey: "discographyFade")
        emptyDiscographyLabel.layer?.removeAnimation(forKey: "discographyFade")

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        discographyGrid.isHidden = false
        emptyDiscographyLabel.isHidden = false
        discographyGrid.alphaValue = 0
        discographyGrid.layer?.opacity = 0
        emptyDiscographyLabel.alphaValue = 1
        emptyDiscographyLabel.layer?.opacity = 1
        CATransaction.commit()

        let now = CACurrentMediaTime()
        let outAnim = CABasicAnimation(keyPath: "opacity")
        outAnim.fromValue = gridStart
        outAnim.toValue = Float(0)
        outAnim.beginTime = now
        outAnim.duration = duration
        outAnim.timingFunction = timing
        discographyGrid.layer?.add(outAnim, forKey: "discographyFade")

        let inAnim = CABasicAnimation(keyPath: "opacity")
        inAnim.fromValue = emptyStart
        inAnim.toValue = Float(1)
        inAnim.beginTime = now
        inAnim.duration = duration
        inAnim.timingFunction = timing
        emptyDiscographyLabel.layer?.add(inAnim, forKey: "discographyFade")

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int((duration + 0.04) * 1000)))
            guard let self, self.discographyFadeGen == gen else { return }
            self.isDiscographyFadingEmpty = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.discographyGrid.configure(albums: [], scale: s, isDark: isDark, animated: false)
            self.discographyGrid.isHidden = true
            self.discographyGrid.alphaValue = 1
            self.discographyGrid.layer?.opacity = 1
            self.emptyDiscographyLabel.alphaValue = 1
            self.emptyDiscographyLabel.layer?.opacity = 1
            CATransaction.commit()
            if self.bounds.width > 20 {
                let h = self.layoutDocumentForWidth(self.bounds.width)
                self.notifyHeightIfNeeded(h)
            }
        }
    }

    private func startDiscographyFadeFromEmpty(albums: [Album], scale s: CGFloat, isDark: Bool) {
        discographyFadeGen &+= 1
        let gen = discographyFadeGen
        let duration: CFTimeInterval = 0.22
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)

        let gridStart: Float = discographyGrid.isHidden
            ? 0
            : (discographyGrid.layer?.presentation()?.opacity ?? discographyGrid.layer?.opacity ?? 0)
        let emptyStart: Float = emptyDiscographyLabel.isHidden
            ? 0
            : (emptyDiscographyLabel.layer?.presentation()?.opacity ?? emptyDiscographyLabel.layer?.opacity ?? 1)

        isDiscographyFadingEmpty = false
        isDiscographyFadingIn = true
        discographyGrid.layer?.removeAnimation(forKey: "discographyFade")
        emptyDiscographyLabel.layer?.removeAnimation(forKey: "discographyFade")

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        discographyGrid.configure(albums: albums, scale: s, isDark: isDark, animated: false)
        discographyGrid.isHidden = false
        if bounds.width > 20 {
            _ = layoutDocumentForWidth(bounds.width)
            discographyGrid.layoutSubtreeIfNeeded()
        }
        emptyDiscographyLabel.isHidden = false
        discographyGrid.alphaValue = 1
        discographyGrid.layer?.opacity = 1
        emptyDiscographyLabel.alphaValue = 0
        emptyDiscographyLabel.layer?.opacity = 0
        CATransaction.commit()

        let now = CACurrentMediaTime()
        let outAnim = CABasicAnimation(keyPath: "opacity")
        outAnim.fromValue = emptyStart
        outAnim.toValue = Float(0)
        outAnim.beginTime = now
        outAnim.duration = duration
        outAnim.timingFunction = timing
        emptyDiscographyLabel.layer?.add(outAnim, forKey: "discographyFade")

        let inAnim = CABasicAnimation(keyPath: "opacity")
        inAnim.fromValue = gridStart
        inAnim.toValue = Float(1)
        inAnim.beginTime = now
        inAnim.duration = duration
        inAnim.timingFunction = timing
        discographyGrid.layer?.add(inAnim, forKey: "discographyFade")

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int((duration + 0.04) * 1000)))
            guard let self, self.discographyFadeGen == gen else { return }
            self.isDiscographyFadingIn = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.emptyDiscographyLabel.isHidden = true
            self.emptyDiscographyLabel.alphaValue = 1
            self.emptyDiscographyLabel.layer?.opacity = 1
            self.discographyGrid.alphaValue = 1
            self.discographyGrid.layer?.opacity = 1
            CATransaction.commit()
        }
    }

    private func notifyHeightIfNeeded(_ height: CGFloat) {
        guard !isInLayoutPass, abs(height - lastReportedHeight) > 0.5 else { return }
        lastReportedHeight = height
        onHeightInvalidated?()
    }

    private func updateColors() {}

    // MARK: - Reactive Observation

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        let gen = observationGeneration

        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .showArtistUnfollowConfirmation, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? String
                MainActor.assumeIsolated {
                    guard let self, target == self.artistId else { return }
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
        let nextId = navigationCoordinator.selectedArtistId
        if nextId != artistId {
            updateArtist(id: nextId)
        } else {
            refresh(forceReload: false, animateGrid: false)
        }
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            let navArtistId = self.navigationCoordinator.selectedArtistId
            if let navArtistId {
                _ = self.session.store.artists[navArtistId]
                _ = self.session.store.artistTopTrackIds[navArtistId]?.count
                _ = self.session.store.artistAlbumIds[navArtistId]?.count
                _ = self.session.store.userArtistIds.contains(navArtistId)
                _ = self.session.store.tracks.count
                _ = self.session.store.albums.count
            }
            _ = self.session.store.favoriteTrackIds
            _ = self.playbackViewModel.currentTrackUri
            _ = self.playbackViewModel.isPlaying
            _ = AccentColorState.shared.option
            _ = UIScaleState.shared.scale
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                if self.isEffectivelyHidden {
                    self.needsRefreshWhenVisible = true
                    self.observeNext(generation: generation)
                    return
                }
                let nextId = self.navigationCoordinator.selectedArtistId
                if nextId != self.artistId {
                    self.updateArtist(id: nextId)
                    self.onArtistSelectionChanged?(nextId)
                } else {
                    self.refresh(forceReload: false, animateGrid: false)
                }
                self.observeNext(generation: generation)
            }
        }
    }

    private func refresh(forceReload: Bool, animateGrid: Bool) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme: ColorScheme = isDark ? .dark : .light
        let accentOption = AccentColorState.shared.option
        let accentNS = NSColor(accentOption.resolvedColor(for: colorScheme))
        let contrastFG = NSColor(accentOption.contrastingForeground(for: colorScheme))
        let scale = UIScaleState.shared.scale

        guard let id = artistId, let artist = session.store.artists[id] else {
            rows = []
            rowsRevision = 0
            headerView.isHidden = true
            discographyGrid.configure(albums: [], scale: scale, isDark: isDark, animated: false)
            if let coord = tableCoordinator {
                coord.parent = makeRepresentable(rows: [], rowsRevision: 0, accentOption: accentOption, colorScheme: colorScheme)
                tableView.reloadData()
            }
            let h = layoutDocumentForWidth(bounds.width)
            notifyHeightIfNeeded(h)
            return
        }

        headerView.isHidden = false
        let isFollowed = session.store.userArtistIds.contains(id)
        let artistPending = (session.store.topTracks(forArtist: id) ?? []).isEmpty && isLoadingAlbums && failureMessage == nil
        if !artist.images.isEmpty {
            headerView.onArtworkClick = { [weak self] in
                guard let self else { return }
                ArtworkLightbox.present(
                    title: artist.name,
                    subtitle: String(localized: "detail.kind.artist"),
                    images: artist.images,
                    placeholderImage: self.headerView.artworkImage,
                    sourceView: self.headerView.artworkAnchorView,
                )
            }
        } else {
            headerView.onArtworkClick = nil
        }
        headerView.configure(.init(
            kind: String(localized: "detail.kind.artist"),
            title: artist.name,
            images: artist.images,
            placeholderSymbol: "person.fill",
            circularArtwork: true,
            playEnabled: !artistPending,
            showShuffle: false,
            libraryEnabled: !artistPending,
            libraryTitle: String(localized: isFollowed ? "detail.following" : "detail.follow"),
            librarySymbol: isFollowed ? "checkmark" : "plus",
            scale: scale,
            accentColor: accentNS,
            accentForeground: contrastFG,
            isDark: isDark,
        ))

        popularHeaderView.setScale(scale)
        discographyHeaderView.setScale(scale)

        let artKey = artist.images.variants.first?.url.absoluteString ?? ""
        if !artKey.isEmpty, lastResolvedPaletteKey != artKey {
            lastResolvedPaletteKey = artKey
            let displayScale = window?.backingScaleFactor ?? 2.0
            let images = artist.images
            paletteTask?.cancel()
            paletteTask = Task { @MainActor [weak self] in
                _ = await DetailHeaderPaletteMemory.resolvePalette(for: images, section: .artists, scale: displayScale)
                _ = self
            }
        }

        let topTracks = session.store.topTracks(forArtist: id) ?? []
        let newRows = topTracks.enumerated().map { idx, track in
            TrackTableRow(id: track.id, number: idx + 1, track: track)
        }

        showMoreButton.isHidden = topTracks.count <= 5
        if topTracks.count > 5 {
            let text = showAllPopular ? String(localized: "artist.popular.show_less") : String(localized: "artist.popular.show_more")
            let secColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.62 : 0.56)
            showMoreButton.attributedTitle = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11 * scale, weight: .medium),
                    .foregroundColor: secColor,
                ],
            )
        }

        var hasher = Hasher()
        hasher.combine(id)
        hasher.combine(newRows.count)
        hasher.combine(session.store.artistAlbumIds[id]?.count ?? 0)
        for r in newRows {
            let resolvedAlbum = !r.album.isEmpty ? r.album : (r.track.albumId.flatMap { session.store.albums[$0]?.name } ?? "")
            hasher.combine(r.id)
            hasher.combine(r.track.playCount)
            hasher.combine(r.track.isPlayable)
            hasher.combine(resolvedAlbum)
        }
        let nextRev = hasher.finalize()
        let rowsChanged = forceReload || nextRev != rowsRevision || lastLoadedArtistId != id

        if rowsChanged {
            let trackIds = topTracks.map(\.id)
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
        rows = newRows
        rowsRevision = nextRev
        lastLoadedArtistId = id

        if let coord = tableCoordinator {
            let rep = makeRepresentable(rows: newRows, rowsRevision: nextRev, accentOption: accentOption, colorScheme: colorScheme)
            let contextChanged = coord.lastContextKey != "artists#\(id)"
            coord.lastContextKey = "artists#\(id)"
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
                    || old.maxVisibleRows != rep.maxVisibleRows
                {
                    coord.reconfigureVisibleRows(reloadArtwork: false)
                } else if old.playingUri != rep.playingUri || old.isPlaybackActive != rep.isPlaybackActive {
                    coord.updatePlayingVisibleRows(oldCurrentRowId: old.currentRowId, oldPlayingUri: old.playingUri)
                }
            }
        }

        let releases = session.store.albums(forArtist: id) ?? []
        let activeGroup = pickedGroup ?? DiscographyGroup.allCases.first { g in releases.contains(where: g.contains) } ?? .albums
        groupControl.configure(selected: activeGroup.rawValue, scale: scale, isDark: isDark, animated: animateGrid)
        let filtered = releases.filter(activeGroup.contains)
        let relKey = "\(id)#\(activeGroup.rawValue)#\(filtered.map(\.id).joined(separator: ","))#\(Int((scale * 100).rounded()))#\(isDark ? 1 : 0)"
        if relKey != lastReleasesKey || forceReload {
            let shouldFade = animateGrid && !lastReleasesKey.isEmpty
            let wasShowingCards = discographyGrid.itemCount > 0 && !discographyGrid.isHidden
            let wasShowingEmpty = !emptyDiscographyLabel.isHidden || isDiscographyFadingEmpty
            lastReleasesKey = relKey
            if shouldFade && filtered.isEmpty && wasShowingCards && !isLoadingAlbums && failureMessage == nil {
                startDiscographyFadeToEmpty(scale: scale, isDark: isDark)
            } else if shouldFade && !filtered.isEmpty && wasShowingEmpty {
                startDiscographyFadeFromEmpty(albums: filtered, scale: scale, isDark: isDark)
            } else {
                cancelDiscographyFade()
                discographyGrid.configure(albums: filtered, scale: scale, isDark: isDark, animated: shouldFade)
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
        let visibleCount = showAllPopular ? rows.count : min(5, rows.count)
        return AppKitTrackTableRepresentable(
            rows: rows,
            rowsRevision: rowsRevision,
            columns: [.number, .plays],
            currentSection: .artists,
            selectionId: artistId,
            sortable: false,
            sortColumn: .number,
            sortAscending: true,
            isInListOrder: true,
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
            subtitleShowsAlbum: true,
            maxVisibleRows: visibleCount,
            store: session.store,
            trackService: session.trackService,
            playlistService: session.playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            onPlayRow: { [weak self] row in
                guard let self else { return }
                Task { await self.playbackViewModel.play(uri: row.track.uri) }
            },
            onReorder: nil,
            onNewPlaylist: { [weak self] trackId in
                self?.onNewPlaylist?(trackId)
            },
        )
    }

    // MARK: - Smooth Show More / Show Less Animation

    @objc private func handleToggleShowAll() {
        showAllPopular.toggle()
        let nextTarget = targetPopularHeight(scale: uiScale)
        if let coord = tableCoordinator {
            coord.parent = makeRepresentable(
                rows: rows,
                rowsRevision: rowsRevision,
                accentOption: AccentColorState.shared.option,
                colorScheme: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light,
            )
            coord.clearHover()
        }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let secColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.62 : 0.56)
        showMoreButton.attributedTitle = NSAttributedString(
            string: showAllPopular ? String(localized: "artist.popular.show_less") : String(localized: "artist.popular.show_more"),
            attributes: [
                .font: NSFont.systemFont(ofSize: 11 * uiScale, weight: .medium),
                .foregroundColor: secColor,
            ],
        )
        popularHeaderView.needsLayout = true

        animStartHeight = currentPopularHeight
        animTargetHeight = nextTarget
        animStartTime = CACurrentMediaTime()
        if heightLink == nil {
            let link = displayLink(target: animProxy, selector: #selector(AnimProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            heightLink = link
        }
    }

    private func stepPopularHeight(_: CADisplayLink) {
        let elapsed = CACurrentMediaTime() - animStartTime
        let t = min(1.0, max(0.0, elapsed / animDuration))
        // Smooth cubic ease-out matching SwiftUI spring feel with zero overshoot clipping.
        let eased = 1.0 - pow(1.0 - t, 3.0)
        currentPopularHeight = animStartHeight + (animTargetHeight - animStartHeight) * CGFloat(eased)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let h = layoutDocumentForWidth(bounds.width)
        CATransaction.commit()
        if t >= 1.0 {
            stopHeightAnimation()
            notifyHeightIfNeeded(h)
        } else if animTargetHeight > animStartHeight {
            notifyHeightIfNeeded(h + (animTargetHeight - currentPopularHeight))
        }
    }

    private func stopHeightAnimation() {
        heightLink?.invalidate()
        heightLink = nil
    }

    @objc private func handleRetry() {
        guard let id = artistId else { return }
        isLoadingAlbums = true
        failureMessage = nil
        refresh(forceReload: false, animateGrid: false)
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.session.artistService.ensureArtistLoaded(artistId: id)
                self.failureMessage = nil
            } catch {
                if !isCancellation(error) {
                    self.failureMessage = LoadFailure(error).message
                }
            }
            guard !Task.isCancelled, self.artistId == id else { return }
            self.isLoadingAlbums = false
            self.refresh(forceReload: false, animateGrid: true)
        }
    }

    private func playArtist() {
        guard let id = artistId, let artist = session.store.artists[id] else { return }
        Task { await playbackViewModel.play(uri: artist.uri) }
    }

    private func toggleFollow() {
        guard let id = artistId else { return }
        if session.store.userArtistIds.contains(id) {
            presentUnfollowAlert()
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.session.artistService.followArtist(artistId: id)
                } catch {
                    self.playbackViewModel.errorMessage = String(localized: "error.follow_artist \(error.localizedDescription)")
                }
            }
        }
    }

    private func presentUnfollowAlert() {
        guard let id = artistId, let artist = session.store.artists[id] else { return }
        GlidifyDialogCenter.shared.presentConfirm(
            title: String(localized: "artist.unfollow.title"),
            message: String(localized: "artist.unfollow.message \(artist.name)"),
            actionTitle: String(localized: "artist.unfollow.action"),
            isDestructive: true,
        ) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await self.session.artistService.unfollowArtist(artistId: id)
                } catch {
                    self.playbackViewModel.errorMessage = String(localized: "error.unfollow_artist \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - Deterministic Native Discography Grid

@MainActor
private final class AppKitDiscographyGridView: NSView {
    private var cards: [AppKitAlbumCardView] = []
    private var albums: [Album] = []
    private var uiScale: CGFloat = 1.0
    private var isDark = true

    var itemCount: Int { albums.count }
    var onOpenAlbum: ((String) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(albums: [Album], scale s: CGFloat, isDark: Bool, animated: Bool) {
        self.albums = albums
        self.uiScale = s
        self.isDark = isDark

        if animated, let layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.18
            layer.add(fade, forKey: "gridFade")
        }

        while cards.count < albums.count {
            let card = AppKitAlbumCardView()
            card.onTap = { [weak self] id in self?.onOpenAlbum?(id) }
            addSubview(card)
            cards.append(card)
        }
        for i in 0 ..< cards.count {
            if i < albums.count {
                cards[i].isHidden = false
                cards[i].configure(album: albums[i], scale: s, isDark: isDark)
            } else {
                cards[i].isHidden = true
            }
        }
        needsLayout = true
    }

    private func gridMetrics(width W: CGFloat, scale s: CGFloat) -> (cols: Int, cardW: CGFloat, cardH: CGFloat, padX: CGFloat, padY: CGFloat, spacing: CGFloat) {
        let padX = 28 * s
        let padY = 10 * s
        let spacing = 18 * s
        let minW = 156 * s
        let maxW = 196 * s
        let avail = max(minW, W - padX * 2)
        let cols = max(1, Int(floor((avail + spacing) / (minW + spacing))))
        let rawW = floor((avail - spacing * CGFloat(cols - 1)) / CGFloat(cols))
        let cardW = min(maxW, max(minW, rawW))
        let artSize = cardW
        let textH = (16 * s).rounded() + 2 + (14 * s).rounded() + 4
        let cardH = artSize + 8 + textH
        return (cols, cardW, cardH, padX, padY, spacing)
    }

    func preferredHeight(width W: CGFloat, scale s: CGFloat) -> CGFloat {
        guard !albums.isEmpty else { return 0 }
        let m = gridMetrics(width: W, scale: s)
        let rows = Int(ceil(Double(albums.count) / Double(m.cols)))
        return m.padY * 2 + CGFloat(rows) * m.cardH + CGFloat(max(0, rows - 1)) * m.spacing
    }

    override func layout() {
        super.layout()
        guard !albums.isEmpty, bounds.width > 20 else { return }
        let m = gridMetrics(width: bounds.width, scale: uiScale)
        let totalRowW = CGFloat(m.cols) * m.cardW + CGFloat(max(0, m.cols - 1)) * m.spacing
        let extraGap = m.cols > 1 ? max(0, (bounds.width - m.padX * 2 - totalRowW) / CGFloat(m.cols - 1)) : 0
        let stepX = m.cardW + m.spacing + extraGap

        for i in 0 ..< albums.count {
            let col = i % m.cols
            let row = i / m.cols
            let x = (m.padX + CGFloat(col) * stepX).rounded()
            let y = (m.padY + CGFloat(row) * (m.cardH + m.spacing)).rounded()
            let frame = NSRect(x: x, y: y, width: m.cardW, height: m.cardH)
            if cards[i].frame != frame {
                cards[i].frame = frame
            }
        }
    }
}

@MainActor
private final class AppKitAlbumCardView: NSView {
    private let artView = AppKitAspectFillImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var albumId: String?
    private var currentArtKey: String?
    private var artTask: Task<Void, Never>?
    private var uiScale: CGFloat = 1.0

    var onTap: ((String) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        artView.cornerRadius = 8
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
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(album: Album, scale s: CGFloat, isDark: Bool) {
        uiScale = s
        albumId = album.id
        titleLabel.font = .systemFont(ofSize: 13 * s, weight: .semibold)
        LowercaseUI.setText(titleLabel, album.name)
        subtitleLabel.font = .systemFont(ofSize: 11 * s, weight: .regular)
        subtitleLabel.textColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.58 : 0.54)
        LowercaseUI.setText(subtitleLabel, album.releaseYear ?? "")

        let artSide = max(150, (156 * s).rounded())
        let url = album.images.url(for: artSide, scale: 2.0)
        let key = url?.absoluteString ?? "placeholder"
        if currentArtKey != key {
            currentArtKey = key
            artTask?.cancel()
            let ph = AppKitArtworkCache.placeholder(size: artSide, cornerRadius: 8, isDark: isDark)
            if let url {
                if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: Int(artSide * 2)) {
                    artView.image = cached
                } else {
                    artView.image = ph
                    artTask = Task { @MainActor [weak self] in
                        let img = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: Int(artSide * 2))
                        guard !Task.isCancelled, let self, self.currentArtKey == key, let img else { return }
                        if let layer = self.artView.layer {
                            let fade = CATransition()
                            fade.type = .fade
                            fade.duration = 0.16
                            layer.add(fade, forKey: "artFade")
                        }
                        self.artView.image = img
                    }
                }
            } else {
                artView.image = ph
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let artSide = w
        artView.frame = NSRect(x: 0, y: 0, width: artSide, height: artSide)
        let tH = max(15, ceil(titleLabel.font?.boundingRectForFont.height ?? 16))
        let sH = max(13, ceil(subtitleLabel.font?.boundingRectForFont.height ?? 14))
        titleLabel.frame = NSRect(x: 0, y: artSide + 8, width: w, height: tH)
        subtitleLabel.frame = NSRect(x: 0, y: artSide + 8 + tH + 2, width: w, height: sH)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        animateScale(to: 1.03)
    }

    override func mouseExited(with _: NSEvent) {
        animateScale(to: 1.0)
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local), let id = albumId {
            onTap?(id)
        }
    }

    private func animateScale(to scale: CGFloat) {
        guard let layer else { return }
        let b = layer.bounds
        var t = CATransform3DMakeTranslation(b.midX, b.midY, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -b.midX, -b.midY, 0)
        let anim = CASpringAnimation(keyPath: "transform")
        anim.mass = 1.0
        anim.stiffness = MotionTokens.hoverSpec.stiffness
        anim.damping = MotionTokens.hoverSpec.damping
        anim.fromValue = layer.presentation()?.transform ?? layer.transform
        anim.toValue = t
        anim.duration = anim.settlingDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = t
        CATransaction.commit()
        layer.add(anim, forKey: "hoverScale")
    }
}
