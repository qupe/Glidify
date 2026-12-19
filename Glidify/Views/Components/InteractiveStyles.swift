//
//  InteractiveStyles.swift
//  Spotifly
//
//  Shared hover-interactive styles for cards and clickable artist/album metadata links
//

import AppKit
import ObjectiveC.runtime
import SwiftUI

private struct StartpageArtworkSaturationKey: EnvironmentKey {
    static let defaultValue: Double = 1.0
}

extension EnvironmentValues {
    var startpageArtworkSaturation: Double {
        get { self[StartpageArtworkSaturationKey.self] }
        set { self[StartpageArtworkSaturationKey.self] = newValue }
    }
}

/// Smooth scale + lift feedback on hover/press for media cards (albums, artists, playlists).
struct InteractiveCardButtonStyle: ButtonStyle {
    @Environment(\.startpageArtworkSaturation) private var artworkSaturation
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .saturation(isHovering ? 1.0 : artworkSaturation)
            .scaleEffect(configuration.isPressed ? 0.97 : (isHovering ? 1.035 : 1.0))
            .brightness(isHovering && !configuration.isPressed ? 0.03 : 0)
            .contentShape(.rect(cornerRadius: 10))
            .onHover { isHovering = $0 }
            .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isHovering)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Clickable secondary metadata text (artist or album name) with subtle hover underline.
struct ClickableMetadataText: View {
    let text: String
    var font: Font = .subheadline
    var baseColor: Color = .secondary
    var hoverColor: Color = .primary
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(font)
                .foregroundStyle(isHovering ? hoverColor : baseColor)
                .underline(isHovering)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.14), value: isHovering)
    }
}

/// Coalesces redundant `-[NSCursor set]` calls emitted by AppKit's `_NSTrackingAreaAKManager`
/// on every SwiftUI animation tick while the pointer is stationary.
/// On macOS 27 with a customized Accessibility cursor size (`mouseDriverCursorSize != 1.0`),
/// each redundant `set` re-rasterizes the cursor image on the CPU (`_AXFMouseCursorGenerator`).
enum CursorSetCoalescer {
    private nonisolated(unsafe) static var installed = false
    private nonisolated(unsafe) static weak var lastCursor: NSCursor?
    private nonisolated(unsafe) static weak var lastImage: NSImage?
    private nonisolated(unsafe) static var lastHotSpot: NSPoint = .zero
    private nonisolated(unsafe) static var lastMouseLocation: NSPoint = .zero
    private nonisolated(unsafe) static var lastSetUptime: TimeInterval = 0
    private nonisolated(unsafe) static var lastWindowNumber: Int = 0
    private nonisolated(unsafe) static var tokens: [NSObjectProtocol] = []

    static func install() {
        guard !installed, Thread.isMainThread else { return }
        installed = true

        guard let original = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.set)),
              let replacement = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.glidify_coalescedSet))
        else { return }
        method_exchangeImplementations(original, replacement)

        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSApplication.didChangeScreenParametersNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didChangeScreenNotification,
        ]
        tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                invalidate()
            }
        }
    }

    static func invalidate() {
        guard Thread.isMainThread else { return }
        lastCursor = nil
        lastImage = nil
        lastSetUptime = 0
        lastWindowNumber = 0
    }

    fileprivate static func shouldSkipSet(cursor: NSCursor) -> Bool {
        guard Thread.isMainThread,
              let app = NSApp,
              app.isActive
        else {
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        let loc = NSEvent.mouseLocation
        let winNum = app.keyWindow?.windowNumber ?? 0

        let sameCursor = (lastCursor === cursor)
            || (lastImage != nil && lastImage === cursor.image && lastHotSpot == cursor.hotSpot)
        let sameSpot = abs(loc.x - lastMouseLocation.x) <= 0.5
            && abs(loc.y - lastMouseLocation.y) <= 0.5
        let sameWindow = (winNum == lastWindowNumber)

        // Pointer hasn't moved and the cursor image is identical: AppKit's re-enable of cursor
        // rects (`_setCursorForCurrentMouseLocation`) would only re-rasterize the same image
        // (~15ms `_AXFMouseCursorGenerator` Gaussian blur on macOS 27). Cache is invalidated on
        // app/window activation changes, so a stale system cursor can't stick.
        if sameCursor, sameSpot, sameWindow {
            lastSetUptime = now
            return true
        }

        lastCursor = cursor
        lastImage = cursor.image
        lastHotSpot = cursor.hotSpot
        lastMouseLocation = loc
        lastSetUptime = now
        lastWindowNumber = winNum
        return false
    }
}

private extension NSCursor {
    @objc func glidify_coalescedSet() {
        if CursorSetCoalescer.shouldSkipSet(cursor: self) {
            return
        }
        // After method swizzling, this invokes AppKit's original `-[NSCursor set]`.
        glidify_coalescedSet()
    }
}

/// Disables AppKit cursor-rect / tracking-area rasterization (`_AXFCursorSetAndReturnSeed`)
/// during active scrolling so macOS doesn't re-render cursor masks on every scrolled frame.
@MainActor
final class ScrollCursorLock {
    static let shared = ScrollCursorLock()

    private var activeKeys = Set<ObjectIdentifier>()
    private weak var lockedWindow: NSWindow?

