//
//  AppKitLibraryList.swift
//  Glidify
//
//  Bare NSTableView backend for LibraryListView (Albums, Playlists, Artists),
//  embedded inside SwiftUI ScrollView for native cell reuse, shared AppKitArtworkCache,
//  table-level hover tracking, and Startpage-matched spring hover animations.
//

import AppKit
import QuartzCore
import SwiftUI

struct LibraryListRowItem: Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String?
    let images: ImageSet
}

enum AppKitLibraryListMetrics {
    static func artworkSize(scale s: CGFloat) -> CGFloat {
        (50 * s).rounded()
    }

    static func pillHeight(isCompact: Bool, scale s: CGFloat) -> CGFloat {
        artworkSize(scale: s) + (isCompact ? 14 : 12)
    }

    static func rowSpacing(isCompact: Bool) -> CGFloat {
        isCompact ? 6 : 2
    }

    static func rowStride(isCompact: Bool, scale s: CGFloat) -> CGFloat {
        pillHeight(isCompact: isCompact, scale: s) + rowSpacing(isCompact: isCompact)
    }

    static func totalHeight(count: Int, isCompact: Bool, scale s: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        return CGFloat(count) * rowStride(isCompact: isCompact, scale: s)
    }
}

// MARK: - SwiftUI Representable Bridge

struct AppKitLibraryListRepresentable: NSViewRepresentable {
    let items: [LibraryListRowItem]
    let rowsRevision: Int
    let selectedId: String?
    let initialWidth: CGFloat
    let isCompact: Bool
    let isCircular: Bool
    let placeholderGlyph: String
    let uiScale: CGFloat
    let accentOption: AccentColorOption
    let colorScheme: ColorScheme
    let canLoadMore: Bool
    let isLoaded: Bool
    let onSelect: (String) -> Void
    let onNearBottom: () -> Void
    var canAcceptTrackDrop: ((_ id: String) -> Bool)? = nil
    var onDropTrackIds: ((_ targetId: String, _ trackIds: [String]) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LibraryNSTableView, context _: Context) -> CGSize? {
        let w = proposal.width ?? max(60, initialWidth)
        let h = proposal.height ?? nsView.bounds.height
        return CGSize(width: w, height: h)
    }

    func makeNSView(context: Context) -> LibraryNSTableView {
        let tableView = LibraryNSTableView()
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
        tableView.rowHeight = AppKitLibraryListMetrics.rowStride(isCompact: isCompact, scale: uiScale)

        let initW = max(60, initialWidth)
        let initH = AppKitLibraryListMetrics.totalHeight(count: items.count, isCompact: isCompact, scale: uiScale)

        let col = NSTableColumn(identifier: Coordinator.columnId)
        col.resizingMask = .autoresizingMask
        col.isEditable = false
        col.minWidth = 20
        col.maxWidth = 800
        col.width = initW
        tableView.addTableColumn(col)
        tableView.explicitWidth = initW

        // Size before reloadData so Frame 0 cells never lay out at width=0 (which snapped artContainer from -5 to +6).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tableView.frame = NSRect(x: 0, y: 0, width: initW, height: max(1, initH))
        CATransaction.commit()

        let coordinator = context.coordinator
        coordinator.tableView = tableView

        tableView.delegate = coordinator
        tableView.dataSource = coordinator
        tableView.target = coordinator
        tableView.action = #selector(Coordinator.handleSingleClick)
        tableView.coordinator = coordinator
        tableView.onScrollViewAttached = { [weak coordinator] sv in
            coordinator?.attachScrollObservers(to: sv)
        }
        tableView.registerForDraggedTypes([.glidifyTracks])
        tableView.draggingDestinationFeedbackStyle = .none
        tableView.reloadData()

        return tableView
    }

