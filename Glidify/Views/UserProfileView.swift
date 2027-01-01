//
//  UserProfileView.swift
//  Glidify
//
//  Redesigned user profile view with avatar-derived color gradient,
//  SettingsCard layout, and Liquid Glass capsule actions.
//

import AppKit
import SwiftUI

/// The account screen — and the way out of the app.
///
/// **The profile is optional, and logout does not wait for it.** Nothing here may depend
/// on a network request having succeeded so a revoked grant can always be cleared via Logout.
struct UserProfileView: View {
    let userProfile: UserProfile?
    let onLogout: () -> Void

    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var avatarPalette: [Color]?
    @State private var didCopyID = false
    @State private var copyResetTask: Task<Void, Never>?

    private let paletteMemory = DetailHeaderPaletteMemory.shared

    /// Spotify's own account page, where subscription, payment and privacy are managed.
    private static let accountURL = URL(string: "https://www.spotify.com/account/overview/")!

    static func fallbackPalette(for colorScheme: ColorScheme) -> [Color] {
        let base = AccentColorState.shared.option.resolvedColor(for: colorScheme)
        let neutral = colorScheme == .dark
            ? Color(red: 0.14, green: 0.15, blue: 0.19)
            : Color(red: 0.78, green: 0.80, blue: 0.86)
        return [
            base.opacity(colorScheme == .dark ? 0.68 : 0.42),
            neutral,
            base.opacity(colorScheme == .dark ? 0.40 : 0.28),
            colorScheme == .dark ? Color(red: 0.08, green: 0.09, blue: 0.12) : Color(red: 0.88, green: 0.89, blue: 0.93),
        ]
    }

    private var resolvedPalette: [Color] {
        if let url = userProfile?.imageURL,
           let cached = paletteMemory.cachedPalette(for: url)
        {
            return cached
        }
        return avatarPalette ?? Self.fallbackPalette(for: colorScheme)
    }

    var body: some View {
        let s = UIScaleState.shared.scale
        let palette = resolvedPalette
        let isDark = colorScheme == .dark
        let ringColors = [
            ArtworkColorExtractor.luminousVariant(of: palette.indices.contains(0) ? palette[0] : .white).opacity(isDark ? 0.85 : 0.70),
            ArtworkColorExtractor.luminousVariant(of: palette.indices.contains(1) ? palette[1] : .secondary).opacity(isDark ? 0.65 : 0.55),
            Color.white.opacity(isDark ? 0.35 : 0.60),
        ]
        let glowColor = ArtworkColorExtractor.luminousVariant(of: palette.indices.contains(0) ? palette[0] : .accentColor)

        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 24 * s) {
                // Hero header: avatar with extracted gradient halo + identity + Liquid Glass actions
                HStack(alignment: .bottom, spacing: 24 * s) {
                    ZStack {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        glowColor.opacity(isDark ? 0.52 : 0.36),
                                        (palette.indices.contains(1) ? palette[1] : glowColor).opacity(isDark ? 0.22 : 0.14),
                                        .clear,
                                    ],
                                    center: .center,
                                    startRadius: 34 * s,
                                    endRadius: 84 * s,
                                ),
                            )
                            .frame(width: 158 * s, height: 158 * s)
                            .blur(radius: 10)
                            .allowsHitTesting(false)

