//
//  LiquidGlassMenu.swift
//  Glidify
//
//  Reusable pure-AppKit floating Liquid Glass menu panel (NSGlassEffectView + soft
//  translucent hover pill, cascading submenus, keyboard navigation, and NSMenu adapter)
//  so popup/context menus avoid macOS's harsh bright-blue selection highlight.
//

import AppKit
import QuartzCore
import SwiftUI

@MainActor
enum LiquidGlassMenuItem {
    case action(
        title: String,
        image: NSImage? = nil,
        isChecked: Bool = false,
        isDestructive: Bool = false,
        isEnabled: Bool = true,
        liveID: String? = nil,
        handler: () -> Void,
    )
    case submenu(
        title: String,
        image: NSImage? = nil,
        isEnabled: Bool = true,
        itemsProvider: () -> [LiquidGlassMenuItem],
    )
    case header(String)
    case separator
}

@MainActor
final class LiquidGlassMenu {
    enum AnchorEdge {
        case bottom // Opens below anchor (top-bar buttons)
        case top    // Opens above anchor (bottom dock bar)
    }

    private static var activeSession: MenuSession?
    private static weak var lastDismissedAnchor: NSView?
    private static var lastDismissedAt: CFTimeInterval = 0

    static var isPresented: Bool { activeSession != nil }

    /// Live-updates any matching row in the currently open Liquid Glass menu
    /// (smoothly crossfading the icon and optional title when a shortcut toggles a mode).
    static func updateLiveRow(
        id: String,
        title: String? = nil,
        image: NSImage? = nil,
        isChecked: Bool,
        animated: Bool = true,
    ) {
        activeSession?.updateLiveRow(id: id, title: title, image: image, isChecked: isChecked, animated: animated)
    }

    static func markDismissedAnchor(_ anchor: NSView?) {
        lastDismissedAnchor = anchor
        lastDismissedAt = CACurrentMediaTime()
    }

    static func dismiss(animated: Bool = false) {
        guard let session = activeSession else { return }
        activeSession = nil
        session.dismissAll(animated: animated)
    }

    /// Presents a Liquid Glass menu anchored below or above `anchorView`.
    static func present(
        items: [LiquidGlassMenuItem],
        relativeTo anchorView: NSView,
        edge: AnchorEdge = .bottom,
        alignTrailing: Bool = false,
        parentWindow: NSWindow? = nil,
        onDismiss: (() -> Void)? = nil,
    ) {
        if let existing = activeSession, existing.matchesAnchor(anchorView) {
            dismiss(animated: true)
            return
        }
        if let prev = lastDismissedAnchor, prev === anchorView, CACurrentMediaTime() - lastDismissedAt < 0.35 {
            lastDismissedAnchor = nil
            onDismiss?()
            return
        }
        dismiss(animated: false)
        guard !items.isEmpty, let window = parentWindow ?? anchorView.window else {
            onDismiss?()
            return
        }
        let viewInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreen = window.convertToScreen(viewInWindow)
        let session = MenuSession(
            parentWindow: window,
            anchorView: anchorView,
            onDismiss: {
                if activeSession === $0 { activeSession = nil }
                onDismiss?()
            },
        )
        activeSession = session
        session.openRoot(items: items, anchorRect: anchorScreen, edge: edge, alignTrailing: alignTrailing)
    }

    /// Presents a Liquid Glass context menu at a screen coordinate (e.g. right-click).
    static func present(
        items: [LiquidGlassMenuItem],
        atScreenPoint point: NSPoint,
        parentWindow: NSWindow,
        onDismiss: (() -> Void)? = nil,
    ) {
        dismiss(animated: false)
        guard !items.isEmpty else {
            onDismiss?()
            return
        }
        let rect = NSRect(origin: point, size: .zero)
        let session = MenuSession(
            parentWindow: parentWindow,
            onDismiss: {
                if activeSession === $0 { activeSession = nil }
                onDismiss?()
            },
        )
        activeSession = session
        session.openRoot(items: items, anchorRect: rect, edge: .bottom, alignTrailing: false)
    }

