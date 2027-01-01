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

/// Single source of truth for smooth track-switch rewind and same-track position glides
/// (0...1 normalized, cubic ease-out). When `tracksLiveFraction` is true, the initial offset
/// decays toward zero relative to the live moving playhead so there is zero snap at completion.
struct SeekRewindEvent: Equatable {
    let id: UInt64
    let fromFraction: Double
    let toFraction: Double
    let startedAt: CFTimeInterval
    let duration: CFTimeInterval
    var tracksLiveFraction: Bool = false

    func fraction(at now: CFTimeInterval, liveFraction: Double? = nil) -> Double? {
        let raw = (now - startedAt) / max(0.001, duration)
        guard raw >= 0, raw < 1.0 else { return nil }
        let eased = 1.0 - pow(1.0 - raw, 3.0)
        if tracksLiveFraction, let liveFraction {
            let offset = fromFraction - toFraction
            return max(0, min(1, liveFraction + offset * (1.0 - eased)))
        }
        return fromFraction + (toFraction - fromFraction) * eased
    }
}

enum VolumeSpeakerLayers {
    struct LayerSet {
        let size: CGSize
        let scale: CGFloat
        let cone: CGImage
        let wave1: CGImage
        let wave2: CGImage
        let wave3: CGImage
    }

    struct WaveState {
        let w1: Double
        let w2: Double
        let w3: Double
    }

    private struct CacheKey: Hashable {
        let pointSizeTenths: Int
        let weightRaw: Int
        let scaleInt: Int
    }

    nonisolated(unsafe) private static var cache: [CacheKey: LayerSet] = [:]

    static func waveState(for volumePercent: Double) -> WaveState {
        func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
            let t = min(1.0, max(0.0, (x - edge0) / max(0.001, edge1 - edge0)))
            return t * t * (3.0 - 2.0 * t)
        }
        return WaveState(
            w1: smoothstep(0.1, 15.0, volumePercent),
            w2: smoothstep(28.0, 50.0, volumePercent),
            w3: smoothstep(60.0, 85.0, volumePercent),
        )
    }

    @MainActor
    static func layers(pointSize: CGFloat = 13, weight: NSFont.Weight = .regular, scale: CGFloat = 2) -> LayerSet? {
        let scaleInt = max(1, min(3, Int(scale.rounded())))
        let key = CacheKey(
            pointSizeTenths: Int((pointSize * 10).rounded()),
            weightRaw: Int((weight.rawValue * 1000).rounded()),
            scaleInt: scaleInt,
        )
        if let cached = cache[key] {
            return cached
        }
        guard let built = buildLayers(pointSize: pointSize, weight: weight, scale: scaleInt) else {
            return nil
        }
        cache[key] = built
        return built
    }

    /// Splits a single `speaker.wave.3.fill` render into 4 non-overlapping connected components
    /// (cone + 3 wave arcs) so the speaker cone stays pixel-locked while each wave fades smoothly.
    private static func buildLayers(pointSize: CGFloat, weight: NSFont.Weight, scale: Int) -> LayerSet? {
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let img = NSImage(systemSymbolName: "speaker.wave.3.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        else { return nil }

        let logicalW = max(18, Int(ceil(img.size.width)) + 2)
        let logicalH = max(14, Int(ceil(img.size.height)) + 2)
        let w = logicalW * scale
        let h = logicalH * scale
        let bpr = w * 4
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: w,
            pixelsHigh: h,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: bpr,
            bitsPerPixel: 32,
        ), let baseData = rep.bitmapData else { return nil }

        memset(baseData, 0, bpr * h)
        rep.size = NSSize(width: logicalW, height: logicalH)
        NSGraphicsContext.saveGraphicsState()
        guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
            NSGraphicsContext.restoreGraphicsState()
            return nil
        }
        NSGraphicsContext.current = nsCtx
        img.draw(
            at: NSPoint(x: 1, y: (CGFloat(logicalH) - img.size.height) * 0.5),
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
        )
        NSGraphicsContext.restoreGraphicsState()

        var labels = [Int](repeating: -1, count: w * h)
        var components: [(id: Int, minX: Int, pixels: [Int])] = []
        var stack: [Int] = []
        stack.reserveCapacity(512)

        for y in 0 ..< h {
            let rowOffset = y * bpr
            for x in 0 ..< w {
                let idx = y * w + x
                if labels[idx] >= 0 || baseData[rowOffset + x * 4 + 3] < 5 { continue }
                let compId = components.count
                var pixels: [Int] = []
                var minX = x
                stack.append(idx)
                labels[idx] = compId
                while let cur = stack.popLast() {
                    let cx = cur % w
                    let cy = cur / w
                    pixels.append(cur)
                    if cx < minX { minX = cx }
                    for dy in -1 ... 1 {
                        let ny = cy + dy
                        if ny < 0 || ny >= h { continue }
                        for dx in -1 ... 1 where dx != 0 || dy != 0 {
                            let nx = cx + dx
                            if nx < 0 || nx >= w { continue }
                            let nIdx = ny * w + nx
                            if labels[nIdx] < 0 && baseData[ny * bpr + nx * 4 + 3] >= 5 {
                                labels[nIdx] = compId
                                stack.append(nIdx)
                            }
                        }
                    }
                }
                components.append((compId, minX, pixels))
            }
        }

        guard components.count == 4 else { return nil }
        components.sort { $0.minX < $1.minX }

        func makeImage(for pixels: [Int]) -> CGImage? {
            var buffer = [UInt8](repeating: 0, count: bpr * h)
            for idx in pixels {
                let off = idx * 4
                let a = baseData[off + 3]
                // Store white premultiplied pixels so template/mask tinting stays sharp at any color.
                buffer[off] = a
                buffer[off + 1] = a
                buffer[off + 2] = a
                buffer[off + 3] = a
            }
            let data = Data(buffer)
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(
                width: w,
                height: h,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bpr,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent,
            )
        }

        guard let cone = makeImage(for: components[0].pixels),
              let w1 = makeImage(for: components[1].pixels),
              let w2 = makeImage(for: components[2].pixels),
              let w3 = makeImage(for: components[3].pixels)
        else { return nil }

        return LayerSet(
            size: CGSize(width: logicalW, height: logicalH),
            scale: CGFloat(scale),
            cone: cone,
            wave1: w1,
            wave2: w2,
            wave3: w3,
        )
    }
}

@MainActor
final class VolumeSpeakerNSView: NSView {
    var contentTintColor: NSColor = .secondaryLabelColor {
        didSet { updateTintColor() }
    }

    private let pointSize: CGFloat
    private let weight: NSFont.Weight
    private let coneLayer = CALayer()
    private let coneMask = CALayer()
    private let waveLayers: [CALayer] = [CALayer(), CALayer(), CALayer()]
    private let waveMasks: [CALayer] = [CALayer(), CALayer(), CALayer()]
    private var loadedScale: CGFloat = 0
    private var layerSet: VolumeSpeakerLayers.LayerSet?
    private var currentVolumePercent: Double = 50
    private var didConfigureFallback = false
    private let fallbackImageView = NSImageView()

    init(pointSize: CGFloat = 13, weight: NSFont.Weight = .regular) {
        self.pointSize = pointSize
        self.weight = weight
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        coneLayer.mask = coneMask
        layer?.addSublayer(coneLayer)
        for i in 0 ..< 3 {
            waveLayers[i].mask = waveMasks[i]
            layer?.addSublayer(waveLayers[i])
        }
        fallbackImageView.imageScaling = .scaleProportionallyDown
        fallbackImageView.isHidden = true
        addSubview(fallbackImageView)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ensureLayersLoaded()
        updateTintColor()
        applyVolume(currentVolumePercent)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTintColor()
    }

    override func layout() {
        super.layout()
        ensureLayersLoaded()
        layoutSublayers()
    }

    func setVolume(_ volumePercent: Double) {
        let clamped = max(0, min(100, volumePercent))
        guard abs(clamped - currentVolumePercent) > 0.05 || layerSet == nil else { return }
        currentVolumePercent = clamped
        ensureLayersLoaded()
        applyVolume(clamped)
    }

