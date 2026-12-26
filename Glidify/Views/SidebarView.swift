//
//  SidebarView.swift
//  Spotifly
//
//  Navigation sidebar for authenticated view
//

import SwiftUI

enum SidebarHoverStyle: String, CaseIterable, Identifiable {
    case list
    case glide

    static let storageKey = "sidebarHoverStyle"

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .glide: "preferences.sidebar_hover.glide"
        case .list: "preferences.sidebar_hover.list"
        }
    }

    var hintKey: LocalizedStringKey {
        switch self {
        case .glide: "preferences.sidebar_hover.glide_hint"
        case .list: "preferences.sidebar_hover.list_hint"
        }
    }
}

enum NavigationItem: Hashable, Identifiable {
    case startpage
    case searchResults
    case favorites
    case playlists
    case albums
    case artists
    case localFiles
    case queue
    case speakers
    case profile

    var id: String {
        switch self {
        case .startpage: "startpage"
        case .searchResults: "searchResults"
        case .favorites: "favorites"
        case .playlists: "playlists"
        case .albums: "albums"
        case .artists: "artists"
        case .localFiles: "localFiles"
        case .queue: "queue"
        case .speakers: "speakers"
        case .profile: "profile"
        }
    }

    var title: String {
        switch self {
        case .startpage:
            String(localized: "nav.startpage")
        case .searchResults:
            String(localized: "nav.search")
        case .favorites:
            String(localized: "nav.favorites")
        case .playlists:
            String(localized: "nav.playlists")
        case .albums:
            String(localized: "nav.albums")
        case .artists:
            String(localized: "nav.artists")
        case .localFiles:
            String(localized: "nav.local_files")
        case .queue:
            String(localized: "nav.queue")
        case .speakers:
            String(localized: "nav.speakers")
        case .profile:
            String(localized: "nav.profile")
        }
    }

    var sidebarTitle: String {
        self == .localFiles ? String(localized: "nav.local_files_sidebar") : title
    }

    var icon: String {
        switch self {
        case .startpage:
            "house.fill"
        case .searchResults:
            "magnifyingglass"
        case .favorites:
            "heart.fill"
        case .playlists:
            "music.note.list"
        case .albums:
            "square.stack.fill"
        case .artists:
            "mic.fill"
        case .localFiles:
            "folder.fill"
        case .queue:
            "text.line.first.and.arrowtriangle.forward"
        case .speakers:
            "hifispeaker.2.fill"
        case .profile:
            "person.circle.fill"
        }
    }
}

struct SidebarView: View {
    @Binding var selection: NavigationItem?
    var userProfile: UserProfile?

    @Environment(PlayerModel.self) private var player
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(SidebarHoverStyle.storageKey) private var sidebarHoverStyle: SidebarHoverStyle = .list

    private static let mainNavItems: [NavigationItem] = [.startpage, .searchResults, .queue, .speakers]
    private var libraryNavItems: [NavigationItem] {
        LocalLibraryStore.shared.showInSidebar
            ? [.favorites, .playlists, .albums, .artists, .localFiles]
            : [.favorites, .playlists, .albums, .artists]
    }

    @State private var hoveredItem: NavigationItem?
    @State private var isProfileHovered = false
    @State private var isSettingsHovered = false
    @State private var isUpdateHovered = false
    @State private var isUpdatePopoverHovered = false
    @State private var showUpdatePopover = false
    @State private var popoverDismissTask: Task<Void, Never>?
    @Namespace private var hoverNamespace
    @Namespace private var selectionNamespace
    private let updater = AppUpdater.shared

    private var accentColor: Color {
        AccentColorState.shared.option.resolvedColor(for: colorScheme)
    }

    var body: some View {
        let _ = PerfProbe.recordRender("SidebarView")
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Self.mainNavItems) { item in
                    navigationRow(for: item)
                }

