//
//  AppKitDetailShared.swift
//  Glidify
//
//  Shared pure-AppKit building blocks for Album, Playlist, and Artist detail pages
//  (header, capsule action buttons, sortable column header bar, section header, top scrim).
//

import AppKit
import CoreImage
import QuartzCore
import SwiftUI

// MARK: - Hosted Scroll Page Protocol & Favorites-Matched Scroll Container

extension NSView {
    /// True if this view or any ancestor in the view hierarchy is hidden.
    var isEffectivelyHidden: Bool {
        var cur: NSView? = self
        while let v = cur {
            if v.isHidden { return true }
            cur = v.superview
        }
        return false
    }
}

@MainActor
protocol AppKitScrollHostedPage: NSView {
    var onHeightInvalidated: (() -> Void)? { get set }
    func layoutDocumentForWidth(_ width: CGFloat) -> CGFloat
    func syncEnclosingScrollViewIfNeeded()
    func setPageScale(_ uiScale: CGFloat)
}

@MainActor
@Observable
final class AppKitPageHeightState {
    var version = 0
}

@MainActor
@Observable
final class AppKitPagePromptState {
    var trackId: String?
}

struct AppKitDocumentBridge<Page: AppKitScrollHostedPage>: NSViewRepresentable {
    final class Coordinator {
        var lastWidth: CGFloat = 0
        var lastHeight: CGFloat = 0
    }

    let page: Page
    let heightVersion: Int

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> Page {
        page
    }

    func updateNSView(_ nsView: Page, context _: Context) {
        _ = heightVersion
        DispatchQueue.main.async { [weak nsView] in
            nsView?.syncEnclosingScrollViewIfNeeded()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Page, context: Context) -> CGSize? {
        let propW = max(20, proposal.width ?? nsView.bounds.width)
        let svW = nsView.enclosingScrollView?.contentView.bounds.width ?? 0
        // Ignore speculative SwiftUI width probes that differ from the real scroll viewport so
        // they never mutate AppKit subview frames or trigger infinite _postWindowNeedsUpdateConstraints loops.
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

/// Copies Favorites' (`AppKitTwoColPaneView` + `FavoritesListView`) exact Tahoe top bar,
/// `.safeAreaBar(edge: .top)`, and `.scrollEdgeEffectStyle(.hard, for: .top)` verbatim.
struct AppKitFavoritesMatchedScrollHost<Page: AppKitScrollHostedPage>: View {
    let page: Page
    let heightState: AppKitPageHeightState
    let state: AppKitPanelShellState
    let paneScope: TopBarPaneScope
    let accessibilityId: String
    @Binding var searchText: String
    let onSubmitSearch: () -> Void
    @Binding var newPlaylistTrackId: String?

    var body: some View {
        let s = state.uiScale
        let trafficClearance: CGFloat = (paneScope == .twoColumn && !state.isSidebarVisible) ? 80 : 0
        let dockClearance = NowPlayingBarView.barClearance(scale: s)
        let searchW = state.resolvedSearchWidth
        let reservedTrailing: CGFloat = state.resolvedTrailingSearchReservedWidth()

        ScrollView {
            AppKitDocumentBridge(page: page, heightVersion: heightState.version)
                .frame(maxWidth: .infinity)
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .accessibilityIdentifier(accessibilityId)
        .contentMargins(.bottom, dockClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaBar(edge: .top, spacing: 0) {
            DetailTopBar(
                searchText: $searchText,
                leadingTrafficLightOffset: trafficClearance,
                searchWidth: searchW,
                showSearchPill: false,
                showCompactSidebarNav: false,
                paneScope: paneScope,
                animateSectionChanges: paneScope == .twoColumn ? state.animateTwoColSwitch : state.animateThreeColSwitch,
                trailingSearchReservedWidth: reservedTrailing,
                sidebarVisibleOverride: state.isSidebarVisible,
                inspectorPresentedOverride: state.isInspectorPresented,
                compactAlbumSort: state.isTopBarCompact,
                onSubmitSearch: onSubmitSearch,
            )
        }
        .ignoresSafeArea(.container, edges: .top)
        .newPlaylistPrompt(
            isPresented: Binding(
                get: { newPlaylistTrackId != nil },
                set: { if !$0 { newPlaylistTrackId = nil } },
            ),
            trackId: newPlaylistTrackId,
            onAdded: {},
        )
    }
}

// MARK: - Native SwiftUI Segmented Control (1:1 Original Picker Style)

@MainActor
final class AppKitNativeSegmentedControl: NSView {
    @MainActor
    @Observable
    final class Model {
        var labels: [String]
        var selected: Int

        init(labels: [String], selected: Int) {
            self.labels = labels
            self.selected = selected
        }
    }

    private struct PickerView: View {
        let model: Model
        let onSelect: (Int) -> Void
        let onMeasuredSize: (CGSize) -> Void
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            Picker("", selection: Binding(
                get: { model.selected },
                set: { next in
                    guard next != model.selected else { return }
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        model.selected = next
                    }
                    onSelect(next)
                },
            )) {
                ForEach(Array(model.labels.enumerated()), id: \.offset) { idx, title in
                    Text(title).tag(idx)
                }
            }
            .pickerStyle(.segmented)
            .tint(AccentColorState.shared.option.resolvedColor(for: colorScheme))
            .focusable(false)
            .labelsHidden()
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { sz in
                if sz.width > 10 && sz.height > 10 {
                    onMeasuredSize(sz)
                }
            }
        }
    }

    private let model: Model
    private let host: NSHostingView<AnyView>
    private var cachedSize: NSSize = NSSize(width: 140, height: 24)
    var onSelect: ((Int) -> Void)?
    var onSizeChanged: (() -> Void)?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { cachedSize }
    override var fittingSize: NSSize { cachedSize }

    init(labels: [String], selected: Int = 0) {
        let m = Model(labels: labels, selected: selected)
        self.model = m
        self.host = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(frame: .zero)
        host.safeAreaRegions = []
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.rootView = AnyView(PickerView(
            model: m,
            onSelect: { [weak self] idx in
                self?.onSelect?(idx)
            },
            onMeasuredSize: { [weak self] sz in
                guard let self else { return }
                let rounded = NSSize(width: ceil(sz.width), height: ceil(sz.height))
                guard abs(rounded.width - self.cachedSize.width) > 0.5
                    || abs(rounded.height - self.cachedSize.height) > 0.5
                else { return }
                self.cachedSize = rounded
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.invalidateIntrinsicContentSize()
                    self.onSizeChanged?()
                }
            },
        ))
        addSubview(host)
        updateSize()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(labels: [String]? = nil, selected: Int, scale _: CGFloat = 1.0, isDark _: Bool = true, animated _: Bool = false) {
        var changedLabels = false
        if let labels, labels != model.labels {
            model.labels = labels
            changedLabels = true
        }
        if selected != model.selected {
            model.selected = selected
        }
        if changedLabels || cachedSize.width < 10 {
            updateSize()
        }
    }

    func setSelected(_ idx: Int, animated _: Bool = true) {
        guard model.labels.indices.contains(idx), idx != model.selected else { return }
        model.selected = idx
    }

    func preferredWidth() -> CGFloat {
        updateSize()
        return cachedSize.width
    }

    func preferredHeight() -> CGFloat {
        updateSize()
        return cachedSize.height
    }

    private func updateSize() {
        let fit = host.fittingSize
        if fit.width > 10 && fit.height > 10 {
            cachedSize = NSSize(width: ceil(fit.width), height: ceil(fit.height))
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            updateSize()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let prev = self.cachedSize
                self.updateSize()
                if abs(self.cachedSize.width - prev.width) > 0.5 || abs(self.cachedSize.height - prev.height) > 0.5 {
                    self.invalidateIntrinsicContentSize()
                    self.onSizeChanged?()
                }
            }
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Top Edge Scrim (Kept as legacy helper; primary pages now use native .safeAreaBar + .scrollEdgeEffectStyle)

@MainActor
final class AppKitTopEdgeScrim: NSView {
    private let blurClipView = NSView()
    private var blurEffectView: NSView?
    private let overlayView = NSView()
    private let tintLayer = CALayer()
    private let hairlineLayer = CALayer()

    override var isFlipped: Bool { true }
    override func hitTest(_: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        alphaValue = 0

        blurClipView.wantsLayer = true
        blurClipView.layer?.backgroundColor = NSColor.clear.cgColor
        blurClipView.layer?.masksToBounds = true
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 0
            glass.tintColor = nil
            blurClipView.addSubview(glass)
            blurEffectView = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .headerView
            vev.blendingMode = .withinWindow
            vev.state = .active
            blurClipView.addSubview(vev)
            blurEffectView = vev
        }
        addSubview(blurClipView)

        overlayView.wantsLayer = true
        overlayView.layer?.backgroundColor = NSColor.clear.cgColor
        tintLayer.backgroundColor = NSColor.clear.cgColor
        overlayView.layer?.addSublayer(tintLayer)
        hairlineLayer.backgroundColor = NSColor.clear.cgColor
        overlayView.layer?.addSublayer(hairlineLayer)
        addSubview(overlayView)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blurClipView.frame = bounds
        overlayView.frame = bounds
        if #available(macOS 26.0, *), blurEffectView is NSGlassEffectView {
            // Overscan past all 4 clipped edges so glass bevel/specular rims stay outside barHeight.
            blurEffectView?.frame = bounds.insetBy(dx: -36, dy: -36)
        } else {
            blurEffectView?.frame = bounds
        }
        tintLayer.frame = bounds
        let hair = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)
        hairlineLayer.frame = CGRect(x: 0, y: bounds.height - hair, width: bounds.width, height: hair)
        CATransaction.commit()
    }

    func updateColors(isDark: Bool) {
        let tintBase = isDark
            ? NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 0.08)
            : NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 0.14)
        tintLayer.backgroundColor = tintBase.cgColor
        hairlineLayer.backgroundColor = (isDark ? NSColor.white : NSColor.black)
            .withAlphaComponent(0.08)
            .cgColor
    }

