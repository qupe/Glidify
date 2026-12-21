//
//  SearchResultsView.swift
//  Spotifly
//
//  A search's results, all kinds a few each or one kind in full, with a persistent
//  Liquid Glass scope pill, artwork-tinted backdrop support, accurate skeletons, and smooth transitions.
//

import AppKit
import SwiftUI

enum SearchBackdropHelper {
    /// Picks the top matching entity artwork for the ambient header gradient.
    /// Overview uses the first track (falling back to artist/album/playlist); specific scopes use their own first item.
    static func topArtwork(for results: SearchResults?, scope: SearchKind?, store: AppStore) -> ImageSet? {
        guard let results else { return nil }
        func firstTrack() -> ImageSet? {
            results.trackIds.lazy.compactMap { store.tracks[$0]?.images }.first { !$0.isEmpty }
        }
        func firstArtist() -> ImageSet? {
            results.artistIds.lazy.compactMap { store.artists[$0]?.images }.first { !$0.isEmpty }
        }
        func firstAlbum() -> ImageSet? {
            results.albumIds.lazy.compactMap { store.albums[$0]?.images }.first { !$0.isEmpty }
        }
        func firstPlaylist() -> ImageSet? {
            results.playlistIds.lazy.compactMap { store.playlists[$0]?.images }.first { !$0.isEmpty }
        }
        switch scope {
        case nil:
            return firstTrack() ?? firstArtist() ?? firstAlbum() ?? firstPlaylist()
        case .tracks:
            return firstTrack()
        case .artists:
            return firstArtist()
        case .albums:
            return firstAlbum()
        case .playlists:
            return firstPlaylist()
        }
    }
}

/// Persistent search results view kept mounted across loading → loaded → scope switches so the
/// Liquid Glass scope pill glides continuously without tearing down.
struct SearchResultsView: View {
    let query: String
    let isLoading: Bool
    let searchResults: SearchResults?
    let failure: LoadFailure?
    /// The one kind shown, or nil for all of them a few each.
    let scope: SearchKind?

    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(TrackService.self) private var trackService
    @Environment(SearchService.self) private var searchService
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// How many tracks vs cards "All" overview shows so wide shelves stay populated.
    private static let overviewTrackLimit = 5
    private static let overviewCardLimit = 10

    private var effectiveScope: SearchKind? {
        isLoading ? nil : scope
    }

    private var containerStateKey: String {
        if isLoading { return "loading" }
        if failure != nil { return "failure:\(query)" }
        // Share identity only between All and Songs so "Songs" + top 5 stay locked in place,
        // while Artists/Albums/Playlists crossfade cleanly instead of sliding up from below.
        switch scope {
        case nil, .tracks:
            return "results:\(query):overview-or-tracks"
        case .artists:
            return "results:\(query):artists"
        case .albums:
            return "results:\(query):albums"
        case .playlists:
            return "results:\(query):playlists"
        }
    }

    private func shown(_ kind: SearchKind, in results: SearchResults) -> ArraySlice<String> {
        let ids = results.ids(for: kind)
        switch scope {
        case nil:
            let limit = kind == .tracks ? Self.overviewTrackLimit : Self.overviewCardLimit
            return ids.prefix(limit)
        case kind:
            return ids[...]
        default:
            return []
        }
    }

