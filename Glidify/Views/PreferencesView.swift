//
//  PreferencesView.swift
//  Glidify
//
//  Unified Liquid Glass Settings window (⌘,) matching Glidify's capsule & glass control style.
//

import SwiftUI

extension Notification.Name {
    static let glidifyApplySettingsTab = Notification.Name("com.qupe.Glidify.applySettingsTab")
}

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case playback
    case lyrics
    case storage
    case shortcuts
    case integrations

    var id: Self { self }

    var titleKey: LocalizedStringKey {
        switch self {
        case .general: "preferences.general"
        case .playback: "preferences.playback"
        case .lyrics: "preferences.lyrics_short"
        case .storage: "preferences.storage"
        case .shortcuts: "preferences.shortcuts"
        case .integrations: "preferences.integrations"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .playback: "speaker.wave.3"
        case .lyrics: "quote.bubble"
        case .storage: "internaldrive"
        case .shortcuts: "command"
        case .integrations: "puzzlepiece.extension"
        }
    }
}

struct PreferencesView: View {
    @State private var selectedTab: SettingsTab = .general
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            SettingsTabBar(selectedTab: $selectedTab)
                .padding(.top, 14)
                .padding(.bottom, 10)
                .padding(.horizontal, 16)

            Divider()
                .opacity(colorScheme == .dark ? 0.35 : 0.45)

            ScrollView(.vertical, showsIndicators: true) {
                ZStack(alignment: .top) {
                    switch selectedTab {
                    case .general:
                        GeneralSettingsView()
                            .transition(.opacity.combined(with: .offset(y: 4)))
                    case .playback:
                        PlaybackSettingsView()
                            .transition(.opacity.combined(with: .offset(y: 4)))
                    case .lyrics:
                        LyricsSettingsView()
                            .transition(.opacity.combined(with: .offset(y: 4)))
                    case .storage:
                        StorageSettingsView()
                            .transition(.opacity.combined(with: .offset(y: 4)))
                    case .shortcuts:
                        ShortcutsSettingsView()
                            .transition(.opacity.combined(with: .offset(y: 4)))
                    case .integrations:
                        IntegrationsSettingsView()
                            .transition(.opacity.combined(with: .offset(y: 4)))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .top)
                .animation(MotionTokens.fadeFast, value: selectedTab)
            }
            .id(selectedTab)

            Divider()
                .opacity(colorScheme == .dark ? 0.30 : 0.40)

            VersionFooter()
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(colorScheme == .dark ? Color.black.opacity(0.14) : Color.black.opacity(0.02))
        }
        .frame(width: 660, height: 610)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            applyPendingTabIfAny()
        }
        .onReceive(NotificationCenter.default.publisher(for: .glidifyApplySettingsTab)) { note in
            if let raw = note.object as? String {
                selectTab(for: raw)
            }
        }
    }

    private func applyPendingTabIfAny() {
        if let pending = UserDefaults.standard.string(forKey: "pendingSettingsTab") {
            UserDefaults.standard.removeObject(forKey: "pendingSettingsTab")
            selectTab(for: pending)
        }
    }

    private func selectTab(for target: String) {
        switch target.lowercased() {
        case "general", "settings":
            selectedTab = .general
        case "playback", "soloist":
            selectedTab = .playback
        case "lyrics", "genius":
            selectedTab = .lyrics
        case "storage", "cache":
            selectedTab = .storage
        case "shortcuts":
            selectedTab = .shortcuts
        case "integrations", "discord", "agent", "cli":
            selectedTab = .integrations
        default:
            break
        }
    }
}

// MARK: - Top Liquid Glass Tab Bar

private struct SettingsTabBar: View {
    @Binding var selectedTab: SettingsTab
    @Namespace private var tabNamespace
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredTab: SettingsTab?

    var body: some View {
        HStack(spacing: 3) {
            ForEach(SettingsTab.allCases) { tab in
                let isSelected = selectedTab == tab
                let isHovered = hoveredTab == tab
                Button {
                    withAnimation(MotionTokens.pill) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                        Text(tab.titleKey)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(
                        isSelected
                            ? (colorScheme == .dark ? Color.primary : Color(red: 0.08, green: 0.08, blue: 0.09))
                            : (isHovered ? Color.primary.opacity(0.90) : (colorScheme == .dark ? Color.secondary : Color(red: 0.33, green: 0.33, blue: 0.36))),
                    )
                    .padding(.horizontal, 11)
                    .frame(height: 29)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white)
                                .overlay {
                                    if colorScheme != .dark {
                                        Capsule().strokeBorder(Color.black.opacity(0.07), lineWidth: 0.5)
                                    }
                                }
                                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0 : 0.12), radius: 2.5, y: 1)
                                .matchedGeometryEffect(id: "activeSettingsTab", in: tabNamespace)
                        } else if isHovered {
                            Capsule()
                                .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                        }
                    }
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .focusEffectDisabled()
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.12)) {
                        hoveredTab = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
                    }
                }
            }
        }
        .padding(3.5)
        .modifier(SettingsGlassCapsuleSurface())
        .animation(MotionTokens.pill, value: selectedTab)
    }
}

struct SettingsGlassCapsuleSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            if isDark {
                content
                    .glassEffect(.regular, in: .capsule)
            } else {
                content
                    .glassEffect(.regular.tint(Color.black.opacity(0.045)), in: .capsule)
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5),
                    )
            }
        } else {
            content
                .background(
                    Capsule()
                        .fill(isDark ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color(red: 0.93, green: 0.93, blue: 0.95).opacity(0.92)))
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11),
                                    lineWidth: 0.75,
                                ),
                        ),
                )
        }
    }
}

private struct SettingsGlassCircleSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            if isDark {
                content
                    .glassEffect(.regular, in: .circle)
            } else {
                content
                    .glassEffect(.regular.tint(Color.black.opacity(0.045)), in: .circle)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5),
                    )
            }
        } else {
            content
                .background(
                    Circle()
                        .fill(isDark ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color(red: 0.93, green: 0.93, blue: 0.95).opacity(0.92)))
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11),
                                    lineWidth: 0.75,
                                ),
                        ),
                )
        }
    }
}

// MARK: - Shared Glidify Settings Controls

struct SettingsCard<Content: View, Trailing: View>: View {
    let title: LocalizedStringKey
    let systemImage: String
    var footer: LocalizedStringKey?
    @ViewBuilder let content: () -> Content
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                trailing()
            }
            .padding(.horizontal, 6)

            VStack(spacing: 0) {
                content()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.045) : Color.white.opacity(0.92))
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(
                                colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.09),
                                lineWidth: 0.75,
                            ),
                    )
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0 : 0.04),
                        radius: 4,
                        y: 1,
                    ),
            )

            if let footer {
                Text(footer)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
            }
        }
    }
}

extension SettingsCard where Trailing == EmptyView {
    init(
        title: LocalizedStringKey,
        systemImage: String,
        footer: LocalizedStringKey? = nil,
        @ViewBuilder content: @escaping () -> Content,
    ) {
        self.init(title: title, systemImage: systemImage, footer: footer, content: content, trailing: { EmptyView() })
    }
}

struct SettingsRowDivider: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.06))
            .frame(height: 0.75)
    }
}

struct SettingsRow<Control: View>: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?
    var literalTitle: String?
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                if let literalTitle {
                    Text(verbatim: literalTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                }
                if let subtitle {
                    let subtitleID = "\(String(describing: subtitle))"
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                        .animation(.easeOut(duration: 0.20), value: subtitleID)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            control()
        }
        .padding(.vertical, 10)
    }
}

extension SettingsRow {
    init(
        verbatim title: String,
        subtitle: LocalizedStringKey? = nil,
        @ViewBuilder control: @escaping () -> Control,
    ) {
        self.init(title: "", subtitle: subtitle, literalTitle: title, control: control)
    }
}

struct SettingsToggleRow: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(title: title, subtitle: subtitle) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

enum SettingsButtonRole {
    case primary
    case secondary
    case destructive
}

enum SettingsButtonSize {
    case regular
    case compact

    var height: CGFloat {
        switch self {
        case .regular: 28
        case .compact: 24
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .regular: 13
        case .compact: 10
        }
    }

    var fontSize: CGFloat {
        switch self {
        case .regular: 12
        case .compact: 11.5
        }
    }
}

struct SettingsCapsuleButton: View {
    var titleKey: LocalizedStringKey?
    var literalTitle: String?
    var systemImage: String?
    var role: SettingsButtonRole = .secondary
    var size: SettingsButtonSize = .regular
    var isActive: Bool = false
    let action: () -> Void

    init(
        _ titleKey: LocalizedStringKey,
        systemImage: String? = nil,
        role: SettingsButtonRole = .secondary,
        size: SettingsButtonSize = .regular,
        isActive: Bool = false,
        action: @escaping () -> Void,
    ) {
        self.titleKey = titleKey
        self.literalTitle = nil
        self.systemImage = systemImage
        self.role = role
        self.size = size
        self.isActive = isActive
        self.action = action
    }

    init(
        verbatim title: String,
        systemImage: String? = nil,
        role: SettingsButtonRole = .secondary,
        size: SettingsButtonSize = .regular,
        isActive: Bool = false,
        action: @escaping () -> Void,
    ) {
        self.titleKey = nil
        self.literalTitle = title
        self.systemImage = systemImage
        self.role = role
        self.size = size
        self.isActive = isActive
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: size.fontSize - 1, weight: .semibold))
                }
                if let literalTitle, !literalTitle.isEmpty {
                    Text(verbatim: literalTitle)
                        .font(.system(size: size.fontSize, weight: .semibold))
                        .lineLimit(1)
                } else if let titleKey {
                    Text(titleKey)
                        .font(.system(size: size.fontSize, weight: .semibold))
                        .lineLimit(1)
                }
            }
        }
        .buttonStyle(SettingsCapsuleButtonStyle(role: role, size: size, isActive: isActive))
        .focusable(false)
        .focusEffectDisabled()
    }
}

struct SettingsCapsuleButtonStyle: ButtonStyle {
    let role: SettingsButtonRole
    let size: SettingsButtonSize
    let isActive: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        let isDark = colorScheme == .dark
        let pressed = configuration.isPressed
        let hovering = isHovering && isEnabled
        let primaryGraphite = Color(red: 0.11, green: 0.11, blue: 0.13) // #1D1D22 (16.79:1 with white)

