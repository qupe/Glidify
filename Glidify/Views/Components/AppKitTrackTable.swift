//
//  AppKitTrackTable.swift
//  Glidify
//
//  Native AppKit NSTableView backend for TrackTable with true cell reuse,
//  single table-level hover tracking, off-main NSImage thumbnail decoding,
//  native NSMenu context menus, and zero-overhead drag-to-reorder.
//

import AppKit
import ImageIO
import ObjectiveC.runtime
import QuartzCore
import SwiftUI

enum TrackTableSortColumn: Equatable {
    case number
    case title
    case album
    case added
    case plays
    case duration
}

// MARK: - Track Drag Payload

extension NSPasteboard.PasteboardType {
    nonisolated static let glidifyTracks = NSPasteboard.PasteboardType("com.qupe.glidify.tracks")
}

nonisolated struct GlidifyTrackDragPayload: Codable, Sendable {
    let rowIds: [String]
    let trackIds: [String]
    let sourceContext: String

    static func decode(from pasteboard: NSPasteboard) -> GlidifyTrackDragPayload? {
        guard let data = pasteboard.data(forType: .glidifyTracks) else { return nil }
        return try? JSONDecoder().decode(GlidifyTrackDragPayload.self, from: data)
    }
}

// MARK: - Off-Main NSImage Thumbnail Cache

@MainActor
enum AppKitArtworkCache {
    private static var inFlight: [NSString: Task<CGImage?, Never>] = [:]
    private static var placeholderCache: [String: NSImage] = [:]

    static func cacheKey(url: URL, maxPixelSize: Int) -> NSString {
        SharedDecodedArtworkCache.cacheKey(url: url, maxPixelSize: maxPixelSize)
    }

    static func cachedImage(for url: URL, maxPixelSize: Int) -> NSImage? {
        SharedDecodedArtworkCache.nsImage(for: url, maxPixelSize: maxPixelSize)
    }