    private func ensureLayersLoaded() {
        let scale = max(1, min(3, (window?.backingScaleFactor ?? 2.0).rounded()))
        guard abs(scale - loadedScale) > 0.1 || (layerSet == nil && !didConfigureFallback) else { return }
        loadedScale = scale
        if let set = VolumeSpeakerLayers.layers(pointSize: pointSize, weight: weight, scale: scale) {
            layerSet = set
            fallbackImageView.isHidden = true
            coneLayer.isHidden = false
            waveLayers.forEach { $0.isHidden = false }
            let images = [set.wave1, set.wave2, set.wave3]
            coneMask.contents = set.cone
            coneMask.contentsScale = set.scale
            for i in 0 ..< 3 {
                waveMasks[i].contents = images[i]
                waveMasks[i].contentsScale = set.scale
            }
            layoutSublayers()
            updateTintColor()
            applyVolume(currentVolumePercent)
        } else {
            didConfigureFallback = true
            coneLayer.isHidden = true
            waveLayers.forEach { $0.isHidden = true }
            fallbackImageView.isHidden = false
            fallbackImageView.image = NSImage(systemSymbolName: "speaker.wave.3.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight))
            fallbackImageView.frame = bounds
        }
    }

    private func layoutSublayers() {
        guard let set = layerSet else {
            fallbackImageView.frame = bounds
            return
        }
        let targetFrame = CGRect(
            x: 0,
            y: ((bounds.height - set.size.height) * 0.5).rounded(),
            width: set.size.width,
            height: set.size.height,
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coneLayer.frame = targetFrame
        coneMask.frame = CGRect(origin: .zero, size: targetFrame.size)
        for i in 0 ..< 3 {
            waveLayers[i].frame = targetFrame
            waveMasks[i].frame = CGRect(origin: .zero, size: targetFrame.size)
        }
        CATransaction.commit()
    }

    private func updateTintColor() {
        var resolvedCG: CGColor = NSColor.secondaryLabelColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedCG = contentTintColor.cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coneLayer.backgroundColor = resolvedCG
        for wave in waveLayers {
            wave.backgroundColor = resolvedCG
        }
        CATransaction.commit()
        fallbackImageView.contentTintColor = contentTintColor
    }

    private func applyVolume(_ volumePercent: Double) {
        guard layerSet != nil else { return }
        let ws = VolumeSpeakerLayers.waveState(for: volumePercent)
        let values = [ws.w1, ws.w2, ws.w3]
        let drifts: [CGFloat] = [-0.8, -1.0, -1.2]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< 3 {
            let p = values[i]
            waveLayers[i].opacity = Float(p)
            waveLayers[i].setAffineTransform(CGAffineTransform(translationX: CGFloat(1.0 - p) * drifts[i], y: 0))
        }
        CATransaction.commit()
    }
}

struct VolumeSpeakerGlyph: View {
    let volumePercent: Double
    var pointSize: CGFloat = 12
    var weight: NSFont.Weight = .semibold
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let set = VolumeSpeakerLayers.layers(pointSize: pointSize, weight: weight, scale: displayScale) {
            let ws = VolumeSpeakerLayers.waveState(for: volumePercent)
            ZStack(alignment: .leading) {
                Image(decorative: set.cone, scale: set.scale)
                    .renderingMode(.template)
                Image(decorative: set.wave1, scale: set.scale)
                    .renderingMode(.template)
                    .opacity(ws.w1)
                    .offset(x: CGFloat(1.0 - ws.w1) * -0.8)
                Image(decorative: set.wave2, scale: set.scale)
                    .renderingMode(.template)
                    .opacity(ws.w2)
                    .offset(x: CGFloat(1.0 - ws.w2) * -1.0)
                Image(decorative: set.wave3, scale: set.scale)
                    .renderingMode(.template)
                    .opacity(ws.w3)
                    .offset(x: CGFloat(1.0 - ws.w3) * -1.2)
            }
            .frame(width: set.size.width, height: set.size.height, alignment: .leading)
        } else {
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: pointSize, weight: weight == .semibold ? .semibold : .regular))
        }
    }
}