        // macOS Light Mode guidelines: ONE clear focal primary CTA (graphite + white text),
        // secondary buttons stay elevated crisp white with hairline border & subtle micro-shadow.
        let wash: Color = switch role {
        case .primary:
            if isDark {
                Color.white.opacity(pressed ? 0.30 : (hovering ? 0.24 : 0.16))
            } else {
                pressed ? Color(red: 0.06, green: 0.06, blue: 0.08) : (hovering ? Color(red: 0.17, green: 0.17, blue: 0.20) : primaryGraphite)
            }
        case .secondary:
            if isActive {
                if isDark {
                    Color.white.opacity(pressed ? 0.28 : (hovering ? 0.22 : 0.16))
                } else {
                    pressed ? Color(red: 0.06, green: 0.06, blue: 0.08) : (hovering ? Color(red: 0.17, green: 0.17, blue: 0.20) : primaryGraphite)
                }
            } else if isDark {
                pressed ? Color.white.opacity(0.14) : (hovering ? Color.white.opacity(0.08) : .clear)
            } else {
                pressed ? Color(red: 0.89, green: 0.89, blue: 0.91) : (hovering ? Color(red: 0.95, green: 0.95, blue: 0.97) : Color.white.opacity(0.94))
            }
        case .destructive:
            Color.red.opacity(pressed ? (isDark ? 0.22 : 0.18) : (hovering ? (isDark ? 0.15 : 0.12) : (isDark ? 0.06 : 0.07)))
        }

        let fg: Color = switch role {
        case .primary:
            isDark ? .primary : .white
        case .secondary:
            if isDark {
                .primary
            } else {
                isActive ? .white : Color(red: 0.08, green: 0.08, blue: 0.09)
            }
        case .destructive:
            isDark ? Color.red.opacity(0.95) : Color(red: 0.725, green: 0.11, blue: 0.11) // #B91C1C (5.73:1)
        }

        let baseLabel = configuration.label
            .foregroundStyle(fg)
            .padding(.horizontal, size.horizontalPadding)
            .frame(height: size.height)
            .background(Capsule().fill(wash))

        Group {
            if isDark {
                baseLabel
                    .modifier(SettingsGlassCapsuleSurface())
            } else {
                let borderColor: Color = switch role {
                case .primary:
                    Color.black.opacity(0.18)
                case .secondary:
                    isActive ? Color.black.opacity(0.18) : Color.black.opacity(hovering ? 0.18 : 0.12)
                case .destructive:
                    Color.red.opacity(0.24)
                }
                baseLabel
                    .overlay(Capsule().strokeBorder(borderColor, lineWidth: 0.65))
                    .shadow(color: Color.black.opacity(role == .destructive ? 0 : 0.06), radius: 2.5, y: 1)
            }
        }
        .contentShape(.capsule)
        .opacity(isEnabled ? 1.0 : 0.45)
        .scaleEffect(isEnabled ? (pressed ? 0.96 : (hovering ? 1.025 : 1.0)) : 1.0)
        .focusable(false)
        .focusEffectDisabled()
        .onHover { isHovering = $0 }
        .animation(MotionTokens.press, value: hovering)
        .animation(.easeOut(duration: 0.10), value: pressed)
    }
}

struct SettingsLinkCapsule: View {
    let titleKey: LocalizedStringKey
    let destination: URL

    @State private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let baseWash = isDark ? Color.white : Color.black
        Link(destination: destination) {
            HStack(spacing: 4) {
                Text(titleKey)
                    .font(.system(size: 11.5, weight: .semibold))
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9.5, weight: .bold))
            }
            .foregroundStyle(isDark ? Color.primary : Color(red: 0.08, green: 0.08, blue: 0.09))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                Capsule().fill(
                    isDark
                        ? (isHovering ? baseWash.opacity(0.08) : .clear)
                        : (isHovering ? Color(red: 0.95, green: 0.95, blue: 0.97) : Color.white.opacity(0.94)),
                ),
            )
            .modifier(SettingsLinkCapsuleSurface(isDark: isDark, isHovering: isHovering))
            .scaleEffect(isHovering ? 1.025 : 1.0)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(MotionTokens.press, value: isHovering)
    }
}

private struct SettingsLinkCapsuleSurface: ViewModifier {
    let isDark: Bool
    let isHovering: Bool

    func body(content: Content) -> some View {
        if isDark {
            content.modifier(SettingsGlassCapsuleSurface())
        } else {
            content
                .overlay(
                    Capsule()
                        .strokeBorder(Color.black.opacity(isHovering ? 0.18 : 0.12), lineWidth: 0.65),
                )
                .shadow(color: Color.black.opacity(0.06), radius: 2.5, y: 1)
        }
    }
}

private struct SettingsIconButton: View {
    let systemImage: String
    var destructive: Bool = false
    var helpKey: LocalizedStringKey?
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        let base = Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(
                    destructive
                        ? (isHovering && isEnabled ? Color.red : Color.red.opacity(0.75))
                        : (isHovering && isEnabled ? Color.primary : Color.secondary),
                )
        }
        .buttonStyle(SettingsCircleButtonStyle(destructive: destructive, isHovering: $isHovering))

        if let helpKey {
            base.help(helpKey)
        } else {
            base
        }
    }
}

private struct SettingsCircleButtonStyle: ButtonStyle {
    let destructive: Bool
    @Binding var isHovering: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let isDark = colorScheme == .dark
        let baseWash = isDark ? Color.white : Color.black
        let hovering = isHovering && isEnabled
        let wash: Color = if destructive {
            Color.red.opacity(configuration.isPressed ? 0.22 : (hovering ? 0.14 : 0.04))
        } else {
            configuration.isPressed
                ? baseWash.opacity(isDark ? 0.16 : 0.10)
                : (hovering ? baseWash.opacity(isDark ? 0.08 : 0.05) : .clear)
        }

        configuration.label
            .frame(width: 26, height: 26)
            .background(Circle().fill(wash))
            .modifier(SettingsGlassCircleSurface())
            .contentShape(.circle)
            .opacity(isEnabled ? 1.0 : 0.45)
            .scaleEffect(isEnabled ? (configuration.isPressed ? 0.90 : (hovering ? 1.05 : 1.0)) : 1.0)
            .focusable(false)
            .focusEffectDisabled()
            .onHover { isHovering = $0 }
            .animation(MotionTokens.press, value: hovering)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}

private struct SettingsPillPicker<T: Hashable>: View {
    let options: [T]
    @Binding var selection: T
    let title: (T) -> Text

    @Namespace private var pillNamespace
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered: T?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let isSelected = selection == option
                let isHovered = hovered == option && isEnabled
                Button {
                    withAnimation(MotionTokens.pill) {
                        selection = option
                    }
                } label: {
                    title(option)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? (colorScheme == .dark ? Color.primary : Color(red: 0.08, green: 0.08, blue: 0.09))
                                : (isHovered ? Color.primary.opacity(0.90) : (colorScheme == .dark ? Color.secondary : Color(red: 0.33, green: 0.33, blue: 0.36))),
                        )
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 23)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white)
                                    .overlay {
                                        if colorScheme != .dark {
                                            Capsule().strokeBorder(Color.black.opacity(0.07), lineWidth: 0.5)
                                        }
                                    }
                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0 : 0.12), radius: 2.5, y: 1)
                                    .matchedGeometryEffect(id: "selectedPill", in: pillNamespace)
                            } else if isHovered {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                            }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .focusEffectDisabled()
                .onHover { over in
                    hovered = over ? option : (hovered == option ? nil : hovered)
                }
            }
        }
        .padding(3)
        .modifier(SettingsGlassCapsuleSurface())
        .opacity(isEnabled ? 1.0 : 0.45)
        .animation(MotionTokens.pill, value: selection)
    }
}

struct SettingsStatusBadge: View {
    var titleKey: LocalizedStringKey?
    var literalTitle: String?
    let color: Color
    var showDot: Bool = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ titleKey: LocalizedStringKey, color: Color, showDot: Bool = true) {
        self.titleKey = titleKey
        self.literalTitle = nil
        self.color = color
        self.showDot = showDot
    }

    init(verbatim title: String, color: Color, showDot: Bool = true) {
        self.titleKey = nil
        self.literalTitle = title
        self.color = color
        self.showDot = showDot
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let textColor: Color = color == .secondary
            ? .secondary
            : .primary.opacity(isDark ? 0.90 : 0.85)
        let wash = (isDark ? Color.white : Color.black).opacity(isDark ? 0.07 : 0.045)
        let badgeAnim: Animation = reduceMotion
            ? MotionTokens.fadeFast
            : MotionTokens.pill
        let textID = literalTitle ?? "\(String(describing: titleKey))"

        HStack(spacing: 5.5) {
            if showDot {
                Circle()
                    .fill(color.opacity(color == .secondary ? 0.72 : 0.95))
                    .frame(width: 5.5, height: 5.5)
                    .transition(.scale(scale: 0.35).combined(with: .opacity))
            }
            Group {
                if let literalTitle {
                    Text(verbatim: literalTitle)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else if let titleKey {
                    Text(titleKey)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .contentTransition(.opacity)
        }
        .foregroundStyle(textColor)
        .padding(.horizontal, 9)
        .frame(height: 22)
        .background(Capsule().fill(wash))
        .clipShape(Capsule())
        .modifier(SettingsGlassCapsuleSurface())
        .animation(badgeAnim, value: textID)
        .animation(badgeAnim, value: showDot)
        .animation(badgeAnim, value: color)
    }
}

private struct SettingsKeycapBadge: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 11.5, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .frame(minWidth: 32)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75),
                    ),
            )
    }
}

struct SettingsSecureField: View {
    let placeholder: LocalizedStringKey
    @Binding var text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SecureField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75),
                    ),
            )
    }
}

// MARK: - General

private struct GeneralSettingsView: View {
    @AppStorage(AppearanceMode.storageKey) private var appearanceMode: AppearanceMode = .system
    @AppStorage(MenuBarPlayerController.enabledStorageKey) private var showMenuBarPlayer = true
    @AppStorage(MenuBarPlayerLayoutMode.storageKey) private var menuBarLayoutRaw = MenuBarPlayerLayoutMode.compact.rawValue
    @AppStorage(MenuBarPlayerBackdropStyle.storageKey) private var menuBarBackdropRaw = MenuBarPlayerBackdropStyle.tint.rawValue
    @State private var accentState = AccentColorState.shared
    @State private var barAppearanceState = NowPlayingBarAppearanceState.shared
    @State private var scaleState = UIScaleState.shared
    @State private var languageState = AppLanguageState.shared
    @State private var lowercaseState = LowercaseUIState.shared
    @AppStorage(SidebarHoverStyle.storageKey) private var sidebarHoverStyle: SidebarHoverStyle = .list
    private let startpagePrefs = StartpagePreferences.shared
    private let debugPrefs = DebugHUDPreferences.shared

