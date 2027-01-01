//
//  AppKitStartpageView.swift
//  Glidify
//
//  Pure-AppKit Startpage (NSScrollView + native NSGlassEffectView tab bar & quick picks +
//  zero-CoreText-in-layout TopTracksGrid + horizontal CardShelfViews) enabling true 60 FPS
//  panel slides and live window resizing.
//

import AppKit
import CoreImage
import Observation
import QuartzCore
import SwiftUI

@MainActor
final class AppKitStartpageView: NSView, AppKitScrollHostedPage {
    private enum FocusTab: String, CaseIterable {
        case overview
        case discover
        case all

        var title: String {
            switch self {
            case .overview: String(localized: "home.tab.overview")
            case .discover: String(localized: "home.tab.discover")
            case .all: String(localized: "home.tab.all")
            }
        }
    }

    private enum TopMode: String, CaseIterable {
        case tracks
        case artists

        var title: String {
            switch self {
            case .tracks: String(localized: "home.top.mode.tracks")
            case .artists: String(localized: "home.top.mode.artists")
            }
        }
    }

    fileprivate struct CardItem: Equatable {
        enum Kind: Equatable {
            case album
            case playlist
            case artist
        }

        let id: String
        let kind: Kind
        let title: String
        let subtitle: String
        let images: ImageSet
        let circular: Bool

        static func == (lhs: CardItem, rhs: CardItem) -> Bool {
            lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.title == rhs.title && lhs.subtitle == rhs.subtitle && lhs.circular == rhs.circular && lhs.images == rhs.images
        }
    }

    private struct CachedShelves {
        var genreMixesTitle = ""
        var genreMixesItems: [HomeItem] = []
        var madeForYouTitle = ""
        var madeForYouItems: [HomeItem] = []
        var recommendedStationsTitle = ""
        var recommendedStationsItems: [HomeItem] = []
        var cacheKey = ""
    }

    private static let albumLimit = 18
    private static let daylistPlaylistId = "37i9dQZF1EP6YuccBxUcC1"

    private let session: LoggedInSession
    private let playbackViewModel: PlaybackViewModel
    private let navigationCoordinator: NavigationCoordinator
    private let prefs = StartpagePreferences.shared

    private let focusTabBar = AppKitStartpageFocusBar()
    private let sectionsContainer = FlippedView()

    private lazy var recentHeader = AppKitSectionHeaderView(title: String(localized: "home.recently_played"))
    private let quickPicksGrid = AppKitQuickPickGridView()
    private let recentShelf = AppKitCardShelfView()

    private let rangeControl = AppKitNativeSegmentedControl(
        labels: TopContentRange.allCases.map { r in
            switch r {
            case .short: String(localized: "home.range.short")
            case .mid: String(localized: "home.range.mid")
            case .long: String(localized: "home.range.long")
            }
        },
        style: .glassPill,
    )
    private let topModeControl = AppKitNativeSegmentedControl(
        labels: TopMode.allCases.map(\.title),
        style: .glassPill,
    )
    private let combinedControlsContainer = AppKitFixedSizeContainer()
    private lazy var topTracksHeader = AppKitSectionHeaderView(title: String(localized: "home.top_tracks"), trailing: rangeControl)
    private lazy var combinedTopHeader = AppKitSectionHeaderView(title: String(localized: "home.top"), trailing: combinedControlsContainer)
    private let topContentClipView = FlippedView()
    private let topTracksGrid = AppKitTopTracksGridView()
    private let topTracksSkeleton = AppKitTopTracksSkeletonView()
    private lazy var topArtistsHeader = AppKitSectionHeaderView(title: String(localized: "home.top_artists"))
    private let topArtistsShelf = AppKitCardShelfView()
    private let topArtistsSkeleton = AppKitCardShelfSkeletonView()
    private let topErrorLabel = NSTextField(labelWithString: String(localized: "home.top_content_failed"))
    private let topRetryButton = NSButton()

    private lazy var genreMixesHeader = AppKitSectionHeaderView(title: String(localized: "home.section.genre_mixes"))
    private let genreMixesShelf = AppKitCardShelfView()
    private lazy var madeForYouHeader = AppKitSectionHeaderView(title: String(localized: "home.section.made_for_you"))
    private let madeForYouShelf = AppKitCardShelfView()
    private lazy var stationsHeader = AppKitSectionHeaderView(title: String(localized: "home.section.recommended_stations"))
    private let stationsShelf = AppKitCardShelfView()

    private let showAllAlbumsButton = NSButton()
    private lazy var yourAlbumsHeader = AppKitSectionHeaderView(title: String(localized: "home.your_albums"), trailing: showAllAlbumsButton)
    private let yourAlbumsShelf = AppKitCardShelfView()

    private let statusLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton()

    private var focusTab: FocusTab
    private var topMode: TopMode
    private var range: TopContentRange
    private var topContentFailed = false
    private var cachedShelves = CachedShelves()
    private var isObserving = false
    private var needsRefreshWhenVisible = false
    private var observationGeneration: UInt64 = 0
    private var scrollObserver: NSObjectProtocol?
    private weak var observedScrollView: NSScrollView?
    private var lastReportedHeight: CGFloat = 0
    private var isInLayoutPass = false
    var onHeightInvalidated: (() -> Void)?
    private var topTask: Task<Void, Never>?
    private var libraryTask: Task<Void, Never>?
    private var daylistTask: Task<Void, Never>?
    private var lastDocumentWidth: CGFloat = 0

    // Display-synced smooth height animation for Your Top (Tracks <-> Artists / periods)
    private final class TopHeightAnimProxy: NSObject {
        weak var owner: AppKitStartpageView?
        @objc func tick(_ link: CADisplayLink) {
            owner?.stepTopHeight(link)
        }
    }

    private lazy var topHeightAnimProxy = TopHeightAnimProxy()
    private var topHeightLink: CADisplayLink?
    private var currentTopSectionHeight: CGFloat = 0
    private var lastSteadyTopTargetHeight: CGFloat = 0
    private var topAnimStartHeight: CGFloat = 0
    private var topAnimTargetHeight: CGFloat = 0
    private var topAnimStartTime: CFTimeInterval = 0
    private let topAnimDuration: CFTimeInterval = 0.30
    private var isInTopHeightStep = false
    private let recentClipView = FlippedView()
    private var currentRecentHeight: CGFloat = 0
    private var lastSteadyRecentTargetHeight: CGFloat = 0
    private var recentAnimStartHeight: CGFloat = 0
    private var recentAnimTargetHeight: CGFloat = 0

    private var uiScale: CGFloat = 1.0

    // Cached layout flags updated in refresh() so layout() never queries SwiftUI/store.
    private var showFocusTabs = false
    private var showRecent = false
    private var useCompactRecent = false
    private var showCombinedTop = false
    private var showSeparateTopTracks = false
    private var showSeparateTopArtists = false
    private var showTopTracksInCombined = false
    private var showTopTracksSkeleton = false
    private var showTopArtistsInCombined = false
    private var showTopArtistsSkeleton = false
    private var showTopError = false
    private var showGenreMixes = false
    private var showMadeForYou = false
    private var showStations = false
    private var showYourAlbums = false
    private var showStatus = false
    private var canRetryStatus = false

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
        let defaults = UserDefaults.standard
        self.focusTab = defaults.string(forKey: "startpageFocusTab").flatMap(FocusTab.init(rawValue:)) ?? .overview
        self.topMode = defaults.string(forKey: "startpageTopMode").flatMap(TopMode.init(rawValue:)) ?? .tracks
        self.range = defaults.string(forKey: "startpageTopTracksRange").flatMap(TopContentRange.init(rawValue:)) ?? .mid
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        focusTabBar.onSelect = { [weak self] raw in
            guard let self, let tab = FocusTab(rawValue: raw), tab != self.focusTab else { return }
            self.focusTab = tab
            UserDefaults.standard.set(tab.rawValue, forKey: "startpageFocusTab")
            self.refresh(animateTransition: true)
        }
        focusTabBar.onSizeChanged = { [weak self] in
            self?.needsLayout = true
        }

        let relayoutTopControls: () -> Void = { [weak self] in
            guard let self else { return }
            if self.showCombinedTop {
                self.layoutCombinedControls(scale: self.uiScale)
                self.combinedTopHeader.needsLayout = true
            } else {
                self.topTracksHeader.needsLayout = true
            }
        }
        rangeControl.onSelect = { [weak self] idx in
            guard let self, TopContentRange.allCases.indices.contains(idx) else { return }
            let next = TopContentRange.allCases[idx]
            guard next != self.range else { return }
            self.range = next
            UserDefaults.standard.set(next.rawValue, forKey: "startpageTopTracksRange")
            self.loadTopContent()
            self.refresh(animateTransition: false, animateTopSection: true)
        }
        rangeControl.onSizeChanged = relayoutTopControls

        topModeControl.onSelect = { [weak self] idx in
            guard let self, TopMode.allCases.indices.contains(idx) else { return }
            let next = TopMode.allCases[idx]
            guard next != self.topMode else { return }
            self.topMode = next
            UserDefaults.standard.set(next.rawValue, forKey: "startpageTopMode")
            self.refresh(animateTransition: false, animateTopSection: true)
        }
        topModeControl.onSizeChanged = relayoutTopControls

        showAllAlbumsButton.isBordered = false
        showAllAlbumsButton.refusesFirstResponder = true
        showAllAlbumsButton.target = self
        showAllAlbumsButton.action = #selector(handleShowAllAlbums)

        let openCard: (CardItem) -> Void = { [weak self] item in
            guard let self else { return }
            switch item.kind {
            case .album: self.navigationCoordinator.navigateToAlbumSection(albumId: item.id)
            case .playlist: self.navigationCoordinator.navigateToPlaylistSection(playlistId: item.id)
            case .artist: self.navigationCoordinator.navigateToArtistSection(artistId: item.id)
            }
        }
        quickPicksGrid.onSelect = openCard
        for shelf in [recentShelf, topArtistsShelf, genreMixesShelf, madeForYouShelf, stationsShelf, yourAlbumsShelf] {
            shelf.onSelect = openCard
        }

        topTracksGrid.onPlay = { [weak self] track in
            guard let self else { return }
            if let msg = track.unplayableMessage {
                self.playbackViewModel.errorMessage = msg
                return
            }
            Task { await self.playbackViewModel.play(uri: track.uri) }
        }
        topTracksGrid.onOpenArtist = { [weak self] artistId in
            self?.navigationCoordinator.navigateToArtistSection(artistId: artistId)
        }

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

        topErrorLabel.isEditable = false
        topErrorLabel.isSelectable = false
        topErrorLabel.isBezeled = false
        topErrorLabel.drawsBackground = false
        topErrorLabel.textColor = .secondaryLabelColor
        topErrorLabel.font = .systemFont(ofSize: 13)
        topErrorLabel.alignment = .center
        topErrorLabel.isHidden = true

        topRetryButton.title = String(localized: "action.try_again")
        topRetryButton.bezelStyle = .rounded
        topRetryButton.target = self
        topRetryButton.action = #selector(handleTopRetry)
        topRetryButton.isHidden = true

        sectionsContainer.wantsLayer = true
        sectionsContainer.layer?.backgroundColor = NSColor.clear.cgColor
        sectionsContainer.layer?.masksToBounds = false
        addSubview(focusTabBar)
        addSubview(sectionsContainer)

        recentClipView.wantsLayer = true
        recentClipView.layer?.backgroundColor = NSColor.clear.cgColor
        recentClipView.layer?.masksToBounds = true
        recentClipView.addSubview(quickPicksGrid)
        recentClipView.addSubview(recentShelf)

        topContentClipView.wantsLayer = true
        topContentClipView.layer?.backgroundColor = NSColor.clear.cgColor
        topContentClipView.layer?.masksToBounds = true
        topHeightAnimProxy.owner = self

