//
//  PlaylistAddTracksOverlay.swift
//  Glidify
//
//  Pure-AppKit Liquid Glass track-search overlay matching CommandPaletteOverlay (⌘K):
//  - Identical 54pt single header, 46pt rows, 28x28 rounded covers, ESC chip, border overlay,
//    gliding spring selection pill, 1.012 hover lift, and zero-mush / zero-blink typing engine.
//  - Monochrome Liquid Glass circular '+' <-> '✓' toggle button with spring pop/morph;
//    clicking '✓' removes the track from the playlist directly.
//

import AppKit
import QuartzCore
import SwiftUI

extension Notification.Name {
    static let showPlaylistAddTracks = Notification.Name("showPlaylistAddTracks")
}

struct PlaylistAddTracksOverlay: NSViewRepresentable {
    let playlistId: String
    let session: LoggedInSession
    let playbackViewModel: PlaybackViewModel
    let onRegisterDismiss: ((() -> Void)?) -> Void
    let onDismiss: () -> Void

    func makeNSView(context _: Context) -> PlaylistAddTracksNSView {
        let view = PlaylistAddTracksNSView(
            playlistId: playlistId,
            session: session,
            playbackViewModel: playbackViewModel,
            onDismiss: onDismiss,
        )
        onRegisterDismiss { [weak view] in
            view?.dismissAnimated()
        }
        return view
    }

    func updateNSView(_ nsView: PlaylistAddTracksNSView, context _: Context) {
        nsView.updateContext(
            playlistId: playlistId,
            session: session,
            playbackViewModel: playbackViewModel,
            onDismiss: onDismiss,
        )
        onRegisterDismiss { [weak nsView] in
            nsView?.dismissAnimated()
        }
    }

    static func dismantleNSView(_ nsView: PlaylistAddTracksNSView, coordinator _: ()) {
        nsView.tearDownImmediately()
    }
}

private final class AddTracksHeightLinkProxy: NSObject {
    weak var owner: PlaylistAddTracksNSView?
    init(owner: PlaylistAddTracksNSView) {
        self.owner = owner
    }

    @objc func tick(_: CADisplayLink) {
        MainActor.assumeIsolated {
            owner?.stepHeightAnimation()
        }
    }
}

private final class AddTracksBorderView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }
}

private final class FlippedAddTracksView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class PlaylistAddTracksNSView: NSView, NSTextFieldDelegate {
    private var playlistId: String
    private var session: LoggedInSession
    private var playbackViewModel: PlaybackViewModel
    private var onDismiss: () -> Void

    private let backdropLayer = CALayer()
    private let cardShadowView = NSView()
    private let glassView: NSView
    private let contentView = FlippedAddTracksView()
    private let borderOverlay = AddTracksBorderView()

    private let searchIconView = NSImageView()
    private let searchField = NSTextField()
    private let spinner = NSProgressIndicator()
    private let clearButton = NSButton()
    private let escButton = NSButton()
    private let dividerLayer = CALayer()
    private let emptyLabel = NSTextField(labelWithString: "")

    private let scrollView = NSScrollView()
    private let documentView = FlippedAddTracksView()
    private let sectionLabel = NSTextField(labelWithString: "")
    private let selectionPillLayer = CALayer()

    private var rows: [Track] = []
    private var rowViews: [AddTrackRowView] = []
    private var rowViewsById: [String: AddTrackRowView] = [:]
    private var trailingExitViews: [AddTrackRowView] = []
    private var tailCleanupGeneration = 0

    /// Tracks item UIDs currently inside this playlist (keyed by trackId) for clean removal.
    private var playlistUidsByTrackId: [String: [String]] = [:]
    private var busyTrackIds: Set<String> = []
    private var selectedIndex: Int = 0
    private var lastSelectedID: String?
    private var query = ""
    private var remoteQuery = ""
    private var remoteTracks: [Track] = []
    private var searchTask: Task<Void, Never>?
    private var isSearching = false
    private var isEmptyLabelShown = false
    private var hasAnimatedIn = false
    private var isClosing = false
    private var hasFinishedDismiss = false

    private var keyMonitor: Any?
    private var pointerMonitor: Any?
    private var trackingArea: NSTrackingArea?
    private var windowKeyObserver: NSObjectProtocol?
    private var appActiveObserver: NSObjectProtocol?
    private var previousAcceptsMouseMovedEvents: Bool?
    private weak var previousFirstResponder: NSResponder?
    private var lastMouseWindowPoint: NSPoint?

    // Critically damped CADisplayLink height animation (exact match to CommandPaletteOverlay).
    private lazy var heightLinkProxy = AddTracksHeightLinkProxy(owner: self)
    private var heightDisplayLink: CADisplayLink?
    private var displayedCardHeight: CGFloat = 0
    private var targetCardHeight: CGFloat = 0
    private var heightStart: CGFloat = 0
    private var heightStartVelocity: CGFloat = 0
    private var heightCurrentVelocity: CGFloat = 0
    private var heightStartTime: CFTimeInterval = 0
    private var currentCardWidth: CGFloat = 560
    private var currentCardTopY: CGFloat = 150
    private var currentDocHeight: CGFloat = 0
    private var lastBoundsSize: CGSize = .zero

    // Pixel-matched constants from CommandPaletteOverlay.
    private static let cardCornerRadius: CGFloat = 20
    private static let headerHeight: CGFloat = 54
    private static let dividerHeight: CGFloat = 1
    private static let maxPreferredCardWidth: CGFloat = 560
    private static let maxPreferredCardHeight: CGFloat = 468
    private static let emptyListHeight: CGFloat = 76
    private static let sectionHeaderTop: CGFloat = 10
    private static let sectionHeight: CGFloat = 24
    private static let rowStartY: CGFloat = 30
    private static let rowHeight: CGFloat = 46
    private static let rowSpacing: CGFloat = 2

    override var isFlipped: Bool { true }

    init(
        playlistId: String,
        session: LoggedInSession,
        playbackViewModel: PlaybackViewModel,
        onDismiss: @escaping () -> Void,
    ) {
        self.playlistId = playlistId
        self.session = session
        self.playbackViewModel = playbackViewModel
        self.onDismiss = onDismiss

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = Self.cardCornerRadius
            glass.appearance = NSAppearance(named: .darkAqua)
            glass.wantsLayer = true
            glassView = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.state = .active
            vev.appearance = NSAppearance(named: .darkAqua)
            vev.wantsLayer = true
            vev.layer?.cornerRadius = Self.cardCornerRadius
            vev.layer?.cornerCurve = .continuous
            vev.layer?.masksToBounds = true
            glassView = vev
        }

        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true

