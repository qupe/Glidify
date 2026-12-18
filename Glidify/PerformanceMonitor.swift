//
//  PerformanceMonitor.swift
//  Glidify
//
//  Real-time CADisplayLink, RunLoop busy-time, dispatch lag, scroll-jitter,
//  Mach process CPU/RAM telemetry, and correlated action-to-stutter session tracing.
//

import AppKit
import CoreFoundation
import Darwin.Mach
import Foundation
import Observation
import os
import QuartzCore

// MARK: - Element-level Profiler & Render Churn Counters

nonisolated struct PerfSpanToken: Sendable {
    let name: String
    let detail: String?
    let startTime: CFTimeInterval
}

nonisolated struct PerfSpanRecord: Sendable {
    let name: String
    let detail: String?
    let durationMs: Double
    let endTime: CFTimeInterval
    let isBackground: Bool
}

nonisolated enum PerfProbe {
    private static let recordingLock = OSAllocatedUnfairLock(initialState: false)
    private static let bgSpansLock = OSAllocatedUnfairLock<[PerfSpanRecord]>(initialState: [])

    static var isRecording: Bool {
        recordingLock.withLock { $0 }
    }

    static func setRecording(_ enabled: Bool) {
        recordingLock.withLock { $0 = enabled }
        if !enabled {
            bgSpansLock.withLock { $0.removeAll(keepingCapacity: true) }
        }
    }

    static func beginSpan(_ name: String, detail: String? = nil) -> PerfSpanToken? {
        guard isRecording else { return nil }
        return PerfSpanToken(name: name, detail: detail, startTime: CACurrentMediaTime())
    }

    static func endSpan(_ token: PerfSpanToken?, minMs: Double = 2.5, isBackground: Bool = false) {
        guard let token else { return }
        let now = CACurrentMediaTime()
        let ms = (now - token.startTime) * 1000.0
        guard ms >= minMs else { return }
        let rec = PerfSpanRecord(name: token.name, detail: token.detail, durationMs: ms, endTime: now, isBackground: isBackground)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                PerformanceMonitor.sharedActive?.recordSpan(rec)
            }
        } else {
            bgSpansLock.withLock { list in
                if list.count < 500 {
                    list.append(rec)
                }
            }
        }
    }

    static func drainBackgroundSpans() -> [PerfSpanRecord] {
        bgSpansLock.withLock { list in
            guard !list.isEmpty else { return [] }
            let copy = list
            list.removeAll(keepingCapacity: true)
            return copy
        }
    }

    @MainActor
    static func measure<T>(_ name: String, detail: String? = nil, minMs: Double = 2.5, _ body: () -> T) -> T {
        let token = beginSpan(name, detail: detail)
        defer { endSpan(token, minMs: minMs, isBackground: false) }
        return body()
    }

    @MainActor
    static func recordRender(_ viewName: String) {
        guard isRecording else { return }
        PerformanceMonitor.sharedActive?.recordRender(viewName)
    }
}

struct PerfSpikeEvent: Identifiable, Equatable {
    let id = UUID()
    let timeText: String
    let durationMs: Double
    let kind: String
    let isFreeze: Bool
    let context: String
}

struct PerfSnapshot: Equatable {
    var fps: Double
    var onePercentLowFps: Double
    var refreshRateHz: Int
    var avgFrameMs: Double
    var p95FrameMs: Double
    var peak5sFrameMs: Double
    var worstFrameMs: Double

    // Deeper stutter diagnostics beyond ideal VSync timestamp spacing:
    var runLoopBusyMs: Double       // peak main RunLoop turn duration in latest 0.25s window
    var runLoopPeak5sMs: Double     // peak main RunLoop turn in last 5s
    var dispatchLagMs: Double       // peak (CACurrentMediaTime - link.timestamp) in latest 0.25s
    var scrollJitterCount: Int      // discrete uneven scroll-step stutters detected during active scrolling
    var scrollPeakDeltaMs: Double   // worst gap between consecutive scroll bounds updates while scrolling
    var isScrollActive: Bool

    // Trace recording status
    var isRecording: Bool
    var recordingSeconds: Double
    var recordingEventCount: Int
    var recordingSpikeCount: Int

    var frameHistoryMs: [Double]    // max(vsyncDt, runLoopBusy, dispatchLag) per 0.25s bucket
    var runLoopHistoryMs: [Double]  // peak main RunLoop turn ms per 0.25s bucket
    var cpuHistory: [Double]
    var totalCPUPercent: Double
    var mainThreadCPUPercent: Double
    var memoryMB: Double
    var threadCount: Int
    var urlCacheMemoryMB: Double
    var urlCacheDiskMB: Double
    var hitchCount: Int
    var freezeCount: Int
    var recentSpikes: [PerfSpikeEvent]

    static let empty = PerfSnapshot(
        fps: 0,
        onePercentLowFps: 0,
        refreshRateHz: 60,
        avgFrameMs: 0,
        p95FrameMs: 0,
        peak5sFrameMs: 0,
        worstFrameMs: 0,
        runLoopBusyMs: 0,
        runLoopPeak5sMs: 0,
        dispatchLagMs: 0,
        scrollJitterCount: 0,
        scrollPeakDeltaMs: 0,
        isScrollActive: false,
        isRecording: false,
        recordingSeconds: 0,
        recordingEventCount: 0,
        recordingSpikeCount: 0,
        frameHistoryMs: [],
        runLoopHistoryMs: [],
        cpuHistory: [],
        totalCPUPercent: 0,
        mainThreadCPUPercent: 0,
        memoryMB: 0,
        threadCount: 0,
        urlCacheMemoryMB: 0,
        urlCacheDiskMB: 0,
        hitchCount: 0,
        freezeCount: 0,
        recentSpikes: [],
    )
}

