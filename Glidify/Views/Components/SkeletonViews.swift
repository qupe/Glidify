//
//  SkeletonViews.swift
//  Spotifly
//
//  Unified shimmer skeleton placeholders for every loading surface across the app.
//

import SwiftUI

// MARK: - Shimmer Effect

private struct SkeletonShimmerModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var phase: CGFloat = -1.2

    private var shimmerEnabled: Bool {
        !reduceMotion && AppRenderLifecycle.shared.isWindowVisible
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if shimmerEnabled {
                    GeometryReader { geo in
                        let width = max(geo.size.width, 60)
                        let highlight: Color = colorScheme == .dark ? .white : .primary
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: highlight.opacity(colorScheme == .dark ? 0.14 : 0.07), location: 0.45),
                                .init(color: highlight.opacity(colorScheme == .dark ? 0.22 : 0.13), location: 0.50),
                                .init(color: highlight.opacity(colorScheme == .dark ? 0.14 : 0.07), location: 0.55),
                                .init(color: .clear, location: 1.0),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing,
                        )
                        .frame(width: width * 1.4)
                        .offset(x: phase * width * 1.4)
                        .blendMode(colorScheme == .dark ? .plusLighter : .normal)
                    }
                    .mask(content)
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: shimmerEnabled, initial: true) { _, enabled in
                if enabled {
                    phase = -1.2
                    withAnimation(.linear(duration: 1.35).repeatForever(autoreverses: false)) {
                        phase = 1.4
                    }
                } else {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        phase = -1.2
                    }
                }
            }
    }
}

extension View {
    func skeletonShimmer() -> some View {
        modifier(SkeletonShimmerModifier())
    }
}

struct SkeletonBone: View {
    var cornerRadius: CGFloat = 6
    var tint: Color = Color.primary.opacity(0.085)

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(tint)
            .skeletonShimmer()
    }
}

// MARK: - Artwork Shimmer

struct ArtworkShimmerPlaceholder: View {
    let size: CGFloat
    let shape: AnyShape
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    var body: some View {
        Color.primary.opacity(isPulsing ? 0.14 : 0.075)
            .frame(width: size, height: size)
            .clipShape(shape)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                    isPulsing = true
                }
            }
    }
}

// MARK: - Detail Header & Table Skeletons