    private var tintStyleHint: LocalizedStringKey {
        switch barAppearanceState.tintStyle {
        case .prism: "preferences.bar_tint.prism_hint"
        case .aura: "preferences.bar_tint.aura_hint"
        case .horizon: "preferences.bar_tint.horizon_hint"
        case .liquidGlass: "preferences.bar_tint.liquid_glass_hint"
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            SettingsCard(title: "preferences.appearance.section", systemImage: "paintbrush") {
                SettingsRow(title: "preferences.appearance") {
                    SettingsPillPicker(
                        options: AppearanceMode.allCases,
                        selection: Binding(
                            get: { appearanceMode },
                            set: { newValue in
                                appearanceMode = newValue
                                newValue.apply()
                            },
                        ),
                    ) { mode in
                        Text(mode.titleKey)
                    }
                }

                SettingsRowDivider()

                VStack(spacing: 0) {
                    SettingsRow(
                        title: "preferences.language",
                        subtitle: languageState.needsRestart ? "preferences.language.restart_hint" : "preferences.language.hint",
                    ) {
                        HStack(spacing: 8) {
                            SettingsPillPicker(
                                options: AppLanguage.allCases,
                                selection: Bindable(languageState).selection,
                            ) { lang in
                                Text(verbatim: lang.shortLabel)
                            }

                            if languageState.needsRestart {
                                SettingsCapsuleButton(
                                    "preferences.language.restart",
                                    systemImage: "arrow.clockwise",
                                    role: .primary,
                                    size: .compact,
                                ) {
                                    languageState.restartApp(reopenSettingsTab: "general")
                                }
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                            }
                        }
                        .animation(MotionTokens.pill, value: languageState.needsRestart)
                    }
                }

                SettingsRowDivider()

                SettingsToggleRow(
                    title: "preferences.lowercase_ui.enabled",
                    subtitle: "preferences.lowercase_ui.hint",
                    isOn: Bindable(lowercaseState).isEnabled,
                )

                SettingsRowDivider()

                SettingsRow(title: "preferences.accent") {
                    HStack(spacing: 8) {
                        ForEach(AccentColorOption.allCases) { option in
                            let isSelected = accentState.option == option
                            Button {
                                withAnimation(MotionTokens.hover) {
                                    accentState.option = option
                                }
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(option.swatchColor)
                                        .frame(width: 19, height: 19)
                                        .overlay {
                                            Circle()
                                                .stroke(Color.primary.opacity(0.22), lineWidth: 0.8)
                                        }
                                    if isSelected {
                                        Circle()
                                            .stroke(Color.primary, lineWidth: 1.8)
                                            .frame(width: 25, height: 25)
                                    }
                                }
                                .frame(width: 26, height: 26)
                                .contentShape(.circle)
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .focusEffectDisabled()
                            .help(option.titleKey)
                            .accessibilityLabel(option.titleKey)
                        }
                    }
                }

                SettingsRowDivider()

                VStack(spacing: 8) {
                    SettingsRow(title: "preferences.scale", subtitle: "preferences.scale.hint") {
                        HStack(spacing: 8) {
                            Slider(
                                value: Binding(
                                    get: { Double(scaleState.scale) },
                                    set: { scaleState.scale = CGFloat($0) },
                                ),
                                in: Double(UIScaleState.minScale)...Double(UIScaleState.maxScale),
                                step: 0.05,
                            )
                            .frame(width: 148)

                            Text(verbatim: "\(scaleState.percentage)%")
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .frame(width: 38, alignment: .trailing)

                            if abs(scaleState.scale - 1.0) > 0.01 {
                                SettingsCapsuleButton("preferences.scale.reset", size: .compact) {
                                    withAnimation(MotionTokens.pill) {
                                        scaleState.scale = 1.0
                                    }
                                }
                            }
                        }
                    }
                    .padding(.bottom, -6)

                    HStack(spacing: 6) {
                        Spacer()
                        ForEach(UIScaleState.presets, id: \.self) { preset in
                            let pct = Int((preset * 100).rounded())
                            let isSelected = abs(scaleState.scale - preset) < 0.01
                            SettingsCapsuleButton(
                                verbatim: "\(pct)%",
                                role: .secondary,
                                size: .compact,
                                isActive: isSelected,
                            ) {
                                withAnimation(MotionTokens.pill) {
                                    scaleState.scale = preset
                                }
                            }
                        }
                    }
                    .padding(.bottom, 10)
                }
            }

            SettingsCard(title: "preferences.bar_tint.section", systemImage: "dock.rectangle") {
                SettingsToggleRow(
                    title: "preferences.bar_tint.enabled",
                    subtitle: "preferences.bar_tint.enabled_hint",
                    isOn: Bindable(barAppearanceState).isTintEnabled,
                )

                SettingsRowDivider()

                SettingsRow(
                    title: "preferences.bar_tint",
                    subtitle: tintStyleHint,
                ) {
                    SettingsPillPicker(
                        options: NowPlayingBarTintStyle.allCases,
                        selection: Bindable(barAppearanceState).tintStyle,
                    ) { style in
                        Text(style.titleKey)
                    }
                    .disabled(!barAppearanceState.isTintEnabled)
                }

                SettingsRowDivider()

                SettingsToggleRow(
                    title: "preferences.artwork_heart.enabled",
                    subtitle: "preferences.artwork_heart.enabled_hint",
                    isOn: Bindable(barAppearanceState).isArtworkHeartEnabled,
                )

                SettingsRowDivider()

                SettingsRow(
                    title: "preferences.sidebar_hover",
                    subtitle: sidebarHoverStyle.hintKey,
                ) {
                    SettingsPillPicker(
                        options: SidebarHoverStyle.allCases,
                        selection: $sidebarHoverStyle,
                    ) { style in
                        Text(style.titleKey)
                    }
                }
            }

            SettingsCard(title: "preferences.startpage.section", systemImage: "sparkles.rectangle.stack") {
                SettingsToggleRow(
                    title: "preferences.startpage.compact_recent",
                    subtitle: "preferences.startpage.compact_recent_hint",
                    isOn: Bindable(startpagePrefs).compactRecentlyPlayed,
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "preferences.startpage.focus_tabs",
                    subtitle: "preferences.startpage.focus_tabs_hint",
                    isOn: Bindable(startpagePrefs).focusTabsEnabled,
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "preferences.startpage.combine_top",
                    subtitle: "preferences.startpage.combine_top_hint",
                    isOn: Bindable(startpagePrefs).combinedTopSection,
                )
                SettingsRowDivider()
                SettingsRow(
                    title: "preferences.startpage.artwork_saturation",
                    subtitle: "preferences.startpage.artwork_saturation_hint",
                ) {
                    HStack(spacing: 8) {
                        Slider(
                            value: Bindable(startpagePrefs).artworkSaturation,
                            in: 0.0...1.0,
                            step: 0.05,
                        )
                        .frame(width: 148)

                        Text(verbatim: "\(Int((startpagePrefs.artworkSaturation * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .frame(width: 38, alignment: .trailing)
                    }
                }
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "preferences.startpage.genre_mixes",
                    isOn: Bindable(startpagePrefs).showGenreMixes,
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "preferences.startpage.made_for_you",
                    isOn: Bindable(startpagePrefs).showMadeForYou,
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "preferences.startpage.recommended_stations",
                    isOn: Bindable(startpagePrefs).showRecommendedStations,
                )
            }

            SettingsCard(title: "preferences.menubar.section", systemImage: "menubar.rectangle") {
                SettingsToggleRow(
                    title: "preferences.menubar.enable",
                    subtitle: "preferences.menubar.enable_hint",
                    isOn: Binding(
                        get: { showMenuBarPlayer },
                        set: { newValue in
                            showMenuBarPlayer = newValue
                            MenuBarPlayerController.shared.isEnabled = newValue
                        },
                    ),
                )
                SettingsRowDivider()
                SettingsRow(title: "preferences.menubar.size") {
                    SettingsPillPicker(
                        options: MenuBarPlayerLayoutMode.allCases,
                        selection: Binding(
                            get: { MenuBarPlayerLayoutMode(rawValue: menuBarLayoutRaw) ?? .compact },
                            set: { newValue in
                                menuBarLayoutRaw = newValue.rawValue
                                MenuBarPlayerController.shared.layoutMode = newValue
                            },
                        ),
                    ) { mode in
                        Text(mode == .compact ? "preferences.menubar.size.compact" : "preferences.menubar.size.large")
                    }
                    .disabled(!showMenuBarPlayer)
                }
                SettingsRowDivider()
                SettingsRow(title: "preferences.menubar.backdrop") {
                    SettingsPillPicker(
                        options: MenuBarPlayerBackdropStyle.allCases,
                        selection: Binding(
                            get: { MenuBarPlayerBackdropStyle(rawValue: menuBarBackdropRaw) ?? .tint },
                            set: { newValue in
                                menuBarBackdropRaw = newValue.rawValue
                                MenuBarPlayerController.shared.backdropStyle = newValue
                            },
                        ),
                    ) { style in
                        switch style {
                        case .tint: Text("preferences.menubar.backdrop.prism")
                        case .gradient: Text("preferences.menubar.backdrop.gradient")
                        case .liquidGlass: Text("preferences.menubar.backdrop.liquid_glass")
                        }
                    }
                    .disabled(!showMenuBarPlayer)
                }
            }

            UpdatesSettingsSection()

            SettingsCard(title: "preferences.debug.section", systemImage: "waveform.path.ecg") {
                SettingsToggleRow(
                    title: "preferences.debug.perf_hud",
                    subtitle: "preferences.debug.perf_hud_hint",
                    isOn: Bindable(debugPrefs).isPerformanceHUDEnabled,
                )
                SettingsRowDivider()
                SettingsRow(title: "preferences.debug.perf_hud_side") {
                    SettingsPillPicker(
                        options: DebugHUDPreferences.Side.allCases,
                        selection: Bindable(debugPrefs).side,
                    ) { side in
                        Text(side.titleKey)
                    }
                    .disabled(!debugPrefs.isPerformanceHUDEnabled)
                }
            } trailing: {
                SettingsStatusBadge("preferences.debug.badge", color: .secondary, showDot: false)
            }
        }
    }
}

