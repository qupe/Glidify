//
//  MenuBarPlayerController.swift
//  Glidify
//
//  Menu bar status item rendered from glidify-ribbon.svg (solid white) with a
//  transient artwork-gradient popover containing artwork, playback transport,
//  seek scrubbing, and live volume control.
//

import AppKit
import CoreImage
import SwiftUI

enum MenuBarPlayerLayoutMode: String, CaseIterable, Identifiable {
    case compact
    case expanded

    static let storageKey = "menuBarPlayerLayoutMode"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .compact: "Compact"
        case .expanded: "Large"
        }
    }

    static let bezelInset: CGFloat = 13

    var size: NSSize {
        switch self {
        case .compact: NSSize(width: 324, height: 166)
        case .expanded: NSSize(width: 324, height: 472)
        }
    }

    var popoverSize: NSSize {
        NSSize(
            width: size.width + Self.bezelInset * 2,
            height: size.height + Self.bezelInset * 2,
        )
    }
}

enum MenuBarPlayerBackdropStyle: String, CaseIterable, Identifiable {
    case tint
    case gradient
    case liquidGlass

    static let storageKey = "menuBarPlayerBackdropStyle"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gradient: "Gradient"
        case .liquidGlass: "Liquid Glass"
        case .tint: "Prism"
        }
    }
}

@MainActor
final class MenuBarPlayerController: NSObject, NSPopoverDelegate {
    static let shared = MenuBarPlayerController()
    static let enabledStorageKey = "showMenuBarPlayer"

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private let viewState = MenuBarPopoverState()
    private var hostController: MenuBarPopoverHostViewController?
    private var eventMonitor: Any?
    private var lastOpenedAt: CFTimeInterval = 0
    private var lastClosedAt: CFTimeInterval = 0

    var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.enabledStorageKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.enabledStorageKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledStorageKey)
            if newValue {
                installStatusItemIfNeeded()
            } else {
                closePopover()
                if let item = statusItem {
                    NSStatusBar.system.removeStatusItem(item)
                    statusItem = nil
                }
            }
        }
    }

    var layoutMode: MenuBarPlayerLayoutMode {
        get { viewState.layoutMode }
        set {
            guard viewState.layoutMode != newValue else { return }
            viewState.layoutMode = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarPlayerLayoutMode.storageKey)
            if popover.isShown {
                popover.performClose(nil)
            }
            hostController?.applyMode(newValue)
            popover.contentSize = newValue.popoverSize
        }
    }

    var backdropStyle: MenuBarPlayerBackdropStyle {
        get { viewState.backdropStyle }
        set {
            guard viewState.backdropStyle != newValue else { return }
            viewState.backdropStyle = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: MenuBarPlayerBackdropStyle.storageKey)
            hostController?.applyBackdropStyle(newValue)
        }
    }

    private override init() {
        super.init()
    }

    func install() {
        if CommandLine.arguments.contains("--verify-menubar-expanded") {
            viewState.layoutMode = .expanded
        } else if CommandLine.arguments.contains("--verify-menubar") || CommandLine.arguments.contains("--verify-menubar-glass") {
            viewState.layoutMode = .compact
        }
        if CommandLine.arguments.contains("--verify-menubar-glass") {
            viewState.backdropStyle = .liquidGlass
        }

        if hostController == nil {
            let vc = MenuBarPopoverHostViewController(
                state: viewState,
                playbackViewModel: PlaybackViewModel.shared,
                onOpenMainWindow: { [weak self] in
                    self?.openMainWindow()
                },
            )
            vc.attach(to: popover)
            hostController = vc
            popover.contentViewController = vc
            popover.contentSize = viewState.layoutMode.popoverSize
            popover.behavior = .transient
            popover.animates = true
            popover.hasFullSizeContent = true
            popover.appearance = NSAppearance(named: .darkAqua)
            popover.delegate = self
            vc.applyMode(viewState.layoutMode)
            vc.applyBackdropStyle(viewState.backdropStyle)
        }

        if isEnabled
            || CommandLine.arguments.contains("--verify-menubar")
            || CommandLine.arguments.contains("--verify-menubar-expanded")
            || CommandLine.arguments.contains("--verify-menubar-glass")
        {
            installStatusItemIfNeeded()
        }
    }

    private func installStatusItemIfNeeded() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = Self.makeRibbonIcon(size: NSSize(width: 18, height: 18))
            button.imagePosition = .imageOnly
            button.toolTip = "Glidify"
            button.setAccessibilityLabel("Glidify")
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        statusItem = item
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if popover.isShown {
            closePopover()
        } else {
            // Guard against transient mouseDown dismissal + immediate mouseUp reopen on the same click.
            guard CACurrentMediaTime() - lastClosedAt > 0.18 else { return }
            showPopover()
        }
    }

    func showPopover() {
        guard let button = statusItem?.button,
              button.window != nil,
              !button.bounds.isEmpty,
              !popover.isShown
        else { return }
        viewState.syncBeforeOpen(from: PlaybackViewModel.shared)
        viewState.isPopoverVisible = true
        hostController?.applyMode(viewState.layoutMode)
        popover.contentSize = viewState.layoutMode.popoverSize
        lastOpenedAt = CACurrentMediaTime()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Defer first-responder clear one tick so it never stalls the opening frame, and only
        // call `makeKey()` while active so Spaces/other apps never dismiss the transient popover.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown,
                  let popWin = self.popover.contentViewController?.view.window
            else { return }
            if NSApp.isActive {
                popWin.makeKey()
            }
            popWin.makeFirstResponder(nil)
        }
        installOutsideClickMonitor()
    }

    func closePopover() {
        removeOutsideClickMonitor()
        if popover.isShown { popover.performClose(nil) }
    }

    func popoverDidClose(_ notification: Notification) {
        lastClosedAt = CACurrentMediaTime()
        viewState.isPopoverVisible = false
        removeOutsideClickMonitor()
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.popover.isShown else { return }
                // Ignore the click that just opened the popover or clicks back onto the status bar button itself.
                if CACurrentMediaTime() - self.lastOpenedAt < 0.15 { return }
                if let button = self.statusItem?.button, let btnWin = button.window {
                    let btnRect = btnWin.convertToScreen(button.convert(button.bounds, to: nil))
                    if btnRect.contains(NSEvent.mouseLocation) { return }
                }
                self.closePopover()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func openMainWindow() {
        closePopover()
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && !$0.className.contains("Popover") }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Vector white icon matching /glidify-ribbon.svg verbatim (512x512 viewBox).
    static func makeRibbonIcon(size: NSSize) -> NSImage {
        let img = NSImage(size: size, flipped: true) { rect in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 84, y: 384))
            path.curve(to: NSPoint(x: 134, y: 188), controlPoint1: NSPoint(x: 116, y: 356), controlPoint2: NSPoint(x: 128, y: 280))
            path.curve(to: NSPoint(x: 206, y: 128), controlPoint1: NSPoint(x: 137, y: 142), controlPoint2: NSPoint(x: 168, y: 110))
            path.curve(to: NSPoint(x: 392, y: 232), controlPoint1: NSPoint(x: 258, y: 152), controlPoint2: NSPoint(x: 340, y: 198))
            path.curve(to: NSPoint(x: 392, y: 280), controlPoint1: NSPoint(x: 416, y: 248), controlPoint2: NSPoint(x: 416, y: 264))
            path.curve(to: NSPoint(x: 232, y: 366), controlPoint1: NSPoint(x: 344, y: 312), controlPoint2: NSPoint(x: 278, y: 344))
            path.curve(to: NSPoint(x: 214, y: 326), controlPoint1: NSPoint(x: 210, y: 376), controlPoint2: NSPoint(x: 190, y: 338))
            path.curve(to: NSPoint(x: 348, y: 262), controlPoint1: NSPoint(x: 260, y: 304), controlPoint2: NSPoint(x: 312, y: 280))
            path.curve(to: NSPoint(x: 348, y: 250), controlPoint1: NSPoint(x: 360, y: 256), controlPoint2: NSPoint(x: 360, y: 256))
            path.curve(to: NSPoint(x: 190, y: 170), controlPoint1: NSPoint(x: 302, y: 227), controlPoint2: NSPoint(x: 240, y: 195))
            path.curve(to: NSPoint(x: 172, y: 188), controlPoint1: NSPoint(x: 178, y: 164), controlPoint2: NSPoint(x: 172, y: 170))
            path.curve(to: NSPoint(x: 84, y: 384), controlPoint1: NSPoint(x: 172, y: 278), controlPoint2: NSPoint(x: 152, y: 356))
            path.close()

            // Center tightly inside the menu bar square for balanced optical size.
            let bounds = path.bounds
            let targetSpan = min(rect.width, rect.height) * 0.90
            let scale = targetSpan / max(bounds.width, bounds.height)

            var tx = AffineTransform.identity
            tx.translate(x: rect.midX, y: rect.midY)
            tx.scale(x: scale, y: scale)
            tx.translate(x: -bounds.midX, y: -bounds.midY)
            path.transform(using: tx)

            NSColor.white.setFill()
            path.fill()
            return true
        }
        img.isTemplate = false
        return img
    }

    /// Downscales artwork once per track so the popover gradient avoids live Gaussian blur stalls.
    static func makeSoftBackdropImage(from source: NSImage) -> Image? {
        let targetSize = NSSize(width: 48, height: 48)
        guard let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        guard let ctx = CGContext(
            data: nil,
            width: Int(targetSize.width),
            height: Int(targetSize.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(origin: .zero, size: targetSize))
        guard let smallCG = ctx.makeImage() else { return nil }
        let ciInput = CIImage(cgImage: smallCG)
        let sat = ciInput.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.32])
        let blurred = sat.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 6.5])
            .cropped(to: ciInput.extent)
        guard let outCG = ArtworkColorExtractor.sharedCIContext.createCGImage(blurred, from: ciInput.extent) else { return nil }
        return Image(nsImage: NSImage(cgImage: outCG, size: targetSize))
    }
}

