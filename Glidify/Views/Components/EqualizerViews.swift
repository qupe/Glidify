//
//  EqualizerViews.swift
//  Glidify
//
//  Track-adaptive native macOS Liquid Glass Equalizer / Crossfade / Normalize / Pitch
//  panel shown inside FullScreenPlayerView's right column.
//  Uses pure SwiftUI Animatable curve + vertical Tahoe sliders + in-window Liquid Glass
//  preset dropdown so every transition runs in lockstep at full compositor frame rate.
//

import AppKit
import SwiftUI

// MARK: - Animatable 6-Band Vector (keeps curve, fill, nodes, and sliders in exact lockstep)

private struct EQBandVector: VectorArithmetic, Equatable {
    var b0: Double
    var b1: Double
    var b2: Double
    var b3: Double
    var b4: Double
    var b5: Double

    static let zero = EQBandVector(b0: 0, b1: 0, b2: 0, b3: 0, b4: 0, b5: 0)

    init(b0: Double, b1: Double, b2: Double, b3: Double, b4: Double, b5: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.b3 = b3; self.b4 = b4; self.b5 = b5
    }

    init(array: [Double]) {
        b0 = array.indices.contains(0) ? array[0] : 0
        b1 = array.indices.contains(1) ? array[1] : 0
        b2 = array.indices.contains(2) ? array[2] : 0
        b3 = array.indices.contains(3) ? array[3] : 0
        b4 = array.indices.contains(4) ? array[4] : 0
        b5 = array.indices.contains(5) ? array[5] : 0
    }

    var values: [Double] { [b0, b1, b2, b3, b4, b5] }

    var magnitudeSquared: Double {
        b0 * b0 + b1 * b1 + b2 * b2 + b3 * b3 + b4 * b4 + b5 * b5
    }

    mutating func scale(by rhs: Double) {
        b0 *= rhs; b1 *= rhs; b2 *= rhs; b3 *= rhs; b4 *= rhs; b5 *= rhs
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(b0: lhs.b0 + rhs.b0, b1: lhs.b1 + rhs.b1, b2: lhs.b2 + rhs.b2, b3: lhs.b3 + rhs.b3, b4: lhs.b4 + rhs.b4, b5: lhs.b5 + rhs.b5)
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        Self(b0: lhs.b0 - rhs.b0, b1: lhs.b1 - rhs.b1, b2: lhs.b2 - rhs.b2, b3: lhs.b3 - rhs.b3, b4: lhs.b4 - rhs.b4, b5: lhs.b5 - rhs.b5)
    }
}

struct EqualizerFullScreenInlineView: View {
    @Environment(WindowState.self) private var windowState
    @Environment(PlayerModel.self) private var player
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Bindable var settings: AudioSettingsController
    let palette: [Color]
    let isPlaying: Bool
    let isVisible: Bool

    /// True when playback is remote (another Spotify Connect device), where local CoreAudio FX
    /// (Normalize, EQ, Pitch) cannot process the audio stream.
    private var fxAvailable: Bool {
        if let uri = playbackViewModel.currentTrack?.uri, LocalTrackURI.isLocal(uri) {
            return true
        }
        if let activeId = player.activeDeviceId, !activeId.isEmpty {
            return activeId == player.thisMacDeviceId
        }
        return true
    }

    @State private var isSavingPreset = false
    @State private var saveBarExpand: CGFloat = 0
    @State private var newPresetName = ""
    @State private var draggingBand: Int?
    @State private var isPresetMenuOpen = false
    @State private var presetAnchorRect: CGRect = .zero
    @State private var rootSize: CGSize = .zero
    @State private var eqActiveFrom: Double = 0
    @State private var eqActiveTo: Double = 0
    @State private var eqActiveStartTime: CFTimeInterval = 0
    @State private var isAnimatingEqActive = false
    @State private var eqActiveStopTask: Task<Void, Never>?
    @State private var bandAnimVersion = 0
    @FocusState private var presetNameFocused: Bool

    private var effectiveEqActive: Bool {
        settings.eqEnabled && fxAvailable
    }

    private static let eqActiveAnimDuration: CFTimeInterval = 0.32

    /// Softened luminous accent derived from the current track palette so active
    /// controls harmonize with any artwork without turning garish.
    private var trackAccentSRGB: EQSRGB {
        guard let base = palette.first else { return .white }
        let ns = NSColor(base).usingColorSpace(.sRGB) ?? .white
        let r = ns.redComponent
        let g = ns.greenComponent
        let b = ns.blueComponent
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let lift = lum < 0.42 ? 0.56 : 0.34
        return EQSRGB(
            r: min(1, r + (1 - r) * lift),
            g: min(1, g + (1 - g) * lift),
            b: min(1, b + (1 - b) * lift),
            a: 1.0,
        )
    }