    func updateOpacity(scrollOffsetY: CGFloat, barHeight: CGFloat) {
        let offset = scrollOffsetY + barHeight
        let target: CGFloat = min(1.0, max(0.0, (offset - 2.0) / 28.0))
        if abs(alphaValue - target) > 0.01 {
            alphaValue = target
        }
    }
}

// MARK: - Aspect-Fill Rounded / Circular Image View

@MainActor
final class AppKitAspectFillImageView: NSView {
    private let imageLayer = CALayer()
    var isCircular = false {
        didSet { updateMask() }
    }
    var cornerRadius: CGFloat = 10 {
        didSet { updateMask() }
    }
    var cornerCurve: CALayerCornerCurve = .continuous {
        didSet { updateMask() }
    }

    var image: NSImage? {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = image
            CATransaction.commit()
        }
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        layer?.addSublayer(imageLayer)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        if let scale = window?.backingScaleFactor {
            imageLayer.contentsScale = scale
        }
        updateMask()
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scale = window?.backingScaleFactor {
            imageLayer.contentsScale = scale
        }
    }

    private func updateMask() {
        guard let layer else { return }
        if isCircular {
            layer.cornerCurve = .circular
            layer.cornerRadius = min(bounds.width, bounds.height) * 0.5
            let mask = (layer.mask as? CAShapeLayer) ?? CAShapeLayer()
            mask.path = CGPath(ellipseIn: bounds, transform: nil)
            layer.mask = mask
        } else {
            layer.mask = nil
            layer.cornerCurve = cornerCurve
            layer.cornerRadius = cornerRadius
        }
    }
}

// MARK: - Crisp White Sliding Segmented Control