@MainActor
@Observable
private final class MenuBarPopoverState {
    var isPopoverVisible = false
    var layoutMode: MenuBarPlayerLayoutMode = {
        let raw = UserDefaults.standard.string(forKey: MenuBarPlayerLayoutMode.storageKey)
        return raw.flatMap(MenuBarPlayerLayoutMode.init(rawValue:)) ?? .compact
    }()
    var backdropStyle: MenuBarPlayerBackdropStyle = {
        let raw = UserDefaults.standard.string(forKey: MenuBarPlayerBackdropStyle.storageKey)
        return raw.flatMap(MenuBarPlayerBackdropStyle.init(rawValue:)) ?? .tint
    }()
    var livePositionMs: Double = 0
    var volumeValue: Double = 0.7
    var artworkImage: Image?
    var softBackdropImage: Image?
    var palette: [Color] = ArtworkColorExtractor.defaultPalette
    var loadedKey: String?

    func syncBeforeOpen(from vm: PlaybackViewModel) {
        livePositionMs = Double(vm.interpolatedPositionMs)
        volumeValue = vm.sliderVolume
    }
}

// MARK: - Fixed-Size Dual-Host Container (Size Configured in Settings)

private final class MenuBarPopoverContainerView: NSView {
    override var isFlipped: Bool { true }

    weak var backdropView: NSView?
    weak var compactView: NSView?
    weak var expandedView: NSView?

    override func layout() {
        super.layout()
        backdropView?.frame = bounds
        let compactSize = MenuBarPlayerLayoutMode.compact.size
        let expandedSize = MenuBarPlayerLayoutMode.expanded.size
        compactView?.frame = NSRect(
            x: ((bounds.width - compactSize.width) * 0.5).rounded(),
            y: ((bounds.height - compactSize.height) * 0.5).rounded(),
            width: compactSize.width,
            height: compactSize.height,
        )
        expandedView?.frame = NSRect(
            x: ((bounds.width - expandedSize.width) * 0.5).rounded(),
            y: ((bounds.height - expandedSize.height) * 0.5).rounded(),
            width: expandedSize.width,
            height: expandedSize.height,
        )
    }
}

