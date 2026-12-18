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

    private enum SortColumn {
        case number
        case title
        case album
        case added
        case plays
        case duration
    }

    private struct SortCacheKey: Equatable {
        let column: SortColumn
        let ascending: Bool
        let sortable: Bool
        let rowsRevision: Int
    }

    private struct VisibleWindow: Equatable {
        var start: Int
        var end: Int
    }

    @State private var sortColumn: SortColumn = .number
    @State private var sortAscending = true
    @State private var selection: TrackTableRow.ID?
    @State private var cachedSortedRows: [TrackTableRow] = []
    @State private var isScrolling = false
    @State private var visibleWindow = VisibleWindow(start: 0, end: 32)
    @State private var headerHeight: CGFloat = 240
    @State private var viewportHeight: CGFloat = 760
    @State private var viewportWidth: CGFloat = 960
    @State private var scrollPosition = ScrollPosition(edge: .top)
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

    private var sortCacheKey: SortCacheKey {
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
                i += step
            }
            let last = rows[count - 1]
            hasher.combine(last.id)
            hasher.combine(last.number)
            hasher.combine(last.track.playCount)
        }
        return SortCacheKey(
            column: sortColumn,
            ascending: sortAscending,
            sortable: sortable,
            rowsRevision: hasher.finalize(),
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
        table
            .onReceive(NotificationCenter.default.publisher(for: .scrollToCurrentTrack)) { _ in
                guard let currentRowId,
                      let idx = displayedRows.firstIndex(where: { $0.id == currentRowId || $0.track.uri == playbackViewModel.currentTrackUri })
                else { return }
                let s = UIScaleState.shared.scale
                let rowStride = (48 * s).rounded() + 2
                let targetY = max(0, headerHeight + CGFloat(idx) * rowStride - viewportHeight * 0.4)
                withAnimation(.easeInOut(duration: 0.25)) {
                    scrollPosition.scrollTo(y: targetY)
                }
            }
    }

    private var table: some View {
        let s = UIScaleState.shared.scale
        let rowHeight = (48 * s).rounded()
        let rowSpacing: CGFloat = 2
        let rowStride = rowHeight + rowSpacing
        let albumColWidth = min(340 * s, max(120 * s, (viewportWidth * 0.27).rounded()))
        let totalRows = displayedRows.count
        let safeStart = totalRows > 0 ? min(max(0, visibleWindow.start), totalRows - 1) : 0
        let safeEnd = totalRows > 0 ? min(totalRows, max(safeStart + 1, visibleWindow.end)) : 0
        let totalListHeight = totalRows > 0
            ? max(0, CGFloat(totalRows) * rowStride - rowSpacing)
            : 0

        return ScrollView {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    header()

                    headerBar
                    Divider()
                        .opacity(0.6)
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    (proxy.size.height / 4).rounded() * 4
                } action: { h in
                    if h > 0, abs(h - headerHeight) >= 4 {
                        headerHeight = h
                    }
                }

                let playingUri = playbackViewModel.currentTrackUri
                let playbackActive = playbackViewModel.isPlaying

                ZStack(alignment: .topLeading) {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: totalListHeight)

                    if totalRows > 0 {
                        VStack(spacing: rowSpacing) {
                            ForEach(displayedRows[safeStart ..< safeEnd]) { row in
                                let isRowPlaying = row.isPlaying(currentRowId: currentRowId, playingUri: playingUri)
                                let rowView = TrackTableRowView(
                                    row: row,
                                    columns: columns,
                                    currentSection: currentSection,
                                    selectionId: selectionId,
                                    isPlaying: isRowPlaying,
                                    isPlaybackActive: isRowPlaying && playbackActive,
                                    isSelected: selection == row.id,
                                    isScrolling: isScrolling,
                                    albumColWidth: albumColWidth,
                                    onSelect: { selection = row.id },
                                    onPlay: { playRow(row) },
                                    onNewPlaylist: { newPlaylistTrackId = row.track.id },
                                )
                                .equatable()
                                .layoutFirewall()
                                .frame(height: rowHeight)
                                .id(row.id)

                                if reorder != nil && isInListOrder {
                                    rowView
                                        .draggable(row.id)
                                        .dropDestination(for: String.self) { items, _ in
                                            guard let droppedId = items.first,
                                                  droppedId != row.id,
                                                  let targetIndex = displayedRows.firstIndex(where: { $0.id == row.id })
                                            else { return false }
                                            reorder?(droppedId, targetIndex)
                                            return true
                                        }
                                } else {
                                    rowView
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .offset(y: CGFloat(safeStart) * rowStride)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .padding(.leading, libraryLeadingInset)
            .trackpadScrollOptimized()
        }
        .scrollPosition($scrollPosition)
        .scrollEdgeEffectStyle(.hard, for: .top)
        .accessibilityIdentifier("scroll.trackTable.\(currentSection)")
        .onScrollGeometryChange(for: VisibleWindow.self) { geo in
            let viewH = max(geo.containerSize.height, 400)
            let topInList = max(0, geo.contentOffset.y + geo.contentInsets.top - headerHeight)
            let rawStart = Int(floor(topInList / rowStride))
            let rawEnd = Int(ceil((topInList + viewH) / rowStride))
            let overscan = 10
            let qStart = max(0, ((rawStart - overscan) / 8) * 8)
            let qEnd = max(qStart + 24, ((rawEnd + overscan + 7) / 8) * 8)
            return VisibleWindow(start: qStart, end: qEnd)
        } action: { _, next in
            if next != visibleWindow {
                visibleWindow = next
            }
        }
        .onGeometryChange(for: CGSize.self) { proxy in
            CGSize(
                width: (proxy.size.width / 120).rounded() * 120,
                height: (proxy.size.height / 40).rounded() * 40,
            )
        } action: { size in
            if size.height > 0, size.height != viewportHeight {
                viewportHeight = size.height
            }
            if size.width > 0, size.width != viewportWidth {
                viewportWidth = size.width
            }
        }
        .onScrollPhaseChange { _, newPhase in
            let scrolling = (newPhase == .interacting || newPhase == .decelerating)
            if scrolling != isScrolling {
                isScrolling = scrolling
            }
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

    private var headerBar: some View {
        let s = UIScaleState.shared.scale
        let albumColWidth = min(340 * s, max(120 * s, (viewportWidth * 0.27).rounded()))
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
        .padding(.horizontal, 22 * s)
        .padding(.vertical, 7 * s)
    }

    @ViewBuilder
    private func headerButton(
        column: SortColumn,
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

// MARK: - Interactive Row & Cells

private struct TrackTableRowView: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row.id == rhs.row.id
            && lhs.row.number == rhs.row.number
            && lhs.row.track.id == rhs.row.track.id
            && lhs.row.track.name == rhs.row.track.name
            && lhs.row.track.playCount == rhs.row.track.playCount
            && lhs.row.track.isPlayable == rhs.row.track.isPlayable
            && lhs.row.isDimmed == rhs.row.isDimmed
            && lhs.row.tag == rhs.row.tag
            && lhs.columns == rhs.columns
            && lhs.currentSection == rhs.currentSection
            && lhs.selectionId == rhs.selectionId
            && lhs.isPlaying == rhs.isPlaying
            && lhs.isPlaybackActive == rhs.isPlaybackActive
            && lhs.isSelected == rhs.isSelected
            && lhs.isScrolling == rhs.isScrolling
            && lhs.albumColWidth == rhs.albumColWidth
    }

    let row: TrackTableRow
    let columns: Set<TrackTableColumn>
    let currentSection: NavigationItem
    let selectionId: String?
    let isPlaying: Bool
    let isPlaybackActive: Bool
    let isSelected: Bool
    let isScrolling: Bool
    let albumColWidth: CGFloat
    let onSelect: () -> Void
    let onPlay: () -> Void
    let onNewPlaylist: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    private static let addedDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("dMMMyyyy")
        return f
    }()

    private static let playCountFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    private var accentColor: Color {
        AccentColorState.shared.option.resolvedColor(for: colorScheme)
    }

    var body: some View {
        let _ = PerfProbe.recordRender("TrackTableRow")
        let s = UIScaleState.shared.scale
        HStack(spacing: 12 * s) {
            if columns.contains(.number) {
                NumberCell(
                    row: row,
                    isPlaying: isPlaying,
                    isPlaybackActive: isPlaybackActive,
                    isHoveringRow: isHovering,
                    onPlay: onPlay,
                )
                .frame(width: 34 * s, alignment: .trailing)
            }

            TitleCell(row: row, isPlaying: isPlaying, isHoveringRow: isHovering)
                .frame(maxWidth: .infinity, alignment: .leading)

            if columns.contains(.album) {
                AlbumCell(row: row, isHoveringRow: isHovering)
                    .frame(width: albumColWidth, alignment: .leading)
            }

            if columns.contains(.added) {
                Group {
                    if let addedAt = row.addedAt {
                        Text(verbatim: Self.addedDateFormatter.string(from: addedAt))
                            .foregroundStyle(.secondary)
                    } else {
                        Color.clear
                    }
                }
                .font(.subheadline)
                .frame(width: 112 * s, alignment: .leading)
                .allowsHitTesting(false)
            }

            if columns.contains(.plays) {
                Group {
                    if let playCount = row.track.playCount {
                        Text(verbatim: Self.playCountFormatter.string(from: NSNumber(value: playCount)) ?? "\(playCount)")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: "—")
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.subheadline)
                .monospacedDigit()
                .frame(width: 124 * s, alignment: .trailing)
                .allowsHitTesting(false)
            }

            Text(row.track.durationFormatted)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 52 * s, alignment: .trailing)
                .allowsHitTesting(false)

            RowActions(
                row: row,
                currentSection: currentSection,
                selectionId: selectionId,
                isHoveringRow: isHovering,
                newPlaylist: onNewPlaylist,
            )
            .frame(width: 56 * s, alignment: .trailing)
        }
        .padding(.horizontal, 10 * s)
        .frame(height: (48 * s).rounded())
        .background {
            if isHovering || isSelected {
                RoundedRectangle(cornerRadius: 8)
                    .fill(rowBackground)
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(accentColor.opacity(0.22), lineWidth: 0.75)
                        }
                    }
            }
        }
        .contentShape(.rect)
        .onTapGesture(count: 2, perform: onPlay)
        .onTapGesture(count: 1, perform: onSelect)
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
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .contextMenu {
            RowMenu(
                row: row,
                currentSection: currentSection,
                selectionId: selectionId,
                newPlaylist: onNewPlaylist,
            )
        }
    }

    private var rowBackground: Color {
        if isSelected {
            return accentColor.opacity(isHovering ? 0.20 : 0.14)
        }
        if isPlaying {
            return accentColor.opacity(isHovering ? 0.14 : 0.08)
        }
        return isHovering ? Color.primary.opacity(0.065) : .clear
    }
}