        let sectionSubviews: [NSView] = [
            recentHeader, recentClipView,
            topTracksHeader, combinedTopHeader, topContentClipView, topTracksGrid, topTracksSkeleton,
            topArtistsHeader, topArtistsShelf, topArtistsSkeleton,
            topErrorLabel, topRetryButton,
            genreMixesHeader, genreMixesShelf,
            madeForYouHeader, madeForYouShelf,
            stationsHeader, stationsShelf,
            yourAlbumsHeader, yourAlbumsShelf,
            statusLabel, retryButton,
        ]
        for v in sectionSubviews {
            sectionsContainer.addSubview(v)
        }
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
            triggerInitialLoads()
            refresh(animateTransition: false)
        } else {
            stopObserving()
        }
    }

    func syncEnclosingScrollViewIfNeeded() {
        guard let enc = enclosingScrollView, enc !== observedScrollView else { return }
        observedScrollView = enc
        enc.contentView.postsBoundsChangedNotifications = true
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
        }
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: enc.contentView,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.topTracksGrid.clearHover()
            }
        }
    }

    func setPageScale(_ uiScale: CGFloat) {
        guard abs(self.uiScale - uiScale) > 0.001 else { return }
        self.uiScale = uiScale
        needsLayout = true
        refresh(animateTransition: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        refresh(animateTransition: false)
    }

    func setInsets(barHeight _: CGFloat, dockClearance _: CGFloat, uiScale: CGFloat) {
        setPageScale(uiScale)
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
        let force = abs(lastDocumentWidth - W) > 0.25
        lastDocumentWidth = W
        let s = uiScale
        var y: CGFloat = 0

        if showFocusTabs {
            if focusTabBar.isHidden { focusTabBar.isHidden = false }
            let fw = focusTabBar.preferredWidth(scale: s)
            let fh = (34 * s).rounded()
            let ff = NSRect(x: 28 * s, y: y + 10 * s, width: fw, height: fh)
            if focusTabBar.frame != ff || force { focusTabBar.frame = ff }
            y += 10 * s + fh + 2 * s
        } else if !focusTabBar.isHidden {
            focusTabBar.isHidden = true
        }
        let sectionsTopY = y
        y = 0

        if showRecent {
            recentHeader.isHidden = false
            recentClipView.isHidden = false
            let hh = recentHeader.preferredHeight(scale: s)
            let hf = NSRect(x: 0, y: y, width: W, height: hh)
            if recentHeader.frame != hf || force { recentHeader.frame = hf }
            y += hh

            let targetRecentH = useCompactRecent
                ? quickPicksGrid.preferredHeight(width: W, scale: s)
                : recentShelf.preferredHeight(scale: s)
            if !isInTopHeightStep, lastSteadyRecentTargetHeight > 0, abs(targetRecentH - lastSteadyRecentTargetHeight) > 0.5, window != nil {
                startHeightAnimationIfNeeded(topTarget: nil, recentTarget: targetRecentH)
            } else if topHeightLink == nil {
                currentRecentHeight = targetRecentH
            }
            lastSteadyRecentTargetHeight = targetRecentH

            let rf = NSRect(x: 0, y: y, width: W, height: max(0, currentRecentHeight))
            if recentClipView.frame != rf || force { recentClipView.frame = rf }
            if useCompactRecent {
                quickPicksGrid.isHidden = false
                recentShelf.isHidden = true
                let gf = NSRect(x: 0, y: 0, width: W, height: targetRecentH)
                if quickPicksGrid.frame != gf || force { quickPicksGrid.frame = gf }
            } else {
                quickPicksGrid.isHidden = true
                recentShelf.isHidden = false
                let sf = NSRect(x: 0, y: 0, width: W, height: targetRecentH)
                if recentShelf.frame != sf || force { recentShelf.frame = sf }
            }
            y += max(0, currentRecentHeight)
        } else {
            recentHeader.isHidden = true
            recentClipView.isHidden = true
            quickPicksGrid.isHidden = true
            recentShelf.isHidden = true
            lastSteadyRecentTargetHeight = 0
            currentRecentHeight = 0
        }

        if showCombinedTop {
            topContentClipView.isHidden = false
            for child in [topTracksGrid, topTracksSkeleton, topArtistsShelf, topArtistsSkeleton, topErrorLabel, topRetryButton] where child.superview !== topContentClipView {
                topContentClipView.addSubview(child)
            }
            combinedTopHeader.isHidden = false
            topTracksHeader.isHidden = true
            topArtistsHeader.isHidden = true
            let hh = combinedTopHeader.preferredHeight(scale: s)
            let hf = NSRect(x: 0, y: y, width: W, height: hh)
            if combinedTopHeader.frame != hf || force { combinedTopHeader.frame = hf }
            y += hh

            let targetTopH = combinedTopContentHeight(width: W, scale: s)
            if !isInTopHeightStep, lastSteadyTopTargetHeight > 0, abs(targetTopH - lastSteadyTopTargetHeight) > 0.5, window != nil {
                startHeightAnimationIfNeeded(topTarget: targetTopH, recentTarget: nil)
            } else if topHeightLink == nil {
                currentTopSectionHeight = targetTopH
            }
            lastSteadyTopTargetHeight = targetTopH
            let clipFrame = NSRect(x: 0, y: y, width: W, height: max(0, currentTopSectionHeight))
            if topContentClipView.frame != clipFrame || force {
                topContentClipView.frame = clipFrame
            }

            if showTopError {
                topTracksGrid.isHidden = true
                topTracksSkeleton.isHidden = true
                topArtistsShelf.isHidden = true
                topArtistsSkeleton.isHidden = true
                topErrorLabel.isHidden = false
                topRetryButton.isHidden = false
                let sz = topErrorLabel.fittingSize
                let lw = min(W - 56, sz.width)
                let bw: CGFloat = 104
                let totalW = lw + 12 + bw
                let rowY: CGFloat = 20
                topErrorLabel.frame = NSRect(x: (W - totalW) * 0.5, y: rowY + (28 - sz.height) * 0.5, width: lw, height: sz.height)
                topRetryButton.frame = NSRect(x: (W - totalW) * 0.5 + lw + 12, y: rowY, width: bw, height: 28)
            } else if showTopTracksInCombined {
                topErrorLabel.isHidden = true
                topRetryButton.isHidden = true
                topTracksGrid.isHidden = false
                topTracksSkeleton.isHidden = true
                topArtistsShelf.isHidden = true
                topArtistsSkeleton.isHidden = true
                let gf = NSRect(x: 0, y: 0, width: W, height: targetTopH)
                if topTracksGrid.frame != gf || force { topTracksGrid.frame = gf }
            } else if showTopTracksSkeleton {
                topErrorLabel.isHidden = true
                topRetryButton.isHidden = true
                topTracksGrid.isHidden = true
                topTracksSkeleton.isHidden = false
                topArtistsShelf.isHidden = true
                topArtistsSkeleton.isHidden = true
                let gf = NSRect(x: 0, y: 0, width: W, height: targetTopH)
                if topTracksSkeleton.frame != gf || force { topTracksSkeleton.frame = gf }
            } else if showTopArtistsInCombined {
                topErrorLabel.isHidden = true
                topRetryButton.isHidden = true
                topTracksGrid.isHidden = true
                topTracksSkeleton.isHidden = true
                topArtistsShelf.isHidden = false
                topArtistsSkeleton.isHidden = true
                let sf = NSRect(x: 0, y: 0, width: W, height: targetTopH)
                if topArtistsShelf.frame != sf || force { topArtistsShelf.frame = sf }
            } else if showTopArtistsSkeleton {
                topErrorLabel.isHidden = true
                topRetryButton.isHidden = true
                topTracksGrid.isHidden = true
                topTracksSkeleton.isHidden = true
                topArtistsShelf.isHidden = true
                topArtistsSkeleton.isHidden = false
                let sf = NSRect(x: 0, y: 0, width: W, height: targetTopH)
                if topArtistsSkeleton.frame != sf || force { topArtistsSkeleton.frame = sf }
            } else {
                topErrorLabel.isHidden = true
                topRetryButton.isHidden = true
                topTracksGrid.isHidden = true
                topTracksSkeleton.isHidden = true
                topArtistsShelf.isHidden = true
                topArtistsSkeleton.isHidden = true
            }
            y += max(0, currentTopSectionHeight)
        } else {
            topContentClipView.isHidden = true
            lastSteadyTopTargetHeight = 0
            for child in [topTracksGrid, topTracksSkeleton, topArtistsShelf, topArtistsSkeleton, topErrorLabel, topRetryButton] where child.superview !== sectionsContainer {
                sectionsContainer.addSubview(child)
            }
            combinedTopHeader.isHidden = true
            topErrorLabel.isHidden = !showTopError
            topRetryButton.isHidden = !showTopError
            if showSeparateTopTracks || showTopTracksSkeleton || showTopError {
                topTracksHeader.isHidden = false
                let hh = topTracksHeader.preferredHeight(scale: s)
                let hf = NSRect(x: 0, y: y, width: W, height: hh)
                if topTracksHeader.frame != hf || force { topTracksHeader.frame = hf }
                y += hh
                if showTopError {
                    topTracksGrid.isHidden = true
                    topTracksSkeleton.isHidden = true
                    let sz = topErrorLabel.fittingSize
                    let lw = min(W - 56, sz.width)
                    let bw: CGFloat = 104
                    let totalW = lw + 12 + bw
                    let rowY = y + 20
                    topErrorLabel.frame = NSRect(x: (W - totalW) * 0.5, y: rowY + (28 - sz.height) * 0.5, width: lw, height: sz.height)
                    topRetryButton.frame = NSRect(x: (W - totalW) * 0.5 + lw + 12, y: rowY, width: bw, height: 28)
                    y += 68
                } else if showTopTracksSkeleton {
                    topTracksGrid.isHidden = true
                    topTracksSkeleton.isHidden = false
                    let gh = topTracksSkeleton.preferredHeight(width: W, scale: s)
                    let gf = NSRect(x: 0, y: y, width: W, height: gh)
                    if topTracksSkeleton.frame != gf || force { topTracksSkeleton.frame = gf }
                    y += gh
                } else {
                    topTracksGrid.isHidden = false
                    topTracksSkeleton.isHidden = true
                    let gh = topTracksGrid.preferredHeight(width: W, scale: s)
                    let gf = NSRect(x: 0, y: y, width: W, height: gh)
                    if topTracksGrid.frame != gf || force { topTracksGrid.frame = gf }
                    y += gh
                }
            } else {
                topTracksHeader.isHidden = true
                topTracksGrid.isHidden = true
                topTracksSkeleton.isHidden = true
            }
            if showSeparateTopArtists || showTopArtistsSkeleton {
                topArtistsHeader.isHidden = false
                let hh = topArtistsHeader.preferredHeight(scale: s)
                let hf = NSRect(x: 0, y: y, width: W, height: hh)
                if topArtistsHeader.frame != hf || force { topArtistsHeader.frame = hf }
                y += hh
                if showTopArtistsSkeleton {
                    topArtistsShelf.isHidden = true
                    topArtistsSkeleton.isHidden = false
                    let sh = topArtistsSkeleton.preferredHeight(scale: s)
                    let sf = NSRect(x: 0, y: y, width: W, height: sh)
                    if topArtistsSkeleton.frame != sf || force { topArtistsSkeleton.frame = sf }
                    y += sh
                } else {
                    topArtistsShelf.isHidden = false
                    topArtistsSkeleton.isHidden = true
                    let sh = topArtistsShelf.preferredHeight(scale: s)
                    let sf = NSRect(x: 0, y: y, width: W, height: sh)
                    if topArtistsShelf.frame != sf || force { topArtistsShelf.frame = sf }
                    y += sh
                }
            } else {
                topArtistsHeader.isHidden = true
                topArtistsShelf.isHidden = true
                topArtistsSkeleton.isHidden = true
            }
        }

        func placeShelf(show: Bool, header: AppKitSectionHeaderView, shelf: AppKitCardShelfView) {
            if show {
                header.isHidden = false
                shelf.isHidden = false
                let hh = header.preferredHeight(scale: s)
                let hf = NSRect(x: 0, y: y, width: W, height: hh)
                if header.frame != hf || force { header.frame = hf }
                y += hh
                let sh = shelf.preferredHeight(scale: s)
                let sf = NSRect(x: 0, y: y, width: W, height: sh)
                if shelf.frame != sf || force { shelf.frame = sf }
                y += sh
            } else {
                header.isHidden = true
                shelf.isHidden = true
            }
        }

        placeShelf(show: showGenreMixes, header: genreMixesHeader, shelf: genreMixesShelf)
        placeShelf(show: showMadeForYou, header: madeForYouHeader, shelf: madeForYouShelf)
        placeShelf(show: showStations, header: stationsHeader, shelf: stationsShelf)
        placeShelf(show: showYourAlbums, header: yourAlbumsHeader, shelf: yourAlbumsShelf)

        if showStatus {
            statusLabel.isHidden = false
            retryButton.isHidden = !canRetryStatus
            let sz = statusLabel.fittingSize
            let lw = min(W - 56, sz.width)
            statusLabel.frame = NSRect(x: (W - lw) * 0.5, y: y + 48, width: lw, height: sz.height)
            y += 48 + sz.height + 16
            if canRetryStatus {
                let bw: CGFloat = 110
                retryButton.frame = NSRect(x: (W - bw) * 0.5, y: y, width: bw, height: 30)
                y += 48
            }
        } else {
            statusLabel.isHidden = true
            retryButton.isHidden = true
        }

        let sectionsH = max(1, y + 28)
        let sf = NSRect(x: 0, y: sectionsTopY, width: W, height: sectionsH)
        if sectionsContainer.frame != sf {
            sectionsContainer.frame = sf
        }
        return sectionsTopY + sectionsH
    }

    private func notifyHeightIfNeeded(_ height: CGFloat) {
        guard !isInLayoutPass, abs(height - lastReportedHeight) > 0.5 else { return }
        lastReportedHeight = height
        onHeightInvalidated?()
    }

    private func updateColors() {}

    // MARK: - Loading & Observation

    private func triggerInitialLoads() {
        if !session.store.albumsPagination.isLoaded || !session.store.playlistsPagination.isLoaded {
            libraryTask?.cancel()
            libraryTask = Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.session.store.albumsPagination.isLoaded {
                    try? await self.session.albumService.loadUserAlbums()
                }
                if !self.session.store.playlistsPagination.isLoaded {
                    try? await self.session.playlistService.loadUserPlaylists()
                }
            }
        }
        if prefs.showGenreMixes && session.store.playlists[Self.daylistPlaylistId] == nil {
            daylistTask?.cancel()
            daylistTask = Task { @MainActor [weak self] in
                guard let self else { return }
                try? await self.session.playlistService.ensurePlaylistLoaded(playlistId: Self.daylistPlaylistId)
            }
        }
        loadTopContent()
    }

    private func loadTopContent() {
        topContentFailed = false
        let targetRange = range
        let isStale = session.store.staleSnapshotTopRanges.contains(targetRange)
        let wasCached = session.store.topContent[targetRange] != nil && !isStale
        topTask?.cancel()
        if wasCached { return }
        topTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.session.homeService.loadTopContent(range: targetRange, forceRefresh: isStale)
            guard !Task.isCancelled, self.range == targetRange else { return }
            self.topContentFailed = self.session.store.topContent[targetRange] == nil
            self.refresh(animateTransition: false, animateTopSection: true)
        }
    }

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        let gen = observationGeneration
        observeNext(generation: gen)
    }

    private func combinedTopContentHeight(width W: CGFloat, scale s: CGFloat) -> CGFloat {
        if showTopError { return 68 }
        if showTopTracksInCombined { return topTracksGrid.preferredHeight(width: W, scale: s) }
        if showTopTracksSkeleton { return topTracksSkeleton.preferredHeight(width: W, scale: s) }
        if showTopArtistsInCombined { return topArtistsShelf.preferredHeight(scale: s) }
        if showTopArtistsSkeleton { return topArtistsSkeleton.preferredHeight(scale: s) }
        return 0
    }

    private func startHeightAnimationIfNeeded(topTarget: CGFloat?, recentTarget: CGFloat?) {
        guard window != nil else {
            stopTopHeightAnimation()
            if let topTarget { currentTopSectionHeight = topTarget }
            if let recentTarget { currentRecentHeight = recentTarget }
            return
        }
        let hasTopChange = topTarget.map { abs($0 - currentTopSectionHeight) > 0.5 } ?? false
        let hasRecentChange = recentTarget.map { abs($0 - currentRecentHeight) > 0.5 } ?? false
        guard hasTopChange || hasRecentChange else { return }

        if let topTarget {
            topAnimStartHeight = currentTopSectionHeight
            topAnimTargetHeight = topTarget
            lastSteadyTopTargetHeight = topTarget
        } else if topHeightLink == nil {
            topAnimStartHeight = currentTopSectionHeight
            topAnimTargetHeight = currentTopSectionHeight
        }
        if let recentTarget {
            recentAnimStartHeight = currentRecentHeight
            recentAnimTargetHeight = recentTarget
            lastSteadyRecentTargetHeight = recentTarget
        } else if topHeightLink == nil {
            recentAnimStartHeight = currentRecentHeight
            recentAnimTargetHeight = currentRecentHeight
        }
        topAnimStartTime = CACurrentMediaTime()
        if topHeightLink == nil {
            let link = displayLink(target: topHeightAnimProxy, selector: #selector(TopHeightAnimProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            topHeightLink = link
        }
    }

    private func startTopHeightAnimationIfNeeded(from oldHeight: CGFloat, to targetHeight: CGFloat) {
        currentTopSectionHeight = oldHeight
        startHeightAnimationIfNeeded(topTarget: targetHeight, recentTarget: nil)
    }

    private func stepTopHeight(_ link: CADisplayLink) {
        isInTopHeightStep = true
        defer { isInTopHeightStep = false }
        let raw = (CACurrentMediaTime() - topAnimStartTime) / topAnimDuration
        let prevDisableActions = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(prevDisableActions) }
        if raw >= 1.0 {
            currentTopSectionHeight = topAnimTargetHeight
            currentRecentHeight = recentAnimTargetHeight
            stopTopHeightAnimation()
            let h = layoutDocumentForWidth(lastDocumentWidth > 20 ? lastDocumentWidth : bounds.width)
            notifyHeightIfNeeded(h)
            return
        }
        let t = max(0.0, min(1.0, raw))
        let eased = 1.0 - pow(1.0 - t, 3.0)
        currentTopSectionHeight = topAnimStartHeight + (topAnimTargetHeight - topAnimStartHeight) * eased
        currentRecentHeight = recentAnimStartHeight + (recentAnimTargetHeight - recentAnimStartHeight) * eased
        _ = layoutDocumentForWidth(lastDocumentWidth > 20 ? lastDocumentWidth : bounds.width)
    }

    private func stopTopHeightAnimation() {
        topHeightLink?.invalidate()
        topHeightLink = nil
    }

    private func stopObserving() {
        stopTopHeightAnimation()
        isObserving = false
        observationGeneration &+= 1
        topTask?.cancel()
        libraryTask?.cancel()
        daylistTask?.cancel()
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        observedScrollView = nil
    }

    func flushPendingRefreshIfNeeded() {
        guard needsRefreshWhenVisible else { return }
        needsRefreshWhenVisible = false
        refresh(animateTransition: false)
    }

    func beginPanelReflow(targetWidth: CGFloat) {
        guard targetWidth > 20 else { return }
        topTracksGrid.beginReflow(targetWidth: targetWidth)
        let s = uiScale
        if showCombinedTop && showTopTracksInCombined {
            let targetTopH = combinedTopContentHeight(width: lastDocumentWidth > 20 ? lastDocumentWidth : bounds.width, scale: s)
            if targetTopH > 0, abs(targetTopH - lastSteadyTopTargetHeight) > 0.5, window != nil {
                startHeightAnimationIfNeeded(topTarget: targetTopH, recentTarget: nil)
            }
        }
    }

    func endPanelReflow() {
        topTracksGrid.endReflow()
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            let store = self.session.store
            _ = store.homeSections.count
            _ = store.homeIsLoading
            _ = store.homeErrorMessage
            _ = store.hasLoadedHome
            _ = store.topContent[self.range]?.trackIds.count
            _ = store.topContent[self.range]?.artistIds.count
            _ = store.userAlbumIds.count
            _ = store.userPlaylistIds.count
            _ = store.albums.count
            _ = store.playlists.count
            _ = store.artists.count
            _ = store.tracks.count
            _ = self.prefs.focusTabsEnabled
            _ = self.prefs.compactRecentlyPlayed
            _ = self.prefs.combinedTopSection
            _ = self.prefs.showGenreMixes
            _ = self.prefs.showMadeForYou
            _ = self.prefs.showRecommendedStations
            _ = self.prefs.artworkSaturation
            _ = UIScaleState.shared.scale
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                if self.isEffectivelyHidden {
                    self.needsRefreshWhenVisible = true
                    self.observeNext(generation: generation)
                    return
                }
                self.refresh(animateTransition: false)
                self.observeNext(generation: generation)
            }
        }
    }

    // MARK: - Refresh

    private func refresh(animateTransition: Bool, animateTopSection: Bool = false) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let s = UIScaleState.shared.scale
        let sat = prefs.artworkSaturation
        let store = session.store

        let effectiveTab: FocusTab = prefs.focusTabsEnabled ? focusTab : .all
        let showOverview = effectiveTab == .overview || effectiveTab == .all
        let showDiscover = effectiveTab == .discover || effectiveTab == .all

        showFocusTabs = prefs.focusTabsEnabled
        if showFocusTabs {
            focusTabBar.configure(
                tabs: FocusTab.allCases.map { ($0.rawValue, $0.title) },
                selected: focusTab.rawValue,
                scale: s,
                isDark: isDark,
            )
        }

        if animateTransition, let layer = sectionsContainer.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.24
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(fade, forKey: "startpageFade")

            let shift = CASpringAnimation(keyPath: "transform.translation.y")
            shift.mass = 1.0
            shift.stiffness = MotionTokens.panelSpec.stiffness
            shift.damping = MotionTokens.panelSpec.damping
            shift.fromValue = 6.0
            shift.toValue = 0.0
            shift.duration = shift.settlingDuration
            layer.add(shift, forKey: "startpageShiftY")
        }
        if animateTopSection {
            for v in [topTracksGrid, topTracksSkeleton, topArtistsShelf, topArtistsSkeleton] {
                if let l = v.layer {
                    let fade = CATransition()
                    fade.type = .fade
                    fade.duration = 0.24
                    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    l.add(fade, forKey: "topFade")

                    let shift = CASpringAnimation(keyPath: "transform.translation.y")
                    shift.mass = 1.0
                    shift.stiffness = MotionTokens.panelSpec.stiffness
                    shift.damping = MotionTokens.panelSpec.damping
                    shift.fromValue = 6.0
                    shift.toValue = 0.0
                    shift.duration = shift.settlingDuration
                    l.add(shift, forKey: "topShiftY")
                }
            }
        }

        // Recently played
        let recentItems = store.recentlyPlayedSection?.items ?? []
        showRecent = showOverview && !recentItems.isEmpty
        useCompactRecent = prefs.compactRecentlyPlayed
        if showRecent {
            recentHeader.setScale(s)
            let mapped = recentItems.compactMap { mapCardItem($0) }
            if useCompactRecent {
                quickPicksGrid.configure(items: mapped, scale: s, isDark: isDark, saturation: sat)
            } else {
                recentShelf.configure(items: mapped, cardSize: 150, scale: s, isDark: isDark, saturation: sat)
            }
        }

        // Top content
        let hasTopBucket = store.topContent[range] != nil
        let isTopLoading = !hasTopBucket && !topContentFailed
        let topTracks = (store.topContent[range]?.trackIds ?? []).compactMap { store.tracks[$0] }
        let topArtists = (store.topContent[range]?.artistIds ?? []).compactMap { store.artists[$0] }.map {
            CardItem(id: $0.id, kind: .artist, title: $0.name, subtitle: String(localized: "nav.artists"), images: $0.images, circular: true)
        }
        rangeControl.configure(selected: TopContentRange.allCases.firstIndex(of: range) ?? 1, scale: s, isDark: isDark, animated: animateTopSection)
        topModeControl.configure(selected: TopMode.allCases.firstIndex(of: topMode) ?? 0, scale: s, isDark: isDark, animated: animateTopSection)
        topTracksSkeleton.configure(count: 10, scale: s, isDark: isDark)
        topArtistsSkeleton.configure(count: 8, cardSize: 130, circular: true, scale: s, isDark: isDark)

        showCombinedTop = showOverview && prefs.combinedTopSection
        if showCombinedTop {
            layoutCombinedControls(scale: s)
            combinedTopHeader.setScale(s)
            combinedTopHeader.needsLayout = true
            showTopError = topContentFailed && !hasTopBucket
            showTopTracksSkeleton = !showTopError && isTopLoading && topMode == .tracks
            showTopArtistsSkeleton = !showTopError && isTopLoading && topMode == .artists
            showTopTracksInCombined = !showTopError && topMode == .tracks && !topTracks.isEmpty
            showTopArtistsInCombined = !showTopError && topMode == .artists && !topArtists.isEmpty
            if showTopTracksInCombined {
                topTracksGrid.configure(tracks: topTracks, scale: s, isDark: isDark, saturation: sat)
            } else if showTopArtistsInCombined {
                topArtistsShelf.configure(items: topArtists, cardSize: 130, scale: s, isDark: isDark, saturation: sat)
            }
            showSeparateTopTracks = false
            showSeparateTopArtists = false
        } else {
            // Reparent rangeControl only when actually showing separate Top Tracks & Top Artists headers.
            if showOverview && !prefs.combinedTopSection && rangeControl.superview !== topTracksHeader {
                rangeControl.removeFromSuperview()
                topTracksHeader.setTrailing(rangeControl)
            }
            showTopError = showOverview && topContentFailed && !hasTopBucket
            showTopTracksSkeleton = showOverview && isTopLoading
            showTopArtistsSkeleton = showOverview && isTopLoading
            showSeparateTopTracks = showOverview && !showTopError && !isTopLoading && !topTracks.isEmpty
            showSeparateTopArtists = showOverview && !showTopError && !isTopLoading && !topArtists.isEmpty
            if showSeparateTopTracks || showTopTracksSkeleton || showTopError {
                topTracksHeader.setScale(s)
                if showSeparateTopTracks {
                    topTracksGrid.configure(tracks: topTracks, scale: s, isDark: isDark, saturation: sat)
                }
            }
            if showSeparateTopArtists || showTopArtistsSkeleton {
                topArtistsHeader.setScale(s)
                if showSeparateTopArtists {
                    topArtistsShelf.configure(items: topArtists, cardSize: 130, scale: s, isDark: isDark, saturation: sat)
                }
            }
            showTopTracksInCombined = false
            showTopArtistsInCombined = false
        }

        // Discover shelves
        refreshCachedShelvesIfNeeded()
        showGenreMixes = showDiscover && prefs.showGenreMixes && !cachedShelves.genreMixesItems.isEmpty
        if showGenreMixes {
            genreMixesHeader.setTitle(cachedShelves.genreMixesTitle)
            genreMixesHeader.setScale(s)
            genreMixesShelf.configure(items: cachedShelves.genreMixesItems.compactMap(mapCardItem), cardSize: 150, scale: s, isDark: isDark, saturation: sat)
        }
        showMadeForYou = showDiscover && prefs.showMadeForYou && !cachedShelves.madeForYouItems.isEmpty
        if showMadeForYou {
            madeForYouHeader.setTitle(cachedShelves.madeForYouTitle)
            madeForYouHeader.setScale(s)
            madeForYouShelf.configure(items: cachedShelves.madeForYouItems.compactMap(mapCardItem), cardSize: 150, scale: s, isDark: isDark, saturation: sat)
        }
        showStations = showDiscover && prefs.showRecommendedStations && !cachedShelves.recommendedStationsItems.isEmpty
        if showStations {
            stationsHeader.setTitle(cachedShelves.recommendedStationsTitle)
            stationsHeader.setScale(s)
            stationsShelf.configure(items: cachedShelves.recommendedStationsItems.compactMap(mapCardItem), cardSize: 150, scale: s, isDark: isDark, saturation: sat)
        }

        // Your Albums
        let albums = store.userAlbumIds.prefix(Self.albumLimit).compactMap { store.albums[$0] }.map {
            CardItem(id: $0.id, kind: .album, title: $0.name, subtitle: $0.artistName, images: $0.images, circular: false)
        }
        showYourAlbums = showOverview && !albums.isEmpty
        if showYourAlbums {
            yourAlbumsHeader.setScale(s)
            let secColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.62 : 0.56)
            showAllAlbumsButton.attributedTitle = NSAttributedString(
                string: String(localized: "home.show_all"),
                attributes: [.font: NSFont.systemFont(ofSize: 11 * s, weight: .medium), .foregroundColor: secColor],
            )
            yourAlbumsShelf.configure(items: albums, cardSize: 150, scale: s, isDark: isDark, saturation: sat)
        }

        // Empty / error state
        let hasAnyContent = showRecent || showSeparateTopTracks || showSeparateTopArtists || showTopTracksInCombined || showTopArtistsInCombined || showTopTracksSkeleton || showTopArtistsSkeleton || showTopError || showGenreMixes || showMadeForYou || showStations || showYourAlbums
        if !hasAnyContent {
            showStatus = true
            if store.homeIsLoading {
                LowercaseUI.setText(statusLabel, String(localized: "loading.home"))
                canRetryStatus = false
            } else if let err = store.homeErrorMessage {
                LowercaseUI.setText(statusLabel, err)
                canRetryStatus = true
            } else if effectiveTab == .discover && store.hasLoadedHome {
                LowercaseUI.setText(statusLabel, String(localized: "home.discover.empty"))
                canRetryStatus = false
            } else {
                LowercaseUI.setText(statusLabel, String(localized: "startpage.empty"))
                canRetryStatus = false
            }
        } else {
            showStatus = false
            canRetryStatus = false
        }

        if bounds.width > 20 {
            if animateTopSection && showCombinedTop {
                let targetTopH = combinedTopContentHeight(width: bounds.width, scale: s)
                startTopHeightAnimationIfNeeded(from: currentTopSectionHeight, to: targetTopH)
            } else if topHeightLink == nil && showCombinedTop {
                currentTopSectionHeight = combinedTopContentHeight(width: bounds.width, scale: s)
            }
            let h = layoutDocumentForWidth(bounds.width)
            if topHeightLink == nil {
                notifyHeightIfNeeded(h)
            } else if topAnimTargetHeight > topAnimStartHeight {
                notifyHeightIfNeeded(h + (topAnimTargetHeight - currentTopSectionHeight))
            }
        }
    }

    private func layoutCombinedControls(scale s: CGFloat) {
        if topTracksHeader.currentTrailingView === rangeControl {
            topTracksHeader.setTrailing(nil)
        }
        if topModeControl.superview !== combinedControlsContainer {
            topModeControl.removeFromSuperview()
            combinedControlsContainer.addSubview(topModeControl)
        }
        if rangeControl.superview !== combinedControlsContainer {
            rangeControl.removeFromSuperview()
            combinedControlsContainer.addSubview(rangeControl)
        }
        let mW = topModeControl.preferredWidth()
        let mH = topModeControl.preferredHeight()
        let rW = rangeControl.preferredWidth()
        let rH = rangeControl.preferredHeight()
        let gap = 10 * s
        let totalW = mW + gap + rW
        let h = max(mH, rH)
        let nextSize = NSSize(width: totalW, height: h)
        combinedControlsContainer.fixedSize = nextSize
        if combinedControlsContainer.frame.size != nextSize {
            combinedControlsContainer.setFrameSize(nextSize)
        }
        let mf = NSRect(x: 0, y: (h - mH) * 0.5, width: mW, height: mH)
        if topModeControl.frame != mf { topModeControl.frame = mf }
        let rf = NSRect(x: mW + gap, y: (h - rH) * 0.5, width: rW, height: rH)
        if rangeControl.frame != rf { rangeControl.frame = rf }
        combinedTopHeader.needsLayout = true
    }

    private func mapCardItem(_ item: HomeItem) -> CardItem? {
        switch item {
        case let .album(id):
            guard let album = session.store.albums[id] else { return nil }
            return CardItem(id: id, kind: .album, title: album.name, subtitle: album.artistName, images: album.images, circular: false)
        case let .playlist(id):
            guard let pl = session.store.playlists[id] else { return nil }
            return CardItem(id: id, kind: .playlist, title: pl.name, subtitle: localizedTextString("metadata.by_owner", pl.ownerName), images: pl.images, circular: false)
        case let .artist(id):
            guard let artist = session.store.artists[id] else { return nil }
            return CardItem(id: id, kind: .artist, title: artist.name, subtitle: String(localized: "nav.artists"), images: artist.images, circular: true)
        }
    }

    private func refreshCachedShelvesIfNeeded() {
        let store = session.store
        let key = "\(store.homeSections.count)#\(store.homeSections.reduce(0) { $0 &+ $1.items.count })#\(store.userPlaylistIds.count)#\(store.playlists.count)#\(store.playlists[Self.daylistPlaylistId] != nil)"
        guard key != cachedShelves.cacheKey else { return }

        let nonRecent = store.homeSections.filter { !$0.isRecentlyPlayed }
        func matching(keywords: [String], excluding: [String] = []) -> HomeSection? {
            nonRecent.first { section in
                guard let t = section.title?.lowercased(), !t.isEmpty else { return false }
                return keywords.contains { t.contains($0) } && !excluding.contains { t.contains($0) }
            }
        }
        let matchedGenre = matching(keywords: ["your top mixes", "top mixes", "personal mixes", "genre mixes", "your mixes", "deine mix", "миксы", "подборк", "жанр"], excluding: ["made for", "daily mix", "сделано для"])
        let matchedMade = matching(keywords: ["made for", "сделано для", "специально для", "создано для", "für dich", "conçu pour", "daily mix"])
        let matchedStations = matching(keywords: ["recommended station", "recommended radio", "popular radio", "radio station", "stations", "станц", "радио"])

        var lazyIds: [String]?
        func candidateIds() -> [String] {
            if let lazyIds { return lazyIds }
            var ids: [String] = []
            for s in store.homeSections {
                for item in s.items {
                    if case let .playlist(id) = item { ids.append(id) }
                }
            }
            ids.append(contentsOf: store.userPlaylistIds)
            lazyIds = ids
            return ids
        }

        let daylistItem: HomeItem? = {
            if store.playlists[Self.daylistPlaylistId] != nil { return .playlist(Self.daylistPlaylistId) }
            if let found = store.playlists.values.first(where: { $0.name.localizedCaseInsensitiveContains("daylist") }) { return .playlist(found.id) }
            return nil
        }()

        var genreItems: [HomeItem] = []
        var seenGenre = Set<HomeItem>()
        if let daylistItem, seenGenre.insert(daylistItem).inserted { genreItems.append(daylistItem) }
        if let matched = matchedGenre {
            for item in matched.items where seenGenre.insert(item).inserted { genreItems.append(item) }
        }
        if genreItems.count <= 1 {
            for id in candidateIds() {
                guard let pl = store.playlists[id], pl.id != Self.daylistPlaylistId, !pl.name.localizedCaseInsensitiveContains("daylist"), !pl.name.localizedCaseInsensitiveContains("daily mix") else { continue }
                let lower = pl.name.lowercased()
                let isSpotify = pl.ownerId == "spotify" || pl.ownerName.caseInsensitiveCompare("Spotify") == .orderedSame
                if isSpotify, lower.contains("mix") || lower.contains("микс") {
                    if seenGenre.insert(.playlist(id)).inserted {
                        genreItems.append(.playlist(id))
                        if genreItems.count >= 16 { break }
                    }
                }
            }
        }

        let madeItems: [HomeItem]
        if let matched = matchedMade, !matched.items.isEmpty {
            madeItems = Array(matched.items.prefix(16))
        } else {
            var res: [HomeItem] = []; var seen = Set<HomeItem>()
            let markers = ["daily mix", "discover weekly", "release radar", "on repeat", "repeat rewind", "радар новинок", "открытия недели", "микс дня"]
            for id in candidateIds() {
                guard let pl = store.playlists[id] else { continue }
                let lower = pl.name.lowercased()
                let isSpotify = pl.ownerId == "spotify" || pl.ownerName.caseInsensitiveCompare("Spotify") == .orderedSame
                if isSpotify, markers.contains(where: { lower.contains($0) }), seen.insert(.playlist(id)).inserted {
                    res.append(.playlist(id))
                    if res.count >= 16 { break }
                }
            }
            madeItems = res
        }

        let stationItems: [HomeItem]
        if let matched = matchedStations, !matched.items.isEmpty {
            stationItems = Array(matched.items.prefix(16))
        } else {
            var res: [HomeItem] = []; var seen = Set<HomeItem>()
            for id in candidateIds() {
                guard let pl = store.playlists[id] else { continue }
                let lower = pl.name.lowercased()
                let isSpotify = pl.ownerId == "spotify" || pl.ownerName.caseInsensitiveCompare("Spotify") == .orderedSame
                if isSpotify, (lower.contains("radio") || lower.contains("радио") || lower.contains("station")), seen.insert(.playlist(id)).inserted {
                    res.append(.playlist(id))
                    if res.count >= 16 { break }
                }
            }
            stationItems = res
        }

        cachedShelves = CachedShelves(
            genreMixesTitle: matchedGenre?.title ?? String(localized: "home.section.genre_mixes"),
            genreMixesItems: Array(genreItems.prefix(16)),
            madeForYouTitle: matchedMade?.title ?? String(localized: "home.section.made_for_you"),
            madeForYouItems: madeItems,
            recommendedStationsTitle: matchedStations?.title ?? String(localized: "home.section.recommended_stations"),
            recommendedStationsItems: stationItems,
            cacheKey: key,
        )
    }

    // MARK: - Actions

    @objc private func handleShowAllAlbums() {
        navigationCoordinator.selectNavigationItem(.albums)
    }

    @objc private func handleRetry() {
        Task { @MainActor [weak self] in
            await self?.session.homeService.refresh()
        }
    }

    @objc private func handleTopRetry() {
        loadTopContent()
        refresh(animateTransition: false, animateTopSection: true)
    }
}