    var body: some View {
        let accentRGB = trackAccentSRGB
        let accentColor = accentRGB.color

        ZStack(alignment: .topLeading) {
            ScrollView(.vertical, showsIndicators: false) {
                cardsStack(accentRGB: accentRGB, accentColor: accentColor)
                    .padding(.horizontal, 6)
                    .frame(maxWidth: 468)
                    .frame(maxWidth: .infinity)
            }
            .contentMargins(.top, 76, for: .scrollContent)
            .contentMargins(.bottom, 40, for: .scrollContent)
            .scrollBounceBehavior(.basedOnSize)

            // In-window dismiss scrim when preset dropdown is open.
            if isPresetMenuOpen {
                Color.black.opacity(0.001)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(.rect)
                    .onTapGesture {
                        closePresetMenu()
                    }
                    .transition(.opacity)
            }

            // Calm, straight fade + subtle drop — zero diagonal scale swing or bounce.
            if isPresetMenuOpen {
                presetDropdownOverlay
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .offset(y: -4)),
                            removal: .opacity.combined(with: .offset(y: -3)),
                        ),
                    )
                    .zIndex(50)
            }
        }
        .coordinateSpace(name: "eqRoot")
        .onGeometryChange(for: CGSize.self) { $0.size } action: { rootSize = $0 }
        .onAppear {
            saveBarExpand = isSavingPreset ? 1 : 0
            let initialEqActive = effectiveEqActive ? 1.0 : 0.0
            eqActiveFrom = initialEqActive
            eqActiveTo = initialEqActive
            if isVisible {
                settings.pushToEngine()
            }
        }
        .onDisappear {
            eqActiveStopTask?.cancel()
            eqActiveStopTask = nil
            isAnimatingEqActive = false
        }
        .onChange(of: effectiveEqActive) { oldValue, newValue in
            guard oldValue != newValue else { return }
            let now = CACurrentMediaTime()
            let from = isAnimatingEqActive ? currentEqActiveProgress(at: now) : (oldValue ? 1.0 : 0.0)
            startEqActiveAnimation(from: from, to: newValue ? 1.0 : 0.0, at: now)
        }
        .onChange(of: isVisible) { _, visible in
            if !visible && isPresetMenuOpen {
                closePresetMenu()
            }
        }
        .onChange(of: fxAvailable) { _, available in
            if !available && isPresetMenuOpen {
                closePresetMenu()
            }
        }
        .onChange(of: isSavingPreset) { _, open in
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                saveBarExpand = open ? 1 : 0
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func cardsStack(accentRGB: EQSRGB, accentColor: Color) -> some View {
        let available = fxAvailable
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            // Single shared Liquid Glass backdrop pass across all 4 cards (spacing 0 keeps them distinct).
            GlassEffectContainer(spacing: 0) {
                VStack(spacing: 12) {
                    EQCrossfadeCard(settings: settings, accentRGB: accentRGB)
                    normalizeCard(accentRGB: accentRGB, isAvailable: available)
                    equalizerCard(accentRGB: accentRGB, isAvailable: available)
                    EQPitchCard(settings: settings, accentRGB: accentRGB, isAvailable: available)
                }
            }
        } else {
            VStack(spacing: 12) {
                EQCrossfadeCard(settings: settings, accentRGB: accentRGB)
                normalizeCard(accentRGB: accentRGB, isAvailable: available)
                equalizerCard(accentRGB: accentRGB, isAvailable: available)
                EQPitchCard(settings: settings, accentRGB: accentRGB, isAvailable: available)
            }
        }
    }

    private func togglePresetMenu() {
        if isPresetMenuOpen {
            closePresetMenu()
        } else {
            withAnimation(.easeOut(duration: 0.18)) {
                isPresetMenuOpen = true
            }
        }
    }

    private func closePresetMenu() {
        withAnimation(.easeIn(duration: 0.13)) {
            isPresetMenuOpen = false
        }
    }

    private var presetDropdownOverlay: some View {
        let menuWidth: CGFloat = 216
        let menuMaxHeight: CGFloat = 328
        let belowY = presetAnchorRect.maxY + 8
        let fitsBelow = belowY + menuMaxHeight <= max(rootSize.height - 16, 400)
        let originY = fitsBelow ? belowY : max(16, presetAnchorRect.minY - menuMaxHeight - 8)
        let originX = max(12, min(presetAnchorRect.maxX - menuWidth, rootSize.width - menuWidth - 12))

        return EQPresetDropdownView(
            builtInPresets: AudioSettingsController.EQPreset.menuCases,
            selectedBuiltIn: settings.activeCustomPresetId == nil ? settings.eqPreset : nil,
            customPresets: settings.customPresets,
            selectedCustomId: settings.activeCustomPresetId,
            onSelectBuiltIn: { preset in
                closePresetMenu()
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    settings.applyPreset(preset)
                    bandAnimVersion &+= 1
                }
            },
            onSelectCustom: { preset in
                closePresetMenu()
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    settings.applyCustomPreset(preset)
                    bandAnimVersion &+= 1
                }
            },
            onRequestSave: {
                closePresetMenu()
                newPresetName = settings.activeCustomPresetId.flatMap { id in
                    settings.customPresets.first(where: { $0.id == id })?.name
                } ?? ""
                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                    isSavingPreset = true
                    saveBarExpand = 1
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(90))
                    presetNameFocused = true
                }
            },
            onDeleteActiveCustom: {
                closePresetMenu()
                if let id = settings.activeCustomPresetId {
                    settings.deleteCustomPreset(id: id)
                }
            },
        )
        .frame(width: menuWidth)
        .frame(maxHeight: menuMaxHeight)
        .eqDropdownGlassSurface()
        .shadow(color: .black.opacity(0.42), radius: 22, x: 0, y: 10)
        .offset(x: originX, y: originY)
    }

    // MARK: - Normalize Volume Card

    private func normalizeCard(accentRGB: EQSRGB, isAvailable: Bool) -> some View {
        EQGlassCard(verticalPadding: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(String(localized: "eq.normalize"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))
                    Spacer()
                    EQSmoothNativeSwitch(
                        isOn: $settings.normalizeEnabled,
                        accentRGB: accentRGB,
                        isAvailable: isAvailable,
                    )
                }
                Text(String(localized: "eq.normalize_hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.50))
            }
        }
    }

    // MARK: - Equalizer Card

    private func equalizerCard(accentRGB: EQSRGB, isAvailable: Bool) -> some View {
        let eqActive = settings.eqEnabled && isAvailable
        let offFillRGB = EQSRGB(r: 1, g: 1, b: 1, a: 0.24)
        let gainOnRGB = EQSRGB(r: accentRGB.r, g: accentRGB.g, b: accentRGB.b, a: 0.92)
        return EQGlassCard(verticalPadding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                // Header: Equalizer | Pure SwiftUI Preset Pill | Native Switch with Smooth Tint Fade
                HStack(spacing: 10) {
                    Text(String(localized: "eq.title"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))

                    Spacer()

                    EQPresetPillButton(
                        title: settings.activePresetDisplayName,
                        isOpen: isPresetMenuOpen,
                        action: { togglePresetMenu() },
                    )
                    .saturation(isAvailable ? 1.0 : 0.0)
                    .opacity(isAvailable ? 1.0 : 0.45)
                    .allowsHitTesting(isAvailable)
                    .disabled(!isAvailable)
                    .animation(.easeInOut(duration: 0.22), value: isAvailable)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named("eqRoot"))
                    } action: { rect in
                        presetAnchorRect = rect
                    }

                    EQSmoothNativeSwitch(
                        isOn: $settings.eqEnabled,
                        accentRGB: accentRGB,
                        isAvailable: isAvailable,
                    )
                }
                .frame(height: 28)

                // Smooth inline Save Preset bar
                Color.clear
                    .frame(height: 40 * saveBarExpand)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .top) {
                        HStack(spacing: 8) {
                            TextField(String(localized: "eq.preset_name_placeholder"), text: $newPresetName)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(
                                    Capsule()
                                        .fill(.white.opacity(0.10))
                                        .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.75)),
                                )
                                .focused($presetNameFocused)
                                .onSubmit { commitSavePreset() }

                            EQGlassActionPill(
                                title: String(localized: "action.save"),
                                emphasized: true,
                                enabled: !newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            ) {
                                commitSavePreset()
                            }

                            EQGlassActionPill(
                                title: String(localized: "action.cancel"),
                                emphasized: false,
                                enabled: true,
                            ) {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                    isSavingPreset = false
                                    saveBarExpand = 0
                                    newPresetName = ""
                                }
                            }
                        }
                        .padding(.top, 4)
                        .opacity(max(0, min(1, Double((saveBarExpand - 0.14) / 0.86))))
                        .allowsHitTesting(isSavingPreset)
                    }
                    .clipped()
                    .padding(.vertical, saveBarExpand > 0.01 ? 0 : -6)

                // TimelineView only runs during the 0.32s EQ ON/OFF color fade (0% CPU when idle).
                // Sliders and curve animate directly via SwiftUI's native spring matching EQPitchCard.
                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isAnimatingEqActive)) { _ in
                    let now = CACurrentMediaTime()
                    let eqProgress = currentEqActiveProgress(at: now)
                    let bandBaseRGB = eqLerpSRGB(offFillRGB, accentRGB, eqProgress)

                    VStack(spacing: 12) {
                        EQGainRow(
                            settings: settings,
                            eqActive: eqActive,
                            eqProgress: eqProgress,
                            offFillRGB: offFillRGB,
                            gainOnRGB: gainOnRGB,
                            onReset: {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                    settings.resetEQ()
                                    bandAnimVersion &+= 1
                                }
                            },
                        )

                        EQResponseCurveView(
                            bandVector: EQBandVector(array: settings.eqBandsDb),
                            enabledProgress: eqProgress,
                            accentRGB: accentRGB,
                            draggingBand: $draggingBand,
                        )
                        .frame(height: 86)

                        EQSpectrumDotsRow(
                            isPlaying: isPlaying && isVisible && isAvailable,
                            enabledProgress: eqProgress,
                            accentRGB: accentRGB,
                        )
                        .frame(height: 8)

                        HStack(spacing: 0) {
                            let bandInteractionAllowed = eqActive && isVisible && !isPresetMenuOpen && !windowState.isCommandPalettePresented
                            ForEach(0 ..< AudioFXParameters.bandLabels.count, id: \.self) { index in
                                EQVerticalBandColumn(
                                    label: AudioFXParameters.bandLabels[index],
                                    valueDb: settings.eqBandsDb.indices.contains(index) ? settings.eqBandsDb[index] : 0,
                                    animateVersion: bandAnimVersion,
                                    isInteractive: bandInteractionAllowed,
                                    enabledProgress: eqProgress,
                                    isHighlighted: draggingBand == index,
                                    trackFillColor: bandBaseRGB.color,
                                    onChange: { db, animateCurve in
                                        if animateCurve {
                                            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                                settings.setBand(index, db: db)
                                            }
                                        } else {
                                            settings.setBand(index, db: db)
                                        }
                                    },
                                    onReset: {
                                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                            settings.setBand(index, db: 0)
                                            bandAnimVersion &+= 1
                                        }
                                    },
                                    onDragChanged: { dragging in
                                        draggingBand = dragging ? index : (draggingBand == index ? nil : draggingBand)
                                    },
                                )
                                .frame(maxWidth: .infinity)
                            }
                        }
                        .frame(height: 150)
                    }
                }
            }
        }
    }

    private func currentEqActiveProgress(at now: CFTimeInterval) -> Double {
        guard isAnimatingEqActive else { return eqActiveTo }
        let raw = (now - eqActiveStartTime) / max(Self.eqActiveAnimDuration, 0.05)
        if raw >= 1.0 { return eqActiveTo }
        let t = max(0.0, raw)
        let eased = t < 0.5 ? 4.0 * t * t * t : 1.0 - pow(-2.0 * t + 2.0, 3.0) / 2.0
        return eqLerp(eqActiveFrom, eqActiveTo, eased)
    }

    private func startEqActiveAnimation(from: Double, to: Double, at now: CFTimeInterval) {
        eqActiveStopTask?.cancel()
        eqActiveFrom = from
        eqActiveTo = to
        eqActiveStartTime = now
        isAnimatingEqActive = true
        let durationMs = Int(Self.eqActiveAnimDuration * 1000) + 40
        eqActiveStopTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(durationMs))
            guard !Task.isCancelled else { return }
            isAnimatingEqActive = false
            let settled = effectiveEqActive ? 1.0 : 0.0
            eqActiveFrom = settled
            eqActiveTo = settled
        }
    }

    private func commitSavePreset() {
        let trimmed = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settings.saveCustomPreset(name: trimmed)
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            isSavingPreset = false
            saveBarExpand = 0
            newPresetName = ""
        }
    }

}