    static func loadImage(for url: URL, maxPixelSize: Int) async -> NSImage? {
        let key = cacheKey(url: url, maxPixelSize: maxPixelSize)
        if let hit = SharedDecodedArtworkCache.nsImage(for: url, maxPixelSize: maxPixelSize) {
            return hit
        }
        if let existing = inFlight[key] {
            guard let cg = await existing.value else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }

        let task = Task<CGImage?, Never> {
            let data: Data?
            if url.isFileURL {
                data = try? Data(contentsOf: url)
            } else {
                data = await SmartArtworkStore.shared.fetchData(for: url)
            }
            guard let data else {
                return nil
            }
            return await Task.detached(priority: .userInitiated) {
                decodeThumbnailCGImage(from: data, maxPixelSize: maxPixelSize)
            }.value
        }

        inFlight[key] = task
        let cg = await task.value
        inFlight.removeValue(forKey: key)
        guard let cg else { return nil }
        SharedDecodedArtworkCache.store(cg, for: url, maxPixelSize: maxPixelSize)
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func placeholder(
        size: CGFloat,
        cornerRadius: CGFloat,
        isDark: Bool,
        symbolName: String? = nil,
        circular: Bool = false,
        preserveMusicNote: Bool = false,
    ) -> NSImage {
        let resolvedSymbol = (!preserveMusicNote && symbolName == "music.note") ? nil : symbolName
        let bucket = "\(Int(size.rounded()))-\(Int(cornerRadius.rounded()))-\(isDark ? 1 : 0)-\(resolvedSymbol ?? "none")-\(circular ? 1 : 0)"
        if let cached = placeholderCache[bucket] {
            return cached
        }
        let imgSize = NSSize(width: size, height: size)
        let image = NSImage(size: imgSize, flipped: false) { rect in
            let path = circular
                ? NSBezierPath(ovalIn: rect)
                : NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
            let fill = isDark
                ? NSColor.white.withAlphaComponent(0.105)
                : NSColor.black.withAlphaComponent(0.08)
            fill.setFill()
            path.fill()

            if let symbolName = resolvedSymbol, !symbolName.isEmpty {
                let symConfig = NSImage.SymbolConfiguration(pointSize: max(10, size * 0.42), weight: .regular)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [
                        (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.46 : 0.42),
                    ]))
                if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(symConfig)
                {
                    let sSize = sym.size
                    let drawRect = NSRect(
                        x: (rect.width - sSize.width) * 0.5,
                        y: (rect.height - sSize.height) * 0.5,
                        width: sSize.width,
                        height: sSize.height,
                    )
                    sym.draw(in: drawRect)
                }
            }
            return true
        }
        image.isTemplate = false
        image.cacheMode = .always
        placeholderCache[bucket] = image
        return image
    }

    private nonisolated static func decodeNSImage(from data: Data, maxPixelSize: Int) -> NSImage? {
        let span = PerfProbe.beginSpan("AppKit.decodeThumb", detail: "\(maxPixelSize)px")
        defer { PerfProbe.endSpan(span, minMs: 4.0, isBackground: !Thread.isMainThread) }
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

private extension NSImage {
    func tinted(with color: NSColor) -> NSImage {
        let img = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        img.isTemplate = false
        return img
    }
}

// MARK: - SwiftUI Representable Bridge

struct AppKitTrackTableRepresentable: NSViewRepresentable {
    let rows: [TrackTableRow]
    let rowsRevision: Int
    let columns: Set<TrackTableColumn>
    let currentSection: NavigationItem
    let selectionId: String?
    let sortable: Bool
    let sortColumn: TrackTableSortColumn
    let sortAscending: Bool
    let isInListOrder: Bool
    let currentRowId: String?
    let playingUri: String?
    let isPlaybackActive: Bool
    let favoriteTrackIds: Set<String>
    let uiScale: CGFloat
    let accentOption: AccentColorOption
    let colorScheme: ColorScheme
    let selectedArtistId: String?
    let selectedAlbumId: String?
    let scrollTriggerId: UUID?
    let canReorder: Bool
    var reorderMinRow: Int = 0
    var subtitleShowsAlbum = false
    var maxVisibleRows: Int?
    let store: AppStore
    let trackService: TrackService
    let playlistService: PlaylistService
    let playbackViewModel: PlaybackViewModel
    let navigationCoordinator: NavigationCoordinator
    let onPlayRow: (TrackTableRow) -> Void
    let onReorder: ((_ id: String, _ insertionIndex: Int) -> Void)?
    let onNewPlaylist: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TrackNSTableView, context _: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: nsView.bounds.size)
    }

    func makeNSView(context: Context) -> TrackNSTableView {
        let tableView = TrackNSTableView()
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.headerView = nil
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.floatsGroupRows = false
        tableView.rowSizeStyle = .custom
        tableView.usesAutomaticRowHeights = false
        tableView.focusRingType = .none
        tableView.draggingDestinationFeedbackStyle = .none
        tableView.wantsLayer = true
        tableView.layer?.masksToBounds = true

        let col = NSTableColumn(identifier: Coordinator.columnId)
        col.resizingMask = .autoresizingMask
        col.isEditable = false
        tableView.addTableColumn(col)

        let coordinator = context.coordinator
        coordinator.tableView = tableView

        tableView.delegate = coordinator
        tableView.dataSource = coordinator
        tableView.target = coordinator
        tableView.action = #selector(Coordinator.handleSingleClick)
        tableView.doubleAction = #selector(Coordinator.handleDoubleClick)
        tableView.coordinator = coordinator
        tableView.onScrollViewAttached = { [weak coordinator] sv in
            coordinator?.attachScrollObservers(to: sv)
        }
        tableView.registerForDraggedTypes([.glidifyTracks, .string])
        tableView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        // Do not call reloadData() here: updateNSView runs immediately after makeNSView and triggers the single initial load.
        return tableView
    }

    func updateNSView(_ tableView: TrackNSTableView, context: Context) {
        let coordinator = context.coordinator
        let old = coordinator.parent
        coordinator.parent = self

        if let sv = tableView.enclosingScrollView, coordinator.observedScrollView !== sv {
            coordinator.attachScrollObservers(to: sv)
        }

        let newContextKey = "\(currentSection.id)#\(selectionId ?? "")"
        let contextChanged = coordinator.lastContextKey != newContextKey
        coordinator.lastContextKey = newContextKey

        let rowsChanged = contextChanged
            || old.rowsRevision != rowsRevision
            || old.rows.count != rows.count
            || old.columns != columns
            || old.sortColumn != sortColumn
            || old.sortAscending != sortAscending
            || old.sortable != sortable
            || old.subtitleShowsAlbum != subtitleShowsAlbum
            || old.uiScale != uiScale

        let themeChanged = old.accentOption != accentOption
            || old.colorScheme != colorScheme

        let playbackChanged = old.playingUri != playingUri
            || old.currentRowId != currentRowId
            || old.isPlaybackActive != isPlaybackActive

        let favoritesChanged = old.favoriteTrackIds != favoriteTrackIds
        let navChanged = old.selectedArtistId != selectedArtistId
            || old.selectedAlbumId != selectedAlbumId

        if rowsChanged {
            let span = PerfProbe.beginSpan("AppKitTrackTable.reload", detail: "\(rows.count) rows")
            if contextChanged {
                coordinator.selectedRowId = nil
                coordinator.clearHover()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
            }
            tableView.reloadData()
            if contextChanged {
                CATransaction.commit()
            }
            PerfProbe.endSpan(span, minMs: 2.0)
        } else if themeChanged || favoritesChanged || navChanged {
            coordinator.reconfigureVisibleRows(reloadArtwork: false)
        } else if playbackChanged {
            coordinator.updatePlayingVisibleRows(
                oldCurrentRowId: old.currentRowId,
                oldPlayingUri: old.playingUri,
            )
        }

        if scrollTriggerId != coordinator.lastScrollTriggerId, scrollTriggerId != nil {
            coordinator.lastScrollTriggerId = scrollTriggerId
            coordinator.scrollToCurrentTrack()
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        static let columnId = NSUserInterfaceItemIdentifier("TrackRowColumn")
        static let rowCellId = NSUserInterfaceItemIdentifier("TrackRowCell")

        var parent: AppKitTrackTableRepresentable
        weak var tableView: TrackNSTableView?
        weak var observedScrollView: NSScrollView?

        var selectedRowIds: Set<String> = []
        var selectionAnchorRow: Int?
        var selectedRowId: String? {
            get { selectedRowIds.first }
            set {
                selectedRowIds = newValue.map { [$0] } ?? []
                selectionAnchorRow = nil
            }
        }
        var hoveredRow: Int = -1
        var hoveredHitZone: TrackRowHitZone = .none
        var lastContextKey: String = ""
        var lastScrollTriggerId: UUID?

        private var scrollObservers: [NSObjectProtocol] = []
        private var isLiveScrolling = false
        private var cursorIsHand = false

        private var accentNSColor: NSColor {
            NSColor(parent.accentOption.resolvedColor(for: parent.colorScheme))
        }

        private var isDark: Bool {
            parent.colorScheme == .dark
        }

        init(parent: AppKitTrackTableRepresentable) {
            self.parent = parent
            super.init()
        }

        deinit {
            for obs in scrollObservers {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func attachScrollObservers(to scrollView: NSScrollView) {
            guard observedScrollView !== scrollView else { return }
            observedScrollView = scrollView
            for obs in scrollObservers {
                NotificationCenter.default.removeObserver(obs)
            }
            let scrollId = ObjectIdentifier(scrollView)
            let startObs = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scrollView,
                queue: .main,
            ) { [weak self, weak scrollView] _ in
                MainActor.assumeIsolated {
                    self?.isLiveScrolling = true
                    self?.clearHover()
                    ScrollCursorLock.shared.setScrolling(true, key: scrollId, window: scrollView?.window)
                }
            }
            let endObs = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: scrollView,
                queue: .main,
            ) { [weak self, weak scrollView] _ in
                MainActor.assumeIsolated {
                    self?.isLiveScrolling = false
                    ScrollCursorLock.shared.setScrolling(false, key: scrollId, window: scrollView?.window)
                }
            }
            scrollObservers = [startObs, endObs]
        }

        func scrollToCurrentTrack() {
            guard let tableView,
                  let scrollView = tableView.enclosingScrollView,
                  let docView = scrollView.documentView,
                  let idx = parent.rows.firstIndex(where: {
                      (parent.currentRowId != nil && $0.id == parent.currentRowId)
                          || $0.track.uri == parent.playingUri
                  })
            else { return }
            guard idx >= 0, idx < tableView.numberOfRows else { return }
            let rowRect = tableView.rect(ofRow: idx)
            let docPt = docView.convert(NSPoint(x: 0, y: rowRect.midY), from: tableView)
            let viewH = scrollView.contentView.bounds.height
            let minY = -scrollView.contentInsets.top
            let maxY = max(minY, docView.bounds.height - viewH + scrollView.contentInsets.bottom)
            let targetY = min(maxY, max(minY, docPt.y - viewH * 0.4))
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
            }
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        // MARK: - NSTableViewDataSource

        func numberOfRows(in _: NSTableView) -> Int {
            parent.rows.count
        }

        func tableView(_: NSTableView, pasteboardWriterForRow rowIndex: Int) -> (any NSPasteboardWriting)? {
            guard rowIndex >= 0, let row = dataRow(at: rowIndex) else { return nil }
            let draggedRows: [TrackTableRow]
            if selectedRowIds.contains(row.id), selectedRowIds.count > 1 {
                draggedRows = parent.rows.filter { selectedRowIds.contains($0.id) }
            } else {
                draggedRows = [row]
            }
            let payload = GlidifyTrackDragPayload(
                rowIds: draggedRows.map(\.id),
                trackIds: draggedRows.map(\.track.id),
                sourceContext: lastContextKey,
            )
            let item = NSPasteboardItem()
            if let data = try? JSONEncoder().encode(payload) {
                item.setData(data, forType: .glidifyTracks)
            }
            if parent.canReorder, parent.isInListOrder, draggedRows.count == 1, rowIndex >= parent.reorderMinRow {
                item.setString(row.id, forType: .string)
            }
            return item
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
            clearHover()
            if rowIndexes.count > 1 || selectedRowIds.count > 1 {
                session.draggingFormation = .stack
            }
            if let tv = tableView as? TrackNSTableView {
                tv.hideDropIndicator()
            }

            // Replace AppKit's ugly full-width opaque row snapshot with a compact floating pill card.
            guard let firstIndex = rowIndexes.first, let row = dataRow(at: firstIndex) else { return }
            let dragCount: Int = if selectedRowIds.contains(row.id), selectedRowIds.count > 1 {
                parent.rows.count(where: { selectedRowIds.contains($0.id) })
            } else {
                1
            }
            let artSize: CGFloat = 32
            let pillSize = NSSize(width: 268, height: 48)
            let artSide = (artSize * parent.uiScale).rounded()
            let backingScale = tableView.window?.backingScaleFactor ?? 2.0
            let targetPx = max(64, min(256, Int((artSide * backingScale).rounded(.up))))
            let liveArt = (tableView.view(atColumn: 0, row: firstIndex, makeIfNecessary: false) as? TrackTableRowCellView)?.loadedArtworkImage
            let artURL = row.track.images.url(for: artSide, scale: backingScale)
            let cachedArt = artURL.flatMap {
                AppKitArtworkCache.cachedImage(for: $0, maxPixelSize: targetPx)
                    ?? AppKitArtworkCache.cachedImage(for: $0, maxPixelSize: 64)
            }
            let artImage = liveArt ?? cachedArt ?? AppKitArtworkCache.placeholder(size: artSize, cornerRadius: 6, isDark: isDark)
            let preview = Self.renderDragPreviewImage(
                title: row.track.name,
                subtitle: dragCount > 1 ? String(localized: "track.menu.selected_count \(dragCount)") : row.track.artistName,
                artwork: artImage,
                count: dragCount,
                isDark: isDark,
                accent: accentNSColor,
                size: pillSize,
            )
            let localOrigin: NSPoint
            if let win = tableView.window {
                let winPt = win.convertPoint(fromScreen: screenPoint)
                let tblPt = tableView.convert(winPt, from: nil)
                localOrigin = NSPoint(x: tblPt.x - 24, y: tblPt.y - pillSize.height * 0.5)
            } else {
                localOrigin = NSPoint(x: 0, y: 0)
            }
            session.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
                item.draggingFrame = NSRect(origin: localOrigin, size: pillSize)
                item.imageComponentsProvider = {
                    let comp = NSDraggingImageComponent(key: .icon)
                    comp.contents = preview
                    comp.frame = NSRect(origin: .zero, size: pillSize)
                    return [comp]
                }
            }
        }

        private static func renderDragPreviewImage(
            title: String,
            subtitle: String,
            artwork: NSImage,
            count: Int,
            isDark: Bool,
            accent: NSColor,
            size: NSSize,
        ) -> NSImage {
            let img = NSImage(size: size, flipped: false) { rect in
                let cardRect = rect.insetBy(dx: 1, dy: 1)
                let path = NSBezierPath(roundedRect: cardRect, xRadius: 11, yRadius: 11)
                let bg = isDark
                    ? NSColor(calibratedWhite: 0.14, alpha: 0.94)
                    : NSColor(calibratedWhite: 0.98, alpha: 0.95)
                bg.setFill()
                path.fill()

                let border = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.18 : 0.12)
                border.setStroke()
                path.lineWidth = 1
                path.stroke()

                let artRect = NSRect(x: 9, y: (rect.height - 32) * 0.5, width: 32, height: 32)
                let artClip = NSBezierPath(roundedRect: artRect, xRadius: 6, yRadius: 6)
                NSGraphicsContext.saveGraphicsState()
                artClip.addClip()
                artwork.draw(in: artRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                NSGraphicsContext.restoreGraphicsState()

                let badgeReserve: CGFloat = count > 1 ? 34 : 10
                let textX: CGFloat = 50
                let textW = max(40, rect.width - textX - badgeReserve)
                let para = NSMutableParagraphStyle()
                para.lineBreakMode = .byTruncatingTail

                let titleAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                    .foregroundColor: isDark ? NSColor.white : NSColor.black,
                    .paragraphStyle: para,
                ]
                let subAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.62),
                    .paragraphStyle: para,
                ]
                (LowercaseUI.text(title) as NSString).draw(in: NSRect(x: textX, y: 24, width: textW, height: 17), withAttributes: titleAttrs)
                (LowercaseUI.text(subtitle) as NSString).draw(in: NSRect(x: textX, y: 8, width: textW, height: 15), withAttributes: subAttrs)

                if count > 1 {
                    let label = "\(count)" as NSString
                    let badgeAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold),
                        .foregroundColor: isDark && accent.brightnessComponent > 0.7 ? NSColor.black : NSColor.white,
                    ]
                    let textSz = label.size(withAttributes: badgeAttrs)
                    let bw = max(20, ceil(textSz.width) + 10)
                    let bh: CGFloat = 20
                    let badgeRect = NSRect(x: rect.width - bw - 10, y: (rect.height - bh) * 0.5, width: bw, height: bh)
                    let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: bh * 0.5, yRadius: bh * 0.5)
                    accent.setFill()
                    badgePath.fill()
                    label.draw(
                        at: NSPoint(x: badgeRect.midX - textSz.width * 0.5, y: badgeRect.midY - textSz.height * 0.5),
                        withAttributes: badgeAttrs,
                    )
                }
                return true
            }
            return img
        }

        func tableView(_ tableView: NSTableView, draggingSession _: NSDraggingSession, endedAt _: NSPoint, operation _: NSDragOperation) {
            if let tv = tableView as? TrackNSTableView {
                tv.hideDropIndicator()
            }
        }

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: any NSDraggingInfo,
            proposedRow rowIndex: Int,
            proposedDropOperation _: NSTableView.DropOperation,
        ) -> NSDragOperation {
            let tv = tableView as? TrackNSTableView
            guard parent.canReorder, parent.isInListOrder else {
                tv?.hideDropIndicator()
                return []
            }
            let draggedId: String?
            if let payload = GlidifyTrackDragPayload.decode(from: info.draggingPasteboard) {
                guard payload.sourceContext == lastContextKey, payload.rowIds.count == 1 else {
                    tv?.hideDropIndicator()
                    return []
                }
                draggedId = payload.rowIds.first
            } else {
                draggedId = info.draggingPasteboard.string(forType: .string)
            }
            guard let draggedId else {
                tv?.hideDropIndicator()
                return []
            }
            let clamped = max(0, min(rowIndex, parent.rows.count))
            if parent.reorderMinRow > 0, clamped < parent.reorderMinRow {
                tv?.hideDropIndicator()
                return []
            }
            if let fromIdx = parent.rows.firstIndex(where: { $0.id == draggedId }),
               fromIdx < parent.reorderMinRow || clamped == fromIdx || clamped == fromIdx + 1
            {
                tv?.hideDropIndicator()
                return []
            }
            tableView.setDropRow(clamped, dropOperation: .above)
            tv?.showDropIndicator(atInsertionRow: clamped, accentColor: accentNSColor)
            return .move
        }

        func tableView(
            _ tableView: NSTableView,
            acceptDrop info: any NSDraggingInfo,
            row rowIndex: Int,
            dropOperation _: NSTableView.DropOperation,
        ) -> Bool {
            defer {
                (tableView as? TrackNSTableView)?.hideDropIndicator()
            }
            guard parent.canReorder, parent.isInListOrder else { return false }
            let droppedId: String?
            if let payload = GlidifyTrackDragPayload.decode(from: info.draggingPasteboard),
               payload.sourceContext == lastContextKey,
               payload.rowIds.count == 1
            {
                droppedId = payload.rowIds.first
            } else {
                droppedId = info.draggingPasteboard.string(forType: .string)
            }
            guard let droppedId else { return false }
            let insertionIndex = max(0, min(rowIndex, parent.rows.count))
            if parent.reorderMinRow > 0, insertionIndex < parent.reorderMinRow { return false }
            if let fromIdx = parent.rows.firstIndex(where: { $0.id == droppedId }), fromIdx < parent.reorderMinRow {
                return false
            }
            parent.onReorder?(droppedId, insertionIndex)
            return true
        }

        // MARK: - NSTableViewDelegate

        func tableView(_: NSTableView, heightOfRow _: Int) -> CGFloat {
            (48 * parent.uiScale).rounded() + 2
        }

        func tableView(_: NSTableView, shouldSelectRow _: Int) -> Bool {
            false
        }

        func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row rowIndex: Int) -> NSView? {
            guard let row = dataRow(at: rowIndex) else { return nil }
            let cell = (tableView.makeView(withIdentifier: Self.rowCellId, owner: self) as? TrackTableRowCellView)
                ?? TrackTableRowCellPool.dequeue()
            configure(cell: cell, with: row, tableRow: rowIndex)
            return cell
        }

        private func dataRow(at tableRow: Int) -> TrackTableRow? {
            guard tableRow >= 0, tableRow < parent.rows.count else { return nil }
            if let maxRows = parent.maxVisibleRows, tableRow >= maxRows { return nil }
            return parent.rows[tableRow]
        }

        private func configure(cell: TrackTableRowCellView, with row: TrackTableRow, tableRow: Int) {
            let isPlaying = row.isPlaying(currentRowId: parent.currentRowId, playingUri: parent.playingUri)
            let isSelected = selectedRowIds.contains(row.id)
            let isHovered = (!isLiveScrolling && hoveredRow == tableRow)
            let isFavorite = parent.favoriteTrackIds.contains(row.track.id)
            let resolvedAlbumName: String = if !row.album.isEmpty {
                row.album
            } else if let albumId = row.track.albumId, let album = parent.store.albums[albumId] {
                album.name
            } else {
                ""
            }
            let subtitleText = parent.subtitleShowsAlbum ? resolvedAlbumName : row.track.artistName
            let canLinkSubtitle = parent.subtitleShowsAlbum
                ? (row.track.albumId != nil && !resolvedAlbumName.isEmpty && parent.selectedAlbumId != row.track.albumId)
                : (row.track.artistId != nil && parent.selectedArtistId != row.track.artistId)
            let canLinkAlbum = row.track.albumId != nil && !resolvedAlbumName.isEmpty && parent.selectedAlbumId != row.track.albumId

            cell.configure(
                row: row,
                columns: parent.columns,
                scale: parent.uiScale,
                leadingInset: 0,
                isPlaying: isPlaying,
                isPlaybackActive: isPlaying && parent.isPlaybackActive,
                isSelected: isSelected,
                isHovered: isHovered,
                hoverZone: isHovered ? hoveredHitZone : .none,
                isFavorite: isFavorite,
                isDark: isDark,
                accentColor: accentNSColor,
                subtitleText: subtitleText,
                canLinkArtist: canLinkSubtitle,
                canLinkAlbum: canLinkAlbum,
                onPlay: { [weak self] in self?.parent.onPlayRow(row) },
                onToggleFavorite: { [weak self] in self?.toggleFavorite(trackId: row.track.id) },
                onOpenMenu: { [weak self] anchor in self?.presentMenu(for: row, relativeTo: anchor) },
                onOpenArtist: { [weak self] in
                    guard let self else { return }
                    if self.parent.subtitleShowsAlbum {
                        guard let albumId = row.track.albumId else { return }
                        self.parent.navigationCoordinator.navigateToAlbumSection(albumId: albumId)
                    } else {
                        guard let artistId = row.track.artistId else { return }
                        self.parent.navigationCoordinator.navigateToArtistSection(artistId: artistId)
                    }
                },
                onOpenAlbum: { [weak self] in
                    guard let albumId = row.track.albumId else { return }
                    self?.parent.navigationCoordinator.navigateToAlbumSection(albumId: albumId)
                },
            )
        }

        func reconfigureVisibleRows(reloadArtwork _: Bool) {
            guard let tableView else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            for rowIdx in visible.location ..< (visible.location + visible.length) {
                guard let row = dataRow(at: rowIdx),
                      let cell = tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) as? TrackTableRowCellView
                else { continue }
                configure(cell: cell, with: row, tableRow: rowIdx)
            }
        }

        func updatePlayingVisibleRows(oldCurrentRowId: String?, oldPlayingUri: String?) {
            guard let tableView else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            for rowIdx in visible.location ..< (visible.location + visible.length) {
                guard let row = dataRow(at: rowIdx) else { continue }
                let wasPlaying = row.isPlaying(currentRowId: oldCurrentRowId, playingUri: oldPlayingUri)
                let nowPlaying = row.isPlaying(currentRowId: parent.currentRowId, playingUri: parent.playingUri)
                if wasPlaying || nowPlaying,
                   let cell = tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) as? TrackTableRowCellView
                {
                    configure(cell: cell, with: row, tableRow: rowIdx)
                }
            }
        }

        // MARK: - Selection, Clicks, Hover

        @objc func handleSingleClick() {
            guard let tableView else { return }
            let rowIdx = tableView.clickedRow
            guard rowIdx >= 0, let row = dataRow(at: rowIdx) else { return }
            tableView.window?.makeFirstResponder(tableView)
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            let prevIds = selectedRowIds

            if flags.contains(.shift), let anchor = selectionAnchorRow {
                let low = max(0, min(anchor, rowIdx))
                let high = min(parent.rows.count - 1, max(anchor, rowIdx))
                var rangeIds = Set<String>()
                for idx in low ... high {
                    rangeIds.insert(parent.rows[idx].id)
                }
                if flags.contains(.command) {
                    selectedRowIds.formUnion(rangeIds)
                } else {
                    selectedRowIds = rangeIds
                }
            } else if flags.contains(.command) {
                if selectedRowIds.contains(row.id) {
                    selectedRowIds.remove(row.id)
                } else {
                    selectedRowIds.insert(row.id)
                }
                selectionAnchorRow = rowIdx
            } else {
                selectedRowIds = [row.id]
                selectionAnchorRow = rowIdx
            }

            refreshRows(forIds: prevIds.symmetricDifference(selectedRowIds))

            let hasSelectionModifier = !flags.intersection([.shift, .command, .option, .control]).isEmpty
            let clickCount = NSApp.currentEvent?.clickCount ?? 1
            if SmartAudioPreferences.shared.playOnSingleClick, !hasSelectionModifier, clickCount == 1 {
                parent.onPlayRow(row)
            }
        }

        @objc func handleDoubleClick() {
            guard !SmartAudioPreferences.shared.playOnSingleClick else { return }
            guard let tableView else { return }
            let rowIdx = tableView.clickedRow
            guard rowIdx >= 0, let row = dataRow(at: rowIdx) else { return }
            let prevIds = selectedRowIds
            if !selectedRowIds.contains(row.id) || selectedRowIds.count > 1 {
                selectedRowIds = [row.id]
                selectionAnchorRow = rowIdx
                refreshRows(forIds: prevIds.symmetricDifference(selectedRowIds))
            }
            parent.onPlayRow(row)
        }

        func selectAllRows() {
            let prevIds = selectedRowIds
            selectedRowIds = Set(parent.rows.map(\.id))
            selectionAnchorRow = parent.rows.isEmpty ? nil : 0
            refreshRows(forIds: prevIds.symmetricDifference(selectedRowIds))
        }

        func clearSelection() {
            guard !selectedRowIds.isEmpty else { return }
            let prevIds = selectedRowIds
            selectedRowIds.removeAll()
            selectionAnchorRow = nil
            refreshRows(forIds: prevIds)
        }

        func removeSelectedFromPlaylistIfAllowed() {
            guard parent.currentSection == .playlists,
                  let playlistId = parent.selectionId,
                  parent.store.playlists[playlistId]?.ownerId == parent.store.userId
            else { return }
            let targets = parent.rows.filter { selectedRowIds.contains($0.id) }
            let uids = targets.compactMap(\.itemUid)
            guard !uids.isEmpty else { return }
            let service = parent.playlistService
            let vm = parent.playbackViewModel
            clearSelection()
            Task {
                do {
                    try await service.removePlaylistItems(playlistId: playlistId, uids: uids)
                } catch {
                    vm.errorMessage = String(localized: "error.remove_from_playlist \(error.localizedDescription)")
                }
            }
        }

        private func refreshRows(forIds ids: Set<String>) {
            guard !ids.isEmpty else { return }
            for (idx, row) in parent.rows.enumerated() where ids.contains(row.id) {
                refreshRow(at: idx)
            }
        }

        func updateHover(rowIndex: Int, windowPoint: NSPoint) {
            guard !isLiveScrolling, let tableView else {
                clearHover()
                return
            }
            let validRow = (rowIndex >= 0 && rowIndex < tableView.numberOfRows) ? rowIndex : -1
            var nextZone: TrackRowHitZone = .none
            if validRow >= 0,
               let cell = tableView.view(atColumn: 0, row: validRow, makeIfNecessary: false) as? TrackTableRowCellView
            {
                let localPt = cell.convert(windowPoint, from: nil)
                nextZone = cell.hitZone(at: localPt)
            }
            if validRow == hoveredRow && nextZone == hoveredHitZone {
                return
            }
            let oldRow = hoveredRow
            hoveredRow = validRow
            hoveredHitZone = nextZone
            if oldRow >= 0 && oldRow != validRow {
                refreshRow(at: oldRow)
            }
            if validRow >= 0 {
                refreshRow(at: validRow)
            }
            if !isLiveScrolling {
                let wantHand: Bool = switch nextZone {
                case .playButton, .heartButton, .moreButton, .artistLink, .albumLink: true
                case .none: false
                }
                if wantHand != cursorIsHand {
                    cursorIsHand = wantHand
                    (wantHand ? NSCursor.pointingHand : NSCursor.arrow).set()
                }
            }
        }

        func clearHover() {
            let oldRow = hoveredRow
            hoveredRow = -1
            hoveredHitZone = .none
            if oldRow >= 0 {
                refreshRow(at: oldRow)
            }
            if cursorIsHand {
                cursorIsHand = false
                if !isLiveScrolling {
                    NSCursor.arrow.set()
                }
            }
        }

        private func refreshRow(at rowIdx: Int) {
            guard let tableView,
                  rowIdx >= 0,
                  let row = dataRow(at: rowIdx),
                  let cell = tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) as? TrackTableRowCellView
            else { return }
            configure(cell: cell, with: row, tableRow: rowIdx)
        }

        private func refreshRow(withId id: String?) {
            guard let id, let idx = parent.rows.firstIndex(where: { $0.id == id }) else { return }
            refreshRow(at: idx)
        }

        // MARK: - Actions & Native NSMenu

        private func toggleFavorite(trackId: String) {
            let trackService = parent.trackService
            let playbackVM = parent.playbackViewModel
            Task {
                do {
                    try await trackService.toggleFavorite(trackId: trackId)
                } catch {
                    playbackVM.errorMessage = String(localized: "error.update_favorite \(error.localizedDescription)")
                }
            }
        }

        func contextMenu(forRow rowIndex: Int) -> NSMenu? {
            guard rowIndex >= 0, let row = dataRow(at: rowIndex) else { return nil }
            if !selectedRowIds.contains(row.id) {
                let prev = selectedRowIds
                selectedRowIds = [row.id]
                selectionAnchorRow = rowIndex
                refreshRows(forIds: prev.symmetricDifference(selectedRowIds))
            }
            return buildMenu(for: row)
        }

        private func presentMenu(for row: TrackTableRow, relativeTo view: NSView) {
            if !selectedRowIds.contains(row.id) {
                let prev = selectedRowIds
                selectedRowIds = [row.id]
                refreshRows(forIds: prev.symmetricDifference(selectedRowIds))
            }
            let menu = buildMenu(for: row)
            LiquidGlassMenu.present(nsMenu: menu, relativeTo: view, edge: .bottom, alignTrailing: true)
        }

        private func buildMenu(for row: TrackTableRow) -> NSMenu {
            let selectedRows = parent.rows.filter { selectedRowIds.contains($0.id) }
            if selectedRows.count > 1 {
                return buildBatchMenu(for: selectedRows)
            }
            let track = row.track
            if LocalTrackURI.isLocal(track.uri), let localTrack = LocalLibraryStore.shared.track(forId: track.id) {
                let menu = NSMenu()
                menu.autoenablesItems = false
                menu.addItem(makeMenuItem(
                    title: String(localized: "detail.play"),
                    symbol: "play.fill",
                    enabled: true,
                ) { [weak self] in
                    self?.parent.onPlayRow(row)
                })
                menu.addItem(makeMenuItem(
                    title: String(localized: "track.menu.play_next"),
                    symbol: "text.line.first.and.arrowtriangle.forward",
                    enabled: true,
                ) { [weak self] in
                    self?.parent.playbackViewModel.playLocalNext(localTrack)
                })
                menu.addItem(makeMenuItem(
                    title: String(localized: "local.action.add_to_queue"),
                    symbol: "text.append",
                    enabled: true,
                ) { [weak self] in
                    self?.parent.playbackViewModel.enqueueLocal(localTrack)
                })
                menu.addItem(.separator())
                menu.addItem(makeMenuItem(
                    title: String(localized: "local.action.show_in_finder"),
                    symbol: "folder",
                    enabled: true,
                ) {
                    LocalLibraryStore.shared.revealInFinder(track: localTrack)
                })
                let removeItem = makeMenuItem(
                    title: String(localized: "local.action.remove"),
                    symbol: "trash",
                    enabled: true,
                ) { [weak self] in
                    if self?.parent.playbackViewModel.currentLocalTrack?.id == localTrack.id {
                        self?.parent.playbackViewModel.stopLocalAndSwitchToSpotify()
                    }
                    LocalLibraryStore.shared.removeTrack(id: localTrack.id)
                }
                if let closureItem = removeItem as? ClosureMenuItem {
                    closureItem.isDestructive = true
                }
                menu.addItem(removeItem)
                return menu
            }
            let menu = NSMenu()
            menu.autoenablesItems = false

            let playNext = makeMenuItem(
                title: String(localized: "track.menu.play_next"),
                symbol: "text.line.first.and.arrowtriangle.forward",
                enabled: track.isPlayable,
            ) { [weak self] in
                guard let vm = self?.parent.playbackViewModel else { return }
                Task { await vm.addToQueue(uri: track.uri) }
            }
            menu.addItem(playNext)

            let startRadio = makeMenuItem(
                title: String(localized: "track.menu.start_radio"),
                symbol: "antenna.radiowaves.left.and.right",
                enabled: track.isPlayable,
            ) { [weak self] in
                guard let self else { return }
                let vm = self.parent.playbackViewModel
                let nav = self.parent.navigationCoordinator
                Task {
                    if let radioUri = await vm.playRadio(trackUri: track.uri),
                       let playlistId = SpotifyURI.id(from: radioUri, kind: "playlist")
                    {
                        nav.navigateToPlaylistSection(playlistId: playlistId)
                    }
                }
            }
            menu.addItem(startRadio)

            menu.addItem(.separator())

            let isFav = parent.store.isFavorite(track.id)
            let favItem = makeMenuItem(
                title: String(localized: isFav ? "track.menu.remove_from_favorites" : "track.menu.add_to_favorites"),
                symbol: isFav ? "heart.slash" : "heart",
                enabled: true,
            ) { [weak self] in
                self?.toggleFavorite(trackId: track.id)
            }
            menu.addItem(favItem)

            let addPlaylistItem = NSMenuItem(
                title: String(localized: "track.menu.add_to_playlist"),
                action: nil,
                keyEquivalent: "",
            )
            addPlaylistItem.image = NSImage(systemSymbolName: "music.note.list", accessibilityDescription: nil)
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            let submenuDelegate = PlaylistSubmenuDelegate(
                trackId: track.id,
                store: parent.store,
                playlistService: parent.playlistService,
                playbackViewModel: parent.playbackViewModel,
                onNewPlaylist: { [weak self] in self?.parent.onNewPlaylist(track.id) },
            )
            submenu.delegate = submenuDelegate
            // Keep delegate alive for the lifetime of the menu.
            objc_setAssociatedObject(submenu, &PlaylistSubmenuDelegate.assocKey, submenuDelegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            addPlaylistItem.submenu = submenu
            menu.addItem(addPlaylistItem)

            if parent.currentSection == .playlists,
               let playlistId = parent.selectionId,
               let itemUid = row.itemUid,
               parent.store.playlists[playlistId]?.ownerId == parent.store.userId
            {
                let remove = makeMenuItem(
                    title: String(localized: "track.menu.remove_from_playlist"),
                    symbol: "minus.circle",
                    enabled: true,
                ) { [weak self] in
                    guard let self else { return }
                    let service = self.parent.playlistService
                    let vm = self.parent.playbackViewModel
                    Task {
                        do {
                            try await service.removePlaylistItems(playlistId: playlistId, uids: [itemUid])
                        } catch {
                            vm.errorMessage = String(localized: "error.remove_from_playlist \(error.localizedDescription)")
                        }
                    }
                }
                menu.addItem(remove)
            }

            menu.addItem(.separator())

            let canArtist = track.artistId != nil && !(parent.currentSection == .artists && track.artistId == parent.selectionId)
            let goArtist = makeMenuItem(
                title: String(localized: "track.menu.go_to_artist"),
                symbol: "person.circle",
                enabled: canArtist,
            ) { [weak self] in
                guard let artistId = track.artistId else { return }
                self?.parent.navigationCoordinator.navigateToArtistSection(artistId: artistId)
            }
            menu.addItem(goArtist)

            let canAlbum = track.albumId != nil && !(parent.currentSection == .albums && track.albumId == parent.selectionId)
            let goAlbum = makeMenuItem(
                title: String(localized: "track.menu.go_to_album"),
                symbol: "square.stack",
                enabled: canAlbum,
            ) { [weak self] in
                guard let albumId = track.albumId else { return }
                self?.parent.navigationCoordinator.navigateToAlbumSection(albumId: albumId)
            }
            menu.addItem(goAlbum)

            menu.addItem(.separator())

            let shareURL = SpotifyURI.webURL(track.uri)
            let shareItem = makeMenuItem(
                title: String(localized: "action.share"),
                symbol: "square.and.arrow.up",
                enabled: shareURL != nil,
            ) {
                if let shareURL {
                    NSPasteboard.copy(shareURL)
                }
            }
            menu.addItem(shareItem)

            return menu
        }

        private func buildBatchMenu(for selectedRows: [TrackTableRow]) -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            let count = selectedRows.count
            let trackIds = selectedRows.map(\.track.id)
            let playableUris = selectedRows.filter(\.track.isPlayable).map(\.track.uri)

            let header = NSMenuItem(
                title: String(localized: "track.menu.selected_count \(count)"),
                action: nil,
                keyEquivalent: "",
            )
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())

            let queueItem = makeMenuItem(
                title: String(localized: "track.menu.add_n_to_queue \(playableUris.count)"),
                symbol: "text.line.first.and.arrowtriangle.forward",
                enabled: !playableUris.isEmpty,
            ) { [weak self] in
                guard let vm = self?.parent.playbackViewModel else { return }
                Task {
                    for uri in playableUris {
                        await vm.addToQueue(uri: uri)
                    }
                }
            }
            menu.addItem(queueItem)

            let allFav = trackIds.allSatisfy { parent.store.isFavorite($0) }
            let favItem = makeMenuItem(
                title: allFav
                    ? String(localized: "track.menu.remove_n_from_favorites \(count)")
                    : String(localized: "track.menu.add_n_to_favorites \(count)"),
                symbol: allFav ? "heart.slash" : "heart",
                enabled: true,
            ) { [weak self] in
                guard let self else { return }
                let trackService = self.parent.trackService
                let vm = self.parent.playbackViewModel
                let store = self.parent.store
                let uniqueIds = trackIds.uniqued()
                Task {
                    do {
                        for tid in uniqueIds {
                            let isFav = store.isFavorite(tid)
                            if allFav && isFav {
                                try await trackService.toggleFavorite(trackId: tid)
                            } else if !allFav && !isFav {
                                try await trackService.toggleFavorite(trackId: tid)
                            }
                        }
                    } catch {
                        vm.errorMessage = String(localized: "error.update_favorite \(error.localizedDescription)")
                    }
                }
            }
            menu.addItem(favItem)

            let addPlaylistItem = NSMenuItem(
                title: String(localized: "track.menu.add_n_to_playlist \(count)"),
                action: nil,
                keyEquivalent: "",
            )
            addPlaylistItem.image = NSImage(systemSymbolName: "music.note.list", accessibilityDescription: nil)
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            let submenuDelegate = PlaylistSubmenuDelegate(
                trackIds: trackIds,
                store: parent.store,
                playlistService: parent.playlistService,
                playbackViewModel: parent.playbackViewModel,
                onNewPlaylist: { [weak self] in
                    guard let first = trackIds.first else { return }
                    self?.parent.onNewPlaylist(first)
                },
            )
            submenu.delegate = submenuDelegate
            objc_setAssociatedObject(submenu, &PlaylistSubmenuDelegate.assocKey, submenuDelegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            addPlaylistItem.submenu = submenu
            menu.addItem(addPlaylistItem)

            if parent.currentSection == .playlists,
               let playlistId = parent.selectionId,
               parent.store.playlists[playlistId]?.ownerId == parent.store.userId
            {
                let uids = selectedRows.compactMap(\.itemUid)
                if !uids.isEmpty {
                    let removeItem = makeMenuItem(
                        title: String(localized: "track.menu.remove_n_from_playlist \(uids.count)"),
                        symbol: "minus.circle",
                        enabled: true,
                    ) { [weak self] in
                        guard let self else { return }
                        let service = self.parent.playlistService
                        let vm = self.parent.playbackViewModel
                        self.clearSelection()
                        Task {
                            do {
                                try await service.removePlaylistItems(playlistId: playlistId, uids: uids)
                            } catch {
                                vm.errorMessage = String(localized: "error.remove_from_playlist \(error.localizedDescription)")
                            }
                        }
                    }
                    menu.addItem(removeItem)
                }
            }

            menu.addItem(.separator())
            let clearItem = makeMenuItem(
                title: String(localized: "track.menu.clear_selection"),
                symbol: "xmark.circle",
                enabled: true,
            ) { [weak self] in
                self?.clearSelection()
            }
            menu.addItem(clearItem)
            return menu
        }

        private func makeMenuItem(
            title: String,
            symbol: String,
            enabled: Bool,
            action: @escaping () -> Void,
        ) -> NSMenuItem {
            let item = ClosureMenuItem(title: title, action: action)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.isEnabled = enabled
            return item
        }
    }
}