    func setScrolling(_ scrolling: Bool, key: ObjectIdentifier, window: NSWindow?) {
        let wasActive = !activeKeys.isEmpty
        if scrolling {
            activeKeys.insert(key)
            if !wasActive, let win = window {
                lockedWindow = win
                win.disableCursorRects()
            }
        } else {
            activeKeys.remove(key)
            if wasActive, activeKeys.isEmpty {
                if let win = lockedWindow ?? window {
                    win.enableCursorRects()
                }
                lockedWindow = nil
            }
        }
    }
}

/// Tunes the enclosing `NSScrollView` for responsive macOS trackpad scrolling by disabling
/// rubber-band bounce stalls at top/bottom bounds, locking predominant scroll axis, and
/// pausing expensive AppKit cursor-rect churn while live-scrolling.
private struct TrackpadScrollConfigurator: NSViewRepresentable {
    final class Coordinator {
        weak var configuredScrollView: NSScrollView?
        var observers: [NSObjectProtocol] = []

        deinit {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            if let sv = configuredScrollView {
                let id = ObjectIdentifier(sv)
                let win = sv.window
                Task { @MainActor in
                    ScrollCursorLock.shared.setScrolling(false, key: id, window: win)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.configuredScrollView == nil else { return }
        DispatchQueue.main.async {
            guard coordinator.configuredScrollView == nil else { return }
            var current: NSView? = nsView
            while let view = current {
                if let scrollView = view as? NSScrollView {
                    coordinator.configuredScrollView = scrollView
                    scrollView.verticalScrollElasticity = .none
                    scrollView.usesPredominantAxisScrolling = true
                    let id = ObjectIdentifier(scrollView)
                    let startObs = NotificationCenter.default.addObserver(
                        forName: NSScrollView.willStartLiveScrollNotification,
                        object: scrollView,
                        queue: .main,
                    ) { [weak scrollView] _ in
                        guard let scrollView else { return }
                        MainActor.assumeIsolated {
                            ScrollCursorLock.shared.setScrolling(true, key: id, window: scrollView.window)
                        }
                    }
                    let endObs = NotificationCenter.default.addObserver(
                        forName: NSScrollView.didEndLiveScrollNotification,
                        object: scrollView,
                        queue: .main,
                    ) { [weak scrollView] _ in
                        guard let scrollView else { return }
                        MainActor.assumeIsolated {
                            ScrollCursorLock.shared.setScrolling(false, key: id, window: scrollView.window)
                        }
                    }
                    coordinator.observers = [startObs, endObs]
                    break
                }
                current = view.superview
            }
        }
    }
}

/// Short-circuits upward `sizeThatFits` / `explicitAlignment` / `minSize` probing in SwiftUI.
/// Prevents `NSHostingView.updateWindowContentSizeExtremaIfNecessary` and nested `HStack`/`ZStack`
/// containers from re-walking deep `ScrollView` and `TrackTable` subtrees on every frame or scroll tick.
struct LayoutFirewall: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let childProposal = ProposedViewSize(bounds.size)
        for subview in subviews {
            subview.place(at: bounds.origin, anchor: .topLeading, proposal: childProposal)
        }
    }
}

/// Keeps warm hidden tabs mounted while preventing live window/panel resizes from re-laying out
/// their subtrees (`TrackTable`, `QuickPickTile` Liquid Glass, `CardRow`) until they become visible.
struct FrozenWhenInactiveLayout: Layout {
    let isActive: Bool

    struct Cache {
        var lastActiveSize: CGSize?
    }

    func makeCache(subviews _: Subviews) -> Cache {
        Cache()
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout Cache) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let targetSize: CGSize
        if isActive || cache.lastActiveSize == nil {
            targetSize = bounds.size
            cache.lastActiveSize = bounds.size
        } else {
            targetSize = cache.lastActiveSize ?? bounds.size
        }
        let childProposal = ProposedViewSize(targetSize)
        for subview in subviews {
            subview.place(at: bounds.origin, anchor: .topLeading, proposal: childProposal)
        }
    }
}

extension View {
    func trackpadScrollOptimized() -> some View {
        background(TrackpadScrollConfigurator())
    }

    func layoutFirewall() -> some View {
        LayoutFirewall { self }
    }

    func frozenWhenInactive(_ active: Bool) -> some View {
        FrozenWhenInactiveLayout(isActive: active) { self }
    }

    /// Smooth single-tree GPU opacity reveal on page/route switches without keeping
    /// the outgoing view hierarchy alive or shifting header artwork vertically.
    func pageEntrance<Key: Equatable>(key: Key, duration: Double = 0.16) -> some View {
        modifier(PageEntranceModifier(key: key, duration: duration))
    }
}

private struct PageEntranceModifier<Key: Equatable>: ViewModifier {
    let key: Key
    let duration: Double

    @State private var isRevealed = false
    @State private var revealToken = 0

    func body(content: Content) -> some View {
        content
            .opacity(isRevealed ? 1 : 0)
            .onAppear {
                triggerReveal()
            }
            .onChange(of: key) { _, _ in
                triggerReveal()
            }
    }

    private func triggerReveal() {
        revealToken &+= 1
        let token = revealToken
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            isRevealed = false
        }
        // Defer one run-loop turn so CoreAnimation commits the starting frame after SwiftUI
        // finishes mounting the new page, preserving the full curve without stalling frame 0.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard token == revealToken else { return }
                withAnimation(.easeOut(duration: duration)) {
                    isRevealed = true
                }
            }
        }
    }
}
