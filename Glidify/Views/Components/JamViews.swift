//
//  JamViews.swift
//  Glidify
//
//  Spotify Jam UI built directly on Glidify's `SettingsCard`, `SettingsCapsuleButton`,
//  `GlidifyDialogCenter`, `ArtworkColorExtractor`, and `MotionTokens`.
//

import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

// MARK: - Playing On Jam Card

struct JamSpeakersSection: View {
    @Environment(JamService.self) private var jamService
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let accent = AccentColorState.shared.option.resolvedColor(for: colorScheme)
        let isDark = colorScheme == .dark
        let animKey = "\(jamService.currentSession?.sessionId ?? "none")|\(jamService.currentSession?.members.count ?? 0)|\(jamService.noticeMessage ?? "")|\(jamService.lastError ?? "")"

        SettingsCard(
            title: "jam.title",
            systemImage: "person.2",
        ) {
            if let notice = jamService.noticeMessage, !notice.isEmpty {
                VStack(spacing: 0) {
                    JamBannerRow(
                        systemImage: "checkmark.circle.fill",
                        iconColor: accent,
                        text: notice,
                    ) {
                        withAnimation(reduceMotion ? nil : MotionTokens.fadeFast) {
                            jamService.clearNotice()
                        }
                    }
                    SettingsRowDivider()
                }
                .transition(bannerTransition)
            }

            if let error = jamService.lastError, !error.isEmpty {
                VStack(spacing: 0) {
                    JamBannerRow(
                        systemImage: "exclamationmark.triangle.fill",
                        iconColor: .orange,
                        text: error,
                    ) {
                        withAnimation(reduceMotion ? nil : MotionTokens.fadeFast) {
                            jamService.clearError()
                        }
                    }
                    SettingsRowDivider()
                }
                .transition(bannerTransition)
            }

            if let session = jamService.currentSession {
                activeSessionContent(session, accent: accent, isDark: isDark)
                    .transition(sectionTransition)
            } else {
                idleContent
                    .transition(sectionTransition)
            }
        }
        .animation(reduceMotion ? nil : MotionTokens.panel, value: animKey)
    }

    private var bannerTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity.combined(with: .offset(y: -4)).combined(with: .scale(scale: 0.98, anchor: .top)),
                removal: .opacity.combined(with: .offset(y: -4)),
            )
    }

    private var sectionTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity.combined(with: .offset(y: 5)),
                removal: .opacity,
            )
    }

    @ViewBuilder
    private var idleContent: some View {
        HStack(spacing: 10) {
            SettingsCapsuleButton(
                "jam.action.start",
                systemImage: "person.2.fill",
                role: .primary,
                size: .regular,
            ) {
                Task { await jamService.startJam() }
            }
            .disabled(jamService.isMutating)

            SettingsCapsuleButton(
                "jam.action.join_by_link",
                systemImage: "link.badge.plus",
                role: .secondary,
                size: .regular,
            ) {
                withAnimation(reduceMotion ? nil : MotionTokens.panel) {
                    jamService.presentJoinSheet()
                }
            }
            .disabled(jamService.isMutating)

            if jamService.isMutating || jamService.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .padding(.leading, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
            Spacer()
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func activeSessionContent(_ session: JamSession, accent _: Color, isDark: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "person.2.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isDark ? Color.white.opacity(0.95) : Color.black.opacity(0.88))
                .frame(width: 34, height: 34)
                .background(
                    isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.10),
                    in: .rect(cornerRadius: 9, style: .continuous),
                )

            VStack(alignment: .leading, spacing: 2) {
                Text("jam.status.active_count \(session.members.count)")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                if let hostDevice = session.hostDeviceInfo?.deviceName, !hostDevice.isEmpty {
                    Text("jam.status.host_device \(hostDevice)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if jamService.isMutating {
                ProgressView()
                    .controlSize(.small)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }

            if session.canInvite, session.shareURLString != nil {
                SettingsCapsuleButton(
                    "jam.action.copy_link",
                    systemImage: "doc.on.doc",
                    role: .secondary,
                    size: .compact,
                ) {
                    withAnimation(reduceMotion ? nil : MotionTokens.fadeFast) {
                        jamService.copyInviteLink()
                    }
                }

                SettingsCapsuleButton(
                    verbatim: "",
                    systemImage: "qrcode",
                    role: .secondary,
                    size: .compact,
                ) {
                    withAnimation(reduceMotion ? nil : MotionTokens.panel) {
                        jamService.isQRSheetPresented = true
                    }
                }
                .help(String(localized: "jam.action.show_qr"))
                .accessibilityLabel(String(localized: "jam.action.show_qr"))
            }
        }
        .padding(.vertical, 10)

        ForEach(session.members) { member in
            SettingsRowDivider()
            JamMemberRow(
                member: member,
                isHost: member.id == session.sessionOwnerId,
                canKick: session.canRemoveParticipants && member.id != session.sessionOwnerId && !member.isCurrentUser,
                isBusy: jamService.isMutating,
            ) {
                Task { await jamService.kickMember(member) }
            }
            .padding(.vertical, 8)
            .transition(
                reduceMotion
                    ? .opacity
                    : .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 6)),
                        removal: .opacity.combined(with: .offset(x: -8)),
                    ),
            )
        }

        if session.canManageParticipantSettings {
            SettingsRowDivider()
            SettingsToggleRow(
                title: "jam.control.guests_change_playback",
                subtitle: "jam.control.guests_change_playback_hint",
                isOn: Binding(
                    get: { !session.queueOnlyMode },
                    set: { allowControl in
                        withAnimation(reduceMotion ? nil : MotionTokens.pill) {
                            jamService.setQueueOnlyMode(!allowControl)
                        }
                    },
                ),
            )
        }

        SettingsRowDivider()

        HStack(spacing: 10) {
            SettingsCapsuleButton(
                "jam.action.join_another",
                systemImage: "link",
                role: .secondary,
                size: .compact,
            ) {
                withAnimation(reduceMotion ? nil : MotionTokens.panel) {
                    jamService.presentJoinSheet()
                }
            }
            .disabled(jamService.isMutating)

            Spacer()

            if session.isSessionOwner {
                SettingsCapsuleButton(
                    "jam.action.end",
                    role: .destructive,
                    size: .compact,
                ) {
                    GlidifyDialogCenter.shared.presentConfirm(
                        title: String(localized: "jam.end_confirm.title"),
                        message: String(localized: "jam.end_confirm.message"),
                        actionTitle: String(localized: "jam.action.end"),
                        cancelTitle: String(localized: "action.cancel"),
                        isDestructive: true,
                        onConfirm: {
                            Task { await jamService.endJam() }
                        },
                    )
                }
                .disabled(jamService.isMutating)
            } else {
                SettingsCapsuleButton(
                    "jam.action.leave",
                    role: .destructive,
                    size: .compact,
                ) {
                    Task { await jamService.leaveJam() }
                }
                .disabled(jamService.isMutating)
            }
        }
        .padding(.vertical, 9)
    }
}

