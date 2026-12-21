//
//  LibraryListView.swift
//  Spotifly
//
//  The shared body of the Albums, Artists and Playlists sections
//

import SwiftUI

struct LibraryDrawerWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var libraryDrawerWidth: CGFloat {
        get { self[LibraryDrawerWidthKey.self] }
        set { self[LibraryDrawerWidthKey.self] = newValue }
    }
}

/// What a library section needs of an entity in order to list it.
protocol LibraryEntity: Identifiable, Equatable where ID == String {
    var name: String { get }
    var uri: String { get }
    var images: ImageSet { get }
}

// Isolated conformances, because the entities themselves are main-actor isolated
// under the target's default isolation.
extension Album: @MainActor LibraryEntity {}
extension Artist: @MainActor LibraryEntity {}
extension Playlist: @MainActor LibraryEntity {}

/// Everything the three sections show and say differently — the whole of it.
struct LibrarySectionStyle {
    let loadingText: LocalizedStringKey
    let errorTitle: LocalizedStringKey
    let emptyTitle: LocalizedStringKey
    let emptyMessage: LocalizedStringKey
    let emptyGlyph: String
    let placeholderGlyph: String
    let artworkShape: AnyShape
}

/// Albums, artists and playlists are listed identically: a loading, error or empty
/// state until there is something to show, then the ephemeral entity the user
/// navigated to, then their library, then the pagination trigger.
///
/// What actually differs is `LibrarySectionStyle` plus the store collection,
/// coordinator route and service calls the section reaches for — so the section
/// passes those in and keeps nothing else of its own.
struct LibraryListView<Entity: LibraryEntity>: View {
    let items: [Entity]
    let ephemeral: Entity?
    let pagination: PaginationState
    let selectedId: String?
    /// Selects an entry. `recordsHistory` is false only for the automatic first selection.
    let select: @MainActor (String, _ recordsHistory: Bool) -> Void
    let load: @MainActor (_ forceRefresh: Bool) async throws -> Void
    let loadMore: @MainActor () async throws -> Void
    let style: LibrarySectionStyle
    /// The column's own filter field's prompt.
    let filterPrompt: LocalizedStringKey
    /// The row's second line, under the name, where the kind has one.
    var subtitle: (Entity) -> String? = { _ in nil }
    /// Optional drop target hooks (enabled on owned playlists so dragged tracks can be added).
    var canAcceptTrackDrop: ((_ id: String) -> Bool)?
    var onDropTrackIds: ((_ targetId: String, _ trackIds: [String]) -> Void)?
    /// False while kept warmly mounted off-screen so background loads never hijack navigation.
    var isActive = true
    /// False as soon as the user navigates to another section (even while this rail is sliding/fading out),
    /// so any ephemeral row stays frozen during exit transitions instead of disappearing on frame 0.
    var isSectionSelected = true

    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.libraryDrawerWidth) private var drawerWidth

    @State private var filter = ""
    @State private var displayedEphemeral: Entity?
    @State private var displayedSelectedId: String?
    @State private var columnWidth: CGFloat = {
        let s = UIScaleState.shared.scale
        let saved = UserDefaults.standard.double(forKey: "libraryColumnWidth")
        let base = (saved >= 84 && saved <= 480) ? CGFloat(saved) : 260
        return min(420 * s, max(84 * s, base * s))
    }()
    @State private var isScrolling = false

    private var effectiveColumnWidth: CGFloat {
        drawerWidth > 10 ? drawerWidth : columnWidth
    }

    private var isCompactThumbnails: Bool {
        effectiveColumnWidth < 142 * UIScaleState.shared.scale
    }

    /// The loaded entries the filter leaves, by name and second line.
    private var filteredItems: [Entity] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return items }
        return items.filter {
            $0.name.localizedStandardContains(query) || (subtitle($0)?.localizedStandardContains(query) ?? false)
        }
    }

    private var isSectionLive: Bool {
        isActive && isSectionSelected
    }

    /// Whether we have content to show (either the ephemeral entity or the library)
    private var hasContent: Bool {
        displayedEphemeral != nil || ephemeral != nil || !items.isEmpty
    }

    var body: some View {
        let _ = PerfProbe.recordRender("LibraryListView")
        // A ZStack, not a Group: a Group hands its `.task` to each branch, so switching
        // between loading and the error started the load again, forever.
        ZStack {
            if pagination.isLoading, !hasContent {
                LibraryListSkeleton(
                    isCompact: isCompactThumbnails,
                    circularArtwork: style.placeholderGlyph == "person.fill",
                )
                .transition(.opacity)
            } else if let failure = pagination.failure, !hasContent {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text(style.errorTitle)
                        .font(.headline)
                    Text(failure.message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("action.try_again") {
                        Task {
                            await loadItems(forceRefresh: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .retryingWhenNetworkReturns {
                        await loadItems(forceRefresh: true)
                    }
                }
                .padding()
            } else if !hasContent {
                VStack(spacing: 16) {
                    Image(systemName: style.emptyGlyph)
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text(style.emptyTitle)
                        .font(.headline)
                    Text(style.emptyMessage)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            } else {
                VStack(spacing: 0) {
                    if !isCompactThumbnails {
                        TextField(filterPrompt, text: $filter)
                            .textFieldStyle(.roundedBorder)
                            .padding(.horizontal, 12)
                            .padding(.top, 4)
                            .padding(.bottom, 8)
                            .transition(.opacity)
                    } else if !filter.isEmpty {
                        Button {
                            filter = ""
                        } label: {
                            Image(systemName: "line.3.horizontal.decrease.circle.fill")
                                .font(.system(size: 15))
                        }
                        .buttonStyle(.plain)
                        .help(filter)
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                    }

                    ScrollView {
                        VStack(spacing: isCompactThumbnails ? 6 : 2) {
                            // Back button when navigated from another section
                            if !isCompactThumbnails, displayedEphemeral != nil, let backTitle = navigationCoordinator.backNavigationTitle {
                                Button {
                                    navigationCoordinator.navigateBackward()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "chevron.left")
                                            .font(.caption.weight(.semibold))
                                        Text("nav.back_to \(backTitle)")
                                            .font(.subheadline)
                                    }
                                    .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 8)
                                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
                            }

                            // Ephemeral "Currently Viewing" section (kept frozen while leaving the tab,
                            // smoothly animated when dismissed on the same tab).
                            if let ephemeralEntity = displayedEphemeral {
                                VStack(spacing: 0) {
                                    VStack(alignment: isCompactThumbnails ? .center : .leading, spacing: 8) {
                                        if !isCompactThumbnails {
                                            Text("nav.currently_viewing")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                                .textCase(.uppercase)
                                        }

                                        row(for: ephemeralEntity)
                                    }
                                    .padding(.horizontal, isCompactThumbnails ? 6 : 8)

                                    if !items.isEmpty {
                                        Divider()
                                            .padding(.vertical, 8)
                                            .padding(.horizontal, isCompactThumbnails ? 6 : 8)

                                        if !isCompactThumbnails {
                                            Text("nav.your_library")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                                .textCase(.uppercase)
                                                .padding(.horizontal, 8)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                }
                                .transition(
                                    .asymmetric(
                                        insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .top)),
                                        removal: .opacity.combined(with: .scale(scale: 0.92, anchor: .top)),
                                    ),
                                )
                            }

                            let shown = filteredItems
                            if shown.isEmpty {
                                ContentUnavailableView.search(text: filter)
                                    .padding(.horizontal, isCompactThumbnails ? 6 : 8)
                            } else {
                                let rowItems = shown.map {
                                    LibraryListRowItem(
                                        id: $0.id,
                                        name: $0.name,
                                        subtitle: subtitle($0),
                                        images: $0.images,
                                    )
                                }
                                let s = UIScaleState.shared.scale
                                let tableHeight = AppKitLibraryListMetrics.totalHeight(
                                    count: rowItems.count,
                                    isCompact: isCompactThumbnails,
                                    scale: s,
                                )
                                AppKitLibraryListRepresentable(
                                    items: rowItems,
                                    rowsRevision: computeRowsRevision(rowItems),
                                    selectedId: isSectionLive ? selectedId : displayedSelectedId,
                                    initialWidth: effectiveColumnWidth,
                                    isCompact: isCompactThumbnails,
                                    isCircular: style.placeholderGlyph == "person.fill",
                                    placeholderGlyph: style.placeholderGlyph,
                                    uiScale: s,
                                    accentOption: AccentColorState.shared.option,
                                    colorScheme: colorScheme,
                                    canLoadMore: filter.isEmpty && pagination.hasMore && !pagination.isLoading && pagination.failure == nil,
                                    isLoaded: pagination.isLoaded,
                                    onSelect: { id in
                                        select(id, true)
                                    },
                                    onNearBottom: {
                                        Task { await loadMoreItems() }
                                    },
                                    canAcceptTrackDrop: canAcceptTrackDrop,
                                    onDropTrackIds: onDropTrackIds,
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: max(0, tableHeight))

                                if filter.isEmpty, pagination.hasMore {
                                    Group {
                                        if let failure = pagination.failure {
                                            InlineLoadError(failure: failure) {
                                                await loadMoreItems()
                                            }
                                        } else {
                                            LoadMoreSkeletonRow()
                                        }
                                    }
                                    .padding(.horizontal, isCompactThumbnails ? 6 : 8)
                                }
                            }
                        }
                        .frame(width: effectiveColumnWidth)
                        .padding(.top, isCompactThumbnails ? 4 : 2)
                        .padding(.bottom, 8)
                        .trackpadScrollOptimized()
                    }
                    .accessibilityIdentifier("scroll.library")
                    .scrollIndicators(isCompactThumbnails ? .never : .automatic)
                    .onScrollPhaseChange { _, newPhase in
                        let scrolling = (newPhase == .interacting || newPhase == .decelerating)
                        if scrolling != isScrolling {
                            isScrolling = scrolling
                        }
                    }
                    .background(CompactScrollbarConfigurator(isCompact: isCompactThumbnails))
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: hasContent)
        .animation(.easeOut(duration: 0.16), value: pagination.isLoading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            if newWidth > 10, abs(newWidth - columnWidth) > 1 {
                columnWidth = newWidth
            }
        }
        .onChange(of: drawerWidth) { _, newWidth in
            if newWidth > 10, abs(newWidth - columnWidth) > 1 {
                columnWidth = newWidth
            }
        }
        .task {
            if items.isEmpty, !pagination.isLoading {
                await loadItems()
            }
            selectFirstIfNeeded()
        }
        .onChange(of: items) { _, _ in
            selectFirstIfNeeded()
        }
        .onChange(of: isSectionLive, initial: true) { _, live in
            guard live else { return }
            var tx = Transaction()
            tx.animation = nil
            withTransaction(tx) {
                displayedEphemeral = ephemeral
                displayedSelectedId = selectedId
            }
        }
        .onChange(of: ephemeral) { _, next in
            guard isSectionLive else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                displayedEphemeral = next
            }
        }
        .onChange(of: selectedId) { _, next in
            guard isSectionLive else { return }
            displayedSelectedId = next
        }
        .onChange(of: isActive) { _, active in
            if active {
                selectFirstIfNeeded()
            }
        }
    }

    private func computeRowsRevision(_ rowItems: [LibraryListRowItem]) -> Int {
        var hasher = Hasher()
        hasher.combine(rowItems.count)
        for item in rowItems {
            hasher.combine(item.id)
            hasher.combine(item.name)
            hasher.combine(item.subtitle)
            hasher.combine(item.images.variants.first?.url)
        }
        return hasher.finalize()
    }

    private func row(for entity: Entity) -> some View {
        let activeSelection = isSectionLive ? selectedId : displayedSelectedId
        return LibraryRow(
            entity: entity,
            subtitle: subtitle(entity),
            style: style,
            isSelected: activeSelection == entity.id,
            isCompactThumbnails: isCompactThumbnails,
            compactPillWidth: isCompactThumbnails ? max(40, (effectiveColumnWidth - 12).rounded()) : nil,
            isScrolling: isScrolling,
            onSelect: {
                select(entity.id, true)
            },
        )
        .equatable()
    }

    /// The section always shows a detail, so entering it lands on the first entry. The
    /// coordinator is told at this call site that the step is automatic, so it replaces the
    /// route rather than recording a history entry the user never asked for.
    private func selectFirstIfNeeded() {
        guard isActive, selectedId == nil, let first = items.first else { return }
        select(first.id, false)
    }

    /// A failure is recorded on `pagination`, where the toolbar's refresh leaves it too.
    private func loadItems(forceRefresh: Bool = false) async {
        try? await load(forceRefresh)
    }

    private func loadMoreItems() async {
        try? await loadMore()
    }
}

private struct LibraryRow<Entity: LibraryEntity>: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entity == rhs.entity
            && lhs.subtitle == rhs.subtitle
            && lhs.isSelected == rhs.isSelected
            && lhs.isCompactThumbnails == rhs.isCompactThumbnails
            && lhs.compactPillWidth == rhs.compactPillWidth
            && lhs.isScrolling == rhs.isScrolling
    }

    let entity: Entity
    let subtitle: String?
    let style: LibrarySectionStyle
    let isSelected: Bool
    let isCompactThumbnails: Bool
    let compactPillWidth: CGFloat?
    let isScrolling: Bool
    let onSelect: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    @State private var isHovering = false

    private var accentColor: Color {
        AccentColorState.shared.option.resolvedColor(for: colorScheme)
    }

    private var scale: CGFloat {
        UIScaleState.shared.scale
    }

    /// Shared across expanded and compact modes so toggling sidebar width hits DecodedArtworkCache.
    private var artworkSize: CGFloat {
        (50 * scale).rounded()
    }

    var body: some View {
        if isCompactThumbnails {
            compactBody
        } else {
            expandedBody
        }
    }

    private var compactBody: some View {
        Button(action: onSelect) {
            Artwork(
                images: entity.images,
                size: artworkSize,
                shape: style.artworkShape,
                symbol: style.placeholderGlyph,
                symbolFont: .system(size: 19),
                placeholderWhileLoading: true,
            )
            .overlay {
                style.artworkShape
                    .stroke(isSelected ? accentColor : .clear, lineWidth: 2)
                    .padding(1)
            }
            .scaleEffect(isHovering ? 1.06 : 1.0)
            .allowsHitTesting(false)
            .frame(width: compactPillWidth, height: artworkSize + 14, alignment: .center)
            .frame(maxWidth: compactPillWidth == nil ? .infinity : nil, alignment: .center)
            .background(
                isSelected
                    ? accentColor.opacity(isHovering ? 0.24 : 0.16)
                    : Color.primary.opacity(isHovering ? 0.10 : 0),
                in: .rect(cornerRadius: 10),
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entity.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(entity.name)
        .onHover { hovering in
            if !isScrolling {
                isHovering = hovering
            } else if isHovering {
                isHovering = false
            }
        }
        .onChange(of: isScrolling) { _, scrolling in
            if scrolling && isHovering {
                isHovering = false
            }
        }
        .animation(.spring(response: 0.24, dampingFraction: 0.76), value: isHovering)
        .animation(.easeOut(duration: 0.20), value: isSelected)
    }

    private var expandedBody: some View {
        Button(action: onSelect) {
            HStack(spacing: 11) {
                Artwork(
                    images: entity.images,
                    size: artworkSize,
                    shape: style.artworkShape,
                    symbol: style.placeholderGlyph,
                    symbolFont: .system(size: 19),
                    placeholderWhileLoading: true,
                )
                .frame(width: artworkSize, height: artworkSize)

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(entity.name)
                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: artworkSize + 12)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                isSelected
                    ? accentColor.opacity(isHovering ? 0.22 : 0.16)
                    : Color.primary.opacity(isHovering ? 0.075 : 0),
                in: .rect(cornerRadius: 10),
            )
            .contentShape(.rect)
            .scaleEffect(isHovering ? 1.016 : 1.0)
            .offset(x: isHovering ? 3 : 0)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            if !isScrolling {
                isHovering = hovering
            } else if isHovering {
                isHovering = false
            }
        }
        .onChange(of: isScrolling) { _, scrolling in
            if scrolling && isHovering {
                isHovering = false
            }
        }
        .animation(.spring(response: 0.24, dampingFraction: 0.76), value: isHovering)
        .animation(.easeOut(duration: 0.20), value: isSelected)
    }
}

/// Shrinks and converts the enclosing NSScrollView vertical scroller to a slim overlay style
/// when collapsed into narrow thumbnail-rail mode, updating only when the mode changes so
/// AppKit scroll tracking is never reset during scrolling.
private struct CompactScrollbarConfigurator: NSViewRepresentable {
    let isCompact: Bool

    final class Coordinator {
        var lastIsCompact: Bool?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.lastIsCompact != isCompact else { return }
        coordinator.lastIsCompact = isCompact

        DispatchQueue.main.async {
            var current: NSView? = nsView
            while let view = current {
                if let scrollView = view as? NSScrollView {
                    if isCompact {
                        scrollView.scrollerStyle = .overlay
                        scrollView.verticalScroller?.controlSize = .mini
                    } else {
                        scrollView.verticalScroller?.controlSize = .regular
                    }
                    break
                }
                current = view.superview
            }
        }
    }
}
