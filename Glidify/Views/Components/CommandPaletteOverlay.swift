//
//  CommandPaletteOverlay.swift
//  Glidify
//
//  Pure-AppKit Liquid Glass command palette (⌘K).
//  Single native NSGlassEffectView backdrop with hard-masked 20pt continuous content clipping,
//  top-anchored card geometry (search field never jumps while filtering), GPU-only open/close
//  animation, gliding CALayer selection pill, bilingual multi-token ranked search, debounced
//  live Spotify search via PartnerAPI, and window-scoped IME-safe keyboard handling.
//

import AppKit
import QuartzCore
import SwiftUI

struct CommandPaletteOverlay: NSViewRepresentable {
    let session: LoggedInSession
    let navigationCoordinator: NavigationCoordinator
    let windowState: WindowState
    let playbackViewModel: PlaybackViewModel
    let player: PlayerModel
    let openSettings: () -> Void
    let onFinishDismiss: () -> Void

    func makeNSView(context _: Context) -> CommandPaletteNSView {
        CommandPaletteNSView(
            session: session,
            navigationCoordinator: navigationCoordinator,
            windowState: windowState,
            playbackViewModel: playbackViewModel,
            player: player,
            openSettings: openSettings,
            onFinishDismiss: onFinishDismiss,
        )
    }

    func updateNSView(_ nsView: CommandPaletteNSView, context _: Context) {
        nsView.updateDependencies(
            session: session,
            navigationCoordinator: navigationCoordinator,
            windowState: windowState,
            playbackViewModel: playbackViewModel,
            player: player,
            openSettings: openSettings,
            onFinishDismiss: onFinishDismiss,
        )
    }

    static func dismantleNSView(_ nsView: CommandPaletteNSView, coordinator _: ()) {
        nsView.tearDownImmediately()
    }
}

// MARK: - Palette Model

private struct PaletteEntry {
    let id: String
    let section: String
    let icon: String
    let artworkURL: URL?
    let title: String
    let subtitle: String?
    let badge: String?
    let isBadgeActive: Bool
    let keywords: String
    let restoreFocusOnAction: Bool
    let action: () -> Void
}

// MARK: - Main Overlay NSView

@MainActor
final class CommandPaletteNSView: NSView, NSTextFieldDelegate {
    private var session: LoggedInSession
    private var navigationCoordinator: NavigationCoordinator
    private var windowState: WindowState
    private var playbackViewModel: PlaybackViewModel
    private var player: PlayerModel
    private var openSettings: () -> Void
    private var onFinishDismiss: () -> Void

    private let backdropLayer = CALayer()
    private let cardShadowView = NSView()
    private let glassView: NSView
    private let contentView = FlippedPaletteRowContentView()
    private let borderOverlay = PaletteBorderView()

    private let searchIconView = NSImageView()
    private let searchField = PaletteSearchTextField()
    private let spinner = NSProgressIndicator()
    private let clearButton = NSButton()
    private let escButton = NSButton()
    private let dividerLayer = CALayer()
    private let emptyLabel = NSTextField(labelWithString: "")

    private let scrollView = NSScrollView()
    private let documentView = PaletteDocumentView()

    private var entries: [PaletteEntry] = []
    private var selectedIndex: Int = 0
    private var query: String = ""

    private var remoteQuery: String = ""
    private var remoteTracks: [Track] = []
    private var remoteAlbums: [Album] = []
    private var remoteArtists: [Artist] = []
    private var remotePlaylists: [Playlist] = []
    private var remoteSearchTask: Task<Void, Never>?
    private var isRemoteSearching = false

    private var keyMonitor: Any?
    private var pointerMonitor: Any?
    private var trackingArea: NSTrackingArea?
    private var windowKeyObserver: NSObjectProtocol?
    private var appActiveObserver: NSObjectProtocol?
    private var previousAcceptsMouseMovedEvents: Bool?
    private weak var previousFirstResponder: NSResponder?
    private var hasAnimatedIn = false
    private var isClosing = false
    private var hasFinishedDismiss = false
    private var lastCardSize: CGSize = .zero
    private var lastBoundsSize: CGSize = .zero
    private var currentCardWidth: CGFloat = 560
    private var currentCardTopY: CGFloat = 150
    private var currentDocHeight: CGFloat = 0
    private var displayedCardHeight: CGFloat = 0
    private var targetCardHeight: CGFloat = 0
    private var heightStart: CGFloat = 0
    private var heightStartVelocity: CGFloat = 0
    private var heightCurrentVelocity: CGFloat = 0
    private var heightStartTime: CFTimeInterval = 0
    private var heightDisplayLink: CADisplayLink?
    private lazy var heightLinkProxy = PaletteHeightLinkProxy(owner: self)

    private static let cardCornerRadius: CGFloat = 20
    private static let headerHeight: CGFloat = 54
    private static let dividerHeight: CGFloat = 1
    private static let maxPreferredCardWidth: CGFloat = 560
    private static let maxPreferredCardHeight: CGFloat = 468
    private static let emptyListHeight: CGFloat = 76
    private static let docTopPadding: CGFloat = 6
    private static let docBottomPadding: CGFloat = 12
    private static let sectionHeight: CGFloat = 24
    private static let singleRowHeight: CGFloat = 36
    private static let doubleRowHeight: CGFloat = 46
    private static let rowSpacing: CGFloat = 2

    override var isFlipped: Bool { true }

    init(
        session: LoggedInSession,
        navigationCoordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
        player: PlayerModel,
        openSettings: @escaping () -> Void,
        onFinishDismiss: @escaping () -> Void,
    ) {
        self.session = session
        self.navigationCoordinator = navigationCoordinator
        self.windowState = windowState
        self.playbackViewModel = playbackViewModel
        self.player = player
        self.openSettings = openSettings
        self.onFinishDismiss = onFinishDismiss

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

        setupHierarchy()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateDependencies(
        session: LoggedInSession,
        navigationCoordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
        player: PlayerModel,
        openSettings: @escaping () -> Void,
        onFinishDismiss: @escaping () -> Void,
    ) {
        self.session = session
        self.navigationCoordinator = navigationCoordinator
        self.windowState = windowState
        self.playbackViewModel = playbackViewModel
        self.player = player
        self.openSettings = openSettings
        self.onFinishDismiss = onFinishDismiss
        windowState.registerCommandPaletteDismissHandler { [weak self] in
            self?.dismissAnimated(restoreFocus: true)
        }
    }

    private func setupHierarchy() {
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

        // Content lives in a clipped sibling above NSGlassEffectView so zero rows/pills ever escape the 20pt curve.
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
        searchField.placeholderAttributedString = NSAttributedString(
            string: String(localized: "palette.placeholder"),
            attributes: [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.46),
            ],
        )
        searchField.delegate = self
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
        clearButton.action = #selector(handleClearClicked)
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
        escButton.action = #selector(handleEscClicked)
        contentView.addSubview(escButton)

        dividerLayer.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        contentView.layer?.addSublayer(dividerLayer)

        emptyLabel.stringValue = String(localized: "palette.empty")
        emptyLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        emptyLabel.alignment = .center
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

        documentView.onHoverIndex = { [weak self] idx in
            guard let self, !self.isClosing, idx != self.selectedIndex else { return }
            self.selectedIndex = idx
            self.documentView.setSelectedIndex(idx, animated: true)
        }
        documentView.onSelectIndex = { [weak self] idx in
            self?.activateItem(at: idx)
        }

        borderOverlay.layer?.cornerRadius = Self.cardCornerRadius
        borderOverlay.layer?.cornerCurve = .continuous
        borderOverlay.layer?.borderWidth = 0.75
        borderOverlay.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        cardShadowView.addSubview(borderOverlay)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            stopKeyMonitor()
            stopPointerMonitor()
            stopHeightAnimation()
            return
        }
        windowState.registerCommandPaletteDismissHandler { [weak self] in
            self?.dismissAnimated(restoreFocus: true)
        }
        if !hasAnimatedIn {
            hasAnimatedIn = true
            previousFirstResponder = window.firstResponder
            ensureMouseMovedEnabled(on: window)
            if bounds.width < 1, let sup = superview, sup.bounds.width > 1 {
                frame = sup.bounds
            }
            lastBoundsSize = bounds.size
            let initialW = round(min(Self.maxPreferredCardWidth, max(360, max(bounds.width, 592) - 32)))
            currentCardWidth = initialW
            reloadEntries(resetSelection: true, animatePill: false, animateNewRows: false, animateHeight: false)
            startKeyMonitor()
            startPointerMonitor()
            installWindowObservers(for: window)
            animateIn()
            // Defer field-editor creation past frame 0 so the open spring begins instantaneously.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, !self.isClosing, self.window === window else { return }
                self.focusSearchField()
                self.ensureMouseMovedEnabled(on: window)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if !cardShadowView.frame.contains(loc) {
            dismissAnimated(restoreFocus: true)
            return
        }
        // Keep focus in the search box when clicking dead space inside the card header/chrome.
        focusSearchField()
    }