private struct JamBannerRow: View {
    let systemImage: String
    let iconColor: Color
    let text: String
    let onDismiss: () -> Void

    @State private var isHoveringDismiss = false

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(iconColor)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary.opacity(0.9))
                .lineLimit(2)
            Spacer(minLength: 6)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.primary.opacity(isHoveringDismiss ? 0.92 : 0.5))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.primary.opacity(isHoveringDismiss ? 0.12 : 0.05)))
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { isHoveringDismiss = $0 }
            .animation(MotionTokens.hover, value: isHoveringDismiss)
        }
        .padding(.vertical, 9)
    }
}

private struct JamMemberRow: View {
    let member: JamSessionMember
    let isHost: Bool
    let canKick: Bool
    let isBusy: Bool
    let onKick: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 11) {
            JamAvatarView(urlString: member.imageURL, name: member.effectiveName, size: 30)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(member.effectiveName)
                        .font(.system(size: 13, weight: member.isCurrentUser ? .semibold : .medium))
                        .lineLimit(1)
                    if isHost {
                        Text("jam.role.host")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.84))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(isDark ? 0.12 : 0.08), in: Capsule())
                    }
                    if member.isCurrentUser {
                        Text("jam.role.you")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(roleSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if canKick {
                SettingsCapsuleButton(
                    verbatim: "",
                    systemImage: "person.badge.minus",
                    role: .destructive,
                    size: .compact,
                    action: onKick,
                )
                .disabled(isBusy)
                .help(String(localized: "jam.action.kick"))
            }
        }
    }

    private var roleSubtitle: LocalizedStringKey {
        if member.isListening && member.isControlling {
            "jam.member.listening_and_controlling"
        } else if member.isListening {
            "jam.member.listening"
        } else {
            "jam.member.controlling"
        }
    }
}