                Text("nav.library")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.top, 16)
                    .padding(.bottom, 4)

                ForEach(libraryNavItems) { item in
                    navigationRow(for: item)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .trackpadScrollOptimized()
        }
        .animation(sidebarHoverStyle == .glide ? .spring(response: 0.28, dampingFraction: 0.84) : nil, value: hoveredItem)
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: selection)
        .onChange(of: LocalLibraryStore.shared.showInSidebar) { _, visible in
            if !visible && selection == .localFiles {
                selection = .startpage
            }
        }
        .tint(accentColor)
        .safeAreaInset(edge: .bottom) {
            footer
        }
    }

    private func navigationRow(for item: NavigationItem) -> some View {
        SidebarNavRow(
            item: item,
            isSelected: selection == item,
            isHovered: hoveredItem == item,
            accentColor: accentColor,
            badgeCount: item == .queue ? player.queueEntries.nextTracks.count : 0,
            hoverStyle: sidebarHoverStyle,
            hoverNamespace: hoverNamespace,
            selectionNamespace: selectionNamespace,
            onHoverChange: { hovering in
                if hovering {
                    hoveredItem = item
                } else if hoveredItem == item {
                    hoveredItem = nil
                }
            },
            action: {
                selection = item
            },
        )
    }

    /// Optional update banner directly above the profile row, plus profile and settings gear.
    private var footer: some View {
        let s = UIScaleState.shared.scale
        let showBanner = updater.shouldShowSidebarBanner && updater.availableRelease != nil
        let collapseAnim: Animation = reduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.36, dampingFraction: 0.88)

        return VStack(spacing: 0) {
            if let release = updater.availableRelease {
                SidebarUpdateButton(
                    release: release,
                    state: updater.state,
                    scale: s,
                    isHovered: isUpdateHovered,
                    accentColor: accentColor,
                    showPopover: $showUpdatePopover,
                    onMainHoverChange: { hovering in
                        isUpdateHovered = hovering
                        syncUpdatePopoverVisibility()
                    },
                    onPopoverHoverChange: { hovering in
                        isUpdatePopoverHovered = hovering
                        syncUpdatePopoverVisibility()
                    },
                    onDismissHoverChange: { hovering in
                        if hovering {
                            popoverDismissTask?.cancel()
                            isUpdateHovered = false
                            isUpdatePopoverHovered = false
                            showUpdatePopover = false
                        }
                    },
                    onDismiss: {
                        popoverDismissTask?.cancel()
                        isUpdateHovered = false
                        isUpdatePopoverHovered = false
                        showUpdatePopover = false
                        withAnimation(collapseAnim) {
                            updater.dismissSidebarBanner()
                        }
                    },
                    action: {
                        popoverDismissTask?.cancel()
                        showUpdatePopover = false
                        updater.presentUpdatePrompt()
                    },
                )
                .frame(height: showBanner ? 36 * s : 0, alignment: .bottom)
                .padding(.bottom, showBanner ? 5 * s : 0)
                .opacity(showBanner ? 1 : 0)
                .scaleEffect(showBanner ? 1 : 0.94, anchor: .bottom)
                .offset(y: showBanner ? 0 : 8 * s)
                .clipped()
                .allowsHitTesting(showBanner)
                .accessibilityHidden(!showBanner)
                .animation(collapseAnim, value: showBanner)
            }

            HStack(spacing: 4 * s) {
                Button {
                    selection = .profile
                } label: {
                    HStack(spacing: 8 * s) {
                        ProfileAvatarView(userProfile: userProfile, size: 22 * s)
                        Text(userProfile?.displayName ?? String(localized: "nav.profile"))
                            .font(.system(size: 13 * s))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 34 * s, alignment: .leading)
                    .padding(.horizontal, 8 * s)
                    .background(
                        Group {
                            if selection == .profile {
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(.quaternary)
                            } else if isProfileHovered {
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(.primary.opacity(0.09))
                            } else {
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(.clear)
                            }
                        }
                    )
                    .animation(.easeOut(duration: 0.14), value: isProfileHovered)
                    .animation(.easeOut(duration: 0.14), value: selection == .profile)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { isProfileHovered = $0 }

                SettingsLink {
                    Label("nav.settings", systemImage: "gearshape")
                        .labelStyle(.iconOnly)
                        .padding(6)
                        .background(
                            Circle()
                                .fill(isSettingsHovered ? Color.primary.opacity(0.09) : .clear)
                        )
                        .scaleEffect(isSettingsHovered ? 1.1 : 1.0)
                        .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isSettingsHovered)
                }
                .buttonStyle(.borderless)
                .onHover { isSettingsHovered = $0 }
                .named("nav.settings")
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func syncUpdatePopoverVisibility() {
        popoverDismissTask?.cancel()
        if isUpdateHovered || isUpdatePopoverHovered {
            if !showUpdatePopover {
                popoverDismissTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(160))
                    guard !Task.isCancelled, isUpdateHovered || isUpdatePopoverHovered else { return }
                    showUpdatePopover = true
                }
            }
        } else {
            popoverDismissTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, !isUpdateHovered, !isUpdatePopoverHovered else { return }
                showUpdatePopover = false
            }
        }
    }
}