@MainActor
private final class MenuBarPopoverHostViewController: NSViewController {
    private let state: MenuBarPopoverState
    private let playbackViewModel: PlaybackViewModel
    private let onOpenMainWindow: () -> Void

    private weak var popover: NSPopover?
    private let containerView = MenuBarPopoverContainerView()
    private var backdropHost: NSHostingController<MenuBarBackdropView>?
    private var compactHost: NSHostingController<AnyView>?
    private var expandedHost: NSHostingController<AnyView>?

    init(
        state: MenuBarPopoverState,
        playbackViewModel: PlaybackViewModel,
        onOpenMainWindow: @escaping () -> Void,
    ) {
        self.state = state
        self.playbackViewModel = playbackViewModel
        self.onOpenMainWindow = onOpenMainWindow
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(to popover: NSPopover) {
        self.popover = popover
    }

    override func loadView() {
        containerView.wantsLayer = true
        containerView.layer?.masksToBounds = true
        containerView.frame = NSRect(origin: .zero, size: state.layoutMode.popoverSize)

        let bgHost = NSHostingController(
            rootView: MenuBarBackdropView(
                state: state,
                playbackViewModel: playbackViewModel,
            ),
        )
        bgHost.sizingOptions = []
        bgHost.view.wantsLayer = true
        bgHost.view.layer?.backgroundColor = NSColor.clear.cgColor
        bgHost.view.autoresizingMask = [.width, .height]
        bgHost.view.frame = containerView.bounds

        let cHost = makeContentHost(for: .compact)
        let eHost = makeContentHost(for: .expanded)

        addChild(bgHost)
        addChild(cHost)
        addChild(eHost)

        containerView.addSubview(bgHost.view)
        containerView.addSubview(cHost.view)
        containerView.addSubview(eHost.view)

        containerView.backdropView = bgHost.view
        containerView.compactView = cHost.view
        containerView.expandedView = eHost.view

        backdropHost = bgHost
        compactHost = cHost
        expandedHost = eHost
        view = containerView
        applyMode(state.layoutMode)
        applyBackdropStyle(state.backdropStyle)
    }

    private func makeContentHost(for mode: MenuBarPlayerLayoutMode) -> NSHostingController<AnyView> {
        let host = NSHostingController(
            rootView: AnyView(
                MenuBarPopoverView(
                    mode: mode,
                    state: state,
                    playbackViewModel: playbackViewModel,
                    onOpenMainWindow: onOpenMainWindow,
                )
                .textCase(LowercaseUIState.shared.isEnabled ? .lowercase : nil),
            ),
        )
        host.sizingOptions = []
        host.view.wantsLayer = true
        host.view.frame = NSRect(origin: .zero, size: mode.size)
        return host
    }

    func applyMode(_ mode: MenuBarPlayerLayoutMode) {
        _ = view
        let isCompact = (mode == .compact)
        compactHost?.view.isHidden = !isCompact
        expandedHost?.view.isHidden = isCompact
        popover?.contentSize = mode.popoverSize
        containerView.needsLayout = true
    }

    func applyBackdropStyle(_ style: MenuBarPlayerBackdropStyle) {
        _ = view
        backdropHost?.view.isHidden = (style == .liquidGlass)
    }
}

private struct MenuBarBackdropView: View {
    let state: MenuBarPopoverState
    let playbackViewModel: PlaybackViewModel

    @State private var clock = BackdropPhaseClock(playRate: 0.90, pauseRate: 0.44)
    @State private var transition = BackdropColorTransition(palette: ArtworkColorExtractor.defaultPalette, image: nil)

