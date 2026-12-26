//
//  PerfBenchRunner.swift
//  Glidify
//
//  Automated in-app full-screen performance benchmark triggered only via `--perf-bench`.
//  Opens in its own macOS Full Screen Space, exercises slow/fast scrolling across all tabs,
//  artist browsing, playback, inspector/sidebar toggles, FullScreen player, lyrics scrolling,
//  dual-subtitle toggle, and seeking — while recording real CADisplayLink FPS, 1% low,
//  RunLoop busy time, and Mach CPU/RAM.
//

#if DEBUG
import AppKit
import CoreFoundation
import Darwin.Mach
import Foundation
import QuartzCore
import SwiftUI

@MainActor
final class PerfBenchRunner: NSObject {
    static let isEnabled = CommandLine.arguments.contains("--perf-bench")
    static let isLyricsMode = CommandLine.arguments.contains("--perf-bench-lyrics")
    static let isReproMode = CommandLine.arguments.contains("--perf-repro-user")
    static let isAllMode = CommandLine.arguments.contains("--perf-bench-all")
    static let isPanelsMode = CommandLine.arguments.contains("--perf-bench-panels")
    static let isAdaptiveVerifyMode = CommandLine.arguments.contains("--verify-adaptive-layout")
    static let isScreenshotMode = CommandLine.arguments.contains("--capture-screenshots")
    static var screenshotOutputDir: String? {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--capture-screenshots"), args.indices.contains(idx + 1) else {
            return nil
        }
        return args[idx + 1]
    }
    static var active: PerfBenchRunner?

    private struct PhaseResult {
        let name: String
        let durationSec: Double
        let fps: Double
        let onePercentLow: Double
        let avgFrameMs: Double
        let p95FrameMs: Double
        let maxVsyncMs: Double
        let p95RunLoopMs: Double
        let maxRunLoopMs: Double
        let rlOver16: Int
        let rlOver33: Int
        let hitches: Int
        let freezes: Int
        let avgCPU: Double
        let avgMainCPU: Double
        let peakRAMMB: Double
        let sampleCount: Int
    }

    private var displayLink: CADisplayLink?
    private var runLoopObserver: CFRunLoopObserver?
    private var lastLinkTs: CFTimeInterval = 0
    private var expectedMs: Double = 16.67
    private var refreshHz: Int = 60
    private var rlTurnStart: CFTimeInterval = 0
    private var rlTurnStartCPUMs: Double = 0
    private var rlDiagCount = 0

    // Per-phase accumulators
    private var phaseVsyncMs: [Double] = []
    private var phaseRunLoopMs: [Double] = []
    private var phaseHitches = 0
    private var phaseFreezes = 0
    private var phaseMaxVsync: Double = 0
    private var phaseMaxRL: Double = 0
    private var phaseStartTs: CFTimeInterval = 0
    private var phaseCPUSamples: [(total: Double, main: Double, ram: Double)] = []
    private var cpuSamplerTask: Task<Void, Never>?
    private var results: [PhaseResult] = []
    private var isCollecting = false

    private static var logsDir: URL {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        let dir = lib.appendingPathComponent("Logs/Glidify", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func startIfRequested(
        store: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
    ) {
        guard (isEnabled || isLyricsMode || isReproMode || isAllMode || isPanelsMode || isAdaptiveVerifyMode || isScreenshotMode), active == nil else { return }
        let runner = PerfBenchRunner()
        active = runner
        if isScreenshotMode, let outDir = screenshotOutputDir {
            Task { @MainActor in
                await runner.runScreenshotCapture(
                    outDir: outDir,
                    store: store,
                    coordinator: coordinator,
                    windowState: windowState,
                    playbackViewModel: playbackViewModel,
                )
            }
            return
        }
        if isAdaptiveVerifyMode {
            Task { @MainActor in
                await runner.runAdaptiveVerify(store: store, coordinator: coordinator, windowState: windowState)
            }
            return
        }
        Task { @MainActor in
            await runner.run(
                store: store,
                coordinator: coordinator,
                windowState: windowState,
                playbackViewModel: playbackViewModel,
            )
        }
    }

    private func logProgress(_ line: String) {
        let url = Self.logsDir.appendingPathComponent("perf-bench-progress.log")
        let entry = "\(line)\n"
        if let data = entry.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func run(
        store: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
    ) async {
        let progressURL = Self.logsDir.appendingPathComponent("perf-bench-progress.log")
        try? FileManager.default.removeItem(at: progressURL)
        logProgress("START pid=\(ProcessInfo.processInfo.processIdentifier)")

        let savedHUD = DebugHUDPreferences.shared.isPerformanceHUDEnabled
        let savedSidebar = windowState.isSidebarVisible
        let savedInspector = windowState.isInspectorPresented
        let savedDual = LyricsPreferences.shared.dualSubtitlesEnabled
        if !Self.isReproMode && !Self.isAllMode && !Self.isPanelsMode {
            DebugHUDPreferences.shared.isPerformanceHUDEnabled = false
        } else {
            DebugHUDPreferences.shared.isPerformanceHUDEnabled = true
            DebugHUDPreferences.shared.isCollapsed = false
        }
        windowState.isFullScreenPlayer = false
        windowState.isSidebarVisible = true
        windowState.isInspectorPresented = Self.isReproMode || Self.isAllMode || Self.isPanelsMode

        // Wait for app window & populated home content (not just an empty first frame)
        for _ in 0 ..< 60 {
            if NSApp.mainWindow != nil, store.hasLoadedHome, !store.homeSections.isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(250))
        }

        // Open Glidify in its own dedicated macOS Full Screen Space (except repro mode, which keeps normal desktop window like the user trace)
        if let win = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if Self.isReproMode || Self.isAllMode || Self.isPanelsMode {
                if win.styleMask.contains(.fullScreen) {
                    win.toggleFullScreen(nil)
                    try? await Task.sleep(for: .milliseconds(900))
                }
                if let screen = win.screen ?? NSScreen.main {
                    let vis = screen.visibleFrame
                    let w = min(1440, vis.width - 24)
                    let h = min(900, vis.height - 24)
                    win.setFrame(NSRect(x: vis.midX - w / 2, y: vis.midY - h / 2, width: w, height: h), display: true)
                }
            } else if !win.styleMask.contains(.fullScreen) {
                win.toggleFullScreen(nil)
                try? await Task.sleep(for: .milliseconds(1200))
            } else if let screen = win.screen ?? NSScreen.main {
                win.setFrame(screen.visibleFrame, display: true)
            }
        }

        coordinator.selectNavigationItem(.startpage)
        try? await Task.sleep(for: .milliseconds(1200))

        attachTelemetry()

        if Self.isPanelsMode {
            await runPanelsSuite(store: store, coordinator: coordinator, windowState: windowState)
        } else if Self.isAllMode {
            await runAllFeaturesSuite(store: store, coordinator: coordinator, windowState: windowState, playbackViewModel: playbackViewModel)
        } else if Self.isReproMode {
            await runUserReproSuite(store: store, coordinator: coordinator, windowState: windowState, playbackViewModel: playbackViewModel)
        } else if Self.isLyricsMode {
            await runLyricsSuite(store: store, coordinator: coordinator, windowState: windowState, playbackViewModel: playbackViewModel)
        } else {
            await runFullSuite(store: store, coordinator: coordinator, windowState: windowState, playbackViewModel: playbackViewModel)
        }

        detachTelemetry()

        // Restore preferences before exiting cleanly
        windowState.isFullScreenPlayer = false
        windowState.isSidebarVisible = savedSidebar
        windowState.isInspectorPresented = savedInspector
        LyricsPreferences.shared.dualSubtitlesEnabled = savedDual
        DebugHUDPreferences.shared.isPerformanceHUDEnabled = savedHUD
        UserDefaults.standard.synchronize()

        let report = buildReport()
        let outName = Self.isAllMode
            ? "perf-bench-all-latest.txt"
            : (Self.isReproMode ? "perf-repro-user-latest.txt" : (Self.isLyricsMode ? "perf-bench-lyrics-latest.txt" : "perf-bench-latest.txt"))
        let outURL = Self.logsDir.appendingPathComponent(outName)
        try? report.write(to: outURL, atomically: true, encoding: .utf8)
        logProgress("DONE file=\(outURL.path)")

        try? await Task.sleep(for: .milliseconds(120))
        exit(0)
    }

    private func dumpWindowDiagnostics(tag: String) {
        guard let win = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first else {
            logProgress("DIAG \(tag) NO_WINDOW")
            return
        }
        let winID = win.windowNumber
        let frame = win.frame
        let contentSafe = win.contentView?.safeAreaInsets ?? NSEdgeInsetsZero
        var scrollInfo: [String] = []
        if let root = win.contentView {
            var svs: [NSScrollView] = []
            collectScrollViews(in: root, into: &svs)
            for (idx, sv) in svs.enumerated() where !sv.isHidden {
                let r = sv.convert(sv.bounds, to: nil)
                let docH = sv.documentView?.bounds.height ?? 0
                let topInset = sv.contentInsets.top
                let id = sv.accessibilityIdentifier()
                scrollInfo.append("sv\(idx)[\(id)]:(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))) docH=\(Int(docH)) topIn=\(Int(topInset))")
            }
        }
        var glassInfo: [String] = []
        var pocketInfo: [String] = []
        if let root = win.contentView {
            var stack = [root]
            while let v = stack.popLast() {
                let name = String(describing: type(of: v))
                if name.contains("Glass") || name.contains("VisualEffect") || name.contains("SafeArea") || name.contains("Backdrop") || name.contains("Pocket") || name.contains("Edge") || name.contains("DragNSView") {
                    let r = v.convert(v.bounds, to: nil)
                    let desc = "\(name)(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)) a=\(String(format: "%.2f", v.alphaValue)) h=\(v.isHidden ? 1 : 0))"
                    if name.contains("Pocket") || name.contains("Edge") {
                        pocketInfo.append(desc)
                    } else if glassInfo.count < 16 {
                        glassInfo.append(desc)
                    }
                }
                stack.append(contentsOf: v.subviews)
            }
        }
        logProgress("DIAG \(tag) winID=\(winID) frame=\(Int(frame.width))x\(Int(frame.height)) safeTop=\(Int(contentSafe.top)) pockets=[\(pocketInfo.joined(separator: ","))] fx=[\(glassInfo.joined(separator: ","))] scrolls=\(scrollInfo.joined(separator: ";"))")
    }

    private func ensureSyncedLyricsTrackPlaying(
        store: AppStore,
        playbackViewModel: PlaybackViewModel,
    ) async -> Track? {
        func checkLoadedSynced(_ track: Track) -> TrackLyrics? {
            if case let .loaded(lyrics) = LyricsStore.shared.state(for: track.id),
               lyrics.isSynced,
               lyrics.lines.count >= 8
            {
                return lyrics
            }
            return nil
        }

        if let current = playbackViewModel.currentTrack {
            await LyricsStore.shared.loadIfNeeded(
                trackId: current.id,
                imageURL: current.images.variants.first?.url,
                trackName: current.name,
                artistName: current.artistName,
                albumName: current.albumName,
                durationMs: current.durationMs,
            )
            if let lyrics = checkLoadedSynced(current) {
                if !playbackViewModel.isPlaying {
                    playbackViewModel.resume()
                    for _ in 0 ..< 24 {
                        if playbackViewModel.isPlaying { break }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                let startLine = lyrics.lines.first(where: { !$0.isInstrumental && $0.rawText.count > 12 }) ?? lyrics.lines[0]
                playbackViewModel.seek(to: UInt32(max(0, startLine.startTimeMs)))
                try? await Task.sleep(for: .milliseconds(900))
                logProgress("LYRICS_TRACK name=\"\(current.name)\" lines=\(lyrics.lines.count) hasWords=\(lyrics.lines.contains { !$0.words.isEmpty }) isPlaying=\(playbackViewModel.isPlaying)")
                return current
            }
        }

        let candidates = (store.favoriteTracks + Array(store.tracks.values.prefix(20)))
            .filter { $0.isPlayable }
        var tried = Set<String>()
        for candidate in candidates where tried.insert(candidate.id).inserted && tried.count <= 10 {
            await LyricsStore.shared.loadIfNeeded(
                trackId: candidate.id,
                imageURL: candidate.images.variants.first?.url,
                trackName: candidate.name,
                artistName: candidate.artistName,
                albumName: candidate.albumName,
                durationMs: candidate.durationMs,
            )
            if let lyrics = checkLoadedSynced(candidate) {
                await playbackViewModel.play(uri: candidate.uri)
                for _ in 0 ..< 24 {
                    if playbackViewModel.isPlaying { break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                let startLine = lyrics.lines.first(where: { !$0.isInstrumental && $0.rawText.count > 12 }) ?? lyrics.lines[0]
                playbackViewModel.seek(to: UInt32(max(0, startLine.startTimeMs)))
                try? await Task.sleep(for: .milliseconds(700))
                logProgress("LYRICS_TRACK name=\"\(candidate.name)\" lines=\(lyrics.lines.count) hasWords=\(lyrics.lines.contains { !$0.words.isEmpty }) isPlaying=\(playbackViewModel.isPlaying)")
                return candidate
            }
        }
        logProgress("LYRICS_TRACK NONE_FOUND fallbackCurrent=\"\(playbackViewModel.currentTrack?.name ?? "nil")\"")
        return playbackViewModel.currentTrack
    }

    private func runPanelsSuite(
        store _: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
    ) async {
        // Warm Albums & Startpage
        coordinator.selectNavigationItem(.albums)
        try? await Task.sleep(for: .milliseconds(1000))
        await measurePhase("panel_sidebar_albums") {
            for _ in 0 ..< 3 {
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(650))
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
        coordinator.selectNavigationItem(.startpage)
        try? await Task.sleep(for: .milliseconds(900))
        await measurePhase("panel_sidebar_start") {
            for _ in 0 ..< 3 {
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(650))
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
        await measurePhase("panel_inspector_start") {
            for _ in 0 ..< 3 {
                windowState.isInspectorPresented = false
                try? await Task.sleep(for: .milliseconds(650))
                windowState.isInspectorPresented = true
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
        coordinator.selectNavigationItem(.albums)
        try? await Task.sleep(for: .milliseconds(900))
        await measurePhase("panel_inspector_albums") {
            for _ in 0 ..< 3 {
                windowState.isInspectorPresented = false
                try? await Task.sleep(for: .milliseconds(650))
                windowState.isInspectorPresented = true
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
        await measurePhase("panel_2col_3col_churn") {
            let tabs: [NavigationItem] = [.startpage, .albums, .favorites, .artists, .startpage, .playlists, .queue, .albums]
            for tab in tabs {
                self.logProgress("  TAB -> \(tab.id)")
                coordinator.selectNavigationItem(tab)
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
        await measurePhase("panel_2col_3col_warm") {
            let tabs: [NavigationItem] = [.startpage, .albums, .favorites, .artists, .startpage, .playlists, .queue, .albums]
            for tab in tabs {
                self.logProgress("  TAB -> \(tab.id)")
                coordinator.selectNavigationItem(tab)
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
        await measurePhase("panel_start_resize_drag") {
            coordinator.selectNavigationItem(.startpage)
            try? await Task.sleep(for: .milliseconds(450))
            if let win = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
                let orig = win.frame
                let deltas = Array(stride(from: CGFloat(0), through: -420, by: -35))
                    + Array(stride(from: CGFloat(-385), through: 0, by: 35))
                for dw in deltas {
                    let target = NSRect(x: orig.minX, y: orig.minY, width: max(860, orig.width + dw), height: orig.height)
                    win.setFrame(target, display: true, animate: false)
                    try? await Task.sleep(for: .milliseconds(18))
                }
                win.setFrame(orig, display: true, animate: false)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        await measurePhase("panel_albums_resize_drag") {
            coordinator.selectNavigationItem(.albums)
            try? await Task.sleep(for: .milliseconds(450))
            if let win = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
                let orig = win.frame
                let deltas = Array(stride(from: CGFloat(0), through: -350, by: -35))
                    + Array(stride(from: CGFloat(-315), through: 0, by: 35))
                for dw in deltas {
                    let target = NSRect(x: orig.minX, y: orig.minY, width: max(860, orig.width + dw), height: orig.height)
                    win.setFrame(target, display: true, animate: false)
                    try? await Task.sleep(for: .milliseconds(18))
                }
                win.setFrame(orig, display: true, animate: false)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func runAllFeaturesSuite(
        store: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
    ) async {
        // Ensure playback starts paused for deterministic cold tab-open measurements.
        if playbackViewModel.isPlaying {
            playbackViewModel.pause()
            try? await Task.sleep(for: .milliseconds(500))
        }
        LyricsPreferences.shared.dualSubtitlesEnabled = false

        // 1. Startpage (idle + slow/fast scroll)
        await measurePhase("all_start_idle") {
            try? await Task.sleep(for: .milliseconds(2500))
        }
        await measurePhase("all_start_scroll_s") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 5)
        }
        await measurePhase("all_start_scroll_f") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 40)
        }

        // 2. Search navigation + query switch + scroll
        await measurePhase("all_search_open") {
            coordinator.navigateToSearchResults(query: "radiohead")
            try? await Task.sleep(for: .milliseconds(2500))
        }
        await measurePhase("all_search_scroll") {
            await self.driveScroll(zone: .body, durationSec: 2.2, stepPx: 22)
        }
        await measurePhase("all_search_query2") {
            coordinator.navigateToSearchResults(query: "deftones")
            try? await Task.sleep(for: .milliseconds(2500))
        }

        // 3. Favorites (open + wait + slow/fast scroll)
        await measurePhase("all_favorites_open") {
            coordinator.selectNavigationItem(.favorites)
            try? await Task.sleep(for: .milliseconds(2500))
        }
        try? await Task.sleep(for: .milliseconds(1500))
        logProgress("FAV_STATE count=\(store.favoriteTracks.count) hasMore=\(store.favoritesPagination.hasMore) total=\(store.favoritesPagination.total)")
        await measurePhase("all_favorites_scr_s") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 6)
        }
        await measurePhase("all_favorites_scr_f") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 42)
        }

        // 4. Playlists (open + switch + left/body scroll)
        let playlistIds = Array(store.userPlaylistIds.prefix(3))
        await measurePhase("all_playlists_open") {
            coordinator.selectNavigationItem(.playlists)
            try? await Task.sleep(for: .milliseconds(2500))
        }
        await measurePhase("all_playlists_switch") {
            for pid in playlistIds {
                coordinator.navigateToPlaylistSection(playlistId: pid)
                try? await Task.sleep(for: .milliseconds(1100))
            }
        }
        await measurePhase("all_playlists_l_scr") {
            await self.driveScroll(zone: .left, durationSec: 2.2, stepPx: 20)
        }
        await measurePhase("all_playlists_b_scr") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 30)
        }

        // 5. Albums (open + switch + left/body scroll)
        let albumIds = Array(store.userAlbumIds.prefix(3))
        await measurePhase("all_albums_open") {
            coordinator.selectNavigationItem(.albums)
            try? await Task.sleep(for: .milliseconds(2500))
        }
        await measurePhase("all_albums_switch") {
            for aid in albumIds {
                coordinator.navigateToAlbumSection(albumId: aid)
                try? await Task.sleep(for: .milliseconds(1100))
            }
        }
        await measurePhase("all_albums_l_scr") {
            await self.driveScroll(zone: .left, durationSec: 2.2, stepPx: 22)
        }
        await measurePhase("all_albums_b_scr") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 28)
        }

        // 6. Artists (open + switch + discography scroll)
        await measurePhase("all_artists_open") {
            coordinator.selectNavigationItem(.artists)
            for _ in 0 ..< 16 {
                if !store.userArtistIds.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? await Task.sleep(for: .milliseconds(1200))
        }
        let artistIds = Array(store.userArtistIds.prefix(2))
        await measurePhase("all_artists_switch") {
            if artistIds.isEmpty {
                try? await Task.sleep(for: .milliseconds(800))
            } else {
                for aid in artistIds {
                    coordinator.navigateToArtistSection(artistId: aid)
                    try? await Task.sleep(for: .milliseconds(1500))
                }
            }
        }
        await measurePhase("all_artists_scroll") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 24)
        }

        // 7. Queue, Speakers, Profile
        await measurePhase("all_queue_open") {
            coordinator.selectNavigationItem(.queue)
            try? await Task.sleep(for: .milliseconds(2000))
        }
        await measurePhase("all_queue_scroll") {
            await self.driveScroll(zone: .body, durationSec: 2.0, stepPx: 24)
        }
        await measurePhase("all_speakers_open") {
            coordinator.selectNavigationItem(.speakers)
            try? await Task.sleep(for: .milliseconds(2000))
        }
        await measurePhase("all_profile_open") {
            coordinator.selectNavigationItem(.profile)
            try? await Task.sleep(for: .milliseconds(2000))
        }

        // 8. History Back / Forward
        await measurePhase("all_history_nav") {
            for _ in 0 ..< 4 {
                coordinator.navigateBackward()
                try? await Task.sleep(for: .milliseconds(700))
            }
            for _ in 0 ..< 4 {
                coordinator.navigateForward()
                try? await Task.sleep(for: .milliseconds(700))
            }
        }

        // 9. Sidebar collapse/expand on Albums & Startpage
        coordinator.selectNavigationItem(.albums)
        try? await Task.sleep(for: .milliseconds(1000))
        await measurePhase("all_sidebar_albums") {
            for _ in 0 ..< 3 {
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(650))
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(650))
            }
        }
        coordinator.selectNavigationItem(.startpage)
        try? await Task.sleep(for: .milliseconds(900))
        await measurePhase("all_sidebar_start") {
            for _ in 0 ..< 2 {
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(650))
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(650))
            }
        }

        // 10. Inspector toggle (paused)
        await measurePhase("all_inspector_tog") {
            for _ in 0 ..< 2 {
                windowState.isInspectorPresented = false
                try? await Task.sleep(for: .milliseconds(650))
                windowState.isInspectorPresented = true
                try? await Task.sleep(for: .milliseconds(650))
            }
        }

        // 11. Settings window open & close (preserve main window focus!)
        let benchMainWindow = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible })
        await measurePhase("all_settings_open") {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            try? await Task.sleep(for: .milliseconds(1600))
            for win in NSApp.windows where win !== benchMainWindow && win.isVisible && win.level == .normal {
                win.close()
            }
            benchMainWindow?.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(700))
        }

        // 12. Window live resize (realistic continuous drag sweeps across column thresholds)
        await measurePhase("all_window_resize") {
            if let win = benchMainWindow ?? NSApp.mainWindow ?? NSApp.windows.first {
                let orig = win.frame
                coordinator.selectNavigationItem(.startpage)
                try? await Task.sleep(for: .milliseconds(450))
                let deltas = Array(stride(from: CGFloat(0), through: -420, by: -35))
                    + Array(stride(from: CGFloat(-385), through: 0, by: 35))
                for dw in deltas {
                    let target = NSRect(x: orig.minX, y: orig.minY, width: max(860, orig.width + dw), height: max(640, orig.height + dw * 0.2))
                    win.setFrame(target, display: true, animate: false)
                    try? await Task.sleep(for: .milliseconds(18))
                }
                win.setFrame(orig, display: true, animate: false)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        await measurePhase("all_albums_resize") {
            if let win = benchMainWindow ?? NSApp.mainWindow ?? NSApp.windows.first {
                let orig = win.frame
                coordinator.selectNavigationItem(.albums)
                try? await Task.sleep(for: .milliseconds(450))
                let deltas = Array(stride(from: CGFloat(0), through: -350, by: -35))
                    + Array(stride(from: CGFloat(-315), through: 0, by: 35))
                for dw in deltas {
                    let target = NSRect(x: orig.minX, y: orig.minY, width: max(860, orig.width + dw), height: orig.height)
                    win.setFrame(target, display: true, animate: false)
                    try? await Task.sleep(for: .milliseconds(18))
                }
                win.setFrame(orig, display: true, animate: false)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }

        // 13. HUD collapse/expand toggle
        await measurePhase("all_hud_toggle") {
            DebugHUDPreferences.shared.isCollapsed = true
            try? await Task.sleep(for: .milliseconds(800))
            DebugHUDPreferences.shared.isCollapsed = false
            try? await Task.sleep(for: .milliseconds(800))
            DebugHUDPreferences.shared.isPerformanceHUDEnabled = false
            try? await Task.sleep(for: .milliseconds(800))
            DebugHUDPreferences.shared.isPerformanceHUDEnabled = true
            try? await Task.sleep(for: .milliseconds(800))
        }

        // 14. Active playback across tabs (with Inspector + HUD ON)
        let activeTrack = await ensureSyncedLyricsTrackPlaying(store: store, playbackViewModel: playbackViewModel)
        if !playbackViewModel.isPlaying {
            playbackViewModel.resume()
            for _ in 0 ..< 24 {
                if playbackViewModel.isPlaying { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let activeLyrics: TrackLyrics? = activeTrack.flatMap {
            if case let .loaded(l) = LyricsStore.shared.state(for: $0.id) { return l }
            return nil
        }

        await measurePhase("all_play_albums") {
            coordinator.selectNavigationItem(.albums)
            try? await Task.sleep(for: .milliseconds(3500))
        }
        await measurePhase("all_play_startpage") {
            coordinator.selectNavigationItem(.startpage)
            try? await Task.sleep(for: .milliseconds(3500))
        }
        await measurePhase("all_play_tab_churn") {
            let tabs: [NavigationItem] = [.favorites, .playlists, .albums, .artists, .queue, .speakers, .startpage]
            for tab in tabs {
                coordinator.selectNavigationItem(tab)
                try? await Task.sleep(for: .milliseconds(900))
            }
        }
        await measurePhase("all_play_insp_dual") {
            LyricsPreferences.shared.dualSubtitlesEnabled = true
            try? await Task.sleep(for: .milliseconds(4500))
        }
        LyricsPreferences.shared.dualSubtitlesEnabled = false
        try? await Task.sleep(for: .milliseconds(500))

        // 15. FullScreen player: open, play, seek, scroll, dual ON/OFF, beat pulse toggle, track switch, close
        await measurePhase("all_fs_open") {
            windowState.isFullScreenPlayer = true
            try? await Task.sleep(for: .milliseconds(1600))
        }
        await measurePhase("all_fs_playing") {
            try? await Task.sleep(for: .milliseconds(6000))
        }
        await measurePhase("all_fs_seek_lines") {
            if let lyrics = activeLyrics, lyrics.isSynced, lyrics.lines.count > 10 {
                for idx in [lyrics.lines.count / 5, lyrics.lines.count / 2, (lyrics.lines.count * 4) / 5] {
                    let target = lyrics.lines[min(idx, lyrics.lines.count - 1)]
                    playbackViewModel.seek(to: UInt32(max(0, target.startTimeMs)))
                    try? await Task.sleep(for: .milliseconds(1200))
                }
            } else {
                try? await Task.sleep(for: .milliseconds(2500))
            }
        }
        await measurePhase("all_fs_lyr_scr_s") {
            await self.driveScroll(zone: .right, durationSec: 2.5, stepPx: 5)
        }
        await measurePhase("all_fs_lyr_scr_f") {
            await self.driveScroll(zone: .right, durationSec: 2.5, stepPx: 34)
        }
        await measurePhase("all_fs_dual_on") {
            LyricsPreferences.shared.dualSubtitlesEnabled = true
            try? await Task.sleep(for: .milliseconds(5500))
        }
        await measurePhase("all_fs_dual_scr") {
            await self.driveScroll(zone: .right, durationSec: 2.5, stepPx: 18)
        }
        await measurePhase("all_fs_dual_off") {
            LyricsPreferences.shared.dualSubtitlesEnabled = false
            try? await Task.sleep(for: .milliseconds(3000))
        }
        await measurePhase("all_fs_beat_toggle") {
            let key = "fullScreenBeatPulse"
            let prev = UserDefaults.standard.bool(forKey: key)
            UserDefaults.standard.set(!prev, forKey: key)
            try? await Task.sleep(for: .milliseconds(1400))
            UserDefaults.standard.set(prev, forKey: key)
            try? await Task.sleep(for: .milliseconds(1400))
        }
        await measurePhase("all_fs_track_switch") {
            if playbackViewModel.hasNext {
                playbackViewModel.next()
                try? await Task.sleep(for: .milliseconds(3500))
            }
            playbackViewModel.previous()
            try? await Task.sleep(for: .milliseconds(3500))
        }
        await measurePhase("all_fs_close") {
            windowState.isFullScreenPlayer = false
            try? await Task.sleep(for: .milliseconds(1800))
        }
        await measurePhase("all_pause_recovery") {
            playbackViewModel.pause()
            try? await Task.sleep(for: .milliseconds(2500))
        }
    }

    private func runUserReproSuite(
        store: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
    ) async {
        // Exact repro of perf-trace-20261218-232554: normal desktop window + expanded HUD + Inspector + playing track + FullScreen + dual toggle
        if let firstAlbum = store.userAlbumIds.first {
            coordinator.navigateToAlbumSection(albumId: firstAlbum)
        } else {
            coordinator.selectNavigationItem(.albums)
        }
        windowState.isInspectorPresented = true
        LyricsPreferences.shared.dualSubtitlesEnabled = false
        try? await Task.sleep(for: .milliseconds(1500))

        await measurePhase("repro_albums_paused") {
            try? await Task.sleep(for: .milliseconds(2500))
        }

        _ = await ensureSyncedLyricsTrackPlaying(store: store, playbackViewModel: playbackViewModel)

        await measurePhase("repro_albums_playing") {
            if !playbackViewModel.isPlaying {
                playbackViewModel.resume()
                for _ in 0 ..< 20 {
                    if playbackViewModel.isPlaying { break }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            self.logProgress("SAMPLE_MARKER repro_albums_playing isPlaying=\(playbackViewModel.isPlaying)")
            try? await Task.sleep(for: .milliseconds(5000))
        }

        await measurePhase("repro_fs_playing_hud_on") {
            windowState.isFullScreenPlayer = true
            try? await Task.sleep(for: .milliseconds(1200))
            self.logProgress("SAMPLE_MARKER repro_fs_playing")
            try? await Task.sleep(for: .milliseconds(5000))
        }

        await measurePhase("repro_fs_playing_hud_off") {
            DebugHUDPreferences.shared.isPerformanceHUDEnabled = false
            try? await Task.sleep(for: .milliseconds(4500))
        }

        await measurePhase("repro_fs_dual_on_nohud") {
            LyricsPreferences.shared.dualSubtitlesEnabled = true
            try? await Task.sleep(for: .milliseconds(5000))
        }

        await measurePhase("repro_fs_dual_off_nohud") {
            LyricsPreferences.shared.dualSubtitlesEnabled = false
            try? await Task.sleep(for: .milliseconds(3500))
        }

        await measurePhase("repro_albums_after_fs") {
            DebugHUDPreferences.shared.isPerformanceHUDEnabled = true
            windowState.isFullScreenPlayer = false
            try? await Task.sleep(for: .milliseconds(4500))
        }

        await measurePhase("repro_albums_paused_end") {
            playbackViewModel.pause()
            try? await Task.sleep(for: .milliseconds(3000))
        }

        // Also compare Favorites vs Playlists vs Startpage pocket state right after scrolling
        coordinator.selectNavigationItem(.favorites)
        try? await Task.sleep(for: .milliseconds(3000))
        await measurePhase("repro_favorites_scroll") {
            await self.driveScroll(zone: .body, durationSec: 1.8, stepPx: 14)
            try? await Task.sleep(for: .milliseconds(400))
            self.dumpWindowDiagnostics(tag: "repro_favorites_scrolled")
        }
    }

    private func runLyricsSuite(
        store: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
    ) async {
        // 0. Inspect Favorites vs Startpage vs Playlists topbar & scroll pockets
        self.dumpWindowDiagnostics(tag: "startpage_top")
        await measurePhase("favorites_top_inspect") {
            coordinator.selectNavigationItem(.favorites)
            try? await Task.sleep(for: .milliseconds(1500))
            self.dumpWindowDiagnostics(tag: "favorites_top")
        }
        await measurePhase("favorites_scrolled_inspect") {
            await self.driveScroll(zone: .body, durationSec: 1.5, stepPx: 14)
            self.dumpWindowDiagnostics(tag: "favorites_scrolled")
        }
        coordinator.selectNavigationItem(.playlists)
        try? await Task.sleep(for: .milliseconds(1000))
        self.dumpWindowDiagnostics(tag: "playlists_top")

        // 1. Ensure a track with synced lyrics is actively playing
        coordinator.selectNavigationItem(.startpage)
        LyricsPreferences.shared.dualSubtitlesEnabled = false
        windowState.isFullScreenPlayer = false
        windowState.isInspectorPresented = false
        try? await Task.sleep(for: .milliseconds(500))

        let activeTrack = await ensureSyncedLyricsTrackPlaying(store: store, playbackViewModel: playbackViewModel)
        let activeLyrics: TrackLyrics? = activeTrack.flatMap {
            if case let .loaded(l) = LyricsStore.shared.state(for: $0.id) { return l }
            return nil
        }

        // 2. Right Inspector Lyrics while playing (dual OFF)
        await measurePhase("lyrics_inspector_playing") {
            windowState.isInspectorPresented = true
            try? await Task.sleep(for: .milliseconds(7000))
        }
        windowState.isInspectorPresented = false
        try? await Task.sleep(for: .milliseconds(400))

        // 3. FullScreen Lyrics playing (dual OFF) — let lines auto-advance naturally
        await measurePhase("lyrics_fs_open") {
            windowState.isFullScreenPlayer = true
            try? await Task.sleep(for: .milliseconds(1500))
            self.dumpWindowDiagnostics(tag: "fullscreen_dual_off")
        }
        await measurePhase("lyrics_fs_playing") {
            self.logProgress("SAMPLE_MARKER lyrics_fs_playing_start")
            try? await Task.sleep(for: .milliseconds(8000))
            self.logProgress("SAMPLE_MARKER lyrics_fs_playing_end")
        }

        // 4. Seek across multiple synced lines while playing
        await measurePhase("lyrics_fs_seek_lines") {
            if let lyrics = activeLyrics, lyrics.isSynced, lyrics.lines.count > 10 {
                let targets = [lyrics.lines.count / 4, lyrics.lines.count / 2, (lyrics.lines.count * 3) / 4]
                for idx in targets {
                    let target = lyrics.lines[min(idx, lyrics.lines.count - 1)]
                    playbackViewModel.seek(to: UInt32(max(0, target.startTimeMs)))
                    try? await Task.sleep(for: .milliseconds(1200))
                }
            } else {
                try? await Task.sleep(for: .milliseconds(2000))
            }
        }

        // 5. Auto-switch track while FullScreen Lyrics is visible and playing
        await measurePhase("lyrics_fs_auto_switch") {
            if let dur = playbackViewModel.displayedDurationMs, dur > 5000 {
                // Jump near track end to trigger real auto-advance if possible, otherwise call next()
                playbackViewModel.seek(to: dur - 2200)
                try? await Task.sleep(for: .milliseconds(3600))
            }
            if playbackViewModel.currentTrack?.id == activeTrack?.id, playbackViewModel.hasNext {
                playbackViewModel.next()
                try? await Task.sleep(for: .milliseconds(2800))
            }
            self.logProgress("AFTER_SWITCH track=\"\(playbackViewModel.currentTrack?.name ?? "nil")\" isPlaying=\(playbackViewModel.isPlaying)")
        }

        // Re-load lyrics for the new track (and wait briefly so auto-switch settles)
        if let switched = playbackViewModel.currentTrack {
            await LyricsStore.shared.loadIfNeeded(
                trackId: switched.id,
                imageURL: switched.images.variants.first?.url,
                trackName: switched.name,
                artistName: switched.artistName,
                albumName: switched.albumName,
                durationMs: switched.durationMs,
            )
            if case let .loaded(l) = LyricsStore.shared.state(for: switched.id),
               let firstWordLine = l.lines.first(where: { !$0.isInstrumental && $0.rawText.count > 10 })
            {
                playbackViewModel.seek(to: UInt32(max(0, firstWordLine.startTimeMs)))
                try? await Task.sleep(for: .milliseconds(700))
            }
        }

        // 6. Toggle Dual Subtitles ON while playing
        await measurePhase("lyrics_dual_enable") {
            LyricsPreferences.shared.dualSubtitlesEnabled = true
            try? await Task.sleep(for: .milliseconds(4500))
            self.dumpWindowDiagnostics(tag: "fullscreen_dual_on")
        }

        // 7. FullScreen Lyrics playing WITH Dual Subtitles ON (auto-advancing lines)
        await measurePhase("lyrics_fs_dual_playing") {
            self.logProgress("SAMPLE_MARKER lyrics_fs_dual_playing_start")
            try? await Task.sleep(for: .milliseconds(8000))
            self.logProgress("SAMPLE_MARKER lyrics_fs_dual_playing_end")
        }

        // 8. Scroll Lyrics WITH Dual Subtitles ON while playing
        await measurePhase("lyrics_fs_dual_scroll") {
            await self.driveScroll(zone: .right, durationSec: 2.5, stepPx: 14)
        }

        // 9. Toggle Dual Subtitles OFF while playing
        await measurePhase("lyrics_dual_disable") {
            LyricsPreferences.shared.dualSubtitlesEnabled = false
            try? await Task.sleep(for: .milliseconds(2200))
        }

        // 10. Inspector Lyrics playing WITH Dual Subtitles ON
        windowState.isFullScreenPlayer = false
        try? await Task.sleep(for: .milliseconds(600))
        await measurePhase("lyrics_insp_dual_play") {
            LyricsPreferences.shared.dualSubtitlesEnabled = true
            windowState.isInspectorPresented = true
            try? await Task.sleep(for: .milliseconds(6500))
        }
    }

    private func runFullSuite(
        store: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
    ) async {

        // 1. Startpage idle + slow/fast scroll
        await measurePhase("startpage_idle") {
            try? await Task.sleep(for: .milliseconds(2000))
        }
        await measurePhase("startpage_scroll_slow") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 5)
        }
        await measurePhase("startpage_scroll_fast") {
            await self.driveScroll(zone: .body, durationSec: 2.5, stepPx: 38)
        }

        // 2. Favorites slow/fast scroll
        await measurePhase("favorites_nav") {
            coordinator.selectNavigationItem(.favorites)
            try? await Task.sleep(for: .milliseconds(1400))
        }
        await measurePhase("favorites_scroll_slow") {
            await self.driveScroll(zone: .body, durationSec: 2.0, stepPx: 6)
        }
        await measurePhase("favorites_scroll_fast") {
            await self.driveScroll(zone: .body, durationSec: 2.0, stepPx: 42)
        }

        // 3. Playlists nav + left/right slow & fast scroll
        await measurePhase("playlists_nav") {
            coordinator.selectNavigationItem(.playlists)
            try? await Task.sleep(for: .milliseconds(1800))
        }
        await measurePhase("playlists_left_slow") {
            await self.driveScroll(zone: .left, durationSec: 2.2, stepPx: 5)
        }
        await measurePhase("playlists_left_fast") {
            await self.driveScroll(zone: .left, durationSec: 2.2, stepPx: 32)
        }
        await measurePhase("playlists_body_slow") {
            await self.driveScroll(zone: .body, durationSec: 2.2, stepPx: 6)
        }
        await measurePhase("playlists_body_fast") {
            await self.driveScroll(zone: .body, durationSec: 2.2, stepPx: 42)
        }

        // 4. Albums nav + slow/fast scroll
        await measurePhase("albums_nav") {
            coordinator.selectNavigationItem(.albums)
            try? await Task.sleep(for: .milliseconds(1400))
        }
        await measurePhase("albums_scroll_slow") {
            await self.driveScroll(zone: .body, durationSec: 2.0, stepPx: 5)
        }
        await measurePhase("albums_scroll_fast") {
            await self.driveScroll(zone: .body, durationSec: 2.0, stepPx: 36)
        }

        // 5. Artists browse (open an artist & scroll discography)
        await measurePhase("artists_nav_scroll") {
            coordinator.selectNavigationItem(.artists)
            try? await Task.sleep(for: .milliseconds(1200))
            if let firstArtistId = store.userArtistIds.first {
                coordinator.navigateToArtistSection(artistId: firstArtistId)
                try? await Task.sleep(for: .milliseconds(900))
            }
            await self.driveScroll(zone: .body, durationSec: 2.2, stepPx: 24)
        }

        // 6. Queue, Speakers, Inspector & Sidebar stress
        await measurePhase("queue_and_speakers") {
            coordinator.selectNavigationItem(.queue)
            try? await Task.sleep(for: .milliseconds(900))
            coordinator.selectNavigationItem(.speakers)
            try? await Task.sleep(for: .milliseconds(900))
        }
        coordinator.selectNavigationItem(.startpage)
        try? await Task.sleep(for: .milliseconds(600))

        await measurePhase("inspector_toggle") {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                windowState.isInspectorPresented = true
            }
            try? await Task.sleep(for: .milliseconds(900))
            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                windowState.isInspectorPresented = false
            }
            try? await Task.sleep(for: .milliseconds(900))
        }

        await measurePhase("sidebar_toggle") {
            for _ in 0 ..< 2 {
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(700))
                windowState.toggleSidebar()
                try? await Task.sleep(for: .milliseconds(700))
            }
        }

        // 7. Real playback check (play a track if nothing is currently playing)
        if playbackViewModel.currentTrack == nil, let sampleTrack = store.tracks.values.first(where: { $0.isPlayable }) {
            await playbackViewModel.play(uri: sampleTrack.uri)
            try? await Task.sleep(for: .milliseconds(1500))
        } else if !playbackViewModel.isPlaying, playbackViewModel.currentTrack != nil {
            playbackViewModel.resume()
            try? await Task.sleep(for: .milliseconds(800))
        }

        // 8. FullScreen player: open, steady animation, lyrics scroll (slow & fast), dual subtitles toggle, seek, close
        await measurePhase("fullscreen_open_idle") {
            windowState.isFullScreenPlayer = true
            try? await Task.sleep(for: .milliseconds(3500))
        }
        await measurePhase("fullscreen_lyrics_slow") {
            await self.driveScroll(zone: .right, durationSec: 2.2, stepPx: 5)
        }
        await measurePhase("fullscreen_lyrics_fast") {
            await self.driveScroll(zone: .right, durationSec: 2.2, stepPx: 30)
        }
        await measurePhase("fullscreen_dual_toggle") {
            LyricsPreferences.shared.dualSubtitlesEnabled.toggle()
            try? await Task.sleep(for: .milliseconds(950))
            LyricsPreferences.shared.dualSubtitlesEnabled.toggle()
            try? await Task.sleep(for: .milliseconds(950))
        }
        await measurePhase("fullscreen_lyric_seek") {
            if let track = playbackViewModel.currentTrack,
               case let .loaded(lyrics) = LyricsStore.shared.state(for: track.id),
               lyrics.isSynced,
               lyrics.lines.count > 6
            {
                let targetLine = lyrics.lines[lyrics.lines.count / 2]
                playbackViewModel.seek(to: UInt32(max(0, targetLine.startTimeMs)))
                try? await Task.sleep(for: .milliseconds(900))
                let nextLine = lyrics.lines[min(lyrics.lines.count - 1, lyrics.lines.count / 2 + 4)]
                playbackViewModel.seek(to: UInt32(max(0, nextLine.startTimeMs)))
                try? await Task.sleep(for: .milliseconds(900))
            } else {
                try? await Task.sleep(for: .milliseconds(1200))
            }
        }
        await measurePhase("fullscreen_close") {
            windowState.isFullScreenPlayer = false
            try? await Task.sleep(for: .milliseconds(1200))
        }
    }

    private enum ScrollZone { case left, body, right }

    private func driveScroll(zone: ScrollZone, durationSec: Double, stepPx: CGFloat) async {
        guard let win = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first,
              let root = win.contentView
        else {
            try? await Task.sleep(for: .seconds(durationSec))
            return
        }

        var scrollViews: [NSScrollView] = []
        collectScrollViews(in: root, into: &scrollViews)
        let candidates = scrollViews.filter { sv in
            guard !sv.isHidden, sv.window != nil,
                  let doc = sv.documentView
            else { return false }
            return doc.bounds.height > sv.contentView.bounds.height + 24
        }

        let winW = max(1, win.frame.width)
        var bestSV: NSScrollView?
        var bestScore: CGFloat = -1
        for sv in candidates {
            let rect = sv.convert(sv.bounds, to: nil)
            let midX = rect.midX
            let matchZone: Bool = switch zone {
            case .left: midX < min(360, winW * 0.28)
            case .right: midX > winW * 0.45
            case .body: midX >= min(360, winW * 0.28) && midX <= winW * 0.88
            }
            let area = rect.width * rect.height
            let score = (matchZone ? 10_000_000 : 0) + area
            if score > bestScore {
                bestScore = score
                bestSV = sv
            }
        }

        guard let sv = bestSV, let doc = sv.documentView else {
            logProgress("SCROLL_MISS zone=\(zone) candidates=\(candidates.count)")
            try? await Task.sleep(for: .seconds(durationSec))
            return
        }
        let maxY = max(1, doc.bounds.height - sv.contentView.bounds.height)
        logProgress("SCROLL_HIT zone=\(zone) docH=\(Int(doc.bounds.height)) viewH=\(Int(sv.contentView.bounds.height)) maxY=\(Int(maxY))")

        // Engage cursor-rect lock just like live trackpad scrolling does
        ScrollCursorLock.shared.setScrolling(true, key: ObjectIdentifier(sv), window: win)
        defer {
            ScrollCursorLock.shared.setScrolling(false, key: ObjectIdentifier(sv), window: win)
        }

        var y: CGFloat = sv.contentView.bounds.origin.y
        var dir: CGFloat = 1
        let start = CACurrentMediaTime()
        var nextTick = start
        while CACurrentMediaTime() - start < durationSec {
            y += dir * stepPx
            if y >= maxY {
                y = maxY
                dir = -1
            } else if y <= 0 {
                y = 0
                dir = 1
            }
            sv.contentView.scroll(to: NSPoint(x: 0, y: y))
            sv.reflectScrolledClipView(sv.contentView)
            nextTick += 1.0 / 60.0
            let sleepSec = max(0.004, nextTick - CACurrentMediaTime())
            try? await Task.sleep(for: .nanoseconds(Int64(sleepSec * 1_000_000_000)))
        }
    }

    private func collectScrollViews(in view: NSView, into out: inout [NSScrollView]) {
        if let sv = view as? NSScrollView {
            out.append(sv)
        }
        for sub in view.subviews {
            collectScrollViews(in: sub, into: &out)
        }
    }

    private func attachTelemetry() {
        let link = (NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first)?
            .displayLink(target: self, selector: #selector(onDisplayLink(_:)))
            ?? NSScreen.main?.displayLink(target: self, selector: #selector(onDisplayLink(_:)))
        if let link {
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        lastLinkTs = 0

        let obs = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity([.beforeTimers, .beforeSources, .afterWaiting, .beforeWaiting]).rawValue,
            true,
            0,
        ) { [weak self] _, activity in
            guard let self else { return }
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated {
                self.onRunLoop(activity, now: now)
            }
        }
        if let obs {
            CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
            runLoopObserver = obs
        }
    }

    private func detachTelemetry() {
        displayLink?.invalidate()
        displayLink = nil
        if let obs = runLoopObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), obs, .commonModes)
            runLoopObserver = nil
        }
        cpuSamplerTask?.cancel()
        cpuSamplerTask = nil
    }

    private func measurePhase(_ name: String, body: () async -> Void) async {
        phaseVsyncMs.removeAll(keepingCapacity: true)
        phaseRunLoopMs.removeAll(keepingCapacity: true)
        phaseCPUSamples.removeAll(keepingCapacity: true)
        phaseHitches = 0
        phaseFreezes = 0
        phaseMaxVsync = 0
        phaseMaxRL = 0
        phaseStartTs = CACurrentMediaTime()
        lastLinkTs = 0
        rlTurnStart = 0
        rlDiagCount = 0
        isCollecting = true
        logProgress("PHASE \(name)")
        HostLayoutProfiler.reset()
        HostLayoutProfiler.enabled = true

        cpuSamplerTask?.cancel()
        cpuSamplerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.isCollecting else { break }
                self.phaseCPUSamples.append(Self.sampleProcess())
            }
        }

        await body()

        isCollecting = false
        cpuSamplerTask?.cancel()
        let elapsed = max(0.01, CACurrentMediaTime() - phaseStartTs)
        let samples = phaseVsyncMs.sorted()
        let avgMs = samples.isEmpty ? 0 : samples.reduce(0, +) / Double(samples.count)
        let fps = avgMs > 0 ? min(Double(refreshHz), 1000.0 / avgMs) : 0
        let p95Ms = samples.isEmpty ? 0 : samples[min(samples.count - 1, Int(Double(samples.count - 1) * 0.95))]
        let slowCount = max(1, samples.count / 50)
        let slowAvg = samples.isEmpty ? 0 : samples.suffix(slowCount).reduce(0, +) / Double(min(slowCount, samples.count))
        let onePctLow = slowAvg > 0 ? min(Double(refreshHz), 1000.0 / slowAvg) : 0

        let avgCPU = phaseCPUSamples.isEmpty ? 0 : phaseCPUSamples.map(\.total).reduce(0, +) / Double(phaseCPUSamples.count)
        let avgMain = phaseCPUSamples.isEmpty ? 0 : phaseCPUSamples.map(\.main).reduce(0, +) / Double(phaseCPUSamples.count)
        let peakRAM = phaseCPUSamples.map(\.ram).max() ?? 0

        let rlSamples = phaseRunLoopMs.sorted()
        let p95RL = rlSamples.isEmpty ? 0 : rlSamples[min(rlSamples.count - 1, Int(Double(rlSamples.count - 1) * 0.95))]
        let rlOver16 = rlSamples.filter { $0 >= 16.0 }.count
        let rlOver33 = rlSamples.filter { $0 >= 33.0 }.count

        let res = PhaseResult(
            name: name,
            durationSec: elapsed,
            fps: fps,
            onePercentLow: onePctLow,
            avgFrameMs: avgMs,
            p95FrameMs: p95Ms,
            maxVsyncMs: phaseMaxVsync,
            p95RunLoopMs: p95RL,
            maxRunLoopMs: phaseMaxRL,
            rlOver16: rlOver16,
            rlOver33: rlOver33,
            hitches: phaseHitches,
            freezes: phaseFreezes,
            avgCPU: avgCPU,
            avgMainCPU: avgMain,
            peakRAMMB: peakRAM,
            sampleCount: samples.count,
        )
        results.append(res)
        HostLayoutProfiler.enabled = false
        logProgress("  HOSTS \(HostLayoutProfiler.summary())")
        logProgress(String(
            format: "RESULT %@ fps=%.1f low=%.1f p95=%.1f maxVSY=%.1f p95RL=%.1f maxRL=%.1f rl16=%d rl33=%d hitches=%d freezes=%d cpu=%.0f%% main=%.0f%% ram=%.0fM",
            name, fps, onePctLow, p95Ms, phaseMaxVsync, p95RL, phaseMaxRL, rlOver16, rlOver33, phaseHitches, phaseFreezes, avgCPU, avgMain, peakRAM,
        ))
    }

    @objc private func onDisplayLink(_ link: CADisplayLink) {
        guard isCollecting else { return }
        let ts = link.timestamp
        guard lastLinkTs > 0 else {
            lastLinkTs = ts
            let step = (link.targetTimestamp - ts) * 1000.0
            if step >= 4.0 && step <= 33.4 {
                expectedMs = step
                refreshHz = max(30, Int((1000.0 / step).rounded()))
            }
            return
        }
        let dtMs = (ts - lastLinkTs) * 1000.0
        lastLinkTs = ts
        guard dtMs > 0.1 && dtMs <= 5000.0 else { return }
        phaseVsyncMs.append(dtMs)
        phaseMaxVsync = max(phaseMaxVsync, dtMs)
        if dtMs >= max(expectedMs * 1.55, 22.0) {
            phaseHitches += 1
            if dtMs >= 50.0 { phaseFreezes += 1 }
        }
    }

    private static func currentThreadCPUMs() -> Double {
        var info = thread_basic_info_data_t()
        var infoCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let selfPort = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, selfPort) }
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) { intPtr in
                thread_info(selfPort, thread_flavor_t(THREAD_BASIC_INFO), intPtr, &infoCount)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let userMs = Double(info.user_time.seconds) * 1000.0 + Double(info.user_time.microseconds) / 1000.0
        let sysMs = Double(info.system_time.seconds) * 1000.0 + Double(info.system_time.microseconds) / 1000.0
        return userMs + sysMs
    }

    private func onRunLoop(_ activity: CFRunLoopActivity, now: CFTimeInterval) {
        guard isCollecting else { return }
        if activity.contains(.afterWaiting) || activity.contains(.beforeTimers) || activity.contains(.beforeSources) {
            if rlTurnStart == 0 {
                rlTurnStart = now
                rlTurnStartCPUMs = Self.currentThreadCPUMs()
            }
        } else if activity.contains(.beforeWaiting) {
            guard rlTurnStart > 0 else { return }
            let busyMs = (now - rlTurnStart) * 1000.0
            let cpuDeltaMs = max(0, Self.currentThreadCPUMs() - rlTurnStartCPUMs)
            rlTurnStart = 0
            guard busyMs > 0.2 && busyMs <= 5000.0 else { return }
            phaseRunLoopMs.append(busyMs)
            phaseMaxRL = max(phaseMaxRL, busyMs)
            if busyMs >= 20.0 && rlDiagCount < 16 {
                rlDiagCount += 1
                logProgress(String(format: "  RL_DIAG wall=%.1fms cpu=%.1fms wait=%.1fms", busyMs, cpuDeltaMs, max(0, busyMs - cpuDeltaMs)))
            }
            if busyMs >= 45.0 {
                phaseFreezes += 1
            }
        }
    }

    private func buildReport() -> String {
        var lines: [String] = []
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        lines.append("=== Glidify Full-Screen Automated Perf Benchmark ===")
        lines.append("Date: \(ISO8601DateFormatter().string(from: Date())) | Display: \(refreshHz)Hz | macOS: \(os) | v\(version)")
        lines.append("")
        lines.append("Phase                     FPS    1%Low   Avg(ms) P95(ms) MaxVSY  P95RL   MaxRL  RL>16 RL>33 Hitch Freeze  CPU   Main  RAM(M)")
        lines.append("--------------------------------------------------------------------------------------------------------------------------------")
        for r in results {
            let padded = r.name.padding(toLength: 25, withPad: " ", startingAt: 0)
            lines.append(String(
                format: "%@ %5.1f  %5.1f   %5.1f   %5.1f   %6.1f  %6.1f  %6.1f  %4d  %4d  %4d  %4d    %3.0f%%  %3.0f%%  %5.0f",
                padded, r.fps, r.onePercentLow, r.avgFrameMs, r.p95FrameMs, r.maxVsyncMs, r.p95RunLoopMs, r.maxRunLoopMs,
                r.rlOver16, r.rlOver33, r.hitches, r.freezes, r.avgCPU, r.avgMainCPU, r.peakRAMMB,
            ))
        }
        let below59 = results.filter { $0.fps < 59.0 }
        lines.append("")
        if below59.isEmpty {
            lines.append("PASS: ALL \(results.count) phases >= 59.0 FPS")
        } else {
            lines.append("BELOW 59.0 FPS (\(below59.count)/\(results.count)):")
            for r in below59.sorted(by: { $0.fps < $1.fps }) {
                let padded = r.name.padding(toLength: 25, withPad: " ", startingAt: 0)
                lines.append(String(format: "  - %@ %5.1f FPS  low=%5.1f  P95RL=%5.1f  MaxRL=%6.1f  hitch=%d  freeze=%d", padded, r.fps, r.onePercentLow, r.p95RunLoopMs, r.maxRunLoopMs, r.hitches, r.freezes))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func sampleProcess() -> (total: Double, main: Double, ram: Double) {
        var memoryMB = 0.0
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let vmKr = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &vmCount)
            }
        }
        if vmKr == KERN_SUCCESS {
            memoryMB = Double(vmInfo.phys_footprint) / (1024.0 * 1024.0)
        }
        var totalCPU = 0.0
        var mainCPU = 0.0
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        if task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS, let list = threadList {
            let count = Int(threadCount)
            let mainPort = mach_thread_self()
            for i in 0 ..< count {
                let thread = list[i]
                var info = thread_basic_info_data_t()
                var infoCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
                let kr = withUnsafeMutablePointer(to: &info) { ptr in
                    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) { intPtr in
                        thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), intPtr, &infoCount)
                    }
                }
                if kr == KERN_SUCCESS, (info.flags & TH_FLAGS_IDLE) == 0 {
                    let pct = (Double(info.cpu_usage) / Double(TH_USAGE_SCALE)) * 100.0
                    totalCPU += pct
                    if thread == mainPort { mainCPU = pct }
                }
                mach_port_deallocate(mach_task_self_, thread)
            }
            mach_port_deallocate(mach_task_self_, mainPort)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(count * MemoryLayout<thread_t>.stride))
        }
        return (totalCPU, mainCPU, memoryMB)
    }

    private func runAdaptiveVerify(
        store: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
    ) async {
        let logURL = Self.logsDir.appendingPathComponent("adaptive-verify.log")
        let stepURL = Self.logsDir.appendingPathComponent("adaptive-verify-step.txt")
        try? FileManager.default.removeItem(at: logURL)
        try? FileManager.default.removeItem(at: stepURL)

        let savedHUD = DebugHUDPreferences.shared.isPerformanceHUDEnabled
        let savedSidebar = windowState.isSidebarVisible
        let savedInspector = windowState.isInspectorPresented
        DebugHUDPreferences.shared.isPerformanceHUDEnabled = false
        windowState.isFullScreenPlayer = false
        windowState.isSidebarVisible = true
        windowState.isInspectorPresented = true

        for _ in 0 ..< 60 {
            if NSApp.mainWindow != nil, store.hasLoadedHome, !store.homeSections.isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let win = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first else {
            try? "ERROR no window\n".write(to: stepURL, atomically: true, encoding: .utf8)
            return
        }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
            try? await Task.sleep(for: .milliseconds(900))
        }
        let savedFrame = win.frame
        let origin = NSPoint(x: 16, y: (win.screen?.visibleFrame.maxY ?? 940) - 820)
        var diag = "DIAG init frame=\(win.frame) min=\(win.minSize) cmin=\(win.contentMinSize) max=\(win.maxSize) mask=\(win.styleMask.rawValue) zoomed=\(win.isZoomed) fs=\(win.styleMask.contains(.fullScreen))"
        try? diag.write(to: logURL, atomically: true, encoding: .utf8)
        if win.isZoomed { win.zoom(nil) }
        win.setFrame(NSRect(x: origin.x, y: origin.y, width: 1100, height: 740), display: true, animate: false)
        diag += "\nDIAG after1100 frame=\(win.frame) min=\(win.minSize) cmin=\(win.contentMinSize)"
        try? diag.write(to: logURL, atomically: true, encoding: .utf8)

        let steps: [(String, NavigationItem, CGFloat, CGFloat)] = [
            ("sp_1440", .startpage, 1440, 820),
            ("sp_1180", .startpage, 1180, 780),
            ("sp_900", .startpage, 900, 740),
            ("sp_720", .startpage, 720, 680),
            ("sp_1440_restored", .startpage, 1440, 820),
            ("alb_1440", .albums, 1440, 820),
            ("alb_1320", .albums, 1320, 780),
            ("alb_1000", .albums, 1000, 740),
            ("alb_820", .albums, 820, 720),
            ("alb_720", .albums, 720, 680),
            ("alb_1440_restored", .albums, 1440, 820),
        ]

        var report: [String] = []
        for (name, tab, w, h) in steps {
            if coordinator.selectedNavigationItem != tab {
                coordinator.selectNavigationItem(tab)
                try? await Task.sleep(for: .milliseconds(350))
            }
            if tab == .albums, coordinator.selectedAlbumId == nil, let firstId = store.albums.keys.sorted().first {
                coordinator.selectedAlbumId = firstId
                try? await Task.sleep(for: .milliseconds(250))
            }
            let clampedW = min(w, (win.screen?.visibleFrame.width ?? 1470) - 20)
            win.setFrame(NSRect(x: origin.x, y: origin.y, width: clampedW, height: h), display: true, animate: false)
            try? await Task.sleep(for: .milliseconds(400))
            let line = "\(name) winID=\(win.windowNumber) w=\(Int(win.frame.width)) h=\(Int(win.frame.height)) userSB=\(windowState.isSidebarVisible) userIN=\(windowState.isInspectorPresented) autoSB=\(windowState.isSidebarAutoCollapsed) autoIN=\(windowState.isInspectorAutoCollapsed) effSB=\(windowState.effectiveSidebarVisible) effIN=\(windowState.effectiveInspectorPresented)"
            report.append(line)
            try? line.write(to: stepURL, atomically: true, encoding: .utf8)
            try? await Task.sleep(for: .milliseconds(500))
        }

        // Test manual toggle while narrow (720pt) -> sidebar opens, inspector stays collapsed.
        win.setFrame(NSRect(x: origin.x, y: origin.y, width: 720, height: 680), display: true, animate: false)
        coordinator.selectNavigationItem(.startpage)
        try? await Task.sleep(for: .milliseconds(350))
        windowState.toggleSidebar()
        try? await Task.sleep(for: .milliseconds(450))
        let manualLine = "sp_720_manual_sb winID=\(win.windowNumber) w=\(Int(win.frame.width)) h=\(Int(win.frame.height)) userSB=\(windowState.isSidebarVisible) userIN=\(windowState.isInspectorPresented) autoSB=\(windowState.isSidebarAutoCollapsed) autoIN=\(windowState.isInspectorAutoCollapsed) effSB=\(windowState.effectiveSidebarVisible) effIN=\(windowState.effectiveInspectorPresented)"
        report.append(manualLine)
        try? manualLine.write(to: stepURL, atomically: true, encoding: .utf8)
        try? await Task.sleep(for: .milliseconds(500))

        // Restore window & prefs cleanly.
        win.setFrame(savedFrame, display: true, animate: false)
        windowState.isSidebarVisible = savedSidebar
        windowState.isInspectorPresented = savedInspector
        windowState.isSidebarAutoCollapsed = false
        windowState.isInspectorAutoCollapsed = false
        windowState.isAutoCollapseSuspendedForSidebar = false
        windowState.isAutoCollapseSuspendedForInspector = false
        DebugHUDPreferences.shared.isPerformanceHUDEnabled = savedHUD
        coordinator.selectNavigationItem(.startpage)

        let full = report.joined(separator: "\n") + "\n"
        try? full.write(to: logURL, atomically: true, encoding: .utf8)
        try? "DONE\n".write(to: stepURL, atomically: true, encoding: .utf8)
    }

    private struct ScreenshotPlan: Decodable {
        let width: Double?
        let height: Double?
        let shots: [ScreenshotShot]
    }

    private struct ScreenshotShot: Decodable {
        let name: String
        let window: String?
        let settings_tab: String?
        let route: String?
        let album_query: String?
        let appearance: String?
        let sidebar: Bool?
        let inspector: Bool?
        let fullscreen: Bool?
        let mode: String?
        let visualizer: String?
        let track_query: String?
        let position_ms: UInt32?
        let is_playing: Bool?
        let lyrics: Bool?
        let dual_lyrics: Bool?
        let wait_ms: Int?
        let width: Double?
        let height: Double?
    }

    private func runScreenshotCapture(
        outDir: String,
        store: AppStore,
        coordinator: NavigationCoordinator,
        windowState: WindowState,
        playbackViewModel: PlaybackViewModel,
    ) async {
        let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let readyURL = dirURL.appendingPathComponent(".ready.json")
        let ackURL = dirURL.appendingPathComponent(".ack")
        let planURL = dirURL.appendingPathComponent("shots.json")
        try? FileManager.default.removeItem(at: readyURL)
        try? FileManager.default.removeItem(at: ackURL)

        let defaults = UserDefaults.standard
        let savedAppearance = defaults.string(forKey: AppearanceMode.storageKey)
        let savedShowLyrics = defaults.object(forKey: "fullScreenShowLyrics")
        let savedVisualizer = defaults.object(forKey: "fullScreenCircularVisualizer")
        let savedVisualizerStyle = defaults.object(forKey: "fullScreenVisualizerStyle")
        let savedDualLyrics = LyricsPreferences.shared.dualSubtitlesEnabled
        let savedSidebar = windowState.isSidebarVisible
        let savedInspector = windowState.isInspectorPresented
        let savedFullScreen = windowState.isFullScreenPlayer
        let savedHUD = DebugHUDPreferences.shared.isPerformanceHUDEnabled

        func applyAppearance(_ mode: AppearanceMode) {
            defaults.set(mode.rawValue, forKey: AppearanceMode.storageKey)
            mode.apply()
        }

        func sendReady(name: String, windowID: Int, frame: NSRect, note: String = "") async {
            let safeNote = note.replacingOccurrences(of: "\"", with: "'")
            let payload = "{\"name\":\"\(name)\",\"window_id\":\(windowID),\"w\":\(Int(frame.width)),\"h\":\(Int(frame.height)),\"note\":\"\(safeNote)\"}\n"
            try? payload.write(to: readyURL, atomically: true, encoding: .utf8)
            for _ in 0 ..< 400 {
                if let ack = try? String(contentsOf: ackURL, encoding: .utf8),
                   ack.trimmingCharacters(in: .whitespacesAndNewlines) == name {
                    try? FileManager.default.removeItem(at: ackURL)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        let plan: ScreenshotPlan = {
            if let data = try? Data(contentsOf: planURL),
               let decoded = try? JSONDecoder().decode(ScreenshotPlan.self, from: data) {
                return decoded
            }
            return ScreenshotPlan(
                width: 1440,
                height: 900,
                shots: [
                    ScreenshotShot(name: "screen-startpage", window: nil, settings_tab: nil, route: "startpage", album_query: nil, appearance: "dark", sidebar: true, inspector: true, fullscreen: false, mode: nil, visualizer: nil, track_query: nil, position_ms: nil, is_playing: nil, lyrics: true, dual_lyrics: false, wait_ms: 2200, width: nil, height: nil),
                    ScreenshotShot(name: "screen-album", window: nil, settings_tab: nil, route: "album", album_query: nil, appearance: "dark", sidebar: true, inspector: true, fullscreen: false, mode: nil, visualizer: nil, track_query: nil, position_ms: nil, is_playing: nil, lyrics: true, dual_lyrics: false, wait_ms: 2200, width: nil, height: nil),
                    ScreenshotShot(name: "screen-immersive", window: nil, settings_tab: nil, route: nil, album_query: nil, appearance: "dark", sidebar: nil, inspector: nil, fullscreen: true, mode: "lyrics", visualizer: nil, track_query: nil, position_ms: nil, is_playing: nil, lyrics: true, dual_lyrics: false, wait_ms: 2200, width: nil, height: nil),
                    ScreenshotShot(name: "screen-immersive-light", window: nil, settings_tab: nil, route: nil, album_query: nil, appearance: "light", sidebar: nil, inspector: nil, fullscreen: true, mode: "lyrics", visualizer: nil, track_query: nil, position_ms: nil, is_playing: nil, lyrics: true, dual_lyrics: false, wait_ms: 1500, width: nil, height: nil),
                ],
            )
        }()

        AppRenderLifecycle.shared.forceVisibleForScreenshot = true
        DebugHUDPreferences.shared.isPerformanceHUDEnabled = false
        windowState.isFullScreenPlayer = false
        defaults.set(true, forKey: "fullScreenShowLyrics")
        defaults.set(false, forKey: "fullScreenCircularVisualizer")

        for _ in 0 ..< 80 {
            if NSApp.windows.contains(where: { $0.frame.width >= 500 && $0.frame.height >= 400 }),
               store.hasLoadedHome,
               !store.homeSections.isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let win = NSApp.windows.first(where: { $0.frame.width >= 500 && $0.frame.height >= 400 && !$0.title.localizedCaseInsensitiveContains("Settings") }) ?? NSApp.mainWindow ?? NSApp.windows.first else {
            try? "{\"name\":\"DONE\",\"error\":\"no_window\"}\n".write(to: readyURL, atomically: true, encoding: .utf8)
            AppRenderLifecycle.shared.forceVisibleForScreenshot = false
            return
        }

        // Stay quietly in the background without stealing focus or covering user windows.
        win.orderBack(nil)
        let savedFrame = win.frame
        let wasZoomed = win.isZoomed
        if wasZoomed { win.zoom(nil) }

        func ensureMainWindowSize(w: Double, h: Double) {
            if win.styleMask.contains(.fullScreen) { return }
            let screen = win.screen ?? NSScreen.main
            let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1470, height: 923)
            let targetW = min(CGFloat(w), vis.width - 16)
            let targetH = min(CGFloat(h), vis.height - 16)
            let target = NSRect(
                x: floor(vis.midX - targetW * 0.5),
                y: floor(vis.midY - targetH * 0.5),
                width: targetW,
                height: targetH,
            )
            win.minSize = NSSize(width: 720, height: 540)
            win.setFrame(target, display: true, animate: false)
            win.orderBack(nil)
            win.displayIfNeeded()
        }

        let partner = PartnerAPI()
        var trackCache: [String: Track] = [:]
        var albumCache: [String: Album] = [:]
        var openSettingsWin: NSWindow?

        for shot in plan.shots {
            var note = ""

            if let appStr = shot.appearance, let mode = AppearanceMode(rawValue: appStr) {
                applyAppearance(mode)
            }
            if let dual = shot.dual_lyrics {
                LyricsPreferences.shared.dualSubtitlesEnabled = dual
            }

            // Close settings window before capturing main window
            if shot.window != "settings", let sw = openSettingsWin {
                sw.close()
                openSettingsWin = nil
            }

            // Resolve & override track (read-only metadata + real synced lyrics, zero audio!)
            if let query = shot.track_query, !query.isEmpty {
                let resolvedTrack: Track?
                if let hit = trackCache[query] {
                    resolvedTrack = hit
                } else if let found = try? await partner.searchTracks(query, offset: 0, limit: 5) {
                    let candidates = found.entities.compactMap(Track.init(pathfinder:))
                    let best = candidates.first(where: { !$0.name.localizedCaseInsensitiveContains("live") && $0.durationMs > 30_000 }) ?? candidates.first
                    if let best {
                        trackCache[query] = best
                        store.upsertTracks([best])
                    }
                    resolvedTrack = best
                } else {
                    resolvedTrack = nil
                }
                if let track = resolvedTrack {
                    if shot.lyrics ?? true {
                        await LyricsStore.shared.loadIfNeeded(
                            trackId: track.id,
                            imageURL: track.images.variants.first?.url,
                            trackName: track.name,
                            artistName: track.artistName,
                            albumName: track.albumName,
                            durationMs: track.durationMs,
                        )
                    }
                    playbackViewModel.screenshotOverride = PlaybackViewModel.ScreenshotTrackOverride(
                        track: track,
                        positionMs: shot.position_ms ?? 45_000,
                        isPlaying: shot.is_playing ?? true,
                    )
                    note = "\(track.artistName) - \(track.name) @ \(shot.position_ms ?? 45_000)ms"
                } else {
                    note = "track_not_found:\(query)"
                }
            }

            if shot.window == "settings" {
                let tab = shot.settings_tab ?? "general"
                if openSettingsWin == nil {
                    NotificationCenter.default.post(name: GlidifyCLIConstants.localSettingsTabNotification, object: tab)
                    for _ in 0 ..< 25 {
                        if let sw = NSApp.windows.first(where: {
                            $0.isVisible && $0 !== win && $0.frame.width >= 500 && $0.frame.width <= 900 && $0.frame.height >= 400
                        }) {
                            openSettingsWin = sw
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
                if let sw = openSettingsWin {
                    sw.orderBack(nil)
                    try? await Task.sleep(for: .milliseconds(shot.wait_ms ?? 900))
                    sw.orderBack(nil)
                    await sendReady(name: shot.name, windowID: sw.windowNumber, frame: sw.frame, note: note)
                }
                continue
            }

            // Main window layout & sizing
            if let sb = shot.sidebar { windowState.isSidebarVisible = sb }
            if let insp = shot.inspector { windowState.isInspectorPresented = insp }
            if let modeStr = shot.mode {
                defaults.set(modeStr == "lyrics", forKey: "fullScreenShowLyrics")
            }
            if let visStr = shot.visualizer {
                defaults.set(true, forKey: "fullScreenCircularVisualizer")
                defaults.set(visStr, forKey: "fullScreenVisualizerStyle")
            } else if shot.fullscreen == true {
                defaults.set(false, forKey: "fullScreenCircularVisualizer")
            }

            if let fs = shot.fullscreen {
                windowState.isFullScreenPlayer = fs
            }

            if shot.fullscreen != true, let route = shot.route {
                switch route {
                case "startpage":
                    coordinator.selectNavigationItem(.startpage)
                case "profile":
                    coordinator.selectNavigationItem(.profile)
                case "favorites":
                    coordinator.selectNavigationItem(.favorites)
                case "playlists":
                    coordinator.selectNavigationItem(.playlists)
                case "artists":
                    coordinator.selectNavigationItem(.artists)
                case "queue":
                    coordinator.selectNavigationItem(.queue)
                case "album":
                    if let aq = shot.album_query, !aq.isEmpty {
                        let resolvedAlbum: Album?
                        if let hit = albumCache[aq] {
                            resolvedAlbum = hit
                        } else if let found = try? await partner.searchAlbums(aq, offset: 0, limit: 3),
                                  let first = found.entities.compactMap(Album.init(pathfinder:)).first {
                            albumCache[aq] = first
                            store.upsertAlbums([first])
                            resolvedAlbum = first
                        } else {
                            resolvedAlbum = nil
                        }
                        if let album = resolvedAlbum {
                            coordinator.navigateToAlbumSection(albumId: album.id)
                        } else if let fallback = store.userAlbumIds.first ?? store.albums.keys.sorted().first {
                            coordinator.navigateToAlbumSection(albumId: fallback)
                        }
                    } else if let albumId = store.userAlbumIds.first ?? store.albums.keys.sorted().first {
                        coordinator.navigateToAlbumSection(albumId: albumId)
                    } else {
                        coordinator.selectNavigationItem(.albums)
                    }
                default:
                    coordinator.selectNavigationItem(.startpage)
                }
            }

            ensureMainWindowSize(w: shot.width ?? plan.width ?? 1440, h: shot.height ?? plan.height ?? 900)
            try? await Task.sleep(for: .milliseconds(shot.wait_ms ?? 2000))
            // Re-assert exact frame & background order right before capture in case SwiftUI layout nudged it.
            ensureMainWindowSize(w: shot.width ?? plan.width ?? 1440, h: shot.height ?? plan.height ?? 900)
            try? await Task.sleep(for: .milliseconds(250))
            await sendReady(name: shot.name, windowID: win.windowNumber, frame: win.frame, note: note)
        }

        openSettingsWin?.close()

        // Restore all user state cleanly
        playbackViewModel.screenshotOverride = nil
        windowState.isFullScreenPlayer = savedFullScreen
        windowState.isSidebarVisible = savedSidebar
        windowState.isInspectorPresented = savedInspector
        LyricsPreferences.shared.dualSubtitlesEnabled = savedDualLyrics
        DebugHUDPreferences.shared.isPerformanceHUDEnabled = savedHUD
        if let savedAppearance {
            defaults.set(savedAppearance, forKey: AppearanceMode.storageKey)
            (AppearanceMode(rawValue: savedAppearance) ?? .dark).apply()
        } else {
            defaults.removeObject(forKey: AppearanceMode.storageKey)
            AppearanceMode.system.apply()
        }
        if let savedShowLyrics { defaults.set(savedShowLyrics, forKey: "fullScreenShowLyrics") } else { defaults.removeObject(forKey: "fullScreenShowLyrics") }
        if let savedVisualizer { defaults.set(savedVisualizer, forKey: "fullScreenCircularVisualizer") } else { defaults.removeObject(forKey: "fullScreenCircularVisualizer") }
        if let savedVisualizerStyle { defaults.set(savedVisualizerStyle, forKey: "fullScreenVisualizerStyle") } else { defaults.removeObject(forKey: "fullScreenVisualizerStyle") }
        defaults.synchronize()
        coordinator.selectNavigationItem(.startpage)
        win.setFrame(savedFrame, display: true, animate: false)
        if wasZoomed { win.zoom(nil) }
        AppRenderLifecycle.shared.forceVisibleForScreenshot = false

        try? "{\"name\":\"DONE\"}\n".write(to: readyURL, atomically: true, encoding: .utf8)
    }
}
#endif
