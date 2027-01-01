//
//  SpeakersView.swift
//  Glidify
//
//  Playing On page built with Glidify's Liquid Glass `SettingsCard` design language:
//  Spotify Connect devices, local Soloist output, Spotify Jam, and connection status.
//

import SwiftUI

struct SpeakersView: View {
    @Environment(PlayerModel.self) private var player
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(SoloistEngine.setUpKey) private var soloistIsSetUp = false

    @State private var appeared = false

    var body: some View {
        let s = UIScaleState.shared.scale
        let deviceAnimationKey = player.devices.map { "\($0.id)-\($0.isActive)" }

        ScrollView {
            VStack(alignment: .leading, spacing: 20 * s) {
                Text("nav.speakers")
                    .font(.system(size: (26 * s).rounded(), weight: .bold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .opacity(reduceMotion || appeared ? 1 : 0)

                // Spotify Connect Devices Card
                SettingsCard(
                    title: "speakers.spotify_connect",
                    systemImage: "hifispeaker.2",
                ) {
                    if player.devices.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "hifispeaker.slash")
                                .font(.system(size: 22, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("speakers.empty")
                                .font(.system(size: 13.5, weight: .semibold))
                            Text("speakers.empty_hint")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 320)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 22)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    } else {
                        let thisMacId = player.thisMacDeviceId
                        ForEach(Array(player.devices.enumerated()), id: \.element.id) { index, device in
                            if index > 0 {
                                SettingsRowDivider()
                            }
                            SpeakerRow(device: device, isThisMac: device.id == thisMacId)
                                .padding(.vertical, 8)
                                .transition(
                                    reduceMotion
                                        ? .opacity
                                        : .asymmetric(
                                            insertion: .opacity.combined(with: .offset(y: 6)).combined(with: .scale(scale: 0.98)),
                                            removal: .opacity.combined(with: .scale(scale: 0.97)),
                                        ),
                                )
                        }
                    }

                    if !soloistIsSetUp {
                        SettingsRowDivider()
                        SettingsRow(title: "speakers.set_up_soloist") {
                            SettingsCapsuleButton("status_banner.audio.open_settings", systemImage: "gearshape", role: .secondary, size: .compact) {
                                openSettings()
                            }
                        }
                    }
                }
                .animation(reduceMotion ? nil : MotionTokens.panel, value: deviceAnimationKey)
                .opacity(reduceMotion || appeared ? 1 : 0)
                .animation(reduceMotion ? nil : MotionTokens.fadeFast, value: appeared)

                if soloistIsSetUp {
                    OutputSection()
                        .opacity(reduceMotion || appeared ? 1 : 0)
                        .animation(reduceMotion ? nil : MotionTokens.fadeFast.delay(0.02), value: appeared)
                        .transition(.opacity)
                }

                JamSpeakersSection()
                    .opacity(reduceMotion || appeared ? 1 : 0)
                    .animation(reduceMotion ? nil : MotionTokens.fadeFast.delay(0.04), value: appeared)

                ConnectionSection {
                    await playbackViewModel.forceReinitialize()
                }
                .opacity(reduceMotion || appeared ? 1 : 0)
                .animation(reduceMotion ? nil : MotionTokens.fadeFast.delay(0.06), value: appeared)
            }
            .frame(maxWidth: 740, alignment: .leading)
            .padding(.horizontal, 28 * s)
            .padding(.top, 20 * s)
            .padding(.bottom, 28 * s)
            .frame(maxWidth: .infinity)
            .trackpadScrollOptimized()
        }
        .scrollContentBackground(.hidden)
        .glidifyScrollEdgeHardTop()
        .contentMargins(.bottom, NowPlayingBarView.barClearance(scale: s))
        .onAppear {
            if reduceMotion {
                appeared = true
            } else {
                withAnimation(MotionTokens.panel) {
                    appeared = true
                }
            }
        }
    }
}

/// Where Soloist plays on this Mac: the system output, or a device of its own while the rest
/// of the Mac stays on the system output. Uses Glidify's native `LiquidGlassMenu`.
private struct OutputSection: View {
    private let engine = SoloistEngine.shared
    private let outputs = AudioOutputs.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var menuAnchorBox = LiquidGlassMenuAnchor.Box()
    @State private var isMenuOpen = false
    @State private var isHovering = false

    private var selectedLabel: String {
        if let uid = engine.outputDevice,
           let match = outputs.devices.first(where: { $0.uid == uid })
        {
            return match.name
        }
        if let system = outputs.systemOutputName {
            return String(localized: "speakers.output.system \(system)")
        }
        return String(localized: "speakers.output.system_unnamed")
    }