// MARK: - NSMenu Helpers

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    var isDestructive = false
    var liveID: String?

    init(title: String, action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    required init(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func performHandler() {
        handler()
    }

    @objc private func invoke() {
        handler()
    }
}

@MainActor
final class PlaylistSubmenuDelegate: NSObject, NSMenuDelegate {
    nonisolated(unsafe) static var assocKey: UInt8 = 0

    let trackIds: [String]
    let store: AppStore
    let playlistService: PlaylistService
    let playbackViewModel: PlaybackViewModel
    let onNewPlaylist: () -> Void
    let onPlaylistAdded: (() -> Void)?

    convenience init(
        trackId: String,
        store: AppStore,
        playlistService: PlaylistService,
        playbackViewModel: PlaybackViewModel,
        onNewPlaylist: @escaping () -> Void,
        onPlaylistAdded: (() -> Void)? = nil,
    ) {
        self.init(
            trackIds: [trackId],
            store: store,
            playlistService: playlistService,
            playbackViewModel: playbackViewModel,
            onNewPlaylist: onNewPlaylist,
            onPlaylistAdded: onPlaylistAdded,
        )
    }

    init(
        trackIds: [String],
        store: AppStore,
        playlistService: PlaylistService,
        playbackViewModel: PlaybackViewModel,
        onNewPlaylist: @escaping () -> Void,
        onPlaylistAdded: (() -> Void)? = nil,
    ) {
        self.trackIds = trackIds
        self.store = store
        self.playlistService = playlistService
        self.playbackViewModel = playbackViewModel
        self.onNewPlaylist = onNewPlaylist
        self.onPlaylistAdded = onPlaylistAdded
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let newItem = ClosureMenuItem(title: String(localized: "track.menu.add_to_new_playlist")) { [weak self] in
            self?.onNewPlaylist()
        }
        newItem.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        menu.addItem(newItem)

        let owned = store.userPlaylists.filter { $0.ownerId == store.userId }
        if owned.isEmpty {
            menu.addItem(.separator())
            let loading = NSMenuItem(title: String(localized: "loading.playlists"), action: nil, keyEquivalent: "")
            loading.isEnabled = false
            menu.addItem(loading)
            if !store.playlistsPagination.isLoading {
                Task { [playlistService] in
                    try? await playlistService.loadUserPlaylists()
                }
            }
        } else {
            menu.addItem(.separator())
            for playlist in owned {
                let item = ClosureMenuItem(title: playlist.name) { [weak self] in
                    guard let self else { return }
                    let service = self.playlistService
                    let vm = self.playbackViewModel
                    let tids = self.trackIds
                    let pid = playlist.id
                    let onAdded = self.onPlaylistAdded
                    Task {
                        do {
                            try await service.addTracksToPlaylist(playlistId: pid, trackIds: tids)
                            onAdded?()
                        } catch {
                            vm.errorMessage = String(localized: "error.add_to_playlist \(error.localizedDescription)")
                        }
                    }
                }
                menu.addItem(item)
            }
        }
    }
}

// MARK: - Container Helpers & Bare NSTableView Subclass

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class DropIndicatorView: NSView {
    private let dotView = NSView()
    private let lineView = NSView()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3.5
        dotView.layer?.shadowColor = NSColor.black.cgColor
        dotView.layer?.shadowOpacity = 0.35
        dotView.layer?.shadowRadius = 2
        dotView.layer?.shadowOffset = .zero
        lineView.wantsLayer = true
        lineView.layer?.cornerRadius = 1
        lineView.layer?.shadowColor = NSColor.black.cgColor
        lineView.layer?.shadowOpacity = 0.25
        lineView.layer?.shadowRadius = 2
        lineView.layer?.shadowOffset = .zero
        addSubview(lineView)
        addSubview(dotView)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    func setAccentColor(_ color: NSColor) {
        let cg = (color.usingColorSpace(.sRGB) ?? color).cgColor
        dotView.layer?.backgroundColor = cg
        lineView.layer?.backgroundColor = cg
    }

    override func layout() {
        super.layout()
        dotView.frame = NSRect(x: 0, y: (bounds.height - 7) * 0.5, width: 7, height: 7)
        lineView.frame = NSRect(x: 5, y: (bounds.height - 2) * 0.5, width: max(20, bounds.width - 5), height: 2)
    }
}

final class TrackNSTableView: NSTableView {
    weak var coordinator: AppKitTrackTableRepresentable.Coordinator?
    var onScrollViewAttached: ((NSScrollView) -> Void)?
    private var trackingArea: NSTrackingArea?
    private var activeDropInsertionRow: Int?
    private var lastDropTargetY: CGFloat?
    private var lastDropWidth: CGFloat?
    private var dropIndicatorHideToken = 0
    private lazy var dropIndicatorView: DropIndicatorView = {
        let v = DropIndicatorView()
        v.isHidden = true
        return v
    }()

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }

    func showDropIndicator(atInsertionRow rowIndex: Int, accentColor: NSColor) {
        let y: CGFloat
        if numberOfRows == 0 {
            y = 4
        } else if rowIndex >= numberOfRows {
            y = rect(ofRow: numberOfRows - 1).maxY - 4
        } else {
            y = max(4, rect(ofRow: rowIndex).minY)
        }
        let targetWidth = max(40, bounds.width - 20)
        let targetFrame = NSRect(x: 10, y: y - 4, width: targetWidth, height: 8)
        dropIndicatorHideToken &+= 1

        guard let indLayer = dropIndicatorView.layer else {
            if dropIndicatorView.superview !== self {
                addSubview(dropIndicatorView, positioned: .above, relativeTo: nil)
            }
            dropIndicatorView.setAccentColor(accentColor)
            dropIndicatorView.frame = targetFrame
            dropIndicatorView.isHidden = false
            activeDropInsertionRow = rowIndex
            lastDropTargetY = targetFrame.origin.y
            lastDropWidth = targetWidth
            return
        }

        // Ignore redundant hover ticks over the same insertion slot so micro-jitter never restarts animations.
        if activeDropInsertionRow == rowIndex,
           !dropIndicatorView.isHidden,
           indLayer.opacity >= 0.99,
           let lastW = lastDropWidth, abs(lastW - targetWidth) <= 0.5,
           let lastY = lastDropTargetY, abs(lastY - targetFrame.origin.y) <= 0.5
        {
            return
        }

        if dropIndicatorView.superview !== self {
            addSubview(dropIndicatorView, positioned: .above, relativeTo: nil)
        }
        dropIndicatorView.setAccentColor(accentColor)

        let visualOpacity = indLayer.presentation()?.opacity ?? indLayer.opacity
        let wasHidden = dropIndicatorView.isHidden || visualOpacity < 0.05
        let isResumingFade = !wasHidden && indLayer.opacity < 0.99
        let previousTargetY = lastDropTargetY
        let previousTargetW = lastDropWidth
        activeDropInsertionRow = rowIndex
        lastDropTargetY = targetFrame.origin.y
        lastDropWidth = targetWidth

        if wasHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dropIndicatorView.frame = targetFrame
            dropIndicatorView.layoutSubtreeIfNeeded()
            dropIndicatorView.isHidden = false
            indLayer.removeAnimation(forKey: "indFade")
            indLayer.removeAnimation(forKey: "indPop")
            indLayer.removeAnimation(forKey: "indSlide")
            indLayer.opacity = 1
            CATransaction.commit()

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.14
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            indLayer.add(fade, forKey: "indFade")

            let pop = CASpringAnimation(keyPath: "transform.scale.x")
            pop.fromValue = 0.94
            pop.toValue = 1.0
            pop.mass = 0.65
            pop.stiffness = 560
            pop.damping = 30
            pop.duration = pop.settlingDuration
            indLayer.add(pop, forKey: "indPop")
            return
        }

        if isResumingFade {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            indLayer.opacity = 1
            CATransaction.commit()
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = visualOpacity
            fade.toValue = 1
            fade.duration = 0.10
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            indLayer.removeAnimation(forKey: "indFade")
            indLayer.add(fade, forKey: "indFade")
        }

        let movedY = previousTargetY.map { abs($0 - targetFrame.origin.y) > 0.5 } ?? true
        let resizedW = previousTargetW.map { abs($0 - targetWidth) > 0.5 } ?? true
        if movedY || resizedW {
            let fromY = indLayer.presentation()?.position.y ?? indLayer.position.y
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dropIndicatorView.frame = targetFrame
            indLayer.opacity = 1
            CATransaction.commit()

            if movedY {
                let spring = CASpringAnimation(keyPath: "position.y")
                spring.fromValue = fromY
                spring.toValue = indLayer.position.y
                spring.mass = 0.72
                spring.stiffness = 540
                spring.damping = 31
                spring.duration = spring.settlingDuration
                indLayer.removeAnimation(forKey: "indSlide")
                indLayer.add(spring, forKey: "indSlide")
            }
        }
    }

    func hideDropIndicator() {
        activeDropInsertionRow = nil
        lastDropTargetY = nil
        lastDropWidth = nil
        guard !dropIndicatorView.isHidden, let indLayer = dropIndicatorView.layer else {
            dropIndicatorView.isHidden = true
            return
        }
        guard indLayer.opacity > 0.01 else { return }
        dropIndicatorHideToken &+= 1
        let token = dropIndicatorHideToken
        let fromOp = indLayer.presentation()?.opacity ?? indLayer.opacity
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = fromOp
        fade.toValue = 0
        fade.duration = 0.11
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        indLayer.opacity = 0
        CATransaction.commit()
        indLayer.removeAnimation(forKey: "indFade")
        indLayer.add(fade, forKey: "indFade")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.dropIndicatorHideToken == token else { return }
            self.dropIndicatorView.isHidden = true
        }
    }

    override func concludeDragOperation(_: (any NSDraggingInfo)?) {
        // NSTableView does not implement concludeDragOperation: on NSView; calling super throws doesNotRecognizeSelector.
        hideDropIndicator()
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        hideDropIndicator()
        if NSTableView.instancesRespond(to: #selector(NSDraggingDestination.draggingExited(_:))) {
            super.draggingExited(sender)
        }
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        hideDropIndicator()
        if NSTableView.instancesRespond(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
            super.draggingEnded(sender)
        }
    }

    override func reloadData() {
        activeDropInsertionRow = nil
        lastDropTargetY = nil
        lastDropWidth = nil
        dropIndicatorHideToken &+= 1
        dropIndicatorView.alphaValue = 0
        dropIndicatorView.isHidden = true
        super.reloadData()
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
            coordinator?.selectAllRows()
            return
        }
        if flags.isEmpty {
            switch event.keyCode {
            case 53: // Escape
                coordinator?.clearSelection()
                return
            case 51, 117: // Delete / Forward Delete
                coordinator?.removeSelectedFromPlaylistIfAllowed()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let col = tableColumns.first, newSize.width > 20, abs(col.width - newSize.width) > 0.5 {
            col.width = newSize.width
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, let sv = enclosingScrollView {
            onScrollViewAttached?(sv)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let rowIdx = row(at: local)
        coordinator?.updateHover(rowIndex: rowIdx, windowPoint: event.locationInWindow)
    }

    override func mouseExited(with _: NSEvent) {
        coordinator?.clearHover()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let local = convert(event.locationInWindow, from: nil)
        let rowIdx = row(at: local)
        guard let menu = coordinator?.contextMenu(forRow: rowIdx), let win = window else {
            return nil
        }
        let screenPt = win.convertPoint(toScreen: event.locationInWindow)
        LiquidGlassMenu.present(nsMenu: menu, atScreenPoint: screenPt, parentWindow: win)
        return nil
    }
}

// MARK: - Reusable Row Cell View

enum TrackRowHitZone: Equatable {
    case none
    case playButton
    case artistLink
    case albumLink
    case heartButton
    case moreButton
}

/// Idle-prewarmed pool of `TrackTableRowCellView` instances shared across Album, Playlist,
/// Artist, Favorites, and Queue tables so first visit to any page avoids ~16ms synchronous cell creation.
@MainActor
enum TrackTableRowCellPool {
    private static var pool: [TrackTableRowCellView] = []
    private static var isPrewarming = false
    private static let maxPoolSize = 48

    static func dequeue() -> TrackTableRowCellView {
        if let cell = pool.popLast() {
            return cell
        }
        let created = TrackTableRowCellView()
        created.identifier = AppKitTrackTableRepresentable.Coordinator.rowCellId
        return created
    }

    static func schedulePrewarm(targetCount: Int = 24) {
        let clampedTarget = min(targetCount, maxPoolSize)
        guard !isPrewarming, pool.count < clampedTarget else { return }
        isPrewarming = true
        prewarmStep(targetCount: clampedTarget)
    }

    private static func prewarmStep(targetCount: Int) {
        guard pool.count < targetCount else {
            isPrewarming = false
            return
        }
        if AppRenderLifecycle.shared.isPanelReflowing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                prewarmStep(targetCount: targetCount)
            }
            return
        }
        let batch = min(3, targetCount - pool.count)
        for _ in 0 ..< batch {
            let cell = TrackTableRowCellView()
            cell.identifier = AppKitTrackTableRepresentable.Coordinator.rowCellId
            pool.append(cell)
        }
        DispatchQueue.main.async {
            prewarmStep(targetCount: targetCount)
        }
    }
}