private struct TraceEntry {
    enum Category: String {
        case action = "ACTION"
        case scroll = "SCROLL"
        case span = "SPAN  "
        case hitch = "HITCH "
        case freeze = "FREEZE"
        case stat = "STAT  "
    }

    let offsetSec: Double
    let category: Category
    let screen: String
    let message: String
    let kind: String?
    let durationMs: Double?
    let actionCorrelation: String?
    let sinceActionMs: Double?
    let cpuTotal: Double?
    let cpuMain: Double?
    let ramMB: Double?
    let detailHint: String?
}

@MainActor
@Observable
final class PerformanceMonitor: NSObject {
    @ObservationIgnored static weak var sharedActive: PerformanceMonitor?

    private(set) var snapshot = PerfSnapshot.empty
    private(set) var lastSavedTraceURL: URL?

    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var publishTimer: Timer?
    @ObservationIgnored private var runLoopObserver: CFRunLoopObserver?
    @ObservationIgnored private var scrollBoundsObserver: NSObjectProtocol?
    @ObservationIgnored private var resizeObserver: NSObjectProtocol?
    @ObservationIgnored private var eventMonitor: Any?

    @ObservationIgnored private var lastTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var expectedFrameMs: Double = 16.67
    @ObservationIgnored private var refreshRateHz: Int = 60
    @ObservationIgnored private var contextProvider: (@MainActor () -> String)?

    // Fixed ring buffer of recent effective frame durations (FPS / 1% low / p95)
    @ObservationIgnored private let ringCapacity = 120
    @ObservationIgnored private var frameRing = [Double](repeating: 0, count: 120)
    @ObservationIgnored private var ringIndex = 0
    @ObservationIgnored private var ringCount = 0

    // RunLoop busy-time tracking
    @ObservationIgnored private var runLoopTurnStart: CFTimeInterval = 0
    @ObservationIgnored private var windowRunLoopPeakMs: Double = 0
    @ObservationIgnored private var recent5sRunLoopPeaks: [Double] = []
    @ObservationIgnored private var windowDispatchLagMs: Double = 0

    // Scroll jitter tracking
    @ObservationIgnored private var lastScrollEventTime: CFTimeInterval = 0
    @ObservationIgnored private var lastScrollOriginY: CGFloat = 0
    @ObservationIgnored private var lastScrollClipID: ObjectIdentifier?
    @ObservationIgnored private var scrollPrevStep: CGFloat = 0
    @ObservationIgnored private var scrollJitterCount: Int = 0
    @ObservationIgnored private var windowScrollGapMs: Double = 0
    @ObservationIgnored private var recentScrollGapMs: Double = 0

    // Rolling 0.25s history buckets (90 * 0.25s = 22.5s)
    @ObservationIgnored private var frameHistory: [Double] = []
    @ObservationIgnored private var runLoopHistory: [Double] = []
    @ObservationIgnored private var cpuHistory: [Double] = []
    @ObservationIgnored private var windowPeakFrameMs: Double = 0
    @ObservationIgnored private var windowHasFrame = false
    @ObservationIgnored private var recent5sPeaks: [Double] = []
    @ObservationIgnored private var metricsQueue = DispatchQueue(label: "com.qupe.Glidify.PerfMetrics", qos: .utility)
    @ObservationIgnored private var mainThreadPort: thread_t = thread_t(MACH_PORT_NULL)
    @ObservationIgnored private var isMetricsRunning = false
    @ObservationIgnored private var isSamplingMetrics = false
    @ObservationIgnored private var lastPublishTime: CFTimeInterval = 0
    @ObservationIgnored private var lastCacheSampleTime: CFTimeInterval = 0
    @ObservationIgnored private var lastCacheMemoryMB: Double = 0
    @ObservationIgnored private var lastCacheDiskMB: Double = 0

    @ObservationIgnored private var worstFrameMs: Double = 0
    @ObservationIgnored private var hitchCount: Int = 0
    @ObservationIgnored private var freezeCount: Int = 0
    @ObservationIgnored private var recentSpikes: [PerfSpikeEvent] = []
    @ObservationIgnored private var lastSpikeLogTime: CFTimeInterval = 0

    // Trace recording state
    @ObservationIgnored private var isRecording = false
    @ObservationIgnored private var recordingStartTime: CFTimeInterval = 0
    @ObservationIgnored private var recordingStartDate: Date?
    @ObservationIgnored private var traceEntries: [TraceEntry] = []
    @ObservationIgnored private var traceSpikeCount = 0
    @ObservationIgnored private var traceFreezeCount = 0
    @ObservationIgnored private var lastActionLabel = "Session start"
    @ObservationIgnored private var lastActionTime: CFTimeInterval = 0
    @ObservationIgnored private var lastStatLogTime: CFTimeInterval = 0
    @ObservationIgnored private var lastResizeLogTime: CFTimeInterval = 0
    @ObservationIgnored private var lastTotalCPU: Double = 0
    @ObservationIgnored private var lastMainCPU: Double = 0
    @ObservationIgnored private var lastMemoryMB: Double = 0
    @ObservationIgnored private var lastThreads: Int = 0
    @ObservationIgnored private let maxTraceEntries = 6000
    @ObservationIgnored private var totalRenderCounts: [String: Int] = [:]
    @ObservationIgnored private var sinceSpikeRenderCounts: [String: Int] = [:]
    @ObservationIgnored private var spanAggregates: [String: (count: Int, totalMs: Double, maxMs: Double)] = [:]
    @ObservationIgnored private var recentSpans: [PerfSpanRecord] = []

    @ObservationIgnored private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    @ObservationIgnored private static let fileTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    func updateContext(_ context: String) {
        contextProvider = { context }
    }