    /// Adapts an existing `NSMenu` (including dynamic submenu delegates & `ClosureMenuItem`).
    static func present(
        nsMenu: NSMenu,
        relativeTo anchorView: NSView,
        edge: AnchorEdge = .bottom,
        alignTrailing: Bool = false,
        parentWindow: NSWindow? = nil,
        letPassAnchorClick: Bool = false,
        onDismiss: (() -> Void)? = nil,
    ) {
        if let existing = activeSession, existing.matchesAnchor(anchorView) {
            dismiss(animated: true)
            return
        }
        if let prev = lastDismissedAnchor, prev === anchorView, CACurrentMediaTime() - lastDismissedAt < 0.35 {
            lastDismissedAnchor = nil
            onDismiss?()
            return
        }
        dismiss(animated: false)
        guard let window = parentWindow ?? anchorView.window else {
            onDismiss?()
            return
        }
        var retained: [AnyObject] = [nsMenu]
        let items = convert(nsMenu: nsMenu, retained: &retained)
        guard !items.isEmpty else {
            onDismiss?()
            return
        }
        let viewInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreen = window.convertToScreen(viewInWindow)
        let session = MenuSession(
            parentWindow: window,
            anchorView: anchorView,
            letPassAnchorClick: letPassAnchorClick,
            retainedObjects: retained,
            onDismiss: {
                if activeSession === $0 { activeSession = nil }
                onDismiss?()
            },
        )
        activeSession = session
        session.openRoot(items: items, anchorRect: anchorScreen, edge: edge, alignTrailing: alignTrailing)
    }

    static func present(
        nsMenu: NSMenu,
        atScreenPoint point: NSPoint,
        parentWindow: NSWindow,
        onDismiss: (() -> Void)? = nil,
    ) {
        dismiss(animated: false)
        var retained: [AnyObject] = [nsMenu]
        let items = convert(nsMenu: nsMenu, retained: &retained)
        guard !items.isEmpty else {
            onDismiss?()
            return
        }
        let session = MenuSession(
            parentWindow: parentWindow,
            retainedObjects: retained,
            onDismiss: {
                if activeSession === $0 { activeSession = nil }
                onDismiss?()
            },
        )
        activeSession = session
        session.openRoot(items: items, anchorRect: NSRect(origin: point, size: .zero), edge: .bottom, alignTrailing: false)
    }

    private static func convert(nsMenu: NSMenu, retained: inout [AnyObject]) -> [LiquidGlassMenuItem] {
        nsMenu.delegate?.menuNeedsUpdate?(nsMenu)
        if !retained.contains(where: { $0 === nsMenu }) {
            retained.append(nsMenu)
        }
        return nsMenu.items.compactMap { item -> LiquidGlassMenuItem? in
            if item.isHidden { return nil }
            if item.isSeparatorItem { return .separator }
            if let submenu = item.submenu {
                if !retained.contains(where: { $0 === submenu }) {
                    retained.append(submenu)
                }
                return .submenu(
                    title: item.title,
                    image: item.image,
                    isEnabled: item.isEnabled,
                    itemsProvider: { [weak submenu] in
                        guard let submenu else { return [] }
                        var subRetained: [AnyObject] = [submenu]
                        let converted = convert(nsMenu: submenu, retained: &subRetained)
                        activeSession?.retain(subRetained)
                        return converted
                    },
                )
            }
            if !item.isEnabled && item.action == nil && item.image == nil {
                return .header(item.title)
            }
            let closureItem = item as? ClosureMenuItem
            let isDestructive = closureItem?.isDestructive ?? false
            return .action(
                title: item.title,
                image: item.image,
                isChecked: item.state == .on,
                isDestructive: isDestructive,
                isEnabled: item.isEnabled,
                liveID: closureItem?.liveID,
                handler: { [weak item] in
                    guard let item else { return }
                    if let closureItem = item as? ClosureMenuItem {
                        closureItem.performHandler()
                    } else if let action = item.action {
                        NSApp.sendAction(action, to: item.target, from: item)
                    }
                },
            )
        }
    }
}

// MARK: - SwiftUI Anchor Helper

struct LiquidGlassMenuAnchor: NSViewRepresentable {
    final class Box {
        weak var view: NSView?
    }

    let box: Box

    func makeNSView(context _: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = false
        box.view = v
        return v
    }

    func updateNSView(_ view: NSView, context _: Context) {
        box.view = view
    }
}

// MARK: - Session & Panel Controllers

@MainActor
private final class MenuSession {
    private weak var parentWindow: NSWindow?
    private weak var anchorView: NSView?
    private let letPassAnchorClick: Bool
    private let isDark: Bool
    private var retainedObjects: [AnyObject]
    private var panels: [MenuPanelController] = []
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var localKeyMonitor: Any?
    private var swallowNextMouseUp = false
    private var resignObserver: NSObjectProtocol?
    private var submenuOpenWork: DispatchWorkItem?
    private var submenuCloseWork: DispatchWorkItem?
    private var isDismissing = false
    private let onDismiss: (MenuSession) -> Void

