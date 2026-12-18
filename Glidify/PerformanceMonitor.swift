//
//  PerformanceMonitor.swift
//  Glidify
//
//  Real-time CADisplayLink, RunLoop busy-time, dispatch lag, scroll-jitter,
//  and Mach process CPU/RAM telemetry.
//

import AppKit
import CoreFoundation
import Darwin.Mach
import Foundation
import Observation
import QuartzCore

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

@MainActor
@Observable
final class PerformanceMonitor: NSObject {
    private(set) var snapshot = PerfSnapshot.empty

    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var publishTimer: Timer?
    @ObservationIgnored private var runLoopObserver: CFRunLoopObserver?
    @ObservationIgnored private var scrollBoundsObserver: NSObjectProtocol?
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

    // Scroll jitter tracking (catches uneven visual steps on NSClipView even at flat 60Hz VSync)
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

    @ObservationIgnored private var worstFrameMs: Double = 0
    @ObservationIgnored private var hitchCount: Int = 0
    @ObservationIgnored private var freezeCount: Int = 0
    @ObservationIgnored private var recentSpikes: [PerfSpikeEvent] = []
    @ObservationIgnored private var lastSpikeLogTime: CFTimeInterval = 0

    @ObservationIgnored private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func start(contextProvider: @escaping @MainActor () -> String) {
        self.contextProvider = contextProvider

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

        if publishTimer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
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

            // Catch main-thread stalls even if VSync timestamp stayed even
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

        // Active gesture/momentum window (ignore pauses > 220ms between separate swipes)
        guard gapMs > 1.0 && gapMs < 220.0, dy > 0.5 else {
            scrollPrevStep = 0
            return
        }

        windowScrollGapMs = max(windowScrollGapMs, gapMs)
        recentScrollGapMs = max(recentScrollGapMs, gapMs)

        // Detect either a dropped scroll frame gap (> 26ms on 60Hz) or a sudden step jump (> 3.2x previous step)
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

        // Dispatch lag catches when the main thread was late handling this VSync callback
        let dispatchLagMs = max(0, (now - ts) * 1000.0)
        if dispatchLagMs <= 5000.0 {
            windowDispatchLagMs = max(windowDispatchLagMs, dispatchLagMs)
        }

        // Ignore sleep/background suspension jumps (> 5s) or duplicate timestamps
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
            recordSpike(durationMs: effectiveMs, kind: dispatchLagMs >= hitchThreshold ? "LAG" : "VSY", isFreeze: effectiveMs >= 50.0, now: now)
        }
    }

    private func recordSpike(durationMs: Double, kind: String, isFreeze: Bool, now: CFTimeInterval) {
        hitchCount += 1
        if isFreeze {
            freezeCount += 1
        }
        worstFrameMs = max(worstFrameMs, durationMs)

        // Throttle log entries slightly (max ~6/sec) so one scroll burst doesn't wipe out previous context
        guard now - lastSpikeLogTime >= 0.16 else { return }
        lastSpikeLogTime = now

        let event = PerfSpikeEvent(
            timeText: Self.timeFormatter.string(from: Date()),
            durationMs: durationMs,
            kind: kind,
            isFreeze: isFreeze,
            context: contextProvider?() ?? "App",
        )
        recentSpikes.insert(event, at: 0)
        if recentSpikes.count > 6 {
            recentSpikes.removeLast(recentSpikes.count - 6)
        }
    }

    private func publishSnapshot() {
        let now = CACurrentMediaTime()
        let isScrollActive = (now - lastScrollEventTime) < 0.35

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
            if recent5sPeaks.count > 20 {
                recent5sPeaks.removeFirst(recent5sPeaks.count - 20)
            }
        }

        runLoopHistory.append(bucketRLMs)
        if runLoopHistory.count > 90 {
            runLoopHistory.removeFirst(runLoopHistory.count - 90)
        }
        recent5sRunLoopPeaks.append(bucketRLMs)
        if recent5sRunLoopPeaks.count > 20 {
            recent5sRunLoopPeaks.removeFirst(recent5sRunLoopPeaks.count - 20)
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

        let proc = Self.sampleProcessMetrics()
        cpuHistory.append(proc.totalCPU)
        if cpuHistory.count > 60 {
            cpuHistory.removeFirst(cpuHistory.count - 60)
        }

        let cacheMemMB = Double(URLCache.shared.currentMemoryUsage) / (1024.0 * 1024.0)
        let cacheDiskMB = Double(URLCache.shared.currentDiskUsage) / (1024.0 * 1024.0)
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
            frameHistoryMs: frameHistory,
            runLoopHistoryMs: runLoopHistory,
            cpuHistory: cpuHistory,
            totalCPUPercent: proc.totalCPU,
            mainThreadCPUPercent: proc.mainCPU,
            memoryMB: proc.memoryMB,
            threadCount: proc.threadCount,
            urlCacheMemoryMB: cacheMemMB,
            urlCacheDiskMB: cacheDiskMB,
            hitchCount: hitchCount,
            freezeCount: freezeCount,
            recentSpikes: recentSpikes,
        )
    }

    private static func sampleProcessMetrics() -> (totalCPU: Double, mainCPU: Double, memoryMB: Double, threadCount: Int) {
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
            let mainPort = mach_thread_self()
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
            mach_port_deallocate(mach_task_self_, mainPort)
            let listSize = vm_size_t(totalThreads * MemoryLayout<thread_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), listSize)
        }

        return (totalCPU, mainCPU, memoryMB, totalThreads)
    }
}