// MARK: - Updates

private struct UpdatesSettingsSection: View {
    private let updater = AppUpdater.shared
    @State private var showNotes = true

    private var badgeInfo: (text: String, color: Color) {
        switch updater.state {
        case .checking:
            (String(localized: "updates.status.checking"), .secondary)
        case let .downloading(progress):
            (String(localized: "updates.downloading \(Int((progress * 100).rounded()))"), .blue)
        case .verifying:
            (String(localized: "updates.verifying"), .blue)
        case .installing:
            (String(localized: "updates.installing"), .blue)
        case .upToDate:
            (String(localized: "updates.up_to_date"), .green)
        case let .available(release):
            (String(localized: "updates.status.available \(release.version)"), .orange)
        case .failed:
            (String(localized: "updates.status.error"), .red)
        case .idle:
            (String(localized: "updates.status.idle"), .secondary)
        }
    }

    private var currentVersionLabel: String {
        "v\(AppUpdater.currentVersion) (\(AppUpdater.currentBuild))"
    }

    var body: some View {
        let badge = badgeInfo
        SettingsCard(
            title: "updates.section",
            systemImage: "arrow.triangle.2.circlepath",
            footer: "updates.footer",
        ) {
            SettingsRow(
                title: "updates.current_version",
                subtitle: updater.availableRelease != nil ? "updates.new_version_ready" : "updates.check_subtitle",
            ) {
                HStack(spacing: 8) {
                    Text(verbatim: currentVersionLabel)
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)

                    if let release = updater.availableRelease, !updater.state.isBusy {
                        SettingsCapsuleButton(
                            release.canInstallInPlace ? "updates.install_short" : "updates.open_release",
                            systemImage: release.canInstallInPlace ? "arrow.down.circle.fill" : "arrow.up.right",
                            role: .primary,
                            size: .compact,
                        ) {
                            updater.presentUpdatePrompt()
                        }
                    } else {
                        SettingsCapsuleButton(
                            updater.state.isBusy ? "updates.status.checking" : "updates.check_now",
                            size: .compact,
                        ) {
                            Task { @MainActor in
                                await updater.checkForUpdates(manual: true)
                            }
                        }
                        .disabled(updater.state.isBusy)
                    }
                }
            }

            SettingsRowDivider()

            SettingsToggleRow(
                title: "updates.auto_check",
                subtitle: "updates.auto_check_hint",
                isOn: Bindable(updater).autoCheckEnabled,
            )

            SettingsRowDivider()

            SettingsToggleRow(
                title: "updates.include_experimental",
                subtitle: "updates.include_experimental_hint",
                isOn: Bindable(updater).includeExperimental,
            )

            if let release = updater.availableRelease {
                SettingsRowDivider()
                SetupGuideAccordion(titleKey: "updates.whats_new", isExpanded: $showNotes) {
                    VStack(alignment: .leading, spacing: 6) {
                        if release.noteLines.isEmpty {
                            Text("updates.notes_empty")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(release.noteLines.enumerated()), id: \.offset) { _, line in
                                HStack(alignment: .top, spacing: 6) {
                                    Text(verbatim: "•")
                                        .foregroundStyle(.secondary)
                                    Text(verbatim: line)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.primary.opacity(0.9))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        if release.canInstallInPlace {
                            Text("updates.dialog.audio_permission_note")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                        }
                    }
                }
            }

            if let err = updater.lastError {
                SettingsRowDivider()
                Text(verbatim: err)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            }
        } trailing: {
            SettingsStatusBadge(verbatim: badge.text, color: badge.color)
        }
    }
}

// MARK: - Playback

private struct PlaybackSettingsView: View {
    private let audioPrefs = SmartAudioPreferences.shared

    var body: some View {
        VStack(spacing: 16) {
            SoloistSection()

            SettingsCard(
                title: "preferences.playback.controls_section",
                systemImage: "cursorarrow.click",
            ) {
                SettingsToggleRow(
                    title: "preferences.playback.play_single_click",
                    subtitle: "preferences.playback.play_single_click_footer",
                    isOn: Bindable(audioPrefs).playOnSingleClick,
                )
            }

            SmartAudioSection()
        }
    }
}

private struct SmartAudioSection: View {
    private let prefs = SmartAudioPreferences.shared
    private let manager = SmartAudioDeviceManager.shared

    var body: some View {
        SettingsCard(
            title: "preferences.audio.section",
            systemImage: "headphones",
            footer: "preferences.audio.footer",
        ) {
            SettingsToggleRow(
                title: "preferences.audio.auto_pause",
                subtitle: "preferences.audio.auto_pause_hint",
                isOn: Bindable(prefs).autoPauseOnDisconnect,
            )
            SettingsRowDivider()
            SettingsToggleRow(
                title: "preferences.audio.remember_volume",
                subtitle: "preferences.audio.remember_volume_hint",
                isOn: Bindable(prefs).rememberPerOutputVolume,
            )
            if !prefs.savedVolumesByUID.isEmpty {
                SettingsRowDivider()
                SettingsRow(title: "preferences.audio.saved_outputs") {
                    HStack(spacing: 8) {
                        Text(verbatim: "\(prefs.savedVolumesByUID.count)")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                        SettingsCapsuleButton("preferences.audio.clear_volumes", size: .compact) {
                            prefs.clearSavedVolumes()
                        }
                    }
                }
            }
            if let activeName = manager.activeOutputName {
                SettingsRowDivider()
                SettingsRow(title: "preferences.audio.current_output") {
                    SettingsStatusBadge(verbatim: activeName, color: .accentColor, showDot: false)
                }
            }
        }
    }
}

private struct SoloistSection: View {
    @AppStorage(SoloistEngine.setUpKey) private var isSetUp = false
    @State private var key = ""
    @State private var isChangingKey = false
    @State private var showGuide = false
    private let engine = SoloistEngine.shared