    private func buildMenuItems() -> [LiquidGlassMenuItem] {
        let systemTitle: String = if let system = outputs.systemOutputName {
            String(localized: "speakers.output.system \(system)")
        } else {
            String(localized: "speakers.output.system_unnamed")
        }
        var items: [LiquidGlassMenuItem] = [
            .action(
                title: systemTitle,
                image: NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: nil),
                isChecked: engine.outputDevice == nil,
            ) {
                Task { await engine.chooseOutput(nil) }
            },
        ]
        if !outputs.devices.isEmpty {
            items.append(.separator)
            for device in outputs.devices {
                items.append(
                    .action(
                        title: device.name,
                        image: NSImage(systemSymbolName: "hifispeaker", accessibilityDescription: nil),
                        isChecked: engine.outputDevice == device.uid,
                    ) {
                        Task { await engine.chooseOutput(device.uid) }
                    },
                )
            }
        }
        return items
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let lit = isHovering || isMenuOpen
        SettingsCard(
            title: "speakers.output_on_this_mac",
            systemImage: "speaker.wave.2",
            footer: "speakers.output_hint",
        ) {
            SettingsRow(title: "speakers.output") {
                Button {
                    guard let anchor = menuAnchorBox.view else { return }
                    if isMenuOpen && LiquidGlassMenu.isPresented {
                        LiquidGlassMenu.dismiss(animated: true)
                        return
                    }
                    isMenuOpen = false
                    LiquidGlassMenu.present(items: buildMenuItems(), relativeTo: anchor, edge: .bottom, alignTrailing: true) {
                        isMenuOpen = false
                    }
                    isMenuOpen = LiquidGlassMenu.isPresented
                } label: {
                    HStack(spacing: 7) {
                        Text(verbatim: selectedLabel)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary.opacity(lit ? 1.0 : 0.90))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .frame(maxWidth: 280)
                    .background(
                        Capsule()
                            .fill(isDark ? Color.white.opacity(lit ? 0.11 : 0.04) : Color.white.opacity(lit ? 0.98 : 0.90)),
                    )
                    .modifier(SettingsGlassCapsuleSurface())
                    .background(LiquidGlassMenuAnchor(box: menuAnchorBox))
                    .scaleEffect(lit ? 1.015 : 1.0)
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { isHovering = $0 }
                .animation(MotionTokens.hover, value: lit)
            }
        }
    }
}

/// A Connect device row inside `SettingsCard`: icon tile, accent active state, hover feedback,
/// and smooth volume slider expansion when active.
struct SpeakerRow: View {
    let device: Device
    let isThisMac: Bool
    @Environment(DeviceService.self) private var deviceService
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isTransferring = false
    @State private var isHovering = false

    private var typeName: String {
        isThisMac
            ? String(localized: "device_type.this_mac")
            : deviceService.deviceTypeName(for: device.type)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let accent = AccentColorState.shared.option.resolvedColor(for: colorScheme)

        VStack(alignment: .leading, spacing: 10) {
            Button {
                guard !device.isActive, !isTransferring else { return }
                withAnimation(reduceMotion ? nil : MotionTokens.pill) {
                    isTransferring = true
                }
                Task {
                    _ = await deviceService.transferPlayback(to: device)
                    withAnimation(reduceMotion ? nil : MotionTokens.panel) {
                        isTransferring = false
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: deviceService.deviceIcon(for: device.type))
                        .font(.system(size: 14, weight: device.isActive ? .semibold : .medium))
                        .foregroundStyle(
                            device.isActive
                                ? (isDark ? Color.white.opacity(0.98) : Color.black.opacity(0.92))
                                : Color.primary.opacity(0.76),
                        )
                        .frame(width: 34, height: 34)
                        .background(
                            device.isActive
                                ? (isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.12))
                                : Color.primary.opacity(isDark ? 0.08 : 0.06),
                            in: .rect(cornerRadius: 9, style: .continuous),
                        )
                        .scaleEffect(!reduceMotion && (device.isActive || isHovering) ? 1.04 : 1.0)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(device.name)
                                .font(.system(size: 13, weight: device.isActive ? .semibold : .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if device.isPrivateSession {
                                Image(systemName: "eye.slash.fill")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(Color.indigo.opacity(0.9))
                                    .help(Text("speakers.private_session_badge"))
                                    .accessibilityLabel(Text("speakers.private_session_badge"))
                            }
                        }
                        Group {
                            if device.isActive {
                                Text("speakers.type_active \(typeName)")
                                    .foregroundStyle(accent)
                            } else {
                                Text(verbatim: typeName)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.system(size: 11.5, weight: device.isActive ? .medium : .regular))
                        .contentTransition(.opacity)
                    }

                    Spacer()

                    if isTransferring && !device.isActive {
                        ProgressView()
                            .controlSize(.small)
                            .transition(.opacity.combined(with: .scale(scale: 0.78)))
                    } else if device.isActive {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(accent)
                            .transition(.opacity.combined(with: .scale(scale: 0.72)))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            device.isActive
                                ? accent.opacity(isDark ? (isHovering ? 0.16 : 0.12) : (isHovering ? 0.12 : 0.08))
                                : Color.primary.opacity(isHovering && !device.isRestricted ? (isDark ? 0.065 : 0.045) : 0),
                        ),
                )
                .contentShape(.rect(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { isHovering = $0 }
            .disabled(device.isRestricted)
            .opacity(device.isRestricted ? 0.5 : 1.0)
            .animation(reduceMotion ? nil : MotionTokens.hover, value: isHovering)
            .animation(reduceMotion ? nil : MotionTokens.panel, value: device.isActive)

            if device.isActive {
                SpeakerVolumeRow(deviceName: device.name)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .opacity.combined(with: .offset(y: -4)).combined(with: .scale(scale: 0.98, anchor: .top)),
                                removal: .opacity,
                            ),
                    )
            }
        }
        .animation(reduceMotion ? nil : MotionTokens.panel, value: device.isActive)
        .onChange(of: device.isActive) { _, active in
            if active {
                withAnimation(reduceMotion ? nil : MotionTokens.fadeFast) {
                    isTransferring = false
                }
            }
        }
    }
}

private struct SpeakerVolumeRow: View {
    let deviceName: String
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.colorScheme) private var colorScheme