    func updateNSView(_ tableView: LibraryNSTableView, context: Context) {
        let coordinator = context.coordinator
        let old = coordinator.parent
        coordinator.parent = self

        if let sv = tableView.enclosingScrollView, coordinator.observedScrollView !== sv {
            coordinator.attachScrollObservers(to: sv)
        }

        let rowsChanged = old.rowsRevision != rowsRevision || old.items.count != items.count
        let modeChanged = old.isCompact != isCompact
            || old.uiScale != uiScale
            || old.isCircular != isCircular
            || old.placeholderGlyph != placeholderGlyph
        let themeChanged = old.accentOption != accentOption || old.colorScheme != colorScheme
        let selectionChanged = old.selectedId != selectedId
        let paginationChanged = old.canLoadMore != canLoadMore || old.isLoaded != isLoaded

        let targetW = max(60, initialWidth)
        let widthChanged = abs(tableView.explicitWidth - targetW) > 0.5
            || abs(tableView.bounds.width - targetW) > 0.5
        tableView.explicitWidth = targetW
        if widthChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tableView.setFrameSize(NSSize(width: targetW, height: max(1, tableView.bounds.height)))
            if let col = tableView.tableColumns.first {
                col.minWidth = 20
                col.maxWidth = 800
                col.width = targetW
            }
            CATransaction.commit()
        }

        if rowsChanged || modeChanged || widthChanged {
            let span = PerfProbe.beginSpan("AppKitLibraryList.reload", detail: "\(items.count) rows")
            let newHeight = AppKitLibraryListMetrics.rowStride(isCompact: isCompact, scale: uiScale)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if abs(tableView.rowHeight - newHeight) > 0.5 {
                tableView.rowHeight = newHeight
            }
            if modeChanged {
                coordinator.clearHover()
            }
            if rowsChanged || modeChanged {
                let orderChanged = rowsChanged && !old.items.isEmpty && !items.isEmpty
                    && old.items.map(\.id) != items.map(\.id)
                if orderChanged, !modeChanged {
                    let targetView: NSView = tableView.enclosingScrollView?.contentView ?? tableView
                    targetView.wantsLayer = true
                    let fade = CATransition()
                    fade.type = .fade
                    fade.duration = 0.22
                    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    targetView.layer?.add(fade, forKey: "libraryListCrossfade")
                }
                tableView.reloadData()
                tableView.layoutSubtreeIfNeeded()
                coordinator.reconfigureVisibleRows()
            } else {
                coordinator.reconfigureVisibleRows()
            }
            CATransaction.commit()
            PerfProbe.endSpan(span, minMs: 2.0)
            coordinator.scheduleNearBottomCheck()
        } else if themeChanged {
            coordinator.reconfigureVisibleRows()
        } else if selectionChanged {
            coordinator.refreshRow(withId: old.selectedId)
            coordinator.refreshRow(withId: selectedId)
        }

