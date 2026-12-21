//
//  SpeakersView.swift
//  Spotifly
//
//  View for selecting the Spotify Connect device that plays
//

import SwiftUI

struct SpeakersView: View {
    @Environment(PlayerModel.self) private var player
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.openSettings) private var openSettings
    @AppStorage(SoloistEngine.setUpKey) private var soloistIsSetUp = false

    var body: some View {
        let deviceAnimationKey = player.devices.map { "\($0.id)-\($0.isActive)" }
        Form {
            Section {
                if player.devices.isEmpty {
                    ContentUnavailableView {
                        Label("speakers.empty", systemImage: "hifispeaker.slash")
                    } description: {
                        Text("speakers.empty_hint")
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else {
                    let thisMacId = player.thisMacDeviceId
                    ForEach(player.devices) { device in
                        SpeakerRow(device: device, isThisMac: device.id == thisMacId)
                            .transition(
                                .asymmetric(
                                    insertion: .opacity
                                        .combined(with: .move(edge: .top))
                                        .combined(with: .scale(scale: 0.96, anchor: .top)),
                                    removal: .opacity
                                        .combined(with: .scale(scale: 0.96)),
                                ),
                            )
                    }
                }

                // Soloist is what this Mac plays with, so without it this Mac is absent from
                // the list above: the session's own device registers hidden. That absence is
                // the indicator; this row is the way to Settings, where it is set up.
                if !soloistIsSetUp {
                    Button {
                        openSettings()
                    } label: {
                        HStack {
                            Image(systemName: "laptopcomputer.slash")
                                .foregroundStyle(.secondary)
                            Text("speakers.set_up_soloist")
                            Spacer()
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("speakers.spotify_connect")
            } footer: {
                Text("speakers.spotify_connect_hint")
            }

            if soloistIsSetUp {
                OutputSection()
            }

            ConnectionSection {
                // Reconnecting re-registers our device, which changes the cluster
                // and pushes a fresh device list back on its own.
                await playbackViewModel.forceReinitialize()
            }
        }
        .formStyle(.grouped)
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: deviceAnimationKey)
        .scrollContentBackground(.hidden)
        .scrollEdgeEffectStyle(.hard, for: .top)
        .playerBarClearance()
    }
}

/// Where Soloist plays on this Mac: the system output, or a device of its own while the rest
/// of the Mac stays on the system output. A choice restarts Soloist (`chooseOutput`).
private struct OutputSection: View {
    private let engine = SoloistEngine.shared
    private let outputs = AudioOutputs.shared

    var body: some View {
        Section {
            Picker(
                "speakers.output",
                selection: Binding(
                    get: { engine.outputDevice },
                    set: { uid in Task { await engine.chooseOutput(uid) } },
                ),
            ) {
                Group {
                    if let system = outputs.systemOutputName {
                        Text("speakers.output.system \(system)")
                    } else {
                        Text("speakers.output.system_unnamed")
                    }
                }
                .tag(String?.none)
                Divider()
                ForEach(outputs.devices) { device in
                    Text(verbatim: device.name).tag(String?.some(device.uid))
                }
            }
        } header: {
            Text("speakers.output_on_this_mac")
        } footer: {
            Text("speakers.output_hint")
        }
    }
}

/// A Connect device: its symbol on a tile, accent while it plays, its name over its type, and a
/// tick. A click moves playback to it. The active one has its volume under it.
struct SpeakerRow: View {
    let device: Device
    let isThisMac: Bool
    @Environment(DeviceService.self) private var deviceService
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.colorScheme) private var colorScheme

    @State private var isTransferring = false
    @State private var isHovering = false

    /// "This Mac" for this Mac, the device's type otherwise.
    private var typeName: String {
        isThisMac
            ? String(localized: "device_type.this_mac")
            : deviceService.deviceTypeName(for: device.type)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                guard !device.isActive, !isTransferring else { return }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    isTransferring = true
                }
                Task {
                    _ = await deviceService.transferPlayback(to: device)
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        isTransferring = false
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    let isDark = colorScheme == .dark
                    Image(systemName: deviceService.deviceIcon(for: device.type))
                        .font(.system(size: 15, weight: device.isActive ? .semibold : .medium))
                        .foregroundStyle(
                            device.isActive
                                ? (isDark ? Color.white.opacity(0.98) : Color.black.opacity(0.92))
                                : Color.primary.opacity(0.76),
                        )
                        .frame(width: 28, height: 28)
                        .background(
                            device.isActive
                                ? (isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.14))
                                : Color.primary.opacity(isDark ? 0.08 : 0.06),
                            in: .rect(cornerRadius: 7),
                        )
                        .scaleEffect(device.isActive ? 1.04 : (isHovering ? 1.05 : 1.0))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.name)
                            .fontWeight(device.isActive ? .semibold : .regular)
                        Group {
                            if device.isActive {
                                Text("speakers.type_active \(typeName)")
                            } else {
                                Text(verbatim: typeName)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(device.isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    }

                    Spacer()

                    if isTransferring && !device.isActive {
                        ProgressView()
                            .controlSize(.small)
                            .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    } else if device.isActive {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                            .transition(.opacity.combined(with: .scale(scale: 0.72)))
                    }
                }
                .padding(.vertical, 2)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .disabled(device.isRestricted)
            .opacity(device.isRestricted ? 0.5 : 1.0)
            .animation(.spring(response: 0.32, dampingFraction: 0.84), value: device.isActive)
            .animation(.spring(response: 0.22, dampingFraction: 0.76), value: isHovering)

            if device.isActive {
                volume
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .top)).combined(with: .scale(scale: 0.97, anchor: .top)),
                        removal: .opacity,
                    ))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: device.isActive)
        .onChange(of: device.isActive) { _, active in
            if active {
                withAnimation(.easeOut(duration: 0.2)) {
                    isTransferring = false
                }
            }
        }
    }

    /// The active device's volume: `PlaybackViewModel.sliderVolume`, greyed where the device
    /// controls its own.
    private var volume: some View {
        let percent = playbackViewModel.sliderVolume
        return Slider(
            value: Binding(
                get: { percent },
                set: { playbackViewModel.setVolumeFromSlider($0) },
            ),
            in: 0 ... 1,
        ) {
            Text("volume.title")
        } minimumValueLabel: {
            // Both labels are one type, so the symbol goes in a `Text` too.
            Text(Image(systemName: "speaker.wave.2.fill"))
                .font(.caption)
                .foregroundStyle(.secondary)
        } maximumValueLabel: {
            Text(percent, format: .percent.precision(.fractionLength(0)))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .labelsHidden()
        .controlSize(.small)
        .padding(.leading, 40)
        .disabled(playbackViewModel.sliderRefused)
        .help(playbackViewModel.sliderRefused ? Text("volume.device_controls_itself \(device.name)") : Text("volume.title"))
    }
}
