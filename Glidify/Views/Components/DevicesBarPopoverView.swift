//
//  DevicesBarPopoverView.swift
//  Glidify
//
//  Compact Liquid Glass Spotify Connect device picker presented above the Now Playing bar.
//

import SwiftUI

struct DevicesBarPopoverView: View {
    let player: PlayerModel
    let deviceService: DeviceService
    let jamService: JamService
    let onOpenFullPage: () -> Void
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void
    let onPreferredHeightChanged: (CGFloat) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(SoloistEngine.setUpKey) private var soloistIsSetUp = false
    @State private var transferringDeviceId: String?
    @State private var isHoveringJamRow = false
    @State private var jamCopied = false

    static let panelWidth: CGFloat = 292
    static let maxListHeight: CGFloat = 300
    private static let rowHeight: CGFloat = 46
    private static let rowGap: CGFloat = 4
    private static let headerHeight: CGFloat = 48
    private static let emptyBodyHeight: CGFloat = 104
    private static let soloistRowHeight: CGFloat = 44
    private static let jamRowHeight: CGFloat = 52
    private static let bottomPadding: CGFloat = 14

    static func preferredHeight(deviceCount: Int, soloistIsSetUp: Bool, hasJamStrip: Bool = true) -> CGFloat {
        let bodyH: CGFloat
        if deviceCount == 0 {
            bodyH = emptyBodyHeight
        } else {
            let rawRowsH = CGFloat(deviceCount) * rowHeight + CGFloat(max(0, deviceCount - 1)) * rowGap
            bodyH = min(maxListHeight, rawRowsH)
        }
        let soloistH: CGFloat = soloistIsSetUp ? 0 : soloistRowHeight
        let jamH: CGFloat = hasJamStrip ? jamRowHeight : 0
        return headerHeight + bodyH + soloistH + jamH + bottomPadding
    }