    var body: some View {
        let s = UIScaleState.shared.scale
        let tracks = searchResults.map { shown(.tracks, in: $0).compactMap { store.tracks[$0] } } ?? []
        let artists = searchResults.map { shown(.artists, in: $0).compactMap { store.artists[$0] } } ?? []
        let albums = searchResults.map { shown(.albums, in: $0).compactMap { store.albums[$0] } } ?? []
        let playlists = searchResults.map { shown(.playlists, in: $0).compactMap { store.playlists[$0] } } ?? []
        let hasAnyResults = !tracks.isEmpty || !artists.isEmpty || !albums.isEmpty || !playlists.isEmpty

        ZStack {
            if isLoading {
                SearchResultsSkeleton(scope: effectiveScope)
                    .transition(.opacity)
            } else if let failure {
                InlineLoadError(failure: failure) {
                    await searchService.search(query: query)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            } else if !hasAnyResults {
                SearchEmptyStateView(query: query)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            } else if let searchResults {
                resultsScrollView(
                    searchResults: searchResults,
                    tracks: tracks,
                    artists: artists,
                    albums: albums,
                    playlists: playlists,
                    scale: s,
                )
                .id(containerStateKey)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .opacity.combined(with: .offset(y: 8)),
                            removal: .opacity,
                        ),
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                SearchScopeGlassPill(
                    selectedScope: effectiveScope,
                    uiScale: s,
                    isDark: colorScheme == .dark,
                    onSelect: { nextScope in
                        guard !isLoading else { return }
                        navigationCoordinator.showSearchScope(nextScope)
                    },
                )
                .focusable(false)
                .opacity(isLoading ? 0.85 : 1.0)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28 * s)
            .padding(.top, 12 * s)
            .padding(.bottom, 8 * s)
        }
        .animation(
            reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88),
            value: containerStateKey,
        )
        .animation(
            reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.88),
            value: hasAnyResults,
        )
        .task(id: searchResults?.trackIds.count ?? 0) {
            guard let trackIds = searchResults?.trackIds, !trackIds.isEmpty else { return }
            await trackService.ensureFavoriteStatuses(trackIds: trackIds)
        }
    }

    @ViewBuilder
    private func resultsScrollView(
        searchResults: SearchResults,
        tracks: [Track],
        artists: [Artist],
        albums: [Album],
        playlists: [Playlist],
        scale s: CGFloat,
    ) -> some View {
        // Key reveal by containerStateKey so All ↔ Songs keeps "Songs" and rows 0..<5 stationary
        // while Artists/Albums/Playlists mount cleanly at the top with a normal fade-in.
        let sectionToken = containerStateKey
        let hasTracks = !tracks.isEmpty
        let hasArtists = !artists.isEmpty
        let hasAlbums = !albums.isEmpty
        let overviewTracks = Array(tracks.prefix(Self.overviewTrackLimit))
        let extraTracks = scope == .tracks ? Array(tracks.dropFirst(Self.overviewTrackLimit)) : []

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !overviewTracks.isEmpty {
                    SectionHeader(Text(SearchKind.tracks.title))
                        .searchStaggered(order: 0, token: sectionToken, reduceMotion: reduceMotion)

                    ForEach(Array(overviewTracks.enumerated()), id: \.element.id) { index, track in
                        TrackRow(
                            track: track,
                            index: index,
                            currentlyPlayingURI: playbackViewModel.currentTrackUri,
                            currentSection: .searchResults,
                            onDoubleTap: {
                                await playbackViewModel.play(uri: track.uri)
                            },
                        )
                        .padding(.horizontal, 12)
                        .searchStaggered(
                            order: min(index, 5),
                            step: 0.024,
                            offsetY: 8,
                            token: sectionToken,
                            reduceMotion: reduceMotion,
                        )
                    }
                }

                if !extraTracks.isEmpty {
                    ForEach(Array(extraTracks.enumerated()), id: \.element.id) { extraIndex, track in
                        let index = Self.overviewTrackLimit + extraIndex
                        TrackRow(
                            track: track,
                            index: index,
                            currentlyPlayingURI: playbackViewModel.currentTrackUri,
                            currentSection: .searchResults,
                            onDoubleTap: {
                                await playbackViewModel.play(uri: track.uri)
                            },
                        )
                        .padding(.horizontal, 12)
                        .searchStaggered(
                            order: min(extraIndex, 9),
                            step: 0.020,
                            offsetY: 8,
                            token: sectionToken,
                            reduceMotion: reduceMotion,
                        )
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .opacity.combined(with: .offset(y: 8)),
                                    removal: .opacity,
                                ),
                        )
                    }
                }

                if !artists.isEmpty {
                    let order = hasTracks ? 1 : 0
                    VStack(alignment: .leading, spacing: 0) {
                        SectionHeader(Text(SearchKind.artists.title))
                        cards(artists) { ArtistCard(artist: $0, size: 120) }
                    }
                    .searchStaggered(order: order, token: sectionToken, reduceMotion: reduceMotion)
                    .transition(.opacity)
                }

                if !albums.isEmpty {
                    let order = (hasTracks ? 1 : 0) + (hasArtists ? 1 : 0)
                    VStack(alignment: .leading, spacing: 0) {
                        SectionHeader(Text(SearchKind.albums.title))
                        cards(albums) { AlbumCard(album: $0, size: 140) }
                    }
                    .searchStaggered(order: order, token: sectionToken, reduceMotion: reduceMotion)
                    .transition(.opacity)
                }

                if !playlists.isEmpty {
                    let order = (hasTracks ? 1 : 0) + (hasArtists ? 1 : 0) + (hasAlbums ? 1 : 0)
                    VStack(alignment: .leading, spacing: 0) {
                        SectionHeader(Text(SearchKind.playlists.title))
                        cards(playlists) {
                            PlaylistCard(playlist: $0, subtitle: localizedTextString("metadata.by_owner", $0.ownerName), size: 140)
                        }
                    }
                    .searchStaggered(order: order, token: sectionToken, reduceMotion: reduceMotion)
                    .transition(.opacity)
                }

                if let scope, !searchResults.exhausted.contains(scope) {
                    let isLoadingMore = searchService.loadingMore.contains(scope)
                    HStack {
                        Spacer()
                        SearchLoadMoreButton(isLoading: isLoadingMore) {
                            Task { await searchService.loadMore(query: query, kind: scope) }
                        }
                        Spacer()
                    }
                    .padding(.top, 20 * s)
                    .transition(.opacity)
                }
            }
            .padding(.bottom, 28 * s)
            .trackpadScrollOptimized()
            .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88), value: scope)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }

    /// A row of cards under "All", a wrapping grid under the kind's own scope.
    @ViewBuilder
    private func cards<Entity: Identifiable>(_ entities: [Entity], card: @escaping (Entity) -> some View) -> some View {
        if scope == nil {
            CardRow {
                ForEach(entities) { card($0) }
            }
        } else {
            CardGrid {
                ForEach(entities) { card($0) }
            }
        }
    }
}

