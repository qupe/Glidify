//
//  MacOSCompat.swift
//  Glidify
//
//  Centralized macOS 15 (Sequoia) compatibility layer.
//  On macOS 26+ (Tahoe/27), native Liquid Glass and Tahoe scroll/safe-area APIs run unchanged.
//  On macOS 15 (or when launched with `--force-sequoia-ui` for visual QA), surfaces fall back
//  to calibrated system blur (`NSVisualEffectView` / `.ultraThinMaterial`) with crisp hairline borders.
//

import AppKit
import Observation
import SwiftUI

nonisolated enum GlidifyPlatform {
    /// Visual QA flag allowing macOS 26/27 machines to preview the exact macOS 15 blur fallback.
    static let forceSequoiaUI: Bool = CommandLine.arguments.contains("--force-sequoia-ui")

    static var supportsLiquidGlass: Bool {
        if forceSequoiaUI {
            return false
        }
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }
}

// MARK: - AppKit Adaptive Glass / Blur Factory

enum GlidifyGlassStyle {
    case regular
    case clear
}

@MainActor
enum GlidifyAppKitGlass {
    /// Creates an `NSGlassEffectView` on macOS 26+ (unless `--force-sequoia-ui` is active),
    /// or a styled `NSVisualEffectView` blur fallback on macOS 15 Sequoia.
    static func makeView(
        cornerRadius: CGFloat,
        style: GlidifyGlassStyle = .regular,
        fallbackMaterial: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .withinWindow,
        isDark: Bool? = nil,
    ) -> NSView {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = (style == .clear) ? .clear : .regular
            glass.cornerRadius = cornerRadius
            glass.wantsLayer = true
            return glass
        }
        let vev = NSVisualEffectView()
        vev.material = fallbackMaterial
        vev.blendingMode = blendingMode
        vev.state = .active
        vev.wantsLayer = true
        vev.layer?.cornerRadius = cornerRadius
        vev.layer?.cornerCurve = .continuous
        vev.layer?.masksToBounds = true
        if let isDark {
            vev.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            vev.layer?.borderWidth = 0.75
            vev.layer?.borderColor = (isDark ? NSColor.white : NSColor.black)
                .withAlphaComponent(isDark ? 0.14 : 0.10)
                .cgColor
        }
        return vev
    }
}

// MARK: - SwiftUI Visual Effect Fallback

struct GlidifyVisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .headerView
    var blendingMode: NSVisualEffectView.BlendingMode = .withinWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context _: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

// MARK: - SwiftUI Glass / Edge / Safe Area Modifiers

struct GlidifyGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    var interactive: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            if let tint {
                content.glassEffect(
                    interactive ? .regular.tint(tint).interactive() : .regular.tint(tint),
                    in: shape,
                )
            } else {
                content.glassEffect(
                    interactive ? .regular.interactive() : .regular,
                    in: shape,
                )
            }
        } else {
            let isDark = colorScheme == .dark
            let baseTint = tint ?? (isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.07))
            content
                .background {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(shape.fill(baseTint))
                        .overlay(
                            shape.strokeBorder(
                                (isDark ? Color.white : Color.black).opacity(isDark ? 0.14 : 0.14),
                                lineWidth: 0.75,
                            ),
                        )
                }
        }
    }
}

extension View {
    func glidifyGlassSurface<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false,
    ) -> some View {
        modifier(GlidifyGlassSurfaceModifier(shape: shape, tint: tint, interactive: interactive))
    }

    @ViewBuilder
    func glidifyScrollEdgeHardTop() -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            self
        }
    }

    @ViewBuilder
    func glidifyScrollEdgeSoftTop() -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    @ViewBuilder
    func glidifySafeAreaBarTop<Bar: View>(
        @ViewBuilder content: () -> Bar,
    ) -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            safeAreaBar(edge: .top, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: .top, spacing: 0) {
                content()
                    .background(
                        GlidifyVisualEffectBackdrop(material: .headerView, blendingMode: .withinWindow),
                    )
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.10))
                            .frame(height: 0.75)
                    }
            }
        }
    }
}

struct GlidifyGlassContainer<Content: View>: View {
    var spacing: CGFloat = 0
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            GlassEffectContainer(spacing: spacing, content: content)
        } else {
            content()
        }
    }
}

// MARK: - macOS 15 Compatible Observation Stream (Replaces Swift 6.2 `Observations`)

/// Streams changes to an `@Observable` expression on macOS 15+, using native `Observations`
/// on macOS 26+ or a lightweight `withObservationTracking` loop on macOS 15.
@MainActor
func glidifyObserve<T: Sendable>(
    _ getter: @escaping @MainActor () -> T,
) -> AsyncStream<T> {
    AsyncStream { continuation in
        let cancelled = OSAllocatedLockBox(initialState: false)
        continuation.onTermination = { _ in
            cancelled.set(true)
        }

        let tracker = GlidifyObservationTracker(getter: getter, continuation: continuation, cancelled: cancelled)
        tracker.trackNext()
    }
}

@MainActor
private final class GlidifyObservationTracker<T: Sendable> {
    let getter: @MainActor () -> T
    let continuation: AsyncStream<T>.Continuation
    let cancelled: OSAllocatedLockBox

    init(
        getter: @escaping @MainActor () -> T,
        continuation: AsyncStream<T>.Continuation,
        cancelled: OSAllocatedLockBox,
    ) {
        self.getter = getter
        self.continuation = continuation
        self.cancelled = cancelled
    }

    func trackNext() {
        guard !cancelled.get() else {
            continuation.finish()
            return
        }
        let value = withObservationTracking {
            getter()
        } onChange: {
            Task { @MainActor in
                guard !self.cancelled.get() else { return }
                self.trackNext()
            }
        }
        continuation.yield(value)
    }
}

private nonisolated final class OSAllocatedLockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool

    init(initialState: Bool) {
        flag = initialState
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func set(_ value: Bool) {
        lock.lock()
        flag = value
        lock.unlock()
    }
}
