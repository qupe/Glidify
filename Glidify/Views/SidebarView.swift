//
//  SidebarView.swift
//  Spotifly
//
//  Navigation sidebar for authenticated view
//

import SwiftUI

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

    private static let mainNavItems: [NavigationItem] = [.startpage, .searchResults, .queue, .speakers]
    private var libraryNavItems: [NavigationItem] {
        LocalLibraryStore.shared.showInSidebar
            ? [.favorites, .playlists, .albums, .artists, .localFiles]
            : [.favorites, .playlists, .albums, .artists]
    }

    @State private var hoveredItem: NavigationItem?
    @State private var isProfileHovered = false
    @State private var isSettingsHovered = false
    @Namespace private var hoverNamespace
    @Namespace private var selectionNamespace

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
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: hoveredItem)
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

    /// The account, which opens Profil, and the gear that opens Settings, on one row.
    private var footer: some View {
        let s = UIScaleState.shared.scale
        return HStack(spacing: 4 * s) {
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
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }
}

private struct SidebarNavRow: View {
    let item: NavigationItem
    let isSelected: Bool
    let isHovered: Bool
    let accentColor: Color
    let badgeCount: Int
    let hoverNamespace: Namespace.ID
    let selectionNamespace: Namespace.ID
    let onHoverChange: (Bool) -> Void
    let action: () -> Void

    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let s = UIScaleState.shared.scale
        Button(action: action) {
            HStack(spacing: 9 * s) {
                Image(systemName: item.icon)
                    .font(.system(size: 13.5 * s, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 18 * s)
                    .scaleEffect(isHovered && !isSelected ? 1.08 : 1.0)
                    .animation(.spring(response: 0.26, dampingFraction: 0.78), value: isHovered)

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
                    if isHovered && !isSelected {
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