        setupUI()
        syncExistingTrackUids()
        rebuildRows(animateNewRows: false, animateHeight: false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateContext(
        playlistId: String,
        session: LoggedInSession,
        playbackViewModel: PlaybackViewModel,
        onDismiss: @escaping () -> Void,
    ) {
        let changed = self.playlistId != playlistId
        self.playlistId = playlistId
        self.session = session
        self.playbackViewModel = playbackViewModel
        self.onDismiss = onDismiss
        if changed {
            detachTrailingExitViews()
            busyTrackIds.removeAll()
            lastSelectedID = nil
            selectedIndex = 0
            for v in rowViews {
                v.removeFromSuperview()
            }
            rowViews.removeAll()
            rowViewsById.removeAll()
            rows.removeAll()
            syncExistingTrackUids()
            updatePlaceholder()
            rebuildRows(animateNewRows: true, animateHeight: true)
        }
    }

    private func syncExistingTrackUids() {
        var map: [String: [String]] = [:]
        if let playlist = session.store.playlists[playlistId] {
            for item in playlist.items {
                map[item.trackId, default: []].append(item.uid)
            }
        }
        playlistUidsByTrackId = map
    }

    private func setupUI() {
        backdropLayer.backgroundColor = NSColor.black.withAlphaComponent(0.36).cgColor
        backdropLayer.opacity = 0
        layer?.addSublayer(backdropLayer)

        cardShadowView.wantsLayer = true
        cardShadowView.layer?.backgroundColor = NSColor.clear.cgColor
        cardShadowView.layer?.masksToBounds = false
        cardShadowView.layer?.shadowColor = NSColor.black.cgColor
        cardShadowView.layer?.shadowOpacity = 0.48
        cardShadowView.layer?.shadowRadius = 28
        cardShadowView.layer?.shadowOffset = CGSize(width: 0, height: -14)
        cardShadowView.layer?.opacity = 0
        addSubview(cardShadowView)

        cardShadowView.addSubview(glassView)

        // Content lives in a clipped sibling above NSGlassEffectView so zero rows/pills escape the 20pt curve.
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor(white: 0.06, alpha: 0.46).cgColor
        contentView.layer?.cornerRadius = Self.cardCornerRadius
        contentView.layer?.cornerCurve = .continuous
        contentView.layer?.masksToBounds = true
        cardShadowView.addSubview(contentView)

        let iconConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        searchIconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        searchIconView.contentTintColor = NSColor.white.withAlphaComponent(0.68)
        contentView.addSubview(searchIconView)

        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 16, weight: .regular)
        searchField.textColor = .white
        searchField.usesSingleLineMode = true
        searchField.cell?.wraps = false
        searchField.cell?.isScrollable = true
        searchField.delegate = self
        updatePlaceholder()
        contentView.addSubview(searchField)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        contentView.addSubview(spinner)

        let clearConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear")?
            .withSymbolConfiguration(clearConfig)
        clearButton.isBordered = false
        clearButton.contentTintColor = NSColor.white.withAlphaComponent(0.46)
        clearButton.target = self
        clearButton.action = #selector(handleClear)
        clearButton.isHidden = true
        contentView.addSubview(clearButton)

        escButton.title = "ESC"
        escButton.isBordered = false
        escButton.wantsLayer = true
        escButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        escButton.layer?.cornerRadius = 5
        escButton.layer?.cornerCurve = .continuous
        escButton.attributedTitle = NSAttributedString(
            string: "ESC",
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.62),
            ],
        )
        escButton.target = self
        escButton.action = #selector(handleEscapeClick)
        contentView.addSubview(escButton)

        dividerLayer.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        contentView.layer?.addSublayer(dividerLayer)

        emptyLabel.stringValue = String(localized: "playlist.add_tracks.empty")
        emptyLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        emptyLabel.alignment = .center
        emptyLabel.wantsLayer = true
        emptyLabel.layer?.opacity = 0
        emptyLabel.isHidden = true
        contentView.addSubview(emptyLabel)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.scrollerInsets = NSEdgeInsets(top: 4, left: 0, bottom: 12, right: 2)
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = documentView
        contentView.addSubview(scrollView)

        documentView.wantsLayer = true
        documentView.layer?.backgroundColor = NSColor.clear.cgColor

        selectionPillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.125).cgColor
        selectionPillLayer.cornerRadius = 10
        selectionPillLayer.cornerCurve = .continuous
        selectionPillLayer.opacity = 0
        selectionPillLayer.zPosition = -1
        documentView.layer?.addSublayer(selectionPillLayer)

        sectionLabel.stringValue = String(localized: "palette.section.tracks")
        sectionLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        sectionLabel.textColor = NSColor.white.withAlphaComponent(0.46)
        sectionLabel.lineBreakMode = .byTruncatingTail
        documentView.addSubview(sectionLabel)

        borderOverlay.layer?.cornerRadius = Self.cardCornerRadius
        borderOverlay.layer?.cornerCurve = .continuous
        borderOverlay.layer?.borderWidth = 0.75
        borderOverlay.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        cardShadowView.addSubview(borderOverlay)
    }

    private func updatePlaceholder() {
        let name = session.store.playlists[playlistId]?.name ?? String(localized: "detail.kind.playlist")
        searchField.placeholderAttributedString = NSAttributedString(
            string: String(localized: "playlist.add_tracks.header \(name)"),
            attributes: [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.46),
            ],
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(atWindowPoint: event.locationInWindow, ignoreStationary: false)
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(atWindowPoint: event.locationInWindow, ignoreStationary: false)
    }

    override func mouseExited(with _: NSEvent) {
        clearButtonHovers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            stopMonitors()
            stopHeightAnimation()
            return
        }
        ensureMouseMovedEnabled(on: window)
        if !hasAnimatedIn {
            hasAnimatedIn = true
            previousFirstResponder = window.firstResponder
            layoutCard(animateHeight: false)
            focusSearchField()
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, !self.isClosing, self.window === window else { return }
                if window.firstResponder !== self.searchField.currentEditor() {
                    self.focusSearchField()
                }
                self.ensureMouseMovedEnabled(on: window)
                self.syncHoverFromScreenLocation()
            }
            installKeyMonitor()
            startPointerMonitor()
            installWindowObservers(for: window)
            animateIn()
        }
    }

    private func ensureMouseMovedEnabled(on window: NSWindow) {
        if previousAcceptsMouseMovedEvents == nil {
            previousAcceptsMouseMovedEvents = window.acceptsMouseMovedEvents
        }
        if !window.acceptsMouseMovedEvents {
            window.acceptsMouseMovedEvents = true
        }
    }

    private func restoreMouseMovedEnabled() {
        if let prev = previousAcceptsMouseMovedEvents, let window {
            window.acceptsMouseMovedEvents = prev
        }
        previousAcceptsMouseMovedEvents = nil
    }

    private func focusSearchField() {
        guard let window else { return }
        window.makeFirstResponder(searchField)
        if let editor = searchField.currentEditor() as? NSTextView {
            editor.insertionPointColor = .white
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if !cardShadowView.frame.contains(pt) {
            dismissAnimated()
            return
        }
        focusSearchField()
    }

    // MARK: - Window Monitors & Focus Recovery

    private func installWindowObservers(for window: NSWindow) {
        removeWindowObservers()
        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosing, let win = self.window else { return }
                win.acceptsMouseMovedEvents = true
                self.updateTrackingAreas()
                self.lastMouseWindowPoint = nil
                self.syncHoverFromScreenLocation()
            }
        }
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosing, let win = self.window else { return }
                win.acceptsMouseMovedEvents = true
                self.updateTrackingAreas()
                self.lastMouseWindowPoint = nil
                self.syncHoverFromScreenLocation()
            }
        }
    }

    private func removeWindowObservers() {
        if let windowKeyObserver {
            NotificationCenter.default.removeObserver(windowKeyObserver)
            self.windowKeyObserver = nil
        }
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
            self.appActiveObserver = nil
        }
    }

    private func installKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isClosing, let window = self.window, event.window === window else { return event }
            if let editor = self.searchField.currentEditor() as? NSTextView, editor.hasMarkedText() {
                return event
            }
            switch event.keyCode {
            case 53: // Escape
                self.dismissAnimated()
                return nil
            case 125: // Down
                self.moveSelection(by: 1)
                return nil
            case 126: // Up
                self.moveSelection(by: -1)
                return nil
            case 36: // Return
                if self.rows.indices.contains(self.selectedIndex) {
                    self.toggleTrack(self.rows[self.selectedIndex])
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private func startPointerMonitor() {
        guard pointerMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.mouseEntered, .mouseExited, .mouseMoved, .cursorUpdate, .scrollWheel]
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, let window = self.window else { return event }
            if let evWin = event.window, evWin !== window {
                return event
            }
            switch event.type {
            case .mouseEntered, .mouseExited, .cursorUpdate:
                if let ownerView = event.trackingArea?.owner as? NSView, ownerView.isDescendant(of: self) {
                    return event
                }
                return nil
            case .mouseMoved:
                if !self.isClosing {
                    let screenPt = NSEvent.mouseLocation
                    let winPt = window.convertPoint(fromScreen: screenPt)
                    self.updateHover(atWindowPoint: winPt, ignoreStationary: true)
                }
                return nil
            case .scrollWheel:
                let ptInSelf = self.convert(event.locationInWindow, from: nil)
                if self.cardShadowView.frame.contains(ptInSelf) {
                    // Refresh hovered track after scroll settles on next tick.
                    DispatchQueue.main.async { [weak self] in
                        self?.syncHoverFromScreenLocation(force: true)
                    }
                    return event
                }
                return nil
            default:
                return event
            }
        }
    }

    private func stopMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
            self.pointerMonitor = nil
        }
        removeWindowObservers()
        restoreMouseMovedEnabled()
    }

    private func clearButtonHovers() {
        for rv in rowViews {
            rv.resetButtonHover()
        }
    }

    private func syncHoverFromScreenLocation(force: Bool = false) {
        guard let window, window.isVisible else { return }
        let winPt = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        updateHover(atWindowPoint: winPt, ignoreStationary: !force)
    }

    private func updateHover(atWindowPoint winPt: NSPoint, ignoreStationary: Bool) {
        guard !isClosing, !scrollView.isHidden else {
            clearButtonHovers()
            return
        }
        if ignoreStationary,
           let last = lastMouseWindowPoint,
           abs(last.x - winPt.x) < 0.5,
           abs(last.y - winPt.y) < 0.5
        {
            return
        }
        lastMouseWindowPoint = winPt

        let ptInScroll = scrollView.convert(winPt, from: nil)
        guard scrollView.bounds.contains(ptInScroll) else {
            clearButtonHovers()
            return
        }
        let docPt = documentView.convert(winPt, from: nil)
        // Gap-free vertical hit-test so hover reacts immediately even across the 2pt rowSpacing.
        if let idx = rowViews.firstIndex(where: { docPt.y >= $0.frame.minY - 1.5 && docPt.y <= $0.frame.maxY + 1.5 }) {
            setSelectedIndex(idx, animated: true)
        }
        for rv in rowViews {
            let localPt = rv.convert(winPt, from: nil)
            rv.updateButtonHover(localPoint: localPt)
        }
    }

    func tearDownImmediately() {
        searchTask?.cancel()
        searchTask = nil
        detachTrailingExitViews()
        stopHeightAnimation()
        stopMonitors()
    }

    // MARK: - Open / Close / Height Animations (Exact ⌘K curves)

    private func centeredTransform(scale: CGFloat, translateY: CGFloat = 0) -> CATransform3D {
        guard let cardLayer = cardShadowView.layer else { return CATransform3DIdentity }
        let cx = cardLayer.bounds.width * 0.5
        let cy = cardLayer.bounds.height * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy + translateY, 0)
        return t
    }

    private func animateIn() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let cardLayer = cardShadowView.layer else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.opacity = 1
        cardLayer.opacity = 1
        cardLayer.transform = CATransform3DIdentity
        CATransaction.commit()

        let backdropAnim = CABasicAnimation(keyPath: "opacity")
        backdropAnim.fromValue = 0.0
        backdropAnim.toValue = 1.0
        backdropAnim.duration = reduceMotion ? 0.24 : 0.34
        backdropAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        backdropLayer.add(backdropAnim, forKey: "openOpacity")

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.0
        opacityAnim.toValue = 1.0
        opacityAnim.duration = reduceMotion ? 0.22 : 0.26
        opacityAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        cardLayer.add(opacityAnim, forKey: "openOpacity")

        if !reduceMotion {
            let transformAnim = CABasicAnimation(keyPath: "transform")
            transformAnim.fromValue = centeredTransform(scale: 0.96, translateY: 0)
            transformAnim.toValue = CATransform3DIdentity
            transformAnim.duration = 0.34
            transformAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            cardLayer.add(transformAnim, forKey: "openTransform")
        }
    }

    func dismissAnimated() {
        guard !isClosing else { return }
        isClosing = true
        searchTask?.cancel()
        searchTask = nil
        detachTrailingExitViews()
        spinner.stopAnimation(nil)
        stopHeightAnimation()
        stopMonitors()

        if let win = window,
           let prev = previousFirstResponder as? NSView,
           prev.window === win,
           !prev.isDescendant(of: self)
        {
            win.makeFirstResponder(prev)
        } else {
            window?.makeFirstResponder(nil)
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let cardLayer = cardShadowView.layer else {
            finishDismiss()
            return
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            self?.finishDismiss()
        }

        let closeTiming = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)

        let bOpacity = CABasicAnimation(keyPath: "opacity")
        bOpacity.fromValue = backdropLayer.presentation()?.opacity ?? backdropLayer.opacity
        bOpacity.toValue = 0.0
        bOpacity.duration = 0.26
        bOpacity.timingFunction = closeTiming
        backdropLayer.opacity = 0
        backdropLayer.add(bOpacity, forKey: "closeOpacity")

        let cOpacity = CABasicAnimation(keyPath: "opacity")
        cOpacity.fromValue = cardLayer.presentation()?.opacity ?? cardLayer.opacity
        cOpacity.toValue = 0.0
        cOpacity.duration = 0.20
        cOpacity.timingFunction = closeTiming
        cardLayer.opacity = 0
        cardLayer.add(cOpacity, forKey: "closeOpacity")

        if !reduceMotion {
            let endTransform = centeredTransform(scale: 0.975, translateY: 0)
            let cTransform = CABasicAnimation(keyPath: "transform")
            cTransform.fromValue = cardLayer.presentation()?.transform ?? cardLayer.transform
            cTransform.toValue = endTransform
            cTransform.duration = 0.22
            cTransform.timingFunction = closeTiming
            cardLayer.transform = endTransform
            cardLayer.add(cTransform, forKey: "closeTransform")
        }

        CATransaction.commit()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            self?.finishDismiss()
        }
    }

    private func finishDismiss() {
        guard !hasFinishedDismiss else { return }
        hasFinishedDismiss = true
        stopHeightAnimation()
        stopMonitors()
        onDismiss()
    }

    fileprivate func stepHeightAnimation() {
        let now = CACurrentMediaTime()
        let elapsed = max(0, now - heightStartTime)
        let omega: CGFloat = 19.0
        let d = heightStart - targetCardHeight
        let coeff = heightStartVelocity + omega * d
        let decay = exp(-omega * CGFloat(elapsed))
        let pos = targetCardHeight + (d + coeff * CGFloat(elapsed)) * decay
        let vel = (heightStartVelocity - omega * coeff * CGFloat(elapsed)) * decay

        if (abs(pos - targetCardHeight) < 0.35 && abs(vel) < 6.0) || elapsed > 0.55 {
            displayedCardHeight = targetCardHeight
            heightCurrentVelocity = 0
            applyCardGeometry(cardHeight: targetCardHeight)
            stopHeightAnimation()
            return
        }

        displayedCardHeight = pos
        heightCurrentVelocity = vel
        applyCardGeometry(cardHeight: pos)
    }

    private func stopHeightAnimation() {
        heightDisplayLink?.invalidate()
        heightDisplayLink = nil
        heightCurrentVelocity = 0
    }

    private func layoutCard(animateHeight: Bool) {
        guard bounds.width > 10, bounds.height > 10 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        CATransaction.commit()

        let cardWidth = round(min(Self.maxPreferredCardWidth, max(360, bounds.width - 32)))
        let maxCardHeight = round(min(Self.maxPreferredCardHeight, max(220, bounds.height - 88)))
        let maxListHeight = max(Self.emptyListHeight, maxCardHeight - Self.headerHeight - Self.dividerHeight)
        let cardTopY = round(max(40, (bounds.height - maxCardHeight) * 0.40))

        let docHeight = currentDocHeight
        let listHeight = rows.isEmpty
            ? Self.emptyListHeight
            : round(min(maxListHeight, docHeight))
        let desiredHeight = Self.headerHeight + Self.dividerHeight + listHeight

        currentCardWidth = cardWidth
        currentCardTopY = cardTopY
        targetCardHeight = desiredHeight

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animateHeight || reduceMotion || displayedCardHeight < 1 || abs(displayedCardHeight - desiredHeight) < 0.5 {
            stopHeightAnimation()
            displayedCardHeight = desiredHeight
            applyCardGeometry(cardHeight: desiredHeight)
            return
        }

        heightStart = displayedCardHeight
        heightStartVelocity = heightCurrentVelocity
        heightStartTime = CACurrentMediaTime()
        if heightDisplayLink == nil {
            let link = displayLink(target: heightLinkProxy, selector: #selector(AddTracksHeightLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            heightDisplayLink = link
        }
        applyCardGeometry(cardHeight: displayedCardHeight)
    }

    private func applyCardGeometry(cardHeight rawHeight: CGFloat) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let cardW = currentCardWidth
        let cardH = max(Self.headerHeight + Self.dividerHeight + Self.emptyListHeight, rawHeight)
        let listH = max(0, cardH - Self.headerHeight - Self.dividerHeight)
        let cardX = round((bounds.width - cardW) * 0.5)
        let cardSize = CGSize(width: cardW, height: cardH)
        let localBounds = CGRect(origin: .zero, size: cardSize)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardShadowView.frame = NSRect(x: cardX, y: currentCardTopY, width: cardW, height: cardH)
        glassView.frame = localBounds
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.cornerRadius = Self.cardCornerRadius
        }
        contentView.frame = localBounds
        borderOverlay.frame = localBounds

        // Exact CommandPaletteOverlay header geometry:
        searchIconView.frame = CGRect(x: 16, y: (Self.headerHeight - 18) * 0.5, width: 18, height: 18)

        let escWidth: CGFloat = 34
        let escHeight: CGFloat = 20
        let escX = cardW - 14 - escWidth
        escButton.frame = CGRect(x: escX, y: (Self.headerHeight - escHeight) * 0.5, width: escWidth, height: escHeight)

        var trailingX = escX - 8
        let showClear = !query.isEmpty
        clearButton.isHidden = !showClear
        if showClear {
            let clearSize: CGFloat = 20
            trailingX -= clearSize
            clearButton.frame = CGRect(x: trailingX, y: (Self.headerHeight - clearSize) * 0.5, width: clearSize, height: clearSize)
            trailingX -= 6
        }

        if isSearching {
            let spSize: CGFloat = 16
            trailingX -= spSize
            spinner.frame = CGRect(x: trailingX, y: (Self.headerHeight - spSize) * 0.5, width: spSize, height: spSize)
            trailingX -= 8
        }

        let fieldX: CGFloat = 42
        let fieldHeight = max(20, ceil(searchField.intrinsicContentSize.height))
        searchField.frame = CGRect(
            x: fieldX,
            y: (Self.headerHeight - fieldHeight) * 0.5,
            width: max(80, trailingX - fieldX),
            height: fieldHeight,
        )

        dividerLayer.frame = CGRect(x: 0, y: Self.headerHeight, width: cardW, height: Self.dividerHeight)

        let contentY = Self.headerHeight + Self.dividerHeight
        emptyLabel.frame = CGRect(x: 16, y: contentY + (listH - 20) * 0.5, width: cardW - 32, height: 20)

        scrollView.isHidden = rows.isEmpty
        scrollView.frame = CGRect(x: 0, y: contentY, width: cardW, height: listH)
        documentView.frame = CGRect(x: 0, y: 0, width: cardW, height: max(listH, currentDocHeight))
        sectionLabel.frame = CGRect(x: 18, y: Self.sectionHeaderTop, width: max(60, cardW - 36), height: 16)
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        guard bounds.width > 10, bounds.height > 10 else { return }
        let sizeChanged = lastBoundsSize != bounds.size
        lastBoundsSize = bounds.size
        if sizeChanged {
            layoutCard(animateHeight: false)
        }
        if hasAnimatedIn && cardShadowView.layer?.opacity == 0 && !isClosing {
            animateIn()
        }
    }

    // MARK: - Search & Deterministic Zero-Blink Rows

    @objc private func handleEscapeClick() {
        dismissAnimated()
    }

    @objc private func handleClear() {
        searchField.stringValue = ""
        query = ""
        remoteQuery = ""
        remoteTracks = []
        searchTask?.cancel()
        setSearching(false)
        clearButton.isHidden = true
        rebuildRows(animateNewRows: true, animateHeight: true)
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        focusSearchField()
    }

    private func setSearching(_ loading: Bool) {
        guard isSearching != loading else { return }
        isSearching = loading
        if loading {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        applyCardGeometry(cardHeight: displayedCardHeight > 0 ? displayedCardHeight : targetCardHeight)
    }

    func controlTextDidChange(_: Notification) {
        let next = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        query = next
        clearButton.isHidden = next.isEmpty

        searchTask?.cancel()
        guard next.count >= 2 else {
            remoteTracks = []
            remoteQuery = ""
            setSearching(false)
            rebuildRows(animateNewRows: true, animateHeight: true)
            return
        }

        // Mark searching before rebuild so prior remote hits narrow smoothly instead of flashing away.
        setSearching(true)
        rebuildRows(animateNewRows: true, animateHeight: true)

        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self else { return }
            let partner = PartnerAPI()
            let response = try? await partner.searchTracks(next, offset: 0, limit: 18)
            guard !Task.isCancelled else { return }
            let found = response?.entities.compactMap(Track.init(pathfinder:)) ?? []
            self.session.store.upsertTracks(found)
            self.remoteQuery = next
            self.remoteTracks = found
            self.setSearching(false)
            self.rebuildRows(animateNewRows: true, animateHeight: true)
        }
    }

    private func detachTrailingExitViews() {
        tailCleanupGeneration += 1
        for v in trailingExitViews {
            v.layer?.removeAllAnimations()
            v.removeFromSuperview()
        }
        trailingExitViews.removeAll()
    }

    private func computeFilteredTracks() -> [Track] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: [Track] = []
        var seen = Set<String>()

        if trimmed.isEmpty {
            for id in session.store.savedTrackIds.prefix(20) {
                if let t = session.store.tracks[id], seen.insert(t.id).inserted {
                    result.append(t)
                }
            }
            if result.count < 20 {
                let extras = session.store.tracks.values
                    .filter { !seen.contains($0.id) }
                    .sorted { lhs, rhs in
                        let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                        if cmp != .orderedSame { return cmp == .orderedAscending }
                        let artCmp = lhs.artistName.localizedCaseInsensitiveCompare(rhs.artistName)
                        if artCmp != .orderedSame { return artCmp == .orderedAscending }
                        return lhs.id < rhs.id
                    }
                for t in extras where seen.insert(t.id).inserted {
                    result.append(t)
                    if result.count >= 20 { break }
                }
            }
            return result
        }

        let lower = trimmed.lowercased()
        var savedRank: [String: Int] = [:]
        savedRank.reserveCapacity(session.store.savedTrackIds.count)
        for (idx, id) in session.store.savedTrackIds.enumerated() {
            if savedRank[id] == nil {
                savedRank[id] = idx
            }
        }

        func matchTier(_ track: Track) -> Int? {
            let name = track.name.lowercased()
            let artist = track.artistName.lowercased()
            if name.hasPrefix(lower) { return 0 }
            if name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(lower) }) {
                return 1
            }
            if artist.hasPrefix(lower) { return 2 }
            if name.contains(lower) { return 3 }
            if artist.contains(lower) { return 4 }
            return nil
        }

        let rankedLocals: [(track: Track, tier: Int, saved: Int)] = session.store.tracks.values.compactMap { track in
            guard let tier = matchTier(track) else { return nil }
            return (track, tier, savedRank[track.id] ?? Int.max)
        }
        .sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.saved != rhs.saved { return lhs.saved < rhs.saved }
            let nameCmp = lhs.track.name.localizedCaseInsensitiveCompare(rhs.track.name)
            if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
            let artCmp = lhs.track.artistName.localizedCaseInsensitiveCompare(rhs.track.artistName)
            if artCmp != .orderedSame { return artCmp == .orderedAscending }
            return lhs.track.id < rhs.track.id
        }

        for entry in rankedLocals.prefix(8) where seen.insert(entry.track.id).inserted {
            result.append(entry.track)
        }

        if remoteQuery == trimmed {
            for t in remoteTracks where seen.insert(t.id).inserted {
                result.append(t)
                if result.count >= 24 { break }
            }
        } else if isSearching, !remoteTracks.isEmpty {
            for t in remoteTracks where seen.insert(t.id).inserted {
                if matchTier(t) != nil {
                    result.append(t)
                    if result.count >= 24 { break }
                }
            }
        }

        return result
    }

    private func setEmptyLabelVisible(_ visible: Bool, animated: Bool) {
        guard visible != isEmptyLabelShown else { return }
        isEmptyLabelShown = visible
        guard let layer = emptyLabel.layer else {
            emptyLabel.isHidden = !visible
            return
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animated || reduceMotion {
            layer.removeAnimation(forKey: "emptyFade")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = visible ? 1 : 0
            CATransaction.commit()
            emptyLabel.isHidden = !visible
            return
        }
        if visible {
            emptyLabel.isHidden = false
        }
        let fromOpacity = layer.presentation()?.opacity ?? layer.opacity
        let toOpacity: Float = visible ? 1 : 0
        CATransaction.begin()
        if !visible {
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, !self.isEmptyLabelShown else { return }
                self.emptyLabel.isHidden = true
            }
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromOpacity
        fade.toValue = toOpacity
        fade.duration = visible ? 0.18 : 0.12
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        layer.opacity = toOpacity
        layer.add(fade, forKey: "emptyFade")
        CATransaction.commit()
    }

    private func docHeight(forCount count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return Self.rowStartY + CGFloat(count) * (Self.rowHeight + Self.rowSpacing) + 10
    }

    private func rebuildRows(animateNewRows: Bool, animateHeight: Bool) {
        let result = computeFilteredTracks()
        let prevIdsOrdered = rows.map(\.id)
        let nextIdsOrdered = result.map(\.id)
        let cardW = currentCardWidth > 10 ? currentCardWidth : Self.maxPreferredCardWidth
        let contentW = max(200, cardW - 16)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldShowEmpty = result.isEmpty && !isSearching
        setEmptyLabelVisible(shouldShowEmpty, animated: animateNewRows)

        sectionLabel.isHidden = result.isEmpty

        // Exact same visible tracks in the exact same order: touch zero views, zero animations.
        if prevIdsOrdered == nextIdsOrdered, !rowViews.isEmpty {
            rows = result
            for (idx, track) in result.enumerated() where rowViews.indices.contains(idx) {
                let rv = rowViews[idx]
                rv.setState(
                    isAdded: !(playlistUidsByTrackId[track.id] ?? []).isEmpty,
                    isBusy: busyTrackIds.contains(track.id),
                    animateMorph: false,
                )
                let targetY = Self.rowStartY + CGFloat(idx) * (Self.rowHeight + Self.rowSpacing)
                if abs(rv.frame.width - contentW) > 0.5 || abs(rv.frame.origin.y - targetY) > 0.5 {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    rv.frame = NSRect(x: 8, y: targetY, width: contentW, height: Self.rowHeight)
                    CATransaction.commit()
                }
            }
            currentDocHeight = docHeight(forCount: result.count)
            if abs(documentView.frame.width - cardW) > 0.5 {
                layoutCard(animateHeight: animateHeight)
            }
            return
        }

        detachTrailingExitViews()

        let prevCount = rows.count
        let prevIdxById = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
        let prevSelectedID = lastSelectedID
        let hadRows = !rows.isEmpty

        let isPureShrink = !result.isEmpty && result.count < prevCount && zip(prevIdsOrdered, nextIdsOrdered).allSatisfy(==)
        let isPureAppend = !rows.isEmpty && result.count > prevCount && zip(prevIdsOrdered, nextIdsOrdered).allSatisfy(==)
        let smoothTiming = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        if isPureShrink, animateNewRows, !reduceMotion {
            let keep = result.count
            let trailing = Array(rowViews[keep...])
            trailingExitViews = trailing
            rowViews = Array(rowViews[..<keep])
            rows = result
            rowViewsById = Dictionary(uniqueKeysWithValues: zip(result.map(\.id), rowViews))
            for (idx, track) in result.enumerated() {
                rowViews[idx].setState(
                    isAdded: !(playlistUidsByTrackId[track.id] ?? []).isEmpty,
                    isBusy: busyTrackIds.contains(track.id),
                    animateMorph: false,
                )
            }
            if selectedIndex >= keep {
                selectedIndex = 0
                lastSelectedID = result[0].id
                applyRowSelectionVisuals(animated: true)
                updatePillPosition(animated: true)
            }

            let exitTiming = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            for rv in trailing {
                rv.isExiting = true
                guard let layer = rv.layer else { continue }
                let fromOpacity = layer.presentation()?.opacity ?? layer.opacity
                layer.removeAnimation(forKey: "rowFade")
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = fromOpacity
                fade.toValue = 0.0
                fade.duration = 0.11
                fade.timingFunction = exitTiming
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.opacity = 0
                CATransaction.commit()
                layer.add(fade, forKey: "rowExitFade")
            }

            currentDocHeight = docHeight(forCount: result.count)
            if scrollView.contentView.bounds.origin.y > 0.5 {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            layoutCard(animateHeight: animateHeight)

            let gen = tailCleanupGeneration
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(125))
                guard !Task.isCancelled, let self, self.tailCleanupGeneration == gen else { return }
                self.detachTrailingExitViews()
            }
            return
        }

        // General update (exact same zero-mush / zero-blink contract as Command+K):
        // - Drop removed rows immediately (0 ms) so old and new text never overlap.
        // - Reuse existing views by track.id at opacity 1 so decoded artwork never blinks.
        // - Appended rows in empty space fade 0 -> 1 with a light stagger.
        // - In-place replacement rows start immediately readable (0.55 -> 1.0, 0.11 s).
        var reusable = rowViewsById
        let nextIds = Set(nextIdsOrdered)
        for (id, oldView) in reusable where !nextIds.contains(id) {
            reusable.removeValue(forKey: id)
            oldView.layer?.removeAllAnimations()
            oldView.removeFromSuperview()
        }

        var newRowViews: [AddTrackRowView] = []
        var newRowViewsById: [String: AddTrackRowView] = [:]
        var y: CGFloat = Self.rowStartY

        for (idx, track) in result.enumerated() {
            let isAdded = !(playlistUidsByTrackId[track.id] ?? []).isEmpty
            let isBusy = busyTrackIds.contains(track.id)
            let targetFrame = NSRect(x: 8, y: y, width: contentW, height: Self.rowHeight)

            if let existing = reusable.removeValue(forKey: track.id) {
                let stayedSameSlot = prevIdxById[track.id] == idx
                existing.isExiting = false
                if !stayedSameSlot {
                    existing.resetButtonHover()
                }
                existing.setState(isAdded: isAdded, isBusy: isBusy, animateMorph: false)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                existing.layer?.removeAnimation(forKey: "rowExitFade")
                existing.frame = targetFrame
                existing.layer?.opacity = 1
                CATransaction.commit()
                newRowViews.append(existing)
                newRowViewsById[track.id] = existing
            } else {
                let rowView = AddTrackRowView(
                    track: track,
                    isAdded: isAdded,
                    isBusy: isBusy,
                    onToggle: { [weak self] in
                        self?.toggleTrack(track)
                    },
                )
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                rowView.frame = targetFrame
                rowView.layer?.opacity = 1
                CATransaction.commit()
                documentView.addSubview(rowView)
                newRowViews.append(rowView)
                newRowViewsById[track.id] = rowView

                if animateNewRows, !reduceMotion, let layer = rowView.layer {
                    let isAppendedEmptySlot = isPureAppend || idx >= prevCount || !hadRows
                    let op = CABasicAnimation(keyPath: "opacity")
                    op.fromValue = isAppendedEmptySlot ? 0.0 : 0.55
                    op.toValue = 1.0
                    op.duration = isAppendedEmptySlot ? 0.18 : 0.11
                    if isAppendedEmptySlot {
                        let staggerIdx = isPureAppend ? (idx - prevCount) : idx
                        op.beginTime = CACurrentMediaTime() + Double(min(max(0, staggerIdx), 6)) * 0.014
                        op.fillMode = .backwards
                    }
                    op.timingFunction = smoothTiming
                    layer.add(op, forKey: "rowFade")
                }
            }

            y += Self.rowHeight + Self.rowSpacing
        }

        rows = result
        rowViews = newRowViews
        rowViewsById = newRowViewsById

        if let prevID = prevSelectedID, let keptIdx = result.firstIndex(where: { $0.id == prevID }) {
            selectedIndex = keptIdx
        } else {
            selectedIndex = result.isEmpty ? 0 : min(max(0, selectedIndex), result.count - 1)
            lastSelectedID = result.indices.contains(selectedIndex) ? result[selectedIndex].id : nil
        }

        applyRowSelectionVisuals(animated: false)
        currentDocHeight = docHeight(forCount: result.count)

        if scrollView.contentView.bounds.origin.y > 0.5, result.count != prevCount || selectedIndex == 0 {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        updatePillPosition(animated: animateNewRows && hadRows && !result.isEmpty)
        layoutCard(animateHeight: animateHeight)
    }

    private func setSelectedIndex(_ idx: Int, animated: Bool) {
        guard idx != selectedIndex, rowViews.indices.contains(idx) else { return }
        let prev = selectedIndex
        selectedIndex = idx
        lastSelectedID = rows.indices.contains(idx) ? rows[idx].id : nil
        if rowViews.indices.contains(prev) {
            rowViews[prev].setSelected(false, animated: animated)
        }
        rowViews[idx].setSelected(true, animated: animated)
        updatePillPosition(animated: animated)
    }

    private func applyRowSelectionVisuals(animated: Bool) {
        for (idx, rv) in rowViews.enumerated() {
            rv.setSelected(idx == selectedIndex, animated: animated)
        }
    }

    private func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        let next = (selectedIndex + delta + rows.count) % rows.count
        setSelectedIndex(next, animated: true)
        if rowViews.indices.contains(next) {
            var target = rowViews[next].frame.insetBy(dx: 0, dy: -12)
            if next == 0 {
                target.origin.y = 0
            } else if next == rowViews.count - 1 {
                target.size.height = max(target.height, documentView.bounds.height - target.origin.y)
            }
            documentView.scrollToVisible(target)
        }
    }

    private func updatePillPosition(animated: Bool) {
        guard rowViews.indices.contains(selectedIndex) else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            selectionPillLayer.opacity = 0
            CATransaction.commit()
            return
        }
        let targetFrame = rowViews[selectedIndex].frame.insetBy(dx: -2, dy: -0.25)
        let targetPos = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
        let targetBounds = CGRect(origin: .zero, size: targetFrame.size)

        let currentPos = selectionPillLayer.presentation()?.position ?? selectionPillLayer.position
        let currentBounds = selectionPillLayer.presentation()?.bounds ?? selectionPillLayer.bounds
        let currentOpacity = selectionPillLayer.presentation()?.opacity ?? selectionPillLayer.opacity

        selectionPillLayer.removeAnimation(forKey: "pillPos")
        selectionPillLayer.removeAnimation(forKey: "pillBounds")

        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || currentOpacity == 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            selectionPillLayer.opacity = 1
            selectionPillLayer.bounds = targetBounds
            selectionPillLayer.position = targetPos
            CATransaction.commit()
            return
        }

        let posAnim = CASpringAnimation(keyPath: "position")
        posAnim.mass = 1.0
        posAnim.stiffness = MotionTokens.pillSpec.stiffness
        posAnim.damping = MotionTokens.pillSpec.damping
        posAnim.initialVelocity = 0
        posAnim.fromValue = currentPos
        posAnim.toValue = targetPos
        posAnim.duration = posAnim.settlingDuration

        let boundsAnim = CASpringAnimation(keyPath: "bounds")
        boundsAnim.mass = 1.0
        boundsAnim.stiffness = MotionTokens.pillSpec.stiffness
        boundsAnim.damping = MotionTokens.pillSpec.damping
        boundsAnim.initialVelocity = 0
        boundsAnim.fromValue = currentBounds
        boundsAnim.toValue = targetBounds
        boundsAnim.duration = boundsAnim.settlingDuration

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionPillLayer.opacity = 1
        selectionPillLayer.position = targetPos
        selectionPillLayer.bounds = targetBounds
        CATransaction.commit()

        selectionPillLayer.add(posAnim, forKey: "pillPos")
        selectionPillLayer.add(boundsAnim, forKey: "pillBounds")
    }

    // MARK: - Add / Remove Toggle

    private func toggleTrack(_ track: Track) {
        guard !busyTrackIds.contains(track.id) else { return }
        let pid = playlistId
        let service = session.playlistService
        let vm = playbackViewModel

        syncExistingTrackUids()
        let existingUids = playlistUidsByTrackId[track.id] ?? []

        busyTrackIds.insert(track.id)
        updateRowButton(trackId: track.id, isAdded: !existingUids.isEmpty, isBusy: true, animateMorph: false)

        Task { @MainActor [weak self] in
            do {
                if !existingUids.isEmpty {
                    let uidToRemove = existingUids.last!
                    try await service.removePlaylistItems(playlistId: pid, uids: [uidToRemove])
                    guard let self else { return }
                    self.busyTrackIds.remove(track.id)
                    self.syncExistingTrackUids()
                    let stillAdded = !(self.playlistUidsByTrackId[track.id] ?? []).isEmpty
                    self.updateRowButton(trackId: track.id, isAdded: stillAdded, isBusy: false, animateMorph: true)
                } else {
                    try await service.addTracksToPlaylist(playlistId: pid, trackIds: [track.id])
                    guard let self else { return }
                    self.busyTrackIds.remove(track.id)
                    self.syncExistingTrackUids()
                    let nowAdded = !(self.playlistUidsByTrackId[track.id] ?? []).isEmpty
                    self.updateRowButton(trackId: track.id, isAdded: nowAdded, isBusy: false, animateMorph: true)
                }
            } catch {
                guard let self else { return }
                self.busyTrackIds.remove(track.id)
                self.syncExistingTrackUids()
                let isAdded = !(self.playlistUidsByTrackId[track.id] ?? []).isEmpty
                self.updateRowButton(trackId: track.id, isAdded: isAdded, isBusy: false, animateMorph: false)
                vm.errorMessage = String(localized: existingUids.isEmpty ? "error.add_to_playlist \(error.localizedDescription)" : "error.remove_from_playlist \(error.localizedDescription)")
            }
        }
    }

    private func updateRowButton(trackId: String, isAdded: Bool, isBusy: Bool, animateMorph: Bool) {
        if let idx = rows.firstIndex(where: { $0.id == trackId }), rowViews.indices.contains(idx) {
            rowViews[idx].setState(isAdded: isAdded, isBusy: isBusy, animateMorph: animateMorph)
        }
    }
}