    private static func resolveIsDark(anchorView: NSView?, parentWindow: NSWindow) -> Bool {
        if let raw = UserDefaults.standard.string(forKey: AppearanceMode.storageKey),
           let mode = AppearanceMode(rawValue: raw)
        {
            if mode == .light { return false }
            if mode == .dark { return true }
        }
        let sourceAppearance = anchorView?.effectiveAppearance
            ?? parentWindow.contentView?.effectiveAppearance
            ?? NSApp.effectiveAppearance
        return (sourceAppearance.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
    }

    init(
        parentWindow: NSWindow,
        anchorView: NSView? = nil,
        letPassAnchorClick: Bool = false,
        retainedObjects: [AnyObject] = [],
        onDismiss: @escaping (MenuSession) -> Void,
    ) {
        self.parentWindow = parentWindow
        self.anchorView = anchorView
        self.letPassAnchorClick = letPassAnchorClick
        self.isDark = Self.resolveIsDark(anchorView: anchorView, parentWindow: parentWindow)
        self.retainedObjects = retainedObjects
        self.onDismiss = onDismiss
    }

    func matchesAnchor(_ view: NSView) -> Bool {
        guard !isDismissing, let anchorView else { return false }
        return anchorView === view
    }

    func updateLiveRow(id: String, title: String?, image: NSImage?, isChecked: Bool, animated: Bool) {
        guard !isDismissing else { return }
        for controller in panels {
            controller.updateLiveRow(id: id, title: title, image: image, isChecked: isChecked, animated: animated)
        }
    }

    func retain(_ objects: [AnyObject]) {
        for obj in objects where !retainedObjects.contains(where: { $0 === obj }) {
            retainedObjects.append(obj)
        }
    }

    func openRoot(items: [LiquidGlassMenuItem], anchorRect: NSRect, edge: LiquidGlassMenu.AnchorEdge, alignTrailing: Bool) {
        let controller = makePanelController(depth: 0, items: items)
        let size = controller.preferredSize
        let screenFrame = (parentWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 10, dy: 10)

        var originX = alignTrailing ? (anchorRect.maxX - size.width) : anchorRect.minX
        var originY: CGFloat
        let gap: CGFloat = 6

        switch edge {
        case .bottom:
            originY = anchorRect.minY - gap - size.height
            if originY < screenFrame.minY, anchorRect.maxY + gap + size.height <= screenFrame.maxY {
                originY = anchorRect.maxY + gap
            }
        case .top:
            originY = anchorRect.maxY + gap
            if originY + size.height > screenFrame.maxY, anchorRect.minY - gap - size.height >= screenFrame.minY {
                originY = anchorRect.minY - gap - size.height
            }
        }

        originX = max(screenFrame.minX, min(originX, screenFrame.maxX - size.width))
        originY = max(screenFrame.minY, min(originY, screenFrame.maxY - size.height))

        let targetFrame = NSRect(origin: NSPoint(x: originX.rounded(), y: originY.rounded()), size: size)
        let offsetY: CGFloat = edge == .bottom ? 5 : -5
        panels = [controller]
        installMonitors()
        controller.show(targetFrame: targetFrame, startOffsetY: offsetY)
    }

    private func makePanelController(depth: Int, items: [LiquidGlassMenuItem]) -> MenuPanelController {
        MenuPanelController(
            depth: depth,
            items: items,
            isDark: isDark,
            onActivate: { [weak self] handler in
                let keepAlive = self?.retainedObjects ?? []
                self?.dismissAll(animated: true)
                DispatchQueue.main.async {
                    withExtendedLifetime(keepAlive) {
                        handler()
                    }
                }
            },
            onHoverSubmenu: { [weak self] panelDepth, rowIndex, rowScreenRect, provider in
                self?.scheduleSubmenuOpen(parentDepth: panelDepth, rowIndex: rowIndex, rowScreenRect: rowScreenRect, provider: provider)
            },
            onHoverNonSubmenu: { [weak self] panelDepth in
                self?.scheduleSubmenuClose(afterDepth: panelDepth)
            },
            onOpenSubmenuImmediate: { [weak self] panelDepth, rowIndex, rowScreenRect, provider in
                self?.openSubmenu(parentDepth: panelDepth, rowIndex: rowIndex, rowScreenRect: rowScreenRect, provider: provider)
            },
        )
    }

    private func scheduleSubmenuOpen(parentDepth: Int, rowIndex: Int, rowScreenRect: NSRect, provider: @escaping () -> [LiquidGlassMenuItem]) {
        submenuCloseWork?.cancel()
        submenuOpenWork?.cancel()
        if panels.count > parentDepth + 1, panels[parentDepth + 1].ownerRowIndex == rowIndex {
            return
        }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.openSubmenu(parentDepth: parentDepth, rowIndex: rowIndex, rowScreenRect: rowScreenRect, provider: provider)
            }
        }
        submenuOpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func scheduleSubmenuClose(afterDepth depth: Int) {
        submenuOpenWork?.cancel()
        submenuCloseWork?.cancel()
        guard panels.count > depth + 1 else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.closePanels(afterDepth: depth, animated: true)
            }
        }
        submenuCloseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func openSubmenu(parentDepth: Int, rowIndex: Int, rowScreenRect: NSRect, provider: () -> [LiquidGlassMenuItem]) {
        submenuOpenWork?.cancel()
        submenuCloseWork?.cancel()
        guard !isDismissing, panels.indices.contains(parentDepth) else { return }
        if panels.count > parentDepth + 1, panels[parentDepth + 1].ownerRowIndex == rowIndex {
            return
        }
        closePanels(afterDepth: parentDepth, animated: false)
        let subItems = provider()
        guard !subItems.isEmpty else { return }

        let controller = makePanelController(depth: parentDepth + 1, items: subItems)
        controller.ownerRowIndex = rowIndex
        let size = controller.preferredSize
        let screenFrame = (parentWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 10, dy: 10)
        let parentFrame = panels[parentDepth].panel.frame

        var originX = parentFrame.maxX + 4
        if originX + size.width > screenFrame.maxX {
            originX = parentFrame.minX - 4 - size.width
        }
        var originY = rowScreenRect.maxY + 6 - size.height
        originX = max(screenFrame.minX, min(originX, screenFrame.maxX - size.width))
        originY = max(screenFrame.minY, min(originY, screenFrame.maxY - size.height))

        let targetFrame = NSRect(origin: NSPoint(x: originX.rounded(), y: originY.rounded()), size: size)
        panels.append(controller)
        controller.show(targetFrame: targetFrame, startOffsetY: 0, startOffsetX: originX > parentFrame.minX ? -5 : 5)
    }

    private func closePanels(afterDepth depth: Int, animated: Bool) {
        while panels.count > depth + 1 {
            let popped = panels.removeLast()
            popped.close(animated: animated)
        }
    }

    func dismissAll(animated: Bool) {
        guard !isDismissing else { return }
        isDismissing = true
        submenuOpenWork?.cancel()
        submenuCloseWork?.cancel()
        removeMonitors()
        let snapshot = panels
        panels.removeAll()
        retainedObjects.removeAll()
        for controller in snapshot {
            controller.close(animated: animated)
        }
        onDismiss(self)
    }

    private func installMonitors() {
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseUp {
                if self.swallowNextMouseUp {
                    self.swallowNextMouseUp = false
                    return nil
                }
                return event
            }
            let screenPt: NSPoint
            if let win = event.window {
                screenPt = win.convertPoint(toScreen: event.locationInWindow)
            } else {
                screenPt = NSEvent.mouseLocation
            }
            if self.panels.contains(where: { $0.panel.frame.contains(screenPt) }) {
                return event
            }
            if event.type == .leftMouseDown,
               let anchor = self.anchorView,
               let anchorWin = anchor.window,
               anchorWin.convertToScreen(anchor.convert(anchor.bounds, to: nil)).insetBy(dx: -6, dy: -6).contains(screenPt)
            {
                if self.letPassAnchorClick {
                    return event
                }
                self.swallowNextMouseUp = true
                LiquidGlassMenu.markDismissedAnchor(anchor)
                self.dismissAll(animated: true)
                return nil
            }
            self.dismissAll(animated: true)
            return event
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.dismissAll(animated: false)
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, let top = self.panels.last else { return event }
            switch event.keyCode {
            case 53: // Escape
                if self.panels.count > 1 {
                    self.closePanels(afterDepth: self.panels.count - 2, animated: true)
                } else {
                    self.dismissAll(animated: true)
                }
                return nil
            case 125: // Down arrow
                top.moveHighlight(delta: 1)
                return nil
            case 126: // Up arrow
                top.moveHighlight(delta: -1)
                return nil
            case 124: // Right arrow
                top.openHighlightedSubmenu()
                return nil
            case 123: // Left arrow
                if self.panels.count > 1 {
                    self.closePanels(afterDepth: self.panels.count - 2, animated: true)
                }
                return nil
            case 36, 76, 49: // Return / Enter / Space
                top.activateHighlighted()
                return nil
            default:
                return event
            }
        }

        if let parentWindow {
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: parentWindow,
                queue: .main,
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.dismissAll(animated: false)
                }
            }
        }
    }

    private func removeMonitors() {
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }
}