    func start(contextProvider: @escaping @MainActor () -> String) {
        self.contextProvider = contextProvider
        Self.sharedActive = self

        if displayLink == nil {
            let link = (NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first)?
                .displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
                ?? NSScreen.main?.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            if let link {
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
        }

        if runLoopObserver == nil {
            let activities: CFRunLoopActivity = [.beforeTimers, .beforeSources, .afterWaiting, .beforeWaiting]
            let observer = CFRunLoopObserverCreateWithHandler(
                kCFAllocatorDefault,
                activities.rawValue,
                true,
                0,
            ) { [weak self] _, activity in
                guard let self else { return }
                let now = CACurrentMediaTime()
                MainActor.assumeIsolated {
                    self.handleRunLoop(activity: activity, now: now)
                }
            }
            if let observer {
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
                runLoopObserver = observer
            }
        }

        if scrollBoundsObserver == nil {
            scrollBoundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: nil,
                queue: .main,
            ) { [weak self] note in
                guard let clipView = note.object as? NSClipView,
                      clipView.window != nil,
                      clipView.enclosingScrollView != nil
                else { return }
                let now = CACurrentMediaTime()
                let originY = clipView.bounds.origin.y
                let clipID = ObjectIdentifier(clipView)
                MainActor.assumeIsolated {
                    self?.handleScrollBoundsChange(clipID: clipID, originY: originY, now: now)
                }
            }
        }

        if mainThreadPort == thread_t(MACH_PORT_NULL) {
            mainThreadPort = mach_thread_self()
        }
        isMetricsRunning = true

        if publishTimer == nil {
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.publishSnapshot()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            publishTimer = timer
        }
        publishSnapshot()
    }