// MARK: - Isolated Card Subviews (prevent hover/expand churn across sibling Liquid Glass cards)

private struct EQCrossfadeCard: View {
    @Bindable var settings: AudioSettingsController
    let accentRGB: EQSRGB

    @State private var crossfadeExpand: CGFloat = 0
    @State private var contentHeight: CGFloat = 82

    var body: some View {
        EQGlassCard(verticalPadding: 15) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(String(localized: "eq.crossfade"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))
                    Spacer()
                    EQSmoothNativeSwitch(
                        isOn: $settings.crossfadeEnabled,
                        accentRGB: accentRGB,
                    )
                }
                .frame(height: 26)
                .geometryGroup()

                Color.clear
                    .frame(height: max(0, contentHeight * crossfadeExpand))
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .topLeading) {
                        EQCrossfadeBody(
                            progress: crossfadeExpand,
                            settings: settings,
                            onMeasuredHeight: { newHeight in
                                let settled = crossfadeExpand < 0.01 || abs(crossfadeExpand - 1) < 0.01
                                if settled && newHeight > 10 && abs(newHeight - contentHeight) > 0.5 {
                                    contentHeight = newHeight
                                }
                            },
                        )
                        .allowsHitTesting(settings.crossfadeEnabled)
                    }
                    .clipped()
            }
        }
        .onAppear {
            crossfadeExpand = settings.crossfadeEnabled ? 1 : 0
        }
        .onChange(of: settings.crossfadeEnabled) { _, on in
            let animation: Animation = on
                ? .spring(response: 0.44, dampingFraction: 0.84)
                : .spring(response: 0.34, dampingFraction: 0.90)
            withAnimation(animation) {
                crossfadeExpand = on ? 1 : 0
            }
        }
    }
}

private struct EQCrossfadeBody: View, Animatable {
    var progress: CGFloat
    @Bindable var settings: AudioSettingsController
    let onMeasuredHeight: (CGFloat) -> Void

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let p1 = Self.smoothStage(progress, start: 0.06, span: 0.56)
        let p2 = Self.smoothStage(progress, start: 0.14, span: 0.64)
        let p3 = Self.smoothStage(progress, start: 0.28, span: 0.66)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                let durationSec = Int(settings.crossfadeDuration.rounded())
                Text(String(localized: "eq.crossfade_duration"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.58))
                // Separate number and unit slots so fast scrubbing never overlaps "s" with digits.
                HStack(spacing: 0) {
                    Text(verbatim: "\(durationSec)")
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.94))
                        .contentTransition(.numericText(value: Double(durationSec)))
                    Text(verbatim: " s")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.94))
                        .contentTransition(.identity)
                }
                .fixedSize(horizontal: true, vertical: false)
                .animation(.easeOut(duration: 0.14), value: durationSec)
            }
            .opacity(p1)
            .offset(y: (1 - p1) * -6)

            Slider(
                value: Binding(
                    get: { settings.crossfadeDuration },
                    set: { settings.crossfadeDuration = $0.rounded() },
                ),
                in: 1 ... 12,
            )
            .tint(.white.opacity(0.88))
            .opacity(p2)
            .offset(y: (1 - p2) * -8)

            Text(String(localized: "eq.crossfade_hint"))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.46))
                .opacity(p3)
                .offset(y: (1 - p3) * -6)
        }
        .padding(.top, 12)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newHeight in
            onMeasuredHeight(newHeight)
        }
    }

    private static func smoothStage(_ raw: CGFloat, start: CGFloat, span: CGFloat) -> Double {
        let t = max(0.0, min(1.0, Double((raw - start) / span)))
        return t * t * (3.0 - 2.0 * t)
    }
}

private struct EQGainRow: View {
    @Bindable var settings: AudioSettingsController
    let eqActive: Bool
    let eqProgress: Double
    let offFillRGB: EQSRGB
    let gainOnRGB: EQSRGB
    let onReset: () -> Void

    @State private var cachedSign = "+"

