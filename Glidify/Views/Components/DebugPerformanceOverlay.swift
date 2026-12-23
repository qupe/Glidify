//
//  DebugPerformanceOverlay.swift
//  Glidify
//
//  Floating real-time performance monitor HUD (FPS, frame times, hitches, freezes, CPU, RAM).
//  Uses a single lightweight translucent material backing (no nested Liquid Glass views)
//  so monitoring adds minimal GPU/CPU overhead while matching Glidify's capsule aesthetic.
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
            return Color(red: 0.98, green: 0.36, blue: 0.36)
        }
        if snap.peak5sFrameMs >= 22 || snap.runLoopPeak5sMs >= 16 || snap.scrollPeakDeltaMs >= 26 {
            return Color(red: 0.98, green: 0.75, blue: 0.28)
        }
        return Color(red: 0.30, green: 0.86, blue: 0.52)
    }

    private var badColor: Color { Color(red: 0.98, green: 0.36, blue: 0.36) }
    private var warnColor: Color { Color(red: 0.98, green: 0.75, blue: 0.28) }
    private var goodColor: Color { Color(red: 0.30, green: 0.86, blue: 0.52) }
    private var cpuColor: Color { Color(red: 0.38, green: 0.80, blue: 0.96) }

    var body: some View {
        Group {
            if prefs.isCollapsed {
                collapsedPill
            } else {
                expandedCard
            }
        }
        .environment(\.colorScheme, .dark)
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

    // MARK: - Lightweight Glidify Surface

    @ViewBuilder
    private func hudSurface<S: InsettableShape>(in shape: S) -> some View {
        shape
            .fill(.ultraThinMaterial)
            .overlay(
                shape.fill(Color(red: 0.065, green: 0.070, blue: 0.090).opacity(0.68)),
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.22), .white.opacity(0.08)],
                        startPoint: .top,
                        endPoint: .bottom,
                    ),
                    lineWidth: 0.75,
                ),
            )
            .shadow(color: .black.opacity(0.28), radius: 12, y: 6)
    }

    private func hudWell<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(.white.opacity(0.05)),
            )
    }

    // MARK: - Collapsed Pill

    private var collapsedPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(healthColor)
                .frame(width: 7, height: 7)

            Text(verbatim: "\(Int(snap.fps.rounded())) FPS")
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.96))

            Text(verbatim: String(format: "%.1fms", snap.peak5sFrameMs))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(healthColor)

            if snap.freezeCount > 0 {
                Text(verbatim: "F:\(snap.freezeCount)")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(badColor)
                    .padding(.horizontal, 5)
                    .frame(height: 17)
                    .background(badColor.opacity(0.16), in: Capsule())
            }

            Button {
                monitor.toggleRecording()
            } label: {
                Circle()
                    .fill(snap.isRecording ? badColor : Color.white.opacity(0.28))
                    .frame(width: 7.5, height: 7.5)
                    .frame(width: 20, height: 20)
                    .background(.white.opacity(snap.isRecording ? 0.14 : 0.06), in: Circle())
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(snap.isRecording ? "Stop & Save Log" : "Record Action Log")

            HUDIconButton(symbol: "plus", size: 20, iconSize: 9.5, help: "Expand Debug HUD") {
                withAnimation(.easeOut(duration: 0.16)) {
                    prefs.isCollapsed = false
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 32)
        .background(hudSurface(in: Capsule()))
    }

    // MARK: - Expanded HUD

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerBar

            recordControlsBar

            hudWell {
                VStack(alignment: .leading, spacing: 8) {
                    fpsAndFrameRow
                    deepDiagnosticsRow
                    frameGraph
                }
            }

            hudWell {
                cpuAndMemoryBlock
            }

            hudWell {
                hitchesSection
            }

            contextFooter
        }
        .padding(11)
        .frame(width: 272)
        .background(hudSurface(in: RoundedRectangle(cornerRadius: 18, style: .continuous)))
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(healthColor)
                .frame(width: 7, height: 7)

            Text(verbatim: "Performance")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))

            Text(verbatim: "\(snap.refreshRateHz) Hz")
                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.72))
                .padding(.horizontal, 6)
                .frame(height: 17)
                .background(.white.opacity(0.10), in: Capsule())

            Spacer()

            HUDIconButton(symbol: "arrow.left.arrow.right", help: "Switch Side") {
                withAnimation(.easeOut(duration: 0.16)) {
                    prefs.side = prefs.side == .trailing ? .leading : .trailing
                }
            }

            HUDIconButton(symbol: "arrow.counterclockwise", help: "Reset Counters") {
                monitor.resetStats()
            }

            HUDIconButton(symbol: "minus", help: "Collapse") {
                withAnimation(.easeOut(duration: 0.16)) {
                    prefs.isCollapsed = true
                }
            }

            HUDIconButton(symbol: "xmark", help: "Close HUD") {
                prefs.isPerformanceHUDEnabled = false
            }
        }
        .padding(.horizontal, 2)
    }

    private var recordControlsBar: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                didCopyPath = false
                monitor.toggleRecording()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(badColor)
                        .frame(width: 7, height: 7)

                    if snap.isRecording {
                        let secs = Int(snap.recordingSeconds)
                        Text(verbatim: String(format: "Stop · %02d:%02d", secs / 60, secs % 60))
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        Spacer()
                        Text(verbatim: "\(snap.recordingEventCount) ev · \(snap.recordingSpikeCount) spk")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.78))
                    } else {
                        Text(verbatim: "Record Trace Log")
                            .font(.system(size: 11, weight: .semibold))
                        Spacer()
                        Text(verbatim: "actions + spikes")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.46))
                    }
                }
                .foregroundStyle(.white.opacity(0.95))
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(
                    Capsule()
                        .fill(snap.isRecording ? badColor.opacity(0.24) : .white.opacity(0.09)),
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            snap.isRecording ? badColor.opacity(0.55) : .clear,
                            lineWidth: 0.75,
                        ),
                )
                .contentShape(.capsule)
            }
            .buttonStyle(HUDCapsulePressStyle())

            if !snap.isRecording, let savedURL = monitor.lastSavedTraceURL {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(goodColor)

                    Text(verbatim: savedURL.lastPathComponent)
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(goodColor.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 2)

                    HUDActionPill(title: didCopyPath ? "Copied" : "Copy") {
                        monitor.copyLastTracePath()
                        didCopyPath = true
                    }

                    HUDActionPill(title: "Show") {
                        monitor.revealLastTrace()
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private var fpsAndFrameRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: "\(Int(snap.fps.rounded()))")
                        .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(healthColor)
                    Text(verbatim: "FPS")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.52))
                }
                Text(verbatim: "1% low \(Int(snap.onePercentLowFps.rounded()))")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.58))
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 8) {
                    metricChip(label: "AVG", value: String(format: "%.1fms", snap.avgFrameMs))
                    metricChip(label: "P95", value: String(format: "%.1fms", snap.p95FrameMs))
                }
                Text(verbatim: String(format: "5s peak %.1f ms", snap.peak5sFrameMs))
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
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
                        .fill(cpuColor)
                        .frame(width: 5, height: 5)
                }
                Text(verbatim: "SCR")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
                Text(verbatim: "\(snap.scrollJitterCount)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(snap.scrollJitterCount > 0 ? warnColor : .white.opacity(0.90))
            }
        }
    }

    private func metricChip(label: String, value: String) -> some View {
        HStack(spacing: 3) {
            Text(verbatim: label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.45))
            Text(verbatim: value)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.90))
        }
    }

    private var frameGraph: some View {
        let samples = snap.frameHistoryMs
        let maxPeak = max(45.0, min(200.0, samples.max() ?? 45.0))

        return ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                let ref16Y = size.height * (1.0 - min(1.0, 16.67 / maxPeak))
                let ref33Y = size.height * (1.0 - min(1.0, 33.33 / maxPeak))

                var line16 = Path()
                line16.move(to: CGPoint(x: 0, y: ref16Y))
                line16.addLine(to: CGPoint(x: size.width, y: ref16Y))
                ctx.stroke(
                    line16,
                    with: .color(.white.opacity(0.14)),
                    style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]),
                )

                var line33 = Path()
                line33.move(to: CGPoint(x: 0, y: ref33Y))
                line33.addLine(to: CGPoint(x: size.width, y: ref33Y))
                ctx.stroke(
                    line33,
                    with: .color(warnColor.opacity(0.28)),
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
                        badColor
                    } else if ms >= 22 {
                        warnColor
                    } else {
                        goodColor
                    }
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1.0), with: .color(color))
                }
            }
            .frame(height: 52)
            .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack {
                Text(verbatim: "Frame Time (22s)")
                Spacer()
                Text(verbatim: String(format: "0–%.0f ms", maxPeak))
                    .monospacedDigit()
            }
            .font(.system(size: 8.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.42))
            .padding(.horizontal, 6)
            .padding(.top, 4)
        }
    }

    private var cpuAndMemoryBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                metricChip(label: "CPU", value: String(format: "%.1f%%", snap.totalCPUPercent))
                Spacer()
                metricChip(label: "Main", value: String(format: "%.1f%%", snap.mainThreadCPUPercent))
                Spacer()
                metricChip(label: "Threads", value: "\(snap.threadCount)")
            }

            HStack {
                metricChip(label: "RAM", value: String(format: "%.0f MB", snap.memoryMB))
                Spacer()
                metricChip(
                    label: "Cache",
                    value: String(format: "%.0f / %.0f MB", snap.urlCacheMemoryMB, snap.urlCacheDiskMB),
                )
            }

            Canvas { ctx, size in
                let samples = snap.cpuHistory
                guard samples.count > 1 else { return }
                let maxCPU = max(100.0, samples.max() ?? 100.0)
                let step = size.width / CGFloat(max(1, samples.count - 1))

                var path = Path()
                var area = Path()
                for (idx, val) in samples.enumerated() {
                    let x = CGFloat(idx) * step
                    let y = size.height - CGFloat(min(1.0, val / maxCPU)) * (size.height - 4) - 2
                    if idx == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                        area.move(to: CGPoint(x: x, y: size.height))
                        area.addLine(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                        area.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                area.addLine(to: CGPoint(x: CGFloat(samples.count - 1) * step, y: size.height))
                area.closeSubpath()

                ctx.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [cpuColor.opacity(0.22), .clear]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: size.height),
                    ),
                )
                ctx.stroke(path, with: .color(cpuColor), lineWidth: 1.4)
            }
            .frame(height: 26)
            .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }

    private var hitchesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                statPill(label: "Hitches", value: "\(snap.hitchCount)", tint: snap.hitchCount > 0 ? warnColor : .white.opacity(0.84))
                Spacer()
                statPill(label: "Freezes", value: "\(snap.freezeCount)", tint: snap.freezeCount > 0 ? badColor : .white.opacity(0.84))
                Spacer()
                statPill(
                    label: "Worst",
                    value: String(format: "%.0f ms", snap.worstFrameMs),
                    tint: snap.worstFrameMs >= 50 ? badColor : .white.opacity(0.84),
                )
            }

            if snap.recentSpikes.isEmpty {
                Text(verbatim: "No hitches (>22 ms) recorded")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.42))
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(snap.recentSpikes.prefix(5)) { spike in
                        HStack(spacing: 5) {
                            Text(verbatim: spike.timeText)
                                .foregroundStyle(.white.opacity(0.42))
                                .monospacedDigit()
                            Text(verbatim: spike.kind)
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(spike.isFreeze ? badColor : warnColor)
                                .frame(width: 24, alignment: .leading)
                            Text(verbatim: String(format: "%3.0fms", spike.durationMs))
                                .fontWeight(.semibold)
                                .monospacedDigit()
                                .foregroundStyle(spike.isFreeze ? badColor : warnColor)
                            Text(verbatim: spike.context)
                                .foregroundStyle(.white.opacity(0.76))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 9.5))
                    }
                }
            }
        }
    }

    private func statPill(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white.opacity(0.44))
            Text(verbatim: value)
                .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(tint)
        }
    }

    private var contextFooter: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(verbatim: "\(activeContext) · \(isPlaying ? "Playing" : "Paused")")
                    .foregroundStyle(.white.opacity(0.68))
                Spacer()
                Text(verbatim: "\(Int((uiScale * 100).rounded()))%")
                    .foregroundStyle(.white.opacity(0.46))
                    .monospacedDigit()
            }
            HStack {
                Text(verbatim: "S:\(sidebarOpen ? "1" : "0") · I:\(inspectorOpen ? "1" : "0")")
                    .monospacedDigit()
                Spacer()
                Text(verbatim: entitySummaryProvider())
            }
            .foregroundStyle(.white.opacity(0.42))
        }
        .font(.system(size: 9.5, weight: .medium))
        .padding(.horizontal, 4)
    }
}

// MARK: - Lightweight HUD Controls (pure fills, zero nested glass)

private struct HUDIconButton: View {
    let symbol: String
    var size: CGFloat = 22
    var iconSize: CGFloat = 9.5
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovering ? 0.96 : 0.72))
                .frame(width: size, height: size)
                .background(.white.opacity(isHovering ? 0.16 : 0.08), in: Circle())
                .contentShape(.circle)
        }
        .buttonStyle(HUDCapsulePressStyle())
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .help(help)
    }
}

private struct HUDActionPill: View {
    let title: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovering ? 1.0 : 0.84))
                .padding(.horizontal, 7)
                .frame(height: 18)
                .background(.white.opacity(isHovering ? 0.18 : 0.10), in: Capsule())
                .contentShape(.capsule)
        }
        .buttonStyle(HUDCapsulePressStyle())
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

private struct HUDCapsulePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .focusable(false)
            .focusEffectDisabled()
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}