private final class AppKitFixedSizeContainer: NSView {
    var fixedSize: NSSize = .zero
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { fixedSize }
    override var fittingSize: NSSize { fixedSize }
}

// MARK: - Saturation Helper (cached off-main NSImage; zero live layer.filters GPU passes)

@MainActor
private enum AppKitMutedArtworkCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 200
        c.totalCostLimit = 24 * 1_048_576
        SmartCacheManager.shared.registerMemoryTrimHandler {
            c.removeAllObjects()
        }
        return c
    }()
    static func mutedImage(from source: NSImage, key: String, saturation: Double) -> NSImage {
        if saturation >= 0.995 { return source }
        let cacheKey = "\(key)#sat=\(Int((saturation * 100).rounded()))" as NSString
        if let hit = cache.object(forKey: cacheKey) { return hit }
        guard let srcCG = source.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let filter = CIFilter(name: "CIColorControls")
        else { return source }
        let ciImage = CIImage(cgImage: srcCG)
        filter.setValue(ciImage, forKey: kCIInputImageKey)
        filter.setValue(saturation, forKey: kCIInputSaturationKey)
        guard let out = filter.outputImage,
              let cg = ArtworkColorExtractor.sharedCIContext.createCGImage(out, from: out.extent)
        else {
            return source
        }
        let img = NSImage(cgImage: cg, size: source.size)
        img.cacheMode = .always
        let cost = max(1024, Int(source.size.width * source.size.height * 4))
        cache.setObject(img, forKey: cacheKey, cost: cost)
        return img
    }
}

