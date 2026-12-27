//
//  SleepTimerViews.swift
//  Glidify
//
//  Liquid Glass sleep timer controls: track-adaptive right-column panel for
//  FullScreenPlayerView and simplified floating panel content for the bottom bar.
//

import SwiftUI

// MARK: - Full-Screen Right-Column Liquid Glass Sleep Timer

struct SleepTimerFullScreenInlineView: View {
    let sleepTimer: SleepTimerController
    let onAfterStart: () -> Void

    @Namespace private var fadeSegmentNS
    @State private var hoursDirection: Double = 1
    @State private var minutesDirection: Double = 1
    @State private var plusPulse = false

    var body: some View {
        ZStack {
            if sleepTimer.isActive {
                activeBody
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.94)).combined(with: .offset(y: 10)),
                        removal: .opacity.combined(with: .scale(scale: 0.94)).combined(with: .offset(y: -10)),
                    ))
            } else {
                configBody
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.94)).combined(with: .offset(y: -10)),
                        removal: .opacity.combined(with: .scale(scale: 0.94)).combined(with: .offset(y: 10)),
                    ))
            }
        }
        .animation(.spring(response: 0.36, dampingFraction: 0.82), value: sleepTimer.isActive)
        .padding(.horizontal, 12)
        .frame(maxWidth: 460)
        .preferredColorScheme(.dark)
    }

    private var configBody: some View {
        VStack(spacing: 18) {
            HStack(spacing: 14) {
                SleepTimerPillStepper(
                    valueText: "\(sleepTimer.draftHours) h",
                    direction: hoursDirection,
                    canDecrement: sleepTimer.draftHours > 0,
                    canIncrement: sleepTimer.draftHours < 12,
                    height: 48,
                    horizontalPadding: 18,
                    onDecrement: {
                        hoursDirection = -1
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                            sleepTimer.draftHours = max(0, sleepTimer.draftHours - 1)
                        }
                    },
                    onIncrement: {
                        hoursDirection = 1
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                            sleepTimer.draftHours = min(12, sleepTimer.draftHours + 1)
                        }
                    },
                )

                SleepTimerPillStepper(
                    valueText: "\(sleepTimer.draftMinutes) min",
                    direction: minutesDirection,
                    canDecrement: sleepTimer.draftMinutes > 0 || sleepTimer.draftHours > 0,
                    canIncrement: sleepTimer.draftMinutes < 55 || sleepTimer.draftHours < 12,
                    height: 48,
                    horizontalPadding: 18,
                    onDecrement: {
                        minutesDirection = -1
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                            if sleepTimer.draftMinutes >= 5 {
                                sleepTimer.draftMinutes -= 5
                            } else if sleepTimer.draftHours > 0 {
                                hoursDirection = -1
                                sleepTimer.draftHours -= 1
                                sleepTimer.draftMinutes = 55
                            } else {
                                sleepTimer.draftMinutes = 0
                            }
                        }
                    },
                    onIncrement: {
                        minutesDirection = 1
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                            if sleepTimer.draftMinutes <= 50 {
                                sleepTimer.draftMinutes += 5
                            } else if sleepTimer.draftHours < 12 {
                                hoursDirection = 1
                                sleepTimer.draftHours += 1
                                sleepTimer.draftMinutes = 0
                            } else {
                                sleepTimer.draftMinutes = 55
                            }
                        }
                    },
                )
            }

            fadeSegmentedControl

            VStack(spacing: 11) {
                GlassActionCapsuleButton(
                    isEnabled: sleepTimer.draftTotalMinutes > 0,
                    height: 46,
                    horizontalPadding: 28,
                    emphasized: true,
                ) {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                        sleepTimer.startFromDraft()
                    }
                    onAfterStart()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "moon.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Start Timer")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }

                Text(sleepTimer.fadeMode.caption)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.62))
                    .id(sleepTimer.fadeMode)
                    .transition(.opacity.combined(with: .offset(y: 4)))
                    .animation(.easeInOut(duration: 0.22), value: sleepTimer.fadeMode)

                GlassActionCapsuleButton(
                    isEnabled: true,
                    height: 32,
                    horizontalPadding: 16,
                    emphasized: false,
                ) {
                    sleepTimer.startEndOfTrack()
                    onAfterStart()
                } label: {
                    Text(String(localized: "sleep_timer.end_of_track"))
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.top, 2)
            }
            .padding(.top, 4)
        }
    }

    private var fadeSegmentedControl: some View {
        HStack(spacing: 2) {
            ForEach(SleepTimerController.FadeMode.allCases) { option in
                FadeSegmentButton(
                    title: option.title,
                    isSelected: sleepTimer.fadeMode == option,
                    namespace: fadeSegmentNS,
                ) {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                        sleepTimer.fadeMode = option
                    }
                }
            }
        }
        .padding(4)
        .liquidGlassCapsule()
    }

    private var activeBody: some View {
        VStack(spacing: 14) {
            Image(systemName: "moon.zzz.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))

            Text(sleepTimer.formattedRemaining ?? "")
                .font(.system(size: 52, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .contentTransition(.numericText(countsDown: true))
                .scaleEffect(plusPulse ? 1.07 : 1.0)
                .animation(.spring(response: 0.28, dampingFraction: 0.72), value: sleepTimer.remainingSeconds)
                .animation(.spring(response: 0.24, dampingFraction: 0.60), value: plusPulse)

            Text(sleepTimer.isEndOfTrack ? String(localized: "sleep_timer.status_end_of_track") : sleepTimer.activeFadeMode.caption)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(.white.opacity(0.64))

            HStack(spacing: 12) {
                if !sleepTimer.isEndOfTrack {
                    GlassActionCapsuleButton(
                        isEnabled: true,
                        height: 42,
                        horizontalPadding: 20,
                        emphasized: false,
                    ) {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.76)) {
                            sleepTimer.addMinutes(5)
                            plusPulse = true
                        }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(220))
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                                plusPulse = false
                            }
                        }
                    } label: {
                        Text("+5 min")
                            .font(.system(size: 14, weight: .semibold))
                    }
                }

                GlassActionCapsuleButton(
                    isEnabled: true,
                    height: 42,
                    horizontalPadding: 24,
                    emphasized: true,
                ) {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                        sleepTimer.cancel()
                    }
                } label: {
                    Text(String(localized: "sleep_timer.cancel"))
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            .padding(.top, 6)
        }
    }
}