@MainActor
private final class MenuPanelController {
    let depth: Int
    let panel: NSPanel
    var ownerRowIndex: Int = -1
    let preferredSize: NSSize

    private let rootView: MenuRootView
    private let rowViews: [MenuRowView]
    private var highlightedIndex: Int?
    private let isDark: Bool
    private var closeOffsetX: CGFloat = 0
    private var closeOffsetY: CGFloat = 0
    private let onActivate: (@escaping () -> Void) -> Void
    private let onHoverSubmenu: (Int, Int, NSRect, @escaping () -> [LiquidGlassMenuItem]) -> Void
    private let onHoverNonSubmenu: (Int) -> Void
    private let onOpenSubmenuImmediate: (Int, Int, NSRect, @escaping () -> [LiquidGlassMenuItem]) -> Void

    private static let outerPad: CGFloat = 6
    private static let cornerRadius: CGFloat = 15
    private static let maxHeight: CGFloat = 390
    private static let minWidth: CGFloat = 172
    private static let maxWidth: CGFloat = 320
    private static let rowHeight: CGFloat = 28
    private static let headerHeight: CGFloat = 20
    private static let separatorHeight: CGFloat = 9

    init(
        depth: Int,
        items: [LiquidGlassMenuItem],
        isDark: Bool,
        onActivate: @escaping (@escaping () -> Void) -> Void,
        onHoverSubmenu: @escaping (Int, Int, NSRect, @escaping () -> [LiquidGlassMenuItem]) -> Void,
        onHoverNonSubmenu: @escaping (Int) -> Void,
        onOpenSubmenuImmediate: @escaping (Int, Int, NSRect, @escaping () -> [LiquidGlassMenuItem]) -> Void,
    ) {
        self.depth = depth
        self.isDark = isDark
        self.onActivate = onActivate
        self.onHoverSubmenu = onHoverSubmenu
        self.onHoverNonSubmenu = onHoverNonSubmenu
        self.onOpenSubmenuImmediate = onOpenSubmenuImmediate

        let hasLeadingIconOrCheck = items.contains {
            switch $0 {
            case let .action(_, image, isChecked, _, _, _, _): image != nil || isChecked
            case let .submenu(_, image, _, _): image != nil
            case .header, .separator: false
            }
        }
        let hasTrailingChevron = items.contains {
            if case .submenu = $0 { return true }
            return false
        }

        let font = NSFont.systemFont(ofSize: 13, weight: .regular)
        let headerFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        var measuredTextWidth: CGFloat = 0
        var totalHeight: CGFloat = Self.outerPad * 2

        for item in items {
            switch item {
            case let .action(title, _, _, _, _, _, _), let .submenu(title, _, _, _):
                let w = (title as NSString).size(withAttributes: [.font: font]).width
                measuredTextWidth = max(measuredTextWidth, w)
                totalHeight += Self.rowHeight
            case let .header(title):
                let w = (title as NSString).size(withAttributes: [.font: headerFont]).width
                measuredTextWidth = max(measuredTextWidth, w)
                totalHeight += Self.headerHeight
            case .separator:
                totalHeight += Self.separatorHeight
            }
        }

        let leadingCol: CGFloat = hasLeadingIconOrCheck ? 22 : 0
        let trailingCol: CGFloat = hasTrailingChevron ? 18 : 0
        let width = max(Self.minWidth, min(Self.maxWidth, (measuredTextWidth + leadingCol + trailingCol + 20 + Self.outerPad * 2).rounded(.up)))
        let height = min(Self.maxHeight, totalHeight)
        preferredSize = NSSize(width: width, height: height)

        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: preferredSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.transient, .moveToActiveSpace]

