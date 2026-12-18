//
//  DebugPerformanceOverlay.swift
//  Glidify
//
//  Floating real-time performance monitor HUD (FPS, frame times, hitches, freezes, CPU, RAM).
//

import SwiftUI

struct DebugPerformanceOverlay: View {
    let activeContext: String
    let inspectorOpen: Bool
    let sidebarOpen: Bool
    let isPlaying: Bool
    let uiScale: CGFloat
    let entitySummaryProvider: () -> String
    let trackLabel: String

    @State private var monitor = PerformanceMonitor()
    @State private var didCopyPath = false
    private let prefs = DebugHUDPreferences.shared

    private var snap: PerfSnapshot {
        monitor.snapshot
    }

    private var healthColor: Color {
        if snap.peak5sFrameMs >= 50 || snap.runLoopPeak5sMs >= 45 {
            return Color(red: 0.96, green: 0.32, blue: 0.32)
        }
        if snap.peak5sFrameMs >= 22 || snap.runLoopPeak5sMs >= 16 || snap.scrollPeakDeltaMs >= 26 {
            return Color(red: 0.96, green: 0.72, blue: 0.22)
        }
        return Color(red: 0.28, green: 0.84, blue: 0.48)
    }

    var body: some View {
        Group {
            if prefs.isCollapsed {
                collapsedPill
            } else {
                expandedCard
            }
        }
        .onAppear {
            monitor.start { activeContext }
            monitor.updateContext(activeContext)
        }
        .onDisappear {
            monitor.stop()
        }
        .onChange(of: activeContext) { old, new in
            monitor.updateContext(new)
            monitor.logAction("Navigate \(old) → \(new)", screen: new)
        }
        .onChange(of: sidebarOpen) { _, open in
            monitor.logAction("Sidebar \(open ? "open" : "close")")
        }
        .onChange(of: inspectorOpen) { _, open in
            monitor.logAction("Inspector \(open ? "open" : "close")")
        }
        .onChange(of: isPlaying) { _, playing in
            monitor.logAction("Playback \(playing ? "Play" : "Pause")")
        }
        .onChange(of: uiScale) { _, scale in
            monitor.logAction("UI Scale \(Int((scale * 100).rounded()))%")
        }
        .onChange(of: trackLabel) { _, track in
            monitor.logAction("Track: \(track)")
        }
    }

    // MARK: - Collapsed Pill

    private var collapsedPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(healthColor)
                .frame(width: 7, height: 7)