    override func layout() {
        super.layout()
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            layoutCard()
        }
    }

    private func layoutCard(animateHeight: Bool = false, precomputedDocHeight: CGFloat? = nil) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        let cardWidth = round(min(Self.maxPreferredCardWidth, max(360, bounds.width - 32)))
        let maxCardHeight = round(min(Self.maxPreferredCardHeight, max(220, bounds.height - 88)))
        let maxListHeight = max(Self.emptyListHeight, maxCardHeight - Self.headerHeight - Self.dividerHeight)
        // Top-anchor relative to maxCardHeight so the search field never jumps while filtering.
        let cardTopY = round(max(40, (bounds.height - maxCardHeight) * 0.40))

        let docHeight: CGFloat
        if let precomputedDocHeight, abs(documentView.configuredWidth - cardWidth) < 0.5 {
            docHeight = precomputedDocHeight
        } else {
            docHeight = documentView.layoutItems(width: cardWidth)
        }
        let listHeight = entries.isEmpty
            ? Self.emptyListHeight
            : round(min(maxListHeight, docHeight))
        let desiredHeight = Self.headerHeight + Self.dividerHeight + listHeight

        currentCardWidth = cardWidth
        currentCardTopY = cardTopY
        currentDocHeight = docHeight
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
            let link = displayLink(target: heightLinkProxy, selector: #selector(PaletteHeightLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            heightDisplayLink = link
        }
        applyCardGeometry(cardHeight: displayedCardHeight)
    }

    fileprivate func stepHeightAnimation() {
        let now = CACurrentMediaTime()
        let elapsed = max(0, now - heightStartTime)
        // Critically damped harmonic spring (zeta = 1.0, omega = 19 rad/s) — silky smooth, zero bounce.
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

    private func applyCardGeometry(cardHeight rawHeight: CGFloat) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let cardWidth = currentCardWidth
        let cardHeight = max(Self.headerHeight + Self.dividerHeight + Self.emptyListHeight, rawHeight)
        let listHeight = max(0, cardHeight - Self.headerHeight - Self.dividerHeight)
        let cardX = round((bounds.width - cardWidth) * 0.5)
        let cardSize = CGSize(width: cardWidth, height: cardHeight)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        backdropLayer.frame = bounds
        cardShadowView.frame = CGRect(x: cardX, y: currentCardTopY, width: cardWidth, height: cardHeight)
        if cardSize != lastCardSize {
            lastCardSize = cardSize
            cardShadowView.layer?.shadowPath = CGPath(
                roundedRect: CGRect(origin: .zero, size: cardSize),
                cornerWidth: Self.cardCornerRadius,
                cornerHeight: Self.cardCornerRadius,
                transform: nil,
            )
        }

        let localBounds = CGRect(origin: .zero, size: cardSize)
        glassView.frame = localBounds
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.cornerRadius = Self.cardCornerRadius
        }
        contentView.frame = localBounds
        borderOverlay.frame = localBounds

        // Flipped contentView: y=0 is TOP, so search header & divider stay anchored like granite during height springs.
        searchIconView.frame = CGRect(x: 16, y: (Self.headerHeight - 18) * 0.5, width: 18, height: 18)

        let escWidth: CGFloat = 34
        let escHeight: CGFloat = 20
        let escX = cardWidth - 14 - escWidth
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

        if isRemoteSearching {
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

        dividerLayer.frame = CGRect(x: 0, y: Self.headerHeight, width: cardWidth, height: Self.dividerHeight)

        let contentY = Self.headerHeight + Self.dividerHeight
        emptyLabel.isHidden = !entries.isEmpty
        emptyLabel.frame = CGRect(x: 16, y: contentY + (listHeight - 20) * 0.5, width: cardWidth - 32, height: 20)

        scrollView.isHidden = entries.isEmpty
        scrollView.frame = CGRect(x: 0, y: contentY, width: cardWidth, height: listHeight)
        documentView.frame = CGRect(x: 0, y: 0, width: cardWidth, height: max(listHeight, currentDocHeight))

        CATransaction.commit()
    }

    // MARK: - Focus & Animations

    private func focusSearchField() {
        guard let window else { return }
        window.makeFirstResponder(searchField)
        if let editor = searchField.currentEditor() as? NSTextView {
            editor.insertionPointColor = .white
        }
    }

    private func centeredTransform(scale: CGFloat, translateY: CGFloat) -> CATransform3D {
        let size = cardShadowView.bounds.size
        let cx = size.width * 0.5
        let cy = size.height * 0.5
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

    func dismissAnimated(restoreFocus: Bool) {
        guard !isClosing else { return }
        isClosing = true
        stopKeyMonitor()
        stopHeightAnimation()
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        spinner.stopAnimation(nil)

        if restoreFocus, let win = window {
            if let prev = previousFirstResponder,
               let prevView = prev as? NSView,
               prevView.window === win,
               !prevView.isDescendant(of: self)
            {
                win.makeFirstResponder(prevView)
            } else {
                win.makeFirstResponder(nil)
            }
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

        // Safety fallback in case the window detaches before CoreAnimation fires completion.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            self?.finishDismiss()
        }
    }

    private func finishDismiss() {
        guard !hasFinishedDismiss else { return }
        hasFinishedDismiss = true
        stopKeyMonitor()
        stopPointerMonitor()
        stopHeightAnimation()
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        onFinishDismiss()
    }

    func tearDownImmediately() {
        stopKeyMonitor()
        stopPointerMonitor()
        stopHeightAnimation()
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        windowState.registerCommandPaletteDismissHandler(nil)
    }

    // MARK: - Keyboard Monitor (Window-scoped & IME-safe)

    private func startKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  !self.isClosing,
                  let window = self.window,
                  event.window === window
            else { return event }

            if AppShortcutStore.shared.isRecording {
                return event
            }

            // Never intercept keys during active IME text composition.
            if let editor = self.searchField.currentEditor() as? NSTextView, editor.hasMarkedText() {
                return event
            }

            let flags = event.modifierFlags.intersection([.command, .control, .option])
            guard flags.isEmpty else {
                return event
            }

            switch event.keyCode {
            case 53: // Escape
                self.dismissAnimated(restoreFocus: true)
                return nil
            case 125: // Down Arrow
                self.moveSelection(delta: 1)
                return nil
            case 126: // Up Arrow
                self.moveSelection(delta: -1)
                return nil
            case 48: // Tab / Shift-Tab
                let delta = event.modifierFlags.contains(.shift) ? -1 : 1
                self.moveSelection(delta: delta)
                return nil
            case 36, 76: // Return / Enter
                self.activateItem(at: self.selectedIndex)
                return nil
            default:
                return event
            }
        }
    }

    private func stopKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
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
                self.documentView.resetMousePointCache()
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
                self.documentView.resetMousePointCache()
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

    private func startPointerMonitor() {
        guard pointerMonitor == nil else { return }
        // Intercept tracking-area hover and backdrop scroll so nothing behind ⌘K reacts until closed.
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
                if !self.isClosing, !self.scrollView.isHidden {
                    let winPt = window.convertPoint(fromScreen: NSEvent.mouseLocation)
                    let ptInScroll = self.scrollView.convert(winPt, from: nil)
                    if self.scrollView.bounds.contains(ptInScroll) {
                        self.documentView.handleMouseMoved(windowPoint: winPt)
                    }
                }
                return nil

            case .scrollWheel:
                let ptInSelf = self.convert(event.locationInWindow, from: nil)
                return self.cardShadowView.frame.contains(ptInSelf) ? event : nil

            default:
                return event
            }
        }
    }

    private func stopPointerMonitor() {
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
            self.pointerMonitor = nil
        }
        removeWindowObservers()
        restoreMouseMovedEnabled()
    }

    private func moveSelection(delta: Int) {
        let count = entries.count
        guard count > 0 else { return }
        let next = (selectedIndex + delta + count) % count
        selectedIndex = next
        documentView.setSelectedIndex(next, animated: true)
        documentView.scrollRowIntoView(at: next)
    }

    private func activateItem(at index: Int) {
        guard entries.indices.contains(index), !isClosing else { return }
        let entry = entries[index]
        dismissAnimated(restoreFocus: entry.restoreFocusOnAction)
        entry.action()
    }

    // MARK: - NSTextFieldDelegate & Actions

    func controlTextDidChange(_: Notification) {
        let newQuery = searchField.stringValue
        guard newQuery != query else { return }
        let prevCount = entries.count
        query = newQuery
        reloadEntries(resetSelection: true, animatePill: false, animateNewRows: true, animateHeight: true)
        if scrollView.contentView.bounds.origin.y > 0.5, entries.count != prevCount || selectedIndex == 0 {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        scheduleRemoteSearch(for: newQuery)
    }

    @objc private func handleClearClicked() {
        searchField.stringValue = ""
        query = ""
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        remoteQuery = ""
        remoteTracks = []
        remoteAlbums = []
        remoteArtists = []
        remotePlaylists = []
        setRemoteSearching(false)
        reloadEntries(resetSelection: true, animatePill: false, animateNewRows: true, animateHeight: true)
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        focusSearchField()
    }

    @objc private func handleEscClicked() {
        dismissAnimated(restoreFocus: true)
    }

    private func setRemoteSearching(_ loading: Bool) {
        guard isRemoteSearching != loading else { return }
        isRemoteSearching = loading
        if loading {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        layoutCard()
    }

    private func scheduleRemoteSearch(for rawQuery: String) {
        remoteSearchTask?.cancel()
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            remoteQuery = ""
            remoteTracks = []
            remoteAlbums = []
            remoteArtists = []
            remotePlaylists = []
            setRemoteSearching(false)
            return
        }

        setRemoteSearching(true)
        let store = session.store
        remoteSearchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            let partner = PartnerAPI()
            async let tracksTask = try? partner.searchTracks(trimmed, offset: 0, limit: 5)
            async let albumsTask = try? partner.searchAlbums(trimmed, offset: 0, limit: 3)
            async let artistsTask = try? partner.searchArtists(trimmed, offset: 0, limit: 3)
            async let playlistsTask = try? partner.searchPlaylists(trimmed, offset: 0, limit: 3)

            let (tRes, alRes, arRes, plRes) = await (tracksTask, albumsTask, artistsTask, playlistsTask)
            guard !Task.isCancelled else { return }

            let tracks = tRes?.entities.compactMap(Track.init(pathfinder:)) ?? []
            let albums = alRes?.entities.compactMap(Album.init(pathfinder:)) ?? []
            let artists = arRes?.entities.compactMap(Artist.init(pathfinder:)) ?? []
            let playlists = plRes?.entities.compactMap(Playlist.init(pathfinder:)) ?? []

            await MainActor.run {
                guard let self, !self.isClosing else { return }
                guard self.query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
                if !tracks.isEmpty { store.upsertTracks(tracks) }
                if !albums.isEmpty { store.upsertAlbums(albums) }
                if !artists.isEmpty { store.upsertArtists(artists) }
                if !playlists.isEmpty { store.upsertPlaylists(playlists) }
                self.remoteQuery = trimmed
                self.remoteTracks = tracks
                self.remoteAlbums = albums
                self.remoteArtists = artists
                self.remotePlaylists = playlists
                self.setRemoteSearching(false)
                self.reloadEntries(resetSelection: false, animatePill: false, animateNewRows: true, animateHeight: true)
            }
        }
    }

    // MARK: - Search & Ranking

    private func reloadEntries(resetSelection: Bool, animatePill: Bool, animateNewRows: Bool, animateHeight: Bool) {
        let previousIDs = Set(entries.map(\.id))
        let wasEmpty = entries.isEmpty
        let previousSelectedID = (!resetSelection && entries.indices.contains(selectedIndex))
            ? entries[selectedIndex].id
            : nil

        entries = buildEntries()

        if resetSelection || entries.isEmpty {
            selectedIndex = 0
        } else if let prevID = previousSelectedID, let found = entries.firstIndex(where: { $0.id == prevID }) {
            selectedIndex = found
        } else {
            selectedIndex = max(0, min(selectedIndex, entries.count - 1))
        }

        let docHeight = documentView.configure(
            entries: entries,
            selectedIndex: selectedIndex,
            width: currentCardWidth,
            animatePill: animatePill,
            animateNewRows: animateNewRows,
            existingIDs: previousIDs,
        )
        layoutCard(animateHeight: animateHeight, precomputedDocHeight: docHeight)

        if animateNewRows, entries.isEmpty, !wasEmpty, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 0.20
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            emptyLabel.layer?.add(fade, forKey: "emptyFade")
        }
    }

    private static let ruToEnMap: [Character: Character] = [
        "й": "q", "ц": "w", "у": "e", "к": "r", "е": "t", "н": "y", "г": "u", "ш": "i", "щ": "o", "з": "p", "х": "[", "ъ": "]",
        "ф": "a", "ы": "s", "в": "d", "а": "f", "п": "g", "р": "h", "о": "j", "л": "k", "д": "l", "ж": ";", "э": "'",
        "я": "z", "ч": "x", "с": "c", "м": "v", "и": "b", "т": "n", "ь": "m", "б": ",", "ю": ".", "ё": "`",
    ]
    private static let enToRuMap: [Character: Character] = Dictionary(
        uniqueKeysWithValues: ruToEnMap.map { ($0.value, $0.key) },
    )

    private func swapKeyboardLayout(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for ch in value {
            if let en = Self.ruToEnMap[ch] {
                out.append(en)
            } else if let ru = Self.enToRuMap[ch] {
                out.append(ru)
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    }

    private func scoreActionSingle(t: String, k: String, fullQuery: String, tokens: [String]) -> Int? {
        guard !tokens.isEmpty else { return nil }
        let haystack = t + " " + k
        guard tokens.allSatisfy({ haystack.contains($0) }) else { return nil }
        if t == fullQuery { return 100 }
        if t.hasPrefix(fullQuery) { return 84 }
        if t.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(fullQuery) }) { return 72 }
        if t.contains(fullQuery) { return 58 }
        if tokens.allSatisfy({ t.contains($0) }) { return 48 }
        if k.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(fullQuery) }) { return 34 }
        return 22
    }

    private func scoreAction(title: String, keywords: String, fullQuery: String, tokens: [String]) -> Int? {
        let t = normalize(title)
        let k = normalize(keywords)
        let direct = scoreActionSingle(t: t, k: k, fullQuery: fullQuery, tokens: tokens)
        let swappedQuery = swapKeyboardLayout(fullQuery)
        let swapped: Int?
        if swappedQuery != fullQuery {
            let swappedTokens = swappedQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            swapped = scoreActionSingle(t: t, k: k, fullQuery: swappedQuery, tokens: swappedTokens).map { max(1, $0 - 1) }
        } else {
            swapped = nil
        }
        switch (direct, swapped) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private func scoreEntity(primary: String, secondary: String, fullQuery: String, tokens: [String]) -> Int? {
        let p = normalize(primary)
        let s = normalize(secondary)
        let haystack = s.isEmpty ? p : (p + " " + s)
        guard tokens.allSatisfy({ haystack.contains($0) }) else { return nil }
        if p == fullQuery { return 100 }
        if p.hasPrefix(fullQuery) { return 82 }
        if p.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(fullQuery) }) { return 70 }
        if p.contains(fullQuery) { return 56 }
        if !s.isEmpty && s.hasPrefix(fullQuery) { return 44 }
        return 30
    }

    private func buildEntries() -> [PaletteEntry] {
        let rawTrimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normQuery = normalize(rawTrimmed)
        let tokens = normQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)

        let commands = buildCommandEntries()
        let navs = buildNavigateEntries()
        let devices = buildDeviceEntries()

        if tokens.isEmpty {
            return commands + navs + devices
        }

        // Global score ranking across Commands, Navigate, and Devices (so exact prefix matches win regardless of section).
        let scoredActions: [(score: Int, group: Int, entry: PaletteEntry)] =
            commands.compactMap { e in scoreAction(title: e.title, keywords: e.keywords, fullQuery: normQuery, tokens: tokens).map { ($0, 0, e) } }
                + navs.compactMap { e in scoreAction(title: e.title, keywords: e.keywords, fullQuery: normQuery, tokens: tokens).map { ($0, 1, e) } }
                + devices.compactMap { e in scoreAction(title: e.title, keywords: e.keywords, fullQuery: normQuery, tokens: tokens).map { ($0, 2, e) } }

        let topActions = scoredActions
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.group != rhs.group { return lhs.group < rhs.group }
                let cmp = lhs.entry.title.localizedCaseInsensitiveCompare(rhs.entry.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.entry.id < rhs.entry.id
            }
            .prefix(8)
            .map(\.entry)

        var out: [PaletteEntry] = Array(topActions)

        let store = session.store
        let hasMatchingRemote = (remoteQuery == rawTrimmed)

        // Tracks (ranked local + deduplicated live Spotify hits).
        var seenTrackIDs = Set<String>()
        var scoredTracks: [(Int, Track)] = []
        for track in store.tracks.values {
            let extra = [track.artistName, track.albumName ?? ""].joined(separator: " ")
            if let s = scoreEntity(primary: track.name, secondary: extra, fullQuery: normQuery, tokens: tokens) {
                scoredTracks.append((s, track))
            }
        }
        scoredTracks.sort { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
            let cmp = lhs.1.name.localizedCaseInsensitiveCompare(rhs.1.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
        var finalTracks: [Track] = []
        for (_, t) in scoredTracks.prefix(6) where seenTrackIDs.insert(t.id).inserted {
            finalTracks.append(t)
        }
        if hasMatchingRemote {
            for t in remoteTracks where seenTrackIDs.insert(t.id).inserted && finalTracks.count < 8 {
                finalTracks.append(t)
            }
        } else if isRemoteSearching, !remoteTracks.isEmpty {
            for t in remoteTracks where seenTrackIDs.insert(t.id).inserted && finalTracks.count < 8 {
                let extra = [t.artistName, t.albumName ?? ""].joined(separator: " ")
                if scoreEntity(primary: t.name, secondary: extra, fullQuery: normQuery, tokens: tokens) != nil {
                    finalTracks.append(t)
                }
            }
        }
        for track in finalTracks {
            out.append(
                PaletteEntry(
                    id: "trk-\(track.id)",
                    section: String(localized: "palette.section.tracks"),
                    icon: "play.fill",
                    artworkURL: track.images.url(for: 28),
                    title: track.name,
                    subtitle: track.artistName,
                    badge: track.durationFormatted,
                    isBadgeActive: false,
                    keywords: "",
                    restoreFocusOnAction: true,
                ) { [playbackViewModel] in
                    Task { await playbackViewModel.play(uri: "spotify:track:\(track.id)") }
                },
            )
        }

        // Playlists (ranked local + remote).
        var seenPlaylistIDs = Set<String>()
        var scoredPlaylists: [(Int, Playlist)] = []
        for pl in store.userPlaylists {
            if let s = scoreEntity(primary: pl.name, secondary: "", fullQuery: normQuery, tokens: tokens) {
                scoredPlaylists.append((s, pl))
            }
        }
        scoredPlaylists.sort { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
            let cmp = lhs.1.name.localizedCaseInsensitiveCompare(rhs.1.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
        var finalPlaylists: [Playlist] = []
        for (_, p) in scoredPlaylists.prefix(5) where seenPlaylistIDs.insert(p.id).inserted {
            finalPlaylists.append(p)
        }
        if hasMatchingRemote {
            for p in remotePlaylists where seenPlaylistIDs.insert(p.id).inserted && finalPlaylists.count < 6 {
                finalPlaylists.append(p)
            }
        } else if isRemoteSearching, !remotePlaylists.isEmpty {
            for p in remotePlaylists where seenPlaylistIDs.insert(p.id).inserted && finalPlaylists.count < 6 {
                if scoreEntity(primary: p.name, secondary: "", fullQuery: normQuery, tokens: tokens) != nil {
                    finalPlaylists.append(p)
                }
            }
        }
        for playlist in finalPlaylists {
            out.append(
                PaletteEntry(
                    id: "pl-\(playlist.id)",
                    section: String(localized: "nav.playlists"),
                    icon: "music.note.list",
                    artworkURL: playlist.images.url(for: 28),
                    title: playlist.name,
                    subtitle: String(localized: "detail.kind.playlist"),
                    badge: nil,
                    isBadgeActive: false,
                    keywords: "",
                    restoreFocusOnAction: false,
                ) { [windowState, navigationCoordinator] in
                    windowState.exitFullScreenPlayer()
                    navigationCoordinator.navigateToPlaylistSection(playlistId: playlist.id)
                },
            )
        }

        // Albums (ranked local + remote).
        var seenAlbumIDs = Set<String>()
        var scoredAlbums: [(Int, Album)] = []
        for alb in store.userAlbums {
            if let s = scoreEntity(primary: alb.name, secondary: alb.artistName, fullQuery: normQuery, tokens: tokens) {
                scoredAlbums.append((s, alb))
            }
        }
        scoredAlbums.sort { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
            let cmp = lhs.1.name.localizedCaseInsensitiveCompare(rhs.1.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
        var finalAlbums: [Album] = []
        for (_, a) in scoredAlbums.prefix(4) where seenAlbumIDs.insert(a.id).inserted {
            finalAlbums.append(a)
        }
        if hasMatchingRemote {
            for a in remoteAlbums where seenAlbumIDs.insert(a.id).inserted && finalAlbums.count < 5 {
                finalAlbums.append(a)
            }
        } else if isRemoteSearching, !remoteAlbums.isEmpty {
            for a in remoteAlbums where seenAlbumIDs.insert(a.id).inserted && finalAlbums.count < 5 {
                if scoreEntity(primary: a.name, secondary: a.artistName, fullQuery: normQuery, tokens: tokens) != nil {
                    finalAlbums.append(a)
                }
            }
        }
        for album in finalAlbums {
            out.append(
                PaletteEntry(
                    id: "alb-\(album.id)",
                    section: String(localized: "nav.albums"),
                    icon: "square.stack",
                    artworkURL: album.images.url(for: 28),
                    title: album.name,
                    subtitle: album.artistName,
                    badge: nil,
                    isBadgeActive: false,
                    keywords: "",
                    restoreFocusOnAction: false,
                ) { [windowState, navigationCoordinator] in
                    windowState.exitFullScreenPlayer()
                    navigationCoordinator.navigateToAlbumSection(albumId: album.id)
                },
            )
        }

        // Artists (ranked local + remote).
        var seenArtistIDs = Set<String>()
        var scoredArtists: [(Int, Artist)] = []
        for art in store.userArtists {
            if let s = scoreEntity(primary: art.name, secondary: "", fullQuery: normQuery, tokens: tokens) {
                scoredArtists.append((s, art))
            }
        }
        scoredArtists.sort { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
            let cmp = lhs.1.name.localizedCaseInsensitiveCompare(rhs.1.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
        var finalArtists: [Artist] = []
        for (_, a) in scoredArtists.prefix(4) where seenArtistIDs.insert(a.id).inserted {
            finalArtists.append(a)
        }
        if hasMatchingRemote {
            for a in remoteArtists where seenArtistIDs.insert(a.id).inserted && finalArtists.count < 5 {
                finalArtists.append(a)
            }
        } else if isRemoteSearching, !remoteArtists.isEmpty {
            for a in remoteArtists where seenArtistIDs.insert(a.id).inserted && finalArtists.count < 5 {
                if scoreEntity(primary: a.name, secondary: "", fullQuery: normQuery, tokens: tokens) != nil {
                    finalArtists.append(a)
                }
            }
        }
        for artist in finalArtists {
            out.append(
                PaletteEntry(
                    id: "art-\(artist.id)",
                    section: String(localized: "nav.artists"),
                    icon: "music.mic",
                    artworkURL: artist.images.url(for: 28),
                    title: artist.name,
                    subtitle: String(localized: "detail.kind.artist"),
                    badge: nil,
                    isBadgeActive: false,
                    keywords: "",
                    restoreFocusOnAction: false,
                ) { [windowState, navigationCoordinator] in
                    windowState.exitFullScreenPlayer()
                    navigationCoordinator.navigateToArtistSection(artistId: artist.id)
                },
            )
        }

        // Direct "Add current track to <Playlist>" only when explicitly requested or matching playlist name.
        if let currentTrack = playbackViewModel.currentTrack {
            let addIntent = normQuery.hasPrefix("add ")
                || normQuery == "add"
                || normQuery.contains("добав")
                || normQuery.contains("в плейлист")
            let matchingPlaylists = store.userPlaylists.filter { pl in
                if addIntent {
                    let residualTokens = tokens.filter { !["add", "to", "playlist", "добавь", "добавить", "в", "плейлист"].contains($0) }
                    return residualTokens.isEmpty || residualTokens.allSatisfy { normalize(pl.name).contains($0) }
                }
                return tokens.allSatisfy { normalize(pl.name).contains($0) }
            }.prefix(4)
            for playlist in matchingPlaylists {
                out.append(
                    PaletteEntry(
                        id: "add-pl-\(playlist.id)",
                        section: String(localized: "palette.section.add_to_playlist \(currentTrack.name)"),
                        icon: "text.badge.plus",
                        artworkURL: playlist.images.url(for: 28),
                        title: playlist.name,
                        subtitle: nil,
                        badge: nil,
                        isBadgeActive: false,
                        keywords: "",
                        restoreFocusOnAction: true,
                    ) { [session] in
                        Task {
                            try? await session.playlistService.addTracksToPlaylist(
                                playlistId: playlist.id,
                                trackIds: [currentTrack.id],
                            )
                        }
                    },
                )
            }
        }

        // Full Search fallback action.
        if rawTrimmed.count >= 2 {
            out.append(
                PaletteEntry(
                    id: "search-spotify-all",
                    section: String(localized: "palette.section.navigate"),
                    icon: "magnifyingglass",
                    artworkURL: nil,
                    title: String(localized: "palette.action.search_spotify \(rawTrimmed)"),
                    subtitle: nil,
                    badge: "↩︎",
                    isBadgeActive: false,
                    keywords: "",
                    restoreFocusOnAction: false,
                ) { [session, windowState, navigationCoordinator] in
                    windowState.exitFullScreenPlayer()
                    if JamLinkParser.parseLinkOnly(rawTrimmed) != nil {
                        Task { @MainActor in
                            await session.jamService.openInvite(from: rawTrimmed)
                        }
                        return
                    }
                    Task {
                        await session.searchService.search(query: rawTrimmed)
                        navigationCoordinator.navigateToSearchResults(query: rawTrimmed)
                    }
                },
            )
        }

        return out
    }

    private func buildCommandEntries() -> [PaletteEntry] {
        let section = String(localized: "palette.section.commands")
        let sleepTimer = SleepTimerController.shared
        let store = session.store
        var cmds: [PaletteEntry] = []

        cmds.append(
            PaletteEntry(
                id: "cmd-play-pause",
                section: section,
                icon: playbackViewModel.isPlaying ? "pause.fill" : "play.fill",
                artworkURL: nil,
                title: String(localized: playbackViewModel.isPlaying ? "action.pause" : "action.play"),
                subtitle: playbackViewModel.currentTrack?.name,
                badge: AppShortcut.playPause.glyphs,
                isBadgeActive: false,
                keywords: playbackViewModel.isPlaying
                    ? "pause stop play пауза стоп остановить воспроизведение"
                    : "play resume start играть пауза воспроизведение старт продолжить",
                restoreFocusOnAction: true,
            ) { [playbackViewModel] in
                if playbackViewModel.isPlaying { playbackViewModel.pause() } else { playbackViewModel.resume() }
            },
        )
        cmds.append(
            PaletteEntry(
                id: "cmd-next",
                section: section,
                icon: "forward.fill",
                artworkURL: nil,
                title: String(localized: "menu.next_track"),
                subtitle: nil,
                badge: AppShortcut.nextTrack.glyphs,
                isBadgeActive: false,
                keywords: "next skip forward следующ дальше пропустить вперед трек",
                restoreFocusOnAction: true,
            ) { [playbackViewModel] in
                playbackViewModel.next()
            },
        )
        cmds.append(
            PaletteEntry(
                id: "cmd-prev",
                section: section,
                icon: "backward.fill",
                artworkURL: nil,
                title: String(localized: "menu.previous_track"),
                subtitle: nil,
                badge: AppShortcut.previousTrack.glyphs,
                isBadgeActive: false,
                keywords: "prev previous back предыдущ назад трек",
                restoreFocusOnAction: true,
            ) { [playbackViewModel] in
                playbackViewModel.previous()
            },
        )
        if let track = playbackViewModel.currentTrack {
            let isFav = store.isFavorite(track.id)
            cmds.append(
                PaletteEntry(
                    id: "cmd-like",
                    section: section,
                    icon: isFav ? "heart.slash" : "heart",
                    artworkURL: nil,
                    title: String(localized: isFav ? "track.menu.remove_from_favorites" : "track.menu.add_to_favorites"),
                    subtitle: track.name,
                    badge: AppShortcut.likeTrack.glyphs,
                    isBadgeActive: false,
                    keywords: "like favorite heart love unlike лайк любим сердеч избранн",
                    restoreFocusOnAction: true,
                ) { [playbackViewModel] in
                    Task { await playbackViewModel.toggleCurrentTrackFavorite() }
                },
            )
        }
        cmds.append(
            PaletteEntry(
                id: "cmd-sidebar",
                section: section,
                icon: "sidebar.left",
                artworkURL: nil,
                title: String(localized: "sidebar.toggle"),
                subtitle: nil,
                badge: AppShortcut.sidebar.glyphs,
                isBadgeActive: false,
                keywords: "sidebar left panel toggle hide show сайдбар боков лев панел скрыть показать меню",
                restoreFocusOnAction: true,
            ) { [windowState] in
                windowState.toggleSidebar()
            },
        )
        cmds.append(
            PaletteEntry(
                id: "cmd-inspector",
                section: section,
                icon: "sidebar.right",
                artworkURL: nil,
                title: String(localized: "inspector.title"),
                subtitle: nil,
                badge: AppShortcut.inspector.glyphs,
                isBadgeActive: false,
                keywords: "inspector right panel queue lyrics toggle инспектор прав панел очеред текст субтитр скрыть показать",
                restoreFocusOnAction: true,
            ) { [windowState] in
                windowState.toggleInspector()
            },
        )
        cmds.append(
            PaletteEntry(
                id: "cmd-fullscreen",
                section: section,
                icon: "arrow.up.left.and.arrow.down.right",
                artworkURL: nil,
                title: String(localized: "full_screen_player.menu"),
                subtitle: nil,
                badge: AppShortcut.fullScreenPlayer.glyphs,
                isBadgeActive: false,
                keywords: "fullscreen full screen player полноэкран фулскрин экран плеер",
                restoreFocusOnAction: true,
            ) { [windowState] in
                windowState.toggleFullScreenPlayer()
            },
        )
        cmds.append(
            PaletteEntry(
                id: "cmd-mini",
                section: section,
                icon: "pip.enter",
                artworkURL: nil,
                title: String(localized: "mini_player.menu"),
                subtitle: nil,
                badge: AppShortcut.miniPlayer.glyphs,
                isBadgeActive: false,
                keywords: "mini player compact мини плеер компакт",
                restoreFocusOnAction: true,
            ) { [windowState] in
                windowState.toggleMiniPlayerMode()
            },
        )
        cmds.append(
            PaletteEntry(
                id: "cmd-floating-lyrics",
                section: section,
                icon: "captions.bubble",
                artworkURL: nil,
                title: String(localized: "floating_lyrics.menu"),
                subtitle: nil,
                badge: AppShortcut.floatingLyrics.glyphs,
                isBadgeActive: FloatingLyricsController.shared.isVisible,
                keywords: "floating lyrics pill overlay always on top плавающий текст строка поверх субтитр",
                restoreFocusOnAction: true,
            ) {
                FloatingLyricsController.shared.toggle()
            },
        )
        if FloatingLyricsController.shared.isVisible {
            cmds.append(
                PaletteEntry(
                    id: "cmd-floating-lyrics-lock",
                    section: section,
                    icon: FloatingLyricsController.shared.isClickThrough ? "lock.open" : "lock",
                    artworkURL: nil,
                    title: String(localized: "floating_lyrics.click_through"),
                    subtitle: String(localized: "floating_lyrics.menu"),
                    badge: AppShortcut.floatingLyricsClickThrough.glyphs,
                    isBadgeActive: FloatingLyricsController.shared.isClickThrough,
                    keywords: "floating lyrics click through lock unlock прозрачн клик сквозь замок",
                    restoreFocusOnAction: true,
                ) {
                    FloatingLyricsController.shared.toggleClickThrough()
                },
            )
        }
        cmds.append(
            PaletteEntry(
                id: "cmd-sleep-30",
                section: section,
                icon: "moon",
                artworkURL: nil,
                title: String(localized: "sleep_timer.minutes \(30)"),
                subtitle: String(localized: "sleep_timer.title"),
                badge: nil,
                isBadgeActive: false,
                keywords: "sleep timer 30 moon таймер сна сон минут",
                restoreFocusOnAction: true,
            ) {
                sleepTimer.start(minutes: 30)
            },
        )
        if sleepTimer.isActive {
            cmds.append(
                PaletteEntry(
                    id: "cmd-sleep-cancel",
                    section: section,
                    icon: "moon.zzz",
                    artworkURL: nil,
                    title: String(localized: "sleep_timer.cancel"),
                    subtitle: sleepTimer.statusLabel,
                    badge: nil,
                    isBadgeActive: false,
                    keywords: "sleep timer cancel stop отмен таймер сна стоп",
                    restoreFocusOnAction: true,
                ) {
                    sleepTimer.cancel()
                },
            )
        }
        return cmds
    }

    private func buildNavigateEntries() -> [PaletteEntry] {
        let navSection = String(localized: "palette.section.navigate")
        let destinations: [(String, String, String, String, NavigationItem)] = [
            ("nav-start", "house", String(localized: "nav.startpage"), "home start startpage главн старт домой", .startpage),
            ("nav-fav", "heart", String(localized: "nav.favorites"), "favorites liked songs любим избранн лайк", .favorites),
            ("nav-pl", "music.note.list", String(localized: "nav.playlists"), "playlists плейлист", .playlists),
            ("nav-alb", "square.stack", String(localized: "nav.albums"), "albums альбом", .albums),
            ("nav-art", "music.mic", String(localized: "nav.artists"), "artists артист исполнител", .artists),
            ("nav-q", "list.bullet", String(localized: "nav.queue"), "queue очеред", .queue),
            ("nav-spk", "hifispeaker.2", String(localized: "nav.speakers"), "speakers devices playing on колонк устройств вывод", .speakers),
        ]
        var list = destinations.map { id, icon, title, kw, dest in
            PaletteEntry(
                id: id,
                section: navSection,
                icon: icon,
                artworkURL: nil,
                title: title,
                subtitle: nil,
                badge: nil,
                isBadgeActive: false,
                keywords: kw,
                restoreFocusOnAction: false,
            ) { [windowState, navigationCoordinator] in
                windowState.exitFullScreenPlayer()
                navigationCoordinator.selectNavigationItem(dest)
            }
        }
        list.append(
            PaletteEntry(
                id: "nav-settings",
                section: navSection,
                icon: "gearshape",
                artworkURL: nil,
                title: String(localized: "nav.settings"),
                subtitle: nil,
                badge: "⌘,",
                isBadgeActive: false,
                keywords: "settings preferences config настройк параметр эквалайзер",
                restoreFocusOnAction: false,
            ) { [openSettings] in
                openSettings()
            },
        )
        return list
    }

    private func buildDeviceEntries() -> [PaletteEntry] {
        let section = String(localized: "palette.section.devices")
        return player.devices
            .filter { !$0.id.isEmpty && $0.id != player.ownDeviceId }
            .map { device in
                let isActive = (device.id == player.activeDeviceId)
                return PaletteEntry(
                    id: "dev-\(device.id)",
                    section: section,
                    icon: deviceIcon(device.type),
                    artworkURL: nil,
                    title: device.name,
                    subtitle: device.type.capitalized,
                    badge: isActive ? String(localized: "palette.badge.active") : nil,
                    isBadgeActive: isActive,
                    keywords: "device speaker output устройств колонк вывод \(device.type.lowercased())",
                    restoreFocusOnAction: true,
                ) { [session] in
                    Task {
                        _ = await session.deviceService.transferPlayback(to: device)
                    }
                }
            }
    }

    private func deviceIcon(_ type: String) -> String {
        switch type.lowercased() {
        case "computer": "laptopcomputer"
        case "smartphone": "iphone"
        case "tablet": "ipad"
        case "tv": "tv"
        default: "hifispeaker"
        }
    }
}

// MARK: - Search TextField

private final class PaletteSearchTextField: NSTextField {
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = .white
        }
        return accepted
    }
}

// MARK: - Height Spring DisplayLink Proxy

@MainActor
private final class PaletteHeightLinkProxy: NSObject {
    weak var owner: CommandPaletteNSView?

    init(owner: CommandPaletteNSView) {
        self.owner = owner
    }

    @objc func tick(_: CADisplayLink) {
        owner?.stepHeightAnimation()
    }
}

// MARK: - Non-interactive Border Layer Host

private final class PaletteBorderView: NSView {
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

// MARK: - Scroll Document View (Single Gliding Pill + Hover-Safe Tracking)

@MainActor
private final class PaletteDocumentView: NSView {
    private let selectionPillLayer = CALayer()
    private var sectionLabels: [NSTextField] = []
    private var sectionLabelsByKey: [String: NSTextField] = [:]
    private var sectionFrames: [CGRect] = []
    private var rowViews: [PaletteItemRowView] = []
    private var rowViewsByID: [String: PaletteItemRowView] = [:]
    private var rowFrames: [CGRect] = []
    private var lastEntryIDs: [String] = []
    private var lastEntrySections: [String] = []
    private var outgoingViews: [NSView] = []
    private var outgoingGeneration: UInt64 = 0
    private var selectedIndex: Int = 0
    private var lastSelectedID: String?
    private var trackingArea: NSTrackingArea?
    private var lastMouseWindowPoint: NSPoint?
    private(set) var configuredWidth: CGFloat = 0

    var onHoverIndex: ((Int) -> Void)?
    var onSelectIndex: ((Int) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        selectionPillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.125).cgColor
        selectionPillLayer.cornerRadius = 10
        selectionPillLayer.cornerCurve = .continuous
        selectionPillLayer.opacity = 0
        layer?.addSublayer(selectionPillLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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

    func resetMousePointCache() {
        lastMouseWindowPoint = nil
    }

    override func mouseMoved(with event: NSEvent) {
        handleMouseMoved(windowPoint: event.locationInWindow)
    }

    func handleMouseMoved(windowPoint winPoint: NSPoint) {
        // Ignore duplicate/stationary pointer positions so typing never snaps selection to a row under the cursor.
        if let last = lastMouseWindowPoint, abs(last.x - winPoint.x) < 0.5, abs(last.y - winPoint.y) < 0.5 {
            return
        }
        lastMouseWindowPoint = winPoint
        let pt = convert(winPoint, from: nil)
        if let idx = rowFrames.firstIndex(where: { pt.y >= $0.minY - 1.5 && pt.y <= $0.maxY + 1.5 }) {
            onHoverIndex?(idx)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let idx = rowFrames.firstIndex(where: { $0.contains(pt) }) {
            onSelectIndex?(idx)
        }
    }

    func configure(
        entries: [PaletteEntry],
        selectedIndex: Int,
        width: CGFloat,
        animatePill: Bool,
        animateNewRows: Bool,
        existingIDs: Set<String>,
    ) -> CGFloat {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldAnimate = animateNewRows && !reduceMotion
        let previousSelectedID = lastSelectedID
        let prevIDs = lastEntryIDs
        let prevSections = lastEntrySections
        let nextIDs = entries.map(\.id)
        let nextSections = entries.map(\.section)
        let prevCount = prevIDs.count
        let hadRows = !prevIDs.isEmpty
        self.selectedIndex = selectedIndex
        lastSelectedID = entries.indices.contains(selectedIndex) ? entries[selectedIndex].id : nil
        lastEntryIDs = nextIDs
        lastEntrySections = nextSections

        // Exact same rows & sections in the exact same order: update in place with zero flicker.
        if prevIDs == nextIDs, prevSections == nextSections, !rowViews.isEmpty {
            for (idx, entry) in entries.enumerated() where rowViews.indices.contains(idx) {
                rowViews[idx].update(entry: entry)
                rowViews[idx].setSelected(idx == selectedIndex, animated: animatePill)
            }
            let targetW = width > 0 ? width : bounds.width
            let totalHeight = targetW > 0 ? computeAndApplyFrames(width: targetW) : 0
            updatePillPosition(animated: animatePill)
            return totalHeight
        }

        // Flush any stale trailing views from a previous shrink so ghosts never pile up.
        outgoingGeneration &+= 1
        let gen = outgoingGeneration
        for v in outgoingViews {
            v.layer?.removeAllAnimations()
            v.removeFromSuperview()
        }
        outgoingViews.removeAll(keepingCapacity: true)

        let isPureShrink = !entries.isEmpty && entries.count < prevCount &&
            zip(prevIDs, nextIDs).allSatisfy(==) &&
            zip(prevSections, nextSections).allSatisfy(==)
        let isPureAppend = hadRows && entries.count > prevCount &&
            zip(prevIDs, nextIDs).allSatisfy(==) &&
            zip(prevSections, nextSections).allSatisfy(==)

        var newRowViewsByID: [String: PaletteItemRowView] = [:]
        var newSectionLabelsByKey: [String: NSTextField] = [:]
        var newRowViews: [PaletteItemRowView] = []
        var newSectionLabels: [NSTextField] = []
        var newlyAddedRows: [(idx: Int, row: PaletteItemRowView)] = []
        var newlyAddedSections: [NSTextField] = []
        var sectionOccurrence: [String: Int] = [:]
        var lastSection: String?

        for (idx, entry) in entries.enumerated() {
            if entry.section != lastSection {
                lastSection = entry.section
                let occ = sectionOccurrence[entry.section, default: 0]
                sectionOccurrence[entry.section] = occ + 1
                let sKey = "\(entry.section)#\(occ)"

                let lbl: NSTextField
                if let reused = sectionLabelsByKey.removeValue(forKey: sKey) {
                    lbl = reused
                    lbl.stringValue = entry.section
                    lbl.layer?.removeAnimation(forKey: "sectionReveal")
                    lbl.layer?.opacity = 1
                } else {
                    let created = NSTextField(labelWithString: entry.section)
                    created.font = .systemFont(ofSize: 10.5, weight: .semibold)
                    created.textColor = NSColor.white.withAlphaComponent(0.46)
                    created.lineBreakMode = .byTruncatingTail
                    created.wantsLayer = true
                    addSubview(created)
                    lbl = created
                    if shouldAnimate {
                        newlyAddedSections.append(lbl)
                    }
                }
                lbl.tag = idx
                newSectionLabelsByKey[sKey] = lbl
                newSectionLabels.append(lbl)
            }

            let row: PaletteItemRowView
            let isSelected = (idx == selectedIndex)
            if let reused = rowViewsByID.removeValue(forKey: entry.id) {
                row = reused
                row.layer?.removeAnimation(forKey: "rowExit")
                row.layer?.opacity = 1
                row.update(entry: entry)
                row.setSelected(isSelected, animated: false)
            } else {
                row = PaletteItemRowView(entry: entry)
                row.setSelected(isSelected, animated: false)
                addSubview(row)
                if shouldAnimate && !existingIDs.contains(entry.id) {
                    newlyAddedRows.append((idx, row))
                }
            }
            newRowViewsByID[entry.id] = row
            newRowViews.append(row)
        }

        // Only fade out removed rows during a pure trailing shrink (empty space below survivors).
        // On general replacements, detach immediately (0 ms) so old & new text never collide into mush.
        let removedViews: [NSView] = Array(rowViewsByID.values) + Array(sectionLabelsByKey.values)
        for v in rowViewsByID.values { v.cancelArtworkLoad() }
        if shouldAnimate && isPureShrink && !removedViews.isEmpty {
            let fadeTiming = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            for v in removedViews {
                outgoingViews.append(v)
                guard let l = v.layer else { continue }
                let fromAlpha = l.presentation()?.opacity ?? l.opacity
                l.removeAllAnimations()
                let outAnim = CABasicAnimation(keyPath: "opacity")
                outAnim.fromValue = fromAlpha
                outAnim.toValue = 0.0
                outAnim.duration = 0.11
                outAnim.timingFunction = fadeTiming
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                l.opacity = 0
                CATransaction.commit()
                l.add(outAnim, forKey: "rowExit")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) { [weak self] in
                guard let self, self.outgoingGeneration == gen else { return }
                for v in self.outgoingViews {
                    v.removeFromSuperview()
                }
                self.outgoingViews.removeAll(keepingCapacity: true)
            }
        } else {
            for v in removedViews {
                v.layer?.removeAllAnimations()
                v.removeFromSuperview()
            }
        }

        rowViewsByID = newRowViewsByID
        sectionLabelsByKey = newSectionLabelsByKey
        rowViews = newRowViews
        sectionLabels = newSectionLabels

        // Keep the single selection pill behind all rows.
        selectionPillLayer.removeFromSuperlayer()
        if let rootLayer = layer {
            rootLayer.insertSublayer(selectionPillLayer, at: 0)
        }

        let targetW = width > 0 ? width : bounds.width
        let totalHeight = targetW > 0 ? computeAndApplyFrames(width: targetW) : 0
        let selectedKept = previousSelectedID != nil && previousSelectedID == lastSelectedID
        updatePillPosition(animated: animatePill || (shouldAnimate && selectedKept && hadRows))

        if shouldAnimate {
            let now = CACurrentMediaTime()
            let smoothTiming = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

            for lbl in newlyAddedSections {
                let isAppended = isPureAppend || lbl.tag >= prevCount || !hadRows
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = isAppended ? 0.0 : 0.55
                fade.toValue = 1.0
                fade.duration = isAppended ? 0.18 : 0.11
                fade.timingFunction = smoothTiming
                lbl.layer?.add(fade, forKey: "sectionReveal")
            }
            for item in newlyAddedRows {
                item.row.layoutSubtreeIfNeeded()
                let isAppendedEmptySlot = isPureAppend || item.idx >= prevCount || !hadRows
                let delay = isAppendedEmptySlot ? min(0.084, Double(max(0, isPureAppend ? (item.idx - prevCount) : item.idx)) * 0.014) : 0
                item.row.animateReveal(
                    timing: smoothTiming,
                    fromOpacity: isAppendedEmptySlot ? 0.0 : 0.55,
                    duration: isAppendedEmptySlot ? 0.18 : 0.11,
                    delay: delay,
                    beginTimeBase: now,
                )
            }
        }
        return totalHeight
    }

    func layoutItems(width: CGFloat) -> CGFloat {
        let total = computeAndApplyFrames(width: width)
        updatePillPosition(animated: false)
        return total
    }

    private func computeAndApplyFrames(width: CGFloat) -> CGFloat {
        configuredWidth = width
        let contentWidth = max(200, width - 16)
        sectionFrames.removeAll(keepingCapacity: true)
        rowFrames.removeAll(keepingCapacity: true)

        var y: CGFloat = 6
        var nextSectionIdx = 0

        for (idx, row) in rowViews.enumerated() {
            if nextSectionIdx < sectionLabels.count, sectionLabels[nextSectionIdx].tag == idx {
                if idx > 0 { y += 6 }
                let sFrame = CGRect(x: 18, y: y + 4, width: contentWidth - 20, height: 16)
                sectionLabels[nextSectionIdx].frame = sFrame
                sectionFrames.append(sFrame)
                y += 24
                nextSectionIdx += 1
            }

            let h: CGFloat = row.hasSubtitle ? 46 : 36
            let rFrame = CGRect(x: 8, y: y, width: contentWidth, height: h)
            row.frame = rFrame
            rowFrames.append(rFrame)
            y += h + 2
        }

        if !rowViews.isEmpty {
            y += 10 // Bottom breathing room above the 20pt continuous corner curve.
        }
        return max(0, y)
    }

    func setSelectedIndex(_ index: Int, animated: Bool) {
        let prev = selectedIndex
        selectedIndex = index
        if rowViews.indices.contains(prev) {
            rowViews[prev].setSelected(false, animated: animated)
        }
        if rowViews.indices.contains(index) {
            rowViews[index].setSelected(true, animated: animated)
        }
        updatePillPosition(animated: animated)
    }

    func scrollRowIntoView(at index: Int) {
        guard rowFrames.indices.contains(index) else { return }
        var target = rowFrames[index].insetBy(dx: 0, dy: -12)
        if index == 0 {
            target.origin.y = 0
        } else if index == rowFrames.count - 1 {
            target.size.height = max(target.height, bounds.height - target.origin.y)
        }
        scrollToVisible(target)
    }

    private func updatePillPosition(animated: Bool) {
        guard rowFrames.indices.contains(selectedIndex) else {
            selectionPillLayer.opacity = 0
            return
        }
        // Match v1's calm spring(response: 0.24, dampingFraction: 0.86) and pure centered 1.012 scale lift.
        let targetFrame = rowFrames[selectedIndex].insetBy(dx: -2, dy: -0.25)
        let targetPos = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
        let targetBounds = CGRect(origin: .zero, size: targetFrame.size)

        // Capture presentation state BEFORE removing active animations so mid-flight retargeting stays seamless.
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
}

// MARK: - Palette Row View

private final class FlippedPaletteRowContentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class PaletteItemRowView: NSView {
    let hasSubtitle: Bool
    private let artworkURL: URL?
    private let isBadgeActive: Bool

    private let contentContainer = FlippedPaletteRowContentView()
    private let iconView = NSImageView()
    private let artworkView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private var artworkTask: Task<Void, Never>?
    private var isSelectedState = false

    override var isFlipped: Bool { true }

    private static let symbolCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 128
        SmartCacheManager.shared.registerMemoryTrimHandler {
            c.removeAllObjects()
        }
        return c
    }()
    private static let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)

    private static func cachedSymbolImage(named name: String) -> NSImage? {
        if let hit = symbolCache.object(forKey: name as NSString) { return hit }
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        else { return nil }
        symbolCache.setObject(img, forKey: name as NSString)
        return img
    }

    init(entry: PaletteEntry) {
        self.hasSubtitle = !(entry.subtitle?.isEmpty ?? true)
        self.artworkURL = entry.artworkURL
        self.isBadgeActive = entry.isBadgeActive
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        contentContainer.wantsLayer = true
        contentContainer.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(contentContainer)

        if let artworkURL {
            artworkView.wantsLayer = true
            artworkView.imageScaling = .scaleProportionallyUpOrDown
            artworkView.layer?.cornerRadius = 5
            artworkView.layer?.cornerCurve = .continuous
            artworkView.layer?.masksToBounds = true
            artworkView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            contentContainer.addSubview(artworkView)

            if let cached = AppKitArtworkCache.cachedImage(for: artworkURL, maxPixelSize: 64) {
                artworkView.image = cached
            } else {
                artworkTask = Task { [weak self] in
                    let img = await AppKitArtworkCache.loadImage(for: artworkURL, maxPixelSize: 64)
                    guard !Task.isCancelled, let self, let img, self.artworkURL == artworkURL else { return }
                    self.artworkView.image = img
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 0.0
                    fade.toValue = 1.0
                    fade.duration = 0.18
                    self.artworkView.layer?.add(fade, forKey: "imgFade")
                }
            }
        } else {
            iconView.imageScaling = .scaleProportionallyDown
            iconView.image = Self.cachedSymbolImage(named: entry.icon)
            iconView.contentTintColor = .white
            iconView.wantsLayer = true
            iconView.layer?.opacity = 0.56
            contentContainer.addSubview(iconView)
        }

        titleLabel.stringValue = entry.title
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
        titleLabel.textColor = .white
        titleLabel.wantsLayer = true
        titleLabel.layer?.opacity = 0.72
        titleLabel.lineBreakMode = .byTruncatingTail
        contentContainer.addSubview(titleLabel)

        if hasSubtitle, let sub = entry.subtitle {
            subtitleLabel.stringValue = sub
            subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
            subtitleLabel.textColor = .white
            subtitleLabel.wantsLayer = true
            subtitleLabel.layer?.opacity = 0.46
            subtitleLabel.lineBreakMode = .byTruncatingTail
            contentContainer.addSubview(subtitleLabel)
        }

        if let badge = entry.badge, !badge.isEmpty {
            badgeContainer.wantsLayer = true
            badgeContainer.layer?.cornerRadius = 5
            badgeContainer.layer?.cornerCurve = .continuous
            badgeContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(isBadgeActive ? 0.16 : 0.07).cgColor
            badgeLabel.stringValue = badge
            badgeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            badgeLabel.textColor = .white
            badgeLabel.wantsLayer = true
            badgeLabel.layer?.opacity = isBadgeActive ? 0.90 : 0.50
            badgeLabel.alignment = .center
            badgeContainer.addSubview(badgeLabel)
            contentContainer.addSubview(badgeContainer)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    func cancelArtworkLoad() {
        artworkTask?.cancel()
        artworkTask = nil
    }

    func update(entry: PaletteEntry) {
        if titleLabel.stringValue != entry.title {
            titleLabel.stringValue = entry.title
        }
        if hasSubtitle, let sub = entry.subtitle, subtitleLabel.stringValue != sub {
            subtitleLabel.stringValue = sub
        }
        let nextBadge = entry.badge ?? ""
        if badgeLabel.stringValue != nextBadge {
            badgeLabel.stringValue = nextBadge
            badgeContainer.isHidden = nextBadge.isEmpty
            needsLayout = true
        }
    }

    func animateReveal(
        timing: CAMediaTimingFunction,
        fromOpacity: Float = 0.0,
        duration: CFTimeInterval = 0.18,
        delay: CFTimeInterval,
        beginTimeBase: CFTimeInterval,
    ) {
        guard let rowLayer = contentContainer.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromOpacity
        fade.toValue = 1.0
        fade.duration = duration
        if delay > 0 {
            fade.beginTime = beginTimeBase + delay
            fade.fillMode = .backwards
        }
        fade.timingFunction = timing
        rowLayer.add(fade, forKey: "rowRevealOpacity")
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

        let targetIconAlpha: Float = selected ? 1.0 : 0.56
        let targetTitleAlpha: Float = selected ? 1.0 : 0.72
        let targetSubtitleAlpha: Float = selected ? 0.74 : 0.46
        let targetBadgeBgAlpha: CGFloat = (selected || isBadgeActive) ? 0.17 : 0.07
        let targetBadgeFgAlpha: Float = (selected || isBadgeActive) ? 0.96 : 0.50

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

        if !badgeLabel.stringValue.isEmpty, let bgLayer = badgeContainer.layer {
            let bgColor = NSColor.white.withAlphaComponent(targetBadgeBgAlpha).usingColorSpace(.sRGB) ?? .white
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

        // Animate GPU layer opacity instead of NSTextField.textColor / contentTintColor (which snap in 1 frame).
        animateLayerOpacity(iconView.layer, to: targetIconAlpha, animated: shouldAnimate, timing: ease)
        animateLayerOpacity(titleLabel.layer, to: targetTitleAlpha, animated: shouldAnimate, timing: ease)
        if hasSubtitle {
            animateLayerOpacity(subtitleLabel.layer, to: targetSubtitleAlpha, animated: shouldAnimate, timing: ease)
        }
        if !badgeLabel.stringValue.isEmpty {
            animateLayerOpacity(badgeLabel.layer, to: targetBadgeFgAlpha, animated: shouldAnimate, timing: ease)
        }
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

        let textX: CGFloat
        if artworkURL != nil {
            let artSize: CGFloat = 28
            artworkView.frame = CGRect(x: 10, y: (h - artSize) * 0.5, width: artSize, height: artSize)
            textX = 48
        } else {
            iconView.frame = CGRect(x: 10, y: (h - 18) * 0.5, width: 22, height: 18)
            textX = 42
        }

        var trailingX = w - 10
        if !badgeLabel.stringValue.isEmpty {
            let textSize = badgeLabel.intrinsicContentSize
            let bw = ceil(textSize.width) + 12
            let bh: CGFloat = 19
            let labelH = ceil(textSize.height)
            trailingX -= bw
            badgeContainer.frame = CGRect(x: trailingX, y: (h - bh) * 0.5, width: bw, height: bh)
            badgeLabel.frame = CGRect(x: 0, y: (bh - labelH) * 0.5, width: bw, height: labelH)
            trailingX -= 10
        }

        let textW = max(40, trailingX - textX)
        if hasSubtitle {
            titleLabel.frame = CGRect(x: textX, y: 7, width: textW, height: 17)
            subtitleLabel.frame = CGRect(x: textX, y: 24, width: textW, height: 15)
        } else {
            titleLabel.frame = CGRect(x: textX, y: (h - 17) * 0.5 - 0.5, width: textW, height: 17)
        }
    }
}