@MainActor
private final class AddTrackRowView: NSView {
    private let contentContainer = FlippedAddTracksView()
    private let artView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let durationLabel = NSTextField(labelWithString: "")
    private let buttonHost = NSView()
    private let buttonSheenLayer = CAGradientLayer()
    private let buttonRimLayer = CALayer()
    private let actionButton = NSButton()
    private let spinner = NSProgressIndicator()
    private let onToggle: () -> Void
    private var artworkTask: Task<Void, Never>?

    private var hasAppliedInitialState = false
    private var isAdded = false
    private var isBusy = false
    private var isHoveringButton = false
    private var isSelectedState = false
    var isExiting = false

    override var isFlipped: Bool { true }

    init(
        track: Track,
        isAdded: Bool,
        isBusy: Bool,
        onToggle: @escaping () -> Void,
    ) {
        self.onToggle = onToggle

        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        contentContainer.wantsLayer = true
        contentContainer.layer?.backgroundColor = NSColor.clear.cgColor
        contentContainer.layer?.masksToBounds = false
        addSubview(contentContainer)

        artView.wantsLayer = true
        artView.layer?.cornerRadius = 5
        artView.layer?.cornerCurve = .continuous
        artView.layer?.masksToBounds = true
        artView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        artView.imageScaling = .scaleProportionallyUpOrDown
        contentContainer.addSubview(artView)

        titleLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
        titleLabel.textColor = .white
        titleLabel.wantsLayer = true
        titleLabel.layer?.opacity = 0.72
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.stringValue = track.name
        contentContainer.addSubview(titleLabel)

        subLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subLabel.textColor = .white
        subLabel.wantsLayer = true
        subLabel.layer?.opacity = 0.46
        subLabel.lineBreakMode = .byTruncatingTail
        subLabel.stringValue = track.artistName
        contentContainer.addSubview(subLabel)

        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 5
        badgeContainer.layer?.cornerCurve = .continuous
        badgeContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.07).cgColor
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        durationLabel.textColor = .white
        durationLabel.wantsLayer = true
        durationLabel.layer?.opacity = 0.50
        durationLabel.alignment = .center
        durationLabel.stringValue = track.durationFormatted
        badgeContainer.addSubview(durationLabel)
        contentContainer.addSubview(badgeContainer)