    var body: some View {
        SettingsCard(
            title: "Spotify Soloist",
            systemImage: "hifispeaker",
            footer: "soloist.footer",
        ) {
            if isSetUp && isFailed {
                SettingsRow(title: "soloist.status") {
                    Text(statusText)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                }
                SettingsRowDivider()
            }

            if !editsKey {
                SettingsRow(title: "soloist.key") {
                    HStack(spacing: 8) {
                        SettingsStatusBadge("soloist.key_saved", color: .green)
                        SettingsCapsuleButton("soloist.edit_key", size: .compact) {
                            isChangingKey = true
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    SettingsSecureField(placeholder: "soloist.key", text: $key)
                    HStack(spacing: 8) {
                        SettingsLinkCapsule(
                            titleKey: "soloist.get_key",
                            destination: URL(string: "https://developer.spotify.com/dashboard/soloist")!,
                        )
                        Spacer()
                        if isChangingKey {
                            SettingsCapsuleButton("action.cancel", size: .compact) {
                                key = ""
                                isChangingKey = false
                            }
                        }
                        SettingsCapsuleButton(
                            isSetUp ? "soloist.change_key" : "soloist.use",
                            role: .primary,
                            size: .compact,
                        ) {
                            let entered = key
                            key = ""
                            isChangingKey = false
                            Task { await engine.choose(key: entered) }
                        }
                        .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.vertical, 10)
            }

            if isSetUp, let build = engine.build {
                SettingsRowDivider()
                SettingsRow(title: "soloist.version") {
                    HStack(spacing: 8) {
                        if engine.isReinstalling {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(verbatim: build.version)
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                        SettingsCapsuleButton("soloist.reinstall", size: .compact) {
                            Task { await engine.reinstall() }
                        }
                        .disabled(engine.isReinstalling || engine.status == .installing || engine.status == .starting)
                    }
                }
                if let reinstallError = engine.reinstallError {
                    Text(verbatim: reinstallError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.bottom, 8)
                }
                SettingsRowDivider()
                SettingsRow(title: "soloist.validity") {
                    Text("soloist.validity_value \(Self.daysLeft(until: build.expires)) \(build.expires.formatted(date: .abbreviated, time: .omitted))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            if let deviceId = engine.readyDeviceId {
                SettingsRowDivider()
                QualityPicker()
                    .task(id: deviceId) { await engine.loadAudioQuality() }
            }

            SettingsRowDivider()
            SetupGuideAccordion(titleKey: "onboarding.guide.show", isExpanded: $showGuide) {
                VStack(alignment: .leading, spacing: 8) {
                    guideBullet("onboarding.soloist.quick_step_1")
                    guideBullet("onboarding.soloist.quick_step_2")
                    guideBullet("onboarding.soloist.quick_step_3")
                    guideBullet("onboarding.soloist.detail_3")
                    guideBullet("onboarding.soloist.detail_4")
                }
            }
        } trailing: {
            if isSetUp {
                SettingsStatusBadge(verbatim: statusBadgeLabel, color: statusColor)
            }
        }
    }

    private static func daysLeft(until expiry: Date) -> String {
        dayFormatter.string(from: Date(), to: max(expiry, Date())) ?? ""
    }

    private static let dayFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day]
        formatter.unitsStyle = .full
        return formatter
    }()

    private var editsKey: Bool {
        !isSetUp || isChangingKey || isFailed
    }

    private var isFailed: Bool {
        if case .failed = engine.status { true } else { false }
    }

    private var statusBadgeLabel: String {
        switch engine.status {
        case .off: String(localized: "soloist.status.off")
        case .installing: String(localized: "soloist.status.installing")
        case .starting: String(localized: "soloist.status.starting")
        case .waitingForPairing: String(localized: "soloist.status.pairing")
        case .ready where PlayerModel.shared.isPlayingHere: String(localized: "soloist.status.playing")
        case .ready: String(localized: "soloist.status.ready")
        case .failed: String(localized: "soloist.status.off")
        }
    }

    private var statusText: String {
        if case let .failed(message) = engine.status { return message }
        return statusBadgeLabel
    }

    private var statusColor: Color {
        switch engine.status {
        case .ready: .green
        case .installing, .starting, .waitingForPairing: .orange
        case .failed: .red
        case .off: .secondary
        }
    }
}

private struct QualityPicker: View {
    private let engine = SoloistEngine.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("soloist.quality")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Picker("soloist.quality", selection: Binding(
                    get: { engine.audioQuality },
                    set: { quality in
                        guard let quality else { return }
                        Task { await engine.setAudioQuality(quality) }
                    },
                )) {
                    ForEach(AudioQuality.allCases, id: \.self) { quality in
                        Text(Self.title(quality)).tag(Optional(quality))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 210)
                .disabled(engine.audioQuality == nil)
            }

            Text(verbatim: engine.audioQualityError ?? String(localized: "soloist.quality.next_song"))
                .font(.system(size: 11.5))
                .foregroundStyle(engine.audioQualityError == nil ? .secondary : Color.red)
        }
        .padding(.vertical, 10)
    }

    private static func title(_ quality: AudioQuality) -> LocalizedStringKey {
        switch quality {
        case .automatic: "soloist.quality.automatic"
        case .low: "soloist.quality.low"
        case .normal: "soloist.quality.normal"
        case .high: "soloist.quality.high"
        case .veryHigh: "soloist.quality.very_high"
        case .lossless: "soloist.quality.lossless"
        }
    }
}

// MARK: - Lyrics & Genius

private struct LyricsSettingsView: View {
    private let prefs = LyricsPreferences.shared
    private let genius = GeniusStore.shared
    private let dictionary = OfflineDictionaryStore.shared

    @State private var tokenInput = ""
    @State private var isEditingToken = false
    @State private var saveError: String?
    @State private var selectedDictPairId = ""
    @State private var showGeniusGuide = false

    var body: some View {
        VStack(spacing: 16) {
            SettingsCard(
                title: "lyrics.settings.translation_section",
                systemImage: "translate",
            ) {
                SettingsRow(title: "lyrics.settings.target_language") {
                    Picker("lyrics.settings.target_language", selection: Bindable(prefs).targetLanguageCode) {
                        Text(verbatim: LyricsLanguageCatalog.displayName(for: LyricsLanguageCatalog.autoCode))
                            .tag(LyricsLanguageCatalog.autoCode)
                        Divider()
                        ForEach(LyricsLanguageCatalog.supportedTargetCodes, id: \.self) { code in
                            Text(verbatim: LyricsLanguageCatalog.displayName(for: code))
                                .tag(code)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 210)
                }
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "lyrics.settings.dual_subtitles",
                    subtitle: "preferences.lyrics.dual_subtitles_hint",
                    isOn: Bindable(prefs).dualSubtitlesEnabled,
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "lyrics.settings.translate_genius",
                    subtitle: "preferences.lyrics.translate_genius_hint",
                    isOn: Bindable(prefs).translateGeniusAnnotations,
                )
            }

            LyricsTimingSection(prefs: prefs)

            SettingsCard(
                title: "lyrics.settings.dictionary_section",
                systemImage: "character.book.closed",
                footer: "lyrics.settings.dictionary_footer",
            ) {
                offlineDictionarySection
            }

            SettingsCard(
                title: "Genius",
                systemImage: "sparkles",
                footer: "lyrics.settings.genius_footer",
            ) {
                if genius.hasToken && !isEditingToken {
                    SettingsRow(title: "lyrics.settings.genius_token") {
                        HStack(spacing: 8) {
                            SettingsCapsuleButton("soloist.edit_key", size: .compact) {
                                isEditingToken = true
                                saveError = nil
                            }
                            SettingsCapsuleButton("action.remove", role: .destructive, size: .compact) {
                                KeychainManager.clearGeniusToken()
                                genius.invalidateAll()
                            }
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        SettingsSecureField(placeholder: "lyrics.settings.genius_token", text: $tokenInput)
                        HStack(spacing: 8) {
                            SettingsLinkCapsule(
                                titleKey: "lyrics.settings.get_genius_token",
                                destination: URL(string: "https://genius.com/api-clients")!,
                            )
                            Spacer()
                            if isEditingToken {
                                SettingsCapsuleButton("action.cancel", size: .compact) {
                                    tokenInput = ""
                                    isEditingToken = false
                                    saveError = nil
                                }
                            }
                            SettingsCapsuleButton("playlist.edit_details.save", role: .primary, size: .compact) {
                                let trimmed = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                do {
                                    try KeychainManager.saveGeniusToken(trimmed)
                                    tokenInput = ""
                                    isEditingToken = false
                                    saveError = nil
                                    genius.invalidateAll()
                                } catch {
                                    saveError = error.localizedDescription
                                }
                            }
                            .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.vertical, 10)
                }

                if let saveError {
                    Text(verbatim: saveError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.bottom, 8)
                }

                SettingsRowDivider()
                SetupGuideAccordion(titleKey: "onboarding.guide.show", isExpanded: $showGeniusGuide) {
                    VStack(alignment: .leading, spacing: 8) {
                        guideBullet("onboarding.extras.genius_guide_1")
                        guideBullet("onboarding.extras.genius_guide_2")
                        guideBullet("onboarding.extras.genius_guide_3")
                    }
                }
            } trailing: {
                if genius.hasToken {
                    SettingsStatusBadge("soloist.key_saved", color: .green)
                } else {
                    SettingsStatusBadge("preferences.status.not_set", color: .secondary)
                }
            }
        }
        .onAppear {
            dictionary.refreshState()
            syncSelectedDictPairIfNeeded(forceTargetMatch: true)
        }
        .onChange(of: prefs.targetLanguageCode) { _, _ in
            syncSelectedDictPairIfNeeded(forceTargetMatch: true)
        }
        .onChange(of: dictionary.catalogPairs.count) { _, _ in
            syncSelectedDictPairIfNeeded(forceTargetMatch: false)
        }
    }

    private func syncSelectedDictPairIfNeeded(forceTargetMatch: Bool) {
        let targetPairs = dictionary.pairs(forTarget: prefs.effectiveTargetLanguage)
        if !forceTargetMatch,
           !selectedDictPairId.isEmpty,
           dictionary.catalogPairs.contains(where: { $0.id == selectedDictPairId })
        {
            return
        }
        if forceTargetMatch, targetPairs.contains(where: { $0.id == selectedDictPairId }) {
            return
        }
        if let installedForTarget = targetPairs.first(where: { dictionary.isInstalled(pairId: $0.id) }) {
            selectedDictPairId = installedForTarget.id
        } else if let first = targetPairs.first ?? dictionary.catalogPairs.first {
            selectedDictPairId = first.id
        }
    }

    private func isDictionaryPairActive(_ pairId: String) -> Bool {
        guard let pairTarget = dictionary.targetLanguageCode(forPairId: pairId) else { return false }
        let activeTarget = prefs.effectiveTargetLanguage
        if pairTarget == activeTarget { return true }
        guard let pairIso = FreeDictLanguageMap.bcpToIso3[pairTarget],
              let activeIso = FreeDictLanguageMap.bcpToIso3[activeTarget]
        else { return false }
        return pairIso == activeIso
    }

    private func activateDictionaryLanguage(pairId: String) {
        guard let target = dictionary.targetLanguageCode(forPairId: pairId) else { return }
        selectedDictPairId = pairId
        if !isDictionaryPairActive(pairId) {
            prefs.targetLanguageCode = target
        }
    }

    @ViewBuilder
    private var offlineDictionarySection: some View {
        let installed = dictionary.installedList()
        let activeDownloadIds = dictionary.pairStates.compactMap { id, st -> String? in
            if case .downloading = st { return id }
            if case .failed = st { return id }
            return nil
        }.sorted()
        let target3 = FreeDictLanguageMap.bcpToIso3[prefs.effectiveTargetLanguage]
        let targetPairs = dictionary.pairs(forTarget: prefs.effectiveTargetLanguage)
        let otherPairs = dictionary.catalogPairs.filter { $0.target3 != target3 }

        if !dictionary.catalogPairs.isEmpty {
            HStack(spacing: 10) {
                Picker("lyrics.settings.dictionary_pair", selection: $selectedDictPairId) {
                    if !targetPairs.isEmpty {
                        Section(LyricsLanguageCatalog.localizedName(for: prefs.effectiveTargetLanguage)) {
                            ForEach(targetPairs) { pair in
                                Text(verbatim: pairLabel(pair)).tag(pair.id)
                            }
                        }
                    }
                    if !otherPairs.isEmpty {
                        Section(String(localized: "lyrics.settings.dictionary_all_pairs")) {
                            ForEach(otherPairs) { pair in
                                Text(verbatim: pairLabel(pair)).tag(pair.id)
                            }
                        }
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)

                dictionaryActionControl(for: selectedDictPairId, includeUseToggle: true)
                    .layoutPriority(1)
            }
            .padding(.vertical, 10)
        }

        ForEach(activeDownloadIds.filter { id in !installed.contains(where: { $0.pairId == id }) && id != selectedDictPairId }, id: \.self) { pairId in
            SettingsRowDivider()
            offlinePairRow(pairId: pairId)
        }

        if !installed.isEmpty {
            ForEach(installed, id: \.pairId) { meta in
                SettingsRowDivider()
                offlinePairRow(pairId: meta.pairId)
            }
        } else {
            SettingsRowDivider()
            Text("lyrics.settings.dictionary_not_installed")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
        }
    }

    private func pairLabel(_ pair: FreeDictPairInfo) -> String {
        let sizeStr = pair.sizeBytes > 0
            ? " · " + ByteCountFormatter.string(fromByteCount: pair.sizeBytes, countStyle: .file)
            : ""
        let installedMark = dictionary.isInstalled(pairId: pair.id) ? " ✓" : ""
        return "\(pair.displayName)\(sizeStr)\(installedMark)"
    }

    @ViewBuilder
    private func dictionaryActionControl(for pairId: String, includeUseToggle: Bool = false) -> some View {
        switch dictionary.state(for: pairId) {
        case .notInstalled:
            SettingsCapsuleButton("lyrics.settings.dictionary_download", systemImage: "arrow.down.circle", role: .primary, size: .compact) {
                dictionary.downloadDictionary(pairId: pairId)
            }

        case let .downloading(progress, _):
            HStack(spacing: 8) {
                ProgressView(value: progress, total: 1.0)
                    .frame(width: 72)
                SettingsCapsuleButton("action.cancel", size: .compact) {
                    dictionary.cancelDownload(pairId: pairId)
                }
            }

        case .installed:
            HStack(spacing: 6) {
                if includeUseToggle {
                    if isDictionaryPairActive(pairId) {
                        SettingsStatusBadge("lyrics.settings.dictionary_active", color: .green)
                    } else {
                        SettingsCapsuleButton("lyrics.settings.dictionary_use", role: .primary, size: .compact) {
                            activateDictionaryLanguage(pairId: pairId)
                        }
                    }
                }
                SettingsCapsuleButton("lyrics.settings.dictionary_redownload", size: .compact) {
                    dictionary.downloadDictionary(pairId: pairId)
                }
                SettingsCapsuleButton("lyrics.settings.dictionary_remove", role: .destructive, size: .compact) {
                    dictionary.deleteDictionary(pairId: pairId)
                }
            }

        case .failed:
            SettingsCapsuleButton("common.try_again", size: .compact) {
                dictionary.downloadDictionary(pairId: pairId)
            }
        }
    }

    @ViewBuilder
    private func offlinePairRow(pairId: String) -> some View {
        let title = dictionary.displayName(forPairId: pairId)
        switch dictionary.state(for: pairId) {
        case .notInstalled:
            SettingsRow(verbatim: title) {
                dictionaryActionControl(for: pairId)
            }

        case let .downloading(progress, stage):
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .medium))
                    HStack(spacing: 4) {
                        Text(dictionaryStageTitle(stage))
                        Text(verbatim: "\(Int((progress * 100).rounded()))%")
                    }
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                Spacer()
                dictionaryActionControl(for: pairId)
            }
            .padding(.vertical, 10)

        case let .installed(_, entryCount, sizeBytes):
            let formattedSize = ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .medium))
                    Text("lyrics.settings.dictionary_installed \(entryCount) \(formattedSize)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                dictionaryActionControl(for: pairId, includeUseToggle: true)
            }
            .padding(.vertical, 10)

        case let .failed(message):
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .medium))
                    Text(verbatim: message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                Spacer()
                dictionaryActionControl(for: pairId)
            }
            .padding(.vertical, 10)
        }
    }

    private func dictionaryStageTitle(_ stage: OfflineDictionaryStage) -> LocalizedStringKey {
        switch stage {
        case .fetchingCatalog: "lyrics.settings.dictionary_status_catalog"
        case .downloadingArchive: "lyrics.settings.dictionary_status_downloading"
        case .unpacking: "lyrics.settings.dictionary_status_unpacking"
        case .indexing: "lyrics.settings.dictionary_status_indexing"
        }
    }
}