private func applyArtworkSaturation(_: CALayer?, saturation _: Double) {}

private func applySpringScale(_ view: NSView, scale: CGFloat, offsetX: CGFloat = 0) {
    guard let layer = view.layer else { return }
    let b = layer.bounds
    var t = CATransform3DMakeTranslation(b.midX + offsetX, b.midY, 0)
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

// MARK: - Pure-AppKit Shimmer Skeletons (Your Top Tracks & Artists)

@MainActor
private final class AppKitTopTracksSkeletonView: NSView {
    private static let titleWidths: [CGFloat] = [130, 165, 145, 120, 155, 140, 150, 125, 160, 138]
    private static let artistWidths: [CGFloat] = [85, 110, 95, 80, 105, 90, 100, 82, 112, 88]

    private struct RowBones {
        let container: CALayer
        let rank: CALayer
        let art: CALayer
        let title: CALayer
        let artist: CALayer
        let divider: CALayer
    }

    private var rows: [RowBones] = []
    private var count = 10
    private var uiScale: CGFloat = 1.0
    private var isDark = true
    private var lastIsHiddenState = true

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isHidden: Bool {
        didSet {
            if isHidden != lastIsHiddenState {
                lastIsHiddenState = isHidden
                updateShimmer()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateShimmer()
    }

    func configure(count: Int, scale s: CGFloat, isDark: Bool) {
        self.count = count
        self.uiScale = s
        self.isDark = isDark
        while rows.count < count {
            let c = CALayer()
            let r = CALayer(); r.cornerRadius = 4; r.cornerCurve = .continuous
            let a = CALayer(); a.cornerRadius = 4; a.cornerCurve = .continuous
            let t = CALayer(); t.cornerRadius = 5; t.cornerCurve = .continuous
            let ar = CALayer(); ar.cornerRadius = 4; ar.cornerCurve = .continuous
            let d = CALayer()
            c.addSublayer(r); c.addSublayer(a); c.addSublayer(t); c.addSublayer(ar); c.addSublayer(d)
            layer?.addSublayer(c)
            rows.append(RowBones(container: c, rank: r, art: a, title: t, artist: ar, divider: d))
        }
        let bone = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.085).cgColor
        let div = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.08 : 0.07).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< rows.count {
            rows[i].container.isHidden = i >= count
            rows[i].container.opacity = Float(max(0.42, 1.0 - Double(i) * 0.05))
            rows[i].rank.backgroundColor = bone
            rows[i].art.backgroundColor = bone
            rows[i].title.backgroundColor = bone
            rows[i].artist.backgroundColor = bone
            rows[i].divider.backgroundColor = div
        }
        CATransaction.commit()
        updateShimmer()
        needsLayout = true
    }

    private func updateShimmer() {
        guard !isHidden, window != nil else {
            layer?.removeAnimation(forKey: "shimmer")
            return
        }
        if layer?.animation(forKey: "shimmer") == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.44
            pulse.duration = 0.92
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(pulse, forKey: "shimmer")
        }
    }

    private func metrics(width W: CGFloat, scale s: CGFloat) -> (cols: Int, colW: CGFloat, rowH: CGFloat, padX: CGFloat, gapX: CGFloat, gapY: CGFloat) {
        let padX = 28 * s
        let gapX = 16 * s
        let gapY = 2 * s
        let avail = max(1, W - padX * 2)
        let cols = max(1, Int((avail + gapX) / (260 * s + gapX)))
        let colW = max(160, floor((avail - gapX * CGFloat(cols - 1)) / CGFloat(cols)))
        let rowH = (36 * s).rounded() + 12
        return (cols, colW, rowH, padX, gapX, gapY)
    }

    func preferredHeight(width W: CGFloat, scale s: CGFloat) -> CGFloat {
        let m = metrics(width: W, scale: s)
        let rowCount = Int(ceil(Double(count) / Double(m.cols)))
        return CGFloat(rowCount) * m.rowH + CGFloat(max(0, rowCount - 1)) * m.gapY
    }

    override func layout() {
        super.layout()
        guard bounds.width > 20 else { return }
        let s = uiScale
        let m = metrics(width: bounds.width, scale: s)
        let hair = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< min(count, rows.count) {
            let col = i % m.cols
            let row = i / m.cols
            let f = CGRect(x: m.padX + CGFloat(col) * (m.colW + m.gapX), y: CGFloat(row) * (m.rowH + m.gapY), width: m.colW, height: m.rowH)
            let b = rows[i]
            b.container.frame = f
            let rankW = 18 * s
            let gap = 10 * s
            let artSide = (36 * s).rounded()
            var x: CGFloat = 8
            b.rank.frame = CGRect(x: x, y: (m.rowH - 12 * s) * 0.5, width: rankW, height: 12 * s)
            x += rankW + gap
            b.art.frame = CGRect(x: x, y: (m.rowH - artSide) * 0.5, width: artSide, height: artSide)
            x += artSide + gap
            let maxTextW = max(20, m.colW - x - 8)
            let tw = min(maxTextW, Self.titleWidths[i % Self.titleWidths.count] * s)
            let aw = min(maxTextW, Self.artistWidths[i % Self.artistWidths.count] * s)
            let totalH = 12 * s + 4 * s + 10 * s
            let top = (m.rowH - totalH) * 0.5
            b.title.frame = CGRect(x: x, y: top, width: tw, height: 12 * s)
            b.artist.frame = CGRect(x: x, y: top + 16 * s, width: aw, height: 10 * s)
            b.divider.frame = CGRect(x: 0, y: m.rowH - hair, width: m.colW, height: hair)
        }
        CATransaction.commit()
    }
}