@MainActor
final class AppKitWhiteSegmentedControl: NSView {
    private let trackLayer = CALayer()
    private var separatorLayers: [CALayer] = []
    private let thumbLayer = CALayer()
    private var buttons: [NSButton] = []
    private var labels: [String] = []
    private var widths: [CGFloat] = []
    private var trackingArea: NSTrackingArea?
    private var hoveredIndex: Int?
    private var uiScale: CGFloat = 1.0
    private var isDark = true
    private var cachedWidth: CGFloat = 120
    private var cachedHeight: CGFloat = 22

    var selectedIndex: Int = 0 {
        didSet {
            guard selectedIndex != oldValue else { return }
            updateAppearance(animated: true)
        }
    }
    var onSelect: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: cachedWidth, height: cachedHeight) }
    override var fittingSize: NSSize { NSSize(width: cachedWidth, height: cachedHeight) }

    init(labels: [String]) {
        self.labels = labels
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        trackLayer.masksToBounds = true
        trackLayer.cornerCurve = .continuous
        thumbLayer.cornerCurve = .continuous
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.16
        thumbLayer.shadowRadius = 2.0
        thumbLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(thumbLayer)
        rebuildButtons()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(labels: [String]? = nil, selected: Int, scale s: CGFloat, isDark: Bool, animated: Bool = false) {
        if let labels, labels != self.labels {
            self.labels = labels
            rebuildButtons()
        }
        self.uiScale = s
        self.isDark = isDark
        let changedSelection = selected != selectedIndex
        if changedSelection { selectedIndex = selected }
        measureMetrics()
        updateAppearance(animated: animated || changedSelection)
        needsLayout = true
    }

    func setSelected(_ idx: Int, animated: Bool) {
        guard labels.indices.contains(idx), idx != selectedIndex else { return }
        selectedIndex = idx
        updateAppearance(animated: animated)
    }

    func preferredWidth() -> CGFloat { cachedWidth }
    func preferredHeight() -> CGFloat { cachedHeight }

    private func rebuildButtons() {
        for b in buttons { b.removeFromSuperview() }
        for sep in separatorLayers { sep.removeFromSuperlayer() }
        buttons = labels.enumerated().map { idx, _ in
            let btn = NSButton()
            btn.isBordered = false
            btn.refusesFirstResponder = true
            btn.tag = idx
            btn.target = self
            btn.action = #selector(handleClick(_:))
            addSubview(btn)
            return btn
        }
        separatorLayers = max(0, labels.count - 1) > 0 ? (0 ..< labels.count - 1).map { _ in
            let sep = CALayer()
            layer?.insertSublayer(sep, below: thumbLayer)
            return sep
        } : []
        measureMetrics()
    }

    private func measureMetrics() {
        let s = uiScale
        let font = NSFont.systemFont(ofSize: 11.5 * s, weight: .semibold)
        var total: CGFloat = 4 * s
        widths = labels.map { title in
            let w = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 18 * s
            total += w
            return w
        }
        cachedWidth = max(60, total)
        cachedHeight = (22 * s).rounded()
    }

    private func segmentFrame(at idx: Int) -> CGRect {
        let s = uiScale
        var x = 2 * s
        for i in 0 ..< idx where i < widths.count {
            x += widths[i]
        }
        let w = widths.indices.contains(idx) ? widths[idx] : 40
        let h = max(16, bounds.height - 4 * s)
        return CGRect(x: x, y: 2 * s, width: w, height: h)
    }

    private func updateSeparators() {
        let sepColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.14 : 0.12).cgColor
        for (i, sep) in separatorLayers.enumerated() {
            let show = i != selectedIndex && (i + 1) != selectedIndex
            sep.backgroundColor = sepColor
            sep.opacity = show ? 1.0 : 0.0
        }
    }

    private func updateTitles(animateTextFade: Bool = false) {
        let s = uiScale
        let selText = isDark ? NSColor(white: 0.08, alpha: 1.0) : NSColor.white
        let normText = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.72 : 0.64)
        let hoverText = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.96 : 0.92)
        for (i, btn) in buttons.enumerated() where i < labels.count {
            let isSel = i == selectedIndex
            let isHov = i == hoveredIndex && !isSel
            let font = NSFont.systemFont(ofSize: 11.5 * s, weight: isSel ? .semibold : .medium)
            let fg = isSel ? selText : (isHov ? hoverText : normText)
            if animateTextFade, let bl = btn.layer {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.12
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                bl.add(fade, forKey: "textHover")
            }
            btn.attributedTitle = NSAttributedString(string: labels[i], attributes: [.font: font, .foregroundColor: fg])
        }
    }

    private func updateAppearance(animated: Bool) {
        let s = uiScale
        let radius = (6 * s).rounded()
        let thumbRadius = max(4, (5 * s).rounded())
        let trackFill = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.11 : 0.06)
        let thumbFill = isDark ? NSColor.white : NSColor(white: 0.12, alpha: 1.0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.cornerRadius = radius
        trackLayer.backgroundColor = trackFill.cgColor
        trackLayer.borderWidth = 0
        thumbLayer.cornerRadius = thumbRadius
        thumbLayer.backgroundColor = thumbFill.cgColor
        updateSeparators()
        CATransaction.commit()

        updateTitles(animateTextFade: false)

        guard bounds.width > 10 else { return }
        let targetFrame = segmentFrame(at: selectedIndex)
        if animated && thumbLayer.frame.width > 1 {
            let oldFrame = thumbLayer.presentation()?.frame ?? thumbLayer.frame
            let posAnim = CASpringAnimation(keyPath: "position")
            posAnim.mass = 1.0; posAnim.stiffness = 385.5; posAnim.damping = 34.6
            posAnim.fromValue = NSValue(point: CGPoint(x: oldFrame.midX, y: oldFrame.midY))
            posAnim.toValue = NSValue(point: CGPoint(x: targetFrame.midX, y: targetFrame.midY))
            posAnim.duration = posAnim.settlingDuration

            let sizeAnim = CASpringAnimation(keyPath: "bounds")
            sizeAnim.mass = 1.0; sizeAnim.stiffness = 385.5; sizeAnim.damping = 34.6
            sizeAnim.fromValue = NSValue(rect: CGRect(origin: .zero, size: oldFrame.size))
            sizeAnim.toValue = NSValue(rect: CGRect(origin: .zero, size: targetFrame.size))
            sizeAnim.duration = sizeAnim.settlingDuration

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.frame = targetFrame
            CATransaction.commit()
            thumbLayer.add(posAnim, forKey: "thumbPos")
            thumbLayer.add(sizeAnim, forKey: "thumbSize")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.removeAllAnimations()
            thumbLayer.frame = targetFrame
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        let s = uiScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = bounds
        let tf = segmentFrame(at: selectedIndex)
        if thumbLayer.animationKeys()?.isEmpty != false {
            thumbLayer.frame = tf
        }
        var sepX = 2 * s
        let sepH = max(8, bounds.height - 10 * s)
        let sepY = (bounds.height - sepH) * 0.5
        for i in 0 ..< buttons.count {
            let sf = segmentFrame(at: i)
            buttons[i].frame = sf
            if i < separatorLayers.count {
                sepX += widths[i]
                separatorLayers[i].frame = CGRect(x: sepX.rounded() - 0.5, y: sepY, width: 1.0, height: sepH)
            }
        }
        updateSeparators()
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
        let pt = convert(event.locationInWindow, from: nil)
        let hit = buttons.firstIndex { $0.frame.contains(pt) }
        if hit != hoveredIndex {
            hoveredIndex = hit
            updateTitles(animateTextFade: true)
        }
    }

    override func mouseExited(with _: NSEvent) {
        guard hoveredIndex != nil else { return }
        hoveredIndex = nil
        updateTitles(animateTextFade: true)
    }

    @objc private func handleClick(_ sender: NSButton) {
        let idx = sender.tag
        guard idx != selectedIndex, labels.indices.contains(idx) else { return }
        selectedIndex = idx
        onSelect?(idx)
    }
}

