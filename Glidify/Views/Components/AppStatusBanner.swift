//
//  AppStatusBanner.swift
//  Glidify
//
//  Calm, non-blocking floating Liquid Glass banner shown strictly for global blocking issues:
//  - offline network (debounced so brief Wi-Fi/wake blips never flash)
//  - Soloist playback engine failure (only when Soloist is already set up)
//  Intentionally does NOT nag about optional System Audio Recording permission on launch.
//

import AppKit
import SwiftUI

struct AppStatusBanner: View {
    enum Issue: Equatable, Identifiable {
        case offline
        case soloistFailed(String)

        var id: String {
            switch self {
            case .offline: "offline"
            case let .soloistFailed(msg): "soloist:\(msg)"
            }
        }

        var dotColor: Color {
            switch self {
            case .offline: .orange
            case .soloistFailed: .red
            }
        }
    }

    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let network = NetworkMonitor.shared
    private let soloist = SoloistEngine.shared

    @State private var isDebouncedOffline = false
    @State private var offlineDebounceTask: Task<Void, Never>?
    @State private var dismissedIDs: Set<String> = []
    @State private var isDismissHovered = false
    @State private var isRetryingSoloist = false

    private static let previewIssue: Issue? = {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--preview-status"), args.indices.contains(idx + 1) else {
            return nil
        }
        switch args[idx + 1].lowercased() {
        case "offline":
            return .offline
        case "soloist":
            return .soloistFailed(String(localized: "soloist.error.keeps_stopping"))
        default:
            return nil
        }
    }()

    /// Raw underlying issue independent of `dismissedIDs`, so dismissing never triggers
    /// `onChange` to forget the dismissal and re-show the banner!
    private var rawActiveIssue: Issue? {
        if let preview = Self.previewIssue {
            return preview
        }
        if isDebouncedOffline {
            return .offline
        }
        if SoloistEngine.isSetUp, case let .failed(msg) = soloist.status {
            return .soloistFailed(msg)
        }
        return nil
    }

    private var visibleIssue: Issue? {
        guard let issue = rawActiveIssue, !dismissedIDs.contains(issue.id) else {
            return nil
        }
        return issue
    }

    var body: some View {
        let anim: Animation = reduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.34, dampingFraction: 0.86)
        let isDark = colorScheme == .dark
        let baseWash = isDark ? Color.white : Color.black

        Group {
            if let issue = visibleIssue {
                HStack(spacing: 10) {
                    Circle()
                        .fill(issue.dotColor.opacity(0.92))
                        .frame(width: 7, height: 7)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(titleKey(for: issue))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(verbatim: subtitleText(for: issue))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 8)

                    actionButtons(for: issue)

                    Button {
                        withAnimation(anim) {
                            _ = dismissedIDs.insert(issue.id)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(isDismissHovered ? Color.primary : Color.secondary)
                            .frame(width: 24, height: 24)
                            .background(
                                Circle()
                                    .fill(isDismissHovered ? baseWash.opacity(isDark ? 0.14 : 0.08) : .clear),
                            )
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .focusEffectDisabled()
                    .onHover { isDismissHovered = $0 }
                    .accessibilityLabel(Text("action.cancel"))
                }
                .padding(.leading, 12)
                .padding(.trailing, 8)
                .padding(.vertical, 8)
                .frame(maxWidth: 540)
                .modifier(SettingsGlassCapsuleSurface())
                .shadow(color: Color.black.opacity(isDark ? 0.28 : 0.10), radius: 12, y: 4)
                .transition(.opacity.combined(with: .move(edge: .bottom)).combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }
        }
        .animation(anim, value: visibleIssue?.id)
        .onChange(of: network.isOnline, initial: true) { _, online in
            offlineDebounceTask?.cancel()
            if online {
                isDebouncedOffline = false
            } else {
                offlineDebounceTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(2500))
                    guard !Task.isCancelled, !network.isOnline else { return }
                    isDebouncedOffline = true
                }
            }
        }
        .onChange(of: rawActiveIssue?.id) { oldID, newID in
            // Only clear dismissal when the real underlying problem actually went away or changed.
            if let oldID, oldID != newID {
                dismissedIDs.remove(oldID)
            }
        }
    }

    private func titleKey(for issue: Issue) -> LocalizedStringKey {
        switch issue {
        case .offline: "status_banner.offline.title"
        case .soloistFailed: "status_banner.soloist.title"
        }
    }

    private func subtitleText(for issue: Issue) -> String {
        switch issue {
        case .offline:
            String(localized: "status_banner.offline.message")
        case let .soloistFailed(msg):
            msg
        }
    }

    @ViewBuilder
    private func actionButtons(for issue: Issue) -> some View {
        switch issue {
        case .offline:
            EmptyView()

        case .soloistFailed:
            HStack(spacing: 6) {
                SettingsCapsuleButton(
                    isRetryingSoloist ? "status_banner.retrying" : "onboarding.action.retry",
                    size: .compact,
                ) {
                    guard !isRetryingSoloist else { return }
                    isRetryingSoloist = true
                    Task { @MainActor in
                        await SoloistEngine.shared.start()
                        isRetryingSoloist = false
                    }
                }
                .disabled(isRetryingSoloist)

                SettingsCapsuleButton(
                    "soloist.open_settings",
                    role: .primary,
                    size: .compact,
                ) {
                    openSettings()
                    UserDefaults.standard.set("playback", forKey: "pendingSettingsTab")
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(80))
                        NotificationCenter.default.post(name: .glidifyApplySettingsTab, object: "playback")
                    }
                }
            }
        }
    }
}