private struct FadeSegmentButton: View {
    let title: String
    let isSelected: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(.white.opacity(isSelected ? 0.98 : (isHovering ? 0.90 : 0.66)))
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background {
                    if isSelected {
                        Capsule()
                            .fill(.white.opacity(0.22))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.75))
                            .matchedGeometryEffect(id: "fadePill", in: namespace)
                    } else if isHovering {
                        Capsule()
                            .fill(.white.opacity(0.08))
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.14), value: isHovering)
    }
}

// MARK: - Simplified Bottom Bar Floating Panel Content

struct SleepTimerBarPopoverView: View {
    let sleepTimer: SleepTimerController
    let onDismiss: () -> Void

    private static let quickPresets = [15, 30, 45, 60]
    @Environment(\.colorScheme) private var colorScheme
    @State private var minutesDirection: Double = 1
    @State private var plusPulse = false

    private var ink: Color { colorScheme == .dark ? .white : .black }

    var body: some View {
        ZStack {
            if sleepTimer.isActive {
                activeContent
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.94)),
                        removal: .opacity.combined(with: .scale(scale: 0.94)),
                    ))
            } else {
                pickerContent
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.94)),
                        removal: .opacity.combined(with: .scale(scale: 0.94)),
                    ))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: sleepTimer.isActive)
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .frame(width: 268, height: 186)
    }

    private var pickerContent: some View {
        VStack(spacing: 11) {
            SleepTimerPillStepper(
                valueText: "\(sleepTimer.draftTotalMinutes) min",
                direction: minutesDirection,
                canDecrement: sleepTimer.draftTotalMinutes > 5,
                canIncrement: sleepTimer.draftTotalMinutes < 180,
                height: 40,
                horizontalPadding: 14,
                onDecrement: {
                    minutesDirection = -1
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                        setDraft(minutes: max(5, sleepTimer.draftTotalMinutes - 5))
                    }
                },
                onIncrement: {
                    minutesDirection = 1
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                        setDraft(minutes: min(180, sleepTimer.draftTotalMinutes + 5))
                    }
                },
            )

            HStack(spacing: 6) {
                ForEach(Self.quickPresets, id: \.self) { mins in
                    PresetCapsuleButton(
                        title: "\(mins)m",
                        isSelected: sleepTimer.draftTotalMinutes == mins,
                    ) {
                        minutesDirection = mins >= sleepTimer.draftTotalMinutes ? 1 : -1
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                            setDraft(minutes: mins)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                GlassActionCapsuleButton(
                    isEnabled: sleepTimer.draftTotalMinutes > 0,
                    height: 36,
                    horizontalPadding: 12,
                    fullWidth: true,
                    emphasized: true,
                ) {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                        sleepTimer.startFromDraft()
                    }
                    onDismiss()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "moon.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Start Timer")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                }

                GlassActionCapsuleButton(
                    isEnabled: true,
                    height: 36,
                    horizontalPadding: 14,
                    emphasized: false,
                ) {
                    sleepTimer.startEndOfTrack()
                    onDismiss()
                } label: {
                    Text(String(localized: "sleep_timer.end_of_track_short"))
                        .font(.system(size: 12, weight: .medium))
                }
                .help(String(localized: "sleep_timer.end_of_track"))
            }

            Text(sleepTimer.fadeMode.title)
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(ink.opacity(0.52))
        }
    }

    private var activeContent: some View {
        VStack(spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ink.opacity(0.90))
                Text(sleepTimer.formattedRemaining ?? "")
                    .font(.system(size: 30, weight: .bold).monospacedDigit())
                    .foregroundStyle(ink)
                    .contentTransition(.numericText(countsDown: true))
                    .scaleEffect(plusPulse ? 1.08 : 1.0)
                    .animation(.spring(response: 0.28, dampingFraction: 0.72), value: sleepTimer.remainingSeconds)
                    .animation(.spring(response: 0.24, dampingFraction: 0.60), value: plusPulse)
            }

            Text(sleepTimer.isEndOfTrack ? String(localized: "sleep_timer.status_end_of_track") : sleepTimer.activeFadeMode.caption)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(ink.opacity(0.60))
                .multilineTextAlignment(.center)

            HStack(spacing: 8) {
                if !sleepTimer.isEndOfTrack {
                    GlassActionCapsuleButton(
                        isEnabled: true,
                        height: 34,
                        horizontalPadding: 12,
                        fullWidth: true,
                        emphasized: false,
                    ) {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.76)) {
                            sleepTimer.addMinutes(5)
                            plusPulse = true
                        }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(220))
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                                plusPulse = false
                            }
                        }
                    } label: {
                        Text("+5 min")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                }

                GlassActionCapsuleButton(
                    isEnabled: true,
                    height: 34,
                    horizontalPadding: 14,
                    fullWidth: true,
                    emphasized: true,
                ) {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                        sleepTimer.cancel()
                    }
                    onDismiss()
                } label: {
                    Text(String(localized: "sleep_timer.cancel"))
                        .font(.system(size: 12.5, weight: .semibold))
                }
            }
            .padding(.top, 4)
        }
    }

    private func setDraft(minutes: Int) {
        sleepTimer.draftHours = minutes / 60
        sleepTimer.draftMinutes = minutes % 60
    }
}