    var body: some View {
        let accent = AccentColorState.shared.option.resolvedColor(for: colorScheme)
        let activeFG = AccentColorState.shared.option.contrastingForeground(for: colorScheme)
        let thisMacId = player.thisMacDeviceId
        let rawRowsH = CGFloat(player.devices.count) * Self.rowHeight
            + CGFloat(max(0, player.devices.count - 1)) * Self.rowGap
        let needsScroll = rawRowsH > Self.maxListHeight
        let deviceIds = player.devices.map(\.id)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "hifispeaker.2")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.86))
                Text("speakers.spotify_connect")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                PopoverHeaderIconButton(systemImage: "slider.horizontal.3", tooltip: String(localized: "playing_on.title")) {
                    onOpenFullPage()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .frame(height: Self.headerHeight)

            Group {
                if player.devices.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "hifispeaker.slash")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(.secondary)
                        Text("speakers.empty")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.9))
                        Text("speakers.empty_hint")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.emptyBodyHeight)
                    .padding(.horizontal, 16)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else if needsScroll {
                    ScrollView(.vertical, showsIndicators: true) {
                        deviceRowsStack(thisMacId: thisMacId, accent: accent, activeFG: activeFG)
                    }
                    .frame(height: Self.maxListHeight)
                    .transition(.opacity)
                } else {
                    deviceRowsStack(thisMacId: thisMacId, accent: accent, activeFG: activeFG)
                        .frame(height: rawRowsH, alignment: .top)
                        .transition(.opacity)
                }
            }
            .animation(MotionTokens.panel, value: deviceIds)

            if !soloistIsSetUp {
                Button {
                    onOpenSettings()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "laptopcomputer.slash")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("speakers.set_up_soloist")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.84))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)),
                    )
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .frame(height: Self.soloistRowHeight)
            }

            jamStrip
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .frame(height: Self.jamRowHeight)
        }
        .padding(.bottom, Self.bottomPadding)
        .frame(width: Self.panelWidth, alignment: .topLeading)
        .onChange(of: player.devices.count) { _, count in
            onPreferredHeightChanged(Self.preferredHeight(deviceCount: count, soloistIsSetUp: soloistIsSetUp))
        }
        .onChange(of: soloistIsSetUp) { _, isSetUp in
            onPreferredHeightChanged(Self.preferredHeight(deviceCount: player.devices.count, soloistIsSetUp: isSetUp))
        }
    }

    @ViewBuilder
    private var jamStrip: some View {
        let accent = AccentColorState.shared.option.resolvedColor(for: colorScheme)
        let isDark = colorScheme == .dark
        Group {
            if let session = jamService.currentSession {
                HStack(spacing: 8) {
                    Button {
                        onOpenFullPage()
                    } label: {
                        HStack(spacing: 7) {
                            // Mini stacked participant avatars (up to 3); add subtle separator ring only when overlapping.
                            let overlap = session.members.count > 1
                            HStack(spacing: -6) {
                                ForEach(Array(session.members.prefix(3))) { member in
                                    JamMiniAvatar(urlString: member.imageURL, name: member.effectiveName, isDark: isDark, showRing: overlap)
                                }
                            }
                            Text("jam.status.active_count \(session.members.count)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .contentTransition(.numericText())
                            Spacer(minLength: 4)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)

                    if session.canInvite, session.shareURLString != nil {
                        JamPopoverCopyButton(
                            copied: jamCopied,
                            accent: accent,
                            isDark: isDark,
                            reduceMotion: reduceMotion,
                        ) {
                            jamService.copyInviteLink()
                            withAnimation(reduceMotion ? nil : MotionTokens.pill) {
                                jamCopied = true
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                withAnimation(reduceMotion ? nil : MotionTokens.fadeFast) {
                                    jamCopied = false
                                }
                            }
                        }
                    }

                    Button {
                        onOpenFullPage()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(isHoveringJamRow ? 0.80 : 0.34))
                            .offset(x: !reduceMotion && isHoveringJamRow ? 1.5 : 0)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .frame(height: 40)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(accent.opacity(isDark ? (isHoveringJamRow ? 0.20 : 0.13) : (isHoveringJamRow ? 0.15 : 0.09))),
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture {
                    onOpenFullPage()
                }
                .scaleEffect(!reduceMotion && isHoveringJamRow ? 1.01 : 1.0)
                .onHover { isHoveringJamRow = $0 }
                .animation(reduceMotion ? nil : MotionTokens.hover, value: isHoveringJamRow)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else {
                HStack(spacing: 8) {
                    DevicePopoverJamButton(
                        title: String(localized: "jam.action.start"),
                        systemImage: "person.2.fill",
                        emphasized: true,
                        isEnabled: !jamService.isMutating,
                    ) {
                        onDismiss()
                        Task { @MainActor in
                            await jamService.startJam()
                            onOpenFullPage()
                        }
                    }

                    DevicePopoverJamButton(
                        title: String(localized: "jam.action.join_short"),
                        systemImage: "link",
                        emphasized: false,
                        isEnabled: !jamService.isMutating,
                    ) {
                        onDismiss()
                        jamService.presentJoinSheet()
                    }
                }
                .frame(maxWidth: .infinity)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(reduceMotion ? nil : MotionTokens.panel, value: jamService.currentSession?.sessionId)
    }

    private func deviceRowsStack(thisMacId: String?, accent: Color, activeFG: Color) -> some View {
        VStack(spacing: Self.rowGap) {
            ForEach(player.devices) { device in
                DevicePopoverRow(
                    device: device,
                    isThisMac: device.id == thisMacId,
                    isTransferring: transferringDeviceId == device.id,
                    iconName: deviceService.deviceIcon(for: device.type),
                    typeName: device.id == thisMacId
                        ? String(localized: "device_type.this_mac")
                        : deviceService.deviceTypeName(for: device.type),
                    accent: accent,
                    activeForeground: activeFG,
                    height: Self.rowHeight,
                ) {
                    switchTo(device)
                }
                .transition(
                    .asymmetric(
                        insertion: .opacity
                            .combined(with: .move(edge: .top))
                            .combined(with: .scale(scale: 0.94, anchor: .top)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.94, anchor: .center)),
                    ),
                )
            }
        }
        .padding(.horizontal, 10)
    }

    private func switchTo(_ device: Device) {
        let wasLocal = PlaybackViewModel.shared.isPlayingLocal
        if wasLocal {
            PlaybackViewModel.shared.stopLocalAndSwitchToSpotify()
        }
        guard (!device.isActive || wasLocal), !device.isRestricted, transferringDeviceId == nil else {
            if device.isActive && !wasLocal { onDismiss() }
            return
        }
        withAnimation(MotionTokens.hover) {
            transferringDeviceId = device.id
        }
        Task { @MainActor in
            let ok = await deviceService.transferPlayback(to: device)
            withAnimation(MotionTokens.fadeFast) {
                if transferringDeviceId == device.id {
                    transferringDeviceId = nil
                }
            }
            if ok {
                try? await Task.sleep(for: .milliseconds(160))
                onDismiss()
            }
        }
    }
}

private struct DevicePopoverRow: View {
    let device: Device
    let isThisMac: Bool
    let isTransferring: Bool
    let iconName: String
    let typeName: String
    let accent: Color
    let activeForeground: Color
    let height: CGFloat
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                let isDark = colorScheme == .dark
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            device.isActive
                                ? (isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.14))
                                : Color.primary.opacity(isDark ? 0.08 : 0.06),
                        )
                        .frame(width: 30, height: 30)
                    Image(systemName: iconName)
                        .font(.system(size: 13.5, weight: device.isActive ? .semibold : .medium))
                        .foregroundStyle(
                            device.isActive
                                ? (isDark ? Color.white.opacity(0.98) : Color.black.opacity(0.92))
                                : .primary.opacity(0.76),
                        )
                }
                .scaleEffect(isHovering && !device.isRestricted ? 1.04 : 1.0)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(device.name)
                            .font(.system(size: 12.5, weight: device.isActive ? .semibold : .medium))
                            .foregroundStyle(.primary.opacity(device.isRestricted ? 0.50 : (device.isActive ? 1.0 : 0.92)))
                            .lineLimit(1)
                        if device.isPrivateSession {
                            Image(systemName: "eye.slash.fill")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Color.indigo.opacity(0.9))
                                .help(Text("speakers.private_session_badge"))
                                .accessibilityLabel(Text("speakers.private_session_badge"))
                        }
                    }
                    if device.isActive {
                        Text("speakers.type_active \(typeName)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                    } else {
                        Text(verbatim: typeName)
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                if isTransferring && !device.isActive {
                    ProgressView()
                        .controlSize(.small)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                } else if device.isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(accent)
                        .transition(.opacity.combined(with: .scale(scale: 0.72)))
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                // Concentric with outer 22pt glass card minus 10pt horizontal padding.
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        device.isActive
                            ? accent.opacity(colorScheme == .dark ? (isHovering ? 0.19 : 0.14) : (isHovering ? 0.14 : 0.10))
                            : Color.primary.opacity(isHovering && !device.isRestricted ? (colorScheme == .dark ? 0.085 : 0.06) : 0),
                    ),
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(device.isRestricted)
        .onHover { isHovering = $0 }
        .animation(MotionTokens.hover, value: isHovering)
        .animation(MotionTokens.pill, value: device.isActive)
    }
}