        buttonHost.wantsLayer = true
        buttonHost.layer?.backgroundColor = NSColor.clear.cgColor
        buttonHost.layer?.masksToBounds = false
        contentContainer.addSubview(buttonHost)

        // Lightweight GPU-only Liquid Glass disc (avoids spawning 20+ nested NSGlassEffectView
        // WindowServer surfaces inside the overlay, keeping open time instant).
        buttonSheenLayer.cornerRadius = 13
        buttonSheenLayer.cornerCurve = .continuous
        buttonSheenLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        buttonSheenLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        buttonSheenLayer.colors = [
            NSColor.white.withAlphaComponent(0.22).cgColor,
            NSColor.white.withAlphaComponent(0.06).cgColor,
            NSColor.white.withAlphaComponent(0.10).cgColor,
        ]
        buttonSheenLayer.locations = [0.0, 0.55, 1.0]
        buttonHost.layer?.addSublayer(buttonSheenLayer)

        buttonRimLayer.cornerRadius = 13
        buttonRimLayer.cornerCurve = .continuous
        buttonRimLayer.borderWidth = 0.75
        buttonRimLayer.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        buttonRimLayer.backgroundColor = NSColor.clear.cgColor
        buttonHost.layer?.addSublayer(buttonRimLayer)

        actionButton.isBordered = false
        actionButton.wantsLayer = true
        actionButton.layer?.cornerRadius = 13
        actionButton.layer?.cornerCurve = .continuous
        actionButton.layer?.borderWidth = 0
        actionButton.target = self
        actionButton.action = #selector(handleToggle)
        buttonHost.addSubview(actionButton)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        contentContainer.addSubview(spinner)