// MARK: - Reusable Liquid Glass Controls

private struct PresetCapsuleButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    var body: some View {
        let isDark = colorScheme == .dark
        let ink: Color = isDark ? .white : .black
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(ink.opacity(isSelected ? 0.96 : (isHovering ? 0.90 : 0.72)))
                .frame(maxWidth: .infinity)
                .frame(height: 29)
                .background {
                    Capsule()
                        .fill(ink.opacity(isSelected ? (isDark ? 0.24 : 0.14) : (isHovering ? (isDark ? 0.14 : 0.08) : (isDark ? 0.08 : 0.05))))
                        .overlay(Capsule().strokeBorder(ink.opacity(isSelected ? (isDark ? 0.28 : 0.18) : (isHovering ? (isDark ? 0.18 : 0.12) : 0.08)), lineWidth: 0.75))
                }
                .scaleEffect(isHovering ? 1.03 : 1.0)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .onHover { isHovering = $0 }
        .animation(.spring(response: 0.22, dampingFraction: 0.76), value: isHovering)
    }
}

private struct GlassActionCapsuleButton<Label: View>: View {
    let isEnabled: Bool
    var height: CGFloat = 40
    var horizontalPadding: CGFloat = 18
    var fullWidth: Bool = false
    var emphasized: Bool = false
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    var body: some View {
        let isDark = colorScheme == .dark
        let ink: Color = isDark ? .white : .black
        Button(action: action) {
            label()
                .foregroundStyle(ink.opacity(!isEnabled ? 0.34 : (isHovering ? 1.0 : (emphasized ? 0.96 : 0.84))))
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .frame(height: height)
                .background {
                    if emphasized {
                        Capsule()
                            .fill(ink.opacity(!isEnabled ? 0.05 : (isHovering ? (isDark ? 0.26 : 0.16) : (isDark ? 0.19 : 0.11))))
                            .overlay(Capsule().strokeBorder(ink.opacity(!isEnabled ? 0.08 : (isHovering ? (isDark ? 0.34 : 0.20) : (isDark ? 0.24 : 0.14))), lineWidth: 0.75))
                    } else {
                        Capsule()
                            .fill(ink.opacity(isHovering ? (isDark ? 0.16 : 0.09) : (isDark ? 0.09 : 0.05)))
                            .overlay(Capsule().strokeBorder(ink.opacity(isHovering ? (isDark ? 0.22 : 0.14) : (isDark ? 0.12 : 0.08)), lineWidth: 0.75))
                    }
                }
                .liquidGlassInteractiveOverlay(enabled: emphasized && isEnabled)
                .scaleEffect(isHovering && isEnabled ? 1.025 : 1.0)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .animation(.spring(response: 0.22, dampingFraction: 0.74), value: isHovering)
    }
}

private struct SleepTimerPillStepper: View {
    let valueText: String
    let direction: Double
    let canDecrement: Bool
    let canIncrement: Bool
    var height: CGFloat = 44
    var horizontalPadding: CGFloat = 16
    let onDecrement: () -> Void
    let onIncrement: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredSide: String?

