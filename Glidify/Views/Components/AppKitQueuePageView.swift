//
//  AppKitQueuePageView.swift
//  Glidify
//
//  Pure-AppKit Queue page hosted inside AppKitFavoritesMatchedScrollHost,
//  eliminating SwiftUI QueueListView/TrackTable cold-mount spikes during tab switches.
//

import AppKit
import Observation
import QuartzCore
import SwiftUI

@MainActor
final class AppKitQueuePageView: NSView, AppKitScrollHostedPage {
    private let session: LoggedInSession
    private let player: PlayerModel
    private let playbackViewModel: PlaybackViewModel
    private let navigationCoordinator: NavigationCoordinator

    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let contextPrefixLabel = NSTextField(labelWithString: "")
    private let contextButton = NSButton()
    private let contextLabel = NSTextField(labelWithString: "")
    private let contextSuffixLabel = NSTextField(labelWithString: "")
    private let deviceIcon = NSImageView()
    private let deviceLabel = NSTextField(labelWithString: "")
    private let columnHeaderView = AppKitTrackColumnHeaderBar()
    private let tableDivider = NSView()
    private let tableView = TrackNSTableView()
    private let emptyIcon = NSImageView()
    private let emptyTitle = NSTextField(labelWithString: "")
    private let emptyDetail = NSTextField(wrappingLabelWithString: "")
    private weak var observedScrollView: NSScrollView?
    private var lastReportedHeight: CGFloat = 0
    private var isInLayoutPass = false
    var onHeightInvalidated: (() -> Void)?

    private var tableCoordinator: AppKitTrackTableRepresentable.Coordinator?
    private var rows: [TrackTableRow] = []
    private var plays: [PlaybackViewModel.QueueRow] = []
    private var currentRowId: String?
    private var contextRoute: Route?
    private var rowsRevision = 0
    private var swapFadeToken: UInt64 = 0
    private var hasMeta = false
    private var hasDevice = false
    private var hasContext = false
    private var isObserving = false
    private var needsRefreshWhenVisible = false
    private var observationGeneration: UInt64 = 0
    private var scrollCurrentObserver: NSObjectProtocol?
    private var uiScale: CGFloat = 1.0
    private var reorderAnimationUntil: CFTimeInterval = 0
    private var needsRefreshAfterReorder = false
    private var lastActiveDeviceId: String?
    private var pendingDeviceCrossfadeUntil: CFTimeInterval = 0
    private var lastDeviceText: String = ""
    private var lastMetaText: String = ""
    private var lastHasDevice = false
    private var lastColumnHeaderMinY: CGFloat?
    private var needsInitialScrollToCurrent = true
    private var lastUserClickedTrackId: String?
    private var lastUserClickedAt: CFTimeInterval = 0

    var onNewPlaylist: ((String) -> Void)?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var fittingSize: NSSize { bounds.size }