// MARK: - Liquid Glass Scope Pill (matches Overview · Mixes & Radio · All)

private struct SearchScopeGlassPill: NSViewRepresentable {
    let selectedScope: SearchKind?
    let uiScale: CGFloat
    let isDark: Bool
    let onSelect: (SearchKind?) -> Void

    private static func labels() -> [String] {
        [String(localized: "search.scope.all")] + SearchKind.allCases.map(\.title)
    }

    private static func index(for scope: SearchKind?) -> Int {
        guard let scope, let idx = SearchKind.allCases.firstIndex(of: scope) else { return 0 }
        return idx + 1
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelect: onSelect)
    }

    func makeNSView(context: Context) -> AppKitNativeSegmentedControl {
        let control = AppKitNativeSegmentedControl(
            labels: Self.labels(),
            selected: Self.index(for: selectedScope),
            style: .glassPill,
        )
        control.configure(
            labels: Self.labels(),
            selected: Self.index(for: selectedScope),
            scale: uiScale,
            isDark: isDark,
            animated: false,
        )
        control.onSelect = { [weak coordinator = context.coordinator] idx in
            let next: SearchKind? = idx == 0 ? nil : SearchKind.allCases[idx - 1]
            coordinator?.onSelect(next)
        }
        return control
    }

    func updateNSView(_ nsView: AppKitNativeSegmentedControl, context: Context) {
        context.coordinator.onSelect = onSelect
        nsView.configure(
            labels: Self.labels(),
            selected: Self.index(for: selectedScope),
            scale: uiScale,
            isDark: isDark,
            animated: true,
        )
    }

    func sizeThatFits(_: ProposedViewSize, nsView: AppKitNativeSegmentedControl, context _: Context) -> CGSize? {
        CGSize(width: nsView.preferredWidth(), height: nsView.preferredHeight())
    }

    final class Coordinator {
        var onSelect: (SearchKind?) -> Void

        init(onSelect: @escaping (SearchKind?) -> Void) {
            self.onSelect = onSelect
        }
    }
}

// MARK: - Centered Empty State

private struct SearchEmptyStateView: View {
    let query: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary.opacity(0.65))
                .padding(.bottom, 2)

            Text(String(localized: "search.no_results \(query)"))
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            Text("search.no_results_description")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(.horizontal, 32)
        .padding(.bottom, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Liquid Glass Load More Button

private struct SearchLoadMoreButton: View {
    let isLoading: Bool
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
                Text("search.load_more")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.primary.opacity(isLoading ? 0.65 : 0.92))
            .padding(.horizontal, 20)
            .padding(.vertical, 9)
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(SearchCapsulePressStyle(isHovering: isHovering, reduceMotion: reduceMotion))
        .disabled(isLoading)
        .onHover { isHovering = $0 }
    }
}

private struct SearchCapsulePressStyle: ButtonStyle {
    let isHovering: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1.0 : (configuration.isPressed ? 0.96 : (isHovering ? 1.035 : 1.0)))
            .brightness(isHovering && !configuration.isPressed ? 0.04 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.76), value: isHovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Staggered Reveal

private struct SearchStaggeredModifier: ViewModifier {
    let order: Int
    let step: Double
    let offsetY: CGFloat
    let token: String
    let reduceMotion: Bool

    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .opacity(reduceMotion || isVisible ? 1 : 0)
            .offset(y: reduceMotion || isVisible ? 0 : offsetY)
            .onAppear {
                guard !reduceMotion else {
                    isVisible = true
                    return
                }
                isVisible = false
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86).delay(Double(order) * step)) {
                    isVisible = true
                }
            }
            .onChange(of: token) { _, _ in
                guard !reduceMotion else {
                    isVisible = true
                    return
                }
                isVisible = false
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86).delay(Double(order) * step)) {
                    isVisible = true
                }
            }
    }
}

private extension View {
    func searchStaggered(
        order: Int,
        step: Double = 0.045,
        offsetY: CGFloat = 12,
        token: String,
        reduceMotion: Bool,
    ) -> some View {
        modifier(SearchStaggeredModifier(
            order: order,
            step: step,
            offsetY: offsetY,
            token: token,
            reduceMotion: reduceMotion,
        ))
    }
}

extension SearchKind {
    /// What the scope picker and its heading call it.
    var title: String {
        switch self {
        case .tracks: String(localized: "search.scope.tracks")
        case .artists: String(localized: "search.scope.artists")
        case .albums: String(localized: "search.scope.albums")
        case .playlists: String(localized: "search.scope.playlists")
        }
    }
}