            Text(verbatim: "\(Int(snap.fps.rounded())) FPS")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)

            Text(verbatim: String(format: "%.1fms", snap.peak5sFrameMs))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(healthColor)

            if snap.freezeCount > 0 {
                Text(verbatim: "F:\(snap.freezeCount)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.96, green: 0.32, blue: 0.32))
            }

            Button {
                monitor.toggleRecording()
            } label: {
                Circle()
                    .fill(snap.isRecording ? Color(red: 0.98, green: 0.25, blue: 0.28) : Color.white.opacity(0.32))
                    .frame(width: 8, height: 8)
                    .frame(width: 16, height: 16)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .help(snap.isRecording ? "Stop & Save Log" : "Record Action Log")

            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    prefs.isCollapsed = false
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 18, height: 18)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Expand Debug HUD")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(Color(red: 0.07, green: 0.075, blue: 0.095).opacity(0.92)),
        )
        .overlay(
            Capsule()
                .strokeBorder(.white.opacity(0.14), lineWidth: 1),
        )
        .shadow(color: .black.opacity(0.42), radius: 14, y: 5)
    }

    // MARK: - Expanded HUD

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            headerBar

            recordControlsBar

            Divider().overlay(.white.opacity(0.08))

            fpsAndFrameRow

            deepDiagnosticsRow

            frameGraph

            Divider().overlay(.white.opacity(0.08))

            cpuAndMemoryBlock

            Divider().overlay(.white.opacity(0.08))

            hitchesSection

            Divider().overlay(.white.opacity(0.08))

            contextFooter
        }
        .padding(11)
        .frame(width: 264)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.07, green: 0.075, blue: 0.095).opacity(0.92)),
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1),
        )
        .shadow(color: .black.opacity(0.48), radius: 22, y: 8)
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(healthColor)
                .frame(width: 7, height: 7)

            Text(verbatim: "PERF HUD")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.92))

            Text(verbatim: "\(snap.refreshRateHz)Hz")
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.68))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(.white.opacity(0.10), in: Capsule())

            Spacer()

            hudIconButton("arrow.left.arrow.right", help: "Switch Side") {
                withAnimation(.easeOut(duration: 0.16)) {
                    prefs.side = prefs.side == .trailing ? .leading : .trailing
                }
            }

            hudIconButton("arrow.counterclockwise", help: "Reset Counters") {
                monitor.resetStats()
            }

            hudIconButton("minus", help: "Collapse") {
                withAnimation(.easeOut(duration: 0.16)) {
                    prefs.isCollapsed = true
                }
            }

            hudIconButton("xmark", help: "Close HUD") {
                prefs.isPerformanceHUDEnabled = false
            }
        }
    }

    private var recordControlsBar: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                didCopyPath = false
                monitor.toggleRecording()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(snap.isRecording ? Color(red: 1.0, green: 0.28, blue: 0.30) : Color(red: 0.96, green: 0.32, blue: 0.32))
                        .frame(width: 7, height: 7)

                    if snap.isRecording {
                        let secs = Int(snap.recordingSeconds)
                        Text(verbatim: String(format: "STOP  %02d:%02d", secs / 60, secs % 60))
                            .fontWeight(.bold)
                        Spacer()
                        Text(verbatim: "\(snap.recordingEventCount) ev · \(snap.recordingSpikeCount) spk")
                            .foregroundStyle(.white.opacity(0.75))
                    } else {
                        Text(verbatim: "Record Trace Log")
                            .fontWeight(.semibold)
                        Spacer()
                        Text(verbatim: "actions + spikes")
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.95))
                .padding(.horizontal, 8)
                .padding(.vertical, 5.5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(snap.isRecording ? Color(red: 0.72, green: 0.14, blue: 0.16).opacity(0.45) : .white.opacity(0.07)),
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            snap.isRecording ? Color(red: 0.98, green: 0.32, blue: 0.32).opacity(0.75) : .white.opacity(0.10),
                            lineWidth: 1,
                        ),
                )
            }
            .buttonStyle(.plain)

            if !snap.isRecording, let savedURL = monitor.lastSavedTraceURL {
                HStack(spacing: 5) {
                    Text(verbatim: savedURL.lastPathComponent)
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(Color(red: 0.42, green: 0.88, blue: 0.56))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 2)

                    Button(didCopyPath ? "Copied" : "Copy") {
                        monitor.copyLastTracePath()
                        didCopyPath = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))

                    Button("Show") {
                        monitor.revealLastTrace()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
                }
            }
        }
    }

    private func hudIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))
                .frame(width: 18, height: 18)
                .background(.white.opacity(0.07), in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var fpsAndFrameRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: "\(Int(snap.fps.rounded()))")
                        .font(.system(size: 23, weight: .bold, design: .monospaced))
                        .foregroundStyle(healthColor)
                    Text(verbatim: "FPS")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }
                Text(verbatim: "1% low: \(Int(snap.onePercentLowFps.rounded()))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.60))
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 6) {
                    metricChip(label: "AVG", value: String(format: "%.1fms", snap.avgFrameMs))
                    metricChip(label: "P95", value: String(format: "%.1fms", snap.p95FrameMs))
                }
                Text(verbatim: String(format: "5s peak: %.1f ms", snap.peak5sFrameMs))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(healthColor)
            }
        }
    }

    private var deepDiagnosticsRow: some View {
        HStack(spacing: 6) {
            metricChip(label: "RL", value: String(format: "%.1fms", snap.runLoopPeak5sMs))
            Spacer()
            metricChip(label: "LAG", value: String(format: "%.1fms", snap.dispatchLagMs))
            Spacer()
            HStack(spacing: 3) {
                if snap.isScrollActive {
                    Circle()
                        .fill(Color(red: 0.34, green: 0.78, blue: 0.94))
                        .frame(width: 5, height: 5)
                }
                Text(verbatim: "SCR")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
                Text(verbatim: "\(snap.scrollJitterCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(snap.scrollJitterCount > 0 ? Color(red: 0.96, green: 0.72, blue: 0.22) : .white.opacity(0.88))
            }
        }
    }

    private func metricChip(label: String, value: String) -> some View {
        HStack(spacing: 3) {
            Text(verbatim: label)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.45))
            Text(verbatim: value)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.88))
        }
    }

    private var frameGraph: some View {
        let samples = snap.frameHistoryMs
        let maxPeak = max(45.0, min(200.0, samples.max() ?? 45.0))

        return VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    let ref16Y = size.height * (1.0 - min(1.0, 16.67 / maxPeak))
                    let ref33Y = size.height * (1.0 - min(1.0, 33.33 / maxPeak))

                    var line16 = Path()
                    line16.move(to: CGPoint(x: 0, y: ref16Y))
                    line16.addLine(to: CGPoint(x: size.width, y: ref16Y))
                    ctx.stroke(
                        line16,
                        with: .color(.white.opacity(0.16)),
                        style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]),
                    )

                    var line33 = Path()
                    line33.move(to: CGPoint(x: 0, y: ref33Y))
                    line33.addLine(to: CGPoint(x: size.width, y: ref33Y))
                    ctx.stroke(
                        line33,
                        with: .color(Color(red: 0.96, green: 0.72, blue: 0.22).opacity(0.28)),
                        style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]),
                    )

                    guard !samples.isEmpty else { return }
                    let maxBars = 90
                    let step = size.width / CGFloat(maxBars)
                    let barW = max(1.4, step - 0.8)
                    let startOffset = max(0, maxBars - samples.count)

                    for (idx, ms) in samples.suffix(maxBars).enumerated() {
                        let norm = min(1.0, max(0.04, ms / maxPeak))
                        let barH = max(2.0, CGFloat(norm) * (size.height - 2))
                        let x = CGFloat(startOffset + idx) * step
                        let rect = CGRect(x: x, y: size.height - barH, width: barW, height: barH)
                        let color: Color = if ms >= 50 {
                            Color(red: 0.96, green: 0.32, blue: 0.32)
                        } else if ms >= 22 {
                            Color(red: 0.96, green: 0.72, blue: 0.22)
                        } else {
                            Color(red: 0.28, green: 0.84, blue: 0.48)
                        }
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(color))
                    }
                }
                .frame(height: 54)
                .background(.white.opacity(0.04), in: .rect(cornerRadius: 6))

                HStack {
                    Text(verbatim: "Frame Time (22s)")
                    Spacer()
                    Text(verbatim: String(format: "scale 0..%.0fms", maxPeak))
                }
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.horizontal, 5)
                .padding(.top, 3)
            }
        }
    }

    private var cpuAndMemoryBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                metricChip(label: "CPU", value: String(format: "%.1f%%", snap.totalCPUPercent))
                Spacer()
                metricChip(label: "MAIN", value: String(format: "%.1f%%", snap.mainThreadCPUPercent))
                Spacer()
                metricChip(label: "THR", value: "\(snap.threadCount)")
            }

            HStack {
                metricChip(label: "RAM", value: String(format: "%.0f MB", snap.memoryMB))
                Spacer()
                metricChip(
                    label: "CACHE",
                    value: String(format: "%.0f/%.0fM", snap.urlCacheMemoryMB, snap.urlCacheDiskMB),
                )
            }

            Canvas { ctx, size in
                let samples = snap.cpuHistory
                guard samples.count > 1 else { return }
                let maxCPU = max(100.0, samples.max() ?? 100.0)
                let step = size.width / CGFloat(max(1, samples.count - 1))

                var path = Path()
                for (idx, val) in samples.enumerated() {
                    let x = CGFloat(idx) * step
                    let y = size.height - CGFloat(min(1.0, val / maxCPU)) * (size.height - 4) - 2
                    if idx == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                ctx.stroke(
                    path,
                    with: .color(Color(red: 0.34, green: 0.78, blue: 0.94)),
                    lineWidth: 1.5,
                )
            }
            .frame(height: 26)
            .background(.white.opacity(0.04), in: .rect(cornerRadius: 5))
        }
    }

    private var hitchesSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                statPill(label: "HITCH", value: "\(snap.hitchCount)", tint: snap.hitchCount > 0 ? Color(red: 0.96, green: 0.72, blue: 0.22) : .white.opacity(0.75))
                Spacer()
                statPill(label: "FREEZE", value: "\(snap.freezeCount)", tint: snap.freezeCount > 0 ? Color(red: 0.96, green: 0.32, blue: 0.32) : .white.opacity(0.75))
                Spacer()
                statPill(
                    label: "WORST",
                    value: String(format: "%.0fms", snap.worstFrameMs),
                    tint: snap.worstFrameMs >= 50 ? Color(red: 0.96, green: 0.32, blue: 0.32) : .white.opacity(0.75),
                )
            }

            if snap.recentSpikes.isEmpty {
                Text(verbatim: "No hitches (>22ms) recorded")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.42))
            } else {
                VStack(alignment: .leading, spacing: 2.5) {
                    ForEach(snap.recentSpikes.prefix(5)) { spike in
                        HStack(spacing: 4) {
                            Text(verbatim: spike.timeText)
                                .foregroundStyle(.white.opacity(0.45))
                            Text(verbatim: spike.kind)
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(spike.isFreeze ? Color(red: 0.96, green: 0.32, blue: 0.32) : Color(red: 0.96, green: 0.72, blue: 0.22))
                                .frame(width: 22, alignment: .leading)
                            Text(verbatim: String(format: "%3.0fms", spike.durationMs))
                                .fontWeight(.semibold)
                                .foregroundStyle(spike.isFreeze ? Color(red: 0.96, green: 0.32, blue: 0.32) : Color(red: 0.96, green: 0.72, blue: 0.22))
                            Text(verbatim: spike.context)
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 9.5, design: .monospaced))
                    }
                }
            }
        }
    }

    private func statPill(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: label)
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.45))
            Text(verbatim: value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
        }
    }

    private var contextFooter: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(verbatim: "\(activeContext) · \(isPlaying ? "Playing" : "Paused")")
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Text(verbatim: "\(Int((uiScale * 100).rounded()))%")
                    .foregroundStyle(.white.opacity(0.50))
            }
            HStack {
                Text(verbatim: "S:\(sidebarOpen ? "1" : "0") I:\(inspectorOpen ? "1" : "0")")
                Spacer()
                Text(verbatim: entitySummaryProvider())
            }
            .foregroundStyle(.white.opacity(0.48))
        }
        .font(.system(size: 9.5, design: .monospaced))
    }
}