struct DetailPageSkeleton: View {
    var circularArtwork: Bool = false
    var showTrackRows: Bool = true
    var columns: Set<TrackTableColumn> = [.number]
    var headerBottomExtraPadding: CGFloat = 0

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
        let artSize: CGFloat = ((isWide ? 156 : 132) * s).rounded()
        let titleHeight: CGFloat = ((isNarrow ? 24 : (isWide ? 34 : 30)) * s).rounded()
        let headerLayout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12 * s))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: (isWide ? 26 : 22) * s))

        VStack(alignment: .leading, spacing: 0) {
            headerLayout {
                Group {
                    if circularArtwork {
                        Circle()
                            .fill(Color.primary.opacity(0.09))
                            .skeletonShimmer()
                    } else {
                        SkeletonBone(cornerRadius: 10)
                    }
                }
                .frame(width: artSize, height: artSize)

                VStack(alignment: .leading, spacing: 0) {
                    SkeletonBone(cornerRadius: 5)
                        .frame(width: 68 * s, height: 13 * s)
                    SkeletonBone(cornerRadius: 8)
                        .frame(width: (isNarrow ? 210 : (isWide ? 290 : 245)) * s, height: titleHeight)
                        .padding(.top, 2 * s)
                        .padding(.bottom, 4 * s)
                    if !circularArtwork {
                        SkeletonBone(cornerRadius: 5)
                            .frame(width: (isNarrow ? 190 : 230) * s, height: 13 * s)
                    }
                    HStack(spacing: 8 * s) {
                        SkeletonBone(cornerRadius: 16)
                            .frame(width: 82 * s, height: 32 * s)
                        if !circularArtwork {
                            SkeletonBone(cornerRadius: 16)
                                .frame(width: 96 * s, height: 32 * s)
                        }
                        SkeletonBone(cornerRadius: 16)
                            .frame(width: 104 * s, height: 32 * s)
                    }
                    .padding(.top, 12 * s)
                }
            }
            .padding(.horizontal, (isNarrow ? 20 : (isWide ? 36 : 28)) * s)
            .padding(.top, 16 * s)
            .padding(.bottom, (isNarrow ? 16 : (isWide ? 20 : 18)) * s)
            .padding(.bottom, headerBottomExtraPadding)
            .frame(maxWidth: .infinity, alignment: .leading)

            if showTrackRows {
                TrackTableSkeleton(
                    rows: 26,
                    showArtwork: true,
                    columns: columns,
                    showHeaderBar: true,
                    style: .trackTable,
                )
            } else {
                // Artist page layout: "Popular" + "Show more" + 5 rows, then "Discography" picker + album grid
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        SkeletonBone(cornerRadius: 6)
                            .frame(width: 96 * s, height: 22 * s)
                        Spacer()
                        SkeletonBone(cornerRadius: 6)
                            .frame(width: 74 * s, height: 14 * s)
                    }
                    .padding(.horizontal, 28 * s)
                    .padding(.top, 24 * s)
                    .padding(.bottom, 10 * s)

                    TrackTableSkeleton(
                        rows: 5,
                        showArtwork: true,
                        columns: [.number, .plays],
                        showHeaderBar: false,
                        style: .artistPopular,
                    )

                    HStack {
                        SkeletonBone(cornerRadius: 6)
                            .frame(width: 136 * s, height: 22 * s)
                        Spacer()
                        SkeletonBone(cornerRadius: 10)
                            .frame(width: 240 * s, height: 24 * s)
                    }
                    .padding(.horizontal, 28 * s)
                    .padding(.top, 24 * s)
                    .padding(.bottom, 10 * s)

                    CardGridSkeleton(count: 24, cardSize: 150)
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: LayoutTier.self) { LayoutTier(width: $0.size.width) } action: { tier = $0 }
    }
}

enum TrackTableSkeletonStyle {
    case trackTable
    case artistPopular
}

struct TrackTableSkeleton: View {
    var rows: Int = 26
    var showArtwork: Bool = true
    var columns: Set<TrackTableColumn> = [.number]
    var showHeaderBar: Bool = false
    var style: TrackTableSkeletonStyle = .trackTable

    private static let titleWidths: [CGFloat] = [190, 240, 160, 215, 260, 175, 225, 195, 210, 170, 235, 185]
    private static let subtitleWidths: [CGFloat] = [120, 145, 105, 130, 155, 115, 135, 125, 140, 110, 150, 118]
    private static let albumWidths: [CGFloat] = [135, 180, 150, 115, 195, 160, 140, 170, 125, 155]
    private static let playWidths: [CGFloat] = [66, 78, 60, 72, 84, 64, 74, 70]