@MainActor
private final class AppKitCardShelfSkeletonView: NSView {
    private struct CardBones {
        let container: CALayer
        let art: CALayer
        let title: CALayer
        let subtitle: CALayer
    }

    private var cards: [CardBones] = []
    private var count = 8
    private var cardSize: CGFloat = 130
    private var circular = true
    private var uiScale: CGFloat = 1.0
    private var lastIsHiddenState = true

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        isHidden = true
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isHidden: Bool {
        didSet {
            if isHidden != lastIsHiddenState {
                lastIsHiddenState = isHidden
                updateShimmer()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateShimmer()
    }

    func configure(count: Int, cardSize: CGFloat, circular: Bool, scale s: CGFloat, isDark: Bool) {
        self.count = count
        self.cardSize = cardSize
        self.circular = circular
        self.uiScale = s
        while cards.count < count {
            let c = CALayer()
            let a = CALayer()
            let t = CALayer(); t.cornerRadius = 5; t.cornerCurve = .continuous
            let sub = CALayer(); sub.cornerRadius = 4; sub.cornerCurve = .continuous
            c.addSublayer(a); c.addSublayer(t); c.addSublayer(sub)
            layer?.addSublayer(c)
            cards.append(CardBones(container: c, art: a, title: t, subtitle: sub))
        }
        let bone = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.085).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< cards.count {
            cards[i].container.isHidden = i >= count
            cards[i].container.opacity = Float(max(0.40, 1.0 - Double(i) * 0.08))
            cards[i].art.backgroundColor = bone
            cards[i].title.backgroundColor = bone
            cards[i].subtitle.backgroundColor = bone
            cards[i].subtitle.isHidden = circular
        }
        CATransaction.commit()
        updateShimmer()
        needsLayout = true
    }

    private func updateShimmer() {
        guard !isHidden, window != nil else {
            layer?.removeAnimation(forKey: "shimmer")
            return
        }
        if layer?.animation(forKey: "shimmer") == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.44
            pulse.duration = 0.92
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(pulse, forKey: "shimmer")
        }
    }

    func preferredHeight(scale s: CGFloat) -> CGFloat {
        let side = (cardSize * s).rounded()
        return side + 8 + (16 * s).rounded() + 2 + (14 * s).rounded() + 24 * s
    }

    override func layout() {
        super.layout()
        let s = uiScale
        let padX = 28 * s
        let padY = 12 * s
        let gap = 16 * s
        let side = (cardSize * s).rounded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< min(count, cards.count) {
            let c = cards[i]
            c.container.frame = CGRect(x: padX + CGFloat(i) * (side + gap), y: padY, width: side, height: bounds.height - padY * 2)
            c.art.frame = CGRect(x: 0, y: 0, width: side, height: side)
            c.art.cornerCurve = circular ? .circular : .continuous
            c.art.cornerRadius = circular ? side * 0.5 : 8
            let tw = side * 0.74
            c.title.frame = CGRect(x: circular ? (side - tw) * 0.5 : 0, y: side + 8, width: tw, height: 13 * s)
            c.subtitle.frame = CGRect(x: 0, y: side + 8 + 13 * s + 4, width: side * 0.44, height: 10 * s)
        }
        CATransaction.commit()
    }
}

// MARK: - 100% Pure-AppKit Liquid Glass Focus Tab Bar (zero NSHostingView overhead)

@MainActor
private final class AppKitStartpageFocusBar: NSView {
    private let bar = AppKitNativeSegmentedControl(labels: [], selected: 0, style: .glassPill)
    private var tabIds: [String] = []
    var onSelect: ((String) -> Void)?
    var onSizeChanged: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        bar.onSelect = { [weak self] idx in
            guard let self, self.tabIds.indices.contains(idx) else { return }
            self.onSelect?(self.tabIds[idx])
        }
        bar.onSizeChanged = { [weak self] in
            self?.onSizeChanged?()
        }
        addSubview(bar)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(tabs: [(String, String)], selected: String, scale s: CGFloat, isDark: Bool) {
        tabIds = tabs.map(\.0)
        let selectedIdx = tabIds.firstIndex(of: selected) ?? 0
        bar.configure(labels: tabs.map(\.1), selected: selectedIdx, scale: s, isDark: isDark, animated: true)
    }

