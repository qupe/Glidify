//
//  WindowState.swift
//  Spotifly
//
//  Manages window state for mini player and expanded full-window player modes
//

import AppKit
import SwiftUI

@MainActor
@Observable
final class WindowState {
    var isMiniPlayerMode = false
    /// Expanded Now Playing view filling the Spotifly window (independent of macOS Space full screen).
    var isFullScreenPlayer = false
    /// Tracks whether the window is currently in native macOS Full Screen.
    var isNativeFullScreen = false
    /// Transient keyboard-first Command Palette overlay (`⌘K`).
    var isCommandPalettePresented = false
    private var commandPaletteDismissHandler: (() -> Void)?

    func registerCommandPaletteDismissHandler(_ handler: (() -> Void)?) {
        commandPaletteDismissHandler = handler
    }

    func toggleCommandPalette() {
        if GlidifyDialogCenter.shared.current != nil { return }
        if isCommandPalettePresented {
            dismissCommandPalette()
        } else if addTracksPlaylistId != nil {
            pendingOpenCommandPalette = true
            dismissAddTracks()
        } else {
            isCommandPalettePresented = true
        }
    }

    func dismissCommandPalette() {
        if let handler = commandPaletteDismissHandler {
            handler()
        } else {
            finishCommandPaletteDismiss()
        }
    }

    func finishCommandPaletteDismiss() {
        commandPaletteDismissHandler = nil
        isCommandPalettePresented = false
        if let pid = pendingAddTracksPlaylistId {
            pendingAddTracksPlaylistId = nil
            addTracksPlaylistId = pid
        }
    }
    private static let inspectorPresentedKey = "windowInspectorPresented"
    private static let sidebarVisibleKey = "windowSidebarVisible"

    /// Non-nil when the Command+K-style "Add Tracks" overlay is open for an owned playlist.
    var addTracksPlaylistId: String?
    private var addTracksDismissHandler: (() -> Void)?
    private var pendingAddTracksPlaylistId: String?
    private var pendingOpenCommandPalette = false

    func registerAddTracksDismissHandler(_ handler: (() -> Void)?) {
        addTracksDismissHandler = handler
    }

    func openAddTracks(playlistId: String) {
        if GlidifyDialogCenter.shared.current != nil { return }
        pendingOpenCommandPalette = false
        if isCommandPalettePresented {
            pendingAddTracksPlaylistId = playlistId
            dismissCommandPalette()
        } else {
            addTracksPlaylistId = playlistId
        }
    }

    func dismissAddTracks() {
        if let handler = addTracksDismissHandler {
            handler()
        } else {
            finishAddTracksDismiss()
        }
    }

    func finishAddTracksDismiss() {
        addTracksDismissHandler = nil
        addTracksPlaylistId = nil
        if pendingOpenCommandPalette {
            pendingOpenCommandPalette = false
            isCommandPalettePresented = true
        }
    }

    /// Whether the Now Playing inspector is desired by the user (persisted across launches).
    var isInspectorPresented: Bool {
        didSet {
            guard !GlidifyApp.hostsUnitTests else { return }
            UserDefaults.standard.set(isInspectorPresented, forKey: Self.inspectorPresentedKey)
        }
    }
    /// Whether the docked left navigation sidebar is desired by the user (persisted across launches).
    var isSidebarVisible: Bool {
        didSet {
            guard !GlidifyApp.hostsUnitTests else { return }
            UserDefaults.standard.set(isSidebarVisible, forKey: Self.sidebarVisibleKey)
        }
    }

    // Transient automatic collapse state driven by window width (never persisted to UserDefaults).
    var isInspectorAutoCollapsed = false
    var isSidebarAutoCollapsed = false
    var isAutoCollapseSuspendedForSidebar = false
    var isAutoCollapseSuspendedForInspector = false
    var manualSidebarOverrideWidth: CGFloat = 0
    var manualInspectorOverrideWidth: CGFloat = 0
    @ObservationIgnored var lastLayoutWidth: CGFloat = 0

    var effectiveSidebarVisible: Bool {
        isSidebarVisible && !isSidebarAutoCollapsed
    }

    var effectiveInspectorPresented: Bool {
        isInspectorPresented && !isInspectorAutoCollapsed
    }

    init() {
        let hostsTests = GlidifyApp.hostsUnitTests
        let defaults = UserDefaults.standard
        self.isInspectorPresented = hostsTests
            ? false
            : (defaults.object(forKey: Self.inspectorPresentedKey) as? Bool ?? false)
        self.isSidebarVisible = hostsTests
            ? true
            : (defaults.object(forKey: Self.sidebarVisibleKey) as? Bool ?? true)
    }