// MARK: - Shared Table Factory

@MainActor
func configureAppKitDetailScrollView(_ scrollView: NSScrollView, documentView: NSView, barHeight: CGFloat, dockClearance: CGFloat, accessibilityId: String) {
    scrollView.drawsBackground = false
    scrollView.backgroundColor = .clear
    scrollView.borderType = .noBorder
    scrollView.hasVerticalScroller = true
    scrollView.hasHorizontalScroller = false
    scrollView.autohidesScrollers = true
    scrollView.scrollerStyle = .overlay
    scrollView.automaticallyAdjustsContentInsets = false
    scrollView.contentInsets = NSEdgeInsets(top: barHeight, left: 0, bottom: dockClearance, right: 0)
    scrollView.scrollerInsets = NSEdgeInsets(top: barHeight, left: 0, bottom: dockClearance, right: 0)
    scrollView.contentView.drawsBackground = false
    scrollView.contentView.backgroundColor = .clear
    scrollView.contentView.postsBoundsChangedNotifications = true
    scrollView.verticalScrollElasticity = .none
    scrollView.usesPredominantAxisScrolling = true
    scrollView.documentView = documentView
    scrollView.setAccessibilityIdentifier(accessibilityId)
}

@MainActor
func configureAppKitTrackTableView(_ tableView: TrackNSTableView) {
    tableView.style = .plain
    tableView.backgroundColor = .clear
    tableView.headerView = nil
    tableView.intercellSpacing = .zero
    tableView.selectionHighlightStyle = .none
    tableView.allowsEmptySelection = true
    tableView.allowsMultipleSelection = false
    tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    tableView.floatsGroupRows = false
    tableView.rowSizeStyle = .custom
    tableView.usesAutomaticRowHeights = false
    tableView.focusRingType = .none
    tableView.wantsLayer = true
    tableView.layer?.masksToBounds = true

    if tableView.tableColumns.isEmpty {
        let col = NSTableColumn(identifier: AppKitTrackTableRepresentable.Coordinator.columnId)
        col.resizingMask = .autoresizingMask
        col.isEditable = false
        tableView.addTableColumn(col)
    }
}

// MARK: - Native Detail Header

@MainActor
final class AppKitDetailHeaderView: NSView {
    struct Configuration {
        let kind: String
        let title: String
        var descriptionText: String?
        var leadingLinkTitle: String?
        var leadingLinkId: String?
        var metadata: String?
        let images: ImageSet
        let placeholderSymbol: String
        var customArtwork: NSImage?
        var customArtworkKey: String?
        var customShadowColor: NSColor?
        var circularArtwork = false
        var showPlay = true
        var playEnabled = true
        var showShuffle = true
        var shuffleEnabled = true
        var showLibraryButton = true
        var libraryTitle = ""
        var librarySymbol = "plus"
        let scale: CGFloat
        let accentColor: NSColor
        let accentForeground: NSColor
        let isDark: Bool
    }

    private let artShadowView = NSView()
    private let artView = AppKitAspectFillImageView()
    private let kindLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let descriptionLabel = NSTextField(wrappingLabelWithString: "")
    private let artistButton = NSButton()
    private let metadataLabel = NSTextField(labelWithString: "")
    private let playButton = AppKitCapsuleButton()
    private let shuffleButton = AppKitCapsuleButton()
    private let libraryButton = AppKitCapsuleButton()

    private var currentLinkId: String?
    private var currentArtworkKey: String?
    private var artworkTask: Task<Void, Never>?
    private var uiScale: CGFloat = 1.0
    private var isCircular = false
    private var hasDescription = false
    private var hasLeadingLink = false
    private var hasMetadata = false
    private var cachedArtistTextWidth: CGFloat = 0