        setState(isAdded: isAdded, isBusy: isBusy, animateMorph: false)
        loadArtwork(for: track)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        artworkTask?.cancel()
    }

    private func loadArtwork(for track: Track) {
        guard let url = track.images.url(for: 28, scale: 2.0) else { return }
        if let hit = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: 64) {
            artView.image = hit
            return
        }
        artworkTask = Task { @MainActor [weak self] in
            let loaded = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: 64)
            guard !Task.isCancelled, let self, let loaded else { return }
            self.artView.image = loaded
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 0.16
            self.artView.layer?.add(fade, forKey: "imgFade")
        }
    }

    private func rowTransform(selected: Bool) -> CATransform3D {
        guard selected else { return CATransform3DIdentity }
        let scale: CGFloat = 1.012
        let size = bounds.size
        let cx = size.width * 0.5
        let cy = size.height * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    private func animateLayerOpacity(_ layer: CALayer?, to target: Float, animated: Bool, timing: CAMediaTimingFunction) {
        guard let layer else { return }
        if animated {
            let from = layer.presentation()?.opacity ?? layer.opacity
            layer.removeAnimation(forKey: "hoverOpacity")
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = from
            anim.toValue = target
            anim.duration = 0.24
            anim.timingFunction = timing
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = target
            CATransaction.commit()
            layer.add(anim, forKey: "hoverOpacity")
        } else {
            layer.removeAnimation(forKey: "hoverOpacity")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = target
            CATransaction.commit()
        }
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        guard isSelectedState != selected || !animated else { return }
        isSelectedState = selected
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldAnimate = animated && !reduceMotion
        let ease = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        let targetTitleAlpha: Float = selected ? 1.0 : 0.72
        let targetSubtitleAlpha: Float = selected ? 0.74 : 0.46
        let targetBadgeBgAlpha: CGFloat = selected ? 0.17 : 0.07
        let targetBadgeFgAlpha: Float = selected ? 0.96 : 0.50

        if let rowLayer = contentContainer.layer {
            let targetTransform = reduceMotion ? CATransform3DIdentity : rowTransform(selected: selected)
            if shouldAnimate {
                let currentTransform = rowLayer.presentation()?.transform ?? rowLayer.transform
                rowLayer.removeAnimation(forKey: "rowScale")
                let anim = CASpringAnimation(keyPath: "transform")
                anim.mass = 1.0
                anim.stiffness = MotionTokens.pillSpec.stiffness
                anim.damping = MotionTokens.pillSpec.damping
                anim.initialVelocity = 0
                anim.fromValue = currentTransform
                anim.toValue = targetTransform
                anim.duration = anim.settlingDuration
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                rowLayer.transform = targetTransform
                CATransaction.commit()
                rowLayer.add(anim, forKey: "rowScale")
            } else {
                rowLayer.removeAnimation(forKey: "rowScale")
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                rowLayer.transform = targetTransform
                CATransaction.commit()
            }
        }

        if let bgLayer = badgeContainer.layer {
            let bgColor = (NSColor.white.withAlphaComponent(targetBadgeBgAlpha).usingColorSpace(.sRGB) ?? .white)
            let newColor = bgColor.cgColor
            if shouldAnimate {
                let prevColor = bgLayer.presentation()?.backgroundColor ?? bgLayer.backgroundColor
                let bgAnim = CABasicAnimation(keyPath: "backgroundColor")
                bgAnim.fromValue = prevColor
                bgAnim.toValue = newColor
                bgAnim.duration = 0.24
                bgAnim.timingFunction = ease
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                bgLayer.backgroundColor = newColor
                CATransaction.commit()
                bgLayer.add(bgAnim, forKey: "badgeBg")
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                bgLayer.backgroundColor = newColor
                CATransaction.commit()
            }
        }

        // Animate GPU layer opacity instead of NSTextField.textColor (which snaps in 1 frame).
        animateLayerOpacity(titleLabel.layer, to: targetTitleAlpha, animated: shouldAnimate, timing: ease)
        animateLayerOpacity(subLabel.layer, to: targetSubtitleAlpha, animated: shouldAnimate, timing: ease)
        animateLayerOpacity(durationLabel.layer, to: targetBadgeFgAlpha, animated: shouldAnimate, timing: ease)
    }

    func updateButtonHover(localPoint: NSPoint) {
        let hit = !isExiting && buttonHost.frame.insetBy(dx: -4, dy: -4).contains(localPoint)
        guard hit != isHoveringButton else { return }
        isHoveringButton = hit
        applyButtonAppearance(animateMorph: false, hoverChanged: true)
    }

    func resetButtonHover() {
        guard isHoveringButton else { return }
        isHoveringButton = false
        applyButtonAppearance(animateMorph: false, hoverChanged: false)
    }

    func setState(isAdded: Bool, isBusy: Bool, animateMorph: Bool) {
        if hasAppliedInitialState, !animateMorph, self.isAdded == isAdded, self.isBusy == isBusy {
            return
        }
        hasAppliedInitialState = true
        self.isAdded = isAdded
        self.isBusy = isBusy
        applyButtonAppearance(animateMorph: animateMorph, hoverChanged: false)
    }

    private func applyButtonAppearance(animateMorph: Bool, hoverChanged: Bool) {
        if isBusy {
            buttonHost.isHidden = true
            spinner.startAnimation(nil)
            return
        }
        spinner.stopAnimation(nil)
        buttonHost.isHidden = false
        actionButton.isEnabled = true

        // Monochrome frosted Liquid Glass circular disc (GPU-only layers):
        let symbolName: String
        let tint: NSColor
        let bg: NSColor
        let border: NSColor
        let sheenOpacity: Float

        if isAdded {
            if isHoveringButton {
                symbolName = "minus"
                tint = NSColor.white.withAlphaComponent(0.95)
                bg = NSColor.white.withAlphaComponent(0.14)
                border = NSColor.white.withAlphaComponent(0.32)
                sheenOpacity = 0.70
                actionButton.toolTip = String(localized: "track.menu.remove_from_playlist")
            } else {
                symbolName = "checkmark"
                tint = NSColor.white.withAlphaComponent(0.96)
                bg = NSColor.white.withAlphaComponent(0.20)
                border = NSColor.white.withAlphaComponent(0.42)
                sheenOpacity = 1.0
                actionButton.toolTip = String(localized: "track.menu.remove_from_playlist")
            }
        } else {
            symbolName = "plus"
            tint = NSColor.white.withAlphaComponent(isHoveringButton ? 1.0 : 0.86)
            bg = NSColor.white.withAlphaComponent(isHoveringButton ? 0.14 : 0.05)
            border = NSColor.white.withAlphaComponent(isHoveringButton ? 0.30 : 0.18)
            sheenOpacity = isHoveringButton ? 0.80 : 0.45
            actionButton.toolTip = String(localized: "playlist.add_tracks.button")
        }

        let bgCG = (bg.usingColorSpace(.sRGB) ?? bg).cgColor
        let borderCG = (border.usingColorSpace(.sRGB) ?? border).cgColor
        let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        let nextImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)

        guard let layer = actionButton.layer else {
            actionButton.image = nextImage
            actionButton.contentTintColor = tint
            return
        }

        if animateMorph || hoverChanged {
            let ease = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            let fade = CATransition()
            fade.type = .fade
            fade.duration = animateMorph ? 0.18 : 0.14
            fade.timingFunction = ease
            layer.add(fade, forKey: "iconFade")

            let bgAnim = CABasicAnimation(keyPath: "backgroundColor")
            bgAnim.fromValue = buttonRimLayer.presentation()?.backgroundColor ?? buttonRimLayer.backgroundColor
            bgAnim.toValue = bgCG
            bgAnim.duration = animateMorph ? 0.22 : 0.16
            bgAnim.timingFunction = ease
            buttonRimLayer.add(bgAnim, forKey: "bgAnim")

            let brAnim = CABasicAnimation(keyPath: "borderColor")
            brAnim.fromValue = buttonRimLayer.presentation()?.borderColor ?? buttonRimLayer.borderColor
            brAnim.toValue = borderCG
            brAnim.duration = animateMorph ? 0.22 : 0.16
            brAnim.timingFunction = ease
            buttonRimLayer.add(brAnim, forKey: "brAnim")

            let shAnim = CABasicAnimation(keyPath: "opacity")
            shAnim.fromValue = buttonSheenLayer.presentation()?.opacity ?? buttonSheenLayer.opacity
            shAnim.toValue = sheenOpacity
            shAnim.duration = animateMorph ? 0.22 : 0.16
            shAnim.timingFunction = ease
            buttonSheenLayer.add(shAnim, forKey: "shAnim")
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        actionButton.image = nextImage
        actionButton.contentTintColor = tint
        buttonRimLayer.backgroundColor = bgCG
        buttonRimLayer.borderColor = borderCG
        buttonSheenLayer.opacity = sheenOpacity
        CATransaction.commit()

        if animateMorph, let hostLayer = buttonHost.layer {
            let cx = hostLayer.bounds.midX
            let cy = hostLayer.bounds.midY
            var start = CATransform3DIdentity
            start = CATransform3DTranslate(start, cx, cy, 0)
            start = CATransform3DScale(start, 0.68, 0.68, 1)
            start = CATransform3DRotate(start, isAdded ? -0.35 : 0.35, 0, 0, 1)
            start = CATransform3DTranslate(start, -cx, -cy, 0)

            let pop = CASpringAnimation(keyPath: "transform")
            pop.fromValue = start
            pop.toValue = CATransform3DIdentity
            pop.mass = 0.72
            pop.stiffness = 480
            pop.damping = 22
            pop.duration = pop.settlingDuration
            hostLayer.add(pop, forKey: "morphPop")
        }
    }

    @objc private func handleToggle() {
        guard !isExiting else { return }
        onToggle()
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let w = bounds.width

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentContainer.frame = bounds
        if let rowLayer = contentContainer.layer, rowLayer.animation(forKey: "rowScale") == nil {
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            rowLayer.transform = reduceMotion ? CATransform3DIdentity : rowTransform(selected: isSelectedState)
        }
        CATransaction.commit()

        let artSize: CGFloat = 28
        artView.frame = CGRect(x: 10, y: (h - artSize) * 0.5, width: artSize, height: artSize)

        let btnSize: CGFloat = 26
        let btnX = w - btnSize - 10
        buttonHost.frame = NSRect(x: btnX, y: (h - btnSize) * 0.5, width: btnSize, height: btnSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        buttonSheenLayer.frame = buttonHost.bounds
        buttonSheenLayer.cornerRadius = btnSize * 0.5
        buttonRimLayer.frame = buttonHost.bounds
        buttonRimLayer.cornerRadius = btnSize * 0.5
        CATransaction.commit()
        actionButton.frame = buttonHost.bounds
        spinner.frame = NSRect(x: btnX + 5, y: (h - 16) * 0.5, width: 16, height: 16)

        let textSize = durationLabel.intrinsicContentSize
        let bw = max(36, ceil(textSize.width) + 12)
        let bh: CGFloat = 19
        let labelH = ceil(textSize.height)
        let badgeX = btnX - bw - 8
        badgeContainer.frame = CGRect(x: badgeX, y: (h - bh) * 0.5, width: bw, height: bh)
        durationLabel.frame = CGRect(x: 0, y: (bh - labelH) * 0.5, width: bw, height: labelH)

        let textX: CGFloat = 48
        let textW = max(40, badgeX - textX - 10)
        titleLabel.frame = CGRect(x: textX, y: 7, width: textW, height: 17)
        subLabel.frame = CGRect(x: textX, y: 24, width: textW, height: 15)
    }
}