    func preferredWidth(scale _: CGFloat) -> CGFloat {
        bar.preferredWidth()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Native Glass Quick Picks Grid

@MainActor
private final class AppKitQuickPickGridView: NSView {
    private final class AnimProxy: NSObject {
        weak var owner: AppKitQuickPickGridView?
        @objc func tick(_ link: CADisplayLink) {
            owner?.stepReflow(link)
        }
    }

    private struct FrameAnim {
        var start: NSRect
        var target: NSRect
        var velX: CGFloat = 0
        var velY: CGFloat = 0
        var velW: CGFloat = 0
        var velH: CGFloat = 0
        var startAlpha: CGFloat
        var targetAlpha: CGFloat
        var startTime: CFTimeInterval
        var alphaStartTime: CFTimeInterval
        var hideWhenDone: Bool
    }

    private lazy var animProxy = AnimProxy()
    private var reflowLink: CADisplayLink?
    private var reflowAnims: [Int: FrameAnim] = [:]
    private let spring = AppKitPanelMetrics.SpringSpec.inspector
    private var tiles: [AppKitQuickPickTileView] = []
    private var items: [AppKitStartpageView.CardItem] = []
    private var uiScale: CGFloat = 1.0
    private var lastCols: Int = 0
    private var lastCap: Int = 0
    var onSelect: ((AppKitStartpageView.CardItem) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        animProxy.owner = self
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopReflow()
        }
    }

    func configure(items: [AppKitStartpageView.CardItem], scale s: CGFloat, isDark: Bool, saturation: Double) {
        self.items = items
        self.uiScale = s
        let maxCount = min(8, items.count)
        while tiles.count < maxCount {
            let tile = AppKitQuickPickTileView()
            tile.onTap = { [weak self] item in self?.onSelect?(item) }
            addSubview(tile)
            tiles.append(tile)
        }
        for i in 0 ..< tiles.count {
            if i < maxCount {
                tiles[i].configure(item: items[i], scale: s, isDark: isDark, saturation: saturation)
            } else {
                tiles[i].isHidden = true
            }
        }
        needsLayout = true
    }

    private func metrics(width W: CGFloat, scale s: CGFloat) -> (cols: Int, cap: Int, tileW: CGFloat, tileH: CGFloat, padX: CGFloat, gap: CGFloat) {
        let padX = 28 * s
        let gap = 10 * s
        let avail = max(1, W - padX * 2)
        let cols = avail >= 960 * s ? 4 : (avail >= 560 * s ? 3 : 2)
        let cap = min(items.count, cols == 4 ? 8 : 6)
        let tileW = max(100, floor((avail - gap * CGFloat(cols - 1)) / CGFloat(cols)))
        let tileH = (46 * s).rounded() + 12 * s
        return (cols, cap, tileW, tileH, padX, gap)
    }

    func preferredHeight(width W: CGFloat, scale s: CGFloat) -> CGFloat {
        guard !items.isEmpty else { return 0 }
        let m = metrics(width: W, scale: s)
        let rows = Int(ceil(Double(m.cap) / Double(m.cols)))
        return CGFloat(rows) * m.tileH + CGFloat(max(0, rows - 1)) * m.gap
    }

    private func targetRect(for index: Int, metrics m: (cols: Int, cap: Int, tileW: CGFloat, tileH: CGFloat, padX: CGFloat, gap: CGFloat)) -> NSRect {
        let col = index % m.cols
        let row = index / m.cols
        return NSRect(x: m.padX + CGFloat(col) * (m.tileW + m.gap), y: CGFloat(row) * (m.tileH + m.gap), width: m.tileW, height: m.tileH)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 20, !items.isEmpty else { return }
        let m = metrics(width: bounds.width, scale: uiScale)
        let colsChanged = lastCols > 0 && lastCols != m.cols
        let prevCap = lastCap
        lastCols = m.cols
        lastCap = m.cap

        if colsChanged {
            let now = CACurrentMediaTime()
            var anims: [Int: FrameAnim] = [:]
            let maxTile = tiles.count
            for i in 0 ..< maxTile {
                if i < m.cap {
                    let target = targetRect(for: i, metrics: m)
                    let wasHidden = tiles[i].isHidden || i >= prevCap
                    let existing = reflowAnims[i]
                    let startRect = wasHidden ? target : tiles[i].frame
                    let startAlpha: CGFloat = wasHidden ? 0 : tiles[i].alphaValue
                    let vx = existing.map { spring.sample(from: $0.start.origin.x, to: $0.target.origin.x, velocity: $0.velX, elapsed: now - $0.startTime).velocity } ?? 0
                    let vy = existing.map { spring.sample(from: $0.start.origin.y, to: $0.target.origin.y, velocity: $0.velY, elapsed: now - $0.startTime).velocity } ?? 0
                    let vw = existing.map { spring.sample(from: $0.start.size.width, to: $0.target.size.width, velocity: $0.velW, elapsed: now - $0.startTime).velocity } ?? 0
                    let vh = existing.map { spring.sample(from: $0.start.size.height, to: $0.target.size.height, velocity: $0.velH, elapsed: now - $0.startTime).velocity } ?? 0
                    tiles[i].isHidden = false
                    tiles[i].alphaValue = startAlpha
                    anims[i] = FrameAnim(
                        start: startRect, target: target,
                        velX: wasHidden ? 0 : vx, velY: wasHidden ? 0 : vy,
                        velW: wasHidden ? 0 : vw, velH: wasHidden ? 0 : vh,
                        startAlpha: startAlpha, targetAlpha: 1,
                        startTime: now, alphaStartTime: now, hideWhenDone: false,
                    )
                } else if !tiles[i].isHidden {
                    // Fade exiting tiles smoothly instead of popping them off immediately.
                    anims[i] = FrameAnim(
                        start: tiles[i].frame, target: tiles[i].frame,
                        startAlpha: tiles[i].alphaValue, targetAlpha: 0,
                        startTime: now, alphaStartTime: now, hideWhenDone: true,
                    )
                }
            }
            reflowAnims = anims
            if reflowLink == nil, window != nil {
                let link = displayLink(target: animProxy, selector: #selector(AnimProxy.tick(_:)))
                link.add(to: .main, forMode: .common)
                reflowLink = link
            }
            return
        }

        if reflowLink != nil {
            let now = CACurrentMediaTime()
            var updated = reflowAnims
            for i in 0 ..< min(m.cap, tiles.count) {
                let target = targetRect(for: i, metrics: m)
                if let ex = updated[i] {
                    let sx = spring.sample(from: ex.start.origin.x, to: ex.target.origin.x, velocity: ex.velX, elapsed: now - ex.startTime)
                    let sy = spring.sample(from: ex.start.origin.y, to: ex.target.origin.y, velocity: ex.velY, elapsed: now - ex.startTime)
                    let sw = spring.sample(from: ex.start.size.width, to: ex.target.size.width, velocity: ex.velW, elapsed: now - ex.startTime)
                    let sh = spring.sample(from: ex.start.size.height, to: ex.target.size.height, velocity: ex.velH, elapsed: now - ex.startTime)
                    // Preserve original alphaStartTime so live drag updates never keep fading tiles dim.
                    updated[i] = FrameAnim(
                        start: NSRect(x: sx.value, y: sy.value, width: sw.value, height: sh.value),
                        target: target,
                        velX: sx.velocity, velY: sy.velocity, velW: sw.velocity, velH: sh.velocity,
                        startAlpha: ex.startAlpha, targetAlpha: 1,
                        startTime: now, alphaStartTime: ex.alphaStartTime, hideWhenDone: false,
                    )
                }
            }
            reflowAnims = updated
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< tiles.count {
            if i < m.cap {
                tiles[i].isHidden = false
                tiles[i].alphaValue = 1
                let f = targetRect(for: i, metrics: m)
                if tiles[i].frame != f {
                    tiles[i].frame = f
                }
            } else {
                tiles[i].isHidden = true
            }
        }
        CATransaction.commit()
    }

    private func stepReflow(_: CADisplayLink) {
        let now = CACurrentMediaTime()
        var allSettled = true
        var finished: [Int] = []
        // Avoid nested CATransaction.begin()/commit() inside CADisplayLink: on macOS 27 Tahoe
        // committing inside the tick triggers an eager NSDisplayCycleFlush + full _layoutViewTree.
        for (i, a) in reflowAnims where tiles.indices.contains(i) {
            let elapsed = now - a.startTime
            let sx = spring.sample(from: a.start.origin.x, to: a.target.origin.x, velocity: a.velX, elapsed: elapsed)
            let sy = spring.sample(from: a.start.origin.y, to: a.target.origin.y, velocity: a.velY, elapsed: elapsed)
            let sw = spring.sample(from: a.start.size.width, to: a.target.size.width, velocity: a.velW, elapsed: elapsed)
            let sh = spring.sample(from: a.start.size.height, to: a.target.size.height, velocity: a.velH, elapsed: elapsed)
            let alphaDur: CFTimeInterval = a.hideWhenDone ? 0.10 : 0.12
            let alphaRaw = min(1.0, max(0.0, (now - a.alphaStartTime) / alphaDur))
            let alphaEased = CGFloat(1.0 - pow(1.0 - alphaRaw, 3.0))
            let alpha = alphaRaw >= 1.0 ? a.targetAlpha : (a.startAlpha + (a.targetAlpha - a.startAlpha) * alphaEased)
            let f = NSRect(x: sx.value.rounded(), y: sy.value.rounded(), width: max(40, sw.value.rounded()), height: max(20, sh.value.rounded()))
            let cur = tiles[i].frame
            if cur != f {
                if cur.size == f.size {
                    tiles[i].setFrameOrigin(f.origin)
                } else {
                    tiles[i].frame = f
                }
            }
            if abs(tiles[i].alphaValue - alpha) > 0.005 {
                tiles[i].alphaValue = alpha
            }
            let settled = sx.settled && sy.settled && sw.settled && sh.settled && alphaRaw >= 1.0
            if settled || elapsed > 0.72 {
                if tiles[i].frame != a.target {
                    tiles[i].frame = a.target
                }
                tiles[i].alphaValue = a.hideWhenDone ? 1 : a.targetAlpha
                if a.hideWhenDone {
                    tiles[i].isHidden = true
                }
                finished.append(i)
            } else {
                allSettled = false
            }
        }
        for i in finished { reflowAnims.removeValue(forKey: i) }
        if allSettled || reflowAnims.isEmpty {
            stopReflow()
        }
    }

    private func stopReflow() {
        reflowLink?.invalidate()
        reflowLink = nil
        reflowAnims.removeAll()
    }
}

@MainActor
private final class AppKitQuickPickTileView: NSView {
    private var glassHost: NSView?
    private let content = FlippedView()
    private let artView = AppKitAspectFillImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var currentItem: AppKitStartpageView.CardItem?
    private var currentArtKey: String?
    private var artTask: Task<Void, Never>?
    private var uiScale: CGFloat = 1.0
    private var fullImage: NSImage?
    private var mutedImage: NSImage?
    private var saturation: Double = 1.0
    private var lastBoundsSize: NSSize = .zero
    private var isCircular = false
    var onTap: ((AppKitStartpageView.CardItem) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.clear.cgColor

        content.addSubview(artView)

        for l in [titleLabel, subtitleLabel] {
            l.isEditable = false
            l.isSelectable = false
            l.isBezeled = false
            l.drawsBackground = false
            l.usesSingleLineMode = true
            l.lineBreakMode = .byTruncatingTail
            content.addSubview(l)
        }
        titleLabel.textColor = .labelColor

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 12
            addSubview(glass)
            glassHost = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.wantsLayer = true
            vev.layer?.cornerRadius = 12
            vev.layer?.masksToBounds = true
            addSubview(vev)
            glassHost = vev
        }
        // Keep tile content directly above glassHost so NSGlassEffectView's ContentHolderView
        // never shifts/clips artView or labels on resize or column changes.
        addSubview(content)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(item: AppKitStartpageView.CardItem, scale s: CGFloat, isDark: Bool, saturation: Double) {
        currentItem = item
        uiScale = s
        self.saturation = saturation
        isCircular = item.circular

        let corner = (12 * s).rounded()
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassHost as? NSGlassEffectView {
            g.cornerRadius = corner
            g.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            g.tintColor = isDark ? nil : NSColor.white.withAlphaComponent(0.55)
        } else {
            glassHost?.layer?.cornerRadius = corner
        }

        let artSize = (46 * s).rounded()
        let artRadius = item.circular ? artSize * 0.5 : (6 * s)
        artView.isCircular = item.circular
        artView.cornerCurve = item.circular ? .circular : .continuous
        artView.cornerRadius = artRadius

        titleLabel.font = .systemFont(ofSize: 13 * s, weight: .semibold)
        LowercaseUI.setText(titleLabel, item.title)
        subtitleLabel.font = .systemFont(ofSize: 11.5 * s, weight: .regular)
        subtitleLabel.textColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.58 : 0.54)
        LowercaseUI.setText(subtitleLabel, item.subtitle)
        subtitleLabel.isHidden = item.subtitle.isEmpty

        let url = item.images.url(for: artSize, scale: 2.0)
        let key = "\(url?.absoluteString ?? "ph")#\(item.circular ? "c" : "r")"
        if currentArtKey != key {
            currentArtKey = key
            fullImage = nil
            mutedImage = nil
            artTask?.cancel()
            let ph = AppKitArtworkCache.placeholder(size: artSize, cornerRadius: artRadius, isDark: isDark, symbolName: item.circular ? "person.fill" : "music.note", circular: item.circular)
            if let url {
                if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: Int(artSize * 2)) {
                    let muted = AppKitMutedArtworkCache.mutedImage(from: cached, key: key, saturation: saturation)
                    fullImage = cached
                    mutedImage = muted
                    artView.image = muted
                } else {
                    artView.image = ph
                    let sat = saturation
                    artTask = Task { @MainActor [weak self] in
                        let img = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: Int(artSize * 2))
                        guard !Task.isCancelled, let self, self.currentArtKey == key, let img else { return }
                        let muted = AppKitMutedArtworkCache.mutedImage(from: img, key: key, saturation: sat)
                        self.fullImage = img
                        self.mutedImage = muted
                        self.artView.image = muted
                    }
                }
            } else {
                artView.image = ph
            }
        } else if let full = fullImage {
            mutedImage = AppKitMutedArtworkCache.mutedImage(from: full, key: key, saturation: saturation)
            artView.image = mutedImage
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            layer?.removeAnimation(forKey: "hoverScale")
            layer?.transform = CATransform3DIdentity
        }
        if glassHost?.frame != bounds { glassHost?.frame = bounds }
        if content.frame != bounds { content.frame = bounds }
        let s = uiScale
        let pad = 6 * s
        let artSize = (46 * s).rounded()
        let artRect = NSRect(x: pad, y: (bounds.height - artSize) * 0.5, width: artSize, height: artSize)
        if artView.frame != artRect { artView.frame = artRect }
        let textX = pad + artSize + 11 * s
        let textW = max(20, bounds.width - textX - pad)
        let tH = max(15, ceil(titleLabel.font?.boundingRectForFont.height ?? 16))
        if subtitleLabel.isHidden {
            let tf = NSRect(x: textX, y: (bounds.height - tH) * 0.5, width: textW, height: tH)
            if titleLabel.frame != tf { titleLabel.frame = tf }
        } else {
            let sH = max(13, ceil(subtitleLabel.font?.boundingRectForFont.height ?? 14))
            let total = tH + 2 * s + sH
            let top = (bounds.height - total) * 0.5
            let tf = NSRect(x: textX, y: top, width: textW, height: tH)
            let sf = NSRect(x: textX, y: top + tH + 2 * s, width: textW, height: sH)
            if titleLabel.frame != tf { titleLabel.frame = tf }
            if subtitleLabel.frame != sf { subtitleLabel.frame = sf }
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        if let full = fullImage {
            artView.image = full
        }
        applySpringScale(self, scale: 1.015)
    }

    override func mouseExited(with _: NSEvent) {
        if let muted = mutedImage {
            artView.image = muted
        }
        applySpringScale(self, scale: 1.0)
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local), let item = currentItem {
            onTap?(item)
        }
    }
}

// MARK: - Top Tracks Grid (Pure AppKit, Zero CoreText in layout)

@MainActor
private final class AppKitTopTracksGridView: NSView {
    private final class AnimProxy: NSObject {
        weak var owner: AppKitTopTracksGridView?
        @objc func tick(_ link: CADisplayLink) {
            owner?.stepReflow(link)
        }
    }

    private struct RowAnim {
        var start: NSRect
        var target: NSRect
        var velX: CGFloat = 0
        var velY: CGFloat = 0
        var velW: CGFloat = 0
        var velH: CGFloat = 0
        var startTime: CFTimeInterval
        var delay: CFTimeInterval
        var changesRow: Bool
    }

