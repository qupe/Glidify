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

import AppKit
import CoreFoundation
import Darwin.Mach
import Foundation
import QuartzCore
import SwiftUI

@MainActor
final class PerfBenchRunner: NSObject {
    static let isEnabled = CommandLine.arguments.contains("--perf-bench")
    static var active: PerfBenchRunner?

    private struct PhaseResult {
        let name: String
        let durationSec: Double
        let fps: Double
        let onePercentLow: Double
        let avgFrameMs: Double
        let p95FrameMs: Double
        let maxVsyncMs: Double
        let maxRunLoopMs: Double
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
        guard isEnabled, active == nil else { return }
        let runner = PerfBenchRunner()
        active = runner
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
        DebugHUDPreferences.shared.isPerformanceHUDEnabled = false
        windowState.isFullScreenPlayer = false
        windowState.isSidebarVisible = true
        windowState.isInspectorPresented = false

        // Wait for app window & populated home content (not just an empty first frame)
        for _ in 0 ..< 60 {
            if NSApp.mainWindow != nil, store.hasLoadedHome, !store.homeSections.isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(250))
        }

        // Open Glidify in its own dedicated macOS Full Screen Space so it never covers the desktop
        if let win = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first {
            if !win.styleMask.contains(.fullScreen) {
                win.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                win.toggleFullScreen(nil)
                try? await Task.sleep(for: .milliseconds(1200))
            } else if let screen = win.screen ?? NSScreen.main {
                win.setFrame(screen.visibleFrame, display: true)
            }
        }

        coordinator.selectNavigationItem(.startpage)
        try? await Task.sleep(for: .milliseconds(1200))

        attachTelemetry()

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

        detachTelemetry()

        // Restore preferences before exiting cleanly
        windowState.isFullScreenPlayer = false
        windowState.isSidebarVisible = savedSidebar
        windowState.isInspectorPresented = savedInspector
        LyricsPreferences.shared.dualSubtitlesEnabled = savedDual
        DebugHUDPreferences.shared.isPerformanceHUDEnabled = savedHUD
        UserDefaults.standard.synchronize()

        let report = buildReport()
        let outURL = Self.logsDir.appendingPathComponent("perf-bench-latest.txt")
        try? report.write(to: outURL, atomically: true, encoding: .utf8)
        logProgress("DONE file=\(outURL.path)")

        try? await Task.sleep(for: .milliseconds(120))
        exit(0)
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
            try? await Task.sleep(for: .milliseconds(16))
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
        isCollecting = true
        logProgress("PHASE \(name)")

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

        let res = PhaseResult(
            name: name,
            durationSec: elapsed,
            fps: fps,
            onePercentLow: onePctLow,
            avgFrameMs: avgMs,
            p95FrameMs: p95Ms,
            maxVsyncMs: phaseMaxVsync,
            maxRunLoopMs: phaseMaxRL,
            hitches: phaseHitches,
            freezes: phaseFreezes,
            avgCPU: avgCPU,
            avgMainCPU: avgMain,
            peakRAMMB: peakRAM,
            sampleCount: samples.count,
        )
        results.append(res)
        logProgress(String(
            format: "RESULT %@ fps=%.1f low=%.1f p95=%.1f maxVSY=%.1f maxRL=%.1f hitches=%d freezes=%d cpu=%.0f%% main=%.0f%% ram=%.0fM",
            name, fps, onePctLow, p95Ms, phaseMaxVsync, phaseMaxRL, phaseHitches, phaseFreezes, avgCPU, avgMain, peakRAM,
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

    private func onRunLoop(_ activity: CFRunLoopActivity, now: CFTimeInterval) {
        guard isCollecting else { return }
        if activity.contains(.afterWaiting) || activity.contains(.beforeTimers) || activity.contains(.beforeSources) {
            if rlTurnStart == 0 { rlTurnStart = now }
        } else if activity.contains(.beforeWaiting) {
            guard rlTurnStart > 0 else { return }
            let busyMs = (now - rlTurnStart) * 1000.0
            rlTurnStart = 0
            guard busyMs > 0.2 && busyMs <= 5000.0 else { return }
            phaseRunLoopMs.append(busyMs)
            phaseMaxRL = max(phaseMaxRL, busyMs)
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
        lines.append("Phase                     FPS    1%Low   Avg(ms) P95(ms) MaxVSY  MaxRL   Hitch Freeze  CPU   Main  RAM(M)")
        lines.append("------------------------------------------------------------------------------------------------------------")
        for r in results {
            let padded = r.name.padding(toLength: 25, withPad: " ", startingAt: 0)
            lines.append(String(
                format: "%@ %5.1f  %5.1f   %5.1f   %5.1f   %6.1f  %6.1f  %4d  %4d    %3.0f%%  %3.0f%%  %5.0f",
                padded, r.fps, r.onePercentLow, r.avgFrameMs, r.p95FrameMs, r.maxVsyncMs, r.maxRunLoopMs,
                r.hitches, r.freezes, r.avgCPU, r.avgMainCPU, r.peakRAMMB,
            ))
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
}