    var body: some View {
        let p = max(0.0, min(1.0, eqProgress))
        let gainTintRGB = eqLerpSRGB(offFillRGB, gainOnRGB, p)
        let currentDb = settings.eqPreampDb
        let rounded = (currentDb * 10.0).rounded() / 10.0
        let hasSign = abs(rounded) >= 0.05
        let absRounded = hasSign ? abs(rounded) : 0.0
        let textAlpha = eqLerp(0.38, 0.94, p)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(String(localized: "eq.gain"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(eqLerp(0.34, 0.62, p)))
                    .onTapGesture(count: 2) {
                        guard eqActive else { return }
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            settings.eqPreampDb = 0
                        }
                    }
                // Separate sign, magnitude, and unit slots so "+" / "-" expands cleanly without overlapping "dB".
                HStack(spacing: 0) {
                    Text(verbatim: cachedSign)
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(textAlpha))
                        .opacity(hasSign ? 1 : 0)
                        .frame(width: hasSign ? 9 : 0, alignment: .leading)
                        .clipped()
                    Text(verbatim: String(format: "%.1f", absRounded))
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(textAlpha))
                        .contentTransition(.numericText(value: absRounded))
                    Text(verbatim: " dB")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(textAlpha))
                }
                .fixedSize(horizontal: true, vertical: false)
                .animation(.spring(response: 0.22, dampingFraction: 0.88), value: rounded)
                .onTapGesture(count: 2) {
                    guard eqActive else { return }
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                        settings.eqPreampDb = 0
                    }
                }
                Spacer()
                EQGlassActionPill(title: String(localized: "eq.reset"), emphasized: false, enabled: settings.isModifiedFromFlat) {
                    onReset()
                }
                .opacity(settings.isModifiedFromFlat ? 1 : 0)
                .allowsHitTesting(settings.isModifiedFromFlat)
                .animation(.easeInOut(duration: 0.18), value: settings.isModifiedFromFlat)
            }
            .frame(height: 26)

            // Exact same native SwiftUI Slider + spring setup as EQPitchCard (no .transaction animation wipe).
            Slider(
                value: Binding(
                    get: { settings.eqPreampDb },
                    set: {
                        guard settings.eqEnabled else { return }
                        settings.eqPreampDb = ($0 * 2.0).rounded() / 2.0
                    },
                ),
                in: -12 ... 12,
            )
            .tint(gainTintRGB.color)
            .compositingGroup()
            .opacity(eqLerp(0.36, 1.0, p))
            .allowsHitTesting(eqActive)
            .focusable(false)
            .help("Double-click Gain label to reset to 0.0 dB")
        }
        .onAppear {
            if abs(currentDb) >= 0.05 {
                cachedSign = currentDb >= 0 ? "+" : "-"
            }
        }
        .onChange(of: currentDb) { _, next in
            if abs(next) >= 0.05 {
                cachedSign = next >= 0 ? "+" : "-"
            }
        }
    }
}

private struct EQPitchCard: View {
    @Bindable var settings: AudioSettingsController
    let accentRGB: EQSRGB
    let isAvailable: Bool

    @State private var availFrom: Double
    @State private var availTo: Double
    @State private var animStart: CFTimeInterval = 0
    @State private var isAnimating = false
    @State private var stopTask: Task<Void, Never>?

    private static let animDuration: CFTimeInterval = 0.28
    private static let offTintRGB = EQSRGB(r: 1, g: 1, b: 1, a: 0.24)

    init(settings: AudioSettingsController, accentRGB: EQSRGB, isAvailable: Bool) {
        self.settings = settings
        self.accentRGB = accentRGB
        self.isAvailable = isAvailable
        let initial = isAvailable ? 1.0 : 0.0
        self._availFrom = State(initialValue: initial)
        self._availTo = State(initialValue: initial)
    }

    var body: some View {
        let onTintRGB = EQSRGB(r: accentRGB.r, g: accentRGB.g, b: accentRGB.b, a: 0.92)
        return EQGlassCard(verticalPadding: 15) {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text(String(localized: "eq.pitch"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))
                    Spacer()
                    EQGlassActionPill(title: String(localized: "eq.reset"), emphasized: false, enabled: isAvailable && abs(settings.pitchSemitones) > 0.05) {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            settings.resetPitch()
                        }
                    }
                    .opacity(isAvailable && abs(settings.pitchSemitones) > 0.05 ? 1 : 0)
                    .allowsHitTesting(isAvailable && abs(settings.pitchSemitones) > 0.05)
                    .animation(.easeInOut(duration: 0.20), value: abs(settings.pitchSemitones) > 0.05)
                }
                .frame(height: 26)

                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isAnimating)) { _ in
                    let p = currentProgress(at: CACurrentMediaTime())
                    let pitchTint = eqLerpSRGB(Self.offTintRGB, onTintRGB, p).color
                    let sliderOpacity = eqLerp(0.36, 1.0, p)
                    let iconOpacity = eqLerp(0.36, 0.80, p)
                    let badgeOpacity = eqLerp(0.45, 1.0, p)

                    HStack(spacing: 12) {
                        Image(systemName: "pianokeys")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(iconOpacity))
                            .frame(width: 20)

                        Slider(
                            value: Binding(
                                get: { settings.pitchSemitones },
                                set: {
                                    guard isAvailable else { return }
                                    settings.pitchSemitones = $0.rounded()
                                },
                            ),
                            in: -12 ... 12,
                        )
                        .tint(pitchTint)
                        .compositingGroup()
                        .opacity(sliderOpacity)
                        .allowsHitTesting(isAvailable)
                        .focusable(false)

                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                                settings.resetPitch()
                            }
                        } label: {
                            let semitones = Int(settings.pitchSemitones.rounded())
                            Text(semitones > 0 ? "+\(semitones)" : "\(semitones)")
                                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(semitones == 0 ? 0.80 : 0.98))
                                .frame(width: 44, height: 26)
                                .background(
                                    Capsule()
                                        .fill(.white.opacity(semitones == 0 ? 0.11 : 0.22))
                                        .overlay(Capsule().strokeBorder(.white.opacity(semitones == 0 ? 0.14 : 0.28), lineWidth: 0.75)),
                                )
                                .contentTransition(.numericText())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .focusEffectDisabled()
                        .saturation(p)
                        .opacity(badgeOpacity)
                        .allowsHitTesting(isAvailable)
                        .disabled(!isAvailable)
                        .help("Click to reset pitch to 0")
                    }
                }

                Text(String(localized: "eq.pitch_hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.46))
            }
        }
        .onDisappear {
            stopTask?.cancel()
            stopTask = nil
            isAnimating = false
        }
        .onChange(of: isAvailable) { oldValue, newValue in
            guard oldValue != newValue else { return }
            let now = CACurrentMediaTime()
            let from = isAnimating ? currentProgress(at: now) : (oldValue ? 1.0 : 0.0)
            stopTask?.cancel()
            availFrom = from
            availTo = newValue ? 1.0 : 0.0
            animStart = now
            isAnimating = true
            let ms = Int(Self.animDuration * 1000) + 40
            stopTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(ms))
                guard !Task.isCancelled else { return }
                isAnimating = false
                let settled = isAvailable ? 1.0 : 0.0
                availFrom = settled
                availTo = settled
            }
        }
    }

    private func currentProgress(at now: CFTimeInterval) -> Double {
        guard isAnimating else { return availTo }
        let raw = (now - animStart) / max(Self.animDuration, 0.05)
        if raw >= 1.0 { return availTo }
        let t = max(0.0, raw)
        let eased = t < 0.5 ? 4.0 * t * t * t : 1.0 - pow(-2.0 * t + 2.0, 3.0) / 2.0
        return eqLerp(availFrom, availTo, eased)
    }
}

// MARK: - Native System Switch with Smooth Tint & Availability Animation (zero TimelineView conflicts)

private struct EQSmoothNativeSwitch: View {
    private struct Trigger: Equatable {
        let isOn: Bool
        let isAvailable: Bool
    }

    @Binding var isOn: Bool
    let accentRGB: EQSRGB
    var isAvailable: Bool = true

    @State private var displayedOn: Bool
    @State private var colorProgress: Double
    @State private var availProgress: Double