// MARK: - Floating Liquid Glass Join Overlay

struct JamJoinOverlayView: View {
    let jamService: JamService
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var input = ""
    @State private var appeared = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let pending = jamService.pendingInvite

        ZStack {
            Color.black.opacity(appeared ? (isDark ? 0.42 : 0.24) : 0)
                .contentShape(.rect)
                .onTapGesture { dismiss() }

            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 11) {
                    Image(systemName: "person.2.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.9))
                        .frame(width: 32, height: 32)
                        .background(Color.primary.opacity(isDark ? 0.12 : 0.08), in: Circle())
                    Text("jam.join.title")
                        .font(.system(size: 17, weight: .semibold))
                    Spacer()
                    JamOverlayCloseButton { dismiss() }
                }

                Text("jam.join.subtitle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    TextField(String(localized: "jam.join.placeholder"), text: $input)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(isDark ? 0.075 : 0.05))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(isDark ? 0.13 : 0.10), lineWidth: 0.75),
                                ),
                        )
                        .focused($fieldFocused)
                        .onSubmit {
                            Task { await jamService.inspectInvite(from: input) }
                        }

                    SettingsCapsuleButton("jam.action.paste", role: .secondary, size: .regular) {
                        if let pasted = NSPasteboard.general.string(forType: .string) {
                            input = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task { await jamService.inspectInvite(from: input) }
                        }
                    }

                    let canCheck = !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pending?.isLoadingPreview != true
                    SettingsCapsuleButton("jam.action.check", role: .primary, size: .regular) {
                        Task { await jamService.inspectInvite(from: input) }
                    }
                    .disabled(!canCheck)
                    .animation(reduceMotion ? nil : MotionTokens.fade, value: canCheck)
                }

                if pending?.isLoadingPreview == true {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("jam.join.loading")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                    .transition(.opacity.combined(with: .offset(y: 4)))
                }

                if let error = pending?.errorMessage, !error.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.primary.opacity(isDark ? 0.06 : 0.04))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(isDark ? 0.10 : 0.08), lineWidth: 0.75),
                            ),
                    )
                    .transition(.opacity.combined(with: .offset(y: 4)))
                }

                if let preview = pending?.preview {
                    previewCard(preview, needsLeave: pending?.needsLeaveConfirmation == true, isDark: isDark)
                        .transition(.opacity.combined(with: .scale(scale: 0.97)).combined(with: .offset(y: 6)))
                }
            }
            .padding(22)
            .frame(width: 472)
            .glidifyGlassSurface(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(isDark ? 0.42 : 0.18), radius: 30, y: 14)
            .scaleEffect(reduceMotion || appeared ? 1.0 : 0.94)
            .opacity(appeared ? 1.0 : 0)
            .animation(reduceMotion ? nil : MotionTokens.panel, value: pending?.preview != nil)
            .animation(reduceMotion ? nil : MotionTokens.fadeFast, value: pending?.errorMessage)
            .animation(reduceMotion ? nil : MotionTokens.fadeFast, value: pending?.isLoadingPreview)
            .onExitCommand { dismiss() }
        }
        .onAppear {
            if let prefill = jamService.pendingInvite?.rawInput, !prefill.isEmpty {
                input = prefill
            }
            if reduceMotion {
                appeared = true
            } else {
                withAnimation(MotionTokens.panel) {
                    appeared = true
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                fieldFocused = true
            }
        }
    }

    private func dismiss() {
        if reduceMotion {
            jamService.dismissJoinSheet()
            return
        }
        withAnimation(MotionTokens.fadeFast) {
            appeared = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + MotionTokens.fadeFastDuration) {
            jamService.dismissJoinSheet()
        }
    }

    @ViewBuilder
    private func previewCard(_ preview: JamSessionPreview, needsLeave: Bool, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                JamAvatarView(urlString: preview.ownerImageURL, name: preview.ownerName.isEmpty ? "J" : preview.ownerName, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(preview.ownerName.isEmpty ? String(localized: "jam.title") : preview.ownerName)
                        .font(.system(size: 14, weight: .semibold))
                    Text("jam.status.active_count \(preview.memberCount)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if let dev = preview.hostDeviceName, !dev.isEmpty {
                        Text("jam.status.host_device \(dev)")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
            }

            if needsLeave {
                Text("jam.join.replace_warning")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 10) {
                SettingsCapsuleButton("jam.action.join_listen", systemImage: "headphones", role: .primary, size: .regular) {
                    Task { await jamService.joinPendingInvite(listening: true, replaceCurrent: needsLeave) }
                }
                .disabled(jamService.isMutating)

                SettingsCapsuleButton("jam.action.join_control_only", systemImage: "list.bullet", role: .secondary, size: .regular) {
                    Task { await jamService.joinPendingInvite(listening: false, replaceCurrent: needsLeave) }
                }
                .disabled(jamService.isMutating)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(isDark ? 0.06 : 0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(isDark ? 0.11 : 0.08), lineWidth: 0.75),
                ),
        )
    }
}