private struct LyricsTimingSection: View {
    @Bindable var prefs: LyricsPreferences
    private let playback = PlaybackViewModel.shared

    var body: some View {
        SettingsCard(
            title: "lyrics.settings.timing_section",
            systemImage: "metronome",
            footer: "lyrics.settings.timing_footer",
        ) {
            SettingsRow(title: "lyrics.settings.global_offset") {
                HStack(spacing: 8) {
                    if prefs.globalOffsetMs != 0 {
                        SettingsCapsuleButton("preferences.scale.reset", size: .compact) {
                            withAnimation(MotionTokens.pill) {
                                prefs.globalOffsetMs = 0
                            }
                        }
                    }
                    Slider(
                        value: Binding(
                            get: { Double(prefs.globalOffsetMs) / 1000.0 },
                            set: { prefs.globalOffsetMs = Int(($0 * 10.0).rounded()) * 100 },
                        ),
                        in: -5.0...5.0,
                    )
                    .frame(width: 148)
                    Text(verbatim: formatSeconds(prefs.globalOffsetMs))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .frame(width: 44, alignment: .trailing)
                }
            }

            if let track = playback.currentTrack {
                let perTrack = prefs.perTrackOffsetMs(for: track.id)
                SettingsRowDivider()
                SettingsRow(verbatim: track.name, subtitle: "preferences.lyrics.timing_track_hint") {
                    HStack(spacing: 4) {
                        stepButton("−0.5", trackId: track.id, delta: -500)
                        stepButton("−0.1", trackId: track.id, delta: -100)
                        SettingsCapsuleButton(
                            verbatim: formatSeconds(perTrack),
                            size: .compact,
                            isActive: perTrack != 0,
                        ) {
                            prefs.resetOffset(for: track.id)
                        }
                        .disabled(perTrack == 0)
                        stepButton("+0.1", trackId: track.id, delta: 100)
                        stepButton("+0.5", trackId: track.id, delta: 500)
                    }
                }
            }

            if !prefs.perTrackOffsetsMs.isEmpty {
                SettingsRowDivider()
                SettingsRow(title: "lyrics.settings.saved_track_offsets") {
                    HStack(spacing: 8) {
                        Text(verbatim: "\(prefs.perTrackOffsetsMs.count)")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                        SettingsCapsuleButton("lyrics.settings.clear_track_offsets", role: .destructive, size: .compact) {
                            prefs.clearAllPerTrackOffsets()
                        }
                    }
                }
            }
        }
    }

    private func stepButton(_ label: String, trackId: String, delta: Int) -> some View {
        SettingsCapsuleButton(verbatim: label, size: .compact) {
            prefs.adjustOffset(by: delta, for: trackId)
        }
    }

    private func formatSeconds(_ ms: Int) -> String {
        if ms == 0 { return "0.0s" }
        return String(format: "%+.1fs", Double(ms) / 1000.0)
    }
}

// MARK: - Storage & Smart Cache

private struct StorageSettingsView: View {
    private let cachePrefs = CachePreferences.shared
    private let cacheManager = SmartCacheManager.shared
    private let localLibrary = LocalLibraryStore.shared
    @State private var didClearRecently = false
    @State private var soloistCacheBytes: Int64 = 0
    @State private var soloistLimitMB: Int = SoloistEngine.cacheSizeMB
    @State private var isClearingSoloist = false
    @State private var didClearSoloist = false

    private static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.includesUnit = true
        return f
    }()

    private func formatted(_ bytes: Int64) -> String {
        if bytes <= 0 {
            return String(localized: "preferences.cache.empty")
        }
        return Self.formatter.string(fromByteCount: bytes)
    }

    private func countSubtitle(bytes: Int64, count: Int) -> String {
        if bytes <= 0 && count == 0 {
            return String(localized: "preferences.cache.empty")
        }
        let size = Self.formatter.string(fromByteCount: bytes)
        return "\(count) · \(size)"
    }

    var body: some View {
        let usage = cacheManager.usage
        let limitBytes = max(1, cachePrefs.budget.totalBytes)
        let artworkTotal = usage.artworkBytes + usage.legacyURLCacheBytes

        VStack(spacing: 16) {
            SettingsCard(
                title: "preferences.cache.section",
                systemImage: "internaldrive",
                footer: "preferences.cache.footer",
            ) {
                SettingsToggleRow(
                    title: "preferences.cache.enabled",
                    subtitle: "preferences.cache.enabled_hint",
                    isOn: Bindable(cachePrefs).isEnabled,
                )
                SettingsRowDivider()
                SettingsRow(title: "preferences.cache.limit") {
                    SettingsPillPicker(
                        options: CachePreferences.diskLimitPresetsMB,
                        selection: Bindable(cachePrefs).maxDiskMB,
                    ) { mb in
                        Text(verbatim: "\(mb) MB")
                    }
                    .disabled(!cachePrefs.isEnabled)
                }
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "preferences.cache.restore_session",
                    subtitle: "preferences.cache.restore_session_hint",
                    isOn: Bindable(cachePrefs).restoreLastSession,
                )
                .disabled(!cachePrefs.isEnabled)
            }

            SettingsCard(
                title: "preferences.cache.usage_section",
                systemImage: "chart.bar.xaxis",
            ) {
                CacheUsageBar(
                    artworkBytes: artworkTotal,
                    lyricsBytes: usage.lyricsBytes,
                    translationsBytes: usage.translationsBytes,
                    geniusBytes: usage.geniusBytes,
                    sessionBytes: usage.sessionBytes,
                    limitBytes: limitBytes,
                )
                .padding(.vertical, 12)

                SettingsRowDivider()
                cacheLegendRow(color: .accentColor, title: "preferences.cache.artwork", value: countSubtitle(bytes: artworkTotal, count: usage.artworkCount))
                SettingsRowDivider()
                cacheLegendRow(color: .blue.opacity(0.85), title: "preferences.cache.lyrics", value: countSubtitle(bytes: usage.lyricsBytes, count: usage.lyricsCount))
                SettingsRowDivider()
                cacheLegendRow(color: .green.opacity(0.85), title: "preferences.cache.translations", value: formatted(usage.translationsBytes))
                SettingsRowDivider()
                cacheLegendRow(color: .orange.opacity(0.85), title: "preferences.cache.genius", value: countSubtitle(bytes: usage.geniusBytes, count: usage.geniusCount))
                SettingsRowDivider()
                cacheLegendRow(color: .secondary.opacity(0.7), title: "preferences.cache.session", value: formatted(usage.sessionBytes))
                SettingsRowDivider()

                SettingsRow(title: "preferences.cache.total") {
                    HStack(spacing: 8) {
                        if didClearRecently {
                            SettingsStatusBadge("preferences.cache.cleared", color: .green)
                                .transition(.opacity)
                        }
                        Text(verbatim: "\(formatted(usage.totalBytes)) / \(cachePrefs.maxDiskMB) MB")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        SettingsCapsuleButton("preferences.cache.clear", role: .destructive, size: .compact) {
                            Task {
                                await cacheManager.clearAll()
                                withAnimation(MotionTokens.fade) { didClearRecently = true }
                                try? await Task.sleep(for: .seconds(2))
                                withAnimation(MotionTokens.fade) { didClearRecently = false }
                            }
                        }
                        .disabled(cacheManager.isClearing || usage.totalBytes == 0)
                    }
                }
            }

            SettingsCard(
                title: "preferences.soloist_cache.section",
                systemImage: "waveform",
                footer: "preferences.soloist_cache.footer",
            ) {
                SettingsRow(title: "preferences.soloist_cache.limit") {
                    SettingsPillPicker(
                        options: SoloistEngine.cacheSizePresetsMB,
                        selection: Binding(
                            get: { soloistLimitMB },
                            set: { newValue in
                                soloistLimitMB = newValue
                                Task {
                                    await SoloistEngine.shared.updateCacheLimitMB(newValue)
                                    await refreshSoloistCacheSize()
                                }
                            },
                        ),
                    ) { mb in
                        Text(verbatim: mb == 0 ? String(localized: "preferences.soloist_cache.unlimited") : (mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"))
                    }
                }
                SettingsRowDivider()
                SettingsRow(title: "preferences.soloist_cache.usage") {
                    HStack(spacing: 8) {
                        if didClearSoloist {
                            SettingsStatusBadge("preferences.cache.cleared", color: .green)
                                .transition(.opacity)
                        }
                        Text(verbatim: formatted(soloistCacheBytes))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        SettingsCapsuleButton("preferences.cache.clear", role: .destructive, size: .compact) {
                            guard !isClearingSoloist else { return }
                            isClearingSoloist = true
                            Task {
                                await SoloistEngine.shared.clearAudioCache()
                                await refreshSoloistCacheSize()
                                isClearingSoloist = false
                                withAnimation(MotionTokens.fade) { didClearSoloist = true }
                                try? await Task.sleep(for: .seconds(2))
                                withAnimation(MotionTokens.fade) { didClearSoloist = false }
                            }
                        }
                        .disabled(isClearingSoloist || soloistCacheBytes == 0)
                    }
                }
            }

            SettingsCard(
                title: "local.settings.section",
                systemImage: "folder",
                footer: "local.settings.footer",
            ) {
                SettingsToggleRow(
                    title: "local.settings.show_in_sidebar",
                    isOn: Bindable(localLibrary).showInSidebar,
                )
                SettingsRowDivider()

                if localLibrary.folders.isEmpty {
                    Text("local.settings.no_folders")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 10)
                } else {
                    ForEach(localLibrary.folders) { folder in
                        SettingsRow(verbatim: folder.displayName) {
                            HStack(spacing: 6) {
                                Text(verbatim: "\(localLibrary.trackCount(inFolder: folder.id)) · \(formatted(localLibrary.sizeBytes(inFolder: folder.id)))")
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                SettingsIconButton(systemImage: "arrow.clockwise") {
                                    localLibrary.rescanFolder(id: folder.id)
                                }
                                .disabled(localLibrary.isScanning)
                                SettingsIconButton(systemImage: "trash", destructive: true) {
                                    localLibrary.removeFolder(id: folder.id)
                                }
                            }
                        }
                        SettingsRowDivider()
                    }
                }

                HStack(spacing: 8) {
                    SettingsCapsuleButton("local.add_folder", systemImage: "folder.badge.plus", role: .primary, size: .compact) {
                        localLibrary.presentAddFolderPanel()
                    }
                    if !localLibrary.folders.isEmpty {
                        SettingsCapsuleButton("local.rescan", systemImage: "arrow.clockwise", size: .compact) {
                            localLibrary.rescanAllFolders()
                        }
                        .disabled(localLibrary.isScanning)
                    }
                    Spacer()
                    Text(verbatim: formatted(localLibrary.totalSizeBytes))
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 10)
            }
        }
        .task {
            await cacheManager.refreshUsage()
            await refreshSoloistCacheSize()
        }
    }

    private func cacheLegendRow(color: Color, title: LocalizedStringKey, value: String) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
            Spacer()
            Text(verbatim: value)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }

    private func refreshSoloistCacheSize() async {
        let bytes = await Task.detached(priority: .utility) {
            SoloistEngine.currentCacheUsageBytes()
        }.value
        soloistCacheBytes = bytes
    }
}