        rootView = MenuRootView(frame: NSRect(origin: .zero, size: preferredSize))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor

        let bgView: NSView
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView(frame: rootView.bounds)
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = Self.cornerRadius
            glass.appearance = panel.appearance
            glass.autoresizingMask = [.width, .height]
            bgView = glass
        } else {
            let vev = NSVisualEffectView(frame: rootView.bounds)
            vev.material = .menu
            vev.blendingMode = .behindWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.cornerRadius = Self.cornerRadius
            vev.layer?.cornerCurve = .continuous
            vev.layer?.masksToBounds = true
            vev.autoresizingMask = [.width, .height]
            bgView = vev
        }
        rootView.addSubview(bgView)

        let clipView = NSView(frame: rootView.bounds)
        clipView.wantsLayer = true
        clipView.layer?.cornerRadius = Self.cornerRadius
        clipView.layer?.cornerCurve = .continuous
        clipView.layer?.masksToBounds = true
        clipView.autoresizingMask = [.width, .height]
        rootView.addSubview(clipView)

        let contentHeight = max(height, totalHeight)
        let docView = FlippedMenuContentView(frame: NSRect(x: 0, y: 0, width: width, height: contentHeight))
        var builtRows: [MenuRowView] = []
        var cursorY: CGFloat = Self.outerPad

        for (idx, item) in items.enumerated() {
            switch item {
            case .separator:
                let sep = NSView(frame: NSRect(x: Self.outerPad + 8, y: cursorY + (Self.separatorHeight - 0.75) * 0.5, width: width - (Self.outerPad + 8) * 2, height: 0.75))
                sep.wantsLayer = true
                sep.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.10)).cgColor
                docView.addSubview(sep)
                cursorY += Self.separatorHeight

            case let .header(title):
                let label = NSTextField(labelWithString: title)
                label.font = headerFont
                label.textColor = isDark ? NSColor.white.withAlphaComponent(0.48) : NSColor.black.withAlphaComponent(0.52)
                label.frame = NSRect(x: Self.outerPad + 10, y: cursorY + 2, width: width - (Self.outerPad + 10) * 2, height: 16)
                label.lineBreakMode = .byTruncatingTail
                docView.addSubview(label)
                cursorY += Self.headerHeight

            case .action, .submenu:
                let rowView = MenuRowView(
                    index: idx,
                    item: item,
                    hasLeadingColumn: hasLeadingIconOrCheck,
                    isDark: isDark,
                    frame: NSRect(x: Self.outerPad, y: cursorY, width: width - Self.outerPad * 2, height: Self.rowHeight),
                )
                docView.addSubview(rowView)
                builtRows.append(rowView)
                cursorY += Self.rowHeight
            }
        }
        rowViews = builtRows

        if totalHeight > Self.maxHeight {
            let scrollView = NSScrollView(frame: clipView.bounds)
            scrollView.drawsBackground = false
            scrollView.hasVerticalScroller = false
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.autoresizingMask = [.width, .height]
            scrollView.documentView = docView
            clipView.addSubview(scrollView)
        } else {
            docView.frame = clipView.bounds
            docView.autoresizingMask = [.width, .height]
            clipView.addSubview(docView)
        }

        panel.contentView = rootView

        for rowView in rowViews {
            rowView.onHover = { [weak self] idx in
                self?.handleHover(rowIndex: idx)
            }
            rowView.onClick = { [weak self] idx in
                self?.handleActivate(rowIndex: idx)
            }
        }
    }

    func show(targetFrame: NSRect, startOffsetY: CGFloat, startOffsetX: CGFloat = 0) {
        closeOffsetX = startOffsetX
        closeOffsetY = startOffsetY
        // Pin panel at final frame before showing so NSGlassEffectView never reallocates mid-animation.
        panel.setFrame(targetFrame, display: true)
        panel.alphaValue = 0

        let layer = rootView.layer
        let anchorX: CGFloat = startOffsetX > 0 ? 1.0 : (startOffsetX < 0 ? 0.0 : 0.5)
        let anchorY: CGFloat = startOffsetY > 0 ? 1.0 : (startOffsetY < 0 ? 0.0 : 0.5)
        if let layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let b = rootView.bounds
            layer.anchorPoint = CGPoint(x: anchorX, y: anchorY)
            layer.position = CGPoint(x: b.origin.x + b.width * anchorX, y: b.origin.y + b.height * anchorY)
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
        }

        panel.orderFront(nil)

        let fromScale: CGFloat = 0.92
        var startTransform = CATransform3DMakeTranslation(startOffsetX * 1.4, startOffsetY * 1.4, 0)
        startTransform = CATransform3DScale(startTransform, fromScale, fromScale, 1.0)

        let scaleAnim = CABasicAnimation(keyPath: "transform")
        scaleAnim.fromValue = startTransform
        scaleAnim.toValue = CATransform3DIdentity
        scaleAnim.duration = 0.24
        scaleAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
        layer?.add(scaleAnim, forKey: "menuOpenTransform")

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
            panel.animator().alphaValue = 1.0
        }
    }

    func close(animated: Bool) {
        if animated {
            let p = panel
            let layer = rootView.layer
            var endTransform = CATransform3DMakeTranslation(closeOffsetX * 0.9, closeOffsetY * 0.9, 0)
            endTransform = CATransform3DScale(endTransform, 0.95, 0.95, 1.0)

            let scaleAnim = CABasicAnimation(keyPath: "transform")
            scaleAnim.fromValue = layer?.presentation()?.transform ?? CATransform3DIdentity
            scaleAnim.toValue = endTransform
            scaleAnim.duration = 0.17
            scaleAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1.0, 0.5, 1.0)
            scaleAnim.fillMode = .forwards
            scaleAnim.isRemovedOnCompletion = false
            layer?.add(scaleAnim, forKey: "menuCloseTransform")

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1.0, 0.5, 1.0)
                p.animator().alphaValue = 0.0
            } completionHandler: {
                p.orderOut(nil)
            }
        } else {
            panel.orderOut(nil)
        }
    }

    private func handleHover(rowIndex: Int) {
        setHighlight(rowIndex: rowIndex)
        guard let row = rowViews.first(where: { $0.itemIndex == rowIndex }) else { return }
        if case let .submenu(_, _, isEnabled, provider) = row.item, isEnabled {
            let rectInWin = row.convert(row.bounds, to: nil)
            let screenRect = panel.convertToScreen(rectInWin)
            onHoverSubmenu(depth, rowIndex, screenRect, provider)
        } else {
            onHoverNonSubmenu(depth)
        }
    }

    private func handleActivate(rowIndex: Int) {
        guard let row = rowViews.first(where: { $0.itemIndex == rowIndex }) else { return }
        switch row.item {
        case let .action(_, _, _, _, isEnabled, _, handler):
            guard isEnabled else { return }
            onActivate(handler)
        case let .submenu(_, _, isEnabled, provider):
            guard isEnabled else { return }
            let rectInWin = row.convert(row.bounds, to: nil)
            let screenRect = panel.convertToScreen(rectInWin)
            onOpenSubmenuImmediate(depth, rowIndex, screenRect, provider)
        case .header, .separator:
            break
        }
    }

    private func setHighlight(rowIndex: Int?) {
        guard highlightedIndex != rowIndex else { return }
        highlightedIndex = rowIndex
        for row in rowViews {
            row.setHighlighted(row.itemIndex == rowIndex)
        }
    }

    func moveHighlight(delta: Int) {
        let enabled = rowViews.filter(\.isInteractiveEnabled)
        guard !enabled.isEmpty else { return }
        if let cur = highlightedIndex, let pos = enabled.firstIndex(where: { $0.itemIndex == cur }) {
            let next = (pos + delta + enabled.count) % enabled.count
            setHighlight(rowIndex: enabled[next].itemIndex)
        } else {
            setHighlight(rowIndex: delta >= 0 ? enabled.first?.itemIndex : enabled.last?.itemIndex)
        }
    }

    func openHighlightedSubmenu() {
        guard let idx = highlightedIndex else { return }
        guard let row = rowViews.first(where: { $0.itemIndex == idx }),
              case let .submenu(_, _, isEnabled, provider) = row.item,
              isEnabled
        else { return }
        let rectInWin = row.convert(row.bounds, to: nil)
        let screenRect = panel.convertToScreen(rectInWin)
        onOpenSubmenuImmediate(depth, idx, screenRect, provider)
    }

    func activateHighlighted() {
        guard let idx = highlightedIndex else { return }
        handleActivate(rowIndex: idx)
    }

    func updateLiveRow(id: String, title: String?, image: NSImage?, isChecked: Bool, animated: Bool) {
        for row in rowViews where row.liveID == id {
            row.updateLiveState(title: title, image: image, isChecked: isChecked, animated: animated)
        }
    }
}

