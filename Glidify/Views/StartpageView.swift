//
//  StartpageView.swift
//  Spotifly
//
//  The start page: what was played last, the listener's top tracks and artists, and playlists.
//

import SwiftUI

/// The start page, in the redesign's four sections (`plans/done/redesign-home.md`).
///
/// "Zuletzt gehört" is one shelf of Spotify's own `home` page, the one that lists the contexts
/// last played; the top tracks and artists come from `userTopContent`, a range at a time; the
/// playlists are the library's.
struct StartpageView: View {
    @Environment(AppStore.self) private var store
    @Environment(HomeService.self) private var homeService
    @Environment(AlbumService.self) private var albumService
    @Environment(PlaylistService.self) private var playlistService
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(NavigationCoordinator.self) private var navigationCoordinator

    private enum FocusTab: String, CaseIterable {
        case overview
        case discover
        case all

        var titleKey: LocalizedStringKey {
            switch self {
            case .overview: "home.tab.overview"
            case .discover: "home.tab.discover"
            case .all: "home.tab.all"
            }
        }
    }

    private enum TopMode: String, CaseIterable {
        case tracks
        case artists

        var titleKey: LocalizedStringKey {
            switch self {
            case .tracks: "home.top.mode.tracks"
            case .artists: "home.top.mode.artists"
            }
        }
    }

    /// The top tracks' range, kept across launches.
    @AppStorage("startpageTopTracksRange") private var range: TopContentRange = .mid
    @AppStorage("startpageFocusTab") private var focusTab: FocusTab = .overview
    @AppStorage("startpageTopMode") private var topMode: TopMode = .tracks
    @State private var topContentFailed = false
    @State private var topTracksColumnCount: Int = 2
    @State private var quickPickColumnCount: Int = 3
    @State private var hasResolvedColumns = false
    @State private var cachedShelves = CachedShelves()

    /// How many albums the row shows; "Show All" opens the rest.
    private static let albumLimit = 18
    /// Spotify's permanent dynamic Daylist playlist id.
    private static let daylistPlaylistId = "37i9dQZF1EP6YuccBxUcC1"
    /// The handoff's card side on this page; artists' are 130.
    private static let cardSize: CGFloat = 150

    private let startpagePrefs = StartpagePreferences.shared

    private var effectiveTab: FocusTab {
        startpagePrefs.focusTabsEnabled ? focusTab : .all
    }

    private nonisolated struct ColumnCounts: Equatable, Sendable {
        let tracks: Int
        let quickPicks: Int
    }

    private struct LayoutAnimationKey: Equatable {
        let effectiveTab: FocusTab
        let compactRecent: Bool
        let combinedTop: Bool
        let showMixes: Bool
        let showMadeForYou: Bool
        let showStations: Bool
    }

    private var layoutAnimationKey: LayoutAnimationKey {
        LayoutAnimationKey(
            effectiveTab: effectiveTab,
            compactRecent: startpagePrefs.compactRecentlyPlayed,
            combinedTop: startpagePrefs.combinedTopSection,
            showMixes: startpagePrefs.showGenreMixes,
            showMadeForYou: startpagePrefs.showMadeForYou,
            showStations: startpagePrefs.showRecommendedStations,
        )
    }

    private var showOverviewSections: Bool {
        effectiveTab == .overview || effectiveTab == .all
    }

    private var showDiscoverSections: Bool {
        effectiveTab == .discover || effectiveTab == .all
    }