private struct CacheUsageBar: View {
    let artworkBytes: Int64
    let lyricsBytes: Int64
    let translationsBytes: Int64
    let geniusBytes: Int64
    let sessionBytes: Int64
    let limitBytes: Int64

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let segments: [(bytes: Int64, color: Color)] = [
                (artworkBytes, .accentColor),
                (lyricsBytes, .blue.opacity(0.85)),
                (translationsBytes, .green.opacity(0.85)),
                (geniusBytes, .orange.opacity(0.85)),
                (sessionBytes, .secondary.opacity(0.70)),
            ]
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                HStack(spacing: 1.5) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                        if seg.bytes > 0 {
                            let frac = min(1.0, max(0.008, Double(seg.bytes) / Double(limitBytes)))
                            Capsule()
                                .fill(seg.color)
                                .frame(width: max(4, w * frac))
                        }
                    }
                }
                .animation(MotionTokens.fade, value: artworkBytes + lyricsBytes + translationsBytes + geniusBytes + sessionBytes)
            }
            .clipShape(Capsule())
        }
        .frame(height: 8)
    }
}

// MARK: - Shortcuts

private struct ShortcutsSettingsView: View {
    private let store = AppShortcutStore.shared
    @State private var activeRecorder: RecorderTarget?
    @State private var conflictMessage: String?

    private enum RecorderTarget: Equatable {
        case app(AppShortcut)
        case global(GlobalShortcutAction)
    }

    var body: some View {
        VStack(spacing: 16) {
            if let conflictMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(verbatim: conflictMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.orange.opacity(0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75),
                        ),
                )
            }

            SettingsCard(
                title: "shortcut.global.section",
                systemImage: "globe",
                footer: "shortcut.global.footer",
            ) {
                SettingsToggleRow(
                    title: "shortcut.global.enable",
                    isOn: Bindable(store).isGlobalEnabled,
                )

                ForEach(GlobalShortcutAction.allCases) { action in
                    SettingsRowDivider()
                    let target = RecorderTarget.global(action)
                    let binding = store.globalBinding(for: action)
                    SettingsRow(title: action.title) {
                        HStack(spacing: 6) {
                            if store.isGlobalCustomized(action) {
                                SettingsIconButton(systemImage: "arrow.counterclockwise", helpKey: "shortcut.reset_item") {
                                    store.resetGlobal(action)
                                    conflictMessage = nil
                                }
                            }
                            ShortcutRecorderButton(
                                label: binding?.glyphs ?? String(localized: "shortcut.unassigned"),
                                isPlaceholder: binding == nil,
                                isRecording: activeRecorder == target,
                                isDisabled: !store.isGlobalEnabled,
                                onStartRecording: {
                                    conflictMessage = nil
                                    activeRecorder = target
                                },
                                onCapture: { captured in
                                    if let conflict = store.setGlobalBinding(captured, for: action) {
                                        conflictMessage = String(localized: "shortcut.conflict \(conflict.titleText)")
                                    } else {
                                        conflictMessage = nil
                                        activeRecorder = nil
                                    }
                                },
                                onClear: {
                                    store.clearGlobalBinding(for: action)
                                    conflictMessage = nil
                                    activeRecorder = nil
                                },
                                onCancel: {
                                    conflictMessage = nil
                                    activeRecorder = nil
                                },
                            )
                        }
                    }
                    .opacity(store.isGlobalEnabled ? 1.0 : 0.50)
                }

                SettingsRowDivider()
                HStack {
                    if activeRecorder != nil {
                        Text("preferences.shortcut.recording_hint")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    SettingsCapsuleButton("shortcut.reset_all", size: .compact) {
                        activeRecorder = nil
                        conflictMessage = nil
                        store.resetAllGlobalShortcuts()
                    }
                    .disabled(store.globalOverrides.isEmpty && store.disabledGlobals.isEmpty)
                }
                .padding(.vertical, 9)
            } trailing: {
                SettingsStatusBadge(
                    store.isGlobalEnabled ? "preferences.status.enabled" : "preferences.status.disabled",
                    color: store.isGlobalEnabled ? .green : .secondary,
                )
            }

            SettingsCard(
                title: "shortcut.app.section",
                systemImage: "keyboard",
            ) {
                ForEach(Array(AppShortcut.allCases.enumerated()), id: \.element.id) { idx, shortcut in
                    if idx > 0 { SettingsRowDivider() }
                    let target = RecorderTarget.app(shortcut)
                    let binding = store.binding(for: shortcut)
                    SettingsRow(title: shortcut.title) {
                        if shortcut.isCustomizable {
                            HStack(spacing: 6) {
                                if store.isCustomized(shortcut) {
                                    SettingsIconButton(systemImage: "arrow.counterclockwise", helpKey: "shortcut.reset_item") {
                                        store.reset(shortcut)
                                        conflictMessage = nil
                                    }
                                }
                                ShortcutRecorderButton(
                                    label: binding.glyphs,
                                    isPlaceholder: false,
                                    isRecording: activeRecorder == target,
                                    isDisabled: false,
                                    onStartRecording: {
                                        conflictMessage = nil
                                        activeRecorder = target
                                    },
                                    onCapture: { captured in
                                        if let conflict = store.setBinding(captured, for: shortcut) {
                                            conflictMessage = String(localized: "shortcut.conflict \(conflict.titleText)")
                                        } else {
                                            conflictMessage = nil
                                            activeRecorder = nil
                                        }
                                    },
                                    onClear: {
                                        store.reset(shortcut)
                                        conflictMessage = nil
                                        activeRecorder = nil
                                    },
                                    onCancel: {
                                        conflictMessage = nil
                                        activeRecorder = nil
                                    },
                                )
                            }
                        } else {
                            SettingsKeycapBadge(text: binding.glyphs)
                        }
                    }
                }
                SettingsRowDivider()
                SettingsRow(title: "preferences.shortcut.seek_forward") {
                    SettingsKeycapBadge(text: "→")
                }
                SettingsRowDivider()
                SettingsRow(title: "preferences.shortcut.seek_backward") {
                    SettingsKeycapBadge(text: "←")
                }
                SettingsRowDivider()
                HStack {
                    Spacer()
                    SettingsCapsuleButton("shortcut.reset_all", size: .compact) {
                        activeRecorder = nil
                        conflictMessage = nil
                        store.resetAllAppShortcuts()
                    }
                    .disabled(store.appOverrides.isEmpty)
                }
                .padding(.vertical, 9)
            }
        }
        .onChange(of: activeRecorder) { _, newValue in
            store.isRecording = (newValue != nil)
        }
        .onDisappear {
            activeRecorder = nil
            store.isRecording = false
        }
    }
}

private struct ShortcutRecorderButton: View {
    let label: String
    let isPlaceholder: Bool
    let isRecording: Bool
    let isDisabled: Bool
    let onStartRecording: () -> Void
    let onCapture: (ShortcutBinding) -> Void
    let onClear: () -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    var body: some View {
        let isDark = colorScheme == .dark
        let baseWash = isDark ? Color.white : Color.black
        let accent = AccentColorState.shared.option.resolvedColor(for: colorScheme)
        Button {
            if isRecording {
                onCancel()
            } else {
                onStartRecording()
            }
        } label: {
            Text(verbatim: isRecording ? String(localized: "shortcut.recording") : label)
                .font(.system(size: 11.5, weight: .semibold, design: isRecording ? .default : .rounded))
                .foregroundStyle(isRecording ? accent : (isPlaceholder ? .secondary : .primary))
                .frame(minWidth: 102)
                .padding(.horizontal, 11)
                .frame(height: 25)
                .background(
                    Capsule()
                        .fill(
                            isRecording
                                ? accent.opacity(0.16)
                                : (isHovering && !isDisabled ? baseWash.opacity(isDark ? 0.08 : 0.05) : .clear),
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(isRecording ? accent.opacity(0.85) : .clear, lineWidth: isRecording ? 1.2 : 0),
                        ),
                )
                .modifier(SettingsGlassCapsuleSurface())
                .scaleEffect(isHovering && !isDisabled ? 1.04 : 1.0)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { isHovering = $0 }
        .animation(MotionTokens.press, value: isHovering)
        .animation(MotionTokens.fadeFast, value: isRecording)
        .background {
            if isRecording {
                ShortcutKeyCaptureView(
                    onCapture: onCapture,
                    onClear: onClear,
                    onCancel: onCancel,
                )
            }
        }
    }
}

private struct ShortcutKeyCaptureView: NSViewRepresentable {
    let onCapture: (ShortcutBinding) -> Void
    let onClear: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, onClear: onClear, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_: NSView, context: Context) {
        context.coordinator.onCapture = onCapture
        context.coordinator.onClear = onClear
        context.coordinator.onCancel = onCancel
    }