extension NSView {
    /// True if this view or any ancestor in the view hierarchy is hidden or parked offscreen/transparent.
    var isEffectivelyHidden: Bool {
        var cur: NSView? = self
        while let v = cur {
            if v.isHidden || (v as? ProfiledHostingView)?.isParkedInactive == true { return true }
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
/// `.safeAreaBar(edge: .top)`, and `.glidifyScrollEdgeHardTop()` verbatim.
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
        .glidifyScrollEdgeHardTop()
        .accessibilityIdentifier(accessibilityId)
        .contentMargins(.bottom, dockClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glidifySafeAreaBarTop {
            DetailTopBar(
                searchText: $searchText,
                leadingTrafficLightOffset: trafficClearance,
                searchWidth: searchW,
                showSearchPill: false,
                showActionsPill: false,
                showCompactSidebarNav: false,
                paneScope: paneScope,
                animateSectionChanges: paneScope == .twoColumn ? state.animateTwoColSwitch : state.animateThreeColSwitch,
                trailingSearchReservedWidth: reservedTrailing,
                trailingActionsReservedWidth: state.actionsPillWidth,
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

// MARK: - 100% Pure-AppKit Liquid Glass Segmented Control (zero NSHostingView overhead)

@MainActor
final class AppKitNativeSegmentedControl: NSView {
    enum VisualStyle {
        /// Crisp Liquid Glass capsule with solid accent/white sliding pill (Tracks/Artists, Ranges, Discography).
        case accentPill
        /// Crisp Liquid Glass capsule with soft translucent sliding pill (Overview / Mixes & Radio / All).
        case glassPill
    }

    private let style: VisualStyle
    private let bgView: NSView
    private let contentView = NSView()
    private let activePillLayer = CALayer()
    private let hoverPillLayer = CALayer()
    private var labelFields: [NSTextField] = []
    private var dividerLayers: [CALayer] = []
    private var segmentFrames: [CGRect] = []
    private var trackingArea: NSTrackingArea?

    private var labels: [String]
    private var selectedIndex: Int
    private var hoveredIndex: Int?
    private var uiScale: CGFloat = 1.0
    private var isDarkMode = true
    private var cachedSize: NSSize = NSSize(width: 140, height: 26)
    private var didPlacePillOnce = false

    var onSelect: ((Int) -> Void)?
    var onSizeChanged: (() -> Void)?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { cachedSize }
    override var fittingSize: NSSize { cachedSize }

    init(labels: [String], selected: Int = 0, style: VisualStyle = .accentPill) {
        self.style = style
        self.labels = labels
        self.selectedIndex = max(0, min(selected, max(0, labels.count - 1)))

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = nil
            glass.wantsLayer = true
            bgView = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.masksToBounds = true
            bgView = vev
        }

        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        addSubview(bgView)
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView.layer?.masksToBounds = false
        addSubview(contentView)

        hoverPillLayer.opacity = 0
        hoverPillLayer.cornerCurve = .continuous
        contentView.layer?.addSublayer(hoverPillLayer)

        activePillLayer.cornerCurve = .continuous
        activePillLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        activePillLayer.shadowRadius = 1.5
        contentView.layer?.addSublayer(activePillLayer)

        rebuildSubviews()
        updateAppearanceColors(animated: false)
        recomputeSize()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        isDarkMode = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let glass = bgView as? NSGlassEffectView {
            glass.appearance = effectiveAppearance
        }
        updateAppearanceColors(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            isDarkMode = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            updateAppearanceColors(animated: false)
            needsLayout = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with _: NSEvent) {
        setHoveredIndex(nil)
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt), let idx = segmentIndex(at: pt), idx != selectedIndex else { return }
        selectedIndex = idx
        setHoveredIndex(nil)
        updateAppearanceColors(animated: true)
        animatePill(to: idx, animated: true)
        onSelect?(idx)
    }

    func configure(labels: [String]? = nil, selected: Int, scale: CGFloat = 1.0, isDark: Bool = true, animated: Bool = false) {
        var changedLayout = false
        if abs(uiScale - scale) > 0.001 {
            uiScale = scale
            changedLayout = true
        }
        if let labels, labels != self.labels {
            self.labels = labels
            rebuildSubviews()
            changedLayout = true
        }
        isDarkMode = isDark
        let clampedSelected = max(0, min(selected, max(0, self.labels.count - 1)))
        let selectionChanged = (clampedSelected != selectedIndex)
        selectedIndex = clampedSelected
        if changedLayout {
            let prev = cachedSize
            recomputeSize()
            if abs(cachedSize.width - prev.width) > 0.5 || abs(cachedSize.height - prev.height) > 0.5 {
                invalidateIntrinsicContentSize()
                onSizeChanged?()
            }
            needsLayout = true
        }
        updateAppearanceColors(animated: selectionChanged && animated)
        if selectionChanged {
            animatePill(to: clampedSelected, animated: animated && didPlacePillOnce)
        }
    }

    func setSelected(_ idx: Int, animated: Bool = true) {
        guard labels.indices.contains(idx), idx != selectedIndex else { return }
        selectedIndex = idx
        updateAppearanceColors(animated: animated)
        animatePill(to: idx, animated: animated && didPlacePillOnce)
    }

    func preferredWidth() -> CGFloat {
        recomputeSize()
        return cachedSize.width
    }

    func preferredHeight() -> CGFloat {
        recomputeSize()
        return cachedSize.height
    }

    // MARK: - Private Layout & Pure CoreAnimation Transitions

    private var outerPad: CGFloat {
        switch style {
        case .accentPill: 3.0
        case .glassPill: 3.0 * uiScale
        }
    }

    private var segGap: CGFloat {
        switch style {
        case .accentPill: 0
        case .glassPill: 2.0 * uiScale
        }
    }

    private var padH: CGFloat {
        switch style {
        case .accentPill: 13.0
        case .glassPill: 14.0 * uiScale
        }
    }

    private var fontSize: CGFloat {
        switch style {
        case .accentPill: 12.0
        case .glassPill: 12.5 * uiScale
        }
    }

    private var barHeight: CGFloat {
        switch style {
        case .accentPill: 30
        case .glassPill: (34 * uiScale).rounded()
        }
    }

    private func rebuildSubviews() {
        for f in labelFields { f.removeFromSuperview() }
        labelFields.removeAll()
        for d in dividerLayers { d.removeFromSuperlayer() }
        dividerLayers.removeAll()

        for (idx, title) in labels.enumerated() {
            let tf = NSTextField(labelWithString: title)
            tf.wantsLayer = true
            tf.isEditable = false
            tf.isSelectable = false
            tf.isBezeled = false
            tf.drawsBackground = false
            tf.alignment = .center
            tf.lineBreakMode = .byClipping
            tf.usesSingleLineMode = true
            contentView.addSubview(tf)
            labelFields.append(tf)

            if style == .accentPill && idx < labels.count - 1 {
                let div = CALayer()
                contentView.layer?.addSublayer(div)
                dividerLayers.append(div)
            }
        }
        didPlacePillOnce = false
    }

    private func recomputeSize() {
        let pad = outerPad
        let gap = segGap
        let h = barHeight
        var totalW: CGFloat = pad * 2
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        for (i, title) in labels.enumerated() {
            let textW = ceil((title as NSString).size(withAttributes: [.font: font]).width)
            totalW += textW + padH * 2
            if i < labels.count - 1 { totalW += gap }
        }
        cachedSize = NSSize(width: ceil(totalW), height: h)
    }

    private func computeSegmentFrames(in bounds: NSRect) -> [CGRect] {
        guard !labels.isEmpty, bounds.width > 1 else { return [] }
        let pad = outerPad
        let gap = segGap
        let pillH = max(12, bounds.height - pad * 2)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let rawWidths = labels.map { title -> CGFloat in
            ceil((title as NSString).size(withAttributes: [.font: font]).width) + padH * 2
        }
        let naturalTotal = rawWidths.reduce(0, +) + gap * CGFloat(max(0, labels.count - 1))
        let avail = max(1, bounds.width - pad * 2 - gap * CGFloat(max(0, labels.count - 1)))
        let scaleFactor = naturalTotal > 0 ? (avail / rawWidths.reduce(0, +)) : 1.0

        var frames: [CGRect] = []
        var x = pad
        for (i, rw) in rawWidths.enumerated() {
            let w = (i == rawWidths.count - 1) ? max(8, bounds.width - pad - x) : (rw * scaleFactor).rounded()
            frames.append(CGRect(x: x, y: pad, width: w, height: pillH))
            x += w + gap
        }
        return frames
    }

    override func layout() {
        super.layout()
        guard bounds.width > 4, bounds.height > 4 else { return }

        let radius = bounds.height * 0.5
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgView.frame = bounds
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let glass = bgView as? NSGlassEffectView {
            glass.cornerRadius = radius
        } else {
            bgView.layer?.cornerRadius = radius
            bgView.layer?.cornerCurve = .continuous
        }
        contentView.frame = bounds

        segmentFrames = computeSegmentFrames(in: bounds)
        for i in 0 ..< min(labelFields.count, segmentFrames.count) {
            let f = segmentFrames[i]
            let tf = labelFields[i]
            let textH = ceil(tf.font?.boundingRectForFont.height ?? (fontSize + 3))
            tf.frame = NSRect(x: f.minX, y: f.midY - textH * 0.5, width: f.width, height: textH)
        }
        for i in 0 ..< min(dividerLayers.count, max(0, segmentFrames.count - 1)) {
            let f = segmentFrames[i]
            dividerLayers[i].frame = CGRect(x: f.maxX, y: bounds.midY - 6.5, width: 0.5, height: 13)
        }

        if let hi = hoveredIndex, segmentFrames.indices.contains(hi), hi != selectedIndex {
            hoverPillLayer.frame = segmentFrames[hi]
            hoverPillLayer.cornerRadius = segmentFrames[hi].height * 0.5
        }
        if segmentFrames.indices.contains(selectedIndex) {
            let sf = segmentFrames[selectedIndex]
            activePillLayer.cornerRadius = sf.height * 0.5
            if !didPlacePillOnce {
                activePillLayer.frame = sf
                didPlacePillOnce = true
            } else if activePillLayer.animation(forKey: "pillPos") == nil {
                activePillLayer.frame = sf
            }
        }
        CATransaction.commit()
    }

    private func segmentIndex(at pt: NSPoint) -> Int? {
        for (idx, frame) in segmentFrames.enumerated() where frame.contains(pt) {
            return idx
        }
        return nil
    }

    private func updateHover(at pt: NSPoint) {
        let hit = segmentIndex(at: pt)
        let target = (hit == selectedIndex) ? nil : hit
        setHoveredIndex(target)
    }

    private func setHoveredIndex(_ next: Int?) {
        guard next != hoveredIndex else { return }
        hoveredIndex = next

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let next, segmentFrames.indices.contains(next) {
            let hf = segmentFrames[next]
            hoverPillLayer.frame = hf
            hoverPillLayer.cornerRadius = hf.height * 0.5
        }
        CATransaction.commit()

        let prevOp = hoverPillLayer.presentation()?.opacity ?? hoverPillLayer.opacity
        let targetOp: Float = (next != nil) ? 1.0 : 0.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverPillLayer.opacity = targetOp
        CATransaction.commit()
        let opAnim = CABasicAnimation(keyPath: "opacity")
        opAnim.fromValue = prevOp
        opAnim.toValue = targetOp
        opAnim.duration = next != nil ? 0.14 : 0.16
        opAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        hoverPillLayer.add(opAnim, forKey: "hoverOpacity")

        updateAppearanceColors(animated: true)
    }

    private func animatePill(to index: Int, animated: Bool) {
        guard segmentFrames.indices.contains(index) else { return }
        let target = segmentFrames[index]
        let targetPos = CGPoint(x: target.midX, y: target.midY)
        let targetBounds = CGRect(x: 0, y: 0, width: target.width, height: target.height)
        let targetRadius = target.height * 0.5

        if !animated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            activePillLayer.position = targetPos
            activePillLayer.bounds = targetBounds
            activePillLayer.cornerRadius = targetRadius
            CATransaction.commit()
            return
        }

        let fromPos = activePillLayer.presentation()?.position ?? activePillLayer.position
        let fromBounds = activePillLayer.presentation()?.bounds ?? activePillLayer.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activePillLayer.position = targetPos
        activePillLayer.bounds = targetBounds
        activePillLayer.cornerRadius = targetRadius
        CATransaction.commit()

        let posAnim = CASpringAnimation(keyPath: "position")
        posAnim.fromValue = fromPos
        posAnim.toValue = targetPos
        posAnim.mass = 1.0
        posAnim.stiffness = MotionTokens.pillSpec.stiffness
        posAnim.damping = MotionTokens.pillSpec.damping
        posAnim.duration = posAnim.settlingDuration
        activePillLayer.add(posAnim, forKey: "pillPos")

        let sizeAnim = CASpringAnimation(keyPath: "bounds")
        sizeAnim.fromValue = fromBounds
        sizeAnim.toValue = targetBounds
        sizeAnim.mass = 1.0
        sizeAnim.stiffness = MotionTokens.pillSpec.stiffness
        sizeAnim.damping = MotionTokens.pillSpec.damping
        sizeAnim.duration = sizeAnim.settlingDuration
        activePillLayer.add(sizeAnim, forKey: "pillSize")
    }

    private func updateAppearanceColors(animated: Bool) {
        let colorScheme: ColorScheme = isDarkMode ? .dark : .light
        let accentOption = AccentColorState.shared.option
        let accentNS = NSColor(accentOption.resolvedColor(for: colorScheme))
        let activeFG = NSColor(accentOption.contrastingForeground(for: colorScheme))

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(animated ? 0.18 : 0)
        switch style {
        case .accentPill:
            activePillLayer.backgroundColor = accentNS.cgColor
            activePillLayer.shadowColor = NSColor.black.cgColor
            activePillLayer.shadowOpacity = isDarkMode ? 0.24 : 0.14
            hoverPillLayer.backgroundColor = (isDarkMode ? NSColor.white : NSColor.black)
                .withAlphaComponent(isDarkMode ? 0.10 : 0.06).cgColor
        case .glassPill:
            if isDarkMode {
                activePillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
                activePillLayer.shadowOpacity = 0
                activePillLayer.borderWidth = 0
                hoverPillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            } else {
                // macOS Light Mode guideline: elevated white thumb inside a soft neutral glass track.
                activePillLayer.backgroundColor = NSColor.white.cgColor
                activePillLayer.borderColor = NSColor.black.withAlphaComponent(0.07).cgColor
                activePillLayer.borderWidth = 0.5
                activePillLayer.shadowColor = NSColor.black.cgColor
                activePillLayer.shadowOpacity = 0.12
                activePillLayer.shadowRadius = 2.5
                activePillLayer.shadowOffset = CGSize(width: 0, height: -1)
                hoverPillLayer.backgroundColor = NSColor.black.withAlphaComponent(0.05).cgColor
            }
        }
        if style == .glassPill, #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let glass = bgView as? NSGlassEffectView {
            glass.tintColor = isDarkMode ? nil : NSColor.black.withAlphaComponent(0.045)
        }
        for i in 0 ..< dividerLayers.count {
            let showSep = (i != selectedIndex && i + 1 != selectedIndex)
            dividerLayers[i].backgroundColor = (isDarkMode ? NSColor.white : NSColor.black)
                .withAlphaComponent(showSep ? (isDarkMode ? 0.16 : 0.12) : 0.0).cgColor
        }
        CATransaction.commit()

        for (i, tf) in labelFields.enumerated() {
            let isSelected = (i == selectedIndex)
            let isHovered = (i == hoveredIndex)
            let targetColor: NSColor
            switch style {
            case .accentPill:
                targetColor = isSelected
                    ? activeFG
                    : (isDarkMode ? NSColor.white : NSColor.black).withAlphaComponent(isHovered ? 0.94 : 0.72)
            case .glassPill:
                if isDarkMode {
                    targetColor = NSColor.white.withAlphaComponent(isSelected ? 0.98 : (isHovered ? 0.94 : 0.68))
                } else {
                    targetColor = isSelected
                        ? NSColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
                        : NSColor(red: 0.33, green: 0.33, blue: 0.36, alpha: isHovered ? 1.0 : 0.95)
                }
            }
            let targetFont = NSFont.systemFont(ofSize: fontSize, weight: isSelected ? .semibold : .medium)
            if animated, let l = tf.layer {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.16
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                l.add(fade, forKey: "segLabelFade")
            }
            tf.font = targetFont
            tf.textColor = targetColor
        }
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
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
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
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, blurEffectView is NSGlassEffectView {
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
            posAnim.mass = 1.0; posAnim.stiffness = MotionTokens.pillSpec.stiffness; posAnim.damping = MotionTokens.pillSpec.damping
            posAnim.fromValue = NSValue(point: CGPoint(x: oldFrame.midX, y: oldFrame.midY))
            posAnim.toValue = NSValue(point: CGPoint(x: targetFrame.midX, y: targetFrame.midY))
            posAnim.duration = posAnim.settlingDuration

            let sizeAnim = CASpringAnimation(keyPath: "bounds")
            sizeAnim.mass = 1.0; sizeAnim.stiffness = MotionTokens.pillSpec.stiffness; sizeAnim.damping = MotionTokens.pillSpec.damping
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

extension CALayer {
    /// Shared SF-Symbol-matched heart bounce for AppKit controls (Now Playing bar + TrackTable rows).
    /// Respects Reduce Motion and bounces around `center` (pass `nil` when `anchorPoint` is `(0.5, 0.5)`).
    func glidifyAddFavoriteBounce(isFavorited: Bool, baseScale: CGFloat = 1.0, center: CGPoint? = nil) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        removeAnimation(forKey: "glidifyHeartBounce")
        let keyframe = CAKeyframeAnimation(keyPath: "transform")
        let factors: [CGFloat] = isFavorited ? [0.84, 1.24, 0.96, 1.03, 1.0] : [1.0, 0.82, 1.02, 1.0]
        keyframe.values = factors.map { factor in
            let s = baseScale * factor
            if let center {
                var t = CATransform3DIdentity
                t = CATransform3DTranslate(t, center.x, center.y, 0)
                t = CATransform3DScale(t, s, s, 1)
                t = CATransform3DTranslate(t, -center.x, -center.y, 0)
                return t
            }
            return CATransform3DMakeScale(s, s, 1)
        }
        if isFavorited {
            keyframe.keyTimes = [0.0, 0.30, 0.58, 0.80, 1.0]
            keyframe.duration = 0.38
            keyframe.timingFunctions = [
                CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0),
                CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0),
                CAMediaTimingFunction(name: .easeInEaseOut),
                CAMediaTimingFunction(name: .easeOut),
            ]
        } else {
            keyframe.keyTimes = [0.0, 0.32, 0.72, 1.0]
            keyframe.duration = 0.28
            keyframe.timingFunctions = [
                CAMediaTimingFunction(name: .easeIn),
                CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0),
                CAMediaTimingFunction(name: .easeOut),
            ]
        }
        add(keyframe, forKey: "glidifyHeartBounce")
    }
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
    tableView.draggingDestinationFeedbackStyle = .none
    tableView.wantsLayer = true
    tableView.layer?.masksToBounds = true
    tableView.registerForDraggedTypes([.glidifyTracks, .string])
    tableView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)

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
        var metadataIsLoading = false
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
        var libraryEnabled = true
        var libraryTitle = ""
        var librarySymbol = "plus"
        var showAddTracksButton = false
        var addTracksEnabled = true
        var addTracksTitle = ""
        let scale: CGFloat
        let accentColor: NSColor
        let accentForeground: NSColor
        let isDark: Bool
    }

