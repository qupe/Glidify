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

    /// Store the previous window frame to restore when exiting mini player
    private var savedWindowFrame: NSRect?

    /// Wide enough for the whole bar, volume and time included.
    static let miniPlayerSize = NSSize(width: NowPlayingBarView.maxBarWidth, height: 96)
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
        withAnimation(.spring(response: 0.44, dampingFraction: 0.88)) {
            isFullScreenPlayer = true
        }
    }

    func exitFullScreenPlayer() {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.90)) {
            isFullScreenPlayer = false
        }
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
        guard let window = resolvedWindow() else { return }

        // Save current window frame before switching
        savedWindowFrame = window.frame

        isFullScreenPlayer = false
        // Set mini player mode FIRST so SwiftUI removes the navigation views
        // before we resize the window
        isMiniPlayerMode = true

        // Give SwiftUI a chance to update the view hierarchy
        Task { @MainActor [window] in
            // Remove resizable style
            window.styleMask.remove(.resizable)

            // Calculate new frame maintaining the same top-left position
            let currentFrame = window.frame
            let newHeight = Self.miniPlayerSize.height
            let newWidth = Self.miniPlayerSize.width
            let newOrigin = NSPoint(
                x: currentFrame.origin.x,
                y: currentFrame.origin.y + currentFrame.height - newHeight,
            )
            let newFrame = NSRect(origin: newOrigin, size: NSSize(width: newWidth, height: newHeight))

            window.setFrame(newFrame, display: true, animate: true)
        }
    }

    func exitMiniPlayerMode(window preferredWindow: NSWindow? = nil) {
        guard isMiniPlayerMode else { return }
        guard let window = resolvedWindow(preferred: preferredWindow) else { return }

        // Restore resizable style
        window.styleMask.insert(.resizable)

        // Restore previous frame or use default
        if let savedFrame = savedWindowFrame {
            // Maintain top-left position when restoring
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

        // Set mini player mode AFTER resizing so SwiftUI adds the navigation views
        // after the window is big enough to contain them
        isMiniPlayerMode = false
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