    @State private var dragVolume: Double = 0
    @State private var isDraggingVolume = false
    @State private var activeGlide: SeekRewindEvent?
    @State private var cancelledGlideId: UInt64 = 0
    @State private var glideClearTask: Task<Void, Never>?

    var body: some View {
        let accent = AccentColorState.shared.option.resolvedColor(for: colorScheme)
        let refused = playbackViewModel.sliderRefused
        let livePercent = playbackViewModel.sliderVolume * 100

        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: activeGlide == nil || isDraggingVolume)) { _ in
            let glideFrac = (isDraggingVolume || activeGlide?.id == cancelledGlideId)
                ? nil
                : activeGlide?.fraction(at: CACurrentMediaTime())
            let displayedPercent = isDraggingVolume
                ? dragVolume
                : (glideFrac.map { $0 * 100 } ?? livePercent)
            let clamped = min(100, max(0, displayedPercent))

            HStack(spacing: 10) {
                Image(systemName: clamped <= 0.1 ? "speaker.slash.fill" : (clamped < 50 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                    .contentTransition(.symbolEffect(.replace))
                SmoothVolumeSlider(
                    value: clamped,
                    range: 0 ... 100,
                    controlSize: .small,
                    tint: accent,
                    isEnabled: !refused,
                    onEditingChanged: { editing in
                        playbackViewModel.setVolumeDragging(editing)
                        if editing {
                            glideClearTask?.cancel()
                            cancelledGlideId = playbackViewModel.volumeGlideEvent?.id ?? 0
                            activeGlide = nil
                            dragVolume = clamped
                            isDraggingVolume = true
                        } else {
                            isDraggingVolume = false
                            playbackViewModel.setVolumeFromSlider(dragVolume / 100, glideThumb: false)
                        }
                    },
                    onValueChanged: { newValue in
                        glideClearTask?.cancel()
                        cancelledGlideId = playbackViewModel.volumeGlideEvent?.id ?? 0
                        activeGlide = nil
                        dragVolume = newValue
                        playbackViewModel.setVolumeFromSlider(newValue / 100, glideThumb: false)
                    },
                    onTrackClick: { target in
                        let next = max(0, min(100, target))
                        guard abs(next - clamped) > 0.2 else { return }
                        glideClearTask?.cancel()
                        cancelledGlideId = 0
                        dragVolume = next
                        playbackViewModel.setVolumeFromSlider(
                            next / 100,
                            glideThumb: true,
                            glideFrom: clamped / 100,
                        )
                    },
                )
                .frame(height: 18)
                Text(clamped / 100, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)
            }
        }
        .padding(.leading, 54)
        .padding(.trailing, 8)
        .padding(.bottom, 4)
        .help(refused ? Text("volume.device_controls_itself \(deviceName)") : Text("volume.title"))
        .onChange(of: playbackViewModel.volumeGlideEvent) { _, evt in
            guard let evt, evt.id != cancelledGlideId else { return }
            activeGlide = evt
            glideClearTask?.cancel()
            let waitMs = Int((evt.duration + 0.06) * 1000)
            glideClearTask = Task { @MainActor in
                do {
                    try await Task.sleep(for: .milliseconds(max(80, waitMs)))
                } catch {
                    return
                }
                if activeGlide?.id == evt.id {
                    activeGlide = nil
                }
            }
        }
        .onDisappear {
            glideClearTask?.cancel()
        }
    }
}