    var body: some View {
        let s = UIScaleState.shared.scale

        VStack(alignment: .leading, spacing: 0) {
            if showHeaderBar, style == .trackTable {
                HStack(spacing: 12 * s) {
                    if columns.contains(.number) {
                        SkeletonBone(cornerRadius: 3)
                            .frame(width: 14 * s, height: 10 * s)
                            .frame(width: 34 * s, alignment: .trailing)
                    }

                    SkeletonBone(cornerRadius: 3)
                        .frame(width: 38 * s, height: 10 * s)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if columns.contains(.album) {
                        SkeletonBone(cornerRadius: 3)
                            .frame(width: 44 * s, height: 10 * s)
                            .frame(minWidth: 120 * s, maxWidth: 340 * s, alignment: .leading)
                    }

                    if columns.contains(.added) {
                        SkeletonBone(cornerRadius: 3)
                            .frame(width: 56 * s, height: 10 * s)
                            .frame(width: 112 * s, alignment: .leading)
                    }

                    if columns.contains(.plays) {
                        SkeletonBone(cornerRadius: 3)
                            .frame(width: 42 * s, height: 10 * s)
                            .frame(width: 124 * s, alignment: .trailing)

                        Spacer(minLength: 16 * s)
                            .frame(maxWidth: .infinity)
                    }

                    SkeletonBone(cornerRadius: 3)
                        .frame(width: 44 * s, height: 10 * s)
                        .frame(width: 52 * s, alignment: .trailing)

                    Spacer()
                        .frame(width: 52 * s)
                }
                .padding(.horizontal, 22 * s)
                .padding(.vertical, 7 * s)
                .opacity(0.65)

                Divider()
                    .opacity(0.6)
            }

            let rowHorizontalPadding: CGFloat = style == .artistPopular ? 12 : 10 * s
            let rowVerticalPadding: CGFloat = style == .artistPopular ? 6 * s : 5 * s
            let outerHorizontalPadding: CGFloat = style == .artistPopular ? 16 : 12
            let outerVerticalPadding: CGFloat = style == .artistPopular ? 0 : 8
            let numberColWidth: CGFloat = style == .artistPopular ? 26 * s : 34 * s
            let artSize: CGFloat = style == .artistPopular ? (38 * s).rounded() : (32 * s).rounded()
            let titleSpacing: CGFloat = style == .artistPopular ? 12 * s : 10 * s
            let durationColWidth: CGFloat = style == .artistPopular ? 48 * s : 52 * s
            let actionsColWidth: CGFloat = style == .artistPopular ? 56 : 56 * s

            VStack(spacing: 2) {
                ForEach(0 ..< rows, id: \.self) { index in
                    let fade = max(0.32, 1.0 - Double(index) * 0.025)
                    HStack(spacing: 12 * s) {
                        if columns.contains(.number) || style == .artistPopular {
                            SkeletonBone(cornerRadius: 4)
                                .frame(width: 16 * s, height: 11 * s)
                                .frame(width: numberColWidth, alignment: .trailing)
                        }

                        HStack(spacing: titleSpacing) {
                            if showArtwork {
                                SkeletonBone(cornerRadius: style == .artistPopular ? 5 : 4)
                                    .frame(width: artSize, height: artSize)
                            }

                            VStack(alignment: .leading, spacing: style == .artistPopular ? 2 : 3) {
                                SkeletonBone(cornerRadius: 4)
                                    .frame(width: Self.titleWidths[index % Self.titleWidths.count] * s, height: 13 * s)
                                SkeletonBone(cornerRadius: 4)
                                    .frame(width: Self.subtitleWidths[index % Self.subtitleWidths.count] * s, height: 11 * s)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, style == .artistPopular ? 0 : 3)
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if style == .trackTable, columns.contains(.album) {
                            SkeletonBone(cornerRadius: 4)
                                .frame(width: Self.albumWidths[index % Self.albumWidths.count] * s, height: 12 * s)
                                .frame(minWidth: 120 * s, maxWidth: 340 * s, alignment: .leading)
                        }

                        if style == .trackTable, columns.contains(.added) {
                            SkeletonBone(cornerRadius: 4)
                                .frame(width: 78 * s, height: 11 * s)
                                .frame(width: 112 * s, alignment: .leading)
                        }

                        if columns.contains(.plays) || style == .artistPopular {
                            SkeletonBone(cornerRadius: 4)
                                .frame(width: Self.playWidths[index % Self.playWidths.count] * s, height: 11 * s)
                                .frame(width: 124 * s, alignment: .trailing)

                            Spacer(minLength: 16 * s)
                                .frame(maxWidth: .infinity)
                        }

                        SkeletonBone(cornerRadius: 4)
                            .frame(width: 36 * s, height: 11 * s)
                            .frame(width: durationColWidth, alignment: .trailing)

                        HStack(spacing: 6) {
                            SkeletonBone(cornerRadius: 7)
                                .frame(width: 14, height: 14)
                                .frame(width: 24, height: 24)
                            SkeletonBone(cornerRadius: 3)
                                .frame(width: 14, height: 5)
                                .frame(width: 24, height: 24)
                        }
                        .frame(width: actionsColWidth, alignment: .trailing)
                    }
                    .padding(.horizontal, rowHorizontalPadding)
                    .padding(.vertical, rowVerticalPadding)
                    .opacity(fade)
                }
            }
            .padding(.horizontal, outerHorizontalPadding)
            .padding(.vertical, outerVerticalPadding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shelf & Card Grid Skeletons

struct CardShelfSkeleton: View {
    var count: Int = 6
    var cardSize: CGFloat = 150
    var circular: Bool = false

    var body: some View {
        let s = UIScaleState.shared.scale
        let scaledCard = (cardSize * s).rounded()

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 16 * s) {
                ForEach(0 ..< count, id: \.self) { index in
                    VStack(alignment: circular ? .center : .leading, spacing: 8 * s) {
                        Group {
                            if circular {
                                Circle()
                                    .fill(Color.primary.opacity(0.085))
                                    .skeletonShimmer()
                            } else {
                                SkeletonBone(cornerRadius: 8)
                            }
                        }
                        .frame(width: scaledCard, height: scaledCard)

                        SkeletonBone(cornerRadius: 5)
                            .frame(width: scaledCard * 0.74, height: 13 * s)
                        if !circular {
                            SkeletonBone(cornerRadius: 4)
                                .frame(width: scaledCard * 0.44, height: 10 * s)
                        }
                    }
                    .opacity(max(0.40, 1.0 - Double(index) * 0.08))
                }
            }
            .padding(.horizontal, 28 * s)
            .padding(.vertical, 10 * s)
        }
        .disabled(true)
    }
}

struct CardGridSkeleton: View {
    var count: Int = 24
    var cardSize: CGFloat = 150

    var body: some View {
        let s = UIScaleState.shared.scale
        let scaledCard = (cardSize * s).rounded()

        LazyVGrid(columns: [GridItem(.adaptive(minimum: 156 * s, maximum: 196 * s), spacing: 18 * s, alignment: .top)], spacing: 18 * s) {
            ForEach(0 ..< count, id: \.self) { index in
                VStack(spacing: 8) {
                    SkeletonBone(cornerRadius: 8)
                        .frame(width: scaledCard, height: scaledCard)
                    VStack(alignment: .leading, spacing: 4) {
                        SkeletonBone(cornerRadius: 5)
                            .frame(width: scaledCard * 0.76, height: 13 * s)
                        SkeletonBone(cornerRadius: 4)
                            .frame(width: scaledCard * 0.34, height: 10 * s)
                    }
                    .frame(width: scaledCard, alignment: .leading)
                }
                .frame(maxWidth: .infinity)
                .opacity(max(0.38, 1.0 - Double(index) * 0.022))
            }
        }
        .padding(.horizontal, 28 * s)
        .padding(.vertical, 10 * s)
    }
}

struct StartpageTopTracksSkeleton: View {
    var count: Int = 10

    private static let titleWidths: [CGFloat] = [130, 165, 145, 120, 155, 140, 150, 125, 160, 138]
    private static let artistWidths: [CGFloat] = [85, 110, 95, 80, 105, 90, 100, 82, 112, 88]

    var body: some View {
        let s = UIScaleState.shared.scale
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260 * s, maximum: 440 * s), spacing: 16 * s)], spacing: 2 * s) {
            ForEach(0 ..< count, id: \.self) { index in
                HStack(spacing: 10 * s) {
                    SkeletonBone(cornerRadius: 4)
                        .frame(width: 18 * s, height: 12 * s)
                    SkeletonBone(cornerRadius: 4)
                        .frame(width: 36 * s, height: 36 * s)
                    VStack(alignment: .leading, spacing: 4 * s) {
                        SkeletonBone(cornerRadius: 5)
                            .frame(width: Self.titleWidths[index % Self.titleWidths.count] * s, height: 12 * s)
                        SkeletonBone(cornerRadius: 4)
                            .frame(width: Self.artistWidths[index % Self.artistWidths.count] * s, height: 10 * s)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6 * s)
                .padding(.horizontal, 8 * s)
                .overlay(alignment: .bottom) {
                    Divider().opacity(0.45)
                }
                .opacity(max(0.42, 1.0 - Double(index) * 0.05))
            }
        }
        .padding(.horizontal, 28 * s)
    }
}