/// The row's number, play button on hover, or a waveform moving while its track plays.
private struct NumberCell: View {
    let row: TrackTableRow
    let isPlaying: Bool
    let isPlaybackActive: Bool
    let isHoveringRow: Bool
    let onPlay: () -> Void

    var body: some View {
        Group {
            if isHoveringRow && row.track.isPlayable {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tint)
                        .frame(width: 22, height: 22)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            } else if isPlaying {
                Image(systemName: "waveform")
                    .foregroundStyle(.tint)
                    .symbolEffect(.variableColor.iterative, isActive: isPlaybackActive)
            } else {
                Text(verbatim: "\(row.number)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .animation(.easeOut(duration: 0.12), value: isHoveringRow)
    }
}

/// A 32 pt cover beside the title over the artist; the accent while the track plays, and dimmed
/// once played, or, with the reason as tooltip, where Spotify will not play it.
private struct TitleCell: View {
    let row: TrackTableRow
    let isPlaying: Bool
    let isHoveringRow: Bool

    @Environment(NavigationCoordinator.self) private var navigationCoordinator

    private var track: Track {
        row.track
    }

    private static let artworkShape = AnyShape(.rect(cornerRadius: 4))

    var body: some View {
        let _ = PerfProbe.recordRender("TrackTableRow")
        let s = UIScaleState.shared.scale
        HStack(spacing: 10 * s) {
            Artwork(images: track.images, size: (32 * s).rounded(), shape: Self.artworkShape, symbol: "music.note", symbolFont: .caption, placeholderWhileLoading: true)
                .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 1) {
                Text(track.name)
                    .fontWeight(isPlaying ? .medium : .regular)
                    .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .allowsHitTesting(false)
                if isHoveringRow, let artistId = track.artistId, navigationCoordinator.selectedArtistId != artistId {
                    ClickableMetadataText(text: track.artistName, font: .subheadline) {
                        navigationCoordinator.navigateToArtistSection(artistId: artistId)
                    }
                } else {
                    Text(track.artistName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }
            .lineLimit(1)

            if let tag = row.tag {
                Text(verbatim: tag)
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: .rect(cornerRadius: 3))
            }
        }
        .padding(.vertical, 3)
        .opacity(track.isPlayable && !row.isDimmed ? 1 : 0.5)
        .help(ifAny: track.unplayableMessage)
    }
}

private struct AlbumCell: View {
    let row: TrackTableRow
    let isHoveringRow: Bool

    @Environment(NavigationCoordinator.self) private var navigationCoordinator

    var body: some View {
        if isHoveringRow,
           let albumId = row.track.albumId, !row.album.isEmpty,
           navigationCoordinator.selectedAlbumId != albumId
        {
            ClickableMetadataText(text: row.album, font: .body) {
                navigationCoordinator.navigateToAlbumSection(albumId: albumId)
            }
        } else {
            Text(row.album)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .allowsHitTesting(false)
        }
    }
}

/// The heart, red while the track is a favorite, and the track menu.
private struct RowActions: View {
    let row: TrackTableRow
    let currentSection: NavigationItem
    let selectionId: String?
    let isHoveringRow: Bool
    let newPlaylist: () -> Void

    @Environment(AppStore.self) private var store
    @Environment(TrackService.self) private var trackService
    @Environment(PlaybackViewModel.self) private var playbackViewModel

    @State private var isHoveringHeart = false

    var body: some View {
        let isFavorite = store.isFavorite(row.track.id)

        HStack(spacing: 6) {
            if isHoveringRow {
                Button {
                    Task {
                        do {
                            try await trackService.toggleFavorite(trackId: row.track.id)
                        } catch {
                            playbackViewModel.errorMessage = String(localized: "error.update_favorite \(error.localizedDescription)")
                        }
                    }
                } label: {
                    Image(systemName: isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 13))
                        .foregroundStyle(isFavorite ? Color.red : Color.secondary)
                        .frame(width: 24, height: 24)
                        .scaleEffect(isHoveringHeart ? 1.18 : 1.0)
                        .animation(.spring(response: 0.22, dampingFraction: 0.7), value: isHoveringHeart)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { isHoveringHeart = $0 }
                .named(.favoriteToggle(isFavorited: isFavorite))

                Menu {
                    RowMenu(row: row, currentSection: currentSection, selectionId: selectionId, newPlaylist: newPlaylist)
                } label: {
                    Label("action.more", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(.rect)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("action.more")
            } else {
                // Lightweight static glyphs while not hovered avoid mounting per-row
                // AppKit NSPopUpButton menus and tracking areas across long track tables.
                Image(systemName: isFavorite ? "heart.fill" : "heart")
                    .font(.system(size: 13))
                    .foregroundStyle(isFavorite ? Color.red : Color.secondary)
                    .frame(width: 24, height: 24)
                    .opacity(isFavorite ? 1 : 0.45)

                Image(systemName: "ellipsis")
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .opacity(0.45)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// The track menu for a row. "New Playlist…" hands the track to the table, which shows the prompt.
private struct RowMenu: View {
    let row: TrackTableRow
    let currentSection: NavigationItem
    let selectionId: String?
    let newPlaylist: () -> Void

    var body: some View {
        TrackContextMenu(
            track: row.track,
            currentSection: currentSection,
            selectionId: selectionId,
            itemUid: row.itemUid,
            showNewPlaylistDialog: Binding(get: { false }, set: {
                if $0 {
                    newPlaylist()
                }
            }),
        )
    }
}