    var body: some View {
        let style = state.backdropStyle
        let isTint = (style == .tint)
        let active = state.isPopoverVisible && (style == .gradient || isTint)

        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !active)) { context in
            let t = clock.sample(at: context.date, isPlaying: active && playbackViewModel.isPlaying).phase
            let blended = transition.sample(at: context.date)
            let c0 = blended.base[0]
            let c3 = blended.base[3]
            let l0 = blended.luminous[0]
            let l1 = blended.luminous[1]
            let l2 = blended.luminous[2]
            let l3 = blended.luminous[3]

            Canvas(opaque: !isTint, rendersAsynchronously: false) { ctx, size in
                let w = size.width
                let h = size.height
                let minDim = min(w, h)
                let fullRect = CGRect(origin: .zero, size: size)

                if isTint {
                    // Transparent Prism 3-pool drifting & shimmering album tint floating directly over native popover Liquid Glass.
                    let shift = 0.14 * sin(t * 0.34)
                    ctx.fill(
                        Path(fullRect),
                        with: .linearGradient(
                            Gradient(stops: [
                                .init(color: l0.opacity(0.18), location: max(0.0, 0.0)),
                                .init(color: l1.opacity(0.13), location: min(0.92, max(0.08, 0.50 + shift))),
                                .init(color: l2.opacity(0.16), location: 1.0),
                            ]),
                            startPoint: .zero,
                            endPoint: CGPoint(x: w, y: h),
                        ),
                    )
                    var prismOrbs = ctx
                    prismOrbs.blendMode = .screen
                    let breathA = 0.34 + 0.08 * sin(t * 0.52)
                    let breathB = 0.28 + 0.07 * cos(t * 0.44 + 1.1)
                    let breathC = 0.25 + 0.07 * sin(t * 0.48 + 2.3)
                    Self.drawOrb(
                        in: &prismOrbs,
                        color: l0,
                        diameter: max(w, h) * 0.96,
                        opacity: breathA,
                        x: w * (0.26 + 0.18 * sin(t * 0.46)),
                        y: h * (0.30 + 0.16 * cos(t * 0.39)),
                    )
                    Self.drawOrb(
                        in: &prismOrbs,
                        color: l1,
                        diameter: max(w, h) * 0.94,
                        opacity: breathB,
                        x: w * (0.64 + 0.18 * cos(t * 0.42 + 1.2)),
                        y: h * (0.66 + 0.16 * sin(t * 0.36)),
                    )
                    Self.drawOrb(
                        in: &prismOrbs,
                        color: l2,
                        diameter: minDim * 1.22,
                        opacity: breathC,
                        x: w * (0.78 + 0.14 * sin(t * 0.50 + 2.4)),
                        y: h * (0.24 + 0.16 * cos(t * 0.44)),
                    )
                    // Soft white specular glint breathing gently along the top edge (zero seam, radial falloff).
                    Self.drawOrb(
                        in: &prismOrbs,
                        color: .white,
                        diameter: max(w, h) * 0.72,
                        opacity: 0.07 + 0.04 * sin(t * 0.62 + 0.8),
                        x: w * (0.50 + 0.26 * sin(t * 0.32)),
                        y: h * 0.08,
                    )
                    return
                }

                ctx.fill(Path(fullRect), with: .color(Color(red: 0.06, green: 0.06, blue: 0.08)))
                ctx.fill(
                    Path(fullRect),
                    with: .linearGradient(
                        Gradient(colors: [c0.opacity(0.62), c3.opacity(0.46), Color(white: 0.07).opacity(0.88)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: w, y: h),
                    ),
                )

                if blended.progress < 1.0, let fromImg = blended.fromImage {
                    Self.drawSoftArtwork(in: &ctx, image: fromImg, size: size, phase: t, opacity: 0.42 * (1.0 - blended.progress))
                }
                if let toImg = blended.toImage {
                    Self.drawSoftArtwork(in: &ctx, image: toImg, size: size, phase: t, opacity: 0.42 * blended.progress)
                }

                var orbs = ctx
                orbs.blendMode = .screen
                Self.drawOrb(in: &orbs, color: l1, diameter: max(w, h) * 0.92, opacity: 0.56, x: w * (0.24 + 0.34 * sin(t * 0.80)), y: h * (0.24 + 0.28 * cos(t * 0.64)))
                Self.drawOrb(in: &orbs, color: l2, diameter: max(w, h) * 0.98, opacity: 0.52, x: w * (0.76 + 0.28 * cos(t * 0.68)), y: h * (0.72 + 0.24 * sin(t * 0.74)))
                Self.drawOrb(in: &orbs, color: l0, diameter: minDim * 1.28, opacity: 0.46, x: w * (0.50 + 0.34 * sin(t * 0.58 + 1.4)), y: h * (0.48 + 0.30 * cos(t * 0.66)))
                Self.drawOrb(in: &orbs, color: l3, diameter: minDim * 1.18, opacity: 0.42, x: w * (0.64 + 0.28 * cos(t * 0.86 + 2.1)), y: h * (0.24 + 0.24 * sin(t * 0.58)))

                ctx.fill(
                    Path(fullRect),
                    with: .linearGradient(
                        Gradient(colors: [.black.opacity(0.18), .black.opacity(0.12), .black.opacity(0.42)]),
                        startPoint: CGPoint(x: w * 0.5, y: 0),
                        endPoint: CGPoint(x: w * 0.5, y: h),
                    ),
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            transition.snap(palette: state.palette, image: state.softBackdropImage)
        }
        .onChange(of: state.loadedKey) { _, _ in
            if state.isPopoverVisible && (state.backdropStyle == .gradient || state.backdropStyle == .tint) {
                transition.begin(toPalette: state.palette, toImage: state.softBackdropImage, duration: 0.70)
            } else {
                transition.snap(palette: state.palette, image: state.softBackdropImage)
            }
        }
        .onChange(of: state.backdropStyle) { _, newStyle in
            if newStyle == .gradient || newStyle == .tint {
                transition.snap(palette: state.palette, image: state.softBackdropImage)
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }

    private static func drawSoftArtwork(in ctx: inout GraphicsContext, image: Image, size: CGSize, phase t: Double, opacity: Double) {
        guard opacity > 0.004 else { return }
        let w = size.width
        let h = size.height
        let resolved = ctx.resolve(image)
        let srcW = max(resolved.size.width, 1)
        let srcH = max(resolved.size.height, 1)
        let fillScale = max(w / srcW, h / srcH)
        let drawRect = CGRect(
            x: -srcW * fillScale * 0.5,
            y: -srcH * fillScale * 0.5,
            width: srcW * fillScale,
            height: srcH * fillScale,
        )

        var artCtx = ctx
        artCtx.blendMode = .screen
        artCtx.opacity = opacity
        artCtx.translateBy(x: w * 0.5 + cos(t * 0.55) * 18, y: h * 0.5 + sin(t * 0.46) * 14)
        artCtx.rotate(by: .degrees(t * 14.0))
        artCtx.scaleBy(x: 1.56, y: 1.56)
        artCtx.draw(resolved, in: drawRect)
    }

    private static func drawOrb(in ctx: inout GraphicsContext, color: Color, diameter: CGFloat, opacity: Double, x: CGFloat, y: CGFloat) {
        let r = diameter * 0.5
        let rect = CGRect(x: x - r, y: y - r, width: diameter, height: diameter)
        ctx.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: color.opacity(opacity), location: 0.0),
                    .init(color: color.opacity(opacity * 0.38), location: 0.48),
                    .init(color: .clear, location: 1.0),
                ]),
                center: CGPoint(x: x, y: y),
                startRadius: 0,
                endRadius: r,
            ),
        )
    }
}

// MARK: - Popover SwiftUI View

private struct MenuBarPopoverView: View {
    let mode: MenuBarPlayerLayoutMode
    let state: MenuBarPopoverState
    let playbackViewModel: PlaybackViewModel
    let onOpenMainWindow: () -> Void

    @Environment(\.displayScale) private var displayScale