                        ProfileAvatarView(userProfile: userProfile, size: 112 * s)
                            .overlay {
                                Circle()
                                    .strokeBorder(
                                        LinearGradient(
                                            colors: ringColors,
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing,
                                        ),
                                        lineWidth: 2.2,
                                    )
                            }
                            .shadow(color: glowColor.opacity(isDark ? 0.28 : 0.18), radius: 18, y: 8)
                    }
                    .frame(width: 120 * s, height: 120 * s)

                    VStack(alignment: .leading, spacing: 6 * s) {
                        Text("profile.eyebrow")
                            .font(.system(size: 12 * s, weight: .semibold))
                            .foregroundStyle(.secondary)

                        if let userProfile {
                            Text(userProfile.displayName)
                                .font(.system(size: (32 * s).rounded(), weight: .bold))
                                .lineLimit(2)

                            Text(verbatim: userProfile.id)
                                .font(.system(size: 12.5 * s).monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                        } else {
                            Text("profile.unavailable")
                                .font(.system(size: (28 * s).rounded(), weight: .bold))

                            Text("profile.unavailable.description")
                                .font(.system(size: 13 * s))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 8 * s) {
                            if let externalUrl = userProfile?.externalUrl, let url = URL(string: externalUrl) {
                                SettingsCapsuleButton(
                                    "profile.open_in_spotify",
                                    systemImage: "arrow.up.right",
                                    role: .primary,
                                ) {
                                    NSWorkspace.shared.open(url)
                                }
                            } else {
                                SettingsCapsuleButton(
                                    "profile.manage_account",
                                    systemImage: "arrow.up.right",
                                    role: .primary,
                                ) {
                                    NSWorkspace.shared.open(Self.accountURL)
                                }
                            }

                            if let userProfile {
                                SettingsCapsuleButton(
                                    didCopyID ? "profile.copied" : "profile.copy_id",
                                    systemImage: didCopyID ? "checkmark" : "doc.on.doc",
                                    role: .secondary,
                                ) {
                                    copyUserID(userProfile.id)
                                }
                            }

                            SettingsCapsuleButton(
                                "profile.open_settings",
                                systemImage: "gearshape",
                                role: .secondary,
                            ) {
                                openSettings()
                            }
                        }
                        .padding(.top, 8 * s)
                    }
                    .padding(.bottom, 6 * s)

                    Spacer(minLength: 0)
                }
                .padding(.top, 14 * s)

                if let userProfile {
                    SettingsCard(
                        title: "profile.section.account",
                        systemImage: "person.crop.circle",
                    ) {
                        SettingsRow(title: "profile.display_name") {
                            Text(userProfile.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }

                        SettingsRowDivider()

                        SettingsRow(title: "profile.id") {
                            HStack(spacing: 8) {
                                Text(verbatim: userProfile.id)
                                    .font(.system(size: 12.5).monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)

                                SettingsCapsuleButton(
                                    didCopyID ? "profile.copied" : "profile.copy_id",
                                    systemImage: didCopyID ? "checkmark" : "doc.on.doc",
                                    size: .compact,
                                ) {
                                    copyUserID(userProfile.id)
                                }
                            }
                        }

                        if let externalUrl = userProfile.externalUrl, let url = URL(string: externalUrl) {
                            SettingsRowDivider()

                            SettingsRow(title: "profile.web") {
                                SettingsLinkCapsule(
                                    titleKey: "profile.open_in_spotify",
                                    destination: url,
                                )
                            }
                        }
                    } trailing: {
                        SettingsStatusBadge("profile.connected", color: .green)
                    }
                }

                SettingsCard(
                    title: "profile.section.session",
                    systemImage: "slider.horizontal.3",
                    footer: "profile.manage_account.footer",
                ) {
                    PrivateSessionToggleRow()

                    SettingsRowDivider()

                    SettingsRow(title: "profile.manage_account") {
                        SettingsLinkCapsule(
                            titleKey: "profile.open_in_spotify",
                            destination: Self.accountURL,
                        )
                    }

                    SettingsRowDivider()

                    SettingsRow(title: "profile.app_settings") {
                        SettingsCapsuleButton(
                            "profile.open_settings",
                            systemImage: "gearshape",
                            size: .compact,
                        ) {
                            openSettings()
                        }
                    }

                    SettingsRowDivider()

                    SettingsRow(
                        title: "profile.logout",
                        subtitle: "profile.logout_hint",
                    ) {
                        SettingsCapsuleButton(
                            "profile.logout",
                            systemImage: "rectangle.portrait.and.arrow.right",
                            role: .destructive,
                            size: .compact,
                        ) {
                            let message = SoloistEngine.isSetUp
                                ? String(localized: "profile.logout.message_soloist")
                                : String(localized: "profile.logout.message")
                            GlidifyDialogCenter.shared.presentConfirm(
                                title: String(localized: "profile.logout.title"),
                                message: message,
                                actionTitle: String(localized: "auth.logout"),
                                isDestructive: true,
                                onConfirm: onLogout,
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, 28 * s)
            .padding(.top, 12 * s)
            .padding(.bottom, 28 * s)
            .frame(maxWidth: 740, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .trackpadScrollOptimized()
        }
        .scrollContentBackground(.hidden)
        .glidifyScrollEdgeHardTop()
        .contentMargins(.bottom, NowPlayingBarView.barClearance(scale: s))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: avatarPalette)
        .task(id: userProfile?.imageURL) {
            guard let url = userProfile?.imageURL else {
                avatarPalette = nil
                return
            }
            if let cached = paletteMemory.cachedPalette(for: url) {
                avatarPalette = cached
                return
            }
            let extracted = await paletteMemory.resolve(for: url, section: .profile)
            guard !Task.isCancelled else { return }
            avatarPalette = extracted
        }
    }

    private func copyUserID(_ id: String) {
        NSPasteboard.copy(id)
        copyResetTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            didCopyID = true
        }
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                didCopyID = false
            }
        }
    }
}