private final class MenuRootView: NSView {
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }
}

private final class FlippedMenuContentView: NSView {
    override var isFlipped: Bool { true }
}

private final class MenuRowView: NSView {
    let itemIndex: Int
    let item: LiquidGlassMenuItem
    let isInteractiveEnabled: Bool
    let liveID: String?

    var onHover: ((Int) -> Void)?
    var onClick: ((Int) -> Void)?

    private let isDark: Bool
    private let isDestructive: Bool
    private let hasLeadingColumn: Bool
    private let textColor: NSColor
    private let pillLayer = CALayer()
    private var iconView: NSImageView?
    private let label: NSTextField
    private var isChecked: Bool
    private var isHighlighted = false
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(
        index: Int,
        item: LiquidGlassMenuItem,
        hasLeadingColumn: Bool,
        isDark: Bool,
        frame: NSRect,
    ) {
        self.itemIndex = index
        self.item = item
        self.isDark = isDark
        self.hasLeadingColumn = hasLeadingColumn

        let title: String
        let image: NSImage?
        let isChecked: Bool
        let isSubmenu: Bool
        let destructive: Bool
        let enabled: Bool
        let liveID: String?

        switch item {
        case let .action(t, img, chk, dest, en, id, _):
            title = t; image = img; isChecked = chk; isSubmenu = false; destructive = dest; enabled = en; liveID = id
        case let .submenu(t, img, en, _):
            title = t; image = img; isChecked = false; isSubmenu = true; destructive = false; enabled = en; liveID = nil
        case .header, .separator:
            title = ""; image = nil; isChecked = false; isSubmenu = false; destructive = false; enabled = false; liveID = nil
        }

        self.liveID = liveID
        self.isChecked = isChecked
        self.isDestructive = destructive
        self.isInteractiveEnabled = enabled
        let textColor: NSColor
        if destructive {
            textColor = enabled ? .systemRed : NSColor.systemRed.withAlphaComponent(0.45)
        } else if !enabled {
            textColor = isDark ? NSColor.white.withAlphaComponent(0.36) : NSColor.black.withAlphaComponent(0.36)
        } else {
            textColor = isDark ? NSColor.white.withAlphaComponent(0.94) : NSColor.black.withAlphaComponent(0.90)
        }
        self.textColor = textColor
        self.label = NSTextField(labelWithString: title)
        super.init(frame: frame)

        wantsLayer = true
        layer?.masksToBounds = false

        pillLayer.frame = bounds
        pillLayer.cornerRadius = 9
        pillLayer.cornerCurve = .continuous
        pillLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(pillLayer)

        var textX: CGFloat = 10
        if hasLeadingColumn {
            let iconRect = NSRect(x: 9, y: (bounds.height - 15) * 0.5, width: 15, height: 15)
            let iv = NSImageView(frame: iconRect)
            iv.imageScaling = .scaleProportionallyDown
            iv.wantsLayer = true
            iv.contentTintColor = textColor
            if let image {
                let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
                iv.image = image.withSymbolConfiguration(cfg) ?? image
            } else if isChecked {
                let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
                iv.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg)
            }
            addSubview(iv)
            iconView = iv
            textX = 30
        }