    func toggleSidebar() {
        let win = NSApp.mainWindow ?? NSApp.keyWindow
        let key = ObjectIdentifier(self)
        ScrollCursorLock.shared.setScrolling(true, key: key, window: win)
        // Lock cursor rasterization during the unified 260ms sidebar slide animation.
        if effectiveSidebarVisible {
            isSidebarVisible = false
            isSidebarAutoCollapsed = false
            isAutoCollapseSuspendedForSidebar = false
        } else if isSidebarAutoCollapsed {
            isSidebarVisible = true
            isSidebarAutoCollapsed = false
            isAutoCollapseSuspendedForSidebar = true
            manualSidebarOverrideWidth = lastLayoutWidth
            // Opening sidebar on a tight window yields the manually forced inspector first.
            if isAutoCollapseSuspendedForInspector {
                isAutoCollapseSuspendedForInspector = false
                isInspectorAutoCollapsed = true
            }
        } else {
            isSidebarVisible = true
            isSidebarAutoCollapsed = false
            isAutoCollapseSuspendedForSidebar = true
            manualSidebarOverrideWidth = lastLayoutWidth
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            ScrollCursorLock.shared.setScrolling(false, key: key, window: win)
        }
    }

    func toggleInspector() {
        if effectiveInspectorPresented {
            isInspectorPresented = false
            isInspectorAutoCollapsed = false
            isAutoCollapseSuspendedForInspector = false
        } else if isInspectorAutoCollapsed {
            isInspectorPresented = true
            isInspectorAutoCollapsed = false
            isAutoCollapseSuspendedForInspector = true
            manualInspectorOverrideWidth = lastLayoutWidth
            if isAutoCollapseSuspendedForSidebar {
                isAutoCollapseSuspendedForSidebar = false
                isSidebarAutoCollapsed = true
            }
        } else {
            isInspectorPresented = true
            isInspectorAutoCollapsed = false
            isAutoCollapseSuspendedForInspector = true
            manualInspectorOverrideWidth = lastLayoutWidth
        }
    }

    func applyAutoCollapse(
        sidebarAutoCollapsed: Bool,
        inspectorAutoCollapsed: Bool,
        clearSidebarSuspend: Bool,
        clearInspectorSuspend: Bool,
        width: CGFloat,
    ) {
        if abs(lastLayoutWidth - width) > 0.5 { lastLayoutWidth = width }
        if clearSidebarSuspend && isAutoCollapseSuspendedForSidebar {
            isAutoCollapseSuspendedForSidebar = false
        }
        if clearInspectorSuspend && isAutoCollapseSuspendedForInspector {
            isAutoCollapseSuspendedForInspector = false
        }
        if isSidebarAutoCollapsed != sidebarAutoCollapsed {
            isSidebarAutoCollapsed = sidebarAutoCollapsed
        }
        if isInspectorAutoCollapsed != inspectorAutoCollapsed {
            isInspectorAutoCollapsed = inspectorAutoCollapsed
        }
    }

    /// Store the previous window frame and chrome to restore when exiting mini player.
    private var savedWindowFrame: NSRect?
    private var savedMinSize: NSSize?
    private var savedMaxSize: NSSize?
    private var savedIsOpaque: Bool?
    private var savedBackgroundColor: NSColor?
    private var savedHasShadow: Bool?
    private var savedMovableByBackground: Bool?

    /// Wide enough for the floating Liquid Glass capsule (840x72) plus shadow bleed (14pt per side).
    static let miniPlayerSize = NSSize(width: NowPlayingBarView.maxBarWidth + 28, height: 100)
    static let defaultSize = NSSize(width: 800, height: 600)

    func toggleMiniPlayerMode() {
        if isMiniPlayerMode {
            exitMiniPlayerMode()
        } else {
            enterMiniPlayerMode()
        }
    }

    func toggleFullScreenPlayer() {
        if isFullScreenPlayer {
            exitFullScreenPlayer()
        } else {
            enterFullScreenPlayer()
        }
    }

    func enterFullScreenPlayer() {
        if isMiniPlayerMode {
            exitMiniPlayerMode()
        }
        // Unanimated state flip: LoggedInView's persistent FullScreen overlay runs its own GPU
        // opacity fade so AppKitPanelShell never receives a cascading SwiftUI animation transaction.
        isFullScreenPlayer = true
    }

    func exitFullScreenPlayer() {
        isFullScreenPlayer = false
    }

    func toggleNativeFullScreen(window preferredWindow: NSWindow? = nil) {
        if isMiniPlayerMode {
            exitMiniPlayerMode(window: preferredWindow)
        }
        resolvedWindow(preferred: preferredWindow)?.toggleFullScreen(nil)
    }

    private func resolvedWindow(preferred window: NSWindow? = nil) -> NSWindow? {
        window ?? NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first
    }

