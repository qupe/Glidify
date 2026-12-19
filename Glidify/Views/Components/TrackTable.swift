//
//  TrackTable.swift
//  Spotifly
//
//  The tracks of a list as a sortable table
//

import SwiftUI
import UniformTypeIdentifiers

/// One row of a `TrackTable`: a track at its place in the list it came from.
struct TrackTableRow: Identifiable {
    /// Unique per row, as a track can be listed twice: the item's uid where the list has one.
    let id: String
    /// Its place in the list, from 1, which the # column shows and sorts by.
    let number: Int
    let track: Track
    var addedAt: Date?
    /// The playlist item's uid, which removing it from its playlist names.
    var itemUid: String?
    /// Greyed: in the queue, a row already played or one the player could not name.
    var isDimmed = false
    /// A short tag after the title: in the queue, where the row came from (Q, C, A).
    var tag: String?

    var title: String {
        track.name
    }

    var album: String {
        track.albumName ?? ""
    }

    var addedSortKey: Date {
        addedAt ?? .distantPast
    }

    var durationMs: Int {
        track.durationMs
    }

    /// Whether this row is the one playing.
    ///
    /// **Position wins over uri where the list knows it.** A list can legitimately hold the
    /// same recording twice — an album with a reprise, a playlist a track was added to twice,
    /// or two catalogue entries that relink to one market id (see AGENTS.md, "Relinking is
    /// many-to-one") — and matching on uri lights up every one of them. That drew two rows of
    /// an eleven-track queue green while only one of them advanced.
    ///
    /// Only the queue names a current row, because only the queue has a current *position*.
    /// An album page or a playlist has nothing better than the uri to go on.
    func isPlaying(currentRowId: String?, playingUri: String?) -> Bool {
        if let currentRowId {
            return id == currentRowId
        }
        return track.uri == playingUri
    }
}

enum TrackTableColumn: Hashable {
    case number
    case album
    case added
    case plays
}

/// The tracks of a list as the redesign shows them (`plans/done/redesign-favorites.md`): a
/// sortable `Table` with the columns a page asks for, a click to select, a double-click to play,
/// the track menu on a right click, and a heart and the menu in each row. The playing row is in
/// the accent colour, with an animated waveform for its number.
struct TrackTable<Header: View>: View {
    /// The columns a page may leave out. Titel, Dauer and the row's actions are always there.
    typealias Column = TrackTableColumn