    private var rows: [AppKitStartpageTrackRow] = []
    private var tracks: [Track] = []
    private var uiScale: CGFloat = 1.0
    private var lastCols: Int = 0
    private var targetReflowWidth: CGFloat?
    private var hoveredIndex: Int?
    private var trackingArea: NSTrackingArea?
    private var resignObserver: NSObjectProtocol?
    private var reflowLink: CADisplayLink?
    private var reflowAnims: [Int: RowAnim] = [:]
    // Calm, near-critically-damped spring (zeta ~ 0.90) synchronized with the panel glide.
    private let spring = AppKitPanelMetrics.SpringSpec(stiffness: 290, damping: 30.5)
    private lazy var animProxy: AnimProxy = {
        let p = AnimProxy()
        p.owner = self
        return p
    }()
    var onPlay: ((Track) -> Void)?
    var onOpenArtist: ((String) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            stopReflow()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        if let window {
            resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.clearHover() }
            }
        } else {
            clearHover()
        }
    }

    func clearHover() {
        if let prev = hoveredIndex, rows.indices.contains(prev) {
            rows[prev].setHovered(false)
        }
        hoveredIndex = nil
    }

    func beginReflow(targetWidth: CGFloat) {
        guard !tracks.isEmpty, targetWidth > 20 else { return }
        let prevOverride = targetReflowWidth
        targetReflowWidth = targetWidth
        let targetCols = computeCols(width: targetWidth, scale: uiScale)
        if prevOverride == nil && lastCols > 0 && targetCols != lastCols {
            startReflow(toWidth: targetWidth, cols: targetCols)
        } else if let prevOverride, abs(prevOverride - targetWidth) > 1.0, lastCols > 0 {
            let prevCols = computeCols(width: prevOverride, scale: uiScale)
            if targetCols != prevCols || reflowLink != nil {
                startReflow(toWidth: targetWidth, cols: targetCols)
            }
        }
    }

    func endReflow() {
        guard targetReflowWidth != nil else { return }
        targetReflowWidth = nil
        guard bounds.width > 20, !tracks.isEmpty else { return }
        let settledCols = computeCols(width: bounds.width, scale: uiScale)
        if settledCols != lastCols {
            startReflow(toWidth: bounds.width, cols: settledCols)
        } else if reflowLink == nil {
            applyRowsLayout(cols: settledCols, width: bounds.width)
        }
    }

    func configure(tracks: [Track], scale s: CGFloat, isDark: Bool, saturation: Double) {
        stopReflow()
        clearHover()
        self.tracks = tracks
        self.uiScale = s
        while rows.count < tracks.count {
            let row = AppKitStartpageTrackRow()
            row.onPlay = { [weak self] t in self?.onPlay?(t) }
            row.onOpenArtist = { [weak self] id in self?.onOpenArtist?(id) }
            addSubview(row)
            rows.append(row)
        }
        for i in 0 ..< rows.count {
            if i < tracks.count {
                rows[i].isHidden = false
                rows[i].configure(rank: i + 1, track: tracks[i], scale: s, isDark: isDark, saturation: saturation)
            } else {
                rows[i].isHidden = true
            }
        }
        needsLayout = true
    }

    private func computeCols(width W: CGFloat, scale s: CGFloat) -> Int {
        let padX = 28 * s
        let gapX = 16 * s
        let avail = max(1, W - padX * 2)
        return max(1, Int((avail + gapX) / (260 * s + gapX)))
    }

    private func metrics(width W: CGFloat, scale s: CGFloat, colsOverride: Int? = nil) -> (cols: Int, colW: CGFloat, rowH: CGFloat, padX: CGFloat, gapX: CGFloat, gapY: CGFloat) {
        let padX = 28 * s
        let gapX = 16 * s
        let gapY = 2 * s
        let avail = max(1, W - padX * 2)
        let cols = max(1, colsOverride ?? computeCols(width: W, scale: s))
        let colW = max(160, floor((avail - gapX * CGFloat(cols - 1)) / CGFloat(cols)))
        let rowH = (36 * s).rounded() + 12
        return (cols, colW, rowH, padX, gapX, gapY)
    }

    private func targetRect(for index: Int, metrics m: (cols: Int, colW: CGFloat, rowH: CGFloat, padX: CGFloat, gapX: CGFloat, gapY: CGFloat)) -> NSRect {
        let col = index % m.cols
        let row = index / m.cols
        return NSRect(x: m.padX + CGFloat(col) * (m.colW + m.gapX), y: CGFloat(row) * (m.rowH + m.gapY), width: m.colW, height: m.rowH)
    }

    func preferredHeight(width W: CGFloat, scale s: CGFloat) -> CGFloat {
        guard !tracks.isEmpty else { return 0 }
        let effW = targetReflowWidth ?? W
        let m = metrics(width: effW, scale: s)
        let rowCount = Int(ceil(Double(tracks.count) / Double(m.cols)))
        return CGFloat(rowCount) * m.rowH + CGFloat(max(0, rowCount - 1)) * m.gapY
    }

    override func layout() {
        super.layout()
        guard bounds.width > 20, !tracks.isEmpty else { return }
        if reflowLink != nil {
            // Keep active spring flying straight to final destination without restarting every frame.
            return
        }
        let effW = targetReflowWidth ?? bounds.width
        let desiredCols = computeCols(width: effW, scale: uiScale)
        if lastCols > 0 && desiredCols != lastCols && window != nil {
            startReflow(toWidth: effW, cols: desiredCols)
            return
        }
        applyRowsLayout(cols: desiredCols, width: bounds.width)
    }

    /// Rearranges tiles directly to the destination column count (never visiting intermediate
    /// counts during panel slides) with a gentle ripple stagger, calm near-critical spring, and
    /// subtle opacity dip on rows changing lanes so crossings read softly and cleanly.
    private func startReflow(toWidth width: CGFloat, cols: Int) {
        let now = CACurrentMediaTime()
        let prevCols = lastCols > 0 ? lastCols : cols
        lastCols = cols
        clearHover()

        let m = metrics(width: width, scale: uiScale, colsOverride: cols)
        var anims: [Int: RowAnim] = [:]
        var staggerOrder = 0

        for i in 0 ..< tracks.count {
            let target = targetRect(for: i, metrics: m)
            let prevRow = i / prevCols
            let nextRow = i / cols
            let changesRow = prevRow != nextRow

            let ex = reflowAnims[i]
            let startRect: NSRect
            let vx: CGFloat, vy: CGFloat, vw: CGFloat, vh: CGFloat
            if let ex {
                let elapsed = max(0, now - ex.startTime - ex.delay)
                let sx = spring.sample(from: ex.start.origin.x, to: ex.target.origin.x, velocity: ex.velX, elapsed: elapsed)
                let sy = spring.sample(from: ex.start.origin.y, to: ex.target.origin.y, velocity: ex.velY, elapsed: elapsed)
                let sw = spring.sample(from: ex.start.size.width, to: ex.target.size.width, velocity: ex.velW, elapsed: elapsed)
                let sh = spring.sample(from: ex.start.size.height, to: ex.target.size.height, velocity: ex.velH, elapsed: elapsed)
                startRect = NSRect(x: sx.value, y: sy.value, width: sw.value, height: sh.value)
                vx = sx.velocity; vy = sy.velocity; vw = sw.velocity; vh = sh.velocity
            } else {
                startRect = rows[i].frame
                vx = 0; vy = 0; vw = 0; vh = 0
            }

            let delay: CFTimeInterval = changesRow ? Double(min(staggerOrder, 7)) * 0.016 : 0
            if changesRow { staggerOrder += 1 }
            // Keep stationary anchor rows slightly above lane-jumping rows during flight.
            rows[i].layer?.zPosition = changesRow ? 0 : 1
            anims[i] = RowAnim(
                start: startRect,
                target: target,
                velX: vx,
                velY: vy,
                velW: vw,
                velH: vh,
                startTime: now,
                delay: delay,
                changesRow: changesRow,
            )
        }

        reflowAnims = anims
        if reflowLink == nil, window != nil {
            let link = displayLink(target: animProxy, selector: #selector(AnimProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            reflowLink = link
        }
    }

    private func applyRowsLayout(cols: Int, width: CGFloat) {
        let m = metrics(width: width, scale: uiScale, colsOverride: cols)
        lastCols = cols
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< tracks.count {
            let f = targetRect(for: i, metrics: m)
            if rows[i].frame != f {
                if rows[i].frame.size == f.size {
                    rows[i].setFrameOrigin(f.origin)
                } else {
                    rows[i].frame = f
                }
            }
            rows[i].alphaValue = 1
            rows[i].layer?.zPosition = 0
        }
        CATransaction.commit()
    }

    private func stepReflow(_: CADisplayLink) {
        let now = CACurrentMediaTime()
        var allSettled = true
        var finished: [Int] = []

        // Avoid nested CATransaction.begin()/commit() inside CADisplayLink on macOS 27 Tahoe.
        let prevDisableActions = CATransaction.disableActions()
        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(prevDisableActions) }
        for (i, a) in reflowAnims where rows.indices.contains(i) {
            let elapsed = now - a.startTime - a.delay
            if elapsed < 0 {
                allSettled = false
                continue
            }
            let sx = spring.sample(from: a.start.origin.x, to: a.target.origin.x, velocity: a.velX, elapsed: elapsed)
            let sy = spring.sample(from: a.start.origin.y, to: a.target.origin.y, velocity: a.velY, elapsed: elapsed)
            let sw = spring.sample(from: a.start.size.width, to: a.target.size.width, velocity: a.velW, elapsed: elapsed)
            let sh = spring.sample(from: a.start.size.height, to: a.target.size.height, velocity: a.velH, elapsed: elapsed)
            let f = NSRect(x: sx.value, y: sy.value, width: max(80, sw.value), height: max(20, sh.value))
            let cur = rows[i].frame
            if cur != f {
                if abs(cur.width - f.width) < 0.05 && abs(cur.height - f.height) < 0.05 {
                    rows[i].setFrameOrigin(f.origin)
                } else {
                    rows[i].frame = f
                }
            }
            if a.changesRow {
                // Smooth sine bell dip (1.0 -> 0.70 -> 1.0) during mid-flight crossing.
                let progress = min(1.0, max(0.0, elapsed / 0.36))
                let dip = 1.0 - 0.30 * sin(progress * .pi)
                if abs(rows[i].alphaValue - dip) > 0.005 {
                    rows[i].alphaValue = dip
                }
            }
            let settled = sx.settled && sy.settled && sw.settled && sh.settled
            if settled || elapsed > 0.65 {
                if rows[i].frame != a.target {
                    rows[i].frame = a.target
                }
                rows[i].alphaValue = 1
                rows[i].layer?.zPosition = 0
                finished.append(i)
            } else {
                allSettled = false
            }
        }

        for i in finished { reflowAnims.removeValue(forKey: i) }
        if allSettled || reflowAnims.isEmpty {
            stopReflow()
            if let width = targetReflowWidth ?? (bounds.width > 20 ? bounds.width : nil) {
                applyRowsLayout(cols: computeCols(width: width, scale: uiScale), width: width)
            }
        }
    }

    private func stopReflow() {
        reflowLink?.invalidate()
        reflowLink = nil
        reflowAnims.removeAll()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for row in rows {
            if row.alphaValue != 1 { row.alphaValue = 1 }
            row.layer?.zPosition = 0
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with _: NSEvent) {
        clearHover()
    }

    private func updateHover(at pt: NSPoint) {
        let hit = (0 ..< tracks.count).first { !rows[$0].isHidden && rows[$0].frame.contains(pt) }
        if hit != hoveredIndex {
            if let prev = hoveredIndex, rows.indices.contains(prev) {
                rows[prev].setHovered(false)
            }
            hoveredIndex = hit
            if let hit, rows.indices.contains(hit) {
                rows[hit].setHovered(true)
            }
        }
        if let hit, rows.indices.contains(hit) {
            let local = rows[hit].convert(pt, from: self)
            rows[hit].updateArtistHover(at: local)
        }
    }
}

@MainActor
private final class AppKitStartpageTrackRow: NSView {
    private static let textInsetX: CGFloat = 2.0

    private let bgLayer = CALayer()
    private let dividerLayer = CALayer()
    private let rankLabel = NSTextField(labelWithString: "")
    private let artView = AppKitAspectFillImageView()
    private let playOverlay = NSView()
    private let playIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")
    private let artistUnderlineLayer = CALayer()
    private var isHovered = false
    private var isArtistHovered = false
    private var track: Track?
    private var currentArtKey: String?
    private var artTask: Task<Void, Never>?
    private var uiScale: CGFloat = 1.0
    private var fullImage: NSImage?
    private var mutedImage: NSImage?
    private var saturation: Double = 1.0
    private var isDark = true
    private var baseSecondaryColor: NSColor = NSColor.white.withAlphaComponent(0.56)
    private var cachedTitleH: CGFloat = 16
    private var cachedArtistH: CGFloat = 14
    private var cachedArtistGlyphW: CGFloat = 0
    private var cachedRankH: CGFloat = 15
    private var lastBoundsSize: NSSize = .zero
    private var artistHitRect: NSRect = .zero

    var onPlay: ((Track) -> Void)?
    var onOpenArtist: ((String) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        bgLayer.cornerRadius = 8
        bgLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(bgLayer)
        layer?.addSublayer(dividerLayer)

        rankLabel.isEditable = false
        rankLabel.isSelectable = false
        rankLabel.isBezeled = false
        rankLabel.drawsBackground = false
        rankLabel.alignment = .right
        addSubview(rankLabel)

        artView.cornerRadius = 4
        addSubview(artView)

        playOverlay.wantsLayer = true
        playOverlay.layer?.cornerRadius = 4
        playOverlay.layer?.cornerCurve = .continuous
        playOverlay.layer?.masksToBounds = true
        playOverlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        playOverlay.alphaValue = 0
        playOverlay.layer?.opacity = 0
        addSubview(playOverlay)

        playIconView.wantsLayer = true
        playIconView.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        playIconView.contentTintColor = .white
        playIconView.imageScaling = .scaleNone
        playOverlay.addSubview(playIconView)

        for l in [titleLabel, artistLabel] {
            l.isEditable = false
            l.isSelectable = false
            l.isBezeled = false
            l.drawsBackground = false
            l.usesSingleLineMode = true
            l.lineBreakMode = .byTruncatingTail
            l.wantsLayer = true
            addSubview(l)
        }

        artistUnderlineLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        artistUnderlineLayer.opacity = 0
        artistUnderlineLayer.cornerRadius = 0.5
        layer?.addSublayer(artistUnderlineLayer)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(rank: Int, track: Track, scale s: CGFloat, isDark: Bool, saturation: Double) {
        self.track = track
        self.uiScale = s
        self.isDark = isDark
        self.saturation = saturation
        isHovered = false
        isArtistHovered = false
        alphaValue = track.isPlayable ? 1.0 : 0.5
        toolTip = track.unplayableMessage

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgLayer.backgroundColor = NSColor.clear.cgColor
        dividerLayer.opacity = 1
        artistUnderlineLayer.removeAllAnimations()
        artistUnderlineLayer.opacity = 0
        playOverlay.layer?.removeAllAnimations()
        playOverlay.alphaValue = 0
        playOverlay.layer?.opacity = 0
        playIconView.layer?.removeAllAnimations()
        playIconView.layer?.transform = CATransform3DIdentity
        layer?.removeAnimation(forKey: "hoverScale")
        layer?.transform = CATransform3DIdentity
        CATransaction.commit()

        let secColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.56 : 0.52)
        baseSecondaryColor = secColor
        dividerLayer.backgroundColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.08 : 0.07).cgColor