    init(isOn: Binding<Bool>, accentRGB: EQSRGB, isAvailable: Bool = true) {
        self._isOn = isOn
        self.accentRGB = accentRGB
        self.isAvailable = isAvailable
        let effectiveOn = isAvailable && isOn.wrappedValue
        self._displayedOn = State(initialValue: effectiveOn)
        self._colorProgress = State(initialValue: effectiveOn ? 1.0 : 0.0)
        self._availProgress = State(initialValue: isAvailable ? 1.0 : 0.0)
    }

    private static let animDuration: TimeInterval = 0.28

    var body: some View {
        let trigger = Trigger(isOn: isOn, isAvailable: isAvailable)
        EQAnimatableNativeSwitch(
            displayedOn: Binding(
                get: { displayedOn },
                set: { newValue in
                    guard isAvailable else { return }
                    displayedOn = newValue
                    isOn = newValue
                },
            ),
            accentRGB: accentRGB,
            isAvailable: isAvailable,
            colorProgress: colorProgress,
            availProgress: availProgress,
        )
        .onChange(of: trigger) { oldTrigger, newTrigger in
            guard oldTrigger != newTrigger else { return }
            let nextEffectiveOn = newTrigger.isAvailable && newTrigger.isOn
            let nextColor = nextEffectiveOn ? 1.0 : 0.0
            let nextAvail = newTrigger.isAvailable ? 1.0 : 0.0
            if oldTrigger.isAvailable != newTrigger.isAvailable {
                // Separate private @State writes from parent settings so nothing leaks to EQGainRow.
                withAnimation(.easeInOut(duration: Self.animDuration)) {
                    displayedOn = nextEffectiveOn
                    colorProgress = nextColor
                    availProgress = nextAvail
                }
            } else {
                if displayedOn != nextEffectiveOn {
                    displayedOn = nextEffectiveOn
                }
                withAnimation(.easeInOut(duration: Self.animDuration)) {
                    colorProgress = nextColor
                    availProgress = nextAvail
                }
            }
        }
    }
}

private struct EQAnimatableNativeSwitch: View, Animatable {
    @Binding var displayedOn: Bool
    let accentRGB: EQSRGB
    let isAvailable: Bool
    var colorProgress: Double
    var availProgress: Double

    private static let offTintRGB = EQSRGB(r: 1, g: 1, b: 1, a: 0.22)

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(colorProgress, availProgress) }
        set {
            colorProgress = newValue.first
            availProgress = newValue.second
        }
    }

    var body: some View {
        let tint = eqLerpSRGB(Self.offTintRGB, accentRGB, colorProgress).color
        Toggle("", isOn: $displayedOn)
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(tint)
            .saturation(availProgress)
            .opacity(eqLerp(0.45, 1.0, availProgress))
            .allowsHitTesting(isAvailable)
            .focusable(false)
            .fixedSize()
    }
}

// MARK: - Pure SwiftUI Preset Pill & Liquid Glass Dropdown

private struct EQPresetPillButton: View {
    let title: String
    let isOpen: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(isOpen ? 0.92 : 0.72))
            }
            .padding(.horizontal, 12)
            .frame(minWidth: 118, maxWidth: 176)
            .frame(height: 28)
            .fixedSize(horizontal: true, vertical: false)
            .background(
                Capsule()
                    .fill(.white.opacity(isOpen ? 0.24 : (isHovering ? 0.20 : 0.14)))
                    .overlay(Capsule().strokeBorder(.white.opacity(isOpen ? 0.32 : (isHovering ? 0.26 : 0.20)), lineWidth: 0.75)),
            )
            .scaleEffect(isOpen ? 0.985 : (isHovering ? 1.02 : 1.0))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .onHover { isHovering = $0 }
        .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isHovering)
        .animation(.spring(response: 0.26, dampingFraction: 0.80), value: isOpen)
    }
}

private struct EQPresetDropdownView: View {
    let builtInPresets: [AudioSettingsController.EQPreset]
    let selectedBuiltIn: AudioSettingsController.EQPreset?
    let customPresets: [AudioSettingsController.CustomEQPreset]
    let selectedCustomId: UUID?
    let onSelectBuiltIn: (AudioSettingsController.EQPreset) -> Void
    let onSelectCustom: (AudioSettingsController.CustomEQPreset) -> Void
    let onRequestSave: () -> Void
    let onDeleteActiveCustom: () -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 2) {
                DropdownRowButton(title: String(localized: "eq.save_preset"), systemImage: "plus", isSelected: false) {
                    onRequestSave()
                }

                if let activeId = selectedCustomId,
                   let active = customPresets.first(where: { $0.id == activeId })
                {
                    DropdownRowButton(
                        title: String(format: String(localized: "eq.delete_preset %@"), active.name),
                        systemImage: "trash",
                        isSelected: false,
                        isDestructive: true,
                    ) {
                        onDeleteActiveCustom()
                    }
                }

                if !customPresets.isEmpty {
                    dividerLine
                    sectionHeader(String(localized: "eq.custom_presets"))
                    ForEach(customPresets) { preset in
                        DropdownRowButton(
                            title: preset.name,
                            systemImage: nil,
                            isSelected: selectedCustomId == preset.id,
                        ) {
                            onSelectCustom(preset)
                        }
                    }
                }

                dividerLine
                sectionHeader(String(localized: "eq.builtin_presets"))
                ForEach(builtInPresets) { preset in
                    DropdownRowButton(
                        title: preset.title,
                        systemImage: nil,
                        isSelected: selectedCustomId == nil && selectedBuiltIn == preset,
                    ) {
                        onSelectBuiltIn(preset)
                    }
                }
            }
            .padding(7)
        }
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(.white.opacity(0.12))
            .frame(height: 0.75)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.white.opacity(0.45))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
    }
}

private struct DropdownRowButton: View {
    let title: String
    let systemImage: String?
    let isSelected: Bool
    var isDestructive: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 14)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .opacity(isSelected ? 1 : 0)
                        .frame(width: 14)
                }
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .foregroundStyle(isDestructive ? Color.red.opacity(0.92) : .white.opacity(isSelected || isHovering ? 0.98 : 0.82))
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.white.opacity(isHovering ? 0.16 : (isSelected ? 0.10 : 0.0))),
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.10), value: isHovering)
    }
}

// MARK: - Card Container & Small Glass Capsule Button

private struct EQGlassCard<Content: View>: View {
    var verticalPadding: CGFloat = 15
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, 20)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .eqLiquidGlassCard()
    }
}

private struct EQGlassActionPill: View {
    let title: String
    let emphasized: Bool
    let enabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(!enabled ? 0.34 : (isHovering ? 1.0 : (emphasized ? 0.96 : 0.78))))
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(
                    Capsule()
                        .fill(.white.opacity(!enabled ? 0.05 : (emphasized ? (isHovering ? 0.28 : 0.20) : (isHovering ? 0.18 : 0.11))))
                        .overlay(
                            Capsule()
                                .strokeBorder(.white.opacity(!enabled ? 0.08 : (emphasized ? 0.30 : 0.16)), lineWidth: 0.75),
                        ),
                )
                .scaleEffect(isHovering && enabled ? 1.03 : 1.0)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(!enabled)
        .onHover { isHovering = $0 }
        .animation(.spring(response: 0.20, dampingFraction: 0.74), value: isHovering)
    }
}