    let rows: [TrackTableRow]
    var columns: Set<Column> = [.number]
    /// Where the menu is opened from, which decides what it offers.
    let currentSection: NavigationItem
    /// The page's selection, such as the playlist a row can be removed from.
    var selectionId: String?
    /// Whether the headers sort; a queue keeps its order.
    var sortable = true
    /// The row playing, where the list knows it by position (`TrackTableRow.isPlaying`); the
    /// table scrolls to it on "Scroll to Current Track".
    var currentRowId: String?
    /// Moves the row with this id to sit before the row now at the index, or last past the end;
    /// nil where rows do not move.
    var reorder: (@MainActor @Sendable (_ id: String, _ insertionIndex: Int) -> Void)?
    let play: (TrackTableRow) -> Void
    @ViewBuilder var header: () -> Header

    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(AppStore.self) private var store
    @Environment(TrackService.self) private var trackService
    @Environment(PlaylistService.self) private var playlistService
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.libraryLeadingInset) private var libraryLeadingInset
    @Environment(\.colorScheme) private var colorScheme

    private struct SortCacheKey: Equatable {
        let column: TrackTableSortColumn
        let ascending: Bool
        let sortable: Bool
        let rowsRevision: Int
    }

    @State private var sortColumn: TrackTableSortColumn = .number
    @State private var sortAscending = true
    @State private var cachedSortedRows: [TrackTableRow] = []
    @State private var scrollTriggerId: UUID?
    @State private var viewportWidth: CGFloat = 960
    /// The track the menu's "New Playlist…" was chosen for. Held here: a menu's content cannot
    /// present anything of its own.
    @State private var newPlaylistTrackId: String?

    private var rowsIdHash: Int {
        var hasher = Hasher()
        let count = rows.count
        hasher.combine(count)
        guard count > 0 else { return hasher.finalize() }
        let step = max(1, count / 16)
        var i = 0
        while i < count {
            hasher.combine(rows[i].track.id)
            i += step
        }
        hasher.combine(rows[count - 1].track.id)
        return hasher.finalize()
    }

    private var rowsRevision: Int {
        var hasher = Hasher()
        let count = rows.count
        hasher.combine(count)
        if count > 0 {
            let step = max(1, count / 16)
            var i = 0
            while i < count {
                let row = rows[i]
                hasher.combine(row.id)
                hasher.combine(row.number)
                hasher.combine(row.track.playCount)
                hasher.combine(row.track.isPlayable)
                hasher.combine(row.isDimmed)
                hasher.combine(row.tag)
                i += step
            }
            let last = rows[count - 1]
            hasher.combine(last.id)
            hasher.combine(last.number)
            hasher.combine(last.track.playCount)
            hasher.combine(last.track.isPlayable)
            hasher.combine(last.isDimmed)
            hasher.combine(last.tag)
        }
        return hasher.finalize()
    }

    private var headerRevision: Int {
        var hasher = Hasher()
        hasher.combine(currentSection)
        hasher.combine(selectionId)
        hasher.combine(rows.count)
        hasher.combine(store.userAlbumIds.count)
        hasher.combine(store.userPlaylistIds.count)
        hasher.combine(store.userArtistIds.count)
        hasher.combine(colorScheme)
        hasher.combine(AccentColorState.shared.option.rawValue)
        return hasher.finalize()
    }

    private var sortCacheKey: SortCacheKey {
        SortCacheKey(
            column: sortColumn,
            ascending: sortAscending,
            sortable: sortable,
            rowsRevision: rowsRevision,
        )
    }

    private var displayedRows: [TrackTableRow] {
        guard sortable, !(sortColumn == .number && sortAscending) else {
            return rows
        }
        return cachedSortedRows
    }

    private func computeSortedRows() -> [TrackTableRow] {
        guard sortable, !(sortColumn == .number && sortAscending) else {
            return rows
        }
        return PerfProbe.measure("TrackTable.sort", detail: "\(rows.count) rows") {
            rows.sorted { lhs, rhs in
                let ordered: Bool = switch sortColumn {
                case .number:
                    lhs.number < rhs.number
                case .title:
                    lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                case .album:
                    lhs.album.localizedCaseInsensitiveCompare(rhs.album) == .orderedAscending
                case .added:
                    lhs.addedSortKey < rhs.addedSortKey
                case .plays:
                    (lhs.track.playCount ?? -1) < (rhs.track.playCount ?? -1)
                case .duration:
                    lhs.durationMs < rhs.durationMs
                }
                return sortAscending ? ordered : !ordered
            }
        }
    }

    var body: some View {
        let _ = PerfProbe.recordRender("TrackTable.\(currentSection)")
        let s = UIScaleState.shared.scale
        let rowsToShow = displayedRows
        let rowStride: CGFloat = (48 * s).rounded() + 2
        let tableHeight: CGFloat = CGFloat(rowsToShow.count) * rowStride

        ScrollView {
            VStack(spacing: 0) {
                header()

                headerBar(scale: s)
                Divider()
                    .opacity(0.6)

                AppKitTrackTableRepresentable(
                    rows: rowsToShow,
                    rowsRevision: rowsRevision,
                    columns: columns,
                    currentSection: currentSection,
                    selectionId: selectionId,
                    sortable: sortable,
                    sortColumn: sortColumn,
                    sortAscending: sortAscending,
                    isInListOrder: isInListOrder,
                    currentRowId: currentRowId,
                    playingUri: playbackViewModel.currentTrackUri,
                    isPlaybackActive: playbackViewModel.isPlaying,
                    favoriteTrackIds: store.favoriteTrackIds,
                    uiScale: s,
                    accentOption: AccentColorState.shared.option,
                    colorScheme: colorScheme,
                    selectedArtistId: navigationCoordinator.selectedArtistId,
                    selectedAlbumId: navigationCoordinator.selectedAlbumId,
                    scrollTriggerId: scrollTriggerId,
                    canReorder: reorder != nil,
                    store: store,
                    trackService: trackService,
                    playlistService: playlistService,
                    playbackViewModel: playbackViewModel,
                    navigationCoordinator: navigationCoordinator,
                    onPlayRow: { row in playRow(row) },
                    onReorder: reorder,
                    onNewPlaylist: { trackId in newPlaylistTrackId = trackId },
                )
                .frame(height: max(0, tableHeight))
                .padding(.vertical, 8)
            }
            .padding(.leading, libraryLeadingInset)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            if width > 0, abs(width - viewportWidth) >= 24 {
                viewportWidth = width
            }
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .accessibilityIdentifier("scroll.trackTable.\(currentSection)")
        .onReceive(NotificationCenter.default.publisher(for: .scrollToCurrentTrack)) { _ in
            scrollTriggerId = UUID()
        }
        // One check for every row's heart, rather than one per row as it scrolls in; again when
        // the rows change, which a queue does at the same count.
        .task(id: rowsIdHash) {
            guard currentSection != .favorites else { return }
            await trackService.ensureFavoriteStatuses(trackIds: rows.map(\.track.id))
        }
        .onChange(of: sortCacheKey, initial: true) { _, _ in
            let next = computeSortedRows()
            if sortable, !(sortColumn == .number && sortAscending) {
                cachedSortedRows = next
            } else if !cachedSortedRows.isEmpty {
                cachedSortedRows = []
            }
        }
        .newPlaylistPrompt(
            isPresented: Binding(get: { newPlaylistTrackId != nil }, set: {
                if !$0 {
                    newPlaylistTrackId = nil
                }
            }),
            trackId: newPlaylistTrackId,
            onAdded: {},
        )
    }

    private func headerBar(scale s: CGFloat) -> some View {
        let contentW = max(0, viewportWidth - libraryLeadingInset)
        let albumColWidth = min(340 * s, max(120 * s, (contentW * 0.27).rounded()))
        return HStack(spacing: 12 * s) {
            if columns.contains(.number) {
                headerButton(column: .number, alignment: .trailing) {
                    Text("table.number")
                }
                .frame(width: 34 * s, alignment: .trailing)
            }

            headerButton(column: .title, alignment: .leading) {
                Text("table.title")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if columns.contains(.album) {
                headerButton(column: .album, alignment: .leading) {
                    Text("table.album")
                }
                .frame(width: albumColWidth, alignment: .leading)
            }

            if columns.contains(.added) {
                headerButton(column: .added, alignment: .leading) {
                    Text("table.added")
                }
                .frame(width: 112 * s, alignment: .leading)
            }

            if columns.contains(.plays) {
                headerButton(column: .plays, alignment: .trailing) {
                    Text("table.plays")
                }
                .frame(width: 124 * s, alignment: .trailing)
            }

            headerButton(column: .duration, alignment: .trailing) {
                Text("table.duration")
            }
            .frame(width: 52 * s, alignment: .trailing)

            Spacer()
                .frame(width: 56 * s)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12 + 10 * s)
        .frame(height: (28 * s).rounded())
    }

    @ViewBuilder
    private func headerButton(
        column: TrackTableSortColumn,
        alignment: Alignment,
        @ViewBuilder label: () -> some View,
    ) -> some View {
        if sortable {
            Button {
                if sortColumn == column {
                    sortAscending.toggle()
                } else {
                    sortColumn = column
                    sortAscending = true
                }
            } label: {
                HStack(spacing: 3) {
                    label()
                    if sortColumn == column {
                        Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                }
                .frame(maxWidth: .infinity, alignment: alignment)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        } else {
            label()
        }
    }

    /// Whether the rows stand in the list's own order: unsorted, or sorted by # ascending, which
    /// the header leaves behind once clicked back.
    private var isInListOrder: Bool {
        sortColumn == .number && sortAscending
    }

    /// A track Spotify will not play starts nothing, and says why, as in every list.
    private func playRow(_ row: TrackTableRow) {
        if let message = row.track.unplayableMessage {
            playbackViewModel.errorMessage = message
        } else {
            play(row)
        }
    }
}

extension TrackTable where Header == EmptyView {
    init(
        rows: [TrackTableRow],
        columns: Set<Column> = [.number],
        currentSection: NavigationItem,
        selectionId: String? = nil,
        sortable: Bool = true,
        currentRowId: String? = nil,
        reorder: (@MainActor @Sendable (_ id: String, _ insertionIndex: Int) -> Void)? = nil,
        play: @escaping (TrackTableRow) -> Void,
    ) {
        self.init(
            rows: rows,
            columns: columns,
            currentSection: currentSection,
            selectionId: selectionId,
            sortable: sortable,
            currentRowId: currentRowId,
            reorder: reorder,
            play: play,
            header: { EmptyView() },
        )
    }
}