private struct SidebarNavRow: View {
    let item: NavigationItem
    let isSelected: Bool
    let isHovered: Bool
    let accentColor: Color
    let badgeCount: Int
    let hoverStyle: SidebarHoverStyle
    let hoverNamespace: Namespace.ID
    let selectionNamespace: Namespace.ID
    let onHoverChange: (Bool) -> Void
    let action: () -> Void

    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let s = UIScaleState.shared.scale
        let isListHover = hoverStyle == .list
        let iconSpring: Animation = isListHover
            ? .interpolatingSpring(mass: 1.0, stiffness: 685.4, damping: 39.8)
            : .spring(response: 0.26, dampingFraction: 0.78)
        let rowSpring: Animation = .interpolatingSpring(mass: 1.0, stiffness: 685.4, damping: 39.8)

        Button(action: action) {
            HStack(spacing: 9 * s) {
                Image(systemName: item.icon)
                    .font(.system(size: 13.5 * s, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 18 * s)
                    .scaleEffect(isHovered && !isSelected ? (isListHover ? 1.07 : 1.08) : 1.0)
                    .animation(iconSpring, value: isHovered)

                Text(item.sidebarTitle)
                    .font(.system(size: 13 * s, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected || isHovered ? Color.primary : Color.primary.opacity(0.84))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if badgeCount > 0 {
                    Text(badgeCount, format: .number)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(isSelected ? accentColor : .secondary)
                        .padding(.horizontal, 6 * s)
                        .padding(.vertical, 2 * s)
                        .background(
                            Capsule()
                                .fill(isSelected ? accentColor.opacity(0.16) : Color.primary.opacity(0.08)),
                        )
                }
            }
            .padding(.horizontal, 10 * s)
            .padding(.vertical, 7 * s)
            .background {
                ZStack {
                    if isListHover {
                        // Matches AppKitTrackTable row pill: independent per-row easeOut fade + snappy spring nudge.
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.primary.opacity(isHovered && !isSelected ? 0.075 : 0.0))
                            .scaleEffect(isHovered && !isSelected ? 1.016 : 1.0)
                            .offset(x: isHovered && !isSelected ? 3.0 : 0.0)
                            .animation(.easeOut(duration: 0.18), value: isHovered && !isSelected)
                            .animation(rowSpring, value: isHovered && !isSelected)
                    } else if isHovered && !isSelected {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.primary.opacity(0.09))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                            }
                            .matchedGeometryEffect(id: "sidebarHover", in: hoverNamespace)
                    }

                    if isSelected {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(accentColor.opacity(isHovered ? 0.22 : 0.15))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(accentColor.opacity(0.24), lineWidth: 0.75)
                            }
                            .animation(isListHover ? .easeOut(duration: 0.18) : nil, value: isHovered)
                            .matchedGeometryEffect(id: "sidebarSelection", in: selectionNamespace)
                    }
                }
            }
            .contentShape(.rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover(perform: onHoverChange)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var iconColor: Color {
        if !appearsActive {
            return isSelected ? .primary : .secondary
        }
        if isSelected {
            return accentColor
        }
        return isHovered ? accentColor : accentColor.opacity(0.80)
    }
}

// MARK: - Sidebar Update Button

private struct SidebarUpdateButton: View {
    let release: UpdateRelease
    let state: UpdateState
    let scale: CGFloat
    let isHovered: Bool
    let accentColor: Color
    @Binding var showPopover: Bool
    let onMainHoverChange: (Bool) -> Void
    let onPopoverHoverChange: (Bool) -> Void
    let onDismissHoverChange: (Bool) -> Void
    let onDismiss: () -> Void
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isDismissHovered = false