    @State private var isSeeking = false
    @State private var seekEditStartedAt: CFTimeInterval = 0
    @State private var seekEditStartMs: Double = 0
    @State private var isHoveringSeek = false
    @State private var dragPositionMs: Double = 0
    @State private var lastNonZeroVolume: Double = 0.7
    @State private var isDraggingVolume = false
    @State private var hoveredControl: String?
    @State private var isRewindAnimating = false
    @State private var cancelledRewindId: UInt64 = 0
    @State private var rewindClearTask: Task<Void, Never>?
    @State private var isVolumeAnimating = false
    @State private var cancelledVolumeGlideId: UInt64 = 0
    @State private var volumeGlideClearTask: Task<Void, Never>?
    @State private var optimisticIsPlaying: Bool?
    @State private var optimisticGeneration = 0
    @State private var shuffleBounceCount = 0
    @State private var repeatBounceCount = 0

    private var effectiveIsPlaying: Bool {
        optimisticIsPlaying ?? playbackViewModel.isPlaying
    }

    private var isCompact: Bool {
        mode == .compact
    }

    private var track: Track? {
        playbackViewModel.currentTrack
    }

    private var durationMs: Double {
        Double(playbackViewModel.displayedDurationMs ?? 0)
    }

    private var shownPositionMs: Double {
        isSeeking ? dragPositionMs : state.livePositionMs
    }

    private var cardSize: NSSize {
        mode.size
    }

    private var trackTransitionKey: String {
        "\(track?.name ?? "")|\(track?.artistName ?? "")"
    }

    var body: some View {
        Group {
            if isCompact {
                compactBody
            } else {
                expandedBody
            }
        }
        .frame(width: cardSize.width, height: cardSize.height, alignment: .top)
        .preferredColorScheme(.dark)
        .onChange(of: playbackViewModel.sliderVolume) { _, newVol in
            if !isDraggingVolume, !isVolumeAnimating {
                state.volumeValue = newVol
                if newVol > 0.02 { lastNonZeroVolume = newVol }
            }
        }
        .onChange(of: playbackViewModel.volumeGlideEvent?.id, initial: true) { _, _ in
            volumeGlideClearTask?.cancel()
            guard state.isPopoverVisible,
                  !isDraggingVolume,
                  let evt = playbackViewModel.volumeGlideEvent,
                  evt.id != cancelledVolumeGlideId,
                  evt.fraction(at: CACurrentMediaTime()) != nil
            else {
                isVolumeAnimating = false
                if !isDraggingVolume {
                    state.volumeValue = playbackViewModel.sliderVolume
                }
                return
            }
            isVolumeAnimating = true
            let waitMs = Int((evt.duration + 0.04) * 1000)
            volumeGlideClearTask = Task {
                try? await Task.sleep(for: .milliseconds(waitMs))
                if !Task.isCancelled {
                    isVolumeAnimating = false
                    if !isDraggingVolume {
                        state.volumeValue = playbackViewModel.sliderVolume
                    }
                }
            }
        }
        .task(id: track?.images) {
            await loadArtworkAndPalette()
        }
        .onChange(of: playbackViewModel.isPlaying) { _, newValue in
            if let opt = optimisticIsPlaying, opt == newValue {
                optimisticIsPlaying = nil
            }
        }
        .onChange(of: playbackViewModel.positionRevision) { _, _ in
            if state.isPopoverVisible && !isSeeking {
                state.livePositionMs = Double(playbackViewModel.interpolatedPositionMs)
            }
        }
        .onChange(of: playbackViewModel.seekRewindEvent?.id, initial: true) { _, _ in
            state.livePositionMs = Double(playbackViewModel.interpolatedPositionMs)
            rewindClearTask?.cancel()
            guard state.isPopoverVisible,
                  !isSeeking,
                  let evt = playbackViewModel.seekRewindEvent,
                  evt.id != cancelledRewindId,
                  evt.fraction(at: CACurrentMediaTime()) != nil
            else {
                isRewindAnimating = false
                return
            }
            isRewindAnimating = true
            let waitMs = Int((evt.duration + 0.04) * 1000)
            rewindClearTask = Task {
                try? await Task.sleep(for: .milliseconds(waitMs))
                if !Task.isCancelled {
                    isRewindAnimating = false
                }
            }
        }
        .onChange(of: state.isPopoverVisible) { _, visible in
            if !visible {
                rewindClearTask?.cancel()
                isRewindAnimating = false
                volumeGlideClearTask?.cancel()
                isVolumeAnimating = false
            } else {
                state.livePositionMs = Double(playbackViewModel.interpolatedPositionMs)
                state.volumeValue = playbackViewModel.sliderVolume
            }
        }
        .onDisappear {
            rewindClearTask?.cancel()
            isRewindAnimating = false
            volumeGlideClearTask?.cancel()
            isVolumeAnimating = false
        }
    }