    private func enterMiniPlayerMode() {
        guard !isMiniPlayerMode, let window = resolvedWindow() else { return }

        savedWindowFrame = window.frame
        savedMinSize = window.minSize
        savedMaxSize = window.maxSize
        savedIsOpaque = window.isOpaque
        savedBackgroundColor = window.backgroundColor
        savedHasShadow = window.hasShadow
        savedMovableByBackground = window.isMovableByWindowBackground

        isFullScreenPlayer = false
        isMiniPlayerMode = true
        LiquidGlassMenu.updateLiveRow(
            id: "player.mini",
            title: String(localized: "mini_player.restore"),
            image: NSImage(systemSymbolName: "pip.exit", accessibilityDescription: nil),
            isChecked: true,
        )

        Task { @MainActor [weak self, window] in
            guard let self, self.isMiniPlayerMode else { return }
            window.styleMask.remove(.resizable)
            window.minSize = Self.miniPlayerSize
            window.maxSize = Self.miniPlayerSize
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.isMovableByWindowBackground = true
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true

            let currentFrame = window.frame
            let newHeight = Self.miniPlayerSize.height
            let newWidth = Self.miniPlayerSize.width
            var originX = currentFrame.origin.x
            var originY = currentFrame.origin.y + currentFrame.height - newHeight
            if let vis = window.screen?.visibleFrame {
                originX = max(vis.minX, min(originX, vis.maxX - newWidth))
                originY = max(vis.minY, min(originY, vis.maxY - newHeight))
            }
            let newFrame = NSRect(origin: NSPoint(x: originX, y: originY), size: Self.miniPlayerSize)

            window.setFrame(newFrame, display: true, animate: true)
            window.invalidateShadow()
        }
    }

    func exitMiniPlayerMode(window preferredWindow: NSWindow? = nil) {
        guard isMiniPlayerMode else { return }
        guard let window = resolvedWindow(preferred: preferredWindow) else { return }

        window.isOpaque = savedIsOpaque ?? true
        window.backgroundColor = savedBackgroundColor ?? .windowBackgroundColor
        window.hasShadow = savedHasShadow ?? true
        window.isMovableByWindowBackground = savedMovableByBackground ?? false
        window.standardWindowButton(.closeButton)?.isHidden = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = false
        window.standardWindowButton(.zoomButton)?.isHidden = false
        window.styleMask.insert(.resizable)
        window.minSize = savedMinSize ?? NSSize(width: 720, height: 540)
        window.maxSize = savedMaxSize ?? NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        if let savedFrame = savedWindowFrame {
            let currentFrame = window.frame
            let newOrigin = NSPoint(
                x: currentFrame.origin.x,
                y: currentFrame.origin.y + currentFrame.height - savedFrame.height,
            )
            let newFrame = NSRect(origin: newOrigin, size: savedFrame.size)
            window.setFrame(newFrame, display: true, animate: true)
        } else {
            window.setContentSize(Self.defaultSize)
        }
        window.invalidateShadow()

        savedMinSize = nil
        savedMaxSize = nil
        savedIsOpaque = nil
        savedBackgroundColor = nil
        savedHasShadow = nil
        savedMovableByBackground = nil
        isMiniPlayerMode = false
        LiquidGlassMenu.updateLiveRow(
            id: "player.mini",
            title: String(localized: "mini_player.menu"),
            image: NSImage(systemSymbolName: "pip.enter", accessibilityDescription: nil),
            isChecked: false,
        )
    }
}

/// Tracks whether the main Spotifly window actually has visible pixels on screen so
/// continuous visualizers, karaoke loops, and audio beat analysis pause cleanly in the background.
@MainActor
@Observable
final class AppRenderLifecycle {
    static let shared = AppRenderLifecycle()

    var isWindowVisible = true
    var isAppActive = true
    var isPanelReflowing = false
    var forceVisibleForScreenshot = false {
        didSet {
            if forceVisibleForScreenshot {
                isWindowVisible = true
            } else {
                refreshState(for: observedWindow)
            }
        }
    }

    private weak var observedWindow: NSWindow?
    private var tokens: [NSObjectProtocol] = []

    private init() {
        isAppActive = NSApp?.isActive ?? true
    }

    func attach(to window: NSWindow) {
        guard observedWindow !== window else {
            refreshState(for: window)
            return
        }
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
        tokens.removeAll()
        observedWindow = window

        let nc = NotificationCenter.default
        let names: [(Notification.Name, Any?)] = [
            (NSWindow.didChangeOcclusionStateNotification, window),
            (NSWindow.willMiniaturizeNotification, window),
            (NSWindow.didDeminiaturizeNotification, window),
            (NSApplication.didHideNotification, NSApp),
            (NSApplication.didUnhideNotification, NSApp),
            (NSApplication.didBecomeActiveNotification, NSApp),
            (NSApplication.didResignActiveNotification, NSApp),
        ]
        for (name, sender) in names {
            let token = nc.addObserver(forName: name, object: sender, queue: .main) { [weak self, weak window] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if note.name == NSWindow.willMiniaturizeNotification {
                        self.isWindowVisible = false
                        return
                    }
                    self.refreshState(for: window)
                }
            }
            tokens.append(token)
        }
        refreshState(for: window)
    }

    private func refreshState(for window: NSWindow?) {
        if forceVisibleForScreenshot {
            if !isWindowVisible { isWindowVisible = true }
            isAppActive = NSApp?.isActive ?? true
            return
        }
        let appHidden = NSApp?.isHidden ?? false
        isAppActive = NSApp?.isActive ?? true
        guard let window else {
            isWindowVisible = !appHidden
            return
        }
        let visible = !appHidden
            && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
        if isWindowVisible != visible {
            isWindowVisible = visible
        }
    }
}