struct StartpageSkeleton: View {
    var body: some View {
        let s = UIScaleState.shared.scale
        VStack(alignment: .leading, spacing: 0) {
            // Recently Played
            SkeletonBone(cornerRadius: 6)
                .frame(width: 170 * s, height: 22 * s)
                .padding(.horizontal, 28 * s)
                .padding(.top, 24 * s)
                .padding(.bottom, 10 * s)
            CardShelfSkeleton(count: 8, cardSize: 150)

            // Your Top Tracks + range picker
            HStack {
                SkeletonBone(cornerRadius: 6)
                    .frame(width: 155 * s, height: 22 * s)
                Spacer()
                SkeletonBone(cornerRadius: 10)
                    .frame(width: 245 * s, height: 24 * s)
            }
            .padding(.horizontal, 28 * s)
            .padding(.top, 24 * s)
            .padding(.bottom, 10 * s)
            StartpageTopTracksSkeleton(count: 10)

            // Your Top Artists
            SkeletonBone(cornerRadius: 6)
                .frame(width: 160 * s, height: 22 * s)
                .padding(.horizontal, 28 * s)
                .padding(.top, 24 * s)
                .padding(.bottom, 10 * s)
            CardShelfSkeleton(count: 8, cardSize: 130, circular: true)

            // Your Playlists
            HStack {
                SkeletonBone(cornerRadius: 6)
                    .frame(width: 145 * s, height: 22 * s)
                Spacer()
                SkeletonBone(cornerRadius: 5)
                    .frame(width: 68 * s, height: 14 * s)
            }
            .padding(.horizontal, 28 * s)
            .padding(.top, 24 * s)
            .padding(.bottom, 10 * s)
            CardShelfSkeleton(count: 8, cardSize: 150)
        }
        .padding(.bottom, 24 * s)
    }
}