    var body: some View {
        let ink: Color = colorScheme == .dark ? .white : .black
        HStack(spacing: 0) {
            stepperButton(id: "minus", symbol: "minus", enabled: canDecrement, ink: ink, action: onDecrement)

            ZStack {
                Text(valueText)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(ink)
                    .id(valueText)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: direction >= 0 ? .bottom : .top).combined(with: .opacity),
                            removal: .move(edge: direction >= 0 ? .top : .bottom).combined(with: .opacity),
                        ),
                    )
            }
            .frame(maxWidth: .infinity)
            .frame(height: height - 8)
            .clipped()

            stepperButton(id: "plus", symbol: "plus", enabled: canIncrement, ink: ink, action: onIncrement)
        }
        .padding(.horizontal, horizontalPadding - 8)
        .frame(height: height)
        .liquidGlassCapsule()
    }

    private func stepperButton(id: String, symbol: String, enabled: Bool, ink: Color, action: @escaping () -> Void) -> some View {
        let hovered = (hoveredSide == id && enabled)
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ink.opacity(!enabled ? 0.26 : (hovered ? 1.0 : 0.84)))
                .frame(width: 30, height: 30)
                .background(Circle().fill(ink.opacity(hovered ? (colorScheme == .dark ? 0.16 : 0.09) : 0)))
                .scaleEffect(hovered ? 1.10 : 1.0)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(!enabled)
        .onHover { hoveredSide = $0 ? id : (hoveredSide == id ? nil : hoveredSide) }
        .animation(.spring(response: 0.20, dampingFraction: 0.72), value: hovered)
    }
}

private extension View {
    @ViewBuilder
    func liquidGlassCapsule() -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            glassEffect(.regular, in: .capsule)
        } else {
            background(
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.75)),
            )
        }
    }

    @ViewBuilder
    func liquidGlassInteractiveOverlay(enabled: Bool) -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, enabled {
            // Avoid `.interactive()` here: its FlexCore spring modifier spins AttributeGraph
            // continuously on macOS 27 even when the overlay is hidden.
            glassEffect(.regular, in: .capsule)
        } else {
            self
        }
    }
}