    private let artShadowView = NSView()
    private let artView = AppKitAspectFillImageView()
    private let artHoverOverlay = NSView()
    private let artHoverIcon = NSImageView()
    private let artClickOverlay = ArtworkClickView()
    private var artTrackingArea: NSTrackingArea?
    private var isArtworkHovered = false
    private let kindLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let descriptionLabel = NSTextField(wrappingLabelWithString: "")
    private let artistButton = NSButton()
    private let metadataLabel = NSTextField(labelWithString: "")
    private let metadataSkeletonView = NSView()
    private let playButton = AppKitCapsuleButton()
    private let shuffleButton = AppKitCapsuleButton()
    private let libraryButton = AppKitCapsuleButton()
    private let addTracksButton = AppKitCapsuleButton()

    private var currentLinkId: String?
    private var currentArtworkKey: String?
    private var artworkTask: Task<Void, Never>?
    private var uiScale: CGFloat = 1.0
    private var isCircular = false
    private var hasDescription = false
    private var hasLeadingLink = false
    private var hasMetadata = false
    private var metadataIsLoading = false
    private var metadataFadeGen: UInt64 = 0
    private var cachedArtistTextWidth: CGFloat = 0

    var onPlay: (() -> Void)?
    var onShuffle: (() -> Void)?
    var onToggleLibrary: (() -> Void)?
    var onAddTracks: (() -> Void)?
    var onLeadingLinkClick: ((String) -> Void)?
    var artworkImage: NSImage? { artView.image }
    var artworkAnchorView: NSView { artShadowView }
    var artworkTooltip: String? {
        didSet {
            artClickOverlay.toolTip = onArtworkClick == nil ? nil : artworkTooltip
        }
    }
    var onArtworkClick: (() -> Void)? {
        didSet {
            artClickOverlay.isHidden = (onArtworkClick == nil)
            artClickOverlay.toolTip = onArtworkClick == nil ? nil : artworkTooltip
            artClickOverlay.onClick = onArtworkClick
            if onArtworkClick == nil {
                setArtworkHovered(false, animated: false)
            }
        }
    }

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
        artHoverOverlay.wantsLayer = true
        artHoverOverlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.36).cgColor
        artHoverOverlay.layer?.cornerRadius = 10
        artHoverOverlay.layer?.cornerCurve = .continuous
        artHoverOverlay.layer?.masksToBounds = true
        artHoverOverlay.alphaValue = 0
        artHoverIcon.imageScaling = .scaleProportionallyDown
        artHoverIcon.contentTintColor = NSColor.white.withAlphaComponent(0.95)
        artHoverIcon.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        artHoverOverlay.addSubview(artHoverIcon)
        artShadowView.addSubview(artHoverOverlay)
        artClickOverlay.isHidden = true
        artShadowView.addSubview(artClickOverlay)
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
        metadataLabel.wantsLayer = true

        metadataSkeletonView.wantsLayer = true
        metadataSkeletonView.layer?.cornerRadius = 5
        metadataSkeletonView.layer?.cornerCurve = .continuous
        metadataSkeletonView.isHidden = true

        addSubview(kindLabel)
        addSubview(titleLabel)
        addSubview(descriptionLabel)
        addSubview(metadataLabel)
        addSubview(metadataSkeletonView)

        playButton.target = self
        playButton.action = #selector(handlePlay)
        shuffleButton.target = self
        shuffleButton.action = #selector(handleShuffle)
        libraryButton.target = self
        libraryButton.action = #selector(handleLibrary)
        addTracksButton.target = self
        addTracksButton.action = #selector(handleAddTracks)

        addSubview(playButton)
        addSubview(shuffleButton)
        addSubview(libraryButton)
        addSubview(addTracksButton)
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
        artHoverOverlay.layer?.cornerCurve = config.circularArtwork ? .circular : .continuous
        artHoverOverlay.layer?.cornerRadius = cornerRadius

        let secondary = (config.isDark ? NSColor.white : NSColor.black).withAlphaComponent(config.isDark ? 0.62 : 0.58)
        kindLabel.font = .systemFont(ofSize: 11 * s, weight: .semibold)
        kindLabel.textColor = secondary
        LowercaseUI.setText(kindLabel, config.kind)

        titleLabel.font = .systemFont(ofSize: (30 * s).rounded(), weight: .bold)
        LowercaseUI.setText(titleLabel, config.title)

        let desc = config.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasDescription = !desc.isEmpty
        descriptionLabel.isHidden = !hasDescription
        if hasDescription {
            descriptionLabel.font = .systemFont(ofSize: 13 * s, weight: .regular)
            descriptionLabel.textColor = secondary
            LowercaseUI.setText(descriptionLabel, desc)
        }

        if let linkTitle = config.leadingLinkTitle, !linkTitle.isEmpty {
            hasLeadingLink = true
            artistButton.isHidden = false
            let font = NSFont.systemFont(ofSize: 13 * s, weight: .semibold)
            let artistColor = NSColor.labelColor.withAlphaComponent(0.88)
            LowercaseUI.setAttributedTitle(
                artistButton,
                NSAttributedString(
                    string: linkTitle,
                    attributes: [.font: font, .foregroundColor: artistColor],
                ),
            )
            artistButton.isEnabled = config.leadingLinkId != nil
            cachedArtistTextWidth = ceil((LowercaseUI.text(linkTitle) as NSString).size(withAttributes: [.font: font]).width) + 2
        } else {
            hasLeadingLink = false
            artistButton.isHidden = true
            cachedArtistTextWidth = 0
        }

        let meta = config.metadata ?? ""
        let wasMetaLoading = metadataIsLoading
        metadataIsLoading = config.metadataIsLoading
        hasMetadata = !meta.isEmpty && !metadataIsLoading
        let bone = (config.isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.085).cgColor
        metadataSkeletonView.layer?.backgroundColor = bone
        metadataSkeletonView.layer?.cornerRadius = 5 * s

        if metadataIsLoading {
            metadataFadeGen &+= 1
            metadataLabel.layer?.removeAnimation(forKey: "metaFade")
            metadataSkeletonView.layer?.removeAnimation(forKey: "metaFade")
            metadataLabel.isHidden = true
            metadataLabel.alphaValue = 1
            metadataLabel.layer?.opacity = 1
            metadataSkeletonView.isHidden = false
            metadataSkeletonView.alphaValue = 1
            metadataSkeletonView.layer?.opacity = 1
            syncAppKitShimmer(on: metadataSkeletonView)
        } else {
            if hasMetadata {
                metadataLabel.font = .systemFont(ofSize: 13 * s, weight: .regular)
                metadataLabel.textColor = secondary
                LowercaseUI.setText(metadataLabel, meta)
            }
            if wasMetaLoading && hasMetadata && window != nil && !isEffectivelyHidden {
                metadataFadeGen &+= 1
                let gen = metadataFadeGen
                metadataSkeletonView.layer?.removeAnimation(forKey: "shimmer")
                metadataSkeletonView.layer?.removeAnimation(forKey: "metaFade")
                metadataLabel.layer?.removeAnimation(forKey: "metaFade")
                let skelStart: Float = metadataSkeletonView.isHidden ? 0 : (metadataSkeletonView.layer?.presentation()?.opacity ?? 1)
                metadataLabel.isHidden = false
                metadataSkeletonView.isHidden = false
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                metadataLabel.alphaValue = 1
                metadataLabel.layer?.opacity = 1
                metadataSkeletonView.alphaValue = 0
                metadataSkeletonView.layer?.opacity = 0
                let inAnim = CABasicAnimation(keyPath: "opacity")
                inAnim.fromValue = Float(0)
                inAnim.toValue = Float(1)
                inAnim.duration = 0.22
                inAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                metadataLabel.layer?.add(inAnim, forKey: "metaFade")
                let outAnim = CABasicAnimation(keyPath: "opacity")
                outAnim.fromValue = skelStart
                outAnim.toValue = Float(0)
                outAnim.duration = 0.22
                outAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                metadataSkeletonView.layer?.add(outAnim, forKey: "metaFade")
                CATransaction.commit()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self, self.metadataFadeGen == gen else { return }
                    self.metadataSkeletonView.isHidden = true
                    self.metadataSkeletonView.alphaValue = 1
                    self.metadataSkeletonView.layer?.opacity = 1
                }
            } else {
                metadataFadeGen &+= 1
                metadataLabel.layer?.removeAnimation(forKey: "metaFade")
                metadataSkeletonView.layer?.removeAnimation(forKey: "metaFade")
                metadataSkeletonView.layer?.removeAnimation(forKey: "shimmer")
                metadataSkeletonView.isHidden = true
                metadataLabel.isHidden = !hasMetadata
                metadataLabel.alphaValue = 1
                metadataLabel.layer?.opacity = 1
            }
        }

        let hoverWash = (config.isDark ? NSColor.white : NSColor.black).withAlphaComponent(config.isDark ? 0.08 : 0.06)
        let playWash = config.isDark
            ? NSColor.white.withAlphaComponent(0.16)
            : NSColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1.0)
        let playHoverWash = config.isDark
            ? NSColor.white.withAlphaComponent(0.24)
            : NSColor(red: 0.17, green: 0.17, blue: 0.20, alpha: 1.0)
        let playFG: NSColor = config.isDark ? .labelColor : .white

        playButton.isHidden = !config.showPlay
        if config.showPlay {
            playButton.configure(
                title: String(localized: "detail.play"),
                symbol: "play.fill",
                fill: playWash,
                hoverFill: playHoverWash,
                foreground: playFG,
                border: .clear,
                isDark: config.isDark,
                scale: s,
            )
            playButton.isEnabled = config.playEnabled
            playButton.alphaValue = config.playEnabled ? 1.0 : 0.45
        }

        shuffleButton.isHidden = !config.showShuffle
        if config.showShuffle {
            shuffleButton.configure(
                title: String(localized: "detail.shuffle"),
                symbol: "shuffle",
                fill: .clear,
                hoverFill: hoverWash,
                foreground: .labelColor,
                border: .clear,
                isDark: config.isDark,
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
                fill: .clear,
                hoverFill: hoverWash,
                foreground: .labelColor,
                border: .clear,
                isDark: config.isDark,
                scale: s,
            )
            libraryButton.isEnabled = config.libraryEnabled
            libraryButton.alphaValue = config.libraryEnabled ? 1.0 : 0.45
        }

        addTracksButton.isHidden = !config.showAddTracksButton
        if config.showAddTracksButton {
            addTracksButton.configure(
                title: config.addTracksTitle,
                symbol: "plus",
                fill: .clear,
                hoverFill: hoverWash,
                foreground: .labelColor,
                border: .clear,
                isDark: config.isDark,
                scale: s,
            )
            addTracksButton.isEnabled = config.addTracksEnabled
            addTracksButton.alphaValue = config.addTracksEnabled ? 1.0 : 0.45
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
        artHoverOverlay.frame = artShadowView.bounds
        let iconSz: CGFloat = 28 * s
        artHoverIcon.frame = NSRect(x: (artSize - iconSz) * 0.5, y: (artSize - iconSz) * 0.5, width: iconSz, height: iconSz)
        artClickOverlay.frame = artShadowView.bounds
        if artTrackingArea?.rect != artShadowView.frame {
            updateTrackingAreas()
        }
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
            bx += w + 8 * s
        }
        if !addTracksButton.isHidden {
            let w = addTracksButton.preferredWidth()
            addTracksButton.frame = NSRect(x: bx, y: btnY, width: w, height: btnH)
        }

        var bottomY = btnY - 12 * s
        let showMetaSkeleton = metadataIsLoading || !metadataSkeletonView.isHidden
        if hasLeadingLink || hasMetadata || showMetaSkeleton {
            let metaH = max(16, ceil(metadataLabel.font?.boundingRectForFont.height ?? 16))
            let metaY = bottomY - metaH
            let skelH = (12 * s).rounded()
            let skelY = metaY + (metaH - skelH) * 0.5
            if hasLeadingLink {
                let artistW = min(maxTextW * 0.65, cachedArtistTextWidth)
                artistButton.frame = NSRect(x: textX, y: metaY, width: artistW, height: metaH)
                let metaX = textX + artistW + 4 * s
                let metaW = max(20, maxTextW - artistW - 4 * s)
                if hasMetadata {
                    metadataLabel.lineBreakMode = .byTruncatingTail
                    metadataLabel.cell?.truncatesLastVisibleLine = true
                    metadataLabel.frame = NSRect(x: metaX, y: metaY, width: metaW, height: metaH)
                }
                if showMetaSkeleton {
                    metadataSkeletonView.frame = NSRect(x: metaX + 4 * s, y: skelY, width: min(max(20, metaW - 4 * s), 124 * s), height: skelH)
                }
            } else {
                if hasMetadata {
                    metadataLabel.lineBreakMode = .byTruncatingTail
                    metadataLabel.cell?.truncatesLastVisibleLine = true
                    metadataLabel.frame = NSRect(x: textX, y: metaY, width: maxTextW, height: metaH)
                }
                if showMetaSkeleton {
                    metadataSkeletonView.frame = NSRect(x: textX, y: skelY, width: min(maxTextW, 184 * s), height: skelH)
                }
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
    @objc private func handleAddTracks() {
        addTracksButton.resetHover()
        onAddTracks?()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let artTrackingArea { removeTrackingArea(artTrackingArea) }
        let area = NSTrackingArea(
            rect: artShadowView.frame,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .cursorUpdate],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        artTrackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        if onArtworkClick != nil {
            setArtworkHovered(true, animated: true)
        }
    }

    override func mouseExited(with _: NSEvent) {
        setArtworkHovered(false, animated: true)
    }

    override func cursorUpdate(with _: NSEvent) {
        if onArtworkClick != nil {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func setArtworkHovered(_ hovered: Bool, animated: Bool) {
        guard isArtworkHovered != hovered else { return }
        isArtworkHovered = hovered
        let alpha: CGFloat = hovered ? 1.0 : 0.0
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                artHoverOverlay.animator().alphaValue = alpha
            }
        } else {
            artHoverOverlay.alphaValue = alpha
        }
    }
    @objc private func handleLinkClick() {
        if let id = currentLinkId { onLeadingLinkClick?(id) }
    }
}

private final class ArtworkClickView: NSView {
    var onClick: (() -> Void)?
    private var isPressed = false

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        if onClick != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseDown(with _: NSEvent) {
        guard onClick != nil else { return }
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if wasPressed, inside {
            onClick?()
        }
    }
}

// MARK: - Capsule Button

@MainActor
final class AppKitCapsuleButton: NSButton {
    private let glassView: NSView
    private let washView = NSView()
    private let iconView = NSImageView()
    private let labelView = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var cachedWidth: CGFloat = 80
    private var cachedIconSize: NSSize = NSSize(width: 12, height: 12)
    private var cachedTextSize: NSSize = .zero
    private var uiScale: CGFloat = 1.0
    private var baseFillColor: CGColor = NSColor.clear.cgColor
    private var hoverFillColor: CGColor = NSColor.clear.cgColor
    private var isHovered = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = 15
            glass.wantsLayer = true
            glassView = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.cornerRadius = 15
            vev.layer?.cornerCurve = .continuous
            vev.layer?.masksToBounds = true
            glassView = vev
        }

        super.init(frame: frameRect)
        isBordered = false
        title = ""
        image = nil
        refusesFirstResponder = true
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        addSubview(glassView)

        washView.wantsLayer = true
        washView.layer?.backgroundColor = NSColor.clear.cgColor
        washView.layer?.cornerRadius = 15
        washView.layer?.cornerCurve = .continuous
        washView.layer?.masksToBounds = true
        addSubview(washView)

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

    func configure(
        title: String,
        symbol: String,
        fill: NSColor,
        hoverFill: NSColor? = nil,
        foreground: NSColor,
        border: NSColor,
        isDark: Bool = true,
        scale s: CGFloat,
    ) {
        uiScale = s
        let baseFill = fill.usingColorSpace(.sRGB) ?? fill
        let activeHover = (hoverFill ?? fill).usingColorSpace(.sRGB) ?? (hoverFill ?? fill)
        let baseBorder = border.usingColorSpace(.sRGB) ?? border
        baseFillColor = baseFill.cgColor
        hoverFillColor = activeHover.cgColor

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        }
        washView.layer?.backgroundColor = isHovered ? hoverFillColor : baseFillColor
        washView.layer?.borderColor = baseBorder.cgColor
        washView.layer?.borderWidth = baseBorder.alphaComponent > 0 ? 0.75 : 0
        let radius = (15 * s).rounded()
        washView.layer?.cornerRadius = radius
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.cornerRadius = radius
        } else {
            glassView.layer?.cornerRadius = radius
        }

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
        LowercaseUI.setText(labelView, title)
        let textFit = (LowercaseUI.text(title) as NSString).size(withAttributes: [.font: font])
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
        let radius = bounds.height * 0.5
        glassView.frame = bounds
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.cornerRadius = radius
        } else {
            glassView.layer?.cornerRadius = radius
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        washView.frame = bounds
        washView.layer?.cornerRadius = radius
        CATransaction.commit()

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
        isHovered = true
        updateWash(animated: true)
        animateScale(to: 1.04)
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        updateWash(animated: true)
        animateScale(to: 1.0)
    }

    func resetHover() {
        isHovered = false
        updateWash(animated: true)
        animateScale(to: 1.0)
    }

    private func updateWash(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(animated ? 0.16 : 0)
        washView.layer?.backgroundColor = isHovered ? hoverFillColor : baseFillColor
        CATransaction.commit()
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
        LowercaseUI.setText(label, title)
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
        LowercaseUI.setText(titleLabel, title)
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
        LowercaseUI.setText(titleLabel, title)
        needsLayout = true
    }

    var currentTrailingView: NSView? { trailingView }

    func setTrailing(_ view: NSView?) {
        if trailingView !== view {
            trailingView = view
        }
        if let view, view.superview !== self {
            addSubview(view)
        }
        needsLayout = true
    }

    func preferredHeight(scale s: CGFloat) -> CGFloat {
        (24 * s) + ceil(titleLabel.font?.boundingRectForFont.height ?? 26) + (10 * s)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1 else { return }
        let s = uiScale
        let padX = 28 * s
        let topPad = 24 * s
        let botPad = 10 * s
        let contentH = max(20, bounds.height - topPad - botPad)
        let titleH = max(18, ceil(titleLabel.font?.boundingRectForFont.height ?? 24))
        var maxTitleW = max(24, bounds.width - padX * 2)

        if let trailing = trailingView, trailing.superview === self, !trailing.isHidden {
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

// MARK: - Pure-AppKit Shimmer Skeletons (Header, Track Table, Card Grid)

@MainActor
private func syncAppKitShimmer(on view: NSView) {
    guard !view.isHidden, view.window != nil else {
        view.layer?.removeAnimation(forKey: "shimmer")
        return
    }
    guard view.layer?.animation(forKey: "shimmer") == nil else { return }
    let pulse = CABasicAnimation(keyPath: "opacity")
    pulse.fromValue = 1.0
    pulse.toValue = 0.44
    pulse.duration = 0.92
    pulse.autoreverses = true
    pulse.repeatCount = .infinity
    pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    view.layer?.add(pulse, forKey: "shimmer")
}

@MainActor
final class AppKitDetailHeaderSkeletonView: NSView {
    private let artBone = CALayer()
    private let kindBone = CALayer()
    private let titleBone = CALayer()
    private let metaBone = CALayer()
    private let btn1Bone = CALayer()
    private let btn2Bone = CALayer()
    private let btn3Bone = CALayer()

    private var circularArtwork = false
    private var uiScale: CGFloat = 1.0
    private var lastIsHiddenState = true
    private var lastConfigKey = ""

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true

        for (b, r) in [(artBone, CGFloat(10)), (kindBone, 5), (titleBone, 8), (metaBone, 5), (btn1Bone, 16), (btn2Bone, 16), (btn3Bone, 16)] {
            b.cornerRadius = r
            b.cornerCurve = .continuous
            layer?.addSublayer(b)
        }
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isHidden: Bool {
        didSet {
            if isHidden != lastIsHiddenState {
                lastIsHiddenState = isHidden
                syncAppKitShimmer(on: self)
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAppKitShimmer(on: self)
    }

    func configure(circularArtwork: Bool, scale s: CGFloat, isDark: Bool) {
        let key = "\(circularArtwork)|\(Int((s * 100).rounded()))|\(isDark)"
        guard key != lastConfigKey else { return }
        lastConfigKey = key
        self.circularArtwork = circularArtwork
        self.uiScale = s
        let bone = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.085).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for b in [artBone, kindBone, titleBone, metaBone, btn1Bone, btn2Bone, btn3Bone] {
            b.backgroundColor = bone
        }
        artBone.cornerCurve = circularArtwork ? .circular : .continuous
        metaBone.isHidden = circularArtwork
        btn2Bone.isHidden = circularArtwork
        CATransaction.commit()
        syncAppKitShimmer(on: self)
        needsLayout = true
    }

    func preferredHeight(scale s: CGFloat) -> CGFloat {
        let artSize = (132 * s).rounded()
        return (16 * s) + artSize + (18 * s) + 10
    }

    override func layout() {
        super.layout()
        let s = uiScale
        let padX = 28 * s
        let topPad = 16 * s
        let artSize = (132 * s).rounded()
        let gap = 22 * s
        let tx = padX + artSize + gap
        let btnH = 32 * s
        let titleH = (30 * s).rounded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artBone.frame = CGRect(x: padX, y: topPad, width: artSize, height: artSize)
        artBone.cornerRadius = circularArtwork ? artSize * 0.5 : 10

        var stackH = 13 * s + 2 * s + titleH + 4 * s + 12 * s + btnH
        if !circularArtwork {
            stackH += 13 * s
        }
        var cy = topPad + max(0, artSize - stackH)
        let maxW = max(60, bounds.width - tx - padX)

        kindBone.frame = CGRect(x: tx, y: cy, width: min(maxW, 68 * s), height: 13 * s)
        cy += 13 * s + 2 * s
        titleBone.frame = CGRect(x: tx, y: cy, width: min(maxW, 245 * s), height: titleH)
        cy += titleH + 4 * s
        if !circularArtwork {
            metaBone.frame = CGRect(x: tx, y: cy, width: min(maxW, 230 * s), height: 13 * s)
            cy += 13 * s
        }
        cy += 12 * s

        var bx = tx
        btn1Bone.frame = CGRect(x: bx, y: cy, width: 82 * s, height: btnH)
        btn1Bone.cornerRadius = btnH * 0.5
        bx += 82 * s + 8 * s
        if !circularArtwork {
            btn2Bone.frame = CGRect(x: bx, y: cy, width: 96 * s, height: btnH)
            btn2Bone.cornerRadius = btnH * 0.5
            bx += 96 * s + 8 * s
        }
        btn3Bone.frame = CGRect(x: bx, y: cy, width: 104 * s, height: btnH)
        btn3Bone.cornerRadius = btnH * 0.5
        CATransaction.commit()
    }
}

@MainActor
final class AppKitTrackTableSkeletonView: NSView {
    private static let titleWidths: [CGFloat] = [175, 220, 155, 200, 140, 235, 165, 190, 150, 215, 180, 205]
    private static let artistWidths: [CGFloat] = [110, 138, 96, 124, 88, 144, 102, 118, 92, 130, 108, 126]
    private static let albumWidths: [CGFloat] = [130, 155, 112, 142, 120, 148, 106, 136]

    private struct RowBones {
        let container: CALayer
        let number: CALayer
        let art: CALayer
        let title: CALayer
        let artist: CALayer
        let album: CALayer
        let plays: CALayer
        let duration: CALayer
        let divider: CALayer
    }

    private let headerBar = CALayer()
    private let headerTitle = CALayer()
    private let headerAlbum = CALayer()
    private let headerPlays = CALayer()
    private let headerDuration = CALayer()
    private let headerDivider = CALayer()
    private var rows: [RowBones] = []

    private var rowCount = 12
    private var showArtwork = true
    private var showNumber = true
    private var showHeaderBar = true
    private var showAlbumColumn = false
    private var showPlaysColumn = false
    private var showDurationColumn = true
    private var uiScale: CGFloat = 1.0
    private var lastIsHiddenState = true
    private var lastConfigKey = ""

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true

        for b in [headerTitle, headerAlbum, headerPlays, headerDuration] {
            b.cornerRadius = 4
            b.cornerCurve = .continuous
            headerBar.addSublayer(b)
        }
        headerBar.addSublayer(headerDivider)
        layer?.addSublayer(headerBar)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isHidden: Bool {
        didSet {
            if isHidden != lastIsHiddenState {
                lastIsHiddenState = isHidden
                syncAppKitShimmer(on: self)
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAppKitShimmer(on: self)
    }

    func configure(
        rowCount: Int,
        showArtwork: Bool,
        showNumber: Bool = true,
        showHeaderBar: Bool = true,
        showAlbumColumn: Bool = false,
        showPlaysColumn: Bool = false,
        showDurationColumn: Bool = true,
        scale s: CGFloat,
        isDark: Bool,
    ) {
        let key = "\(rowCount)|\(showArtwork)|\(showNumber)|\(showHeaderBar)|\(showAlbumColumn)|\(showPlaysColumn)|\(showDurationColumn)|\(Int((s * 100).rounded()))|\(isDark)"
        guard key != lastConfigKey else { return }
        lastConfigKey = key
        self.rowCount = rowCount
        self.showArtwork = showArtwork
        self.showNumber = showNumber
        self.showHeaderBar = showHeaderBar
        self.showAlbumColumn = showAlbumColumn
        self.showPlaysColumn = showPlaysColumn
        self.showDurationColumn = showDurationColumn
        self.uiScale = s

        while rows.count < rowCount {
            let c = CALayer()
            let n = CALayer(); n.cornerRadius = 3; n.cornerCurve = .continuous
            let a = CALayer(); a.cornerRadius = 4; a.cornerCurve = .continuous
            let t = CALayer(); t.cornerRadius = 5; t.cornerCurve = .continuous
            let ar = CALayer(); ar.cornerRadius = 4; ar.cornerCurve = .continuous
            let al = CALayer(); al.cornerRadius = 4; al.cornerCurve = .continuous
            let pl = CALayer(); pl.cornerRadius = 4; pl.cornerCurve = .continuous
            let du = CALayer(); du.cornerRadius = 4; du.cornerCurve = .continuous
            let d = CALayer()
            for sub in [n, a, t, ar, al, pl, du, d] { c.addSublayer(sub) }
            layer?.addSublayer(c)
            rows.append(RowBones(container: c, number: n, art: a, title: t, artist: ar, album: al, plays: pl, duration: du, divider: d))
        }

        let bone = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.085).cgColor
        let div = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.08 : 0.07).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        headerBar.isHidden = !showHeaderBar
        for b in [headerTitle, headerAlbum, headerPlays, headerDuration] { b.backgroundColor = bone }
        headerAlbum.isHidden = !showAlbumColumn
        headerPlays.isHidden = !showPlaysColumn
        headerDuration.isHidden = !showDurationColumn
        headerDivider.backgroundColor = div

        for i in 0 ..< rows.count {
            let r = rows[i]
            r.container.isHidden = i >= rowCount
            r.container.opacity = Float(max(0.38, 1.0 - Double(i) * 0.045))
            r.number.backgroundColor = bone
            r.number.isHidden = !showNumber
            r.art.backgroundColor = bone
            r.art.isHidden = !showArtwork
            r.title.backgroundColor = bone
            r.artist.backgroundColor = bone
            r.album.backgroundColor = bone
            r.album.isHidden = !showAlbumColumn
            r.plays.backgroundColor = bone
            r.plays.isHidden = !showPlaysColumn
            r.duration.backgroundColor = bone
            r.duration.isHidden = !showDurationColumn
            r.divider.backgroundColor = div
        }
        CATransaction.commit()
        syncAppKitShimmer(on: self)
        needsLayout = true
    }

    func preferredHeight(scale s: CGFloat) -> CGFloat {
        let headerH = showHeaderBar ? ((28 * s).rounded() + 9) : 0
        let rowStride = (48 * s).rounded() + 2
        return headerH + CGFloat(rowCount) * rowStride
    }

    override func layout() {
        super.layout()
        guard bounds.width > 40 else { return }
        let s = uiScale
        let W = bounds.width
        let padX = 28 * s
        let rowStride = (48 * s).rounded() + 2
        let rowH = (48 * s).rounded()
        let artSide = (32 * s).rounded()
        let hair = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)

        let compact = W < 560 * s
        let effAlbum = showAlbumColumn && !compact
        let effPlays = showPlaysColumn && !compact
        let durW = showDurationColumn ? 42 * s : 0
        let playsW = effPlays ? 78 * s : 0
        let numW = showNumber ? 26 * s : 0

        let durX = W - padX - durW
        let playsX = durX - (showDurationColumn && effPlays ? 14 * s : 0) - playsW
        let rightLimit = effPlays ? (playsX - 14 * s) : (showDurationColumn ? (durX - 14 * s) : (W - padX))

        let titleStartX = padX + numW + (showNumber ? 8 * s : 0)
        let textStartX = titleStartX + (showArtwork ? (artSide + 10 * s) : 0)
        let availMiddle = max(80, rightLimit - textStartX)
        let albumW = effAlbum ? min(180 * s, availMiddle * 0.34) : 0
        let albumX = rightLimit - albumW
        let maxTextW = max(60, effAlbum ? (albumX - 16 * s - textStartX) : availMiddle)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var y: CGFloat = 0
        if showHeaderBar {
            let colH = (28 * s).rounded()
            headerBar.frame = CGRect(x: 0, y: 0, width: W, height: colH + 1)
            headerTitle.frame = CGRect(x: titleStartX, y: (colH - 10 * s) * 0.5, width: 44 * s, height: 10 * s)
            if effAlbum {
                headerAlbum.frame = CGRect(x: albumX, y: (colH - 10 * s) * 0.5, width: 44 * s, height: 10 * s)
            }
            headerAlbum.isHidden = !effAlbum
            if effPlays {
                headerPlays.frame = CGRect(x: playsX + playsW - 42 * s, y: (colH - 10 * s) * 0.5, width: 42 * s, height: 10 * s)
            }
            headerPlays.isHidden = !effPlays
            if showDurationColumn {
                headerDuration.frame = CGRect(x: durX + durW - 28 * s, y: (colH - 10 * s) * 0.5, width: 28 * s, height: 10 * s)
            }
            headerDivider.frame = CGRect(x: padX, y: colH, width: max(20, W - padX * 2), height: hair)
            y = colH + hair + 8
        }

        for i in 0 ..< min(rowCount, rows.count) {
            let r = rows[i]
            r.container.frame = CGRect(x: 0, y: y, width: W, height: rowStride)
            if showNumber {
                r.number.frame = CGRect(x: padX + 4 * s, y: (rowH - 11 * s) * 0.5, width: 16 * s, height: 11 * s)
            }
            if showArtwork {
                r.art.frame = CGRect(x: titleStartX, y: (rowH - artSide) * 0.5, width: artSide, height: artSide)
            }
            let tw = min(maxTextW, Self.titleWidths[i % Self.titleWidths.count] * s)
            let aw = min(maxTextW, Self.artistWidths[i % Self.artistWidths.count] * s)
            let top = (rowH - (12 * s + 5 * s + 10 * s)) * 0.5
            r.title.frame = CGRect(x: textStartX, y: top, width: tw, height: 12 * s)
            r.artist.frame = CGRect(x: textStartX, y: top + 17 * s, width: aw, height: 10 * s)
            r.album.isHidden = !effAlbum
            if effAlbum {
                let alw = min(albumW, Self.albumWidths[i % Self.albumWidths.count] * s)
                r.album.frame = CGRect(x: albumX, y: (rowH - 11 * s) * 0.5, width: alw, height: 11 * s)
            }
            r.plays.isHidden = !effPlays
            if effPlays {
                r.plays.frame = CGRect(x: playsX + playsW - 56 * s, y: (rowH - 11 * s) * 0.5, width: 56 * s, height: 11 * s)
            }
            if showDurationColumn {
                r.duration.frame = CGRect(x: durX + durW - 34 * s, y: (rowH - 11 * s) * 0.5, width: 34 * s, height: 11 * s)
            }
            r.divider.frame = CGRect(x: padX, y: rowH + 1, width: max(20, W - padX * 2), height: hair)
            y += rowStride
        }
        CATransaction.commit()
    }
}

@MainActor
final class AppKitCardGridSkeletonView: NSView {
    private struct CardBones {
        let container: CALayer
        let art: CALayer
        let title: CALayer
        let subtitle: CALayer
    }

    private var cards: [CardBones] = []
    private var count = 12
    private var uiScale: CGFloat = 1.0
    private var lastIsHiddenState = true
    private var lastConfigKey = ""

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
                syncAppKitShimmer(on: self)
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAppKitShimmer(on: self)
    }

    func configure(count: Int, scale s: CGFloat, isDark: Bool) {
        let key = "\(count)|\(Int((s * 100).rounded()))|\(isDark)"
        guard key != lastConfigKey else { return }
        lastConfigKey = key
        self.count = count
        self.uiScale = s
        while cards.count < count {
            let c = CALayer()
            let a = CALayer(); a.cornerRadius = 8; a.cornerCurve = .continuous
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
            cards[i].container.opacity = Float(max(0.42, 1.0 - Double(i) * 0.04))
            cards[i].art.backgroundColor = bone
            cards[i].title.backgroundColor = bone
            cards[i].subtitle.backgroundColor = bone
        }
        CATransaction.commit()
        syncAppKitShimmer(on: self)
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
        let textH = (16 * s).rounded() + 2 + (14 * s).rounded() + 4
        let cardH = cardW + 8 + textH
        return (cols, cardW, cardH, padX, padY, spacing)
    }

    func preferredHeight(width W: CGFloat, scale s: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        let m = gridMetrics(width: W, scale: s)
        let rows = Int(ceil(Double(count) / Double(m.cols)))
        return m.padY * 2 + CGFloat(rows) * m.cardH + CGFloat(max(0, rows - 1)) * m.spacing
    }

    override func layout() {
        super.layout()
        guard count > 0, bounds.width > 20 else { return }
        let s = uiScale
        let m = gridMetrics(width: bounds.width, scale: s)
        let totalRowW = CGFloat(m.cols) * m.cardW + CGFloat(max(0, m.cols - 1)) * m.spacing
        let extraGap = m.cols > 1 ? max(0, (bounds.width - m.padX * 2 - totalRowW) / CGFloat(m.cols - 1)) : 0
        let stepX = m.cardW + m.spacing + extraGap

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0 ..< min(count, cards.count) {
            let col = i % m.cols
            let row = i / m.cols
            let x = (m.padX + CGFloat(col) * stepX).rounded()
            let y = (m.padY + CGFloat(row) * (m.cardH + m.spacing)).rounded()
            let c = cards[i]
            c.container.frame = CGRect(x: x, y: y, width: m.cardW, height: m.cardH)
            c.art.frame = CGRect(x: 0, y: 0, width: m.cardW, height: m.cardW)
            c.title.frame = CGRect(x: 0, y: m.cardW + 8, width: m.cardW * 0.78, height: 13 * s)
            c.subtitle.frame = CGRect(x: 0, y: m.cardW + 8 + 13 * s + 5, width: m.cardW * 0.45, height: 10 * s)
        }
        CATransaction.commit()
    }
}

/// Shared native AppKit loading skeleton matching `AppKitAlbumPageView`, `AppKitPlaylistPageView`,
/// and `AppKitArtistPageView` pixel-for-pixel so handing off from `threeColHost` to the native
/// detail page never jumps height, row metrics, or discography column count.
@MainActor
final class AppKitThreeColSkeletonView: NSView {
    enum Mode: Equatable {
        case albums
        case playlists
        case artists
    }

    private let headerSkeleton = AppKitDetailHeaderSkeletonView()
    private let tableSkeleton = AppKitTrackTableSkeletonView()
    private let popularHeaderBone = CALayer()
    private let popularActionBone = CALayer()
    private let discographyHeaderBone = CALayer()
    private let discographyPickerBone = CALayer()
    private let cardGridSkeleton = AppKitCardGridSkeletonView()

    private var mode: Mode = .albums
    private var uiScale: CGFloat = 1.0
    private var isDark = true
    private var lastConfigKey = ""

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        headerSkeleton.isHidden = false
        tableSkeleton.isHidden = false
        cardGridSkeleton.isHidden = true
        addSubview(headerSkeleton)
        addSubview(tableSkeleton)
        addSubview(cardGridSkeleton)

        for (b, r) in [(popularHeaderBone, CGFloat(6)), (popularActionBone, 6), (discographyHeaderBone, 6), (discographyPickerBone, 12)] {
            b.cornerRadius = r
            b.cornerCurve = .continuous
            b.isHidden = true
            layer?.addSublayer(b)
        }
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncAppKitShimmer(on: self)
    }

    func configure(mode: Mode, scale s: CGFloat, isDark: Bool) {
        let key = "\(mode)|\(Int((s * 100).rounded()))|\(isDark)"
        guard key != lastConfigKey else { return }
        lastConfigKey = key
        self.mode = mode
        self.uiScale = s
        self.isDark = isDark

        let bone = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.085).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for b in [popularHeaderBone, popularActionBone, discographyHeaderBone, discographyPickerBone] {
            b.backgroundColor = bone
            b.isHidden = mode != .artists
        }
        CATransaction.commit()

        switch mode {
        case .albums:
            headerSkeleton.configure(circularArtwork: false, scale: s, isDark: isDark)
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
            cardGridSkeleton.isHidden = true
        case .playlists:
            headerSkeleton.configure(circularArtwork: false, scale: s, isDark: isDark)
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
            cardGridSkeleton.isHidden = true
        case .artists:
            headerSkeleton.configure(circularArtwork: true, scale: s, isDark: isDark)
            tableSkeleton.configure(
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
            cardGridSkeleton.isHidden = false
            cardGridSkeleton.configure(count: 12, scale: s, isDark: isDark)
        }
        syncAppKitShimmer(on: self)
        needsLayout = true
    }

    private func sectionHeaderHeight(scale s: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: (22 * s).rounded(), weight: .bold)
        return (24 * s) + ceil(font.boundingRectForFont.height) + (10 * s)
    }

    func preferredHeight(width W: CGFloat) -> CGFloat {
        let s = uiScale
        let headerH = headerSkeleton.preferredHeight(scale: s)
        let tableH = tableSkeleton.preferredHeight(scale: s)
        switch mode {
        case .albums, .playlists:
            return headerH + tableH + 8
        case .artists:
            let sh = sectionHeaderHeight(scale: s)
            let gridH = cardGridSkeleton.preferredHeight(width: max(120, W), scale: s)
            return headerH + sh + 4 + tableH + 4 + sh + gridH + 28
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 20 else { return }
        let W = bounds.width
        let s = uiScale
        let padX = 28 * s

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let headerH = headerSkeleton.preferredHeight(scale: s)
        headerSkeleton.frame = NSRect(x: 0, y: 0, width: W, height: headerH)
        var y = headerH

        if mode == .artists {
            let sh = sectionHeaderHeight(scale: s)
            let contentH = max(20, sh - 34 * s)
            popularHeaderBone.frame = CGRect(x: padX, y: y + 24 * s + (contentH - 22 * s) * 0.5, width: min(96 * s, W - padX * 2), height: 22 * s)
            popularActionBone.frame = CGRect(x: W - padX - 74 * s, y: y + 24 * s + (contentH - 14 * s) * 0.5, width: 74 * s, height: 14 * s)
            y += sh + 4
            let psh = tableSkeleton.preferredHeight(scale: s)
            tableSkeleton.frame = NSRect(x: 0, y: y, width: W, height: psh)
            y += psh + 4
            discographyHeaderBone.frame = CGRect(x: padX, y: y + 24 * s + (contentH - 22 * s) * 0.5, width: min(136 * s, W - padX * 2), height: 22 * s)
            discographyPickerBone.frame = CGRect(x: W - padX - 240 * s, y: y + 24 * s + (contentH - 28 * s) * 0.5, width: 240 * s, height: 28 * s)
            y += sh
            let gridH = cardGridSkeleton.preferredHeight(width: W, scale: s)
            cardGridSkeleton.frame = NSRect(x: 0, y: y, width: W, height: gridH)
        } else {
            let skelH = tableSkeleton.preferredHeight(scale: s)
            tableSkeleton.frame = NSRect(x: 0, y: y, width: W, height: skelH)
        }
        CATransaction.commit()
    }
}