// MARK: - Library Sidebar List Skeleton

struct LibraryListSkeleton: View {
    let isCompact: Bool
    var circularArtwork: Bool = false

    private static let nameWidths: [CGFloat] = [115, 140, 96, 130, 108, 135, 92, 122]
    private static let subWidths: [CGFloat] = [74, 92, 68, 86, 78, 88, 64, 82]

    var body: some View {
        let s = UIScaleState.shared.scale
        let artworkSize = ((isCompact ? 50 : 49) * s).rounded()

        VStack(spacing: 0) {
            if !isCompact {
                SkeletonBone(cornerRadius: 8)
                    .frame(height: 22)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
            }

            ScrollView {
                LazyVStack(spacing: isCompact ? 6 : 2) {
                    ForEach(0 ..< 24, id: \.self) { index in
                        let fade = max(0.32, 1.0 - Double(index) * 0.024)
                        if isCompact {
                            Group {
                                if circularArtwork {
                                    Circle()
                                        .fill(Color.primary.opacity(0.085))
                                        .skeletonShimmer()
                                } else {
                                    SkeletonBone(cornerRadius: 8)
                                }
                            }
                            .frame(width: artworkSize, height: artworkSize)
                            .frame(maxWidth: .infinity)
                            .frame(height: artworkSize + 14)
                            .opacity(fade)
                        } else {
                            HStack(spacing: 11) {
                                Group {
                                    if circularArtwork {
                                        Circle()
                                            .fill(Color.primary.opacity(0.085))
                                            .skeletonShimmer()
                                    } else {
                                        SkeletonBone(cornerRadius: 8)
                                    }
                                }
                                .frame(width: artworkSize, height: artworkSize)

                                VStack(alignment: .leading, spacing: 4) {
                                    SkeletonBone(cornerRadius: 5)
                                        .frame(width: Self.nameWidths[index % Self.nameWidths.count] * s, height: 13.5)
                                    SkeletonBone(cornerRadius: 4)
                                        .frame(width: Self.subWidths[index % Self.subWidths.count] * s, height: 11)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, minHeight: artworkSize + 12, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .opacity(fade)
                        }
                    }
                }
                .padding(.horizontal, isCompact ? 6 : 8)
                .padding(.top, isCompact ? 4 : 2)
                .padding(.bottom, 8)
            }
            .scrollIndicators(.never)
            .disabled(true)
        }
    }
}

// MARK: - Search Skeleton

struct SearchResultsSkeleton: View {
    var body: some View {
        let s = UIScaleState.shared.scale
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SkeletonBone(cornerRadius: 10)
                    .frame(width: 340 * s, height: 24 * s)
                    .padding(.horizontal, 28 * s)
                    .padding(.top, 14 * s)

                SkeletonBone(cornerRadius: 6)
                    .frame(width: 96 * s, height: 22 * s)
                    .padding(.horizontal, 28 * s)
                    .padding(.top, 24 * s)
                    .padding(.bottom, 10 * s)
                TrackTableSkeleton(
                    rows: 5,
                    showArtwork: true,
                    columns: [.number, .album],
                    showHeaderBar: false,
                    style: .trackTable,
                )

                SkeletonBone(cornerRadius: 6)
                    .frame(width: 110 * s, height: 22 * s)
                    .padding(.horizontal, 28 * s)
                    .padding(.top, 24 * s)
                    .padding(.bottom, 10 * s)
                CardShelfSkeleton(count: 10, cardSize: 120, circular: true)

                SkeletonBone(cornerRadius: 6)
                    .frame(width: 110 * s, height: 22 * s)
                    .padding(.horizontal, 28 * s)
                    .padding(.top, 24 * s)
                    .padding(.bottom, 10 * s)
                CardShelfSkeleton(count: 10, cardSize: 140)
            }
            .padding(.bottom, 24 * s)
        }
        .disabled(true)
    }
}