    private var statusText: String {
        switch state {
        case let .downloading(progress):
            let pct = Int((progress * 100).rounded())
            return String(localized: "updates.downloading \(pct)")
        case .verifying:
            return String(localized: "updates.verifying")
        case .installing:
            return String(localized: "updates.installing")
        default:
            return String(localized: "sidebar.update_available")
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let baseWash = isDark ? Color.white : Color.black
        HStack(spacing: 2 * scale) {
            Button(action: action) {
                HStack(spacing: 6.5 * scale) {
                    Group {
                        switch state {
                        case .downloading, .verifying, .installing:
                            ProgressView()
                                .controlSize(.mini)
                        default:
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 13 * scale, weight: .semibold))
                                .foregroundStyle(accentColor)
                        }
                    }
                    .frame(width: 15 * scale, height: 15 * scale)

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6 * scale) {
                            Text(verbatim: statusText)
                                .font(.system(size: 11.5 * scale, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)

                            Spacer(minLength: 2)

                            Text(verbatim: "v\(release.version)")
                                .font(.system(size: 10 * scale, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5.5 * scale)
                                .padding(.vertical, 1.5 * scale)
                                .background(Capsule().fill(baseWash.opacity(isDark ? 0.10 : 0.06)))
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        Text(verbatim: statusText)
                            .font(.system(size: 11.5 * scale, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.leading, 9 * scale)
                .padding(.trailing, 4 * scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .focusEffectDisabled()
            .onHover(perform: onMainHoverChange)

            if !state.isBusy {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5 * scale, weight: .bold))
                        .foregroundStyle(isDismissHovered ? Color.primary : Color.secondary)
                        .frame(width: 24 * scale, height: 24 * scale)
                        .background(
                            Circle()
                                .fill(isDismissHovered ? baseWash.opacity(isDark ? 0.16 : 0.10) : .clear),
                        )
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .focusEffectDisabled()
                .padding(.trailing, 4 * scale)
                .onHover { hovering in
                    isDismissHovered = hovering
                    onDismissHoverChange(hovering)
                }
                .accessibilityLabel(Text("action.cancel"))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 32 * scale, maxHeight: 32 * scale, alignment: .leading)
        .background(
            Capsule()
                .fill(isHovered ? baseWash.opacity(isDark ? 0.13 : 0.08) : baseWash.opacity(isDark ? 0.06 : 0.03)),
        )
        .modifier(SettingsGlassCapsuleSurface())
        .overlay(alignment: .trailing) {
            Color.clear
                .frame(width: 1, height: 24 * scale)
                .allowsHitTesting(false)
                .popover(
                    isPresented: $showPopover,
                    attachmentAnchor: .rect(.bounds),
                    arrowEdge: .trailing,
                ) {
                    SidebarUpdatePopoverContent(
                        release: release,
                        accentColor: accentColor,
                        onHoverChange: onPopoverHoverChange,
                        onAction: action,
                    )
                }
        }
        .scaleEffect(isHovered ? 1.015 : 1.0)
        .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isHovered)
        .animation(.easeOut(duration: 0.14), value: isDismissHovered)
    }
}

private struct SidebarUpdatePopoverContent: View {
    let release: UpdateRelease
    let accentColor: Color
    let onHoverChange: (Bool) -> Void
    let onAction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accentColor)

                Text("updates.whats_new")
                    .font(.system(size: 13, weight: .semibold))

                Spacer(minLength: 8)

                SettingsStatusBadge(
                    verbatim: release.isPrerelease ? String(localized: "updates.channel.experimental_short") : "v\(release.version)",
                    color: release.isPrerelease ? .orange : accentColor,
                )
            }

            Divider()
                .opacity(0.45)

            let lines = release.noteLines
            if lines.isEmpty {
                Text("updates.notes_empty")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .top, spacing: 6) {
                                Circle()
                                    .fill(accentColor.opacity(0.85))
                                    .frame(width: 4.5, height: 4.5)
                                    .padding(.top, 5.5)
                                Text(verbatim: line)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            }

            Divider()
                .opacity(0.45)

            HStack(spacing: 8) {
                Text(release.canInstallInPlace ? "updates.hover_hint_install" : "updates.hover_hint_open")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                SettingsCapsuleButton(
                    release.canInstallInPlace ? "updates.install_short" : "updates.open_release",
                    role: .primary,
                    size: .compact,
                    action: onAction,
                )
            }
        }
        .padding(14)
        .frame(width: 280)
        .onHover(perform: onHoverChange)
    }
}

// MARK: - Profile Avatar

struct ProfileAvatarView: View {
    let userProfile: UserProfile?
    var size: CGFloat = 32

    var body: some View {
        if let imageURL = userProfile?.imageURL {
            RetryingAsyncImage(url: imageURL) { phase in
                if let image = phase.image {
                    image
                        .resizable()
                        .scaledToFill()
                } else {
                    initialsView(for: userProfile?.displayName)
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
        } else if let displayName = userProfile?.displayName {
            initialsView(for: displayName)
        } else {
            Circle()
                .fill(.quaternary)
                .frame(width: size, height: size)
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    private var accentState: AccentColorState { .shared }

    private func initialsView(for name: String?) -> some View {
        let initials = String((name ?? "?").prefix(2)).uppercased()
        let fillColor = accentState.option.resolvedColor(for: colorScheme)
        let textColor = accentState.option.contrastingForeground(for: colorScheme)
        return Circle()
            .fill(fillColor.gradient)
            .frame(width: size, height: size)
            .overlay {
                Text(initials)
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(textColor)
            }
    }
}