        if paginationChanged {
            coordinator.lastRequestedKey = nil
            coordinator.scheduleNearBottomCheck()
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        static let columnId = NSUserInterfaceItemIdentifier("LibraryRowColumn")
        static let cellId = NSUserInterfaceItemIdentifier("LibraryListRowCell")

        var parent: AppKitLibraryListRepresentable
        weak var tableView: LibraryNSTableView?
        weak var observedScrollView: NSScrollView?
        private var scrollObservers: [NSObjectProtocol] = []
        private var isLiveScrolling = false
        private var hoveredRow = -1
        private var dropTargetRow = -1
        var lastRequestedKey: String?

        private var isDark: Bool {
            parent.colorScheme == .dark
        }

        private var accentNSColor: NSColor {
            NSColor(parent.accentOption.resolvedColor(for: parent.colorScheme))
        }

        init(parent: AppKitLibraryListRepresentable) {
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
            scrollView.contentView.postsBoundsChangedNotifications = true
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
                    self?.checkNearBottom()
                }
            }
            let boundsObs = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main,
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.checkNearBottom()
                }
            }
            scrollObservers = [startObs, endObs, boundsObs]
            scheduleNearBottomCheck()
        }

        func scheduleNearBottomCheck() {
            DispatchQueue.main.async { [weak self] in
                self?.checkNearBottom()
            }
        }

        private func checkNearBottom() {
            guard parent.canLoadMore,
                  !parent.items.isEmpty,
                  let tableView,
                  tableView.window != nil
            else { return }
            let key = "\(parent.items.count)#\(parent.isLoaded)"
            guard lastRequestedKey != key else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            if visible.location + visible.length >= parent.items.count - 5 {
                lastRequestedKey = key
                parent.onNearBottom()
            }
        }

        // MARK: - NSTableViewDataSource

        func numberOfRows(in _: NSTableView) -> Int {
            parent.items.count
        }

        // MARK: - NSTableViewDelegate

        func tableView(_: NSTableView, heightOfRow _: Int) -> CGFloat {
            AppKitLibraryListMetrics.rowStride(isCompact: parent.isCompact, scale: parent.uiScale)
        }

        func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row rowIndex: Int) -> NSView? {
            guard rowIndex >= 0, rowIndex < parent.items.count else { return nil }
            let cell: LibraryListRowCellView
            if let reused = tableView.makeView(withIdentifier: Self.cellId, owner: nil) as? LibraryListRowCellView {
                cell = reused
            } else {
                cell = LibraryListRowCellView(frame: .zero)
                cell.identifier = Self.cellId
            }
            configure(cell: cell, with: parent.items[rowIndex], tableRow: rowIndex)
            return cell
        }

        func tableView(_: NSTableView, shouldSelectRow _: Int) -> Bool {
            false
        }

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: any NSDraggingInfo,
            proposedRow rowIndex: Int,
            proposedDropOperation dropOperation: NSTableView.DropOperation,
        ) -> NSDragOperation {
            guard let canDrop = parent.canAcceptTrackDrop,
                  rowIndex >= 0, rowIndex < parent.items.count,
                  let payload = GlidifyTrackDragPayload.decode(from: info.draggingPasteboard),
                  !payload.trackIds.isEmpty
            else {
                clearDropTarget()
                return []
            }
            let item = parent.items[rowIndex]
            guard canDrop(item.id) else {
                clearDropTarget()
                return []
            }
            if dropOperation != .on {
                tableView.setDropRow(rowIndex, dropOperation: .on)
            }
            setDropTarget(rowIndex)
            return .copy
        }

        func tableView(
            _: NSTableView,
            acceptDrop info: any NSDraggingInfo,
            row rowIndex: Int,
            dropOperation _: NSTableView.DropOperation,
        ) -> Bool {
            defer { clearDropTarget() }
            guard let onDrop = parent.onDropTrackIds,
                  let canDrop = parent.canAcceptTrackDrop,
                  rowIndex >= 0, rowIndex < parent.items.count,
                  let payload = GlidifyTrackDragPayload.decode(from: info.draggingPasteboard),
                  !payload.trackIds.isEmpty
            else { return false }
            let item = parent.items[rowIndex]
            guard canDrop(item.id) else { return false }
            onDrop(item.id, payload.trackIds)
            return true
        }

        func setDropTarget(_ rowIndex: Int) {
            guard rowIndex != dropTargetRow else { return }
            let old = dropTargetRow
            dropTargetRow = rowIndex
            if old >= 0 { refreshRow(at: old) }
            if rowIndex >= 0 { refreshRow(at: rowIndex) }
        }

        func clearDropTarget() {
            guard dropTargetRow >= 0 else { return }
            let old = dropTargetRow
            dropTargetRow = -1
            refreshRow(at: old)
        }

        private func configure(cell: LibraryListRowCellView, with item: LibraryListRowItem, tableRow: Int) {
            let rowW = max(60, parent.initialWidth)
            cell.configure(
                item: item,
                isSelected: parent.selectedId == item.id,
                isHovered: !isLiveScrolling && hoveredRow == tableRow,
                isDropTarget: dropTargetRow == tableRow,
                isCompact: parent.isCompact,
                isCircular: parent.isCircular,
                placeholderGlyph: parent.placeholderGlyph,
                columnWidth: rowW,
                scale: parent.uiScale,
                isDark: isDark,
                accentColor: accentNSColor,
            )
        }

        func reconfigureVisibleRows() {
            guard let tableView else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            for rowIdx in visible.location ..< (visible.location + visible.length) {
                guard rowIdx >= 0, rowIdx < parent.items.count,
                      let cell = tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) as? LibraryListRowCellView
                else { continue }
                configure(cell: cell, with: parent.items[rowIdx], tableRow: rowIdx)
            }
        }

        func refreshRow(withId id: String?) {
            guard let id, let idx = parent.items.firstIndex(where: { $0.id == id }) else { return }
            refreshRow(at: idx)
        }

        private func refreshRow(at rowIdx: Int) {
            guard let tableView,
                  rowIdx >= 0,
                  rowIdx < parent.items.count,
                  let cell = tableView.view(atColumn: 0, row: rowIdx, makeIfNecessary: false) as? LibraryListRowCellView
            else { return }
            configure(cell: cell, with: parent.items[rowIdx], tableRow: rowIdx)
        }

        // MARK: - Selection & Hover

        @objc func handleSingleClick() {
            guard let tableView else { return }
            let rowIdx = tableView.clickedRow
            guard rowIdx >= 0, rowIdx < parent.items.count else { return }
            parent.onSelect(parent.items[rowIdx].id)
        }

        func updateHover(rowIndex: Int) {
            guard !isLiveScrolling, let tableView else {
                clearHover()
                return
            }
            let validRow = (rowIndex >= 0 && rowIndex < tableView.numberOfRows) ? rowIndex : -1
            guard validRow != hoveredRow else { return }
            let oldRow = hoveredRow
            hoveredRow = validRow
            if oldRow >= 0 {
                refreshRow(at: oldRow)
            }
            if validRow >= 0 {
                refreshRow(at: validRow)
            }
        }

        func clearHover() {
            guard hoveredRow >= 0 else { return }
            let oldRow = hoveredRow
            hoveredRow = -1
            refreshRow(at: oldRow)
        }
    }
}