private struct DevicePopoverJamButton: View {
    let title: String
    let systemImage: String
    let emphasized: Bool
    let isEnabled: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        let isDark = colorScheme == .dark
        let ink: Color = isDark ? .white : .black
        let fillOpacity: Double = emphasized
            ? (!isEnabled ? 0.05 : (isHovering ? (isDark ? 0.26 : 0.16) : (isDark ? 0.19 : 0.11)))
            : (isHovering ? (isDark ? 0.16 : 0.09) : (isDark ? 0.09 : 0.05))
        let strokeOpacity: Double = emphasized
            ? (!isEnabled ? 0.08 : (isHovering ? (isDark ? 0.34 : 0.20) : (isDark ? 0.24 : 0.14)))
            : (isHovering ? (isDark ? 0.22 : 0.14) : (isDark ? 0.12 : 0.08))
        let fgOpacity: Double = !isEnabled ? 0.34 : (isHovering ? 1.0 : (emphasized ? 0.96 : 0.84))

        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(ink.opacity(fgOpacity))
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background {
                Capsule()
                    .fill(ink.opacity(fillOpacity))
                    .overlay(Capsule().strokeBorder(ink.opacity(strokeOpacity), lineWidth: 0.75))
            }
            .liquidGlassInteractiveOverlay(enabled: emphasized && isEnabled)
            .contentShape(.capsule)
            .scaleEffect(!reduceMotion && isHovering && isEnabled ? 1.025 : 1.0)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : MotionTokens.hover, value: isHovering)
    }
}

private struct JamPopoverCopyButton: View {
    let copied: Bool
    let accent: Color
    let isDark: Bool
    let reduceMotion: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(copied ? accent : Color.primary.opacity(isHovering ? 1.0 : 0.78))
                .frame(width: 24, height: 24)
                .background(
                    Circle().fill(Color.primary.opacity(isHovering ? (isDark ? 0.16 : 0.12) : (isDark ? 0.09 : 0.06))),
                )
                .scaleEffect(!reduceMotion && isHovering ? 1.08 : 1.0)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : MotionTokens.press, value: isHovering)
        .help(String(localized: "jam.action.copy_link"))
    }
}

private struct JamMiniAvatar: View {
    let urlString: String
    let name: String
    let isDark: Bool
    var showRing: Bool = false

    var body: some View {
        Group {
            if let url = URL(string: urlString), !urlString.isEmpty {
                AsyncImage(url: url) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        initials
                    }
                }
            } else {
                initials
            }
        }
        .frame(width: 18, height: 18)
        .clipShape(Circle())
        .overlay {
            if showRing {
                Circle()
                    .strokeBorder(isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.14), lineWidth: 0.9)
            }
        }
    }

    private var initials: some View {
        let letter = String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
        return Circle()
            .fill(Color.primary.opacity(isDark ? 0.22 : 0.14))
            .overlay(
                Text(letter.isEmpty ? "?" : letter)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.primary),
            )
    }
}

private struct PopoverHeaderIconButton: View {
    let systemImage: String
    let tooltip: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary.opacity(isHovering ? 0.96 : 0.62))
                .frame(width: 24, height: 24)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(isHovering ? (colorScheme == .dark ? 0.12 : 0.08) : 0)),
                )
                .scaleEffect(isHovering ? 1.06 : 1.0)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .onHover { isHovering = $0 }
        .animation(MotionTokens.press, value: isHovering)
    }
}