// MARK: - Lyrics & Insight Skeletons

struct LyricsSkeleton: View {
    var compact: Bool = false

    private static let lineWidths: [CGFloat] = [260, 340, 210, 310, 285, 230, 325, 195]

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 14 : 22) {
            ForEach(0 ..< (compact ? 6 : 8), id: \.self) { index in
                let rawWidth = Self.lineWidths[index % Self.lineWidths.count]
                let width = compact ? rawWidth * 0.56 : rawWidth
                SkeletonBone(
                    cornerRadius: compact ? 7 : 10,
                    tint: .white.opacity(index == 1 ? 0.16 : 0.09),
                )
                .frame(width: width, height: compact ? 20 : 28)
                .opacity(max(0.28, 1.0 - Double(index) * 0.09))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, compact ? 14 : 24)
        .padding(.vertical, compact ? 16 : 36)
    }
}

struct InsightTextSkeleton: View {
    var lines: Int = 2
    private static let widths: [CGFloat] = [210, 165, 190]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(0 ..< lines, id: \.self) { index in
                SkeletonBone(cornerRadius: 4, tint: .white.opacity(0.14))
                    .frame(width: Self.widths[index % Self.widths.count], height: 11)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Load More Skeleton

struct LoadMoreSkeletonRow: View {
    var body: some View {
        HStack(spacing: 11) {
            SkeletonBone(cornerRadius: 6)
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 5) {
                SkeletonBone(cornerRadius: 5)
                    .frame(width: 120, height: 12)
                SkeletonBone(cornerRadius: 4)
                    .frame(width: 78, height: 10)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .opacity(0.65)
    }
}