struct TrackRowTransitionSnapshot {
    let screenY: CGFloat
    let isDimmed: Bool
    let isPlaying: Bool
    let number: Int
    let contentAlpha: CGFloat
    let pillBackgroundColor: CGColor?
    let pillBorderWidth: CGFloat
    let pillBorderColor: CGColor?
    let playAlpha: Float
    let waveAlpha: Float
    let digitsAlpha: Float
}

final class TrackTableRowCellView: NSTableCellView {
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

    private static let heartFilledImage = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: nil)
    private static let heartOutlineImage = NSImage(systemSymbolName: "heart", accessibilityDescription: nil)
    private static let waveformSymbolImage = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
    private static let playFillSymbolImage = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play")
    private static let ellipsisSymbolImage = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: String(localized: "action.more"))
    private static var symbolConfigCache: [String: NSImage.SymbolConfiguration] = [:]

    private static func cachedSymbolConfig(pointSize: CGFloat, weight: NSFont.Weight) -> NSImage.SymbolConfiguration {
        let key = "\(Int((pointSize * 2).rounded()))-\(weight.rawValue)"
        if let hit = symbolConfigCache[key] { return hit }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        symbolConfigCache[key] = cfg
        return cfg
    }

    private let pillView = FlippedView()
    private let numberLabel = NSTextField(labelWithString: "")
    private let waveformView = NSImageView()
    private let playButton = NSButton()
    private let artView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let tagLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")
    private let artistUnderlineLayer = CALayer()
    private let albumLabel = NSTextField(labelWithString: "")
    private let albumUnderlineLayer = CALayer()
    private let addedLabel = NSTextField(labelWithString: "")
    private let playsLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")
    private let heartButton = NSButton()
    private let moreButton = NSButton()

    private var columns: Set<TrackTableColumn> = [.number]
    private var uiScale: CGFloat = 1.0
    private var leadingInset: CGFloat = 0
    private var isHovered = false
    private var isPlaying = false
    private var isPlaybackActive = false
    private var isPlayable = true
    private var canLinkArtist = false
    private var canLinkAlbum = false
    private var hasTag = false
    private var configuredRowId: String?
    private var configuredTrackId: String?
    private var lastHoverState = false
    private var lastSelectedState = false
    private var lastPlayingState = false
    private var lastContentAlpha: CGFloat = 1.0
    private var lastFavoriteState = false
    private var lastHeartHovered = false
    private var lastArtistUnderlined = false
    private var lastAlbumUnderlined = false
    private var lastPillFrame: NSRect = .zero
    private var cachedDurationH: CGFloat = 15
    private var cachedPlaysH: CGFloat = 15
    private var cachedAddedH: CGFloat = 15
    private static let textInsetX: CGFloat = 2.0
    private var cachedAlbumSize: NSSize = .zero
    private var cachedAlbumGlyphW: CGFloat = 0
    private var cachedNumH: CGFloat = 15
    private var cachedTagSize: NSSize = .zero
    private var cachedTitleH: CGFloat = 16
    private var cachedArtistH: CGFloat = 14
    private var cachedArtistGlyphW: CGFloat = 0
    private var cachedHasSubtitle = false
    private var currentArtworkKey: String?
    private var artworkTask: Task<Void, Never>?
    private var hasLoadedArtwork = false
    var loadedArtworkImage: NSImage? { hasLoadedArtwork ? artView.image : nil }
    private var waveformAnimating = false

    private var onPlay: (() -> Void)?
    private var onToggleFavorite: (() -> Void)?
    private var onOpenMenu: ((NSView) -> Void)?
    private var onOpenArtist: (() -> Void)?
    private var onOpenAlbum: (() -> Void)?

    private var artistLinkRect: NSRect = .zero
    private var albumLinkRect: NSRect = .zero

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        pillView.wantsLayer = true
        pillView.layer?.cornerRadius = 8
        pillView.layer?.cornerCurve = .continuous
        addSubview(pillView)

        numberLabel.wantsLayer = true
        configureLabel(numberLabel, alignment: .right, lineBreak: .byClipping)
        pillView.addSubview(numberLabel)

        waveformView.imageScaling = .scaleProportionallyDown
        waveformView.image = Self.waveformSymbolImage
        waveformView.wantsLayer = true
        pillView.addSubview(waveformView)

        playButton.wantsLayer = true
        playButton.isBordered = false
        playButton.setButtonType(.momentaryChange)
        playButton.image = Self.playFillSymbolImage
        playButton.target = self
        playButton.action = #selector(playTapped)
        playButton.focusRingType = .none
        pillView.addSubview(playButton)

        artView.wantsLayer = true
        artView.imageScaling = .scaleProportionallyUpOrDown
        artView.layer?.masksToBounds = true
        artView.layer?.cornerRadius = 4
        pillView.addSubview(artView)

        configureLabel(titleLabel, alignment: .left, lineBreak: .byTruncatingTail)
        titleLabel.wantsLayer = true
        pillView.addSubview(titleLabel)

        tagLabel.wantsLayer = true
        tagLabel.layer?.cornerRadius = 3
        tagLabel.alignment = .center
        tagLabel.isEditable = false
        tagLabel.isBordered = false
        tagLabel.drawsBackground = false
        tagLabel.lineBreakMode = .byClipping
        pillView.addSubview(tagLabel)

        configureLabel(artistLabel, alignment: .left, lineBreak: .byTruncatingTail)
        artistLabel.wantsLayer = true
        pillView.addSubview(artistLabel)

        artistUnderlineLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        artistUnderlineLayer.opacity = 0
        artistUnderlineLayer.cornerRadius = 0.5
        pillView.layer?.addSublayer(artistUnderlineLayer)

        configureLabel(albumLabel, alignment: .left, lineBreak: .byTruncatingTail)
        albumLabel.wantsLayer = true
        pillView.addSubview(albumLabel)

        albumUnderlineLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        albumUnderlineLayer.opacity = 0
        albumUnderlineLayer.cornerRadius = 0.5
        pillView.layer?.addSublayer(albumUnderlineLayer)

        configureLabel(addedLabel, alignment: .left, lineBreak: .byTruncatingTail)
        pillView.addSubview(addedLabel)

        configureLabel(playsLabel, alignment: .right, lineBreak: .byClipping)
        pillView.addSubview(playsLabel)

        configureLabel(durationLabel, alignment: .right, lineBreak: .byClipping)
        pillView.addSubview(durationLabel)

        heartButton.wantsLayer = true
        heartButton.isBordered = false
        heartButton.setButtonType(.momentaryChange)
        heartButton.target = self
        heartButton.action = #selector(heartTapped)
        heartButton.focusRingType = .none
        pillView.addSubview(heartButton)

        moreButton.wantsLayer = true
        moreButton.isBordered = false
        moreButton.setButtonType(.momentaryChange)
        moreButton.image = Self.ellipsisSymbolImage
        moreButton.toolTip = String(localized: "action.more")
        moreButton.target = self
        moreButton.action = #selector(moreTapped)
        moreButton.focusRingType = .none
        pillView.addSubview(moreButton)
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillView.layer?.removeAllAnimations()
        pillView.layer?.transform = CATransform3DIdentity
        playButton.layer?.removeAllAnimations()
        waveformView.layer?.removeAllAnimations()
        numberLabel.layer?.removeAllAnimations()
        heartButton.layer?.removeAllAnimations()
        moreButton.layer?.removeAllAnimations()
        artView.layer?.removeAllAnimations()
        titleLabel.layer?.removeAllAnimations()
        artistLabel.layer?.removeAllAnimations()
        playButton.layer?.transform = CATransform3DIdentity
        waveformView.layer?.transform = CATransform3DIdentity
        numberLabel.layer?.transform = CATransform3DIdentity
        heartButton.layer?.transform = CATransform3DIdentity
        moreButton.layer?.transform = CATransform3DIdentity
        artView.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
        configuredRowId = nil
        configuredTrackId = nil
        lastHoverState = false
        lastSelectedState = false
        lastPlayingState = false
        lastContentAlpha = 1.0
        lastFavoriteState = false
        lastHeartHovered = false
        lastArtistUnderlined = false
        lastAlbumUnderlined = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artistUnderlineLayer.removeAllAnimations()
        artistUnderlineLayer.opacity = 0
        albumUnderlineLayer.removeAllAnimations()
        albumUnderlineLayer.opacity = 0
        CATransaction.commit()
        artworkTask?.cancel()
        artworkTask = nil
        currentArtworkKey = nil
        hasLoadedArtwork = false
        artView.image = nil
        onPlay = nil
        onToggleFavorite = nil
        onOpenMenu = nil
        onOpenArtist = nil
        onOpenAlbum = nil
        if waveformAnimating {
            waveformView.removeAllSymbolEffects()
            waveformAnimating = false
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let zone = hitZone(at: local)
        if zone == .artistLink, canLinkArtist {
            onOpenArtist?()
            return
        }
        if zone == .albumLink, canLinkAlbum {
            onOpenAlbum?()
            return
        }
        super.mouseDown(with: event)
    }

    func hitZone(at pointInCell: NSPoint) -> TrackRowHitZone {
        let pt = pillView.convert(pointInCell, from: self)
        if !playButton.isHidden, playButton.frame.insetBy(dx: -4, dy: -4).contains(pt) {
            return .playButton
        }
        if !heartButton.isHidden, heartButton.frame.insetBy(dx: -2, dy: -2).contains(pt) {
            return .heartButton
        }
        if moreButton.frame.insetBy(dx: -2, dy: -2).contains(pt) {
            return .moreButton
        }
        if canLinkArtist, artistLinkRect.contains(pt) {
            return .artistLink
        }
        if canLinkAlbum, albumLinkRect.contains(pt) {
            return .albumLink
        }
        return .none
    }

    func configure(
        row: TrackTableRow,
        columns: Set<TrackTableColumn>,
        scale s: CGFloat,
        leadingInset: CGFloat,
        isPlaying: Bool,
        isPlaybackActive: Bool,
        isSelected: Bool,
        isHovered: Bool,
        hoverZone: TrackRowHitZone,
        isFavorite: Bool,
        isDark: Bool,
        accentColor: NSColor,
        subtitleText: String,
        canLinkArtist: Bool,
        canLinkAlbum: Bool,
        onPlay: @escaping () -> Void,
        onToggleFavorite: @escaping () -> Void,
        onOpenMenu: @escaping (NSView) -> Void,
        onOpenArtist: @escaping () -> Void,
        onOpenAlbum: @escaping () -> Void,
    ) {
        let _ = PerfProbe.recordRender("AppKitTrackRow")
        self.columns = columns
        self.uiScale = s
        self.leadingInset = leadingInset
        self.isHovered = isHovered
        self.isPlaying = isPlaying
        self.isPlaybackActive = isPlaybackActive
        self.isPlayable = row.track.isPlayable
        self.canLinkArtist = canLinkArtist
        self.canLinkAlbum = canLinkAlbum
        self.onPlay = onPlay
        self.onToggleFavorite = onToggleFavorite
        self.onOpenMenu = onOpenMenu
        self.onOpenArtist = onOpenArtist
        self.onOpenAlbum = onOpenAlbum

        let sameRow = (configuredRowId == row.id) || (configuredTrackId == row.track.id)
        configuredRowId = row.id
        configuredTrackId = row.track.id
        let isHeartHot = isHovered && hoverZone == .heartButton
        let hoverChanged = sameRow && (lastHoverState != isHovered)
        let selectionChanged = sameRow && (lastSelectedState != isSelected)
        let playingChanged = sameRow && (lastPlayingState != isPlaying)
        let favoriteChanged = sameRow && (lastFavoriteState != isFavorite)
        let heartHoverChanged = sameRow && (lastHeartHovered != isHeartHot)

        lastHoverState = isHovered
        lastSelectedState = isSelected
        lastPlayingState = isPlaying
        lastFavoriteState = isFavorite
        lastHeartHovered = isHeartHot

        let secondaryColor = NSColor.secondaryLabelColor
        let tertiaryColor = NSColor.tertiaryLabelColor

        // Original clean rounded pill selection, with a softer, less whitish-grey tint on dark mode.
        let clearTint = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.0)
        let accentSRGB = accentColor.usingColorSpace(.sRGB) ?? accentColor
        let mutedAccent = isDark
            ? (accentSRGB.blended(withFraction: 0.42, of: .black) ?? accentSRGB)
            : accentSRGB
        let bgRaw: NSColor = if isSelected {
            mutedAccent.withAlphaComponent(isDark ? (isHovered ? 0.24 : 0.17) : (isHovered ? 0.16 : 0.11))
        } else if isPlaying && isHovered {
            accentColor.withAlphaComponent(0.14)
        } else if isPlaying {
            accentColor.withAlphaComponent(0.08)
        } else if isHovered {
            (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.075)
        } else {
            clearTint
        }
        let bg = bgRaw.usingColorSpace(.sRGB) ?? bgRaw
        let targetBorderWidth: CGFloat = isSelected ? 0.75 : 0
        let borderRaw = mutedAccent.withAlphaComponent(isSelected ? (isDark ? (isHovered ? 0.24 : 0.18) : 0.20) : 0.0)
        let targetBorderColor: CGColor = (borderRaw.usingColorSpace(.sRGB) ?? borderRaw).cgColor
        let hoverScale: CGFloat = isHovered
            ? min(1.016, 1.0 + 11.0 / max(1.0, pillView.bounds.width))
            : 1.0
        let hoverOffsetX: CGFloat = isHovered ? 3.0 : 0.0

        if hoverChanged || selectionChanged || playingChanged {
            animateLayerColor(pillView.layer, keyPath: "backgroundColor", to: bg.cgColor, duration: 0.18, timing: .easeOut)
            animateLayerFloat(pillView.layer, keyPath: "borderWidth", to: targetBorderWidth, duration: 0.18, timing: .easeOut)
            animateLayerColor(pillView.layer, keyPath: "borderColor", to: targetBorderColor, duration: 0.18, timing: .easeOut)
            if hoverChanged {
                animateCenteredScale(
                    pillView.layer,
                    to: hoverScale,
                    offsetX: hoverOffsetX,
                    spring: true,
                    stiffness: MotionTokens.hoverSpec.stiffness,
                    damping: MotionTokens.hoverSpec.damping,
                )
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pillView.layer?.removeAnimation(forKey: "anim_backgroundColor")
            pillView.layer?.removeAnimation(forKey: "anim_borderWidth")
            pillView.layer?.removeAnimation(forKey: "anim_borderColor")
            pillView.layer?.backgroundColor = bg.cgColor
            pillView.layer?.borderWidth = targetBorderWidth
            pillView.layer?.borderColor = targetBorderColor
            if !sameRow {
                pillView.layer?.removeAnimation(forKey: "hoverScale")
                pillView.layer?.transform = centeredScaleTransform(
                    for: pillView.layer,
                    scale: hoverScale,
                    offsetX: hoverOffsetX,
                )
            }
            CATransaction.commit()
        }

        // Number / waveform / play (smooth scale + opacity cross-fade without hiding mid-transition)
        let showNumberCol = columns.contains(.number)
        let showPlay = showNumberCol && isHovered && row.track.isPlayable
        let showWaveform = showNumberCol && !showPlay && isPlaying
        let showDigits = showNumberCol && !showPlay && !showWaveform

        playButton.isHidden = !showNumberCol
        waveformView.isHidden = !showNumberCol
        numberLabel.isHidden = !showNumberCol
        playButton.isEnabled = showPlay

        if showNumberCol {
            playButton.symbolConfiguration = Self.cachedSymbolConfig(pointSize: 11 * s, weight: .semibold)
            playButton.contentTintColor = accentColor
            waveformView.symbolConfiguration = Self.cachedSymbolConfig(pointSize: 12 * s, weight: .medium)
            waveformView.contentTintColor = accentColor
            numberLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13 * s, weight: .regular)
            numberLabel.textColor = secondaryColor
            numberLabel.stringValue = "\(row.number)"
        }

        if showWaveform {
            if isPlaybackActive && !waveformAnimating {
                waveformView.addSymbolEffect(.variableColor.iterative)
                waveformAnimating = true
            } else if !isPlaybackActive && waveformAnimating {
                waveformView.removeAllSymbolEffects()
                waveformAnimating = false
            }
        } else if waveformAnimating {
            waveformView.removeAllSymbolEffects()
            waveformAnimating = false
        }

        // Exact match to main (bc549ee) NumberCell: .scale(0.8).combined(with: .opacity), .easeOut(duration: 0.12).
        let playScale: CGFloat = showPlay ? 1.0 : 0.80
        let waveScale: CGFloat = showWaveform ? 1.0 : 0.80
        let digitsScale: CGFloat = showDigits ? 1.0 : 0.80

        if hoverChanged || playingChanged {
            animateLayerOpacity(playButton, to: showPlay ? 1 : 0, duration: 0.12, timing: .easeOut)
            animateLayerOpacity(waveformView, to: showWaveform ? 1 : 0, duration: 0.12, timing: .easeOut)
            animateLayerOpacity(numberLabel, to: showDigits ? 1 : 0, duration: 0.12, timing: .easeOut)
            animateCenteredScale(playButton.layer, to: playScale, spring: false, duration: 0.12, timing: .easeOut)
            animateCenteredScale(waveformView.layer, to: waveScale, spring: false, duration: 0.12, timing: .easeOut)
            animateCenteredScale(numberLabel.layer, to: digitsScale, spring: false, duration: 0.12, timing: .easeOut)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playButton.layer?.removeAnimation(forKey: "anim_opacity")
            waveformView.layer?.removeAnimation(forKey: "anim_opacity")
            numberLabel.layer?.removeAnimation(forKey: "anim_opacity")
            playButton.alphaValue = showPlay ? 1 : 0
            waveformView.alphaValue = showWaveform ? 1 : 0
            numberLabel.alphaValue = showDigits ? 1 : 0
            playButton.layer?.transform = centeredScaleTransform(for: playButton.layer, scale: playScale)
            waveformView.layer?.transform = centeredScaleTransform(for: waveformView.layer, scale: waveScale)
            numberLabel.layer?.transform = centeredScaleTransform(for: numberLabel.layer, scale: digitsScale)
            CATransaction.commit()
        }

        // Exact match to main (bc549ee) TitleCell: .scaleEffect(1.07).spring(response: 0.24, dampingFraction: 0.76).
        if hoverChanged {
            animateCenteredScale(artView.layer, to: isHovered ? 1.07 : 1.0, spring: true, stiffness: MotionTokens.hoverSpec.stiffness, damping: MotionTokens.hoverSpec.damping)
        } else if !sameRow {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            artView.layer?.removeAnimation(forKey: "hoverScale")
            artView.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
        }

        // Title + Artist + Tag + Artwork
        let contentAlpha: CGFloat = (row.track.isPlayable && !row.isDimmed) ? 1.0 : 0.5
        let contentAlphaChanged = sameRow && abs(lastContentAlpha - contentAlpha) > 0.01
        lastContentAlpha = contentAlpha
        if contentAlphaChanged {
            animateLayerOpacity(artView, to: contentAlpha, duration: 0.22, timing: .easeInEaseOut)
            animateLayerOpacity(titleLabel, to: contentAlpha, duration: 0.22, timing: .easeInEaseOut)
            animateLayerOpacity(artistLabel, to: contentAlpha, duration: 0.22, timing: .easeInEaseOut)
        } else if !sameRow || abs(CGFloat(titleLabel.layer?.opacity ?? Float(contentAlpha)) - contentAlpha) > 0.01 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            artView.layer?.removeAnimation(forKey: "anim_opacity")
            titleLabel.layer?.removeAnimation(forKey: "anim_opacity")
            artistLabel.layer?.removeAnimation(forKey: "anim_opacity")
            artView.alphaValue = contentAlpha
            titleLabel.alphaValue = contentAlpha
            artistLabel.alphaValue = contentAlpha
            artView.layer?.opacity = Float(contentAlpha)
            titleLabel.layer?.opacity = Float(contentAlpha)
            artistLabel.layer?.opacity = Float(contentAlpha)
            CATransaction.commit()
        }
        toolTip = row.track.unplayableMessage

        titleLabel.font = NSFont.systemFont(ofSize: 13 * s, weight: isPlaying ? .medium : .regular)
        titleLabel.textColor = isPlaying ? accentColor : .labelColor
        LowercaseUI.setText(titleLabel, row.track.name)

        if let tag = row.tag, !tag.isEmpty {
            hasTag = true
            tagLabel.isHidden = false
            LowercaseUI.setText(tagLabel, tag)
            tagLabel.font = NSFont.systemFont(ofSize: 9 * s, weight: .medium)
            tagLabel.textColor = tertiaryColor
            tagLabel.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        } else {
            hasTag = false
            tagLabel.isHidden = true
        }

        let artistFont = NSFont.systemFont(ofSize: 12 * s, weight: .regular)
        let underlineArtist = isHovered && canLinkArtist && hoverZone == .artistLink
        applyLinkText(
            label: artistLabel,
            underlineLayer: artistUnderlineLayer,
            wasUnderlined: &lastArtistUnderlined,
            text: subtitleText,
            font: artistFont,
            baseColor: secondaryColor,
            hoverColor: .labelColor,
            underlined: underlineArtist,
            animated: sameRow,
        )

        // Album
        let showAlbum = columns.contains(.album)
        let albumFont = NSFont.systemFont(ofSize: 13 * s, weight: .regular)
        albumLabel.isHidden = !showAlbum
        albumUnderlineLayer.isHidden = !showAlbum
        if showAlbum {
            let underlineAlbum = isHovered && canLinkAlbum && hoverZone == .albumLink
            applyLinkText(
                label: albumLabel,
                underlineLayer: albumUnderlineLayer,
                wasUnderlined: &lastAlbumUnderlined,
                text: row.album,
                font: albumFont,
                baseColor: secondaryColor,
                hoverColor: .labelColor,
                underlined: underlineAlbum,
                animated: sameRow,
            )
        }

        // Added date
        let showAdded = columns.contains(.added)
        addedLabel.isHidden = !showAdded
        if showAdded {
            addedLabel.font = NSFont.systemFont(ofSize: 12 * s, weight: .regular)
            addedLabel.textColor = secondaryColor
            addedLabel.stringValue = row.addedAt.map { Self.addedDateFormatter.string(from: $0) } ?? ""
        }

        // Plays
        let showPlays = columns.contains(.plays)
        playsLabel.isHidden = !showPlays
        if showPlays {
            playsLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12 * s, weight: .regular)
            if let count = row.track.playCount {
                playsLabel.textColor = secondaryColor
                playsLabel.stringValue = Self.playCountFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
            } else {
                playsLabel.textColor = tertiaryColor
                playsLabel.stringValue = "—"
            }
        }

        // Duration
        durationLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12 * s, weight: .regular)
        durationLabel.textColor = secondaryColor
        durationLabel.stringValue = row.track.durationFormatted

        let isLocalRow = LocalTrackURI.isLocal(row.track.uri)
        heartButton.isHidden = isLocalRow
        // Exact match to main (bc549ee) RowActions: heart 1.18x spring(response: 0.22, dampingFraction: 0.7),
        // opacity 0.45 <-> 1.0 with .easeOut(0.14); ellipsis has no hover scale.
        let targetHeartScale: CGFloat = isHeartHot ? 1.18 : 1.0
        let desiredHeartImg = isFavorite ? Self.heartFilledImage : Self.heartOutlineImage
        if heartButton.image !== desiredHeartImg {
            heartButton.image = desiredHeartImg
        }
        heartButton.symbolConfiguration = Self.cachedSymbolConfig(pointSize: 12.5 * s, weight: .regular)
        heartButton.contentTintColor = isFavorite ? .systemRed : secondaryColor
        let targetHeartAlpha: CGFloat = (isHovered || isFavorite) ? 1.0 : 0.45
        let targetMoreAlpha: CGFloat = isHovered ? 1.0 : 0.45

        moreButton.symbolConfiguration = Self.cachedSymbolConfig(pointSize: 13 * s, weight: .regular)
        moreButton.contentTintColor = secondaryColor

        if hoverChanged || heartHoverChanged || favoriteChanged {
            animateLayerOpacity(heartButton, to: targetHeartAlpha, duration: 0.14, timing: .easeOut)
            animateLayerOpacity(moreButton, to: targetMoreAlpha, duration: 0.14, timing: .easeOut)
            if heartHoverChanged {
                animateCenteredScale(heartButton.layer, to: targetHeartScale, spring: true, stiffness: MotionTokens.hoverSpec.stiffness, damping: MotionTokens.hoverSpec.damping)
            }
            if favoriteChanged {
                heartButton.layer?.glidifyAddFavoriteBounce(
                    isFavorited: isFavorite,
                    baseScale: targetHeartScale,
                    center: CGPoint(x: heartButton.bounds.midX, y: heartButton.bounds.midY),
                )
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            heartButton.layer?.removeAnimation(forKey: "anim_opacity")
            moreButton.layer?.removeAnimation(forKey: "anim_opacity")
            heartButton.alphaValue = targetHeartAlpha
            moreButton.alphaValue = targetMoreAlpha
            heartButton.layer?.transform = centeredScaleTransform(for: heartButton.layer, scale: targetHeartScale)
            moreButton.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
        }

        // Artwork thumbnail (sync cache hit = instant, async load = smooth 0.16s fade-in)
        let artSide = (32 * s).rounded()
        let backingScale = window?.backingScaleFactor ?? 2.0
        let targetPx = max(64, min(256, Int((artSide * backingScale).rounded(.up))))
        let url = row.track.images.url(for: artSide, scale: backingScale)
        let key = url.map { "\($0.absoluteString)#\(targetPx)" }
            ?? "placeholder#\(isDark ? 1 : 0)#\(Int(artSide))#\(isLocalRow ? 1 : 0)"
        if currentArtworkKey != key {
            artworkTask?.cancel()
            artworkTask = nil
            currentArtworkKey = key
            hasLoadedArtwork = false
            let missingArtImage = AppKitArtworkCache.placeholder(
                size: artSide,
                cornerRadius: 4,
                isDark: isDark,
                symbolName: isLocalRow ? "music.note" : nil,
                preserveMusicNote: isLocalRow,
            )
            if let url {
                if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: targetPx) {
                    artView.image = cached
                    hasLoadedArtwork = true
                } else {
                    artView.image = missingArtImage
                    artworkTask = Task { [weak self] in
                        let loaded = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: targetPx)
                        guard !Task.isCancelled, let self, self.currentArtworkKey == key, let loaded else { return }
                        if let layer = self.artView.layer {
                            let fade = CATransition()
                            fade.type = .fade
                            fade.duration = 0.16
                            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                            layer.add(fade, forKey: "artFade")
                        }
                        self.artView.image = loaded
                        self.hasLoadedArtwork = true
                    }
                }
            } else {
                artView.image = missingArtImage
            }
        }

        // Cache label measurements once per configure so live window/panel resizes run zero CoreText fittingSize calls.
        cachedDurationH = durationLabel.fittingSize.height
        if showPlays { cachedPlaysH = playsLabel.fittingSize.height }
        if showAdded { cachedAddedH = addedLabel.fittingSize.height }
        if showAlbum {
            cachedAlbumSize = albumLabel.fittingSize
            cachedAlbumGlyphW = (row.album as NSString).size(withAttributes: [.font: albumFont]).width
        }
        if showNumberCol { cachedNumH = numberLabel.fittingSize.height }
        if hasTag { cachedTagSize = tagLabel.fittingSize }
        cachedTitleH = max(14, ceil(titleLabel.font?.boundingRectForFont.height ?? 16))
        cachedHasSubtitle = !subtitleText.isEmpty
        cachedArtistH = cachedHasSubtitle ? max(13, ceil(artistLabel.font?.boundingRectForFont.height ?? 14)) : 0
        cachedArtistGlyphW = cachedHasSubtitle ? (subtitleText as NSString).size(withAttributes: [.font: artistFont]).width : 0

        needsLayout = true
    }

    override func layout() {
        super.layout()
        let s = uiScale
        let outerX: CGFloat = 12
        let pillX = leadingInset + outerX
        let contentW = max(0, bounds.width - leadingInset)
        let pillW = max(100, contentW - outerX * 2)
        let pillH = max(24, bounds.height - 2)
        let targetPillFrame = NSRect(x: pillX, y: 0, width: pillW, height: pillH)
        if lastPillFrame != targetPillFrame {
            // Assigning frame while a CALayer transform is active corrupts bounds in AppKit.
            let savedTransform = pillView.layer?.transform ?? CATransform3DIdentity
            let hasTransform = !CATransform3DIsIdentity(savedTransform)
            if hasTransform {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                pillView.layer?.transform = CATransform3DIdentity
                CATransaction.commit()
            }
            pillView.frame = targetPillFrame
            lastPillFrame = targetPillFrame
            if hasTransform {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                pillView.layer?.transform = savedTransform
                CATransaction.commit()
            }
        }

        let padX = 10 * s
        let gap = 12 * s
        let numW = 34 * s
        let artSide = (32 * s).rounded()
        let addedW = 112 * s
        let playsW = 124 * s
        let durationW = 52 * s
        let actionsW = 56 * s
        let albumW = min(340 * s, max(120 * s, (contentW * 0.27).rounded()))

        // Trailing controls
        let btnSize: CGFloat = 24
        let moreX = pillW - padX - btnSize
        let heartX = moreX - 6 - btnSize
        let btnY = (pillH - btnSize) / 2
        moreButton.frame = NSRect(x: moreX, y: btnY, width: btnSize, height: btnSize)
        heartButton.frame = NSRect(x: heartX, y: btnY, width: btnSize, height: btnSize)

        var rightX = pillW - padX - actionsW - gap

        let durH = cachedDurationH
        durationLabel.frame = NSRect(x: rightX - durationW, y: (pillH - durH) / 2, width: durationW, height: durH)
        rightX -= durationW + gap

        if columns.contains(.plays) {
            let h = cachedPlaysH
            playsLabel.frame = NSRect(x: rightX - playsW, y: (pillH - h) / 2, width: playsW, height: h)
            rightX -= playsW + gap
        }

        if columns.contains(.added) {
            let h = cachedAddedH
            addedLabel.frame = NSRect(x: rightX - addedW, y: (pillH - h) / 2, width: addedW, height: h)
            rightX -= addedW + gap
        }

        if columns.contains(.album) {
            let fit = cachedAlbumSize
            let h = fit.height
            let frame = NSRect(x: rightX - albumW, y: (pillH - h) / 2, width: albumW, height: h)
            albumLabel.frame = frame
            let linkW = min(max(0, albumW - Self.textInsetX * 2), max(0, cachedAlbumGlyphW))
            albumLinkRect = NSRect(x: frame.minX + Self.textInsetX, y: frame.minY - 2, width: linkW, height: h + 4)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            albumUnderlineLayer.position = CGPoint(x: frame.minX + Self.textInsetX, y: frame.maxY - 1.0)
            albumUnderlineLayer.bounds = CGRect(x: 0, y: 0, width: linkW, height: 1.0)
            CATransaction.commit()
            rightX -= albumW + gap
        } else {
            albumLinkRect = .zero
            albumUnderlineLayer.isHidden = true
        }

        // Leading columns
        var leftX = padX
        if columns.contains(.number) {
            let numH = cachedNumH
            numberLabel.frame = NSRect(x: leftX, y: (pillH - numH) / 2, width: numW, height: numH)
            playButton.frame = NSRect(x: leftX + numW - 22, y: (pillH - 22) / 2, width: 22, height: 22)
            waveformView.frame = NSRect(x: leftX + numW - 18, y: (pillH - 18) / 2, width: 18, height: 18)
            leftX += numW + gap
        }

        // Artwork + Title + Artist + Tag
        artView.frame = NSRect(x: leftX, y: (pillH - artSide) / 2, width: artSide, height: artSide)
        leftX += artSide + 10 * s

        let titleMaxW = max(24, rightX - leftX)
        let titleH = cachedTitleH
        let artistH = cachedArtistH
        let textGap: CGFloat = cachedHasSubtitle ? 1 : 0
        let textBlockH = titleH + textGap + artistH
        let textY = (pillH - textBlockH) / 2

        var tagW: CGFloat = 0
        if hasTag {
            let fitTag = cachedTagSize
            tagW = max(14, ceil(fitTag.width + 8))
            let tagH = max(13, ceil(fitTag.height + 2))
            tagLabel.frame = NSRect(
                x: rightX - tagW,
                y: (pillH - tagH) / 2,
                width: tagW,
                height: tagH,
            )
            tagW += 6
        }

        let availTextW = max(20, titleMaxW - tagW)
        titleLabel.frame = NSRect(x: leftX, y: textY, width: availTextW, height: titleH)

        let artistFrame = NSRect(x: leftX, y: textY + titleH + textGap, width: availTextW, height: artistH)
        artistLabel.frame = artistFrame
        let aLinkW = min(max(0, availTextW - Self.textInsetX * 2), max(0, cachedArtistGlyphW))
        artistLinkRect = NSRect(
            x: artistFrame.minX + Self.textInsetX,
            y: artistFrame.minY - 1,
            width: aLinkW,
            height: artistH + 3,
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artistUnderlineLayer.position = CGPoint(x: artistFrame.minX + Self.textInsetX, y: artistFrame.maxY - 1.0)
        artistUnderlineLayer.bounds = CGRect(x: 0, y: 0, width: aLinkW, height: 1.0)
        CATransaction.commit()
    }

    private func configureLabel(_ label: NSTextField, alignment: NSTextAlignment, lineBreak: NSLineBreakMode) {
        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.drawsBackground = false
        label.usesSingleLineMode = true
        label.lineBreakMode = lineBreak
        label.alignment = alignment
        label.cell?.truncatesLastVisibleLine = true
    }

    private func applyLinkText(
        label: NSTextField,
        underlineLayer: CALayer,
        wasUnderlined: inout Bool,
        text: String,
        font: NSFont,
        baseColor: NSColor,
        hoverColor: NSColor,
        underlined: Bool,
        animated: Bool,
    ) {
        let changed = (wasUnderlined != underlined)
        wasUnderlined = underlined
        let targetColor = underlined ? hoverColor : baseColor

        label.font = font
        LowercaseUI.setText(label, text)
        if changed && animated, let layer = label.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = underlined ? 0.16 : 0.14
            fade.timingFunction = CAMediaTimingFunction(name: underlined ? .easeOut : .easeIn)
            layer.add(fade, forKey: "linkColorFade")
        }
        label.textColor = targetColor

        underlineLayer.backgroundColor = hoverColor.withAlphaComponent(0.90).cgColor
        guard changed else { return }

        if animated {
            let prevOpacity = underlineLayer.presentation()?.opacity ?? underlineLayer.opacity
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            underlineLayer.opacity = underlined ? 1.0 : 0.0
            CATransaction.commit()

            let opAnim = CABasicAnimation(keyPath: "opacity")
            opAnim.fromValue = prevOpacity
            opAnim.toValue = underlined ? 1.0 : 0.0
            opAnim.duration = underlined ? 0.16 : 0.14
            opAnim.timingFunction = CAMediaTimingFunction(name: underlined ? .easeOut : .easeIn)
            underlineLayer.add(opAnim, forKey: "underlineOpacity")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            underlineLayer.opacity = underlined ? 1.0 : 0.0
            CATransaction.commit()
        }
    }

    private func centeredScaleTransform(for layer: CALayer?, scale: CGFloat, offsetX: CGFloat = 0) -> CATransform3D {
        guard let layer else { return CATransform3DIdentity }
        let cx = layer.bounds.width * 0.5
        let cy = layer.bounds.height * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx + offsetX, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    func captureTransitionSnapshot(
        screenY: CGFloat,
        isDimmed: Bool,
        isPlaying: Bool,
        number: Int,
    ) -> TrackRowTransitionSnapshot {
        let pillLayer = pillView.layer
        let rawBG = pillLayer?.presentation()?.value(forKey: "backgroundColor") ?? pillLayer?.value(forKey: "backgroundColor")
        let bg: CGColor? = if let rawBG, CFGetTypeID(rawBG as CFTypeRef) == CGColor.typeID {
            NSColor(cgColor: rawBG as! CGColor)?.usingColorSpace(.sRGB)?.cgColor ?? (rawBG as! CGColor)
        } else {
            nil
        }
        let rawBorder = pillLayer?.presentation()?.value(forKey: "borderColor") ?? pillLayer?.value(forKey: "borderColor")
        let borderColor: CGColor? = if let rawBorder, CFGetTypeID(rawBorder as CFTypeRef) == CGColor.typeID {
            NSColor(cgColor: rawBorder as! CGColor)?.usingColorSpace(.sRGB)?.cgColor ?? (rawBorder as! CGColor)
        } else {
            nil
        }
        let borderWidth = (pillLayer?.presentation()?.value(forKey: "borderWidth") as? CGFloat)
            ?? (pillLayer?.value(forKey: "borderWidth") as? CGFloat)
            ?? 0
        let contentAlpha = CGFloat(titleLabel.layer?.presentation()?.opacity ?? titleLabel.layer?.opacity ?? Float(lastContentAlpha))
        return TrackRowTransitionSnapshot(
            screenY: screenY,
            isDimmed: isDimmed,
            isPlaying: isPlaying,
            number: number,
            contentAlpha: contentAlpha,
            pillBackgroundColor: bg,
            pillBorderWidth: borderWidth,
            pillBorderColor: borderColor,
            playAlpha: playButton.layer?.presentation()?.opacity ?? playButton.layer?.opacity ?? Float(playButton.alphaValue),
            waveAlpha: waveformView.layer?.presentation()?.opacity ?? waveformView.layer?.opacity ?? Float(waveformView.alphaValue),
            digitsAlpha: numberLabel.layer?.presentation()?.opacity ?? numberLabel.layer?.opacity ?? Float(numberLabel.alphaValue),
        )
    }

    /// Animates cell properties from a pre-`reloadData` snapshot so rows never snap in 1 frame
    /// even when `previousTracks` shifts indices or cells are recycled.
    func animateTransition(
        from prev: TrackRowTransitionSnapshot,
        isDimmed: Bool,
        isPlaying: Bool,
        number: Int,
    ) {
        let dimmedChanged = (prev.isDimmed != isDimmed)
        let playingChanged = (prev.isPlaying != isPlaying)

        if dimmedChanged || abs(prev.contentAlpha - lastContentAlpha) > 0.01 {
            animateLayerOpacity(artView, from: prev.contentAlpha, to: lastContentAlpha, duration: 0.24, timing: .easeInEaseOut)
            animateLayerOpacity(titleLabel, from: prev.contentAlpha, to: lastContentAlpha, duration: 0.24, timing: .easeInEaseOut)
            animateLayerOpacity(artistLabel, from: prev.contentAlpha, to: lastContentAlpha, duration: 0.24, timing: .easeInEaseOut)
        }

        if let pillLayer = pillView.layer {
            let targetBG = pillLayer.backgroundColor ?? NSColor.clear.cgColor
            let targetBorderColor = pillLayer.borderColor ?? NSColor.clear.cgColor
            let targetBorderWidth = pillLayer.borderWidth
            if playingChanged || dimmedChanged {
                animateLayerColor(pillLayer, keyPath: "backgroundColor", from: prev.pillBackgroundColor, to: targetBG, duration: 0.24, timing: .easeOut)
                animateLayerFloat(pillLayer, keyPath: "borderWidth", from: prev.pillBorderWidth, to: targetBorderWidth, duration: 0.24, timing: .easeOut)
                animateLayerColor(pillLayer, keyPath: "borderColor", from: prev.pillBorderColor, to: targetBorderColor, duration: 0.24, timing: .easeOut)
            }
        }

        if columns.contains(.number) {
            let targetPlay = CGFloat(playButton.alphaValue)
            let targetWave = CGFloat(waveformView.alphaValue)
            let targetDigits = CGFloat(numberLabel.alphaValue)
            if playingChanged
                || abs(CGFloat(prev.playAlpha) - targetPlay) > 0.01
                || abs(CGFloat(prev.waveAlpha) - targetWave) > 0.01
                || abs(CGFloat(prev.digitsAlpha) - targetDigits) > 0.01
            {
                animateLayerOpacity(playButton, from: CGFloat(prev.playAlpha), to: targetPlay, duration: 0.20, timing: .easeOut)
                animateLayerOpacity(waveformView, from: CGFloat(prev.waveAlpha), to: targetWave, duration: 0.20, timing: .easeOut)
                animateLayerOpacity(numberLabel, from: CGFloat(prev.digitsAlpha), to: targetDigits, duration: 0.20, timing: .easeOut)
                animateCenteredScale(playButton.layer, to: targetPlay > 0.5 ? 1.0 : 0.80, spring: false, duration: 0.20, timing: .easeOut)
                animateCenteredScale(waveformView.layer, to: targetWave > 0.5 ? 1.0 : 0.80, spring: false, duration: 0.20, timing: .easeOut)
                animateCenteredScale(numberLabel.layer, to: targetDigits > 0.5 ? 1.0 : 0.80, spring: false, duration: 0.20, timing: .easeOut)
            } else if prev.number != number, targetDigits > 0.5 {
                animateLayerOpacity(numberLabel, from: 0.25, to: targetDigits, duration: 0.16, timing: .easeOut)
            }
        }
    }

    private func animateLayerColor(
        _ layer: CALayer?,
        keyPath: String,
        from explicitFrom: CGColor? = nil,
        to target: CGColor,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunctionName = .easeOut,
    ) {
        guard let layer else { return }
        let rawCurrent = explicitFrom ?? layer.presentation()?.value(forKey: keyPath) ?? layer.value(forKey: keyPath)
        let fallbackClear = NSColor.white.withAlphaComponent(0.0).usingColorSpace(.sRGB)?.cgColor ?? NSColor.clear.cgColor
        let current: CGColor = if let rawCurrent, CFGetTypeID(rawCurrent as CFTypeRef) == CGColor.typeID {
            NSColor(cgColor: rawCurrent as! CGColor)?.usingColorSpace(.sRGB)?.cgColor ?? (rawCurrent as! CGColor)
        } else {
            fallbackClear
        }
        let key = "anim_\(keyPath)"
        layer.removeAnimation(forKey: key)
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = current
        anim.toValue = target
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: timing)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(target, forKey: keyPath)
        CATransaction.commit()
        layer.add(anim, forKey: key)
    }

    private func animateLayerFloat(
        _ layer: CALayer?,
        keyPath: String,
        from explicitFrom: CGFloat? = nil,
        to target: CGFloat,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunctionName = .easeOut,
    ) {
        guard let layer else { return }
        let current = explicitFrom
            ?? (layer.presentation()?.value(forKey: keyPath) as? CGFloat)
            ?? (layer.value(forKey: keyPath) as? CGFloat)
            ?? 0
        let key = "anim_\(keyPath)"
        layer.removeAnimation(forKey: key)
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = current
        anim.toValue = target
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: timing)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(target, forKey: keyPath)
        CATransaction.commit()
        layer.add(anim, forKey: key)
    }

    private func animateLayerOpacity(
        _ view: NSView,
        from explicitFrom: CGFloat? = nil,
        to target: CGFloat,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunctionName = .easeOut,
    ) {
        guard let layer = view.layer else {
            view.alphaValue = target
            return
        }
        let current = explicitFrom.map(Float.init) ?? layer.presentation()?.opacity ?? layer.opacity
        let targetF = Float(target)
        layer.removeAnimation(forKey: "anim_opacity")
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = current
        anim.toValue = targetF
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: timing)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.alphaValue = target
        layer.opacity = targetF
        CATransaction.commit()
        layer.add(anim, forKey: "anim_opacity")
    }

    private func animateCenteredScale(
        _ layer: CALayer?,
        to scale: CGFloat,
        offsetX: CGFloat = 0,
        spring: Bool,
        stiffness: CGFloat = MotionTokens.hoverSpec.stiffness,
        damping: CGFloat = MotionTokens.hoverSpec.damping,
        duration: CFTimeInterval = 0.12,
        timing: CAMediaTimingFunctionName = .easeOut,
    ) {
        guard let layer else { return }
        let target = centeredScaleTransform(for: layer, scale: scale, offsetX: offsetX)
        let current = layer.presentation()?.transform ?? layer.transform
        layer.removeAnimation(forKey: "hoverScale")
        if spring {
            let anim = CASpringAnimation(keyPath: "transform")
            anim.fromValue = current
            anim.toValue = target
            anim.mass = 1.0
            anim.stiffness = stiffness
            anim.damping = damping
            anim.initialVelocity = 0
            anim.duration = anim.settlingDuration
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = target
            CATransaction.commit()
            layer.add(anim, forKey: "hoverScale")
        } else {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = current
            anim.toValue = target
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(name: timing)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = target
            CATransaction.commit()
            layer.add(anim, forKey: "hoverScale")
        }
    }

    @objc private func playTapped() {
        onPlay?()
    }

    @objc private func heartTapped() {
        onToggleFavorite?()
    }

    @objc private func moreTapped() {
        onOpenMenu?(moreButton)
    }
}