struct AppKitThreeColSkeletonBridge: NSViewRepresentable {
    let mode: AppKitThreeColSkeletonView.Mode
    let scale: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context _: Context) -> AppKitThreeColSkeletonView {
        let view = AppKitThreeColSkeletonView()
        view.configure(mode: mode, scale: scale, isDark: colorScheme == .dark)
        return view
    }

    func updateNSView(_ nsView: AppKitThreeColSkeletonView, context _: Context) {
        nsView.configure(mode: mode, scale: scale, isDark: colorScheme == .dark)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AppKitThreeColSkeletonView, context _: Context) -> CGSize? {
        let w = max(120, proposal.width ?? nsView.bounds.width)
        nsView.configure(mode: mode, scale: scale, isDark: colorScheme == .dark)
        return CGSize(width: w, height: max(1, nsView.preferredHeight(width: w)))
    }
}

/// Manages smooth, cancellation-safe skeleton -> content crossfades on AppKit detail pages.
@MainActor
final class AppKitSkeletonCrossfader {
    private var fadingOut: [ObjectIdentifier: (token: UInt64, view: NSView)] = [:]
    private var nextToken: UInt64 = 0

    func isFadingOut(_ view: NSView) -> Bool {
        fadingOut[ObjectIdentifier(view)] != nil
    }