    var onPlay: (() -> Void)?
    var onShuffle: (() -> Void)?
    var onToggleLibrary: (() -> Void)?
    var onLeadingLinkClick: ((String) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        artShadowView.wantsLayer = true
        artShadowView.layer?.backgroundColor = NSColor.clear.cgColor
        artShadowView.layer?.shadowColor = NSColor.black.cgColor
        artShadowView.layer?.shadowOpacity = 0.26
        artShadowView.layer?.shadowRadius = 10
        artShadowView.layer?.shadowOffset = CGSize(width: 0, height: -4)

        artView.cornerRadius = 10
        artShadowView.addSubview(artView)
        addSubview(artShadowView)

        for label in [kindLabel, titleLabel, descriptionLabel, metadataLabel] {
            label.isEditable = false
            label.isSelectable = false
            label.isBezeled = false
            label.drawsBackground = false
        }
        kindLabel.textColor = .secondaryLabelColor
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.allowsDefaultTighteningForTruncation = true
        titleLabel.textColor = .labelColor

        descriptionLabel.maximumNumberOfLines = 2
        descriptionLabel.lineBreakMode = .byTruncatingTail
        descriptionLabel.textColor = .secondaryLabelColor

        artistButton.isBordered = false
        artistButton.alignment = .left
        artistButton.target = self
        artistButton.action = #selector(handleLinkClick)
        artistButton.refusesFirstResponder = true
        addSubview(artistButton)

        metadataLabel.usesSingleLineMode = true
        metadataLabel.lineBreakMode = .byTruncatingTail
        metadataLabel.textColor = .secondaryLabelColor

        addSubview(kindLabel)
        addSubview(titleLabel)
        addSubview(descriptionLabel)
        addSubview(metadataLabel)

        playButton.target = self
        playButton.action = #selector(handlePlay)
        shuffleButton.target = self
        shuffleButton.action = #selector(handleShuffle)
        libraryButton.target = self
        libraryButton.action = #selector(handleLibrary)

        addSubview(playButton)
        addSubview(shuffleButton)
        addSubview(libraryButton)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func preferredHeight(width _: CGFloat, scale s: CGFloat) -> CGFloat {
        let artSize = (132 * s).rounded()
        return (16 * s) + artSize + (18 * s) + 10
    }

    func configure(_ config: Configuration) {
        let s = config.scale
        uiScale = s
        isCircular = config.circularArtwork
        currentLinkId = config.leadingLinkId

        let artSize = (132 * s).rounded()
        let cornerRadius: CGFloat = config.circularArtwork ? artSize * 0.5 : 10
        artView.isCircular = config.circularArtwork
        artView.cornerCurve = config.circularArtwork ? .circular : .continuous
        artView.cornerRadius = cornerRadius

        let secondary = (config.isDark ? NSColor.white : NSColor.black).withAlphaComponent(config.isDark ? 0.62 : 0.58)
        kindLabel.font = .systemFont(ofSize: 11 * s, weight: .semibold)
        kindLabel.textColor = secondary
        kindLabel.stringValue = config.kind

        titleLabel.font = .systemFont(ofSize: (30 * s).rounded(), weight: .bold)
        titleLabel.stringValue = config.title

        let desc = config.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasDescription = !desc.isEmpty
        descriptionLabel.isHidden = !hasDescription
        if hasDescription {
            descriptionLabel.font = .systemFont(ofSize: 13 * s, weight: .regular)
            descriptionLabel.textColor = secondary
            descriptionLabel.stringValue = desc
        }

        if let linkTitle = config.leadingLinkTitle, !linkTitle.isEmpty {
            hasLeadingLink = true
            artistButton.isHidden = false
            let font = NSFont.systemFont(ofSize: 13 * s, weight: .semibold)
            let artistColor = NSColor.labelColor.withAlphaComponent(0.88)
            artistButton.attributedTitle = NSAttributedString(
                string: linkTitle,
                attributes: [.font: font, .foregroundColor: artistColor],
            )
            artistButton.isEnabled = config.leadingLinkId != nil
            cachedArtistTextWidth = ceil((linkTitle as NSString).size(withAttributes: [.font: font]).width) + 2
        } else {
            hasLeadingLink = false
            artistButton.isHidden = true
            cachedArtistTextWidth = 0
        }

        let meta = config.metadata ?? ""
        hasMetadata = !meta.isEmpty
        metadataLabel.isHidden = !hasMetadata
        if hasMetadata {
            metadataLabel.font = .systemFont(ofSize: 13 * s, weight: .regular)
            metadataLabel.textColor = secondary
            metadataLabel.stringValue = meta
        }

        playButton.isHidden = !config.showPlay
        if config.showPlay {
            playButton.configure(
                title: String(localized: "detail.play"),
                symbol: "play.fill",
                fill: config.accentColor,
                foreground: config.accentForeground,
                border: .clear,
                scale: s,
            )
            playButton.isEnabled = config.playEnabled
            playButton.alphaValue = config.playEnabled ? 1.0 : 0.45
        }

        let secFill = (config.isDark ? NSColor.white : NSColor.black).withAlphaComponent(config.isDark ? 0.14 : 0.08)
        let secBorder = (config.isDark ? NSColor.white : NSColor.black).withAlphaComponent(config.isDark ? 0.14 : 0.10)

        shuffleButton.isHidden = !config.showShuffle
        if config.showShuffle {
            shuffleButton.configure(
                title: String(localized: "detail.shuffle"),
                symbol: "shuffle",
                fill: secFill,
                foreground: .labelColor,
                border: secBorder,
                scale: s,
            )
            shuffleButton.isEnabled = config.shuffleEnabled
            shuffleButton.alphaValue = config.shuffleEnabled ? 1.0 : 0.45
        }

        libraryButton.isHidden = !config.showLibraryButton
        if config.showLibraryButton {
            libraryButton.configure(
                title: config.libraryTitle,
                symbol: config.librarySymbol,
                fill: secFill,
                foreground: .labelColor,
                border: secBorder,
                scale: s,
            )
        }

        if let customShadow = config.customShadowColor {
            artShadowView.layer?.shadowColor = customShadow.cgColor
            artShadowView.layer?.shadowOpacity = 0.42
            artShadowView.layer?.shadowRadius = 18
            artShadowView.layer?.shadowOffset = CGSize(width: 0, height: -6)
        } else {
            artShadowView.layer?.shadowColor = NSColor.black.cgColor
            artShadowView.layer?.shadowOpacity = 0.26
            artShadowView.layer?.shadowRadius = 10
            artShadowView.layer?.shadowOffset = CGSize(width: 0, height: -4)
        }

        if let customArt = config.customArtwork {
            let key = config.customArtworkKey ?? "custom"
            if currentArtworkKey != key {
                currentArtworkKey = key
                artworkTask?.cancel()
                artView.image = customArt
            }
        } else {
            let url = config.images.url(for: artSize, scale: 2.0)
            let key = "\(url?.absoluteString ?? "placeholder")#\(config.circularArtwork ? "c" : "r")#\(config.placeholderSymbol)"
            if currentArtworkKey != key {
                currentArtworkKey = key
                artworkTask?.cancel()
                let ph = AppKitArtworkCache.placeholder(
                    size: artSize,
                    cornerRadius: cornerRadius,
                    isDark: config.isDark,
                    symbolName: config.placeholderSymbol,
                    circular: config.circularArtwork,
                )
                if let url {
                    if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: Int(artSize * 2)) {
                        artView.image = cached
                    } else {
                        artView.image = ph
                        artworkTask = Task { @MainActor [weak self] in
                            let img = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: Int(artSize * 2))
                            guard !Task.isCancelled, let self, self.currentArtworkKey == key, let img else { return }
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
        }

        needsLayout = true
    }

    override func layout() {
        super.layout()
        let s = uiScale
        let padX = 28 * s
        let topY = 16 * s
        let artSize = (132 * s).rounded()
        let artBottom = topY + artSize

        artShadowView.frame = NSRect(x: padX, y: topY, width: artSize, height: artSize)
        artView.frame = artShadowView.bounds
        let shadowRect = artShadowView.bounds
        artShadowView.layer?.shadowPath = isCircular
            ? CGPath(ellipseIn: shadowRect, transform: nil)
            : CGPath(roundedRect: shadowRect, cornerWidth: 10, cornerHeight: 10, transform: nil)

        let textX = padX + artSize + 22 * s
        let maxTextW = max(80, bounds.width - textX - padX)

        let btnH: CGFloat = (30 * s).rounded()
        let btnY = artBottom - btnH
        var bx = textX
        if !playButton.isHidden {
            let w = playButton.preferredWidth()
            playButton.frame = NSRect(x: bx, y: btnY, width: w, height: btnH)
            bx += w + 8 * s
        }
        if !shuffleButton.isHidden {
            let w = shuffleButton.preferredWidth()
            shuffleButton.frame = NSRect(x: bx, y: btnY, width: w, height: btnH)
            bx += w + 8 * s
        }
        if !libraryButton.isHidden {
            let w = libraryButton.preferredWidth()
            libraryButton.frame = NSRect(x: bx, y: btnY, width: w, height: btnH)
        }

        var bottomY = btnY - 12 * s
        if hasLeadingLink || hasMetadata {
            let metaH = max(16, ceil(metadataLabel.font?.boundingRectForFont.height ?? 16))
            let metaY = bottomY - metaH
            if hasLeadingLink {
                let artistW = min(maxTextW * 0.65, cachedArtistTextWidth)
                artistButton.frame = NSRect(x: textX, y: metaY, width: artistW, height: metaH)
                if hasMetadata {
                    let metaX = textX + artistW + 4 * s
                    metadataLabel.lineBreakMode = .byTruncatingTail
                    metadataLabel.cell?.truncatesLastVisibleLine = true
                    metadataLabel.frame = NSRect(x: metaX, y: metaY, width: max(20, maxTextW - artistW - 4 * s), height: metaH)
                }
            } else if hasMetadata {
                metadataLabel.lineBreakMode = .byTruncatingTail
                metadataLabel.cell?.truncatesLastVisibleLine = true
                metadataLabel.frame = NSRect(x: textX, y: metaY, width: maxTextW, height: metaH)
            }
            bottomY = metaY
        }

        if hasDescription {
            descriptionLabel.preferredMaxLayoutWidth = maxTextW
            let dFit = descriptionLabel.sizeThatFits(NSSize(width: maxTextW, height: 60))
            let dLineH = ceil(descriptionLabel.font?.boundingRectForFont.height ?? 16)
            let dH = min(dLineH * 2.1, max(dLineH, ceil(dFit.height)))
            let dY = bottomY - 2 * s - dH
            descriptionLabel.frame = NSRect(x: textX, y: dY, width: maxTextW, height: dH)
            bottomY = dY
        }

        titleLabel.preferredMaxLayoutWidth = maxTextW
        let titleFit = titleLabel.sizeThatFits(NSSize(width: maxTextW, height: 120))
        let lineH = ceil(titleLabel.font?.boundingRectForFont.height ?? 36)
        let titleH = min(lineH * 2.1, max(lineH, ceil(titleFit.height)))
        let titleY = bottomY - 4 * s - titleH
        titleLabel.frame = NSRect(x: textX, y: titleY, width: maxTextW, height: titleH)

        let kindH = max(14, ceil(kindLabel.font?.boundingRectForFont.height ?? 14))
        kindLabel.frame = NSRect(x: textX, y: titleY - 2 * s - kindH, width: maxTextW, height: kindH)
    }

    @objc private func handlePlay() { onPlay?() }
    @objc private func handleShuffle() { onShuffle?() }
    @objc private func handleLibrary() { onToggleLibrary?() }
    @objc private func handleLinkClick() {
        if let id = currentLinkId { onLeadingLinkClick?(id) }
    }
}

// MARK: - Capsule Button

@MainActor
final class AppKitCapsuleButton: NSButton {
    private let iconView = NSImageView()
    private let labelView = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var cachedWidth: CGFloat = 80
    private var cachedIconSize: NSSize = NSSize(width: 12, height: 12)
    private var cachedTextSize: NSSize = .zero
    private var uiScale: CGFloat = 1.0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        image = nil
        refusesFirstResponder = true
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.masksToBounds = true

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.refusesFirstResponder = true
        addSubview(iconView)

        labelView.isEditable = false
        labelView.isSelectable = false
        labelView.isBezeled = false
        labelView.drawsBackground = false
        labelView.usesSingleLineMode = true
        labelView.refusesFirstResponder = true
        addSubview(labelView)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    func configure(title: String, symbol: String, fill: NSColor, foreground: NSColor, border: NSColor, scale s: CGFloat) {
        uiScale = s
        let baseFill = fill.usingColorSpace(.sRGB) ?? fill
        let baseBorder = border.usingColorSpace(.sRGB) ?? border
        layer?.backgroundColor = baseFill.cgColor
        layer?.borderColor = baseBorder.cgColor
        layer?.borderWidth = baseBorder.alphaComponent > 0 ? 0.75 : 0
        layer?.cornerRadius = (15 * s).rounded()

        setAccessibilityLabel(title)

        let symConfig = NSImage.SymbolConfiguration(pointSize: 11.5 * s, weight: .semibold)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(symConfig)
        iconView.image = img
        iconView.contentTintColor = foreground
        let imgSize = img?.size ?? NSSize(width: 12 * s, height: 12 * s)
        cachedIconSize = NSSize(width: ceil(imgSize.width), height: ceil(imgSize.height))

        let font = NSFont.systemFont(ofSize: 13 * s, weight: .medium)
        labelView.font = font
        labelView.textColor = foreground
        labelView.stringValue = title
        let textFit = (title as NSString).size(withAttributes: [.font: font])
        cachedTextSize = NSSize(width: ceil(textFit.width), height: ceil(textFit.height))

        let padX = (14 * s).rounded()
        let gap = (6 * s).rounded()
        cachedWidth = max((64 * s).rounded(), padX * 2 + cachedIconSize.width + gap + cachedTextSize.width)
        needsLayout = true
    }

    func preferredWidth() -> CGFloat { cachedWidth }

    override func layout() {
        super.layout()
        let s = uiScale
        let gap = (6 * s).rounded()
        let totalW = cachedIconSize.width + gap + cachedTextSize.width
        let startX = ((bounds.width - totalW) * 0.5).rounded()
        iconView.frame = NSRect(
            x: startX,
            y: ((bounds.height - cachedIconSize.height) * 0.5).rounded(),
            width: cachedIconSize.width,
            height: cachedIconSize.height,
        )
        labelView.frame = NSRect(
            x: startX + cachedIconSize.width + gap,
            y: ((bounds.height - cachedTextSize.height) * 0.5).rounded(),
            width: cachedTextSize.width + 2,
            height: cachedTextSize.height,
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        guard isEnabled else { return }
        animateScale(to: 1.04)
    }

    override func mouseExited(with _: NSEvent) {
        animateScale(to: 1.0)
    }

    private func animateScale(to scale: CGFloat) {
        guard let layer else { return }
        let b = layer.bounds
        var t = CATransform3DMakeTranslation(b.midX, b.midY, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -b.midX, -b.midY, 0)
        let anim = CASpringAnimation(keyPath: "transform")
        anim.mass = 1.0
        anim.stiffness = 685.4
        anim.damping = 37.7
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

// MARK: - Native Sortable Column Header Bar

@MainActor
final class AppKitTrackColumnHeaderBar: NSView {
    private let numButton = ColumnHeaderItem(title: String(localized: "table.number"), alignment: .right, column: .number)
    private let titleButton = ColumnHeaderItem(title: String(localized: "table.title"), alignment: .left, column: .title)
    private let albumButton = ColumnHeaderItem(title: String(localized: "table.album"), alignment: .left, column: .album)
    private let addedButton = ColumnHeaderItem(title: String(localized: "table.added"), alignment: .left, column: .added)
    private let playsButton = ColumnHeaderItem(title: String(localized: "table.plays"), alignment: .right, column: .plays)
    private let durationButton = ColumnHeaderItem(title: String(localized: "table.duration"), alignment: .right, column: .duration)

    private var columns: Set<TrackTableColumn> = [.number, .plays]
    private var sortable = false
    private var sortColumn: TrackTableSortColumn = .number
    private var sortAscending = true
    private var uiScale: CGFloat = 1.0

    var onSortClick: ((TrackTableSortColumn) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        for item in [numButton, titleButton, albumButton, addedButton, playsButton, durationButton] {
            item.onClick = { [weak self] col in
                guard let self, self.sortable else { return }
                self.onSortClick?(col)
            }
            addSubview(item)
        }
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        columns: Set<TrackTableColumn>,
        sortable: Bool,
        sortColumn: TrackTableSortColumn,
        sortAscending: Bool,
        scale s: CGFloat,
        isDark: Bool,
    ) {
        self.columns = columns
        self.sortable = sortable
        self.sortColumn = sortColumn
        self.sortAscending = sortAscending
        self.uiScale = s

        let color = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.56 : 0.54)
        let font = NSFont.systemFont(ofSize: 10 * s, weight: .medium)

        numButton.isHidden = !columns.contains(.number)
        albumButton.isHidden = !columns.contains(.album)
        addedButton.isHidden = !columns.contains(.added)
        playsButton.isHidden = !columns.contains(.plays)

        for item in [numButton, titleButton, albumButton, addedButton, playsButton, durationButton] {
            item.configure(
                font: font,
                color: color,
                chevron: sortable && item.column == sortColumn ? (sortAscending ? "chevron.up" : "chevron.down") : nil,
                scale: s,
            )
            item.isInteractive = sortable
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let s = uiScale
        let padX = 12 + 10 * s
        let gap = 12 * s
        let numW = 34 * s
        let addedW = 112 * s
        let playsW = 124 * s
        let durW = 52 * s
        let actionsW = 56 * s
        // Exact same column width formula as TrackTableRowCellView.layout() so "Album" never jitters!
        let albumW = min(340 * s, max(120 * s, (bounds.width * 0.27).rounded()))
        let h = bounds.height

        var rightX = bounds.width - padX - actionsW - gap
        durationButton.frame = NSRect(x: rightX - durW, y: 0, width: durW, height: h)
        rightX -= durW + gap

        if columns.contains(.plays) {
            playsButton.frame = NSRect(x: rightX - playsW, y: 0, width: playsW, height: h)
            rightX -= playsW + gap
        }
        if columns.contains(.added) {
            addedButton.frame = NSRect(x: rightX - addedW, y: 0, width: addedW, height: h)
            rightX -= addedW + gap
        }
        if columns.contains(.album) {
            albumButton.frame = NSRect(x: rightX - albumW, y: 0, width: albumW, height: h)
            rightX -= albumW + gap
        }

        var leftX = padX
        if columns.contains(.number) {
            numButton.frame = NSRect(x: leftX, y: 0, width: numW, height: h)
            leftX += numW + gap
        }
        titleButton.frame = NSRect(x: leftX, y: 0, width: max(20, rightX - leftX), height: h)
    }
}

private final class ColumnHeaderItem: NSView {
    let column: TrackTableSortColumn
    private let alignment: NSTextAlignment
    private let label = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var showChevron = false
    private var uiScale: CGFloat = 1.0
    var isInteractive = false
    var onClick: ((TrackTableSortColumn) -> Void)?

    override var isFlipped: Bool { true }

    init(title: String, alignment: NSTextAlignment, column: TrackTableSortColumn) {
        self.column = column
        self.alignment = alignment
        super.init(frame: .zero)
        label.stringValue = title
        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.drawsBackground = false
        label.usesSingleLineMode = true
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)

        chevronView.imageScaling = .scaleProportionallyUpOrDown
        chevronView.isHidden = true
        addSubview(chevronView)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(font: NSFont, color: NSColor, chevron: String?, scale s: CGFloat) {
        uiScale = s
        label.font = font
        label.textColor = color
        if let chevron {
            let cfg = NSImage.SymbolConfiguration(pointSize: 8.5 * s, weight: .semibold)
            chevronView.image = NSImage(systemSymbolName: chevron, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
            chevronView.contentTintColor = color
            chevronView.isHidden = false
            showChevron = true
        } else {
            chevronView.isHidden = true
            showChevron = false
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let textFit = label.fittingSize
        let textH = max(12, ceil(textFit.height))
        let textW = min(bounds.width, ceil(textFit.width))
        let chevW: CGFloat = showChevron ? 9 * uiScale : 0
        let chevGap: CGFloat = showChevron ? 3 : 0
        let totalW = min(bounds.width, textW + chevGap + chevW)
        let y = (bounds.height - textH) * 0.5
        let startX: CGFloat = alignment == .right ? (bounds.width - totalW) : 0

        label.frame = NSRect(x: startX, y: y, width: max(0, totalW - chevGap - chevW), height: textH)
        if showChevron {
            chevronView.frame = NSRect(
                x: startX + max(0, totalW - chevW),
                y: (bounds.height - chevW) * 0.5,
                width: chevW,
                height: chevW,
            )
        }
    }

    override func mouseDown(with _: NSEvent) {
        guard isInteractive else { return }
        onClick?(column)
    }
}

// MARK: - Section Header

@MainActor
final class AppKitSectionHeaderView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private var trailingView: NSView?
    private var uiScale: CGFloat = 1.0

    override var isFlipped: Bool { true }

    init(title: String, trailing: NSView? = nil) {
        self.trailingView = trailing
        super.init(frame: .zero)
        titleLabel.stringValue = title
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.isBezeled = false
        titleLabel.drawsBackground = false
        titleLabel.textColor = .labelColor
        addSubview(titleLabel)
        if let trailing {
            addSubview(trailing)
        }
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setScale(_ s: CGFloat) {
        uiScale = s
        titleLabel.font = .systemFont(ofSize: (22 * s).rounded(), weight: .bold)
        needsLayout = true
    }

    func setTitle(_ title: String) {
        titleLabel.stringValue = title
        needsLayout = true
    }

    func setTrailing(_ view: NSView) {
        if trailingView !== view {
            trailingView = view
        }
        if view.superview !== self {
            addSubview(view)
        }
        needsLayout = true
    }

    func preferredHeight(scale s: CGFloat) -> CGFloat {
        (24 * s) + ceil(titleLabel.font?.boundingRectForFont.height ?? 26) + (10 * s)
    }

    override func layout() {
        super.layout()
        let s = uiScale
        let padX = 28 * s
        let topPad = 24 * s
        let botPad = 10 * s
        let contentH = max(20, bounds.height - topPad - botPad)
        let titleH = max(18, ceil(titleLabel.font?.boundingRectForFont.height ?? 24))
        var maxTitleW = max(24, bounds.width - padX * 2)

        if let trailing = trailingView, !trailing.isHidden {
            let fit = trailing.fittingSize
            let tw = min(max(60, bounds.width - padX * 2 - 48), fit.width > 1 ? fit.width : trailing.bounds.width)
            let th = max(16, fit.height > 1 ? fit.height : trailing.bounds.height)
            let tx = bounds.width - padX - tw
            trailing.frame = NSRect(
                x: tx,
                y: topPad + (contentH - th) * 0.5,
                width: tw,
                height: th,
            )
            maxTitleW = max(24, tx - padX - 10 * s)
        }
        titleLabel.lineBreakMode = .byTruncatingTail
        let titleW = min(maxTitleW, ceil(titleLabel.fittingSize.width))
        titleLabel.frame = NSRect(x: padX, y: topPad + (contentH - titleH) * 0.5, width: titleW, height: titleH)
    }
}