private extension View {
    @ViewBuilder
    func eqLiquidGlassCard() -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            glassEffect(.regular, in: .rect(cornerRadius: 22))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.75),
                )
                .geometryGroup()
        } else {
            background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(.white.opacity(0.14), lineWidth: 0.75),
                    ),
            )
            .geometryGroup()
        }
    }

    @ViewBuilder
    func eqDropdownGlassSurface() -> some View {
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(red: 0.08, green: 0.08, blue: 0.10).opacity(0.32)),
            )
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.75),
            )
        } else {
            background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.75),
                    ),
            )
        }
    }
}

// MARK: - Lightweight sRGB Color Helpers (zero NSColor color-space conversions per frame)

private struct EQSRGB: Equatable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double

    static let white = EQSRGB(r: 1, g: 1, b: 1, a: 1)

    var color: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    func withAlpha(_ alpha: Double) -> EQSRGB {
        EQSRGB(r: r, g: g, b: b, a: alpha)
    }

    func isClose(to other: EQSRGB, tolerance: Double = 0.014) -> Bool {
        abs(r - other.r) < tolerance &&
            abs(g - other.g) < tolerance &&
            abs(b - other.b) < tolerance &&
            abs(a - other.a) < tolerance
    }
}

private func eqLerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
    a + (b - a) * t
}

private func eqLerpSRGB(_ from: EQSRGB, _ to: EQSRGB, _ t: Double) -> EQSRGB {
    let clamped = max(0.0, min(1.0, t))
    return EQSRGB(
        r: from.r + (to.r - from.r) * clamped,
        g: from.g + (to.g - from.g) * clamped,
        b: from.b + (to.b - from.b) * clamped,
        a: from.a + (to.a - from.a) * clamped,
    )
}

// MARK: - Animatable Blackman Window Bell EQ Curve (Dual Aura)

private struct EQResponseCurveView: View, Animatable {
    var bandVector: EQBandVector
    let enabledProgress: Double
    let accentRGB: EQSRGB
    @Binding var draggingBand: Int?

    var animatableData: EQBandVector {
        get { bandVector }
        set { bandVector = newValue }
    }

    private static let sampleSteps = 96
    /// Compact-support Blackman window radius (in band-index slots).
    /// Blends neighboring bands into one continuous wave while keeping peaks expressive
    /// and rolling off smoothly at both edges.
    private static let windowRadius = 1.55
    /// Fixed scale covers the theoretical all-band ±12 dB maximum (~15.63 dB) with margin
    /// so dragging one slider down/up never rescales or shifts unrelated bands.
    private static let scaleDb = 17.0

    /// Textbook 3-term Blackman window superposition (public-domain DSP, clean-room MIT).
    /// Evaluates smoothly across normalized canvas X in [0, 1] with band centers at `(i + 0.5) / count`.
    private static func blackmanBellLevel(values: [Double], normalizedX u: Double) -> Double {
        let count = values.count
        guard count >= 2 else { return values.first ?? 0 }
        let pos = u * Double(count) - 0.5
        var sum = 0.0
        for index in 0 ..< count {
            let distance = abs(pos - Double(index))
            if distance < windowRadius {
                let phase = Double.pi * distance / windowRadius
                let weight = 0.42 + 0.50 * cos(phase) + 0.08 * cos(2.0 * phase)
                sum += values[index] * weight
            }
        }
        return sum
    }

    var body: some View {
        let p = max(0.0, min(1.0, enabledProgress))
        let bands = bandVector.values
        let hotBand = draggingBand
        let strokeColor = eqLerpSRGB(EQSRGB.white.withAlpha(0.28), accentRGB.withAlpha(0.96), p).color
        let fillTint = eqLerpSRGB(.white, accentRGB, p).color
        let fillOpacity = eqLerp(0.06, 0.30, p)
        let nodeColor = eqLerpSRGB(EQSRGB.white.withAlpha(0.32), accentRGB, p).color
        let hotNodeColor = eqLerpSRGB(EQSRGB.white.withAlpha(0.32), .white, p).color
        let auraOuter = accentRGB.withAlpha(0.26 * p).color
        let auraInner = accentRGB.withAlpha(0.16 * p).color
        let nodeHaloColor = accentRGB.withAlpha(0.38 * p).color
        let zeroAxisColor = Color.white.opacity(eqLerp(0.12, 0.22, p))

        ZStack {
            Canvas { ctx, size in
                let w = size.width
                let h = size.height
                let midY = h * 0.5
                let reach = h * 0.5 - 9
                guard bands.count >= 2 else { return }

                var axis = Path()
                axis.move(to: CGPoint(x: 0, y: midY))
                axis.addLine(to: CGPoint(x: w, y: midY))
                ctx.stroke(
                    axis,
                    with: .color(zeroAxisColor),
                    style: StrokeStyle(lineWidth: 1, dash: [3.5, 3.5]),
                )

                var line = Path()
                var area = Path()
                area.move(to: CGPoint(x: 0, y: midY))
                for step in 0 ... Self.sampleSteps {
                    let u = Double(step) / Double(Self.sampleSteps)
                    let db = Self.blackmanBellLevel(values: bands, normalizedX: u)
                    let point = CGPoint(
                        x: CGFloat(u) * w,
                        y: midY - CGFloat(db / Self.scaleDb) * reach,
                    )
                    if step == 0 {
                        line.move(to: point)
                    } else {
                        line.addLine(to: point)
                    }
                    area.addLine(to: point)
                }
                area.addLine(to: CGPoint(x: w, y: midY))
                area.closeSubpath()

                ctx.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [
                            fillTint.opacity(fillOpacity),
                            fillTint.opacity(0.02),
                            fillTint.opacity(fillOpacity * 0.88),
                        ]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: h),
                    ),
                )

                if p > 0.005 {
                    ctx.stroke(
                        line,
                        with: .color(auraOuter),
                        style: StrokeStyle(lineWidth: 7.5, lineCap: .round, lineJoin: .round),
                    )
                    ctx.stroke(
                        line,
                        with: .color(auraInner),
                        style: StrokeStyle(lineWidth: 4.0, lineCap: .round, lineJoin: .round),
                    )
                }

