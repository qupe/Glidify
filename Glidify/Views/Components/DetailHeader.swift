//
//  DetailHeader.swift
//  Spotifly
//
//  The head of a list's page: its art, kind, title, a line about it, and what can be done with it
//

import SwiftUI

/// The redesign's detail header (`plans/done/redesign-favorites.md`): 132 pt art beside the kind,
/// the title, a metadata line and the page's actions, stacked under the art below 520 pt.
struct DetailHeader<Art: View, Metadata: View, Actions: View>: View {
    let kind: String
    let title: String
    var description: String?
    @ViewBuilder var art: Art
    @ViewBuilder var metadata: Metadata
    @ViewBuilder var actions: Actions

    /// The side of the art.
    private static var artSize: CGFloat {
        132
    }

    private nonisolated enum LayoutTier: Equatable {
        case narrow
        case regular
        case wide

        init(width: CGFloat) {
            if width < 520 {
                self = .narrow
            } else if width >= 1040 {
                self = .wide
            } else {
                self = .regular
            }
        }
    }

    @State private var tier: LayoutTier = .regular

    var body: some View {
        let s = UIScaleState.shared.scale
        let isNarrow = tier == .narrow
        let isWide = tier == .wide
        let artSize: CGFloat = ((isWide ? 156 : Self.artSize) * s).rounded()
        let layout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12 * s))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: (isWide ? 26 : 22) * s))

        layout {
            art
                .frame(width: artSize, height: artSize)

            VStack(alignment: .leading, spacing: 0) {
                Text(kind)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: ((isNarrow ? 24 : (isWide ? 34 : 30)) * s).rounded(), weight: .bold))
                    .lineLimit(2)
                    .padding(.top, 2 * s)
                    .padding(.bottom, 4 * s)
                if let description, !description.isEmpty {
                    Text(description)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.bottom, 2 * s)
                }
                metadata
                    .foregroundStyle(.secondary)
                HStack(spacing: 8 * s) {
                    actions
                }
                .controlSize(.large)
                .padding(.top, 12 * s)
            }
        }
        .padding(.horizontal, (isNarrow ? 20 : (isWide ? 36 : 28)) * s)
        .padding(.top, 16 * s)
        .padding(.bottom, (isNarrow ? 16 : (isWide ? 20 : 18)) * s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: LayoutTier.self) { LayoutTier(width: $0.size.width) } action: { tier = $0 }
    }
}

/// The header's playback buttons: Abspielen, prominent, and Zufällig where the page has it.
struct PlayAndShuffleButtons: View {
    let play: () -> Void
    var shuffle: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var isPlayHovered = false
    @State private var isShuffleHovered = false

    private var accentState: AccentColorState { .shared }

    var body: some View {
        Button(action: play) {
            Label("detail.play", systemImage: "play.fill")
                .foregroundStyle(accentState.option.contrastingForeground(for: colorScheme))
        }
        .buttonStyle(.borderedProminent)
        .scaleEffect(isPlayHovered ? 1.04 : 1.0)
        .brightness(isPlayHovered ? 0.05 : 0)
        .animation(.spring(response: 0.24, dampingFraction: 0.72), value: isPlayHovered)
        .onHover { isPlayHovered = $0 }

        if let shuffle {
            Button(action: shuffle) {
                Label("detail.shuffle", systemImage: "shuffle")
            }
            .buttonStyle(.bordered)
            .scaleEffect(isShuffleHovered ? 1.04 : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: isShuffleHovered)
            .onHover { isShuffleHovered = $0 }
        }
    }
}

/// The header's toggle for whether the page's subject is in the library: off, it adds; on, it
/// asks the page to confirm the removal.
struct LibraryToggleButton: View {
    let isOn: Bool
    var onTitle: LocalizedStringKey = "detail.in_library"
    var offTitle: LocalizedStringKey = "detail.add_to_library"
    let add: () -> Void
    let confirmRemoval: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: isOn ? confirmRemoval : add) {
            Label(isOn ? onTitle : offTitle, systemImage: isOn ? "checkmark" : "plus")
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.bordered)
        .scaleEffect(isHovered ? 1.04 : 1.0)
        .animation(.spring(response: 0.24, dampingFraction: 0.72), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

/// Atmospheric palette backdrop for detail page headers (artist / album / playlist), fading cleanly
/// to transparent at the bottom edge so content below integrates seamlessly.
struct DetailHeaderBackdrop: View {
    let palette: [Color]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let c0 = palette.indices.contains(0) ? palette[0] : ArtworkColorExtractor.defaultPalette[0]
        let c1 = palette.indices.contains(1) ? palette[1] : ArtworkColorExtractor.defaultPalette[1]
        let c2 = palette.indices.contains(2) ? palette[2] : ArtworkColorExtractor.defaultPalette[2]
        let c3 = palette.indices.contains(3) ? palette[3] : ArtworkColorExtractor.defaultPalette[3]

        let l0 = ArtworkColorExtractor.luminousVariant(of: c0)
        let l1 = ArtworkColorExtractor.luminousVariant(of: c1)
        let l2 = ArtworkColorExtractor.luminousVariant(of: c2)

        ZStack {
            LinearGradient(
                colors: [
                    c0.opacity(isDark ? 0.78 : 0.36),
                    c1.opacity(isDark ? 0.58 : 0.25),
                    c3.opacity(isDark ? 0.34 : 0.14),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing,
            )

            RadialGradient(
                colors: [l0.opacity(isDark ? 0.46 : 0.34), l0.opacity(isDark ? 0.14 : 0.10), .clear],
                center: UnitPoint(x: 0.16, y: 0.42),
                startRadius: 0,
                endRadius: 340,
            )
            .blendMode(isDark ? .screen : .normal)

            RadialGradient(
                colors: [l1.opacity(isDark ? 0.38 : 0.28), l2.opacity(isDark ? 0.14 : 0.10), .clear],
                center: UnitPoint(x: 0.76, y: 0.30),
                startRadius: 0,
                endRadius: 400,
            )
            .blendMode(isDark ? .screen : .normal)

            if isDark {
                LinearGradient(
                    colors: [Color.black.opacity(0.08), Color.black.opacity(0.28)],
                    startPoint: .top,
                    endPoint: .bottom,
                )
            } else {
                LinearGradient(
                    colors: [Color.white.opacity(0.18), Color.white.opacity(0.45)],
                    startPoint: .top,
                    endPoint: .bottom,
                )
            }
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .white, location: 0.0),
                    .init(color: .white.opacity(isDark ? 0.86 : 0.90), location: 0.60),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom,
            ),
        )
        .drawingGroup()
        .animation(.easeInOut(duration: 0.65), value: palette)
    }
}

private struct LibraryLeadingInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var libraryLeadingInset: CGFloat {
        get { self[LibraryLeadingInsetKey.self] }
        set { self[LibraryLeadingInsetKey.self] = newValue }
    }
}

extension View {
    /// Places an atmospheric header backdrop behind a detail page's top section, extending cleanly
    /// behind the native macOS 26 toolbar to the right of any docked library column.
    func detailHeaderBackdrop(_ palette: [Color], height: CGFloat = 315, leadingInset: CGFloat = 0) -> some View {
        background(alignment: .top) {
            DetailHeaderBackdrop(palette: palette)
                .frame(height: height)
                .padding(.leading, leadingInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea(.all, edges: .top)
                .allowsHitTesting(false)
                .transaction { $0.animation = nil }
        }
    }
}