    var body: some View {
        let _ = PerfProbe.recordRender("StartpageView")
        let currentScale = UIScaleState.shared.scale
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if startpagePrefs.focusTabsEnabled {
                    focusTabBar(scale: currentScale)
                }

                if showOverviewSections {
                    if let recent = store.recentlyPlayedSection {
                        SectionHeader(Text("home.recently_played"))
                        if startpagePrefs.compactRecentlyPlayed {
                            quickPicksGrid(items: recent.items, scale: currentScale)
                                .transition(.opacity.combined(with: .offset(y: 4)))
                        } else {
                            CardRow {
                                ForEach(recent.items) { item in
                                    card(for: item)
                                }
                            }
                            .transition(.opacity.combined(with: .offset(y: 4)))
                        }
                    }

                    if startpagePrefs.combinedTopSection {
                        combinedTopSection(scale: currentScale)
                    } else {
                        SectionHeader(title: Text("home.top_tracks")) {
                            rangePicker
                        }
                        ZStack {
                            topTracks
                                .id(topTracksTransitionKey)
                                .transition(.asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.985)).combined(with: .offset(y: 6)),
                                    removal: .opacity,
                                ))
                        }
                        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: topTracksTransitionKey)

                        if (store.topContent[range] == nil && !topContentFailed) || !topArtists.isEmpty {
                            SectionHeader(Text("home.top_artists"))
                            ZStack {
                                Group {
                                    if store.topContent[range] == nil && !topContentFailed {
                                        CardShelfSkeleton(count: 8, cardSize: 130, circular: true)
                                    } else {
                                        CardRow {
                                            ForEach(topArtists) { artist in
                                                ArtistCard(artist: artist, size: 130)
                                            }
                                        }
                                    }
                                }
                                .id(topTracksTransitionKey)
                                .transition(.asymmetric(
                                    insertion: .opacity.combined(with: .scale(scale: 0.985)).combined(with: .offset(y: 6)),
                                    removal: .opacity,
                                ))
                            }
                            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: topTracksTransitionKey)
                        }
                    }
                }

                if showDiscoverSections {
                    if startpagePrefs.showGenreMixes, !cachedShelves.genreMixesItems.isEmpty {
                        SectionHeader(Text(cachedShelves.genreMixesTitle))
                        CardRow {
                            ForEach(cachedShelves.genreMixesItems) { item in
                                card(for: item)
                            }
                        }
                        .transition(.opacity.combined(with: .offset(y: 6)))
                    }

                    if startpagePrefs.showMadeForYou, !cachedShelves.madeForYouItems.isEmpty {
                        SectionHeader(Text(cachedShelves.madeForYouTitle))
                        CardRow {
                            ForEach(cachedShelves.madeForYouItems) { item in
                                card(for: item)
                            }
                        }
                        .transition(.opacity.combined(with: .offset(y: 6)))
                    }

                    if startpagePrefs.showRecommendedStations, !cachedShelves.recommendedStationsItems.isEmpty {
                        SectionHeader(Text(cachedShelves.recommendedStationsTitle))
                        CardRow {
                            ForEach(cachedShelves.recommendedStationsItems) { item in
                                card(for: item)
                            }
                        }
                        .transition(.opacity.combined(with: .offset(y: 6)))
                    }

                    if effectiveTab == .discover,
                       store.hasLoadedHome,
                       (!startpagePrefs.showGenreMixes || cachedShelves.genreMixesItems.isEmpty),
                       (!startpagePrefs.showMadeForYou || cachedShelves.madeForYouItems.isEmpty),
                       (!startpagePrefs.showRecommendedStations || cachedShelves.recommendedStationsItems.isEmpty)
                    {
                        ContentUnavailableView(
                            "home.discover.empty",
                            systemImage: "sparkles",
                            description: Text("home.discover.empty.description"),
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 56 * currentScale)
                    }
                }

                if showOverviewSections, !albums.isEmpty {
                    SectionHeader(title: Text("home.your_albums")) {
                        ClickableMetadataText(
                            text: String(localized: "home.show_all"),
                            font: .subheadline.weight(.medium),
                            baseColor: .secondary,
                            hoverColor: .primary,
                        ) {
                            navigationCoordinator.selectNavigationItem(.albums)
                        }
                    }
                    CardRow {
                        ForEach(albums) { album in
                            AlbumCard(album: album, size: Self.cardSize)
                        }
                    }
                }

                if store.homeSections.isEmpty, store.topContent.isEmpty {
                    placeholder
                }
            }
            .environment(\.startpageArtworkSaturation, startpagePrefs.artworkSaturation)
            .padding(.bottom, 24)
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: layoutAnimationKey)
            .trackpadScrollOptimized()
        }
        .onGeometryChange(for: ColumnCounts.self) { proxy in
            let spacing = 16 * currentScale
            let available = max(1, proxy.size.width - 56 * currentScale)
            let newTracksCols = max(1, Int((available + spacing) / (260 * currentScale + spacing)))
            let newQuickPickCols = available >= 960 * currentScale ? 4 : (available >= 560 * currentScale ? 3 : 2)
            return ColumnCounts(tracks: newTracksCols, quickPicks: newQuickPickCols)
        } action: { counts in
            if !hasResolvedColumns {
                hasResolvedColumns = true
                topTracksColumnCount = counts.tracks
                quickPickColumnCount = counts.quickPicks
                return
            }
            guard counts.tracks != topTracksColumnCount || counts.quickPicks != quickPickColumnCount else {
                return
            }
            withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
                topTracksColumnCount = counts.tracks
                quickPickColumnCount = counts.quickPicks
            }
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .accessibilityIdentifier("scroll.startpage")
        // The library's albums and playlists, which otherwise load only when those sections open.
        .task {
            if !store.albumsPagination.isLoaded {
                try? await albumService.loadUserAlbums()
            }
            if !store.playlistsPagination.isLoaded {
                try? await playlistService.loadUserPlaylists()
            }
        }
        // Personalized dynamic daylist for the leading card of Personal Mixes.
        .task(id: startpagePrefs.showGenreMixes) {
            guard startpagePrefs.showGenreMixes else { return }
            if store.playlists[Self.daylistPlaylistId] == nil {
                try? await playlistService.ensurePlaylistLoaded(playlistId: Self.daylistPlaylistId)
            }
        }
        // Tracks and artists, both over the picker's range.
        .task(id: range) {
            await loadTopContent()
        }
        .onAppear {
            if !cachedShelves.hasComputed {
                refreshCachedShelves()
            }
        }
        .onChange(of: shelvesCacheKey) { _, _ in
            refreshCachedShelves()
        }
    }

    private var topTracksTransitionKey: String {
        let state = if topContentFailed {
            "error"
        } else if store.topContent[range] != nil {
            "loaded"
        } else {
            "loading"
        }
        return "\(range.rawValue)-\(state)"
    }

    /// Loads the picker's range, and remembers when that left it absent: a failed load stores
    /// nothing, and the section would otherwise wait forever.
    private func loadTopContent() async {
        topContentFailed = false
        await homeService.loadTopContent(range: range)
        // A load superseded by another range's leaves the state to that one.
        guard !Task.isCancelled else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            topContentFailed = store.topContent[range] == nil
        }
    }

    // MARK: - Sections & Quick Picks

    private func focusTabBar(scale s: CGFloat) -> some View {
        HStack(spacing: 2 * s) {
            ForEach(FocusTab.allCases, id: \.self) { tab in
                let isSelected = focusTab == tab
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        focusTab = tab
                    }
                } label: {
                    Text(tab.titleKey)
                        .font(.system(size: 12.5 * s, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .padding(.horizontal, 14 * s)
                        .padding(.vertical, 7 * s)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.primary.opacity(0.14))
                            }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        .padding(3 * s)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 28 * s)
        .padding(.top, 10 * s)
        .padding(.bottom, 2 * s)
    }

    private var rangePicker: some View {
        Picker("home.range", selection: Binding(
            get: { range },
            set: { next in
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    range = next
                }
            },
        )) {
            ForEach(TopContentRange.allCases, id: \.self) { range in
                Text(range.titleKey).tag(range)
            }
        }
        .pickerStyle(.segmented)
        // Never focused: a focused picker takes the space bar, which plays and pauses.
        .focusable(false)
        .labelsHidden()
        .fixedSize()
    }

    @ViewBuilder
    private func combinedTopSection(scale s: CGFloat) -> some View {
        SectionHeader(title: Text("home.top")) {
            HStack(spacing: 10 * s) {
                Picker("home.top.mode", selection: Binding(
                    get: { topMode },
                    set: { next in
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                            topMode = next
                        }
                    },
                )) {
                    ForEach(TopMode.allCases, id: \.self) { mode in
                        Text(mode.titleKey).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .focusable(false)
                .labelsHidden()
                .fixedSize()

                rangePicker
            }
        }

        let transitionKey = "\(topMode.rawValue)-\(topTracksTransitionKey)"
        ZStack {
            Group {
                if topMode == .tracks {
                    topTracks
                } else if store.topContent[range] == nil && !topContentFailed {
                    CardShelfSkeleton(count: 8, cardSize: 130, circular: true)
                } else if topArtists.isEmpty {
                    Text("home.top_content_failed")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    CardRow {
                        ForEach(topArtists) { artist in
                            ArtistCard(artist: artist, size: 130)
                        }
                    }
                }
            }
            .id(transitionKey)
            .transition(.asymmetric(
                insertion: .opacity.combined(with: .scale(scale: 0.985)).combined(with: .offset(y: 6)),
                removal: .opacity,
            ))
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: transitionKey)
    }

    private func quickPicksGrid(items: [HomeItem], scale s: CGFloat) -> some View {
        let cap = quickPickColumnCount == 4 ? 8 : 6
        let visible = Array(items.prefix(cap))
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10 * s), count: quickPickColumnCount)

        return GlassEffectContainer(spacing: 10 * s) {
            LazyVGrid(columns: columns, spacing: 10 * s) {
                ForEach(visible) { item in
                    quickPickTile(for: item, scale: s)
                        .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 28 * s)
    }

    @ViewBuilder
    private func quickPickTile(for item: HomeItem, scale s: CGFloat) -> some View {
        switch item {
        case let .album(id):
            if let album = store.albums[id] {
                QuickPickTile(
                    title: album.name,
                    subtitle: album.artistName,
                    images: album.images,
                    isCircular: false,
                    scale: s,
                ) {
                    navigationCoordinator.navigateToAlbumSection(albumId: id)
                }
            }
        case let .playlist(id):
            if let playlist = store.playlists[id] {
                QuickPickTile(
                    title: playlist.name,
                    subtitle: subtitle(for: playlist),
                    images: playlist.images,
                    isCircular: false,
                    scale: s,
                ) {
                    navigationCoordinator.navigateToPlaylistSection(playlistId: id)
                }
            }
        case let .artist(id):
            if let artist = store.artists[id] {
                QuickPickTile(
                    title: artist.name,
                    subtitle: String(localized: "nav.artists"),
                    images: artist.images,
                    isCircular: true,
                    scale: s,
                ) {
                    navigationCoordinator.navigateToArtistSection(artistId: id)
                }
            }
        }
    }

    /// An id with no entity draws nothing: the shelf is stored as ids, and a card cannot be drawn
    /// from one alone.
    @ViewBuilder
    private func card(for item: HomeItem) -> some View {
        switch item {
        case let .album(id):
            if let album = store.albums[id] {
                AlbumCard(album: album, size: Self.cardSize)
            }
        case let .playlist(id):
            if let playlist = store.playlists[id] {
                PlaylistCard(playlist: playlist, subtitle: subtitle(for: playlist), size: Self.cardSize)
            }
        case let .artist(id):
            if let artist = store.artists[id] {
                ArtistCard(artist: artist, size: Self.cardSize)
            }
        }
    }

    // MARK: - Top tracks

    private var topTrackList: [Track] {
        (store.topContent[range]?.trackIds ?? []).compactMap { store.tracks[$0] }
    }

    private var topArtists: [Artist] {
        (store.topContent[range]?.artistIds ?? []).compactMap { store.artists[$0] }
    }

    @ViewBuilder
    private var topTracks: some View {
        let tracks = topTrackList
        if topContentFailed {
            HStack {
                Text("home.top_content_failed")
                    .foregroundStyle(.secondary)
                Button("action.try_again") {
                    Task { await loadTopContent() }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 60)
        } else if store.topContent[range] == nil {
            StartpageTopTracksSkeleton(count: 10)
        } else {
            let s = UIScaleState.shared.scale
            let columns = Array(
                repeating: GridItem(.flexible(), spacing: 16 * s),
                count: topTracksColumnCount,
            )
            LazyVGrid(columns: columns, spacing: 2 * s) {
                ForEach(tracks.enumerated(), id: \.element.id) { index, track in
                    TopTrackRow(rank: index + 1, track: track)
                        .onTapGesture(count: SmartAudioPreferences.shared.playOnSingleClick ? 1 : 2) {
                            play(track)
                        }
                }
            }
            .padding(.horizontal, 28 * s)
        }
    }

    /// Plays the track double-clicked, and Soloist's autoplay goes on after it, as search does.
    /// The top tracks are no context Spotify can name, and Soloist plays nothing of a list sent
    /// without one (issue 242). One Spotify will not play starts nothing, as in every list.
    private func play(_ track: Track) {
        if SmartAudioPreferences.shared.playOnSingleClick, (NSApp.currentEvent?.clickCount ?? 1) > 1 {
            return
        }
        if let message = track.unplayableMessage {
            playbackViewModel.errorMessage = message
            return
        }
        Task {
            await playbackViewModel.play(uri: track.uri)
        }
    }

    // MARK: - Playlists & Personalized Shelves

    private struct CachedShelves {
        var genreMixesTitle = ""
        var genreMixesItems: [HomeItem] = []
        var madeForYouTitle = ""
        var madeForYouItems: [HomeItem] = []
        var recommendedStationsTitle = ""
        var recommendedStationsItems: [HomeItem] = []
        var hasComputed = false
    }

    private struct ShelvesCacheKey: Equatable {
        let homeSectionCount: Int
        let homeItemCount: Int
        let firstHomeTitle: String?
        let lastHomeId: String?
        let userPlaylistCount: Int
        let playlistCount: Int
        let hasDaylist: Bool
    }

    private var shelvesCacheKey: ShelvesCacheKey {
        ShelvesCacheKey(
            homeSectionCount: store.homeSections.count,
            homeItemCount: store.homeSections.reduce(0) { $0 &+ $1.items.count },
            firstHomeTitle: store.homeSections.first?.title,
            lastHomeId: store.homeSections.last?.id,
            userPlaylistCount: store.userPlaylistIds.count,
            playlistCount: store.playlists.count,
            hasDaylist: store.playlists[Self.daylistPlaylistId] != nil,
        )
    }

    private func refreshCachedShelves() {
        let span = PerfProbe.beginSpan("Startpage.refreshShelves")
        defer { PerfProbe.endSpan(span) }
        let nonRecent = store.homeSections.filter { !$0.isRecentlyPlayed }

        func matchingSection(keywords: [String], excluding: [String] = []) -> HomeSection? {
            nonRecent.first { section in
                guard let title = section.title?.lowercased(), !title.isEmpty else { return false }
                let hitsKeyword = keywords.contains { title.contains($0) }
                let hitsExcluded = excluding.contains { title.contains($0) }
                return hitsKeyword && !hitsExcluded
            }
        }

        let matchedGenreMixes = matchingSection(
            keywords: ["your top mixes", "top mixes", "personal mixes", "genre mixes", "your mixes", "deine mix", "миксы", "подборк", "жанр"],
            excluding: ["made for", "daily mix", "сделано для"],
        )
        let matchedMadeForYou = matchingSection(
            keywords: ["made for", "сделано для", "специально для", "создано для", "für dich", "conçu pour", "daily mix"],
        )
        let matchedStations = matchingSection(
            keywords: ["recommended station", "recommended radio", "popular radio", "radio station", "stations", "станц", "радио"],
        )

        var lazyCandidateIds: [String]?
        func candidateIds() -> [String] {
            if let existing = lazyCandidateIds { return existing }
            var ids: [String] = []
            for section in store.homeSections {
                for item in section.items {
                    if case let .playlist(id) = item {
                        ids.append(id)
                    }
                }
            }
            ids.append(contentsOf: store.userPlaylistIds)
            lazyCandidateIds = ids
            return ids
        }

        let daylistItem: HomeItem? = {
            if store.playlists[Self.daylistPlaylistId] != nil {
                return .playlist(Self.daylistPlaylistId)
            }
            if let found = store.playlists.values.first(where: { $0.name.localizedCaseInsensitiveContains("daylist") }) {
                return .playlist(found.id)
            }
            return nil
        }()

        // Genre Mixes
        var genreItems: [HomeItem] = []
        var seenGenre = Set<HomeItem>()
        if let daylistItem, seenGenre.insert(daylistItem).inserted {
            genreItems.append(daylistItem)
        }
        if let matched = matchedGenreMixes {
            for item in matched.items where seenGenre.insert(item).inserted {
                genreItems.append(item)
            }
        }
        if genreItems.count <= 1 {
            for id in candidateIds() {
                guard let pl = store.playlists[id],
                      pl.id != Self.daylistPlaylistId,
                      !pl.name.localizedCaseInsensitiveContains("daylist"),
                      !pl.name.localizedCaseInsensitiveContains("daily mix")
                else { continue }
                let lower = pl.name.lowercased()
                let isSpotifyOwned = pl.ownerId == "spotify" || pl.ownerName.caseInsensitiveCompare("Spotify") == .orderedSame
                if isSpotifyOwned, lower.contains("mix") || lower.contains("микс") {
                    let item = HomeItem.playlist(id)
                    if seenGenre.insert(item).inserted {
                        genreItems.append(item)
                        if genreItems.count >= 16 { break }
                    }
                }
            }
        }

        // Made For You
        let madeItems: [HomeItem]
        if let matched = matchedMadeForYou, !matched.items.isEmpty {
            madeItems = Array(matched.items.prefix(16))
        } else {
            var result: [HomeItem] = []
            var seen = Set<HomeItem>()
            let markers = ["daily mix", "discover weekly", "release radar", "on repeat", "repeat rewind", "радар новинок", "открытия недели", "микс дня"]
            for id in candidateIds() {
                guard let pl = store.playlists[id] else { continue }
                let lower = pl.name.lowercased()
                let isSpotifyOwned = pl.ownerId == "spotify" || pl.ownerName.caseInsensitiveCompare("Spotify") == .orderedSame
                if isSpotifyOwned, markers.contains(where: { lower.contains($0) }) {
                    let item = HomeItem.playlist(id)
                    if seen.insert(item).inserted {
                        result.append(item)
                        if result.count >= 16 { break }
                    }
                }
            }
            madeItems = result
        }

        // Recommended Stations
        let stationItems: [HomeItem]
        if let matched = matchedStations, !matched.items.isEmpty {
            stationItems = Array(matched.items.prefix(16))
        } else {
            var result: [HomeItem] = []
            var seen = Set<HomeItem>()
            for id in candidateIds() {
                guard let pl = store.playlists[id] else { continue }
                let lower = pl.name.lowercased()
                let isSpotifyOwned = pl.ownerId == "spotify" || pl.ownerName.caseInsensitiveCompare("Spotify") == .orderedSame
                if isSpotifyOwned, (lower.contains("radio") || lower.contains("радио") || lower.contains("station")) {
                    let item = HomeItem.playlist(id)
                    if seen.insert(item).inserted {
                        result.append(item)
                        if result.count >= 16 { break }
                    }
                }
            }
            stationItems = result
        }

        cachedShelves = CachedShelves(
            genreMixesTitle: matchedGenreMixes?.title ?? String(localized: "home.section.genre_mixes"),
            genreMixesItems: Array(genreItems.prefix(16)),
            madeForYouTitle: matchedMadeForYou?.title ?? String(localized: "home.section.made_for_you"),
            madeForYouItems: madeItems,
            recommendedStationsTitle: matchedStations?.title ?? String(localized: "home.section.recommended_stations"),
            recommendedStationsItems: stationItems,
            hasComputed: true,
        )
    }

    private var albums: [Album] {
        store.userAlbumIds.prefix(Self.albumLimit).compactMap { store.albums[$0] }
    }

    /// Its owner. The handoff gives the listener's own playlists their track count, which the
    /// library and the home page do not name: they record an unknown count as 0.
    private func subtitle(for playlist: Playlist) -> String {
        localizedTextString("metadata.by_owner", playlist.ownerName)
    }

    // MARK: - Empty

    /// Loading, failure and "Spotify sent nothing" share a frame rather than three blocks.
    private var placeholder: some View {
        Group {
            if store.homeIsLoading {
                StartpageSkeleton()
            } else if let error = store.homeErrorMessage {
                ContentUnavailableView {
                    Label("startpage.error", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("action.try_again") {
                        Task { await homeService.refresh() }
                    }
                }
            } else {
                ContentUnavailableView(
                    "startpage.empty",
                    systemImage: "house",
                    description: Text("startpage.empty.description"),
                )
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }
}

// MARK: - Top track row

/// One of the top tracks: its rank, a 36 pt cover, title over artist, and a separator under it.
private struct TopTrackRow: View {
    let rank: Int
    let track: Track

    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.startpageArtworkSaturation) private var artworkSaturation
    @State private var isHovering = false

    var body: some View {
        let s = UIScaleState.shared.scale
        HStack(spacing: 10 * s) {
            Text(rank, format: .number)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 18 * s, alignment: .trailing)

            Artwork(
                images: track.images,
                size: (36 * s).rounded(),
                shape: Self.artworkShape,
                symbol: "music.note",
                symbolFont: .caption,
            )
            .saturation(isHovering ? 1.0 : artworkSaturation)
            .overlay {
                if isHovering && track.isPlayable {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.black.opacity(0.45))
                        .overlay {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.white)
                        }
                }
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(track.name)
                if let artistId = track.artistId {
                    ClickableMetadataText(text: track.artistName, font: .subheadline) {
                        navigationCoordinator.navigateToArtistSection(artistId: artistId)
                    }
                } else {
                    Text(track.artistName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(isHovering ? 0.075 : 0)),
        )
        .scaleEffect(isHovering ? 1.016 : 1.0)
        .offset(x: isHovering ? 3 : 0)
        .overlay(alignment: .bottom) {
            Divider()
                .opacity(isHovering ? 0 : 1)
        }
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .animation(.spring(response: 0.24, dampingFraction: 0.76), value: isHovering)
        .opacity(track.isPlayable ? 1 : 0.5)
        .help(ifAny: track.unplayableMessage)
    }

    /// Built once rather than on every redraw, as `TrackRow`'s is.
    private static let artworkShape = AnyShape(.rect(cornerRadius: 4))
}

private struct QuickPickTile: View {
    let title: String
    let subtitle: String
    let images: ImageSet
    let isCircular: Bool
    let scale: CGFloat
    let action: () -> Void

    @Environment(\.startpageArtworkSaturation) private var artworkSaturation
    @State private var isHovering = false

    var body: some View {
        let artSize = (46 * scale).rounded()
        let corner = (12 * scale).rounded()

        Button(action: action) {
            HStack(spacing: 11 * scale) {
                Artwork(
                    images: images,
                    size: artSize,
                    shape: isCircular ? AnyShape(.circle) : AnyShape(.rect(cornerRadius: 6 * scale)),
                    symbol: isCircular ? "person.circle.fill" : "music.note",
                    symbolFont: .body,
                )
                .saturation(isHovering ? 1.0 : artworkSaturation)

                VStack(alignment: .leading, spacing: 2 * scale) {
                    Text(title)
                        .font(.system(size: 13 * scale, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11.5 * scale))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(6 * scale)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: corner, style: .continuous))
            .contentShape(.rect(cornerRadius: corner))
            .scaleEffect(isHovering ? 1.015 : 1.0)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovering = $0 }
        .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isHovering)
    }
}

private extension TopContentRange {
    var titleKey: LocalizedStringKey {
        switch self {
        case .short: "home.range.short"
        case .mid: "home.range.mid"
        case .long: "home.range.long"
        }
    }
}
