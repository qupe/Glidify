//
//  InteractiveStyles.swift
//  Spotifly
//
//  Shared hover-interactive styles for cards and clickable artist/album metadata links
//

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
        let needsSat = !isHovering && artworkSaturation < 0.999
        let needsBri = isHovering && !configuration.isPressed
        configuration.label
            .modifier(OptionalSaturationModifier(saturation: needsSat ? artworkSaturation : nil))
            .scaleEffect(configuration.isPressed ? 0.97 : (isHovering ? 1.035 : 1.0))
            .modifier(OptionalBrightnessModifier(brightness: needsBri ? 0.03 : 0))
            .contentShape(.rect(cornerRadius: 10))
            .onHover { isHovering = $0 }
            .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isHovering)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct OptionalSaturationModifier: ViewModifier {
    let saturation: Double?
    func body(content: Content) -> some View {
        if let saturation {
            content.saturation(saturation)
        } else {
            content
        }
    }
}

private struct OptionalBrightnessModifier: ViewModifier {
    let brightness: Double
    func body(content: Content) -> some View {
        if brightness > 0 {
            content.brightness(brightness)
        } else {
            content
        }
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

/// Tunes the enclosing `NSScrollView` for responsive macOS trackpad scrolling by disabling
/// rubber-band bounce stalls at top/bottom bounds and locking predominant scroll axis.
private struct TrackpadScrollConfigurator: NSViewRepresentable {
    final class Coordinator {
        weak var configuredScrollView: NSScrollView?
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