                ctx.stroke(
                    line,
                    with: .color(strokeColor),
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round),
                )
            }

            // Separate node views so active highlight color/size fades smoothly on press/release
            // while dot position stays locked to the live curve with zero drag lag.
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let midY = h * 0.5
                let reach = h * 0.5 - 9
                let count = bands.count
                if count >= 2 {
                    ForEach(0 ..< count, id: \.self) { index in
                        let uDot = (Double(index) + 0.5) / Double(count)
                        let x = w * CGFloat(uDot)
                        let y = midY - CGFloat(Self.blackmanBellLevel(values: bands, normalizedX: uDot) / Self.scaleDb) * reach
                        EQCurveNodeDot(
                            isHot: hotBand == index,
                            showHalo: p > 0.01,
                            normalColor: nodeColor,
                            hotColor: hotNodeColor,
                            haloColor: nodeHaloColor,
                        )
                        .position(x: x, y: y)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct EQCurveNodeDot: View {
    let isHot: Bool
    let showHalo: Bool
    let normalColor: Color
    let hotColor: Color
    let haloColor: Color

    var body: some View {
        ZStack {
            if showHalo {
                Circle()
                    .fill(haloColor)
                    .frame(width: 12.8, height: 12.8)
                    .scaleEffect(isHot ? (9.0 / 6.4) : 1.0)
            }
            ZStack {
                Circle()
                    .fill(normalColor)
                Circle()
                    .fill(hotColor)
                    .opacity(isHot ? 1.0 : 0.0)
            }
            .frame(width: 6.6, height: 6.6)
            .scaleEffect(isHot ? (4.6 / 3.3) : 1.0)
        }
        .animation(.easeInOut(duration: 0.20), value: isHot)
    }
}

// MARK: - Subtle Dotted Level Strip (single Canvas instead of 34 SwiftUI Circle views)

private struct EQSpectrumDotsRow: View {
    let isPlaying: Bool
    let enabledProgress: Double
    let accentRGB: EQSRGB

    private static let dotCount = 34

    var body: some View {
        let p = max(0.0, min(1.0, enabledProgress))
        let dotBase = eqLerpSRGB(.white, accentRGB, p).color
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !isPlaying || p <= 0.005)) { _ in
            let levels = (isPlaying && p > 0.005) ? AudioFXEngine.shared.sampleLevels() : nil
            Canvas { ctx, size in
                let diameter: CGFloat = 4.5
                let step = size.width / CGFloat(Self.dotCount)
                let y = (size.height - diameter) * 0.5
                for i in 0 ..< Self.dotCount {
                    let x = step * (CGFloat(i) + 0.5) - diameter * 0.5
                    let alpha = dotOpacity(for: i, levels: levels, progress: p)
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: x, y: y, width: diameter, height: diameter)),
                        with: .color(dotBase.opacity(alpha)),
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func dotOpacity(for index: Int, levels: [Float]?, progress p: Double) -> Double {
        let activeOpacity: Double
        if let levels, levels.count == 6 {
            let t = Double(index) / Double(Self.dotCount - 1) * 5.0
            let lo = min(5, max(0, Int(floor(t))))
            let hi = min(5, lo + 1)
            let frac = t - Double(lo)
            let energy = Double(levels[lo]) * (1.0 - frac) + Double(levels[hi]) * frac
            activeOpacity = 0.16 + min(0.72, energy * 0.85)
        } else {
            activeOpacity = 0.18
        }
        return eqLerp(0.08, activeOpacity, p)
    }
}

// MARK: - Vertical Pitch/Gain Clone (unrotated SwiftUI Slider rotated via sublayerTransform + remapped mouse events)
// On macOS 27 Tahoe, SwiftUI Slider is pure SwiftUI layers whose gesture ignores both SwiftUI
// .rotationEffect and NSView.frameCenterRotation. Rotating a dedicated layer-hosting parent via
// sublayerTransform and remapping mouse events around the slider center keeps the Slider itself
// 100% horizontal and unmodified (identical Tahoe track glide, Liquid Glass lens, and springs).

private struct EQVerticalBandColumn: View {
    let label: String
    let valueDb: Double
    let animateVersion: Int
    let isInteractive: Bool
    let enabledProgress: Double
    let isHighlighted: Bool
    let trackFillColor: Color
    let onChange: (Double, Bool) -> Void
    let onReset: () -> Void
    let onDragChanged: (Bool) -> Void

    @State private var isHovering = false

    var body: some View {
        let p = max(0.0, min(1.0, enabledProgress))
        let isLit = (isHovering || isHighlighted)
        let labelOpacity = eqLerp(0.34, isLit ? 1.0 : 0.78, p)
        let sliderOpacity = eqLerp(0.38, 1.0, p)

        VStack(spacing: 6) {
            Text(valueLabel)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(isLit ? eqLerp(0.45, 0.92, p) : 0.0))
                .frame(height: 13)
                .animation(.easeOut(duration: 0.12), value: isLit)

            // Hover stays on the 32x116 column while the AppKit host spans 116x116 so remapped
            // horizontal clicks (-12...+12) are never clipped by AppKitPlatformViewHost's width.
            Color.clear
                .frame(width: 32, height: 116)
                .contentShape(.rect)
                .overlay {
                    RotatedPitchSliderHost(
                        value: valueDb,
                        animateVersion: animateVersion,
                        isInteractive: isInteractive,
                        tintColor: trackFillColor,
                        opacity: sliderOpacity,
                        onChange: onChange,
                        onDragChanged: onDragChanged,
                    )
                    .frame(width: 116, height: 116)
                }
                .onHover { isHovering = $0 }

            Text(verbatim: label)
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(labelOpacity))
                .onTapGesture(count: 2) {
                    guard isInteractive else { return }
                    onReset()
                }
        }
    }

    private var valueLabel: String {
        if abs(valueDb) < 0.05 { return "0" }
        return String(format: "%+.1f", valueDb)
    }
}

@MainActor
@Observable
private final class NestedBandSliderState {
    var value: Double
    var tintColor: Color
    var opacity: Double
    var isInteractive: Bool

    init(value: Double, tintColor: Color, opacity: Double, isInteractive: Bool) {
        self.value = value
        self.tintColor = tintColor
        self.opacity = opacity
        self.isInteractive = isInteractive
    }
}

private struct NestedPitchStyleBandSlider: View {
    @Bindable var state: NestedBandSliderState
    let onChange: (Double, Bool) -> Void
    let onDragChanged: (Bool) -> Void

    @State private var isEditing = false
    @State private var didEmitInCurrentEdit = false

    var body: some View {
        Slider(
            value: Binding(
                get: { state.value },
                set: { raw in
                    guard state.isInteractive else { return }
                    let snapped = min(12.0, max(-12.0, (raw * 2.0).rounded() / 2.0))
                    // Tahoe fires onEditingChanged(true) before the first value emit on track clicks.
                    let isTrackClickJump = (!isEditing || !didEmitInCurrentEdit) && abs(snapped - state.value) > 0.8
                    if isEditing { didEmitInCurrentEdit = true }
                    state.value = snapped
                    onChange(snapped, isTrackClickJump)
                },
            ),
            in: -12 ... 12,
            onEditingChanged: { editing in
                isEditing = editing
                didEmitInCurrentEdit = false
                onDragChanged(editing)
            },
        )
        .tint(state.tintColor)
        .compositingGroup()
        .opacity(state.opacity)
        .focusable(false)
        .frame(width: 116, height: 28)
        .preferredColorScheme(.dark)
    }
}

@MainActor
private final class PassthroughSliderHostingView<Content: View>: NSHostingView<Content> {
    var allowHitTesting = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard allowHitTesting else { return nil }
        return super.hitTest(point)
    }
}

@MainActor
private final class VerticalSliderEventRouter {
    static let shared = VerticalSliderEventRouter()

    private struct WeakHost {
        weak var value: RotatedSliderHostView?
    }

    private var hosts: [WeakHost] = []
    private var monitor: Any?
    private weak var activeHost: RotatedSliderHostView?
    private var resignObserver: NSObjectProtocol?

    func register(_ host: RotatedSliderHostView) {
        hosts.removeAll { $0.value == nil || $0.value === host }
        hosts.append(WeakHost(value: host))
        ensureMonitor()
    }

    func unregister(_ host: RotatedSliderHostView) {
        if activeHost === host {
            releaseActiveHost()
        }
        hosts.removeAll { $0.value == nil || $0.value === host }
        if hosts.isEmpty {
            removeMonitor()
        }
    }

