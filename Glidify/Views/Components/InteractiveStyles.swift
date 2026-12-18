//
//  InteractiveStyles.swift
//  Spotifly
//
//  Shared hover-interactive styles for cards and clickable artist/album metadata links
//

import AppKit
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
                    win.resetCursorRects()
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

extension View {
    func trackpadScrollOptimized() -> some View {
        background(TrackpadScrollConfigurator())
    }
}