// MARK: - Artwork-Tinted Liquid Glass QR Overlay

struct JamQROverlayView: View {
    let jamService: JamService
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var appeared = false
    @State private var palette: [Color] = ArtworkColorExtractor.defaultPalette
    @State private var copiedFeedback = false

    private var trackArtworkURL: URL? {
        playbackViewModel.currentTrack?.images.mediumURL
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let c0 = palette.indices.contains(0) ? palette[0] : ArtworkColorExtractor.defaultPalette[0]
        let c1 = palette.indices.contains(1) ? palette[1] : ArtworkColorExtractor.defaultPalette[1]
        let c2 = palette.indices.contains(2) ? palette[2] : ArtworkColorExtractor.defaultPalette[2]
        let c3 = palette.indices.contains(3) ? palette[3] : ArtworkColorExtractor.defaultPalette[3]

        ZStack {
            Color.black.opacity(appeared ? (isDark ? 0.44 : 0.24) : 0)
                .contentShape(.rect)
                .onTapGesture { dismiss() }

            VStack(spacing: 18) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("jam.qr.title")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                        if let track = playbackViewModel.currentTrack {
                            Text("\(track.name) · \(track.artistName)")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.white.opacity(0.76))
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    JamOverlayCloseButton(forceLightInk: true) { dismiss() }
                }

                if let shareURL = jamService.activeShortQRURL ?? jamService.currentSession?.shareURLString {
                    JamQRCodeView(text: shareURL)
                        .frame(width: 224, height: 224)
                        .padding(8)

                    Text("jam.qr.hint")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.82))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 256)

                    SettingsCapsuleButton(
                        copiedFeedback ? "jam.notice.link_copied" : "jam.action.copy_link",
                        systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                        role: .primary,
                        size: .regular,
                    ) {
                        jamService.copyInviteLink()
                        withAnimation(reduceMotion ? nil : MotionTokens.pill) {
                            copiedFeedback = true
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            withAnimation(reduceMotion ? nil : MotionTokens.fadeFast) {
                                copiedFeedback = false
                            }
                        }
                    }
                    .environment(\.colorScheme, .dark)
                } else {
                    Text("jam.error.not_found")
                        .foregroundStyle(.white.opacity(0.82))
                }
            }
            .padding(24)
            .frame(width: 326)
            .background {
                // Translucent Liquid Glass base with soft artwork-tinted wash (matching Now Playing bar style).
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color.black.opacity(0.46))
                    .overlay {
                        LinearGradient(
                            colors: [c0.opacity(0.55), c1.opacity(0.32), c3.opacity(0.62)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing,
                        )
                    }
                    .overlay {
                        RadialGradient(
                            colors: [c2.opacity(0.42), .clear],
                            center: .topTrailing,
                            startRadius: 10,
                            endRadius: 240,
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .animation(.easeInOut(duration: 0.55), value: trackArtworkURL)
            }
            .glidifyGlassSurface(
                in: RoundedRectangle(cornerRadius: 26, style: .continuous),
                tint: c0.opacity(0.24),
            )
            .overlay(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75),
            )
            .shadow(color: .black.opacity(0.42), radius: 32, y: 14)
            .scaleEffect(reduceMotion || appeared ? 1.0 : 0.92)
            .opacity(appeared ? 1.0 : 0)
            .onExitCommand { dismiss() }
        }
        .task(id: trackArtworkURL) {
            await loadTrackPalette()
        }
        .task(id: jamService.currentSession?.joinSessionToken) {
            _ = await jamService.resolveShortShareURL(forQR: true)
        }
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

    private func loadTrackPalette() async {
        guard let url = trackArtworkURL else {
            palette = ArtworkColorExtractor.defaultPalette
            return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let extracted = await Task.detached(priority: .userInitiated) {
                ArtworkColorExtractor.extractPalette(from: data)
            }.value
            if !Task.isCancelled {
                withAnimation(.easeInOut(duration: 0.55)) {
                    palette = extracted
                }
            }
        } catch {
            if !Task.isCancelled {
                palette = ArtworkColorExtractor.defaultPalette
            }
        }
    }

    private func dismiss() {
        if reduceMotion {
            jamService.isQRSheetPresented = false
            return
        }
        withAnimation(MotionTokens.fadeFast) {
            appeared = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + MotionTokens.fadeFastDuration) {
            jamService.isQRSheetPresented = false
        }
    }
}