    func crossfade(from skeleton: NSView, to targets: [NSView], duration: CFTimeInterval = 0.26) {
        let id = ObjectIdentifier(skeleton)
        nextToken &+= 1
        let token = nextToken
        fadingOut[id] = (token, skeleton)

        if !skeleton.wantsLayer { skeleton.wantsLayer = true }
        skeleton.layer?.removeAnimation(forKey: "shimmer")
        skeleton.layer?.removeAnimation(forKey: "skelFade")
        let skelStart: Float = skeleton.isHidden ? 0 : (skeleton.layer?.presentation()?.opacity ?? skeleton.layer?.opacity ?? 1)
        skeleton.isHidden = false

        // Use explicit CABasicAnimation so enclosing CATransaction.setDisableActions(true)
        // during layout() never suppresses the crossfade into a 1-frame snap.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        skeleton.alphaValue = 0
        skeleton.layer?.opacity = 0
        let outAnim = CABasicAnimation(keyPath: "opacity")
        outAnim.fromValue = skelStart
        outAnim.toValue = Float(0)
        outAnim.duration = duration
        outAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        skeleton.layer?.add(outAnim, forKey: "skelFade")

        for target in targets {
            if !target.wantsLayer { target.wantsLayer = true }
            target.layer?.removeAnimation(forKey: "skelFade")
            target.alphaValue = 1
            target.layer?.opacity = 1
            let inAnim = CABasicAnimation(keyPath: "opacity")
            inAnim.fromValue = Float(0)
            inAnim.toValue = Float(1)
            inAnim.duration = duration
            inAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            target.layer?.add(inAnim, forKey: "skelFade")
        }
        CATransaction.commit()

        let settleMs = Int((duration + 0.05) * 1000)
        Task { @MainActor [weak self, weak skeleton] in
            try? await Task.sleep(for: .milliseconds(settleMs))
            guard let self else { return }
            guard self.fadingOut[id]?.token == token else { return }
            self.fadingOut.removeValue(forKey: id)
            if let skeleton {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                skeleton.isHidden = true
                skeleton.alphaValue = 1
                skeleton.layer?.opacity = 1
                CATransaction.commit()
            }
        }
    }

    func cancelAll(restoring views: [NSView]) {
        fadingOut.removeAll()
        nextToken &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for v in views {
            v.layer?.removeAnimation(forKey: "skelFade")
            v.alphaValue = 1
            v.layer?.opacity = 1
        }
        CATransaction.commit()
    }
}