    func stop() {
        if isRecording {
            stopRecording(revealInFinder: false)
        }
        if Self.sharedActive === self {
            Self.sharedActive = nil
        }
        displayLink?.invalidate()
        displayLink = nil
        publishTimer?.invalidate()
        publishTimer = nil
        if let observer = runLoopObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            runLoopObserver = nil
        }
        if let scrollBoundsObserver {
            NotificationCenter.default.removeObserver(scrollBoundsObserver)
            self.scrollBoundsObserver = nil
        }
        isMetricsRunning = false
        if mainThreadPort != thread_t(MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self_, mainThreadPort)
            mainThreadPort = thread_t(MACH_PORT_NULL)
        }
        lastTimestamp = 0
        runLoopTurnStart = 0
    }

    func resetStats() {
        frameRing = [Double](repeating: 0, count: ringCapacity)
        ringIndex = 0
        ringCount = 0
        frameHistory.removeAll(keepingCapacity: true)
        runLoopHistory.removeAll(keepingCapacity: true)
        cpuHistory.removeAll(keepingCapacity: true)
        windowPeakFrameMs = 0
        windowRunLoopPeakMs = 0
        windowDispatchLagMs = 0
        windowScrollGapMs = 0
        recentScrollGapMs = 0
        windowHasFrame = false
        recent5sPeaks.removeAll(keepingCapacity: true)
        recent5sRunLoopPeaks.removeAll(keepingCapacity: true)
        worstFrameMs = 0
        hitchCount = 0
        freezeCount = 0
        scrollJitterCount = 0
        scrollPrevStep = 0
        recentSpikes.removeAll(keepingCapacity: true)
        publishSnapshot()
    }

    // MARK: - Correlated Session Recording

    func toggleRecording() {
        if isRecording {
            stopRecording(revealInFinder: true)
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard !isRecording else { return }
        let now = CACurrentMediaTime()
        isRecording = true
        recordingStartTime = now
        recordingStartDate = Date()
        traceEntries.removeAll(keepingCapacity: true)
        traceEntries.reserveCapacity(512)
        traceSpikeCount = 0
        traceFreezeCount = 0
        lastActionLabel = "Start recording"
        lastActionTime = now
        lastStatLogTime = now
        lastResizeLogTime = 0
        lastSavedTraceURL = nil
        totalRenderCounts.removeAll(keepingCapacity: true)
        sinceSpikeRenderCounts.removeAll(keepingCapacity: true)
        spanAggregates.removeAll(keepingCapacity: true)
        recentSpans.removeAll(keepingCapacity: true)
        PerfProbe.setRecording(true)

        let screen = contextProvider?() ?? "App"
        appendTrace(
            category: .action,
            screen: screen,
            message: "Recording started (\(refreshRateHz)Hz display)",
            now: now,
        )

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            guard let self else { return event }
            let ts = CACurrentMediaTime()
            let description = Self.describeEvent(event)
            MainActor.assumeIsolated {
                if let description {
                    self.recordUserInputEvent(description, isScroll: event.type == .scrollWheel, now: ts)
                }
            }
            return event
        }

        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: nil,
            queue: .main,
        ) { [weak self] note in
            guard let self, let win = note.object as? NSWindow else { return }
            let now = CACurrentMediaTime()
            let size = win.frame.size
            MainActor.assumeIsolated {
                guard self.isRecording, now - self.lastResizeLogTime >= 0.18 else { return }
                self.lastResizeLogTime = now
                self.logAction("Resize \(Int(size.width))x\(Int(size.height))")
            }
        }

        publishSnapshot()
    }

    func stopRecording(revealInFinder: Bool = true) {
        guard isRecording else { return }
        let now = CACurrentMediaTime()
        flushBackgroundSpans(now: now)
        isRecording = false
        PerfProbe.setRecording(false)

        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
            self.resizeObserver = nil
        }

        let report = buildTraceReport(endTime: now)
        if let savedURL = saveTraceReport(report) {
            lastSavedTraceURL = savedURL
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(savedURL.path, forType: .string)
            if revealInFinder {
                NSWorkspace.shared.activateFileViewerSelecting([savedURL])
            }
        }
        publishSnapshot()
    }

    func logAction(_ description: String, screen: String? = nil) {
        guard isRecording else { return }
        let now = CACurrentMediaTime()
        lastActionLabel = description
        lastActionTime = now
        appendTrace(
            category: .action,
            screen: screen ?? contextProvider?() ?? "App",
            message: description,
            now: now,
        )
    }

    func revealLastTrace() {
        guard let url = lastSavedTraceURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyLastTracePath() {
        guard let url = lastSavedTraceURL else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url.path, forType: .string)
    }

    func recordRender(_ viewName: String) {
        guard isRecording else { return }
        totalRenderCounts[viewName, default: 0] += 1
        sinceSpikeRenderCounts[viewName, default: 0] += 1
    }

    func recordSpan(_ span: PerfSpanRecord) {
        guard isRecording else { return }
        var agg = spanAggregates[span.name] ?? (0, 0, 0)
        agg.count += 1
        agg.totalMs += span.durationMs
        agg.maxMs = max(agg.maxMs, span.durationMs)
        spanAggregates[span.name] = agg

        recentSpans.append(span)
        if recentSpans.count > 16 {
            recentSpans.removeFirst(recentSpans.count - 16)
        }

        let threadTag = span.isBackground ? "bg" : "main"
        let detailText = span.detail.map { " (\($0))" } ?? ""
        appendTrace(
            category: .span,
            screen: contextProvider?() ?? "App",
            message: String(format: "%@%@ [%@]", span.name, detailText, threadTag),
            kind: threadTag.uppercased(),
            durationMs: span.durationMs,
            now: span.endTime,
            includeCorrelation: false,
        )
    }

    private func flushBackgroundSpans(now: CFTimeInterval) {
        let drained = PerfProbe.drainBackgroundSpans()
        guard !drained.isEmpty else { return }
        for rec in drained {
            recordSpan(rec)
        }
    }

    private func buildSpikeDetailHint(now: CFTimeInterval) -> String? {
        var parts: [String] = []

        // Top view re-renders since the previous spike
        if !sinceSpikeRenderCounts.isEmpty {
            let topRenders = sinceSpikeRenderCounts
                .sorted { $0.value > $1.value }
                .prefix(4)
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ",")
            parts.append("renders:[\(topRenders)]")
            sinceSpikeRenderCounts.removeAll(keepingCapacity: true)
        }

        // Code spans finished within the last 450ms
        let freshSpans = recentSpans.filter { now - $0.endTime <= 0.45 }
        if !freshSpans.isEmpty {
            let topSpans = freshSpans
                .sorted { $0.durationMs > $1.durationMs }
                .prefix(3)
                .map { String(format: "%@(%.0fms%@)", $0.name, $0.durationMs, $0.isBackground ? ",bg" : "") }
                .joined(separator: ",")
            parts.append("spans:[\(topSpans)]")
        }

        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func recordUserInputEvent(_ description: String, isScroll: Bool, now: CFTimeInterval) {
        guard isRecording else { return }
        lastActionLabel = description
        lastActionTime = now
        appendTrace(
            category: isScroll ? .scroll : .action,
            screen: contextProvider?() ?? "App",
            message: description,
            now: now,
        )
    }

    private func appendTrace(
        category: TraceEntry.Category,
        screen: String,
        message: String,
        kind: String? = nil,
        durationMs: Double? = nil,
        now: CFTimeInterval,
        includeCorrelation: Bool = false,
        detailHint: String? = nil,
    ) {
        guard isRecording, traceEntries.count < maxTraceEntries else { return }
        let offset = max(0, now - recordingStartTime)
        let sinceMs = includeCorrelation ? max(0, (now - lastActionTime) * 1000.0) : nil
        traceEntries.append(
            TraceEntry(
                offsetSec: offset,
                category: category,
                screen: screen,
                message: message,
                kind: kind,
                durationMs: durationMs,
                actionCorrelation: includeCorrelation ? lastActionLabel : nil,
                sinceActionMs: sinceMs,
                cpuTotal: includeCorrelation || category == .stat ? lastTotalCPU : nil,
                cpuMain: includeCorrelation || category == .stat ? lastMainCPU : nil,
                ramMB: includeCorrelation || category == .stat ? lastMemoryMB : nil,
                detailHint: detailHint,
            ),
        )
    }

    private static func identifyElement(in win: NSWindow, atWindowPoint loc: NSPoint, isScroll: Bool) -> String? {
        // Never call win.accessibilityHitTest() synchronously inside NSEvent monitors:
        // on macOS 26 SwiftUI it forces AccessibilityViewGraph to update the entire window tree,
        // stalling clicks and scroll starts. Use lightweight AppKit NSView hitTest instead.
        guard let hit = win.contentView?.hitTest(loc) else { return nil }
        var view: NSView? = hit
        for _ in 0 ..< 10 {
            guard let v = view else { break }
            let ident = v.identifier?.rawValue ?? ""
            if !ident.isEmpty, !ident.hasPrefix("_NS") {
                if isScroll, ident.hasPrefix("scroll.") { return ident }
                if !isScroll { return ident }
            }
            if !isScroll, let btn = v as? NSButton {
                let title = btn.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { return "Button \"\(String(title.prefix(32)))\"" }
                return "Button"
            }
            if isScroll, v is NSScrollView {
                return "NSScrollView"
            }
            view = v.superview
        }
        return nil
    }

    private static func describeEvent(_ event: NSEvent) -> String? {
        switch event.type {
        case .leftMouseDown:
            guard let win = event.window else { return "Click" }
            let loc = event.locationInWindow
            let winW = max(1, win.frame.width)
            let winH = max(1, win.frame.height)
            let relX = Int((loc.x / winW) * 100)
            let relY = Int(((winH - loc.y) / winH) * 100)
            var zone = "body"
            if loc.y >= winH - 52 {
                zone = "topbar"
            } else if loc.y <= 92 {
                zone = "dock"
            } else if loc.x <= 240 {
                zone = "left"
            } else if loc.x >= winW - 350 {
                zone = "right"
            }
            if let element = identifyElement(in: win, atWindowPoint: loc, isScroll: false) {
                return "Click [\(element)] (\(zone) \(relX)%,\(relY)%)"
            }
            return "Click (\(zone) \(relX)%,\(relY)%)"

        case .keyDown:
            guard !event.isARepeat else { return nil }
            // Never log characters typed into text fields or search inputs
            if let responder = event.window?.firstResponder,
               responder is NSTextView || responder is NSTextField
            {
                return "Key input (text field)"
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            var parts: [String] = []
            if mods.contains(.control) { parts.append("Ctrl") }
            if mods.contains(.option) { parts.append("Opt") }
            if mods.contains(.shift) { parts.append("Shift") }
            if mods.contains(.command) { parts.append("Cmd") }
            let keyName: String = switch event.keyCode {
            case 49: "Space"
            case 123: "Left"
            case 124: "Right"
            case 125: "Down"
            case 126: "Up"
            case 53: "Esc"
            case 36: "Enter"
            default:
                event.charactersIgnoringModifiers?.uppercased() ?? "key\(event.keyCode)"
            }
            parts.append(keyName)
            return "Key \(parts.joined(separator: "+"))"

        case .scrollWheel:
            if event.phase == .began {
                if let win = event.window {
                    let loc = event.locationInWindow
                    let winW = max(1, win.frame.width)
                    let zone = loc.x <= 240 ? "left" : (loc.x >= winW - 350 ? "right" : "body")
                    if let target = identifyElement(in: win, atWindowPoint: loc, isScroll: true) {
                        return "Scroll began [\(target)] (\(zone))"
                    }
                    return "Scroll began (\(zone))"
                }
                return "Scroll gesture began"
            }
            if event.phase == .ended && event.momentumPhase == [] {
                return "Scroll gesture ended"
            }
            if event.momentumPhase == .ended {
                return "Scroll momentum ended"
            }
            return nil

        default:
            return nil
        }
    }

    private func buildTraceReport(endTime: CFTimeInterval) -> String {
        let totalDuration = max(0, endTime - recordingStartTime)
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let cpus = ProcessInfo.processInfo.processorCount
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"

        var lines: [String] = []
        lines.append("=== Glidify Performance Trace ===")
        if let start = recordingStartDate {
            lines.append("Started:  \(ISO8601DateFormatter().string(from: start))")
        }
        lines.append(String(format: "Duration: %.1fs | Display: %dHz | macOS: %@ | CPUs: %d | Glidify v%@ (%@)", totalDuration, refreshRateHz, os, cpus, version, build))
        lines.append("Events:   \(traceEntries.count) | Hitches: \(traceSpikeCount) | Freezes (>=45-50ms): \(traceFreezeCount) | ScrollJitter: \(scrollJitterCount)")
        lines.append("")

        let spikes = traceEntries.filter { $0.category == .hitch || $0.category == .freeze }

        // Group spikes by screen
        var byScreen: [String: (count: Int, freezes: Int, worst: Double, total: Double)] = [:]
        var byAction: [String: (count: Int, freezes: Int, worst: Double, total: Double)] = [:]
        var byKind: [String: (count: Int, worst: Double)] = [:]

        for s in spikes {
            let dur = s.durationMs ?? 0
            let isF = s.category == .freeze ? 1 : 0
            var sc = byScreen[s.screen] ?? (0, 0, 0, 0)
            sc.count += 1; sc.freezes += isF; sc.worst = max(sc.worst, dur); sc.total += dur
            byScreen[s.screen] = sc

            let act = s.actionCorrelation ?? "unknown"
            var ac = byAction[act] ?? (0, 0, 0, 0)
            ac.count += 1; ac.freezes += isF; ac.worst = max(ac.worst, dur); ac.total += dur
            byAction[act] = ac

            let k = s.kind ?? "?"
            var kc = byKind[k] ?? (0, 0)
            kc.count += 1; kc.worst = max(kc.worst, dur)
            byKind[k] = kc
        }

        func pad(_ text: String, _ width: Int) -> String {
            text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
        }

        lines.append("--- Spikes by Type ---")
        if byKind.isEmpty {
            lines.append("  (none)")
        } else {
            for (k, v) in byKind.sorted(by: { $0.value.count > $1.value.count }) {
                lines.append(String(format: "  %@  count=%-4d  worst=%.1fms", pad(k, 4), v.count, v.worst))
            }
        }
        lines.append("")

        lines.append("--- Spikes by Screen ---")
        if byScreen.isEmpty {
            lines.append("  (none)")
        } else {
            for (screen, v) in byScreen.sorted(by: { ($0.value.freezes, $0.value.worst) > ($1.value.freezes, $1.value.worst) }) {
                lines.append(String(format: "  %@  hitches=%-4d freezes=%-3d worst=%5.1fms total=%.0fms", pad(screen, 12), v.count, v.freezes, v.worst, v.total))
            }
        }
        lines.append("")

        lines.append("--- Top Correlated Actions (by freezes & worst frame) ---")
        if byAction.isEmpty {
            lines.append("  (none)")
        } else {
            for (action, v) in byAction.sorted(by: { ($0.value.freezes, $0.value.worst, $0.value.count) > ($1.value.freezes, $1.value.worst, $1.value.count) }).prefix(15) {
                lines.append(String(format: "  hitches=%-3d freezes=%-2d worst=%5.1fms  |  %@", v.count, v.freezes, v.worst, action))
            }
        }
        lines.append("")

        lines.append("--- Worst 20 Spikes ---")
        if spikes.isEmpty {
            lines.append("  (none)")
        } else {
            for s in spikes.sorted(by: { ($0.durationMs ?? 0) > ($1.durationMs ?? 0) }).prefix(20) {
                let dur = s.durationMs ?? 0
                let since = s.sinceActionMs.map { String(format: "+%.0fms", $0) } ?? ""
                let cpu = s.cpuTotal.map { String(format: "CPU:%.0f%%", $0) } ?? ""
                let main = s.cpuMain.map { String(format: "MAIN:%.0f%%", $0) } ?? ""
                let ram = s.ramMB.map { String(format: "RAM:%.0fM", $0) } ?? ""
                let hint = s.detailHint.map { "  \($0)" } ?? ""
                lines.append(String(format: "  [+%6.2fs] %@ %@ %5.1fms  [%@]  (%@ after %@)  %@ %@ %@%@", s.offsetSec, pad(s.category.rawValue, 6), pad(s.kind ?? "?", 3), dur, s.screen, since, s.actionCorrelation ?? "?", cpu, main, ram, hint))
            }
        }
        lines.append("")

        lines.append("--- Top View Re-renders ---")
        if totalRenderCounts.isEmpty {
            lines.append("  (none)")
        } else {
            for (viewName, count) in totalRenderCounts.sorted(by: { $0.value > $1.value }).prefix(20) {
                lines.append(String(format: "  %@  count=%d", pad(viewName, 26), count))
            }
        }
        lines.append("")

        lines.append("--- Slowest Code Spans (>=2.5ms) ---")
        if spanAggregates.isEmpty {
            lines.append("  (none)")
        } else {
            for (name, v) in spanAggregates.sorted(by: { $0.value.totalMs > $1.value.totalMs }).prefix(20) {
                let avg = v.count > 0 ? v.totalMs / Double(v.count) : 0
                lines.append(String(format: "  %@  count=%-4d avg=%5.1fms max=%6.1fms total=%7.1fms", pad(name, 30), v.count, avg, v.maxMs, v.totalMs))
            }
        }
        lines.append("")

        lines.append("--- Chronological Timeline ---")
        for e in traceEntries {
            switch e.category {
            case .action, .scroll:
                lines.append(String(format: "[+%6.2fs] %@ [%@] %@", e.offsetSec, e.category.rawValue, pad(e.screen, 10), e.message))
            case .span:
                let dur = e.durationMs ?? 0
                lines.append(String(format: "[+%6.2fs] %@ [%@] %@ %5.1fms  %@", e.offsetSec, e.category.rawValue, pad(e.screen, 10), pad(e.kind ?? "?", 4), dur, e.message))
            case .hitch, .freeze:
                let dur = e.durationMs ?? 0
                let since = e.sinceActionMs.map { String(format: "+%.0fms", $0) } ?? ""
                let cpu = e.cpuTotal.map { String(format: "CPU:%.0f%%", $0) } ?? ""
                let main = e.cpuMain.map { String(format: "MAIN:%.0f%%", $0) } ?? ""
                let ram = e.ramMB.map { String(format: "RAM:%.0fM", $0) } ?? ""
                let hint = e.detailHint.map { "  \($0)" } ?? ""
                lines.append(String(format: "[+%6.2fs] %@ [%@] %@ %5.1fms  (%@ after %@)  %@ %@ %@%@", e.offsetSec, e.category.rawValue, pad(e.screen, 10), pad(e.kind ?? "?", 3), dur, since, e.actionCorrelation ?? "?", cpu, main, ram, hint))
            case .stat:
                lines.append(String(format: "[+%6.2fs] %@ [%@] %@", e.offsetSec, e.category.rawValue, pad(e.screen, 10), e.message))
            }
        }
        if traceEntries.count >= maxTraceEntries {
            lines.append("... (trace capped at \(maxTraceEntries) entries)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func saveTraceReport(_ content: String) -> URL? {
        let fm = FileManager.default
        guard let libDir = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let logsDir = libDir.appendingPathComponent("Logs/Glidify", isDirectory: true)
        do {
            try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
            let stamp = Self.fileTimestampFormatter.string(from: Date())
            let url = logsDir.appendingPathComponent("perf-trace-\(stamp).txt")
            try content.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Telemetry Callbacks

    private func handleRunLoop(activity: CFRunLoopActivity, now: CFTimeInterval) {
        if activity.contains(.afterWaiting) || activity.contains(.beforeTimers) || activity.contains(.beforeSources) {
            if runLoopTurnStart == 0 {
                runLoopTurnStart = now
            }
        } else if activity.contains(.beforeWaiting) {
            guard runLoopTurnStart > 0 else { return }
            let busyMs = (now - runLoopTurnStart) * 1000.0
            runLoopTurnStart = 0

            guard busyMs > 0.2 && busyMs <= 5000.0 else { return }
            windowRunLoopPeakMs = max(windowRunLoopPeakMs, busyMs)

            let hitchThreshold = max(expectedFrameMs * 1.10, 18.0)
            if busyMs >= hitchThreshold {
                recordSpike(durationMs: busyMs, kind: "RL", isFreeze: busyMs >= 45.0, now: now)
            }
        }
    }

    private func handleScrollBoundsChange(clipID: ObjectIdentifier, originY: CGFloat, now: CFTimeInterval) {
        guard lastScrollClipID == clipID else {
            lastScrollClipID = clipID
            lastScrollOriginY = originY
            lastScrollEventTime = now
            scrollPrevStep = 0
            return
        }

        let gapMs = (now - lastScrollEventTime) * 1000.0
        let dy = abs(originY - lastScrollOriginY)
        lastScrollOriginY = originY
        lastScrollEventTime = now

        guard gapMs > 1.0 && gapMs < 220.0, dy > 0.5 else {
            scrollPrevStep = 0
            return
        }

        windowScrollGapMs = max(windowScrollGapMs, gapMs)
        recentScrollGapMs = max(recentScrollGapMs, gapMs)

        let isGapStutter = gapMs >= max(expectedFrameMs * 1.55, 26.0)
        let isJumpStutter = scrollPrevStep >= 6.0 && dy >= 28.0 && dy > scrollPrevStep * 3.2
        if isGapStutter || isJumpStutter {
            scrollJitterCount += 1
            let reportedMs = isGapStutter ? gapMs : max(gapMs, expectedFrameMs * 1.8)
            recordSpike(
                durationMs: reportedMs,
                kind: isGapStutter ? "SCR" : "JMP",
                isFreeze: reportedMs >= 50.0,
                now: now,
            )
        }
        scrollPrevStep = scrollPrevStep * 0.4 + dy * 0.6
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let ts = link.timestamp

        guard lastTimestamp > 0 else {
            lastTimestamp = ts
            let stepMs = (link.targetTimestamp - ts) * 1000.0
            if stepMs >= 4.0 && stepMs <= 33.4 {
                expectedFrameMs = stepMs
                refreshRateHz = max(30, Int((1000.0 / stepMs).rounded()))
            }
            return
        }

        let dtMs = (ts - lastTimestamp) * 1000.0
        lastTimestamp = ts

        let dispatchLagMs = max(0, (now - ts) * 1000.0)
        if dispatchLagMs <= 5000.0 {
            windowDispatchLagMs = max(windowDispatchLagMs, dispatchLagMs)
        }

        guard dtMs > 0.1 && dtMs <= 5000.0 else { return }

        let targetDelta = (link.targetTimestamp - ts) * 1000.0
        if targetDelta >= 4.0 && targetDelta <= 33.4 {
            expectedFrameMs = expectedFrameMs * 0.85 + targetDelta * 0.15
            refreshRateHz = max(30, Int((1000.0 / expectedFrameMs).rounded()))
        }

        let effectiveMs = max(dtMs, dispatchLagMs)
        frameRing[ringIndex] = effectiveMs
        ringIndex = (ringIndex + 1) % ringCapacity
        ringCount = min(ringCount + 1, ringCapacity)

        windowPeakFrameMs = max(windowPeakFrameMs, effectiveMs)
        windowHasFrame = true
        worstFrameMs = max(worstFrameMs, effectiveMs)

        let hitchThreshold = max(expectedFrameMs * 1.55, 22.0)
        if effectiveMs >= hitchThreshold {
            let isScrollActive = (now - lastScrollEventTime) < 0.35
            let isIdleCoalescedTick = !isScrollActive
                && windowRunLoopPeakMs < 14.0
                && dispatchLagMs < 14.0
                && effectiveMs >= 32.0
                && effectiveMs <= 34.5
            if !isIdleCoalescedTick {
                recordSpike(durationMs: effectiveMs, kind: dispatchLagMs >= hitchThreshold ? "LAG" : "VSY", isFreeze: effectiveMs >= 50.0, now: now)
            }
        }
    }

    private func recordSpike(durationMs: Double, kind: String, isFreeze: Bool, now: CFTimeInterval) {
        hitchCount += 1
        if isFreeze {
            freezeCount += 1
        }
        worstFrameMs = max(worstFrameMs, durationMs)

        let screen = contextProvider?() ?? "App"

        if isRecording {
            flushBackgroundSpans(now: now)
            traceSpikeCount += 1
            if isFreeze { traceFreezeCount += 1 }
            let hint = isFreeze ? buildSpikeDetailHint(now: now) : nil
            appendTrace(
                category: isFreeze ? .freeze : .hitch,
                screen: screen,
                message: "\(kind) \(String(format: "%.1fms", durationMs))",
                kind: kind,
                durationMs: durationMs,
                now: now,
                includeCorrelation: true,
                detailHint: hint,
            )
        }

        // Throttle HUD visible log list (max ~6/sec) while keeping trace file unthrottled
        guard now - lastSpikeLogTime >= 0.16 else { return }
        lastSpikeLogTime = now

        let event = PerfSpikeEvent(
            timeText: Self.timeFormatter.string(from: Date()),
            durationMs: durationMs,
            kind: kind,
            isFreeze: isFreeze,
            context: screen,
        )
        recentSpikes.insert(event, at: 0)
        if recentSpikes.count > 6 {
            recentSpikes.removeLast(recentSpikes.count - 6)
        }
    }

    private func scheduleProcessMetricsSample(now: CFTimeInterval) {
        guard isMetricsRunning, !isSamplingMetrics else { return }
        let mainPort = mainThreadPort
        guard mainPort != thread_t(MACH_PORT_NULL) else { return }
        let shouldSampleCache = (now - lastCacheSampleTime) >= 2.0 || lastCacheSampleTime == 0
        if shouldSampleCache {
            lastCacheSampleTime = now
        }
        isSamplingMetrics = true
        metricsQueue.async { [weak self] in
            let proc = Self.sampleProcessMetrics(mainPort: mainPort)
            let cacheMemMB = shouldSampleCache ? Double(URLCache.shared.currentMemoryUsage) / (1024.0 * 1024.0) : nil
            let cacheDiskMB = shouldSampleCache ? Double(URLCache.shared.currentDiskUsage) / (1024.0 * 1024.0) : nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSamplingMetrics = false
                guard self.isMetricsRunning else { return }
                self.lastTotalCPU = proc.totalCPU
                self.lastMainCPU = proc.mainCPU
                self.lastMemoryMB = proc.memoryMB
                self.lastThreads = proc.threadCount
                if let cacheMemMB, let cacheDiskMB {
                    self.lastCacheMemoryMB = cacheMemMB
                    self.lastCacheDiskMB = cacheDiskMB
                }
            }
        }
    }

    private func publishSnapshot() {
        let now = CACurrentMediaTime()
        let isScrollActive = (now - lastScrollEventTime) < 0.35
        // Defer HUD SwiftUI redraws slightly during active live scrolling so the overlay never competes
        // with track-table cell creation; DisplayLink/RunLoop telemetry stays real-time.
        if !isRecording, isScrollActive, (now - lastPublishTime) < 1.0 {
            return
        }
        lastPublishTime = now

        let bucketFrameMs = max(windowHasFrame ? windowPeakFrameMs : 0, windowRunLoopPeakMs, windowDispatchLagMs)
        let bucketRLMs = windowRunLoopPeakMs
        let bucketLagMs = windowDispatchLagMs
        let bucketScrollGapMs = windowScrollGapMs

        windowPeakFrameMs = 0
        windowRunLoopPeakMs = 0
        windowDispatchLagMs = 0
        windowScrollGapMs = 0
        windowHasFrame = false

        if !isScrollActive {
            recentScrollGapMs *= 0.65
            if recentScrollGapMs < 1.0 { recentScrollGapMs = 0 }
        }

        if bucketFrameMs > 0 {
            frameHistory.append(bucketFrameMs)
            if frameHistory.count > 90 {
                frameHistory.removeFirst(frameHistory.count - 90)
            }
            recent5sPeaks.append(bucketFrameMs)
            if recent5sPeaks.count > 10 {
                recent5sPeaks.removeFirst(recent5sPeaks.count - 10)
            }
        }

        runLoopHistory.append(bucketRLMs)
        if runLoopHistory.count > 90 {
            runLoopHistory.removeFirst(runLoopHistory.count - 90)
        }
        recent5sRunLoopPeaks.append(bucketRLMs)
        if recent5sRunLoopPeaks.count > 10 {
            recent5sRunLoopPeaks.removeFirst(recent5sRunLoopPeaks.count - 10)
        }

        var avgMs = 0.0
        var p95Ms = 0.0
        var fps = 0.0
        var onePercentLow = 0.0

        if ringCount > 0 {
            let samples = Array(frameRing.prefix(ringCount))
            let total = samples.reduce(0.0, +)
            avgMs = total / Double(ringCount)
            fps = avgMs > 0 ? min(Double(refreshRateHz), 1000.0 / avgMs) : 0

            let sorted = samples.sorted()
            let p95Idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
            p95Ms = sorted[p95Idx]

            let slowCount = max(1, sorted.count / 50)
            let slowSlice = sorted.suffix(slowCount)
            let slowAvg = slowSlice.reduce(0.0, +) / Double(slowSlice.count)
            onePercentLow = slowAvg > 0 ? min(Double(refreshRateHz), 1000.0 / slowAvg) : 0
        }

        // Sample Mach thread stats & URLCache off the Main Thread so the HUD never stalls rendering.
        scheduleProcessMetricsSample(now: now)

        cpuHistory.append(lastTotalCPU)
        if cpuHistory.count > 60 {
            cpuHistory.removeFirst(cpuHistory.count - 60)
        }

        if isRecording, now - lastStatLogTime >= 1.0 {
            flushBackgroundSpans(now: now)
            lastStatLogTime = now
            appendTrace(
                category: .stat,
                screen: contextProvider?() ?? "App",
                message: String(format: "FPS:%.0f 1%%:%.0f RL:%.1fms LAG:%.1fms CPU:%.0f%% MAIN:%.0f%% RAM:%.0fM THR:%d", fps, onePercentLow, bucketRLMs, bucketLagMs, lastTotalCPU, lastMainCPU, lastMemoryMB, lastThreads),
                now: now,
            )
        }

        let peak5s = recent5sPeaks.max() ?? bucketFrameMs
        let rlPeak5s = recent5sRunLoopPeaks.max() ?? bucketRLMs

        snapshot = PerfSnapshot(
            fps: fps,
            onePercentLowFps: onePercentLow,
            refreshRateHz: refreshRateHz,
            avgFrameMs: avgMs,
            p95FrameMs: p95Ms,
            peak5sFrameMs: peak5s,
            worstFrameMs: worstFrameMs,
            runLoopBusyMs: bucketRLMs,
            runLoopPeak5sMs: rlPeak5s,
            dispatchLagMs: bucketLagMs,
            scrollJitterCount: scrollJitterCount,
            scrollPeakDeltaMs: max(bucketScrollGapMs, recentScrollGapMs),
            isScrollActive: isScrollActive,
            isRecording: isRecording,
            recordingSeconds: isRecording ? max(0, now - recordingStartTime) : 0,
            recordingEventCount: traceEntries.count,
            recordingSpikeCount: traceSpikeCount,
            frameHistoryMs: frameHistory,
            runLoopHistoryMs: runLoopHistory,
            cpuHistory: cpuHistory,
            totalCPUPercent: lastTotalCPU,
            mainThreadCPUPercent: lastMainCPU,
            memoryMB: lastMemoryMB,
            threadCount: lastThreads,
            urlCacheMemoryMB: lastCacheMemoryMB,
            urlCacheDiskMB: lastCacheDiskMB,
            hitchCount: hitchCount,
            freezeCount: freezeCount,
            recentSpikes: recentSpikes,
        )
    }

    private nonisolated static func sampleProcessMetrics(mainPort: thread_t) -> (totalCPU: Double, mainCPU: Double, memoryMB: Double, threadCount: Int) {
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
        var totalThreads = 0
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0

        if task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS,
           let list = threadList
        {
            totalThreads = Int(threadCount)
            for i in 0 ..< totalThreads {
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
                    if thread == mainPort {
                        mainCPU = pct
                    }
                }
                mach_port_deallocate(mach_task_self_, thread)
            }
            let listSize = vm_size_t(totalThreads * MemoryLayout<thread_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), listSize)
        }

        return (totalCPU, mainCPU, memoryMB, totalThreads)
    }
}