    private var compactBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                artworkCard(size: 54, cornerRadius: 10, shadowRadius: 8)
                trackInfoBlock(titleSize: 14.5, artistSize: 12, height: 38)
                headerUtilityButtons
            }
            .frame(height: 54)
            .padding(.top, 14)

            seekSection
                .padding(.top, 12)

            HStack(spacing: 0) {
                transportRow(playSize: 40, iconSize: 15, playIconSize: 24, spacing: 6)
                    .padding(.leading, 26)
                Spacer(minLength: 14)
                compactVolumeControl
            }
            .frame(height: 40)
            .padding(.top, 8)
            .padding(.bottom, 14)
        }
        .padding(.horizontal, 16)
    }

    private var expandedBody: some View {
        VStack(spacing: 0) {
            artworkCard(size: 242, cornerRadius: 14, shadowRadius: 18)
                .padding(.top, 20)

            HStack(spacing: 8) {
                trackInfoBlock(titleSize: 15, artistSize: 12.5, height: 38)
                headerUtilityButtons
            }
            .frame(height: 38)
            .padding(.top, 14)

            seekSection
                .padding(.top, 12)

            transportRow(playSize: 48, iconSize: 19, playIconSize: 31, spacing: 18, showModes: true)
                .padding(.top, 10)

            volumeRow
                .padding(.top, 12)
                .padding(.bottom, 18)
        }
        .padding(.horizontal, 20)
    }

    private func trackInfoBlock(titleSize: CGFloat, artistSize: CGFloat, height: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track?.name ?? String(localized: "inspector.nothing_playing"))
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(track?.artistName ?? "Glidify")
                    .font(.system(size: artistSize, weight: .regular))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .id(trackTransitionKey)
            .transition(
                .asymmetric(
                    insertion: .opacity.combined(with: .offset(y: 6)),
                    removal: .opacity.combined(with: .offset(y: -6)),
                ),
            )
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
        .clipped()
        .animation(state.isPopoverVisible ? MotionTokens.fadeSlow : nil, value: trackTransitionKey)
    }

    private var headerUtilityButtons: some View {
        HStack(spacing: 4) {
            if FloatingLyricsController.shared.isVisible {
                let locked = FloatingLyricsController.shared.isClickThrough
                Button {
                    FloatingLyricsController.shared.toggleClickThrough()
                } label: {
                    Image(systemName: locked ? "lock.fill" : "lock.open")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(locked ? .white : .white.opacity(hoveredControl == "lyrics-lock" ? 1.0 : 0.62))
                        .frame(width: 26, height: 26)
                        .background(
                            Circle().fill(
                                locked
                                    ? .white.opacity(hoveredControl == "lyrics-lock" ? 0.28 : 0.18)
                                    : .white.opacity(hoveredControl == "lyrics-lock" ? 0.14 : 0),
                            ),
                        )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .focusEffectDisabled()
                .onHover { hoveredControl = $0 ? "lyrics-lock" : (hoveredControl == "lyrics-lock" ? nil : hoveredControl) }
                .help("floating_lyrics.click_through")
            }

            Button(action: onOpenMainWindow) {
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(hoveredControl == "open" ? 1.0 : 0.62))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(.white.opacity(hoveredControl == "open" ? 0.14 : 0)))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .focusEffectDisabled()
            .onHover { hoveredControl = $0 ? "open" : (hoveredControl == "open" ? nil : hoveredControl) }
            .help("Glidify")
        }
    }

    private func artworkCard(size: CGFloat, cornerRadius: CGFloat, shadowRadius: CGFloat) -> some View {
        Button(action: onOpenMainWindow) {
            ZStack {
                Group {
                    if let artworkImage = state.artworkImage {
                        artworkImage
                            .resizable()
                            .scaledToFill()
                    } else {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.white.opacity(0.08))
                            .overlay {
                                Image(systemName: "music.note")
                                    .font(.system(size: size * 0.28, weight: .light))
                                    .foregroundStyle(.white.opacity(0.42))
                            }
                    }
                }
                .id(state.loadedKey ?? "empty")
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(state.isPopoverVisible ? .easeInOut(duration: 0.42) : nil, value: state.loadedKey)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.14), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.38), radius: shadowRadius, x: 0, y: shadowRadius * 0.45)
            .scaleEffect(playbackViewModel.isPlaying ? 1.0 : 0.96)
            .animation(MotionTokens.panel, value: playbackViewModel.isPlaying)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .help("Glidify")
    }

    private var seekSection: some View {
        let evt = playbackViewModel.seekRewindEvent
        let running = playbackViewModel.isPlaying || isRewindAnimating
        return TimelineView(.animation(minimumInterval: isRewindAnimating ? (1.0 / 60.0) : (isHoveringSeek ? 0.1 : 0.25), paused: !running || isSeeking || !state.isPopoverVisible)) { _ in
            let maxDur = max(1, durationMs)
            let liveMs = isSeeking ? dragPositionMs : Double(playbackViewModel.interpolatedPositionMs)
            let liveFrac = min(1, max(0, liveMs / maxDur))
            let rewindFrac = (isSeeking || evt?.id == cancelledRewindId)
                ? nil
                : evt?.fraction(at: CACurrentMediaTime(), liveFraction: liveFrac)
            let sliderMs = rewindFrac.map { $0 * maxDur } ?? liveMs

            VStack(spacing: isCompact ? 3 : 4) {
                Slider(
                    value: Binding(
                        get: { min(max(0, sliderMs), maxDur) },
                        set: { next in
                            dragPositionMs = next
                            state.livePositionMs = next
                            if !isSeeking && durationMs > 0 {
                                playbackViewModel.seek(to: UInt32(max(0, min(durationMs, next))), animate: true)
                            }
                        },
                    ),
                    in: 0 ... maxDur,
                    onEditingChanged: { editing in
                        isSeeking = editing
                        if editing {
                            rewindClearTask?.cancel()
                            cancelledRewindId = playbackViewModel.seekRewindEvent?.id ?? 0
                            isRewindAnimating = false
                            let startMs = Double(playbackViewModel.interpolatedPositionMs)
                            seekEditStartedAt = CACurrentMediaTime()
                            seekEditStartMs = startMs
                            dragPositionMs = startMs
                        } else if durationMs > 0 {
                            let isQuickClick = (CACurrentMediaTime() - seekEditStartedAt) < 0.22
                                && abs(dragPositionMs - seekEditStartMs) / max(1, durationMs) > 0.015
                            playbackViewModel.seek(to: UInt32(max(0, min(durationMs, dragPositionMs))), animate: isQuickClick)
                        }
                    },
                )
                .controlSize(.mini)
                .tint(.white)
                .focusable(false)
                .focusEffectDisabled()
                .disabled(track == nil || durationMs <= 0)

                HStack {
                    Text(formatTrackTime(milliseconds: Int(sliderMs)))
                    Spacer()
                    Text(durationMs > 0 ? formatTrackTime(milliseconds: Int(durationMs)) : "0:00")
                        .contentTransition(.numericText())
                        .animation(state.isPopoverVisible ? MotionTokens.fade : nil, value: Int(durationMs))
                }
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.60))
            }
            .frame(height: isCompact ? 24 : 30)
            .onHover { isHoveringSeek = $0 }
        }
    }

    private func transportRow(playSize: CGFloat, iconSize: CGFloat, playIconSize: CGFloat, spacing: CGFloat, showModes: Bool = false) -> some View {
        let hasPlayback = playbackViewModel.currentTrackUri != nil
        let isShuffle = playbackViewModel.isShuffleEnabled
        let repeatMode = playbackViewModel.repeatMode

        return HStack(spacing: spacing) {
            if showModes {
                Button {
                    playbackViewModel.toggleShuffle()
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 13.5, weight: isShuffle ? .bold : .regular))
                        .foregroundStyle(.white.opacity(isShuffle ? 1.0 : (hoveredControl == "shuffle" ? 0.90 : 0.52)))
                        .animation(MotionTokens.fade, value: isShuffle)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle()
                                .fill(.white.opacity(hoveredControl == "shuffle" && hasPlayback && playbackViewModel.canShuffle ? 0.12 : 0)),
                        )
                        .scaleEffect(hoveredControl == "shuffle" && hasPlayback && playbackViewModel.canShuffle ? 1.06 : 1.0)
                        .animation(.easeInOut(duration: 0.16), value: hoveredControl == "shuffle")
                }
                .buttonStyle(.plain)
                .focusable(false)
                .focusEffectDisabled()
                .disabled(!hasPlayback || !playbackViewModel.canShuffle)
                .opacity((!hasPlayback || !playbackViewModel.canShuffle) ? 0.35 : 1.0)
                .onHover { hoveredControl = $0 ? "shuffle" : (hoveredControl == "shuffle" ? nil : hoveredControl) }
                .help(playbackViewModel.canShuffle ? String(localized: isShuffle ? "shuffle.disable" : "shuffle.enable") : String(localized: "shuffle.unavailable"))
            }

            transportIconButton(id: "prev", symbol: "backward.fill", size: iconSize) {
                playbackViewModel.previous()
            }

            Button {
                let nextPlaying = !effectiveIsPlaying
                optimisticGeneration += 1
                let gen = optimisticGeneration
                optimisticIsPlaying = nextPlaying
                if nextPlaying {
                    playbackViewModel.resume()
                } else {
                    playbackViewModel.pause()
                }
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    if optimisticGeneration == gen {
                        optimisticIsPlaying = nil
                    }
                }
            } label: {
                PlayPauseMorphIcon(
                    isPlaying: effectiveIsPlaying,
                    size: playIconSize,
                    color: .white.opacity(track == nil ? 0.35 : (hoveredControl == "play" ? 1.0 : 0.94)),
                )
                .frame(width: playSize, height: playSize)
                .background(Circle().fill(.white.opacity(hoveredControl == "play" && track != nil ? 0.14 : 0)))
                .scaleEffect(hoveredControl == "play" && track != nil ? 1.06 : 1.0)
                .animation(.easeInOut(duration: 0.16), value: hoveredControl == "play")
            }
            .buttonStyle(.plain)
            .focusable(false)
            .focusEffectDisabled()
            .disabled(track == nil)
            .onHover { hoveredControl = $0 ? "play" : (hoveredControl == "play" ? nil : hoveredControl) }

            transportIconButton(id: "next", symbol: "forward.fill", size: iconSize) {
                playbackViewModel.next()
            }

            if showModes {
                Button {
                    playbackViewModel.cycleRepeat()
                } label: {
                    ZStack {
                        Image(systemName: "repeat")
                            .font(.system(size: 13.5, weight: repeatMode == .off ? .regular : .bold))
                            .opacity(repeatMode == .track ? 0 : 1)
                        Image(systemName: "repeat.1")
                            .font(.system(size: 13.5, weight: .bold))
                            .opacity(repeatMode == .track ? 1 : 0)
                    }
                    .foregroundStyle(.white.opacity(repeatMode != .off ? 1.0 : (hoveredControl == "repeat" ? 0.90 : 0.52)))
                    .animation(.easeInOut(duration: 0.18), value: repeatMode)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle()
                                .fill(.white.opacity(hoveredControl == "repeat" && hasPlayback && (repeatMode != .off || playbackViewModel.canRepeat) ? 0.12 : 0)),
                        )
                        .scaleEffect(hoveredControl == "repeat" && hasPlayback && (repeatMode != .off || playbackViewModel.canRepeat) ? 1.06 : 1.0)
                        .animation(.easeInOut(duration: 0.16), value: hoveredControl == "repeat")
                }
                .buttonStyle(.plain)
                .focusable(false)
                .focusEffectDisabled()
                .disabled(!hasPlayback || (repeatMode == .off && !playbackViewModel.canRepeat))
                .opacity((!hasPlayback || (repeatMode == .off && !playbackViewModel.canRepeat)) ? 0.35 : 1.0)
                .onHover { hoveredControl = $0 ? "repeat" : (hoveredControl == "repeat" ? nil : hoveredControl) }
                .help(repeatMode == .off && !playbackViewModel.canRepeat ? String(localized: "repeat.unavailable") : String(localized: repeatMode == .off ? "repeat.off" : (repeatMode == .context ? "repeat.context" : "repeat.track")))
            }
        }
        .frame(height: isCompact ? 40 : 48)
    }

    private func transportIconButton(id: String, symbol: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white.opacity(track == nil ? 0.35 : (hoveredControl == id ? 1.0 : 0.88)))
                .frame(width: isCompact ? 30 : 36, height: isCompact ? 30 : 36)
                .background(Circle().fill(.white.opacity(hoveredControl == id && track != nil ? 0.12 : 0)))
                .scaleEffect(hoveredControl == id && track != nil ? 1.08 : 1.0)
                .animation(MotionTokens.hover, value: hoveredControl == id)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(track == nil)
        .onHover { hoveredControl = $0 ? id : (hoveredControl == id ? nil : hoveredControl) }
    }

    private var compactVolumeControl: some View {
        let evt = playbackViewModel.volumeGlideEvent
        return TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isVolumeAnimating || isDraggingVolume || !state.isPopoverVisible)) { _ in
            let activeGlide = (isDraggingVolume || evt?.id == cancelledVolumeGlideId) ? nil : evt
            let glideVol = activeGlide?.fraction(at: CACurrentMediaTime())
            let shownVol = glideVol ?? state.volumeValue
            HStack(spacing: 6) {
                muteButton(currentVolume: shownVol, targetVolume: activeGlide?.toFraction ?? shownVol)
                SmoothVolumeSlider(
                    value: shownVol * 100,
                    range: 0 ... 100,
                    controlSize: .mini,
                    tint: .white,
                    isEnabled: !playbackViewModel.sliderRefused,
                    onEditingChanged: handleVolumeEditing,
                    onValueChanged: { handleVolumeValueChanged($0 / 100) },
                    onTrackClick: { handleVolumeTrackClick($0 / 100, from: shownVol) },
                )
                .frame(width: 96, height: 16)
            }
        }
    }

    private var volumeRow: some View {
        let evt = playbackViewModel.volumeGlideEvent
        return TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isVolumeAnimating || isDraggingVolume || !state.isPopoverVisible)) { _ in
            let activeGlide = (isDraggingVolume || evt?.id == cancelledVolumeGlideId) ? nil : evt
            let glideVol = activeGlide?.fraction(at: CACurrentMediaTime())
            let shownVol = glideVol ?? state.volumeValue
            HStack(spacing: 8) {
                muteButton(currentVolume: shownVol, targetVolume: activeGlide?.toFraction ?? shownVol)
                SmoothVolumeSlider(
                    value: shownVol * 100,
                    range: 0 ... 100,
                    controlSize: .small,
                    tint: .white,
                    isEnabled: !playbackViewModel.sliderRefused,
                    onEditingChanged: handleVolumeEditing,
                    onValueChanged: { handleVolumeValueChanged($0 / 100) },
                    onTrackClick: { handleVolumeTrackClick($0 / 100, from: shownVol) },
                )
                .frame(height: 18)
            }
            .frame(height: 26)
        }
    }

    private func handleVolumeValueChanged(_ next: Double) {
        volumeGlideClearTask?.cancel()
        cancelledVolumeGlideId = playbackViewModel.volumeGlideEvent?.id ?? 0
        isVolumeAnimating = false
        state.volumeValue = next
        if next > 0.02 { lastNonZeroVolume = next }
        playbackViewModel.setVolumeFromSlider(next, glideThumb: false)
    }

    private func handleVolumeTrackClick(_ target: Double, from current: Double) {
        let clamped = min(1, max(0, target))
        guard abs(clamped - current) > 0.002 else { return }
        volumeGlideClearTask?.cancel()
        cancelledVolumeGlideId = 0
        state.volumeValue = clamped
        if clamped > 0.02 { lastNonZeroVolume = clamped }
        playbackViewModel.setVolumeFromSlider(clamped, glideThumb: true, glideFrom: current)
    }

    private func handleVolumeEditing(_ editing: Bool) {
        isDraggingVolume = editing
        if editing {
            volumeGlideClearTask?.cancel()
            cancelledVolumeGlideId = playbackViewModel.volumeGlideEvent?.id ?? 0
            isVolumeAnimating = false
        }
        playbackViewModel.setVolumeDragging(editing)
        if !editing {
            playbackViewModel.setVolumeFromSlider(state.volumeValue, glideThumb: false)
        }
    }

    private func muteButton(currentVolume: Double, targetVolume: Double) -> some View {
        Button {
            guard !playbackViewModel.sliderRefused else { return }
            let target: Double
            if targetVolume > 0.001 {
                lastNonZeroVolume = targetVolume
                target = 0
            } else {
                target = max(0.2, lastNonZeroVolume)
            }
            volumeGlideClearTask?.cancel()
            cancelledVolumeGlideId = 0
            state.volumeValue = target
            playbackViewModel.setVolumeFromSlider(target, glideThumb: true, glideFrom: currentVolume)
        } label: {
            VolumeSpeakerGlyph(volumePercent: currentVolume * 100, pointSize: 12, weight: .semibold)
                .foregroundStyle(.white.opacity(playbackViewModel.sliderRefused ? 0.32 : 0.78))
                .frame(width: 22, height: 20, alignment: .leading)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(playbackViewModel.sliderRefused)
    }

    private func loadArtworkAndPalette() async {
        guard let images = track?.images else {
            state.loadedKey = nil
            state.artworkImage = nil
            state.softBackdropImage = nil
            state.palette = ArtworkColorExtractor.defaultPalette
            return
        }
        let key = images.variants.first?.url.absoluteString ?? ""
        guard !key.isEmpty else {
            state.loadedKey = nil
            state.artworkImage = nil
            state.softBackdropImage = nil
            state.palette = ArtworkColorExtractor.defaultPalette
            return
        }
        if state.loadedKey == key, state.artworkImage != nil {
            return
        }
        async let loadedPalette = DetailHeaderPaletteMemory.resolvePalette(for: images, scale: displayScale)
        if let url = images.mediumURL ?? images.variants.first?.url,
           let nsImg = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: 512)
        {
            guard !Task.isCancelled else { return }
            let swiftImg = Image(nsImage: nsImg)
            let softImg = MenuBarPlayerController.makeSoftBackdropImage(from: nsImg)
            let resolvedPalette = await loadedPalette
            guard !Task.isCancelled else { return }
            withAnimation(state.isPopoverVisible ? .easeInOut(duration: 0.42) : nil) {
                state.artworkImage = swiftImg
                state.softBackdropImage = softImg
                state.palette = resolvedPalette
                state.loadedKey = key
            }
            CurrentTrackVisualCache.store(image: swiftImg, palette: resolvedPalette, key: url.absoluteString)
        } else if let cached = CurrentTrackVisualCache.cachedVisual(for: images, scale: displayScale) {
            withAnimation(state.isPopoverVisible ? .easeInOut(duration: 0.42) : nil) {
                state.artworkImage = cached.image
                state.palette = cached.palette
                state.loadedKey = key
            }
        } else {
            let resolvedPalette = await loadedPalette
            guard !Task.isCancelled else { return }
            withAnimation(state.isPopoverVisible ? .easeInOut(duration: 0.42) : nil) {
                state.palette = resolvedPalette
                state.loadedKey = key
            }
        }
    }
}