// MARK: - Bare NSTableView Subclass

final class LibraryNSTableView: NSTableView {
    weak var coordinator: AppKitLibraryListRepresentable.Coordinator?
    var onScrollViewAttached: ((NSScrollView) -> Void)?
    var explicitWidth: CGFloat = 0
    private var trackingArea: NSTrackingArea?

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }

    override func layout() {
        super.layout()
        let desiredW: CGFloat = explicitWidth > 10
            ? explicitWidth
            : (enclosingScrollView?.contentSize.width ?? bounds.width)
        if desiredW > 10, abs(bounds.width - desiredW) > 0.5 {
            super.setFrameSize(NSSize(width: desiredW, height: bounds.height))
        }
        if let col = tableColumns.first, desiredW > 10, abs(col.width - desiredW) > 0.5 {
            col.width = desiredW
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let clampedW: CGFloat = explicitWidth > 10
            ? explicitWidth
            : ((enclosingScrollView?.contentSize.width).flatMap { $0 > 10 ? $0 : nil } ?? newSize.width)
        let resolvedSize = NSSize(width: clampedW, height: newSize.height)
        super.setFrameSize(resolvedSize)
        if let col = tableColumns.first, resolvedSize.width > 20, abs(col.width - resolvedSize.width) > 0.5 {
            col.width = resolvedSize.width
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
        coordinator?.updateHover(rowIndex: row(at: local))
    }

    override func mouseExited(with _: NSEvent) {
        coordinator?.clearHover()
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        coordinator?.clearDropTarget()
        if NSTableView.instancesRespond(to: #selector(NSDraggingDestination.draggingExited(_:))) {
            super.draggingExited(sender)
        }
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        coordinator?.clearDropTarget()
        if NSTableView.instancesRespond(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
            super.draggingEnded(sender)
        }
    }
}

// MARK: - Reusable Row Cell View

final class LibraryListRowCellView: NSTableCellView {
    private let pillView = FlippedView()
    private let artContainer = NSView()
    private let artView = NSView()
    private let selectionRingView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    private var isCompact = false
    private var isCircular = false
    private var isSelected = false
    private var hasSubtitle = false
    private var uiScale: CGFloat = 1.0
    private var explicitColumnWidth: CGFloat = 0
    private var configuredItemId: String?
    private var lastHoverState = false
    private var lastSelectedState = false
    private var lastDropTargetState = false
    private var lastCompactState: Bool?
    private var lastPillFrame: NSRect = .zero
    private var currentArtworkKey: String?
    private var artworkTask: Task<Void, Never>?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        pillView.wantsLayer = true
        pillView.layer?.cornerRadius = 10
        pillView.layer?.cornerCurve = .continuous
        addSubview(pillView)

        artContainer.wantsLayer = true
        artContainer.layer?.backgroundColor = NSColor.clear.cgColor
        artContainer.layer?.masksToBounds = false
        pillView.addSubview(artContainer)

        artView.wantsLayer = true
        artView.layer?.masksToBounds = true
        artView.layer?.contentsGravity = .resizeAspectFill
        artContainer.addSubview(artView)

        selectionRingView.wantsLayer = true
        selectionRingView.layer?.borderWidth = 2
        selectionRingView.layer?.backgroundColor = NSColor.clear.cgColor
        artContainer.addSubview(selectionRingView)

        configureLabel(titleLabel)
        pillView.addSubview(titleLabel)

        configureLabel(subtitleLabel)
        pillView.addSubview(subtitleLabel)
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
        artContainer.layer?.removeAllAnimations()
        artContainer.layer?.transform = CATransform3DIdentity
        artView.layer?.removeAllAnimations()
        artView.layer?.contents = nil
        selectionRingView.layer?.removeAllAnimations()
        CATransaction.commit()
        configuredItemId = nil
        lastHoverState = false
        lastSelectedState = false
        lastCompactState = nil
        isSelected = false
        artworkTask?.cancel()
        artworkTask = nil
        currentArtworkKey = nil
    }

    func configure(
        item: LibraryListRowItem,
        isSelected: Bool,
        isHovered: Bool,
        isDropTarget: Bool = false,
        isCompact: Bool,
        isCircular: Bool,
        placeholderGlyph: String,
        columnWidth: CGFloat = 0,
        scale s: CGFloat,
        isDark: Bool,
        accentColor: NSColor,
    ) {
        let _ = PerfProbe.recordRender("AppKitLibraryRow")
        let widthChanged = columnWidth > 10 && abs(explicitColumnWidth - columnWidth) > 0.5
        if columnWidth > 10 {
            explicitColumnWidth = columnWidth
        }
        let sameRow = (configuredItemId == item.id) && (lastCompactState == isCompact)
        configuredItemId = item.id
        if lastCompactState != isCompact || widthChanged {
            lastCompactState = isCompact
            lastPillFrame = .zero
            needsLayout = true
        }
        self.isCompact = isCompact
        self.isCircular = isCircular
        self.isSelected = isSelected
        self.uiScale = s

        let hoverChanged = sameRow && (lastHoverState != isHovered)
        let selectionChanged = sameRow && (lastSelectedState != isSelected)
        let dropChanged = sameRow && (lastDropTargetState != isDropTarget)
        lastHoverState = isHovered
        lastSelectedState = isSelected
        lastDropTargetState = isDropTarget

        // Colors normalized to sRGB so CoreAnimation interpolates cleanly without color-space snapping.
        let clearTint = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.0)
        let bgRaw: NSColor = if isDropTarget {
            accentColor.withAlphaComponent(0.26)
        } else if isSelected {
            accentColor.withAlphaComponent(isHovered ? (isCompact ? 0.24 : 0.22) : 0.16)
        } else if isHovered {
            (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isCompact ? 0.10 : 0.075)
        } else {
            clearTint
        }
        let bg = (bgRaw.usingColorSpace(.sRGB) ?? bgRaw).cgColor
        let dropBorderWidth: CGFloat = isDropTarget ? 1.5 : 0
        let dropBorderCG = (accentColor.withAlphaComponent(isDropTarget ? 0.85 : 0.0).usingColorSpace(.sRGB) ?? accentColor).cgColor

        let ringRaw = isSelected && isCompact ? accentColor : accentColor.withAlphaComponent(0.0)
        let ringColor = (ringRaw.usingColorSpace(.sRGB) ?? ringRaw).cgColor

        let pillScale: CGFloat = (!isCompact && (isHovered || isDropTarget)) ? 1.016 : 1.0
        let pillOffsetX: CGFloat = (!isCompact && isHovered && !isDropTarget) ? 3.0 : 0.0
        let artScale: CGFloat = (isCompact && (isHovered || isDropTarget)) ? 1.06 : 1.0

        if hoverChanged || selectionChanged || dropChanged {
            let colorDuration: CFTimeInterval = (selectionChanged || dropChanged) && !hoverChanged ? 0.16 : 0.18
            animateLayerColor(pillView.layer, keyPath: "backgroundColor", to: bg, duration: colorDuration)
            animateLayerColor(pillView.layer, keyPath: "borderColor", to: dropBorderCG, duration: colorDuration)
            if let layer = pillView.layer {
                let anim = CABasicAnimation(keyPath: "borderWidth")
                anim.fromValue = layer.presentation()?.borderWidth ?? layer.borderWidth
                anim.toValue = dropBorderWidth
                anim.duration = colorDuration
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.borderWidth = dropBorderWidth
                CATransaction.commit()
                layer.add(anim, forKey: "anim_borderWidth")
            }
            if isCompact {
                animateLayerColor(selectionRingView.layer, keyPath: "borderColor", to: ringColor, duration: colorDuration)
            }
            if hoverChanged || dropChanged {
                if isCompact {
                    animateCenteredScale(artContainer.layer, to: artScale, offsetX: 0, stiffness: MotionTokens.hoverSpec.stiffness, damping: MotionTokens.hoverSpec.damping)
                } else {
                    animateCenteredScale(pillView.layer, to: pillScale, offsetX: pillOffsetX, stiffness: MotionTokens.hoverSpec.stiffness, damping: MotionTokens.hoverSpec.damping)
                }
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pillView.layer?.removeAnimation(forKey: "anim_backgroundColor")
            selectionRingView.layer?.removeAnimation(forKey: "anim_borderColor")
            pillView.layer?.backgroundColor = bg
            pillView.layer?.borderWidth = dropBorderWidth
            pillView.layer?.borderColor = dropBorderCG
            selectionRingView.layer?.borderColor = ringColor
            if !sameRow {
                pillView.layer?.removeAnimation(forKey: "hoverScale")
                artContainer.layer?.removeAnimation(forKey: "hoverScale")
                pillView.layer?.transform = centeredScaleTransform(for: pillView.layer, scale: pillScale, offsetX: pillOffsetX)
                artContainer.layer?.transform = centeredScaleTransform(for: artContainer.layer, scale: artScale, offsetX: 0)
            }
            CATransaction.commit()
        }

        let artSide = AppKitLibraryListMetrics.artworkSize(scale: s)
        let cornerCurve: CALayerCornerCurve = isCircular ? .circular : .continuous
        let artInset: CGFloat = (isCompact && isSelected) ? 1.0 : 0.0
        let ringCornerRadius: CGFloat = isCircular ? artSide * 0.5 : 4
        let artCornerRadius: CGFloat = isCircular ? max(0, (artSide - artInset * 2) * 0.5) : max(0, 4 - artInset)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artView.layer?.cornerCurve = cornerCurve
        artView.layer?.cornerRadius = artCornerRadius
        selectionRingView.isHidden = !isCompact
        selectionRingView.layer?.cornerCurve = cornerCurve
        selectionRingView.layer?.cornerRadius = ringCornerRadius
        CATransaction.commit()

        titleLabel.isHidden = isCompact
        subtitleLabel.isHidden = isCompact
        toolTip = isCompact ? item.name : nil
        setAccessibilityLabel(item.name)

        if !isCompact {
            titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: isSelected ? .semibold : .medium)
            titleLabel.textColor = .labelColor
            LowercaseUI.setText(titleLabel, item.name)

            if let sub = item.subtitle, !sub.isEmpty {
                hasSubtitle = true
                subtitleLabel.isHidden = false
                subtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
                subtitleLabel.textColor = .secondaryLabelColor
                LowercaseUI.setText(subtitleLabel, sub)
            } else {
                hasSubtitle = false
                subtitleLabel.isHidden = true
            }
        } else {
            hasSubtitle = false
        }

        // Artwork (shared AppKitArtworkCache: sync hit = instant, async load = 0.16s fade-in)
        let backingScale = window?.backingScaleFactor ?? 2.0
        let targetPx = max(64, min(256, Int((artSide * backingScale).rounded(.up))))
        let url = item.images.url(for: artSide, scale: backingScale)
        let key = url.map { "\($0.absoluteString)#\(targetPx)" }
        if currentArtworkKey != key {
            artworkTask?.cancel()
            artworkTask = nil
            currentArtworkKey = key
            if let url {
                if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: targetPx) {
                    setArtworkImage(cached, backingScale: backingScale, animated: false)
                } else {
                    let placeholder = AppKitArtworkCache.placeholder(
                        size: artSide,
                        cornerRadius: 4,
                        isDark: isDark,
                        symbolName: placeholderGlyph,
                        circular: isCircular,
                    )
                    setArtworkImage(placeholder, backingScale: backingScale, animated: false)
                    artworkTask = Task { [weak self] in
                        let loaded = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: targetPx)
                        guard !Task.isCancelled, let self, self.currentArtworkKey == key, let loaded else { return }
                        self.setArtworkImage(loaded, backingScale: self.window?.backingScaleFactor ?? backingScale, animated: true)
                    }
                }
            } else {
                let placeholder = AppKitArtworkCache.placeholder(
                    size: artSide,
                    cornerRadius: 4,
                    isDark: isDark,
                    symbolName: placeholderGlyph,
                    circular: isCircular,
                )
                setArtworkImage(placeholder, backingScale: backingScale, animated: false)
            }
        }

        if bounds.width > 10, bounds.height > 10 {
            layout()
            needsLayout = false
        } else {
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 10, bounds.height > 10 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let outerX: CGFloat = isCompact ? 6 : 8
        let gapY: CGFloat = AppKitLibraryListMetrics.rowSpacing(isCompact: isCompact)
        let effectiveRowW: CGFloat = explicitColumnWidth > 10 ? explicitColumnWidth : bounds.width
        let pillW = max(40, effectiveRowW - outerX * 2)
        let pillH = max(24, bounds.height - gapY)
        let targetPillFrame = NSRect(x: outerX, y: gapY * 0.5, width: pillW, height: pillH)

        if lastPillFrame != targetPillFrame {
            // Assigning frame while a CALayer transform is active corrupts bounds in AppKit.
            let savedTransform = pillView.layer?.transform ?? CATransform3DIdentity
            let hasTransform = !CATransform3DIsIdentity(savedTransform)
            if hasTransform {
                pillView.layer?.transform = CATransform3DIdentity
            }
            pillView.frame = targetPillFrame
            lastPillFrame = targetPillFrame
            if hasTransform {
                pillView.layer?.transform = savedTransform
            }
        }

        let artSide = AppKitLibraryListMetrics.artworkSize(scale: uiScale)
        if isCompact {
            let savedArtTransform = artContainer.layer?.transform ?? CATransform3DIdentity
            let hasArtTransform = !CATransform3DIsIdentity(savedArtTransform)
            if hasArtTransform {
                artContainer.layer?.transform = CATransform3DIdentity
            }
            artContainer.frame = NSRect(
                x: (pillW - artSide) * 0.5,
                y: (pillH - artSide) * 0.5,
                width: artSide,
                height: artSide,
            )
            // Inset artwork strictly inside the 2pt selection border so anti-aliased edge pixels never bleed outside.
            let artInset: CGFloat = isSelected ? 1.0 : 0.0
            artView.frame = artContainer.bounds.insetBy(dx: artInset, dy: artInset)
            selectionRingView.frame = artContainer.bounds
            if hasArtTransform {
                artContainer.layer?.transform = savedArtTransform
            }
        } else {
            let padX: CGFloat = 10
            artContainer.frame = NSRect(x: padX, y: (pillH - artSide) * 0.5, width: artSide, height: artSide)
            artView.frame = artContainer.bounds
            selectionRingView.frame = artContainer.bounds
            let textX = padX + artSide + 11
            let textW = max(20, pillW - textX - padX)
            let titleH = max(16, ceil(titleLabel.font?.boundingRectForFont.height ?? 17))
            if hasSubtitle {
                let subH = max(14, ceil(subtitleLabel.font?.boundingRectForFont.height ?? 15))
                let gap: CGFloat = 2.5
                let blockH = titleH + gap + subH
                let textY = (pillH - blockH) * 0.5
                titleLabel.frame = NSRect(x: textX, y: textY, width: textW, height: titleH)
                subtitleLabel.frame = NSRect(x: textX, y: textY + titleH + gap, width: textW, height: subH)
            } else {
                titleLabel.frame = NSRect(x: textX, y: (pillH - titleH) * 0.5, width: textW, height: titleH)
            }
        }
    }

    private func setArtworkImage(_ image: NSImage, backingScale: CGFloat, animated: Bool) {
        guard let layer = artView.layer else { return }
        if !animated {
            layer.removeAnimation(forKey: "artFade")
        } else {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "artFade")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsScale = backingScale
        layer.contentsGravity = .resizeAspectFill
        layer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? image
        CATransaction.commit()
    }

    private func configureLabel(_ label: NSTextField) {
        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.drawsBackground = false
        label.usesSingleLineMode = true
        label.lineBreakMode = .byTruncatingTail
        label.alignment = .left
        label.cell?.truncatesLastVisibleLine = true
    }

    private func centeredScaleTransform(for layer: CALayer?, scale: CGFloat, offsetX: CGFloat) -> CATransform3D {
        guard let layer else { return CATransform3DIdentity }
        let cx = layer.bounds.width * 0.5
        let cy = layer.bounds.height * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx + offsetX, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    private func animateLayerColor(
        _ layer: CALayer?,
        keyPath: String,
        to target: CGColor,
        duration: CFTimeInterval,
    ) {
        guard let layer else { return }
        let rawCurrent = layer.presentation()?.value(forKey: keyPath) ?? layer.value(forKey: keyPath)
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
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(target, forKey: keyPath)
        CATransaction.commit()
        layer.add(anim, forKey: key)
    }

    private func animateCenteredScale(
        _ layer: CALayer?,
        to scale: CGFloat,
        offsetX: CGFloat,
        stiffness: CGFloat,
        damping: CGFloat,
    ) {
        guard let layer else { return }
        let target = centeredScaleTransform(for: layer, scale: scale, offsetX: offsetX)
        let current = layer.presentation()?.transform ?? layer.transform
        layer.removeAnimation(forKey: "hoverScale")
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
    }
}