        let rFont = NSFont.monospacedDigitSystemFont(ofSize: 13 * s, weight: .regular)
        rankLabel.font = rFont
        rankLabel.textColor = secColor
        rankLabel.stringValue = "\(rank)"
        cachedRankH = ceil(rFont.boundingRectForFont.height)

        let tFont = NSFont.systemFont(ofSize: 13 * s, weight: .regular)
        titleLabel.font = tFont
        titleLabel.textColor = .labelColor
        LowercaseUI.setText(titleLabel, track.name)
        cachedTitleH = ceil(tFont.boundingRectForFont.height)

        let aFont = NSFont.systemFont(ofSize: 11 * s, weight: .regular)
        artistLabel.font = aFont
        artistLabel.textColor = secColor
        LowercaseUI.setText(artistLabel, track.artistName)
        cachedArtistH = ceil(aFont.boundingRectForFont.height)
        let hoverColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.92)
        cachedArtistGlyphW = ceil((LowercaseUI.text(track.artistName) as NSString).size(withAttributes: [.font: aFont]).width)
        artistUnderlineLayer.backgroundColor = hoverColor.cgColor

        let artSide = (36 * s).rounded()
        let url = track.images.url(for: artSide, scale: 2.0)
        let key = url?.absoluteString ?? "ph"
        if currentArtKey != key {
            currentArtKey = key
            fullImage = nil
            mutedImage = nil
            artTask?.cancel()
            let ph = AppKitArtworkCache.placeholder(size: artSide, cornerRadius: 4, isDark: isDark)
            if let url {
                if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: Int(artSide * 2)) {
                    let muted = AppKitMutedArtworkCache.mutedImage(from: cached, key: key, saturation: saturation)
                    fullImage = cached
                    mutedImage = muted
                    artView.image = muted
                } else {
                    artView.image = ph
                    let sat = saturation
                    artTask = Task { @MainActor [weak self] in
                        let img = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: Int(artSide * 2))
                        guard !Task.isCancelled, let self, self.currentArtKey == key, let img else { return }
                        let muted = AppKitMutedArtworkCache.mutedImage(from: img, key: key, saturation: sat)
                        self.fullImage = img
                        self.mutedImage = muted
                        self.artView.image = self.isHovered ? img : muted
                    }
                }
            } else {
                artView.image = ph
            }
        } else if let full = fullImage {
            mutedImage = AppKitMutedArtworkCache.mutedImage(from: full, key: key, saturation: saturation)
            artView.image = isHovered ? full : mutedImage
        }
        needsLayout = true
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        let canPlay = track?.isPlayable ?? false
        let fill = hovered ? (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.075).cgColor : NSColor.clear.cgColor

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        bgLayer.backgroundColor = fill
        dividerLayer.opacity = hovered ? 0 : 1
        CATransaction.commit()

        let targetAlpha: Float = (hovered && canPlay) ? 1.0 : 0.0
        let targetScale: CGFloat = (hovered && canPlay) ? 1.0 : 0.82
        if let ol = playOverlay.layer {
            let startA = ol.presentation()?.opacity ?? ol.opacity
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = startA
            fade.toValue = targetAlpha
            fade.duration = hovered ? 0.16 : 0.13
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ol.opacity = targetAlpha
            CATransaction.commit()
            ol.add(fade, forKey: "playFade")
        }
        // Scale only the play glyph so the dark scrim covers 100% of the cover corners immediately.
        if let il = playIconView.layer {
            let b = il.bounds
            var t = CATransform3DMakeTranslation(b.midX, b.midY, 0)
            t = CATransform3DScale(t, targetScale, targetScale, 1)
            t = CATransform3DTranslate(t, -b.midX, -b.midY, 0)
            let scaleAnim = CABasicAnimation(keyPath: "transform")
            scaleAnim.fromValue = il.presentation()?.transform ?? il.transform
            scaleAnim.toValue = t
            scaleAnim.duration = hovered ? 0.18 : 0.13
            scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            il.transform = t
            CATransaction.commit()
            il.add(scaleAnim, forKey: "playScale")
        }

        if let img = hovered ? fullImage : mutedImage {
            artView.image = img
        }
        if !hovered {
            setArtistHovered(false)
        }
        applySpringScale(self, scale: hovered ? 1.016 : 1.0, offsetX: hovered ? 3 : 0)
    }

    func updateArtistHover(at localPoint: NSPoint) {
        let canLink = track?.artistId != nil
        setArtistHovered(canLink && artistHitRect.contains(localPoint))
    }

    private func setArtistHovered(_ hovered: Bool) {
        guard isArtistHovered != hovered else { return }
        isArtistHovered = hovered
        let hoverColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.92)
        if let labelLayer = artistLabel.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = hovered ? 0.16 : 0.14
            fade.timingFunction = CAMediaTimingFunction(name: hovered ? .easeOut : .easeIn)
            labelLayer.add(fade, forKey: "artistLinkColorFade")
        }
        artistLabel.textColor = hovered ? hoverColor : baseSecondaryColor

        artistUnderlineLayer.backgroundColor = hoverColor.cgColor
        let prevOpacity = artistUnderlineLayer.presentation()?.opacity ?? artistUnderlineLayer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artistUnderlineLayer.opacity = hovered ? 1.0 : 0.0
        CATransaction.commit()

        let opAnim = CABasicAnimation(keyPath: "opacity")
        opAnim.fromValue = prevOpacity
        opAnim.toValue = hovered ? 1.0 : 0.0
        opAnim.duration = hovered ? 0.16 : 0.14
        opAnim.timingFunction = CAMediaTimingFunction(name: hovered ? .easeOut : .easeIn)
        artistUnderlineLayer.add(opAnim, forKey: "artistUnderlineOpacity")
    }

    override func layout() {
        super.layout()
        let s = uiScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            layer?.removeAnimation(forKey: "hoverScale")
            layer?.transform = CATransform3DIdentity
        }
        bgLayer.frame = bounds
        let hair = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)
        dividerLayer.frame = CGRect(x: 0, y: bounds.height - hair, width: bounds.width, height: hair)
        CATransaction.commit()

        let rankW = 18 * s
        let gap = 10 * s
        let artSide = (36 * s).rounded()
        var x: CGFloat = 8
        let rf = NSRect(x: x, y: (bounds.height - cachedRankH) * 0.5, width: rankW, height: cachedRankH)
        if rankLabel.frame != rf { rankLabel.frame = rf }
        x += rankW + gap
        let af = NSRect(x: x, y: (bounds.height - artSide) * 0.5, width: artSide, height: artSide)
        if artView.frame != af { artView.frame = af }
        if playOverlay.frame != af { playOverlay.frame = af }
        let localIcon = NSRect(origin: .zero, size: af.size)
        if playIconView.frame != localIcon { playIconView.frame = localIcon }
        x += artSide + gap
        let textW = max(20, bounds.width - x - 8)
        let totalH = cachedTitleH + 1 + cachedArtistH
        let top = (bounds.height - totalH) * 0.5
        let tf = NSRect(x: x, y: top, width: textW, height: cachedTitleH)
        let arf = NSRect(x: x, y: top + cachedTitleH + 1, width: textW, height: cachedArtistH)
        if titleLabel.frame != tf { titleLabel.frame = tf }
        if artistLabel.frame != arf { artistLabel.frame = arf }
        let aLinkW = min(max(0, textW - Self.textInsetX * 2), max(0, cachedArtistGlyphW))
        artistHitRect = NSRect(x: arf.minX + Self.textInsetX, y: arf.minY - 1, width: aLinkW, height: cachedArtistH + 3)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artistUnderlineLayer.position = CGPoint(x: arf.minX + Self.textInsetX, y: arf.maxY - 1.0)
        artistUnderlineLayer.bounds = CGRect(x: 0, y: 0, width: aLinkW, height: 1.0)
        CATransaction.commit()
    }

    override func mouseUp(with event: NSEvent) {
        guard let track else { return }
        let local = convert(event.locationInWindow, from: nil)
        if let artistId = track.artistId, artistHitRect.contains(local) {
            if event.clickCount == 1 {
                onOpenArtist?(artistId)
            }
            return
        }
        if SmartAudioPreferences.shared.playOnSingleClick {
            if event.clickCount == 1 {
                onPlay?(track)
            }
        } else if event.clickCount >= 2 {
            onPlay?(track)
        }
    }
}

// MARK: - Horizontal Native Card Shelf

@MainActor
private final class AppKitCardShelfView: NSView {
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private var cards: [AppKitShelfCardView] = []
    private var items: [AppKitStartpageView.CardItem] = []
    private var cardSize: CGFloat = 150
    private var uiScale: CGFloat = 1.0
    var onSelect: ((AppKitStartpageView.CardItem) -> Void)?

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
        scrollView.documentView = docView
        addSubview(scrollView)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(items: [AppKitStartpageView.CardItem], cardSize: CGFloat, scale s: CGFloat, isDark: Bool, saturation: Double) {
        self.items = items
        self.cardSize = cardSize
        self.uiScale = s
        while cards.count < items.count {
            let card = AppKitShelfCardView()
            card.onTap = { [weak self] item in self?.onSelect?(item) }
            docView.addSubview(card)
            cards.append(card)
        }
        for i in 0 ..< cards.count {
            if i < items.count {
                cards[i].isHidden = false
                cards[i].configure(item: items[i], size: cardSize, scale: s, isDark: isDark, saturation: saturation)
            } else {
                cards[i].isHidden = true
            }
        }
        needsLayout = true
    }

    func preferredHeight(scale s: CGFloat) -> CGFloat {
        let side = (cardSize * s).rounded()
        return side + 8 + (16 * s).rounded() + 2 + (14 * s).rounded() + 24 * s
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
        let countW = CGFloat(items.count) * side
        let gapsW = CGFloat(max(0, items.count - 1)) * gap
        let docW = padX * 2 + countW + gapsW
        let docFrame = NSRect(x: 0, y: 0, width: max(bounds.width, docW), height: bounds.height)
        if docView.frame != docFrame { docView.frame = docFrame }
    }
}

@MainActor
private final class AppKitShelfCardView: NSView {
    private let artView = AppKitAspectFillImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var currentItem: AppKitStartpageView.CardItem?
    private var currentArtKey: String?
    private var artTask: Task<Void, Never>?
    private var fullImage: NSImage?
    private var mutedImage: NSImage?
    private var saturation: Double = 1.0
    private var isCircular = false
    private var cachedTitleH: CGFloat = 16
    private var cachedSubtitleH: CGFloat = 14
    var onTap: ((AppKitStartpageView.CardItem) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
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

    func configure(item: AppKitStartpageView.CardItem, size: CGFloat, scale s: CGFloat, isDark: Bool, saturation: Double) {
        currentItem = item
        self.saturation = saturation
        isCircular = item.circular

        let artSide = (size * s).rounded()
        let radius = item.circular ? artSide * 0.5 : 8
        artView.isCircular = item.circular
        artView.cornerCurve = item.circular ? .circular : .continuous
        artView.cornerRadius = radius

        let tFont = NSFont.systemFont(ofSize: 13 * s, weight: .semibold)
        let sFont = NSFont.systemFont(ofSize: 11 * s, weight: .regular)
        titleLabel.font = tFont
        LowercaseUI.setText(titleLabel, item.title)
        titleLabel.alignment = item.circular ? .center : .left
        subtitleLabel.font = sFont
        subtitleLabel.textColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.58 : 0.54)
        LowercaseUI.setText(subtitleLabel, item.subtitle)
        subtitleLabel.alignment = item.circular ? .center : .left
        subtitleLabel.isHidden = item.subtitle.isEmpty || item.circular
        cachedTitleH = ceil(tFont.boundingRectForFont.height)
        cachedSubtitleH = ceil(sFont.boundingRectForFont.height)

        let url = item.images.url(for: artSide, scale: 2.0)
        let key = "\(url?.absoluteString ?? "ph")#\(item.circular ? "c" : "r")"
        if currentArtKey != key {
            currentArtKey = key
            fullImage = nil
            mutedImage = nil
            artTask?.cancel()
            let ph = AppKitArtworkCache.placeholder(size: artSide, cornerRadius: radius, isDark: isDark, symbolName: item.circular ? "person.fill" : "music.note", circular: item.circular)
            if let url {
                if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: Int(artSide * 2)) {
                    let muted = AppKitMutedArtworkCache.mutedImage(from: cached, key: key, saturation: saturation)
                    fullImage = cached
                    mutedImage = muted
                    artView.image = muted
                } else {
                    artView.image = ph
                    let sat = saturation
                    artTask = Task { @MainActor [weak self] in
                        let img = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: Int(artSide * 2))
                        guard !Task.isCancelled, let self, self.currentArtKey == key, let img else { return }
                        let muted = AppKitMutedArtworkCache.mutedImage(from: img, key: key, saturation: sat)
                        self.fullImage = img
                        self.mutedImage = muted
                        self.artView.image = muted
                    }
                }
            } else {
                artView.image = ph
            }
        } else if let full = fullImage {
            mutedImage = AppKitMutedArtworkCache.mutedImage(from: full, key: key, saturation: saturation)
            artView.image = mutedImage
        }
        needsLayout = true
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

    override func mouseEntered(with _: NSEvent) {
        if let full = fullImage { artView.image = full }
        applySpringScale(self, scale: 1.03)
    }

    override func mouseExited(with _: NSEvent) {
        if let muted = mutedImage { artView.image = muted }
        applySpringScale(self, scale: 1.0)
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local), let item = currentItem {
            onTap?(item)
        }
    }
}