    static func dismantleNSView(_: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        var onCapture: (ShortcutBinding) -> Void
        var onClear: () -> Void
        var onCancel: () -> Void
        private var monitor: Any?

        init(
            onCapture: @escaping (ShortcutBinding) -> Void,
            onClear: @escaping () -> Void,
            onCancel: @escaping () -> Void,
        ) {
            self.onCapture = onCapture
            self.onClear = onClear
            self.onCancel = onCancel
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                if event.keyCode == 53 { // Escape
                    self.onCancel()
                    return nil
                }
                if (event.keyCode == 51 || event.keyCode == 117),
                   event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
                {
                    self.onClear()
                    return nil
                }
                if let binding = ShortcutBinding.from(event: event, requireModifierForLetters: true) {
                    self.onCapture(binding)
                    return nil
                }
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

// MARK: - Integrations (Discord Rich Presence & Agent CLI)

private struct IntegrationsSettingsView: View {
    var body: some View {
        VStack(spacing: 16) {
            PrivateSessionSettingsSection()
            DiscordRPCSettingsSection()
            AgentCLISettingsSection()
        }
    }
}

struct PrivateSessionToggleRow: View {
    private let privateSession = PrivateSessionController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var subtitleText: String {
        if let err = privateSession.lastError {
            return err
        }
        if let remaining = privateSession.remainingFormatted {
            let format = String(localized: "private_session.subtitle.local_remaining %@")
            return String(format: format, remaining)
        }
        if let remoteName = privateSession.remotePrivateDeviceName {
            let format = String(localized: "private_session.subtitle.remote %@")
            return String(format: format, remoteName)
        }
        return String(localized: "private_session.subtitle.off")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("private_session.title")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Text(verbatim: subtitleText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(privateSession.lastError != nil ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: subtitleText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if privateSession.isUpdating {
                    ProgressView()
                        .controlSize(.small)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                Toggle(
                    "private_session.title",
                    isOn: Binding(
                        get: { privateSession.isEffectivelyActive },
                        set: { enabled in
                            withAnimation(reduceMotion ? nil : MotionTokens.pill) {
                                privateSession.setEnabled(enabled)
                            }
                        },
                    ),
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(privateSession.isUpdating)
                .animation(reduceMotion ? nil : MotionTokens.pill, value: privateSession.isEffectivelyActive)
            }
        }
        .padding(.vertical, 10)
    }
}

private struct PrivateSessionSettingsSection: View {
    private let privateSession = PrivateSessionController.shared

    private var badgeText: String {
        if let remaining = privateSession.remainingFormatted {
            return "\(String(localized: "private_session.status.active")) · \(remaining)"
        }
        if privateSession.isMirroredFromRemote {
            return String(localized: "private_session.status.remote")
        }
        return String(localized: "private_session.status.off")
    }

    private var badgeColor: Color {
        privateSession.isEffectivelyActive ? .indigo : .secondary
    }

    var body: some View {
        SettingsCard(
            title: "private_session.section",
            systemImage: "eye.slash",
            footer: "private_session.footer",
        ) {
            PrivateSessionToggleRow()
        } trailing: {
            SettingsStatusBadge(verbatim: badgeText, color: badgeColor, showDot: privateSession.isEffectivelyActive)
        }
    }
}

private struct AgentCLISettingsSection: View {
    @State private var copiedPrompt = false
    @State private var showGuide = false

    private var cliInstalled: Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return FileManager.default.isExecutableFile(atPath: home.appending(path: ".local/bin/glidify").path)
    }

    private static let agentPrompt =
        "Install and configure Glidify from https://github.com/qupe/Glidify. Follow docs/AGENT_SETUP.md, run scripts/install.sh and glidify doctor, apply my preferences via glidify config set, and guide me only through manual steps (Spotify sign-in / optional keys) using glidify open. Never ask me to paste keys or tokens into chat. If anything fails, check docs/TROUBLESHOOTING.md."

    var body: some View {
        SettingsCard(
            title: "Agent Setup & CLI",
            systemImage: "terminal",
            footer: "preferences.cli.footer",
        ) {
            SettingsRow(
                title: "preferences.cli.prompt_title",
                subtitle: "preferences.cli.prompt_hint",
            ) {
                SettingsCapsuleButton(
                    copiedPrompt ? "preferences.cli.copied" : "preferences.cli.copy_prompt",
                    systemImage: copiedPrompt ? "checkmark" : "doc.on.doc",
                    role: .primary,
                    size: .compact,
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.agentPrompt, forType: .string)
                    copiedPrompt = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.8))
                        copiedPrompt = false
                    }
                }
            }

            SettingsRowDivider()

            SettingsRow(
                title: "preferences.cli.onboarding_title",
                subtitle: "preferences.cli.onboarding_hint",
            ) {
                SettingsCapsuleButton("preferences.cli.open_onboarding", size: .compact) {
                    NotificationCenter.default.post(name: GlidifyCLIConstants.localPreviewOnboardingNotification, object: nil)
                    if let main = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible && !$0.title.contains("Settings") }) {
                        main.makeKeyAndOrderFront(nil)
                    }
                }
            }

            SettingsRowDivider()

            SetupGuideAccordion(titleKey: "onboarding.guide.show", isExpanded: $showGuide) {
                VStack(alignment: .leading, spacing: 8) {
                    guideBullet("preferences.cli.guide_1")
                    guideBullet("preferences.cli.guide_2")
                    guideBullet("preferences.cli.guide_3")
                }
            }
        } trailing: {
            SettingsStatusBadge(
                cliInstalled ? "preferences.cli.installed" : "onboarding.status.optional",
                color: cliInstalled ? .green : .secondary,
                showDot: cliInstalled,
            )
        }
    }
}

private struct DiscordRPCSettingsSection: View {
    private let discord = DiscordRPCService.shared
    private let privateSession = PrivateSessionController.shared
    @State private var appIdInput = ""
    @State private var isEditingAppId = false
    @State private var showGuide = false

    var body: some View {
        SettingsCard(
            title: "Discord Rich Presence",
            systemImage: "message.badge.waveform",
            footer: "discord.settings.footer",
        ) {
            SettingsToggleRow(
                title: "discord.settings.enable",
                isOn: Bindable(discord).isEnabled,
            )

            SettingsRowDivider()

            if !discord.clientId.isEmpty && !isEditingAppId {
                SettingsRow(title: "discord.settings.app_id") {
                    HStack(spacing: 8) {
                        SettingsStatusBadge("soloist.key_saved", color: .green)
                        SettingsCapsuleButton("soloist.edit_key", size: .compact) {
                            appIdInput = ""
                            isEditingAppId = true
                        }
                        SettingsCapsuleButton("action.remove", role: .destructive, size: .compact) {
                            discord.clientId = ""
                            appIdInput = ""
                            isEditingAppId = false
                        }
                    }
                }
            } else {
                SettingsSecureField(placeholder: "discord.settings.app_id", text: $appIdInput)
                    .padding(.vertical, 10)
            }

            SettingsRowDivider()

            HStack(spacing: 8) {
                SettingsLinkCapsule(
                    titleKey: "discord.settings.portal_link",
                    destination: URL(string: "https://discord.com/developers/applications")!,
                )
                Spacer()
                if discord.isEnabled && !discord.clientId.isEmpty {
                    SettingsCapsuleButton("discord.settings.reconnect", systemImage: "arrow.clockwise", size: .compact) {
                        discord.reconnect()
                    }
                }
                if discord.clientId.isEmpty || isEditingAppId {
                    if isEditingAppId {
                        SettingsCapsuleButton("action.cancel", size: .compact) {
                            appIdInput = ""
                            isEditingAppId = false
                        }
                    }
                    SettingsCapsuleButton("playlist.edit_details.save", role: .primary, size: .compact) {
                        discord.clientId = appIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        appIdInput = ""
                        isEditingAppId = false
                    }
                    .disabled(appIdInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.vertical, 10)

            SettingsRowDivider()
            SetupGuideAccordion(titleKey: "onboarding.guide.show", isExpanded: $showGuide) {
                VStack(alignment: .leading, spacing: 8) {
                    guideBullet("onboarding.extras.discord_guide_1")
                    guideBullet("onboarding.extras.discord_guide_2")
                    guideBullet("onboarding.extras.discord_guide_3")
                }
            }
        } trailing: {
            SettingsStatusBadge(verbatim: statusText, color: statusColor)
        }
    }

    private var statusText: String {
        if discord.isEnabled && privateSession.isEffectivelyActive {
            return String(localized: "discord.status.paused_private")
        }
        return switch discord.status {
        case .disabled: String(localized: "discord.status.disabled")
        case .missingClientId: String(localized: "discord.status.missing_app_id")
        case .waitingForDiscord: String(localized: "discord.status.waiting")
        case .connecting: String(localized: "discord.status.connecting")
        case .connected: String(localized: "discord.status.connected")
        case let .error(msg): msg
        }
    }

    private var statusColor: Color {
        if discord.isEnabled && privateSession.isEffectivelyActive {
            return .indigo
        }
        return switch discord.status {
        case .connected: .green
        case .error: .red
        case .missingClientId: .orange
        default: .secondary
        }
    }
}

// MARK: - Footer

private struct VersionFooter: View {
    private var version: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(DeviceInfo.appVersion) (\(build))"
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: "\(String(localized: "app.name")) \(version)")
            Text("metadata.separator")
            Link(destination: URL(string: "https://github.com/qupe/Glidify")!) {
                Text(verbatim: "github.com/qupe/Glidify")
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
    }
}