        let trailingReserve: CGFloat = isSubmenu ? 22 : 10
        label.font = .systemFont(ofSize: 13, weight: .regular)
        label.textColor = textColor
        label.lineBreakMode = .byTruncatingTail
        label.wantsLayer = true
        label.frame = NSRect(x: textX, y: (bounds.height - 17) * 0.5, width: max(10, bounds.width - textX - trailingReserve), height: 17)
        addSubview(label)

        if isSubmenu {
            let chevron = NSImageView(frame: NSRect(x: bounds.width - 19, y: (bounds.height - 12) * 0.5, width: 12, height: 12))
            chevron.imageScaling = .scaleProportionallyDown
            chevron.contentTintColor = isDark ? NSColor.white.withAlphaComponent(enabled ? 0.55 : 0.25) : NSColor.black.withAlphaComponent(enabled ? 0.45 : 0.22)
            chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold))
            addSubview(chevron)
        }
    }

    func updateLiveState(title: String?, image: NSImage?, isChecked: Bool, animated: Bool) {
        let checkedChanged = (self.isChecked != isChecked)
        self.isChecked = isChecked

        if let title, LowercaseUI.text(title) != label.stringValue {
            if animated {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.20
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                label.layer?.add(fade, forKey: "titleFade")
            }
            LowercaseUI.setText(label, title)
        }

        if let iconView, hasLeadingColumn {
            if let image {
                if animated {
                    let fade = CATransition()
                    fade.type = .fade
                    fade.duration = 0.20
                    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    iconView.layer?.add(fade, forKey: "iconFade")
                }
                let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
                iconView.image = image.withSymbolConfiguration(cfg) ?? image
                iconView.contentTintColor = textColor
            } else if checkedChanged {
                let targetOpacity: Float = isChecked ? 1.0 : 0.0
                if isChecked && iconView.image == nil {
                    let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
                    iconView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                        .withSymbolConfiguration(cfg)
                }
                if animated {
                    let from = iconView.layer?.presentation()?.opacity ?? iconView.layer?.opacity ?? 0.0
                    let anim = CABasicAnimation(keyPath: "opacity")
                    anim.fromValue = from
                    anim.toValue = targetOpacity
                    anim.duration = 0.20
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    iconView.layer?.removeAnimation(forKey: "checkFade")
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    iconView.layer?.opacity = targetOpacity
                    CATransaction.commit()
                    iconView.layer?.add(anim, forKey: "checkFade")
                } else {
                    iconView.layer?.opacity = targetOpacity
                }
            }
        }
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        onHover?(itemIndex)
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractiveEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt) else { return }
        onClick?(itemIndex)
    }

    func setHighlighted(_ highlighted: Bool) {
        guard isHighlighted != highlighted else { return }
        isHighlighted = highlighted
        let targetColor: CGColor
        if !highlighted || !isInteractiveEnabled {
            targetColor = NSColor.clear.cgColor
        } else if isDestructive {
            targetColor = NSColor.systemRed.withAlphaComponent(isDark ? 0.22 : 0.14).cgColor
        } else if isDark {
            targetColor = NSColor.white.withAlphaComponent(0.17).cgColor
        } else {
            targetColor = NSColor.black.withAlphaComponent(0.08).cgColor
        }

        CATransaction.begin()
        CATransaction.setAnimationDuration(highlighted ? 0.07 : 0.11)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        pillLayer.backgroundColor = targetColor
        CATransaction.commit()
    }
}