struct JamQRCodeView: View {
    let text: String

    var body: some View {
        if let image = Self.renderQR(text) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "qrcode")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
        }
    }

    private static func renderQR(_ text: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        // Render white modules directly on transparent background so no harsh white box appears.
        let invert = CIFilter.colorInvert()
        invert.inputImage = output
        guard let inverted = invert.outputImage else { return nil }
        let mask = CIFilter.maskToAlpha()
        mask.inputImage = inverted
        guard let masked = mask.outputImage else { return nil }
        let scaled = masked.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

// MARK: - Helpers

private struct JamOverlayCloseButton: View {
    var forceLightInk = false
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(
                    forceLightInk
                        ? Color.white.opacity(isHovering ? 1.0 : 0.78)
                        : Color.primary.opacity(isHovering ? 0.96 : 0.62),
                )
                .frame(width: 26, height: 26)
                .background(
                    Circle().fill(
                        forceLightInk
                            ? Color.white.opacity(isHovering ? 0.24 : 0.14)
                            : Color.primary.opacity(isHovering ? 0.14 : 0.07),
                    ),
                )
                .contentShape(.circle)
                .scaleEffect(isHovering ? 1.06 : 1.0)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovering = $0 }
        .animation(MotionTokens.press, value: isHovering)
    }
}

private struct JamAvatarView: View {
    let urlString: String
    let name: String
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let url = URL(string: urlString), !urlString.isEmpty {
            AsyncImage(url: url) { phase in
                if let img = phase.image {
                    img.resizable().scaledToFill()
                } else {
                    initials
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
        } else {
            initials
        }
    }

    private var initials: some View {
        let isDark = colorScheme == .dark
        let letter = String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
        return Circle()
            .fill(Color.primary.opacity(isDark ? 0.14 : 0.09))
            .frame(width: size, height: size)
            .overlay(
                Text(letter.isEmpty ? "?" : letter)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.84)),
            )
    }
}