    init(
        session: LoggedInSession,
        player: PlayerModel,
        playbackViewModel: PlaybackViewModel,
        navigationCoordinator: NavigationCoordinator,
    ) {
        self.session = session
        self.player = player
        self.playbackViewModel = playbackViewModel
        self.navigationCoordinator = navigationCoordinator
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        configureAppKitTrackTableView(tableView)
        for l in [titleLabel, metaLabel, contextPrefixLabel, contextLabel, contextSuffixLabel, deviceLabel, emptyTitle, emptyDetail] {
            l.isEditable = false
            l.isSelectable = false
            l.isBezeled = false
            l.drawsBackground = false
            addSubview(l)
        }
        titleLabel.stringValue = String(localized: "queue.title")
        titleLabel.textColor = .labelColor
        metaLabel.textColor = .secondaryLabelColor
        contextPrefixLabel.textColor = .secondaryLabelColor
        contextLabel.textColor = .secondaryLabelColor
        contextSuffixLabel.textColor = .secondaryLabelColor
        deviceLabel.textColor = .secondaryLabelColor

        contextButton.isBordered = false
        contextButton.alignment = .left
        contextButton.refusesFirstResponder = true
        contextButton.target = self
        contextButton.action = #selector(handleContextClick)
        addSubview(contextButton)

        deviceIcon.contentTintColor = .secondaryLabelColor
        deviceIcon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(deviceIcon)

        addSubview(columnHeaderView)
        addSubview(tableDivider)
        addSubview(tableView)

        emptyIcon.image = NSImage(systemSymbolName: "list.bullet", accessibilityDescription: nil)
        emptyIcon.contentTintColor = .secondaryLabelColor
        emptyIcon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(emptyIcon)

        emptyTitle.stringValue = String(localized: "empty.queue_empty")
        emptyTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        emptyTitle.textColor = .labelColor
        emptyTitle.alignment = .center

        emptyDetail.stringValue = String(localized: "empty.queue_empty.description")
        emptyDetail.font = .systemFont(ofSize: 13)
        emptyDetail.textColor = .secondaryLabelColor
        emptyDetail.alignment = .center
        emptyDetail.maximumNumberOfLines = 3

        let dummyRep = makeRepresentable(rows: [], rowsRevision: 0)
        let coord = AppKitTrackTableRepresentable.Coordinator(parent: dummyRep)
        coord.tableView = tableView
        tableCoordinator = coord
        tableView.delegate = coord
        tableView.dataSource = coord
        tableView.target = coord
        tableView.action = #selector(AppKitTrackTableRepresentable.Coordinator.handleSingleClick)
        tableView.doubleAction = #selector(AppKitTrackTableRepresentable.Coordinator.handleDoubleClick)
        tableView.coordinator = coord
        tableView.registerForDraggedTypes([.glidifyTracks, .string])
        tableView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        updateColors()
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            needsInitialScrollToCurrent = true
            startObservingIfNeeded()
            syncEnclosingScrollViewIfNeeded()
            refresh(forceReload: false)
        } else {
            stopObserving()
        }
    }

    func syncEnclosingScrollViewIfNeeded() {
        guard let enc = enclosingScrollView, enc !== observedScrollView else { return }
        observedScrollView = enc
        tableCoordinator?.attachScrollObservers(to: enc)
    }

    func setPageScale(_ uiScale: CGFloat) {
        guard abs(self.uiScale - uiScale) > 0.001 else { return }
        self.uiScale = uiScale
        needsLayout = true
        refresh(forceReload: false)
    }

    func setInsets(barHeight _: CGFloat, dockClearance _: CGFloat, uiScale: CGFloat) {
        setPageScale(uiScale)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        refresh(forceReload: false)
    }

    func scrollToCurrentTrack(animated: Bool = true) {
        guard let currentRowId,
              let idx = rows.firstIndex(where: { $0.id == currentRowId }),
              let scrollView = enclosingScrollView,
              let documentView = scrollView.documentView
        else { return }

        let clipView = scrollView.contentView
        let rowRectInDoc = tableView.convert(tableView.rect(ofRow: idx), to: documentView)
        let insets = scrollView.contentInsets
        let visibleHeight = max(1, clipView.bounds.height - insets.top - insets.bottom)
        let desiredY = rowRectInDoc.midY - visibleHeight * 0.38 - insets.top
        let minY = -insets.top
        let maxY = max(minY, documentView.bounds.height + insets.bottom - clipView.bounds.height)
        let targetOrigin = NSPoint(x: clipView.bounds.origin.x, y: min(max(desiredY, minY), maxY))

        if abs(clipView.bounds.origin.y - targetOrigin.y) < 1.0 {
            return
        }
        if !animated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clipView.setBoundsOrigin(targetOrigin)
            scrollView.reflectScrolledClipView(clipView)
            CATransaction.commit()
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.42
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            ctx.allowsImplicitAnimation = true
            clipView.animator().setBoundsOrigin(targetOrigin)
        } completionHandler: { [weak scrollView, weak clipView] in
            MainActor.assumeIsolated {
                guard let scrollView, let clipView else { return }
                scrollView.reflectScrolledClipView(clipView)
            }
        }
    }

    private func scrollToCurrentTrackOnOpenIfNeeded() {
        guard needsInitialScrollToCurrent,
              currentRowId != nil,
              rows.contains(where: { $0.id == currentRowId })
        else { return }
        needsInitialScrollToCurrent = false
        // Snap immediately to the playing row once layout/document height settle.
        scrollToCurrentTrack(animated: false)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, !self.isEffectivelyHidden else { return }
            self.scrollToCurrentTrack(animated: false)
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 20 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        _ = layoutDocumentForWidth(bounds.width)
        CATransaction.commit()
    }

    func layoutDocumentForWidth(_ W: CGFloat) -> CGFloat {
        isInLayoutPass = true
        defer { isInLayoutPass = false }
        let s = uiScale
        let padX = 28 * s
        let maxW = max(80, W - padX * 2)
        var y = 16 * s

        titleLabel.font = .systemFont(ofSize: (26 * s).rounded(), weight: .bold)
        let titleH = ceil(titleLabel.font?.boundingRectForFont.height ?? 30)
        let tf = NSRect(x: padX, y: y, width: maxW, height: titleH)
        if titleLabel.frame != tf { titleLabel.frame = tf }
        y += titleH + 4 * s

        if hasMeta {
            metaLabel.isHidden = false
            let mh = ceil(metaLabel.font?.boundingRectForFont.height ?? 16)
            let mf = NSRect(x: padX, y: y, width: maxW, height: mh)
            if metaLabel.frame != mf { metaLabel.frame = mf }
            y += mh + 4 * s
        } else {
            metaLabel.isHidden = true
        }

        if hasDevice {
            let lineH = ceil(contextPrefixLabel.font?.boundingRectForFont.height ?? 16)
            var x = padX
            contextPrefixLabel.isHidden = false
            let prefW = ceil(contextPrefixLabel.fittingSize.width)
            let pf = NSRect(x: x, y: y, width: prefW, height: lineH)
            if contextPrefixLabel.frame != pf { contextPrefixLabel.frame = pf }
            x += prefW + 4 * s

            if hasContext {
                if contextRoute != nil {
                    contextButton.isHidden = false
                    contextLabel.isHidden = true
                    let cw = min(maxW * 0.45, ceil(contextButton.fittingSize.width))
                    let cf = NSRect(x: x, y: y, width: cw, height: lineH)
                    if contextButton.frame != cf { contextButton.frame = cf }
                    x += cw + 4 * s
                } else {
                    contextButton.isHidden = true
                    contextLabel.isHidden = false
                    let cw = min(maxW * 0.45, ceil(contextLabel.fittingSize.width))
                    let cf = NSRect(x: x, y: y, width: cw, height: lineH)
                    if contextLabel.frame != cf { contextLabel.frame = cf }
                    x += cw + 4 * s
                }
                contextSuffixLabel.isHidden = false
                let sufW = ceil(contextSuffixLabel.fittingSize.width)
                let sf = NSRect(x: x, y: y, width: sufW, height: lineH)
                if contextSuffixLabel.frame != sf { contextSuffixLabel.frame = sf }
                x += sufW + 4 * s
            } else {
                contextButton.isHidden = true
                contextLabel.isHidden = true
                contextSuffixLabel.isHidden = true
            }

            deviceIcon.isHidden = false
            let iconSide: CGFloat = 14 * s
            let dif = NSRect(x: x, y: y + (lineH - iconSide) * 0.5, width: iconSide, height: iconSide)
            if deviceIcon.frame != dif { deviceIcon.frame = dif }
            x += iconSide + 4 * s

            deviceLabel.isHidden = false
            let df = NSRect(x: x, y: y, width: max(20, W - padX - x), height: lineH)
            if deviceLabel.frame != df { deviceLabel.frame = df }
            y += lineH + 14 * s
        } else {
            contextPrefixLabel.isHidden = true
            contextButton.isHidden = true
            contextLabel.isHidden = true
            contextSuffixLabel.isHidden = true
            deviceIcon.isHidden = true
            deviceLabel.isHidden = true
            y += 10 * s
        }

        if rows.isEmpty {
            columnHeaderView.isHidden = true
            tableDivider.isHidden = true
            tableView.isHidden = true
            emptyIcon.isHidden = false
            emptyTitle.isHidden = false
            emptyDetail.isHidden = false

            let viewH = max(380, enclosingScrollView?.contentSize.height ?? 500)
            let centerY = max(y + 90, viewH * 0.45)
            let eif = NSRect(x: (W - 40) * 0.5, y: centerY - 58, width: 40, height: 40)
            if emptyIcon.frame != eif { emptyIcon.frame = eif }
            let etf = NSRect(x: padX, y: centerY - 4, width: maxW, height: 22)
            if emptyTitle.frame != etf { emptyTitle.frame = etf }
            emptyDetail.preferredMaxLayoutWidth = min(380, maxW)
            let df = emptyDetail.sizeThatFits(NSSize(width: emptyDetail.preferredMaxLayoutWidth, height: 80))
            let edf = NSRect(x: (W - emptyDetail.preferredMaxLayoutWidth) * 0.5, y: centerY + 24, width: emptyDetail.preferredMaxLayoutWidth, height: ceil(df.height))
            if emptyDetail.frame != edf { emptyDetail.frame = edf }
            return viewH
        }

        emptyIcon.isHidden = true
        emptyTitle.isHidden = true
        emptyDetail.isHidden = true
        columnHeaderView.isHidden = false
        tableDivider.isHidden = false
        tableView.isHidden = false

        let colHeaderH = (28 * s).rounded()
        let hairline = 1.0 / max(1.0, window?.backingScaleFactor ?? 2.0)
        let rowStride = (48 * s).rounded() + 2
        let tableH = CGFloat(rows.count) * rowStride

        let prevHeaderY = lastColumnHeaderMinY
        let deviceRowVisibilityChanged = (prevHeaderY != nil && lastHasDevice != hasDevice)
        let shouldAnimateDeviceRow = deviceRowVisibilityChanged && !isEffectivelyHidden && window != nil
        lastHasDevice = hasDevice
        lastColumnHeaderMinY = y

        let chFrame = NSRect(x: 0, y: y, width: W, height: colHeaderH)
        if columnHeaderView.frame != chFrame { columnHeaderView.frame = chFrame }
        y += colHeaderH
        let tdFrame = NSRect(x: 0, y: y, width: W, height: hairline)
        if tableDivider.frame != tdFrame { tableDivider.frame = tdFrame }
        y += hairline + 8
        let tableFrame = NSRect(x: 0, y: y, width: W, height: tableH)
        if tableView.frame != tableFrame { tableView.frame = tableFrame }

        if shouldAnimateDeviceRow, let prevHeaderY {
            let deltaY = prevHeaderY - chFrame.minY
            if abs(deltaY) > 0.5 {
                let shiftViews: [NSView] = [columnHeaderView, tableDivider, tableView]
                for view in shiftViews {
                    view.wantsLayer = true
                    guard let layer = view.layer else { continue }
                    let slide = CASpringAnimation(keyPath: "transform.translation.y")
                    slide.fromValue = deltaY
                    slide.toValue = 0
                    slide.mass = 0.86
                    slide.stiffness = 340
                    slide.damping = 30
                    slide.duration = slide.settlingDuration
                    layer.add(slide, forKey: "queueDeviceRowShift")
                }
            }
            if hasDevice {
                let deviceViews: [NSView] = [contextPrefixLabel, contextButton, contextLabel, contextSuffixLabel, deviceIcon, deviceLabel]
                for view in deviceViews where !view.isHidden {
                    view.wantsLayer = true
                    guard let layer = view.layer else { continue }
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 0.0
                    fade.toValue = 1.0
                    fade.duration = 0.24
                    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    layer.add(fade, forKey: "queueDeviceRowFade")

                    let rise = CABasicAnimation(keyPath: "transform.translation.y")
                    rise.fromValue = -6.0
                    rise.toValue = 0.0
                    rise.duration = 0.26
                    rise.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    layer.add(rise, forKey: "queueDeviceRowRise")
                }
            }
        }
        return y + tableH + 32
    }

    private func notifyHeightIfNeeded(_ height: CGFloat) {
        guard !isInLayoutPass, abs(height - lastReportedHeight) > 0.5 else { return }
        lastReportedHeight = height
        onHeightInvalidated?()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        tableDivider.wantsLayer = true
        tableDivider.layer?.backgroundColor = (isDark ? NSColor.white : NSColor.black)
            .withAlphaComponent(isDark ? 0.10 : 0.08)
            .cgColor
    }

    private func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observationGeneration &+= 1
        let gen = observationGeneration

        scrollCurrentObserver = NotificationCenter.default.addObserver(
            forName: .scrollToCurrentTrack,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHidden else { return }
                self.scrollToCurrentTrack()
            }
        }
        observeNext(generation: gen)
    }

    private func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
        if let scrollCurrentObserver {
            NotificationCenter.default.removeObserver(scrollCurrentObserver)
            self.scrollCurrentObserver = nil
        }
    }

    func flushPendingRefreshIfNeeded() {
        needsInitialScrollToCurrent = true
        if needsRefreshWhenVisible {
            needsRefreshWhenVisible = false
            refresh(forceReload: false)
        } else {
            scrollToCurrentTrackOnOpenIfNeeded()
        }
    }

    private func observeNext(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            let q = self.player.queueEntries
            _ = q.previousTracks.count
            _ = q.currentTrack?.trackId
            _ = q.currentTrack?.uid
            _ = q.nextTracks.count
            _ = q.length
            _ = self.player.queue?.queueRevision
            _ = self.player.queue?.nextTracks
            _ = self.player.queue?.context
            _ = self.player.queue?.contextName
            _ = self.player.activeDeviceId
            _ = self.player.activeDevice?.id
            _ = self.player.activeDevice?.name
            _ = self.player.activeDevice?.type
            _ = self.session.store.tracks.count
            _ = self.session.store.favoriteTrackIds
            _ = self.playbackViewModel.currentTrackUri
            _ = self.playbackViewModel.isPlaying
            _ = SessionSnapshotStore.shared.restoredQueuePreview
            _ = AccentColorState.shared.option
            _ = UIScaleState.shared.scale
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                if self.isEffectivelyHidden {
                    self.needsRefreshWhenVisible = true
                    self.observeNext(generation: generation)
                    return
                }
                if CACurrentMediaTime() < self.reorderAnimationUntil {
                    self.needsRefreshAfterReorder = true
                    self.observeNext(generation: generation)
                    return
                }
                self.refresh(forceReload: false)
                self.observeNext(generation: generation)
            }
        }
    }

    private func buildQueueRows() -> (rows: [TrackTableRow], plays: [PlaybackViewModel.QueueRow], currentRowId: String?) {
        let queue = player.queueEntries
        let tracks = session.store.tracks
        var builtRows: [TrackTableRow] = []
        var builtPlays: [PlaybackViewModel.QueueRow] = []
        var curRowId: String?
        var usedIds: Set<String> = []

        func tag(for provider: TrackProvider) -> String? {
            switch provider {
            case .queue: "Q"
            case .context: "C"
            case .autoplay: "A"
            case .unavailable: nil
            }
        }

        func append(_ entry: QueueEntry, _ track: Track, _ play: PlaybackViewModel.QueueRow) {
            var id: String = switch play {
            case let .previous(index, _): entry.uid ?? "p\(index)"
            case .current: entry.uid ?? "current"
            case let .next(index, _, _): entry.uid ?? "n\(index)"
            }
            if !usedIds.insert(id).inserted {
                id += "#\(builtRows.count)"
                usedIds.insert(id)
            }
            if case .current = play { curRowId = id }
            let isPast: Bool = if case .previous = play { true } else { false }
            builtRows.append(TrackTableRow(
                id: id,
                number: builtRows.count + 1,
                track: track,
                isDimmed: isPast || entry.provider == .unavailable,
                tag: tag(for: entry.provider),
            ))
            builtPlays.append(play)
        }

        for (index, entry) in queue.previousTracks.enumerated() {
            if let track = tracks[entry.trackId] {
                append(entry, track, .previous(index: index, trackUri: track.uri))
            }
        }
        if let entry = queue.currentTrack, let track = tracks[entry.trackId] {
            append(entry, track, .current)
        }
        for next in queue.nextRows(in: tracks) {
            append(next.entry, next.track, next.row)
        }
        if builtRows.isEmpty, player.queue == nil, let preview = SessionSnapshotStore.shared.restoredQueuePreview {
            for (idx, id) in preview.previousTrackIds.enumerated() {
                if let track = tracks[id] {
                    builtRows.append(TrackTableRow(id: "snap-p-\(idx)-\(id)", number: builtRows.count + 1, track: track, isDimmed: true, tag: nil))
                    builtPlays.append(.previous(index: idx, trackUri: track.uri))
                }
            }
            if let curId = preview.currentTrackId, let track = tracks[curId] {
                let rowId = "snap-cur-\(curId)"
                curRowId = rowId
                builtRows.append(TrackTableRow(id: rowId, number: builtRows.count + 1, track: track, isDimmed: true, tag: nil))
                builtPlays.append(.current)
            }
            for (idx, id) in preview.nextTrackIds.enumerated() {
                if let track = tracks[id] {
                    builtRows.append(TrackTableRow(id: "snap-n-\(idx)-\(id)", number: builtRows.count + 1, track: track, isDimmed: true, tag: nil))
                    builtPlays.append(.next(index: idx, trackUri: track.uri, uid: nil))
                }
            }
        }
        return (builtRows, builtPlays, curRowId)
    }

    private func refresh(forceReload: Bool) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme: ColorScheme = isDark ? .dark : .light
        let accentOption = AccentColorState.shared.option
        let accentNS = NSColor(accentOption.resolvedColor(for: colorScheme))
        let scale = UIScaleState.shared.scale
        let metaFont = NSFont.systemFont(ofSize: 13 * scale)

        let queue = player.queueEntries
        let preview = (player.queue == nil) ? SessionSnapshotStore.shared.restoredQueuePreview : nil
        if queue.length > 0 {
            hasMeta = true
            metaLabel.font = metaFont
            LowercaseUI.setText(metaLabel, metadataLine(
                localizedNumberString("metadata.tracks", queue.length),
                String(localized: "queue.upcoming \(queue.nextTracks.count)"),
            ))
        } else if let preview, !preview.isEmpty {
            let total = preview.previousTrackIds.count + (preview.currentTrackId != nil ? 1 : 0) + preview.nextTrackIds.count
            hasMeta = true
            metaLabel.font = metaFont
            LowercaseUI.setText(metaLabel, metadataLine(
                localizedNumberString("metadata.tracks", total),
                String(localized: "queue.last_session_preview"),
            ))
        } else {
            hasMeta = false
        }

        if let device = player.activeDevice {
            hasDevice = true
            contextPrefixLabel.font = metaFont
            contextLabel.font = metaFont
            contextSuffixLabel.font = metaFont
            deviceLabel.font = metaFont
            LowercaseUI.setText(deviceLabel, device.name)
            let symCfg = NSImage.SymbolConfiguration(pointSize: 12 * scale, weight: .regular)
            deviceIcon.image = NSImage(systemSymbolName: session.deviceService.deviceIcon(for: device.type), accessibilityDescription: nil)?
                .withSymbolConfiguration(symCfg)

            var resolvedRoute: Route?
            var resolvedName: String?
            if let q = player.queue, let uri = q.context {
                let route = Route(contextUri: uri)
                let ownName: String? = if let selection = route?.selection {
                    session.store.name(of: selection)
                } else {
                    route?.section?.title
                }
                if let name = ownName ?? q.contextName {
                    resolvedRoute = route
                    resolvedName = name
                }
            }
            contextRoute = resolvedRoute
            if let name = resolvedName {
                hasContext = true
                LowercaseUI.setText(contextPrefixLabel, String(localized: "queue.playing_from"))
                let formatted = String(localized: "queue.context_name \(name)")
                if resolvedRoute != nil {
                    LowercaseUI.setAttributedTitle(
                        contextButton,
                        NSAttributedString(
                            string: formatted,
                            attributes: [.font: metaFont, .foregroundColor: accentNS],
                        ),
                    )
                } else {
                    LowercaseUI.setText(contextLabel, formatted)
                }
                LowercaseUI.setText(contextSuffixLabel, String(localized: "queue.on_device"))
            } else {
                hasContext = false
                LowercaseUI.setText(contextPrefixLabel, String(localized: "queue.playing_on"))
            }
        } else {
            hasDevice = false
            hasContext = false
            contextRoute = nil
        }

        columnHeaderView.configure(
            columns: [.number],
            sortable: false,
            sortColumn: .number,
            sortAscending: true,
            scale: scale,
            isDark: isDark,
        )

        let built = buildQueueRows()
        let nextRev = computeRowsRevision(rows: built.rows, currentRowId: built.currentRowId)
        let rowsChanged = forceReload || nextRev != rowsRevision

        let liveDeviceId = player.activeDeviceId
        let now = CACurrentMediaTime()
        let deviceSwitched = (lastActiveDeviceId != nil && liveDeviceId != lastActiveDeviceId)
        if deviceSwitched {
            pendingDeviceCrossfadeUntil = now + 2.5
        }
        lastActiveDeviceId = liveDeviceId

        if hasDevice, deviceLabel.stringValue != lastDeviceText {
            if !lastDeviceText.isEmpty && !isEffectivelyHidden {
                Self.addCrossfade(to: deviceLabel, key: "deviceLabelFade", duration: 0.24)
                Self.addCrossfade(to: deviceIcon, key: "deviceIconFade", duration: 0.24)
            }
            lastDeviceText = deviceLabel.stringValue
        }
        if hasMeta, metaLabel.stringValue != lastMetaText {
            if !lastMetaText.isEmpty && !isEffectivelyHidden {
                Self.addCrossfade(to: metaLabel, key: "metaLabelFade", duration: 0.24)
            }
            lastMetaText = metaLabel.stringValue
        }

        let oldRows = rows
        let oldCurrentRowId = currentRowId
        let hadExistingRows = !oldRows.isEmpty
        let oldIds = oldRows.map(\.id)
        let newIds = built.rows.map(\.id)
        let idsAndOrderIdentical = (oldIds == newIds)
        let oldTrackIdList = oldRows.map(\.track.id)
        let newTrackIdList = built.rows.map(\.track.id)
        let sameTracksAndOrder = hadExistingRows && oldTrackIdList == newTrackIdList
        let oldTrackIdSet = Set(oldTrackIdList)
        let newTrackIdSet = Set(newTrackIdList)
        let overlapCount = oldTrackIdSet.intersection(newTrackIdSet).count
        let minCount = max(1, min(oldTrackIdSet.count, newTrackIdSet.count))
        let isSameQueueFamily = hadExistingRows && !built.rows.isEmpty && (Double(overlapCount) / Double(minCount) >= 0.25)

        // Snapshot visible rows' live visual state before reload so same-queue updates animate smoothly
        // (zero 1-frame snap even when `previousTracks` shifts indices or cells are recycled).
        var oldSnapshotsByTrackId: [String: [TrackRowTransitionSnapshot]] = [:]
        if rowsChanged && hadExistingRows && !isEffectivelyHidden, let sv = enclosingScrollView, let doc = sv.documentView {
            let clipOriginY = sv.contentView.bounds.origin.y
            let visRange = tableView.rows(in: tableView.visibleRect)
            if visRange.length > 0 {
                for r in visRange.location ..< min(oldRows.count, visRange.location + visRange.length) {
                    let oldRow = oldRows[r]
                    let rectInDoc = tableView.convert(tableView.rect(ofRow: r), to: doc)
                    let screenY = rectInDoc.minY - clipOriginY
                    let wasPlaying = (oldRow.id == oldCurrentRowId)
                    let snap: TrackRowTransitionSnapshot
                    if let cell = tableView.view(atColumn: 0, row: r, makeIfNecessary: false) as? TrackTableRowCellView {
                        snap = cell.captureTransitionSnapshot(
                            screenY: screenY,
                            isDimmed: oldRow.isDimmed,
                            isPlaying: wasPlaying,
                            number: oldRow.number,
                        )
                    } else {
                        let contentAlpha: CGFloat = (oldRow.track.isPlayable && !oldRow.isDimmed) ? 1.0 : 0.5
                        snap = TrackRowTransitionSnapshot(
                            screenY: screenY,
                            isDimmed: oldRow.isDimmed,
                            isPlaying: wasPlaying,
                            number: oldRow.number,
                            contentAlpha: contentAlpha,
                            pillBackgroundColor: nil,
                            pillBorderWidth: 0,
                            pillBorderColor: nil,
                            playAlpha: 0,
                            waveAlpha: wasPlaying ? 1 : 0,
                            digitsAlpha: wasPlaying ? 0 : 1,
                        )
                    }
                    oldSnapshotsByTrackId[oldRow.track.id, default: []].append(snap)
                }
            }
        }

        // Anchor to the row the user just clicked (if recent) or the top visible row so clicking
        // a different track in the queue never teleports the viewport to the old playing row's offset.
        var savedScrollAnchor: (trackId: String?, offsetY: CGFloat, rawY: CGFloat)?
        if !needsInitialScrollToCurrent && rowsChanged && hadExistingRows && !isEffectivelyHidden, let sv = enclosingScrollView {
            let clipOriginY = sv.contentView.bounds.origin.y
            if let clickedId = lastUserClickedTrackId,
               (now - lastUserClickedAt) < 2.5,
               let clickedIdx = oldRows.firstIndex(where: { $0.track.id == clickedId })
            {
                let rowRect = tableView.convert(tableView.rect(ofRow: clickedIdx), to: sv.documentView)
                savedScrollAnchor = (clickedId, rowRect.minY - clipOriginY, clipOriginY)
            }
            if savedScrollAnchor == nil {
                let visRange = tableView.rows(in: tableView.visibleRect)
                if visRange.length > 0, visRange.location < oldRows.count {
                    let rowRect = tableView.convert(tableView.rect(ofRow: visRange.location), to: sv.documentView)
                    savedScrollAnchor = (oldRows[visRange.location].track.id, rowRect.minY - clipOriginY, clipOriginY)
                } else {
                    savedScrollAnchor = (nil, 0, clipOriginY)
                }
            }
        }

        let oldCoordParent = tableCoordinator?.parent
        rows = built.rows
        plays = built.plays
        currentRowId = built.currentRowId
        rowsRevision = nextRev

        if let coord = tableCoordinator {
            let rep = makeRepresentable(
                rows: rows,
                rowsRevision: nextRev,
                accentOption: accentOption,
                colorScheme: colorScheme,
            )
            let contextChanged = coord.lastContextKey != "queue#"
            coord.lastContextKey = "queue#"
            coord.parent = rep

            if rowsChanged {
                swapFadeToken &+= 1
                let activeToken = swapFadeToken
                tableView.layer?.removeAnimation(forKey: "queueRowsCrossfade")
                tableView.layer?.removeAnimation(forKey: "queueRowsSwapDip")

                if !contextChanged && (idsAndOrderIdentical || sameTracksAndOrder) && hadExistingRows && !isEffectivelyHidden && tableView.numberOfRows == rows.count {
                    // Exact same tracks in the exact same order: update live cells in place
                    // (zero reloadData, zero prepareForReuse, zero artwork clear/blink).
                    if tableView.alphaValue < 0.99 {
                        NSAnimationContext.runAnimationGroup { ctx in
                            ctx.duration = 0.14
                            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                            tableView.animator().alphaValue = 1.0
                        }
                    }
                    coord.reconfigureVisibleRows(reloadArtwork: false)
                } else if !contextChanged && !isSameQueueFamily && now < pendingDeviceCrossfadeUntil && !isEffectivelyHidden {
                    // Output device switched to a different queue: gentle dip (never on same-device Spotify shifts).
                    pendingDeviceCrossfadeUntil = 0
                    let anchorCopy = savedScrollAnchor
                    savedScrollAnchor = nil
                    tableView.wantsLayer = true
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.08
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        tableView.animator().alphaValue = 0.38
                    } completionHandler: { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.swapFadeToken == activeToken else { return }
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            self.tableView.reloadData()
                            CATransaction.commit()
                            if self.bounds.width > 20 {
                                let h = self.layoutDocumentForWidth(self.bounds.width)
                                self.notifyHeightIfNeeded(h)
                            }
                            if self.needsInitialScrollToCurrent {
                                self.scrollToCurrentTrackOnOpenIfNeeded()
                            } else if let anchorCopy {
                                self.restoreScrollAnchor(anchorCopy)
                            }
                            NSAnimationContext.runAnimationGroup { ctx in
                                ctx.duration = 0.20
                                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                                self.tableView.animator().alphaValue = 1.0
                            }
                        }
                    }
                    return
                } else {
                    if contextChanged {
                        coord.selectedRowId = nil
                        coord.clearHover()
                    }
                    if now < pendingDeviceCrossfadeUntil {
                        pendingDeviceCrossfadeUntil = 0
                    }

                    // Prefer in-place CollectionDifference row updates for same-queue shifts so surviving
                    // rows keep their live cells, artwork NSImages, and running layer animations.
                    var appliedInPlaceDiff = false
                    var insertedIndices = IndexSet()
                    if isSameQueueFamily && !contextChanged && !isEffectivelyHidden && tableView.numberOfRows == oldRows.count {
                        let oldOcc = Self.occurrenceKeys(for: oldRows)
                        let newOcc = Self.occurrenceKeys(for: rows)
                        let diff = newOcc.difference(from: oldOcc)
                        if diff.count <= 80 {
                            var removed = IndexSet()
                            for change in diff.removals {
                                if case let .remove(offset, _, _) = change { removed.insert(offset) }
                            }
                            for change in diff.insertions {
                                if case let .insert(offset, _, _) = change { insertedIndices.insert(offset) }
                            }
                            if oldRows.count - removed.count + insertedIndices.count == rows.count {
                                CATransaction.begin()
                                CATransaction.setDisableActions(true)
                                tableView.beginUpdates()
                                if !removed.isEmpty {
                                    tableView.removeRows(at: removed, withAnimation: [])
                                }
                                if !insertedIndices.isEmpty {
                                    tableView.insertRows(at: insertedIndices, withAnimation: [])
                                }
                                tableView.endUpdates()
                                CATransaction.commit()
                                appliedInPlaceDiff = true
                            }
                        }
                    }

                    if !appliedInPlaceDiff {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        tableView.reloadData()
                        CATransaction.commit()
                    }

                    if tableView.alphaValue < 0.99 {
                        NSAnimationContext.runAnimationGroup { ctx in
                            ctx.duration = 0.16
                            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                            tableView.animator().alphaValue = 1.0
                        }
                    }

                    if bounds.width > 20 {
                        let h = layoutDocumentForWidth(bounds.width)
                        notifyHeightIfNeeded(h)
                    }
                    if needsInitialScrollToCurrent {
                        scrollToCurrentTrackOnOpenIfNeeded()
                    } else if let anchor = savedScrollAnchor {
                        restoreScrollAnchor(anchor)
                        savedScrollAnchor = nil
                    }
                    if !contextChanged && !isEffectivelyHidden,
                       let sv = enclosingScrollView, let doc = sv.documentView
                    {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        tableView.layoutSubtreeIfNeeded()
                        if let win = tableView.window {
                            let mousePt = win.mouseLocationOutsideOfEventStream
                            let localPt = tableView.convert(mousePt, from: nil)
                            if tableView.visibleRect.contains(localPt) {
                                coord.updateHover(rowIndex: tableView.row(at: localPt), windowPoint: mousePt)
                            } else {
                                coord.clearHover()
                            }
                        }
                        CATransaction.commit()
                        if appliedInPlaceDiff {
                            coord.reconfigureVisibleRows(reloadArtwork: false)
                        }
                        let newClipY = sv.contentView.bounds.origin.y
                        let newVisible = tableView.rows(in: tableView.visibleRect)
                        if newVisible.length > 0 {
                            for r in newVisible.location ..< min(rows.count, newVisible.location + newVisible.length) {
                                let row = rows[r]
                                guard let rowView = tableView.rowView(atRow: r, makeIfNecessary: false) else { continue }
                                rowView.wantsLayer = true
                                guard let layer = rowView.layer else { continue }
                                if var bucket = oldSnapshotsByTrackId[row.track.id], !bucket.isEmpty {
                                    let prev = bucket.removeFirst()
                                    oldSnapshotsByTrackId[row.track.id] = bucket
                                    let newRectInDoc = tableView.convert(tableView.rect(ofRow: r), to: doc)
                                    let newScreenY = newRectInDoc.minY - newClipY
                                    let deltaY = prev.screenY - newScreenY
                                    if abs(deltaY) > 1.0 {
                                        let slide = CASpringAnimation(keyPath: "transform.translation.y")
                                        slide.fromValue = deltaY
                                        slide.toValue = 0
                                        slide.mass = 0.85
                                        slide.stiffness = 420
                                        slide.damping = 34
                                        slide.duration = slide.settlingDuration
                                        layer.add(slide, forKey: "queueRowGlideY")
                                    }
                                    if !appliedInPlaceDiff,
                                       let cell = tableView.view(atColumn: 0, row: r, makeIfNecessary: false) as? TrackTableRowCellView
                                    {
                                        cell.animateTransition(
                                            from: prev,
                                            isDimmed: row.isDimmed,
                                            isPlaying: row.id == currentRowId,
                                            number: row.number,
                                        )
                                    }
                                } else if !oldTrackIdSet.contains(row.track.id) {
                                    let fade = CABasicAnimation(keyPath: "opacity")
                                    fade.fromValue = 0.25
                                    fade.toValue = 1.0
                                    fade.duration = 0.18
                                    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                                    layer.add(fade, forKey: "queueRowEnterFade")
                                }
                            }
                        }
                    }
                    return
                }
            } else if let old = oldCoordParent {
                if old.accentOption != accentOption
                    || old.colorScheme != colorScheme
                    || old.favoriteTrackIds != rep.favoriteTrackIds
                {
                    coord.reconfigureVisibleRows(reloadArtwork: false)
                } else if old.playingUri != rep.playingUri || old.isPlaybackActive != rep.isPlaybackActive || old.currentRowId != rep.currentRowId {
                    coord.updatePlayingVisibleRows(oldCurrentRowId: old.currentRowId, oldPlayingUri: old.playingUri)
                }
            }
        }

        if bounds.width > 20 {
            let h = layoutDocumentForWidth(bounds.width)
            notifyHeightIfNeeded(h)
        }

        if needsInitialScrollToCurrent {
            scrollToCurrentTrackOnOpenIfNeeded()
        } else if let anchor = savedScrollAnchor {
            restoreScrollAnchor(anchor)
        }
    }

    private static func occurrenceKeys(for rows: [TrackTableRow]) -> [String] {
        var counts: [String: Int] = [:]
        counts.reserveCapacity(rows.count)
        return rows.map { row in
            let tid = row.track.id
            let n = counts[tid, default: 0]
            counts[tid] = n + 1
            return "\(tid)#\(n)"
        }
    }

    private static func addCrossfade(to view: NSView, key: String, duration: CFTimeInterval) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: key)
    }

    private func restoreScrollAnchor(_ anchor: (trackId: String?, offsetY: CGFloat, rawY: CGFloat)) {
        func apply() {
            guard let sv = enclosingScrollView, let doc = sv.documentView else { return }
            let clip = sv.contentView
            let insets = sv.contentInsets
            let minY = -insets.top
            let maxY = max(minY, doc.bounds.height + insets.bottom - clip.bounds.height)

            var desiredY = anchor.rawY
            if let tid = anchor.trackId,
               let idx = rows.firstIndex(where: { $0.track.id == tid })
            {
                let rowRect = tableView.convert(tableView.rect(ofRow: idx), to: doc)
                desiredY = rowRect.minY - anchor.offsetY
            }
            let clampedY = min(max(desiredY, minY), maxY)
            if abs(clip.bounds.origin.y - clampedY) > 0.5 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: clampedY))
                sv.reflectScrolledClipView(clip)
                CATransaction.commit()
            }
        }
        apply()
        DispatchQueue.main.async { [weak self] in
            self?.applyScrollAnchorIfNeeded(apply)
        }
    }

    private func applyScrollAnchorIfNeeded(_ work: () -> Void) {
        guard window != nil, CACurrentMediaTime() >= reorderAnimationUntil else { return }
        work()
    }

    private func makeRepresentable(
        rows: [TrackTableRow],
        rowsRevision: Int,
        accentOption: AccentColorOption = AccentColorState.shared.option,
        colorScheme: ColorScheme = .dark,
    ) -> AppKitTrackTableRepresentable {
        let firstNextRow = plays.firstIndex {
            if case .next = $0 { return true }
            return false
        } ?? rows.count
        let hasActiveDevice = !(player.activeDeviceId ?? "").isEmpty
        let canReorderQueue = player.queue != nil && hasActiveDevice && player.queueEntries.nextTracks.count > 1

        return AppKitTrackTableRepresentable(
            rows: rows,
            rowsRevision: rowsRevision,
            columns: [.number],
            currentSection: .queue,
            selectionId: nil,
            sortable: false,
            sortColumn: .number,
            sortAscending: true,
            isInListOrder: true,
            currentRowId: currentRowId,
            playingUri: playbackViewModel.currentTrackUri,
            isPlaybackActive: playbackViewModel.isPlaying,
            favoriteTrackIds: session.store.favoriteTrackIds,
            uiScale: uiScale,
            accentOption: accentOption,
            colorScheme: colorScheme,
            selectedArtistId: navigationCoordinator.selectedArtistId,
            selectedAlbumId: navigationCoordinator.selectedAlbumId,
            scrollTriggerId: nil,
            canReorder: canReorderQueue,
            reorderMinRow: firstNextRow,
            store: session.store,
            trackService: session.trackService,
            playlistService: session.playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            onPlayRow: { [weak self] row in
                guard let self, self.plays.indices.contains(row.number - 1) else { return }
                self.lastUserClickedTrackId = row.track.id
                self.lastUserClickedAt = CACurrentMediaTime()
                self.playbackViewModel.play(queueRow: self.plays[row.number - 1])
            },
            onReorder: { [weak self] rowId, insertionRow in
                self?.moveQueueRow(rowId: rowId, toInsertionRow: insertionRow)
            },
            onNewPlaylist: { [weak self] trackId in
                self?.onNewPlaylist?(trackId)
            },
        )
    }

    private func computeRowsRevision(rows: [TrackTableRow], currentRowId: String?) -> Int {
        var hasher = Hasher()
        hasher.combine(rows.count)
        hasher.combine(currentRowId)
        for r in rows {
            hasher.combine(r.id)
            hasher.combine(r.number)
            hasher.combine(r.isDimmed)
            hasher.combine(r.tag)
        }
        return hasher.finalize()
    }

    /// Mirrors `AppKitPlaylistPageView.move(uid:toInsertionIndex:)` 1-to-1: in-place `moveRow`,
    /// juicy spring FLIP on every displaced row, landing pop, and accent flash on the dropped row.
    private func moveQueueRow(rowId: String, toInsertionRow insertionRow: Int) {
        let firstNextRow = plays.firstIndex {
            if case .next = $0 { return true }
            return false
        } ?? rows.count
        guard let fromRowIdx = rows.firstIndex(where: { $0.id == rowId }),
              fromRowIdx >= firstNextRow,
              plays.indices.contains(fromRowIdx),
              case let .next(fromNextIdx, _, _) = plays[fromRowIdx]
        else { return }

        let clampedInsertRow = max(firstNextRow, min(insertionRow, rows.count))
        let destRowIdx = fromRowIdx < clampedInsertRow ? clampedInsertRow - 1 : clampedInsertRow
        guard destRowIdx != fromRowIdx,
              destRowIdx >= firstNextRow,
              rows.indices.contains(destRowIdx)
        else { return }

        let toNextInsertionIdx: Int
        if clampedInsertRow < plays.count,
           case let .next(targetNextIdx, _, _) = plays[clampedInsertRow]
        {
            toNextInsertionIdx = targetNextIdx
        } else {
            toNextInsertionIdx = player.queueEntries.nextTracks.count
        }

        let canAnimateInPlace = tableView.numberOfRows == rows.count
        reorderAnimationUntil = CACurrentMediaTime() + 0.50
        needsRefreshAfterReorder = false

        // Trigger Spotify Connect `set_queue` + echo-guarded optimistic queue state.
        playbackViewModel.reorderQueue(
            fromNextIndex: fromNextIdx,
            toInsertionNextIndex: toNextInsertionIdx,
        )

        guard canAnimateInPlace, let coord = tableCoordinator else {
            reorderAnimationUntil = 0
            refresh(forceReload: true)
            return
        }

        // 1. Snapshot vertical origins before swapping into final layout.
        var oldYById: [String: CGFloat] = [:]
        let visible = tableView.rows(in: tableView.visibleRect)
        if visible.length > 0 {
            for r in visible.location ..< min(rows.count, visible.location + visible.length) {
                oldYById[rows[r].id] = tableView.rect(ofRow: r).minY
            }
        }
        oldYById[rowId] = tableView.rect(ofRow: fromRowIdx).minY

        // 2. Commit new order immediately (exact row numbers + re-indexed `.next` play slots).
        let movedRow = rows.remove(at: fromRowIdx)
        rows.insert(movedRow, at: destRowIdx)
        rows = rows.enumerated().map { idx, row in
            TrackTableRow(
                id: row.id,
                number: idx + 1,
                track: row.track,
                addedAt: row.addedAt,
                itemUid: row.itemUid,
                isDimmed: row.isDimmed,
                tag: row.tag,
            )
        }
        let movedPlay = plays.remove(at: fromRowIdx)
        plays.insert(movedPlay, at: destRowIdx)
        var nextCounter = 0
        plays = plays.map { play in
            switch play {
            case let .next(_, uri, uid):
                defer { nextCounter += 1 }
                return .next(index: nextCounter, trackUri: uri, uid: uid)
            default:
                return play
            }
        }
        // Align row metadata with the live `player.queueEntries` indices in case some next rows weren't hydrated.
        let hydrated = player.queueEntries.nextRows(in: session.store.tracks)
        var hydIdx = 0
        for i in firstNextRow ..< plays.count where hydIdx < hydrated.count {
            plays[i] = hydrated[hydIdx].row
            hydIdx += 1
        }

        let nextRev = computeRowsRevision(rows: rows, currentRowId: currentRowId)
        rowsRevision = nextRev
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colorScheme: ColorScheme = isDark ? .dark : .light
        let accentOption = AccentColorState.shared.option
        let accentCG = (NSColor(accentOption.resolvedColor(for: colorScheme)).usingColorSpace(.sRGB) ?? NSColor.white).cgColor
        coord.parent = makeRepresentable(
            rows: rows,
            rowsRevision: nextRev,
            accentOption: accentOption,
            colorScheme: colorScheme,
        )

        tableView.hideDropIndicator()
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tableView.beginUpdates()
        tableView.moveRow(at: fromRowIdx, to: destRowIdx)
        tableView.endUpdates()
        tableView.layoutSubtreeIfNeeded()
        CATransaction.commit()
        NSAnimationContext.endGrouping()
        coord.reconfigureVisibleRows(reloadArtwork: false)

        // 3. Juicy spring FLIP animations on every displaced row + landing pop & flash on the dropped track.
        let newVisible = tableView.rows(in: tableView.visibleRect)
        if newVisible.length > 0 {
            for r in newVisible.location ..< min(rows.count, newVisible.location + newVisible.length) {
                let id = rows[r].id
                guard let oldY = oldYById[id],
                      let rowView = tableView.rowView(atRow: r, makeIfNecessary: false)
                else { continue }
                let newY = tableView.rect(ofRow: r).minY
                let deltaY = oldY - newY
                let isDropped = (id == rowId)
                guard abs(deltaY) > 0.5 || isDropped else { continue }

                rowView.wantsLayer = true
                guard let layer = rowView.layer else { continue }

                if abs(deltaY) > 0.5 {
                    let spring = CASpringAnimation(keyPath: "transform.translation.y")
                    spring.fromValue = deltaY
                    spring.toValue = 0
                    spring.mass = isDropped ? 0.92 : 0.82
                    spring.stiffness = isDropped ? 360 : 420
                    spring.damping = isDropped ? 22 : 26
                    spring.initialVelocity = isDropped ? 1.5 : 0
                    spring.duration = spring.settlingDuration
                    layer.add(spring, forKey: "reorderSpringY")
                }

                if isDropped {
                    let cx = layer.bounds.midX
                    let cy = layer.bounds.midY
                    var popStart = CATransform3DIdentity
                    popStart = CATransform3DTranslate(popStart, cx, cy, 0)
                    popStart = CATransform3DScale(popStart, 1.022, 1.045, 1)
                    popStart = CATransform3DTranslate(popStart, -cx, -cy, 0)
                    let pop = CASpringAnimation(keyPath: "transform")
                    pop.fromValue = popStart
                    pop.toValue = CATransform3DIdentity
                    pop.mass = 0.8
                    pop.stiffness = 390
                    pop.damping = 21
                    pop.duration = pop.settlingDuration
                    layer.add(pop, forKey: "reorderPop")

                    let flash = CAKeyframeAnimation(keyPath: "backgroundColor")
                    let peak = NSColor(cgColor: accentCG)?.withAlphaComponent(0.16).cgColor ?? accentCG
                    let clear = NSColor.clear.cgColor
                    flash.values = [peak, peak, clear]
                    flash.keyTimes = [0, 0.22, 1.0]
                    flash.duration = 0.44
                    flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    layer.add(flash, forKey: "reorderFlash")
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) { [weak self] in
            guard let self else { return }
            self.reorderAnimationUntil = 0
            if self.needsRefreshAfterReorder {
                self.needsRefreshAfterReorder = false
                self.refresh(forceReload: false)
            }
        }
    }

    @objc private func handleContextClick() {
        if let contextRoute {
            navigationCoordinator.navigate(to: contextRoute)
        }
    }
}
