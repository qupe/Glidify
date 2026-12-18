//
//  PerformanceMonitor.swift
//  Glidify
//
//  Real-time CADisplayLink frame-time, hitch/freeze, and Mach process CPU/RAM telemetry.
//

import AppKit
import Darwin.Mach
import Foundation
import Observation
import QuartzCore

struct PerfSpikeEvent: Identifiable, Equatable {
    let id = UUID()
    let timeText: String
    let durationMs: Double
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
    var frameHistoryMs: [Double]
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
        frameHistoryMs: [],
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
    @ObservationIgnored private var lastTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var expectedFrameMs: Double = 16.67
    @ObservationIgnored private var refreshRateHz: Int = 60
    @ObservationIgnored private var contextProvider: (@MainActor () -> String)?

    // Fixed ring buffer of recent frame durations (used for FPS / 1% low / p95)
    @ObservationIgnored private let ringCapacity = 120
    @ObservationIgnored private var frameRing = [Double](repeating: 0, count: 120)
    @ObservationIgnored private var ringIndex = 0
    @ObservationIgnored private var ringCount = 0

    // Rolling 0.25s history buckets (90 * 0.25s = 22.5s of frame-time peaks, 60 * 0.25s = 15s CPU)
    @ObservationIgnored private var frameHistory: [Double] = []
    @ObservationIgnored private var cpuHistory: [Double] = []
    @ObservationIgnored private var windowPeakFrameMs: Double = 0
    @ObservationIgnored private var windowFrameSumMs: Double = 0
    @ObservationIgnored private var windowFrameCount: Int = 0
    @ObservationIgnored private var recent5sPeaks: [Double] = []

    @ObservationIgnored private var worstFrameMs: Double = 0
    @ObservationIgnored private var hitchCount: Int = 0
    @ObservationIgnored private var freezeCount: Int = 0
    @ObservationIgnored private var recentSpikes: [PerfSpikeEvent] = []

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
        lastTimestamp = 0
    }

    func resetStats() {
        frameRing = [Double](repeating: 0, count: ringCapacity)
        ringIndex = 0
        ringCount = 0
        frameHistory.removeAll(keepingCapacity: true)
        cpuHistory.removeAll(keepingCapacity: true)
        windowPeakFrameMs = 0
        windowFrameSumMs = 0
        windowFrameCount = 0
        recent5sPeaks.removeAll(keepingCapacity: true)
        worstFrameMs = 0
        hitchCount = 0
        freezeCount = 0
        recentSpikes.removeAll(keepingCapacity: true)
        publishSnapshot()
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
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

        // Ignore sleep/background suspension jumps (> 5s) or duplicate timestamps
        guard dtMs > 0.1 && dtMs <= 5000.0 else { return }

        let targetDelta = (link.targetTimestamp - ts) * 1000.0
        if targetDelta >= 4.0 && targetDelta <= 33.4 {
            expectedFrameMs = expectedFrameMs * 0.85 + targetDelta * 0.15
            refreshRateHz = max(30, Int((1000.0 / expectedFrameMs).rounded()))
        }

        frameRing[ringIndex] = dtMs
        ringIndex = (ringIndex + 1) % ringCapacity
        ringCount = min(ringCount + 1, ringCapacity)

        windowPeakFrameMs = max(windowPeakFrameMs, dtMs)
        windowFrameSumMs += dtMs
        windowFrameCount += 1
        worstFrameMs = max(worstFrameMs, dtMs)

        let hitchThreshold = max(expectedFrameMs * 1.65, 22.0)
        if dtMs >= hitchThreshold {
            hitchCount += 1
            let isFreeze = dtMs >= 50.0
            if isFreeze {
                freezeCount += 1
            }
            let event = PerfSpikeEvent(
                timeText: Self.timeFormatter.string(from: Date()),
                durationMs: dtMs,
                isFreeze: isFreeze,
                context: contextProvider?() ?? "App",
            )
            recentSpikes.insert(event, at: 0)
            if recentSpikes.count > 6 {
                recentSpikes.removeLast(recentSpikes.count - 6)
            }
        }
    }

    private func publishSnapshot() {
        let bucketPeak = windowFrameCount > 0 ? windowPeakFrameMs : 0
        windowPeakFrameMs = 0
        windowFrameSumMs = 0
        windowFrameCount = 0

        if bucketPeak > 0 {
            frameHistory.append(bucketPeak)
            if frameHistory.count > 90 {
                frameHistory.removeFirst(frameHistory.count - 90)
            }
            recent5sPeaks.append(bucketPeak)
            if recent5sPeaks.count > 20 {
                recent5sPeaks.removeFirst(recent5sPeaks.count - 20)
            }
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
        let peak5s = recent5sPeaks.max() ?? bucketPeak

        snapshot = PerfSnapshot(
            fps: fps,
            onePercentLowFps: onePercentLow,
            refreshRateHz: refreshRateHz,
            avgFrameMs: avgMs,
            p95FrameMs: p95Ms,
            peak5sFrameMs: peak5s,
            worstFrameMs: worstFrameMs,
            frameHistoryMs: frameHistory,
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
