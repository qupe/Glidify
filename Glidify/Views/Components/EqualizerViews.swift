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
    @Bindable var settings: AudioSettingsController
    let palette: [Color]
    let isPlaying: Bool
    let isVisible: Bool

    @State private var isSavingPreset = false
    @State private var saveBarExpand: CGFloat = 0
    @State private var newPresetName = ""
    @State private var draggingBand: Int?
    @State private var crossfadeExpand: CGFloat = 0
    @State private var crossfadeContentHeight: CGFloat = 82
    @State private var isPresetMenuOpen = false
    @State private var presetAnchorRect: CGRect = .zero
    @State private var rootSize: CGSize = .zero
    @State private var animFromBands: [Double] = [0, 0, 0, 0, 0, 0]
    @State private var animToBands: [Double] = [0, 0, 0, 0, 0, 0]
    @State private var animStartTime: CFTimeInterval = 0
    @State private var animDuration: CFTimeInterval = 0.36
    @State private var isAnimatingBands = false
    @State private var animStopTask: Task<Void, Never>?
    @FocusState private var presetNameFocused: Bool

    private static let bandAnimDuration: CFTimeInterval = 0.36

    /// Softened luminous accent derived from the current track palette so active
    /// controls harmonize with any artwork without turning garish.
    private var trackAccent: Color {
        guard let base = palette.first else { return .white }
        let ns = NSColor(base).usingColorSpace(.sRGB) ?? .white
        let r = ns.redComponent
        let g = ns.greenComponent
        let b = ns.blueComponent
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let lift = lum < 0.42 ? 0.56 : 0.34
        return Color(
            red: min(1, r + (1 - r) * lift),
            green: min(1, g + (1 - g) * lift),
            blue: min(1, b + (1 - b) * lift),
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 12) {
                    crossfadeCard
                    normalizeCard
                    equalizerCard
                    pitchCard
                }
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
            crossfadeExpand = settings.crossfadeEnabled ? 1 : 0
            saveBarExpand = isSavingPreset ? 1 : 0
            animFromBands = settings.eqBandsDb
            animToBands = settings.eqBandsDb
            if isVisible {
                settings.pushToEngine()
            }
        }
        .onDisappear {
            animStopTask?.cancel()
            animStopTask = nil
            isAnimatingBands = false
        }
        .onChange(of: isVisible) { _, visible in
            if !visible && isPresetMenuOpen {
                closePresetMenu()
            }
        }
        .onChange(of: settings.crossfadeEnabled) { _, on in
            withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) {
                crossfadeExpand = on ? 1 : 0
            }
        }
        .onChange(of: isSavingPreset) { _, open in
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                saveBarExpand = open ? 1 : 0
            }
        }
        .preferredColorScheme(.dark)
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
                let before = currentShownBands(at: CACurrentMediaTime())
                settings.applyPreset(preset)
                startBandAnimation(from: before, to: settings.eqBandsDb)
            },
            onSelectCustom: { preset in
                closePresetMenu()
                let before = currentShownBands(at: CACurrentMediaTime())
                settings.applyCustomPreset(preset)
                startBandAnimation(from: before, to: settings.eqBandsDb)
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

    // MARK: - Crossfade Card (continuous height animation so glass & text never snap)

    private var crossfadeCard: some View {
        EQGlassCard(verticalPadding: 15) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(String(localized: "eq.crossfade"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))
                    Spacer()
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { settings.crossfadeEnabled },
                            set: { on in
                                settings.crossfadeEnabled = on
                                withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) {
                                    crossfadeExpand = on ? 1 : 0
                                }
                            },
                        ),
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(trackAccent)
                }
                .frame(height: 24)

                Color.clear
                    .frame(height: crossfadeContentHeight * crossfadeExpand)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text(String(localized: "eq.crossfade_duration"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.white.opacity(0.58))
                                Text(String(format: "%.0f s", settings.crossfadeDuration))
                                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.96))
                                    .contentTransition(.numericText())
                            }

                            Slider(
                                value: Binding(
                                    get: { settings.crossfadeDuration },
                                    set: { settings.crossfadeDuration = $0.rounded() },
                                ),
                                in: 1 ... 12,
                            )
                            .tint(.white.opacity(0.92))

                            Text(String(localized: "eq.crossfade_hint"))
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.46))
                        }
                        .padding(.top, 12)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { newHeight in
                            if newHeight > 10 {
                                crossfadeContentHeight = newHeight
                            }
                        }
                        .opacity(max(0, min(1, Double((crossfadeExpand - 0.14) / 0.86))))
                        .allowsHitTesting(settings.crossfadeEnabled)
                    }
                    .clipped()
            }
        }
    }

    // MARK: - Normalize Volume Card

    private var normalizeCard: some View {
        EQGlassCard(verticalPadding: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(String(localized: "eq.normalize"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))
                    Spacer()
                    Toggle("", isOn: $settings.normalizeEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .tint(trackAccent)
                }
                Text(String(localized: "eq.normalize_hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.50))
            }
        }
    }

    // MARK: - Equalizer Card

    private var equalizerCard: some View {
        let eqActive = settings.eqEnabled
        return EQGlassCard(verticalPadding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                // Header: Equalizer | Pure SwiftUI Preset Pill | Native Toggle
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
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named("eqRoot"))
                    } action: { rect in
                        presetAnchorRect = rect
                    }

                    Toggle("", isOn: $settings.eqEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .tint(trackAccent)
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

                // Preamp Gain slider (fixed row height so Reset never shifts card size)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(String(localized: "eq.gain"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white.opacity(eqActive ? 0.62 : 0.34))
                            .onTapGesture(count: 2) {
                                settings.eqPreampDb = 0
                            }
                        Text(formatSignedDb(settings.eqPreampDb))
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(eqActive ? 0.96 : 0.38))
                            .contentTransition(.numericText())
                            .onTapGesture(count: 2) {
                                settings.eqPreampDb = 0
                            }
                        Spacer()
                        EQGlassActionPill(title: String(localized: "eq.reset"), emphasized: false, enabled: settings.isModifiedFromFlat) {
                            let before = currentShownBands(at: CACurrentMediaTime())
                            settings.resetEQ()
                            startBandAnimation(from: before, to: settings.eqBandsDb)
                        }
                        .opacity(settings.isModifiedFromFlat ? 1 : 0)
                        .allowsHitTesting(settings.isModifiedFromFlat)
                        .animation(.easeInOut(duration: 0.18), value: settings.isModifiedFromFlat)
                    }
                    .frame(height: 26)

                    Slider(
                        value: Binding(
                            get: { settings.eqPreampDb },
                            set: { settings.eqPreampDb = ($0 * 2.0).rounded() / 2.0 },
                        ),
                        in: -12 ... 12,
                    )
                    .tint(eqActive ? trackAccent.opacity(0.92) : .white.opacity(0.24))
                    .disabled(!eqActive)
                    .opacity(eqActive ? 1.0 : 0.42)
                    .transaction { $0.animation = nil }
                    .help("Double-click Gain label to reset to 0.0 dB")
                }

                // Single TimelineView drives BOTH the smooth Gaussian curve AND all 6 native SwiftUI
                // Liquid Glass vertical sliders in exact lockstep on preset switch / Reset (0% CPU when idle).
                TimelineView(.animation(minimumInterval: nil, paused: !isAnimatingBands)) { _ in
                    let shownBands = currentShownBands(at: CACurrentMediaTime())

                    VStack(spacing: 12) {
                        EQResponseCurveView(
                            bandVector: EQBandVector(array: shownBands),
                            isEnabled: eqActive,
                            accent: trackAccent,
                            draggingBand: $draggingBand,
                        )
                        .frame(height: 86)
                        .animation(.easeInOut(duration: 0.22), value: eqActive)

                        EQSpectrumDotsRow(
                            isPlaying: isPlaying && isVisible,
                            isEnabled: eqActive,
                            accent: trackAccent,
                        )
                        .frame(height: 8)

                        HStack(spacing: 0) {
                            ForEach(0 ..< AudioFXParameters.bandLabels.count, id: \.self) { index in
                                EQVerticalBandColumn(
                                    label: AudioFXParameters.bandLabels[index],
                                    valueDb: shownBands.indices.contains(index) ? shownBands[index] : 0,
                                    isEnabled: eqActive,
                                    isHighlighted: draggingBand == index,
                                    accent: trackAccent,
                                    onChange: { db in
                                        cancelBandAnimation()
                                        settings.setBand(index, db: db)
                                        animFromBands = settings.eqBandsDb
                                        animToBands = settings.eqBandsDb
                                    },
                                    onReset: {
                                        let before = currentShownBands(at: CACurrentMediaTime())
                                        settings.setBand(index, db: 0)
                                        startBandAnimation(from: before, to: settings.eqBandsDb)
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

    private func currentShownBands(at now: CFTimeInterval) -> [Double] {
        guard isAnimatingBands else { return settings.eqBandsDb }
        let raw = (now - animStartTime) / max(animDuration, 0.05)
        if raw >= 1.0 { return animToBands }
        let t = max(0.0, raw)
        let eased = 1.0 - pow(1.0 - t, 3.0)
        return (0 ..< 6).map { i in
            let a = animFromBands.indices.contains(i) ? animFromBands[i] : 0
            let b = animToBands.indices.contains(i) ? animToBands[i] : 0
            return a + (b - a) * eased
        }
    }

    private func startBandAnimation(from: [Double], to: [Double], duration: CFTimeInterval = EqualizerFullScreenInlineView.bandAnimDuration) {
        animStopTask?.cancel()
        animFromBands = from
        animToBands = to
        animDuration = duration
        animStartTime = CACurrentMediaTime()
        isAnimatingBands = true
        animStopTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000) + 40))
            guard !Task.isCancelled else { return }
            isAnimatingBands = false
            animFromBands = settings.eqBandsDb
            animToBands = settings.eqBandsDb
        }
    }

    private func cancelBandAnimation() {
        guard isAnimatingBands else { return }
        animStopTask?.cancel()
        animStopTask = nil
        isAnimatingBands = false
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

    // MARK: - Live Pitch Card

    private var pitchCard: some View {
        EQGlassCard(verticalPadding: 15) {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text(String(localized: "eq.pitch"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))
                    Spacer()
                    EQGlassActionPill(title: String(localized: "eq.reset"), emphasized: false, enabled: abs(settings.pitchSemitones) > 0.05) {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            settings.resetPitch()
                        }
                    }
                    .opacity(abs(settings.pitchSemitones) > 0.05 ? 1 : 0)
                    .allowsHitTesting(abs(settings.pitchSemitones) > 0.05)
                }
                .frame(height: 26)

                HStack(spacing: 12) {
                    Image(systemName: "pianokeys")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.84))
                        .frame(width: 20)

                    Slider(
                        value: Binding(
                            get: { settings.pitchSemitones },
                            set: { settings.pitchSemitones = $0.rounded() },
                        ),
                        in: -12 ... 12,
                    )
                    .tint(trackAccent.opacity(0.92))

                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                            settings.resetPitch()
                        }
                    } label: {
                        let p = Int(settings.pitchSemitones.rounded())
                        Text(p > 0 ? "+\(p)" : "\(p)")
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(p == 0 ? 0.80 : 0.98))
                            .frame(width: 44, height: 26)
                            .background(
                                Capsule()
                                    .fill(.white.opacity(p == 0 ? 0.11 : 0.22))
                                    .overlay(Capsule().strokeBorder(.white.opacity(p == 0 ? 0.14 : 0.28), lineWidth: 0.75)),
                            )
                            .contentTransition(.numericText())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .focusEffectDisabled()
                    .help("Click to reset pitch to 0")
                }

                Text(String(localized: "eq.pitch_hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.46))
            }
            .animation(.easeInOut(duration: 0.20), value: abs(settings.pitchSemitones) > 0.05)
        }
    }

    private func formatSignedDb(_ db: Double) -> String {
        let rounded = (db * 10).rounded() / 10
        if abs(rounded) < 0.05 { return "0.0 dB" }
        return String(format: "%+.1f dB", rounded)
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
        if #available(macOS 26.0, *) {
            glassEffect(.regular, in: .rect(cornerRadius: 22))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.75),
                )
        } else {
            background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(.white.opacity(0.14), lineWidth: 0.75),
                    ),
            )
        }
    }

    @ViewBuilder
    func eqDropdownGlassSurface() -> some View {
        if #available(macOS 26.0, *) {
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

// MARK: - Animatable Smooth Gaussian EQ Curve (matches Swiftify EqualizerCurve.qml)

private struct EQResponseCurveView: View, Animatable {
    var bandVector: EQBandVector
    let isEnabled: Bool
    let accent: Color
    @Binding var draggingBand: Int?

    var animatableData: EQBandVector {
        get { bandVector }
        set { bandVector = newValue }
    }

    private static let samples = 120

    private static func gaussianLevel(values: [Double], position: Double) -> Double {
        guard values.count >= 2 else { return 0 }
        let spacing = 1.0 / Double(values.count - 1)
        let width = spacing * 0.85
        var total = 0.0
        for i in 0 ..< values.count {
            let distance = (position - Double(i) * spacing) / width
            total += values[i] * exp(-distance * distance)
        }
        return total
    }

    private static func curveSpan(for values: [Double]) -> Double {
        var peak = 0.0
        for i in 0 ... samples {
            let t = -0.1 + (Double(i) / Double(samples)) * 1.2
            let v = abs(gaussianLevel(values: values, position: t))
            if v > peak { peak = v }
        }
        return max(12.0 * 1.4, peak * 1.12)
    }

    var body: some View {
        let values = bandVector.values
        let spanDb = Self.curveSpan(for: values)
        let strokeColor = isEnabled ? accent.opacity(0.95) : .white.opacity(0.28)
        let glowColor = isEnabled ? accent.opacity(0.28) : .clear
        let fillTint = isEnabled ? accent : .white
        let fillTopOpacity = isEnabled ? 0.28 : 0.06
        let nodeColor = isEnabled ? accent : .white.opacity(0.32)

        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let h = max(geo.size.height, 1)
            let midY = h * 0.5
            let reach = h * 0.5 - 8

            ZStack {
                Canvas { ctx, size in
                    let cw = size.width
                    let ch = size.height
                    let cMidY = ch * 0.5
                    let cReach = ch * 0.5 - 8

                    var zeroPath = Path()
                    zeroPath.move(to: CGPoint(x: 0, y: cMidY))
                    zeroPath.addLine(to: CGPoint(x: cw, y: cMidY))
                    ctx.stroke(
                        zeroPath,
                        with: .color(.white.opacity(isEnabled ? 0.24 : 0.12)),
                        style: StrokeStyle(lineWidth: 1, dash: [3.5, 3.5]),
                    )

                    var curve = Path()
                    var fill = Path()
                    fill.move(to: CGPoint(x: 0, y: cMidY))
                    for i in 0 ... Self.samples {
                        let frac = Double(i) / Double(Self.samples)
                        let t = -0.1 + frac * 1.2
                        let val = Self.gaussianLevel(values: values, position: t)
                        let x = cw * frac
                        let y = cMidY - (val / spanDb) * cReach
                        if i == 0 {
                            curve.move(to: CGPoint(x: x, y: y))
                        } else {
                            curve.addLine(to: CGPoint(x: x, y: y))
                        }
                        fill.addLine(to: CGPoint(x: x, y: y))
                    }
                    fill.addLine(to: CGPoint(x: cw, y: cMidY))
                    fill.closeSubpath()

                    ctx.fill(
                        fill,
                        with: .linearGradient(
                            Gradient(colors: [
                                fillTint.opacity(fillTopOpacity),
                                fillTint.opacity(0.02),
                                fillTint.opacity(fillTopOpacity * 0.9),
                            ]),
                            startPoint: CGPoint(x: 0, y: 0),
                            endPoint: CGPoint(x: 0, y: ch),
                        ),
                    )

                    if isEnabled {
                        ctx.stroke(
                            curve,
                            with: .color(glowColor),
                            style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round),
                        )
                        ctx.stroke(
                            curve,
                            with: .color(accent.opacity(0.18)),
                            style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round),
                        )
                    }

                    ctx.stroke(
                        curve,
                        with: .color(strokeColor),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round),
                    )

                    for edgeX in [CGFloat(0), cw] {
                        let edgeT = edgeX == 0 ? -0.1 : 1.1
                        let val = Self.gaussianLevel(values: values, position: edgeT)
                        let ey = cMidY - (val / spanDb) * cReach
                        let dir: CGFloat = edgeX == 0 ? 1 : -1
                        var cap = Path()
                        cap.move(to: CGPoint(x: edgeX, y: ey - 3.5))
                        cap.addLine(to: CGPoint(x: edgeX + 4 * dir, y: ey))
                        cap.addLine(to: CGPoint(x: edgeX, y: ey + 3.5))
                        cap.closeSubpath()
                        ctx.fill(cap, with: .color(strokeColor))
                    }
                }

                ForEach(0 ..< AudioFXParameters.bandFrequencies.count, id: \.self) { index in
                    let t = Double(index) / Double(AudioFXParameters.bandFrequencies.count - 1)
                    let xRatio = (Double(index) + 0.5) / Double(AudioFXParameters.bandFrequencies.count)
                    let x = w * xRatio
                    let val = Self.gaussianLevel(values: values, position: t)
                    let y = midY - (val / spanDb) * reach
                    let isHot = draggingBand == index

                    Circle()
                        .fill(isHot && isEnabled ? Color.white : nodeColor)
                        .frame(width: isHot ? 9.5 : 6.5, height: isHot ? 9.5 : 6.5)
                        .shadow(color: isEnabled ? accent.opacity(0.55) : .clear, radius: isHot ? 6 : 3.5)
                        .position(x: x, y: y)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Subtle Dotted Level Strip

private struct EQSpectrumDotsRow: View {
    let isPlaying: Bool
    let isEnabled: Bool
    let accent: Color

    private static let dotCount = 34

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !isPlaying || !isEnabled)) { _ in
            let levels = (isPlaying && isEnabled) ? AudioFXEngine.shared.sampleLevels() : nil
            HStack(spacing: 0) {
                ForEach(0 ..< Self.dotCount, id: \.self) { i in
                    Circle()
                        .fill((isEnabled ? accent : Color.white).opacity(dotOpacity(for: i, levels: levels)))
                        .frame(width: 4.5, height: 4.5)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func dotOpacity(for index: Int, levels: [Float]?) -> Double {
        guard isEnabled else { return 0.08 }
        guard let levels, levels.count == 6 else { return 0.18 }
        let t = Double(index) / Double(Self.dotCount - 1) * 5.0
        let lo = min(5, max(0, Int(floor(t))))
        let hi = min(5, lo + 1)
        let frac = t - Double(lo)
        let energy = Double(levels[lo]) * (1.0 - frac) + Double(levels[hi]) * frac
        return 0.16 + min(0.72, energy * 0.85)
    }
}

// MARK: - 100% Native AppKit Vertical NSSlider (authentic Tahoe Liquid Glass knob & lens)
// Driven frame-by-frame by EqualizerFullScreenInlineView's shared TimelineView on Preset & Reset.

private struct EQVerticalBandColumn: View {
    let label: String
    let valueDb: Double
    let isEnabled: Bool
    let isHighlighted: Bool
    let accent: Color
    let onChange: (Double) -> Void
    let onReset: () -> Void
    let onDragChanged: (Bool) -> Void

    @State private var isHovering = false

    var body: some View {
        let accentNS = NSColor(accent).usingColorSpace(.sRGB) ?? .white

        VStack(spacing: 6) {
            Text(valueLabel)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity((isHovering || isHighlighted) ? (isEnabled ? 0.92 : 0.45) : 0.0))
                .frame(height: 13)
                .animation(.easeOut(duration: 0.12), value: isHovering || isHighlighted)

            NativeVerticalEQSlider(
                value: valueDb,
                isEnabled: isEnabled,
                accentColor: accentNS,
                onChange: onChange,
                onDragChanged: onDragChanged,
            )
            .frame(width: 30, height: 116)
            .opacity(isEnabled ? 1.0 : 0.46)
            .onHover { isHovering = $0 }

            Text(verbatim: label)
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(isEnabled ? (isHovering || isHighlighted ? 1.0 : 0.78) : 0.34))
                .onTapGesture(count: 2) {
                    guard isEnabled else { return }
                    onReset()
                }
        }
    }

    private var valueLabel: String {
        if abs(valueDb) < 0.05 { return "0" }
        return String(format: "%+.1f", valueDb)
    }
}

private struct NativeVerticalEQSlider: NSViewRepresentable {
    let value: Double
    let isEnabled: Bool
    let accentColor: NSColor
    let onChange: (Double) -> Void
    let onDragChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(
            value: value,
            minValue: -12,
            maxValue: 12,
            target: context.coordinator,
            action: #selector(Coordinator.valueChanged(_:)),
        )
        slider.isVertical = true
        slider.sliderType = .linear
        slider.isContinuous = true
        slider.controlSize = .regular
        slider.appearance = NSAppearance(named: .darkAqua)
        slider.isEnabled = isEnabled
        slider.trackFillColor = isEnabled ? accentColor : NSColor.white.withAlphaComponent(0.24)
        slider.doubleValue = value
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.parent = self
        slider.isEnabled = isEnabled
        slider.trackFillColor = isEnabled ? accentColor : NSColor.white.withAlphaComponent(0.24)
        // Driven smoothly frame-by-frame by TimelineView during presets/Reset; never fight active drag.
        if !context.coordinator.isUserDragging && abs(slider.doubleValue - value) > 0.005 {
            slider.doubleValue = value
        }
    }

    final class Coordinator: NSObject {
        var parent: NativeVerticalEQSlider
        var isUserDragging = false

        init(parent: NativeVerticalEQSlider) {
            self.parent = parent
        }

        @objc func valueChanged(_ sender: NSSlider) {
            let snapped = min(12.0, max(-12.0, (sender.doubleValue * 2.0).rounded() / 2.0))
            guard let event = NSApp.currentEvent else {
                sender.doubleValue = snapped
                parent.onChange(snapped)
                return
            }
            switch event.type {
            case .leftMouseDown, .leftMouseDragged:
                if !isUserDragging {
                    isUserDragging = true
                    parent.onDragChanged(true)
                }
                sender.doubleValue = snapped
                parent.onChange(snapped)
            case .leftMouseUp:
                sender.doubleValue = snapped
                parent.onChange(snapped)
                isUserDragging = false
                parent.onDragChanged(false)
            default:
                sender.doubleValue = snapped
                parent.onChange(snapped)
            }
        }
    }
}