    private func ensureMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp],
        ) { [weak self] event in
            self?.route(event) ?? event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releaseActiveHost()
            }
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }

    private func releaseActiveHost() {
        activeHost?.setAllowHitTesting(false)
        activeHost = nil
    }

    private func route(_ event: NSEvent) -> NSEvent {
        hosts.removeAll { $0.value == nil }

        switch event.type {
        case .leftMouseDown:
            releaseActiveHost()
            guard let eventWindow = event.window else { return event }
            let location = event.locationInWindow
            for entry in hosts {
                guard let host = entry.value,
                      host.window === eventWindow,
                      host.isInteractionAllowed,
                      !host.isHiddenOrHasHiddenAncestor,
                      host.alphaValue > 0.01
                else { continue }
                let local = host.convert(location, from: nil)
                let grabRect = NSRect(
                    x: host.bounds.midX - 18,
                    y: host.bounds.minY - 4,
                    width: 36,
                    height: host.bounds.height + 8,
                )
                guard grabRect.contains(local) else { continue }
                let clampedX = min(max(local.x, host.bounds.minX), host.bounds.maxX - 0.5)
                let clampedY = min(max(local.y, host.bounds.minY), host.bounds.maxY - 0.5)
                guard host.visibleRect.contains(NSPoint(x: clampedX, y: clampedY)) else { continue }
                activeHost = host
                host.setAllowHitTesting(true)
                return host.remapToHorizontal(event, clampX: true)
            }
            return event

        case .leftMouseDragged:
            guard let activeHost, activeHost.window === event.window else { return event }
            return activeHost.remapToHorizontal(event, clampX: false)

        case .leftMouseUp:
            guard let activeHost else { return event }
            let mapped = activeHost.window === event.window ? activeHost.remapToHorizontal(event, clampX: false) : event
            let hostToRelease = activeHost
            self.activeHost = nil
            DispatchQueue.main.async { [weak hostToRelease] in
                guard self.activeHost !== hostToRelease else { return }
                hostToRelease?.setAllowHitTesting(false)
            }
            return mapped

        default:
            return event
        }
    }
}

@MainActor
private final class RotatedSliderHostView: NSView {
    let hostingView: PassthroughSliderHostingView<AnyView>
    private let rotationLayerView = NSView()
    private var lastBoundsSize: CGSize = .zero
    var isInteractionAllowed = true

    init(hostingView: PassthroughSliderHostingView<AnyView>) {
        self.hostingView = hostingView
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        // Layer-hosting parent owns sublayerTransform so AppKit never resets it on window resize.
        let rotationLayer = CALayer()
        rotationLayer.backgroundColor = NSColor.clear.cgColor
        rotationLayer.masksToBounds = false
        rotationLayerView.layer = rotationLayer
        rotationLayerView.wantsLayer = true
        rotationLayerView.layerContentsRedrawPolicy = .never
        addSubview(rotationLayerView)
        rotationLayerView.addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            VerticalSliderEventRouter.shared.register(self)
        } else {
            VerticalSliderEventRouter.shared.unregister(self)
        }
    }

    func setAllowHitTesting(_ allowed: Bool) {
        hostingView.allowHitTesting = allowed
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hostingView.allowHitTesting else { return nil }
        return hostingView.hitTest(convert(point, from: superview))
    }

    func remapToHorizontal(_ event: NSEvent, clampX: Bool) -> NSEvent {
        let mid = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
        let rawDy = event.locationInWindow.y - mid.y
        let half = max(0, bounds.height * 0.5 - 1)
        let dy = clampX ? max(-half, min(half, rawDy)) : rawDy
        // Inverse of +90 deg rotation snapped to the track centerline (y = mid.y) so clicks
        // anywhere inside the 36pt column hit SwiftUI Slider's 16pt vertical hitbox cleanly.
        let mapped = NSPoint(x: mid.x + dy, y: mid.y)
        return NSEvent.mouseEvent(
            with: event.type,
            location: mapped,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            eventNumber: event.eventNumber,
            clickCount: event.clickCount,
            pressure: event.pressure,
        ) ?? event
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0, bounds.size != lastBoundsSize else { return }
        lastBoundsSize = bounds.size
        let thickness: CGFloat = 28
        let length = bounds.height

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotationLayerView.frame = bounds
        hostingView.frame = NSRect(
            x: (bounds.width - length) * 0.5,
            y: (bounds.height - thickness) * 0.5,
            width: length,
            height: thickness,
        )
        let cx = bounds.midX
        let cy = bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DRotate(t, .pi / 2.0, 0, 0, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        rotationLayerView.layer?.sublayerTransform = t
        CATransaction.commit()
    }
}

private struct RotatedPitchSliderHost: NSViewRepresentable {
    let value: Double
    let animateVersion: Int
    let isInteractive: Bool
    let tintColor: Color
    let opacity: Double
    let onChange: (Double, Bool) -> Void
    let onDragChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            state: NestedBandSliderState(
                value: value,
                tintColor: tintColor,
                opacity: opacity,
                isInteractive: isInteractive,
            ),
            onChange: onChange,
            onDragChanged: onDragChanged,
            animateVersion: animateVersion,
        )
    }

    func makeNSView(context: Context) -> RotatedSliderHostView {
        let coordinator = context.coordinator
        let root = AnyView(
            NestedPitchStyleBandSlider(
                state: coordinator.state,
                onChange: { db, animateCurve in
                    coordinator.onChange(db, animateCurve)
                },
                onDragChanged: { editing in
                    coordinator.isUserDragging = editing
                    coordinator.onDragChanged(editing)
                },
            ),
        )
        let hv = PassthroughSliderHostingView(rootView: root)
        hv.sizingOptions = []
        hv.safeAreaRegions = []
        hv.wantsLayer = true
        hv.layer?.backgroundColor = NSColor.clear.cgColor
        hv.layer?.masksToBounds = false
        hv.appearance = NSAppearance(named: .darkAqua)
        let host = RotatedSliderHostView(hostingView: hv)
        host.isInteractionAllowed = isInteractive
        return host
    }

    func updateNSView(_ host: RotatedSliderHostView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onChange = onChange
        coordinator.onDragChanged = onDragChanged
        host.isInteractionAllowed = isInteractive

        let targetVal = value
        let targetTint = tintColor
        let targetOpacity = opacity
        let targetInteractive = isInteractive
        let versionChanged = coordinator.lastAnimateVersion != animateVersion
        if versionChanged {
            coordinator.lastAnimateVersion = animateVersion
        }
        let shouldAnimate = versionChanged || context.transaction.animation != nil
        if shouldAnimate {
            coordinator.pendingAnimatedValue = targetVal
        }

        DispatchQueue.main.async { [weak coordinator] in
            guard let coordinator else { return }
            let st = coordinator.state
            if st.isInteractive != targetInteractive { st.isInteractive = targetInteractive }
            st.tintColor = targetTint
            if abs(st.opacity - targetOpacity) > 0.004 { st.opacity = targetOpacity }

            if !coordinator.isUserDragging {
                if let pending = coordinator.pendingAnimatedValue, abs(pending - targetVal) < 0.005 {
                    coordinator.pendingAnimatedValue = nil
                    if abs(st.value - targetVal) > 0.005 {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            st.value = targetVal
                        }
                    }
                } else if coordinator.pendingAnimatedValue == nil && abs(st.value - targetVal) > 0.01 {
                    st.value = targetVal
                }
            }
        }
    }

    @MainActor
    final class Coordinator {
        let state: NestedBandSliderState
        var onChange: (Double, Bool) -> Void
        var onDragChanged: (Bool) -> Void
        var isUserDragging = false
        var lastAnimateVersion: Int
        var pendingAnimatedValue: Double?

        init(
            state: NestedBandSliderState,
            onChange: @escaping (Double, Bool) -> Void,
            onDragChanged: @escaping (Bool) -> Void,
            animateVersion: Int,
        ) {
            self.state = state
            self.onChange = onChange
            self.onDragChanged = onDragChanged
            self.lastAnimateVersion = animateVersion
        }
    }
}
