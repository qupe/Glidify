//
//  OnboardingView.swift
//  Glidify
//
//  First-run setup experience reusing Glidify's vector brand lockup,
//  monochrome Liquid Glass capsules, and real Soloist / Genius / Discord /
//  translation setup flows.
//

import AppKit
import SwiftUI

// MARK: - Onboarding View

struct OnboardingView: View {
    static let completedKey = "hasCompletedOnboarding"

    enum Step: Int, CaseIterable, Identifiable {
        case connect = 0
        case soloist = 1
        case extras = 2

        var id: Int { rawValue }

        var titleKey: LocalizedStringKey {
            switch self {
            case .connect: "onboarding.step.connect"
            case .soloist: "onboarding.step.soloist"
            case .extras: "onboarding.step.extras"
            }
        }
    }

    let authViewModel: AuthViewModel
    let isPreviewMode: Bool
    let isSplashVisible: Bool
    let onFinish: () -> Void

    @State private var step: Step = .connect
    @State private var isMovingForward = true
    @State private var didAutoAdvanceAfterSignIn = false
    @State private var didTriggerHeroReveal = false
    @State private var hasCompletedConnectEntrance = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark

        ZStack {
            OnboardingBackdrop(isDark: isDark)
                .ignoresSafeArea(.all)

            VStack(spacing: 0) {
                if step != .connect {
                    OnboardingStepHeader(
                        currentStep: step,
                        isSignedIn: authViewModel.isSignedIn,
                        onSelect: { target in
                            if target.rawValue < step.rawValue {
                                navigate(to: target)
                            }
                        },
                    )
                    .padding(.top, 38)
                    .padding(.bottom, 16)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                Group {
                    switch step {
                    case .connect:
                        OnboardingConnectStep(
                            authViewModel: authViewModel,
                            isPreviewMode: isPreviewMode,
                            revealLogo: didTriggerHeroReveal,
                            skipEntrance: hasCompletedConnectEntrance,
                            onContinue: { navigate(to: .soloist) },
                        )
                    case .soloist:
                        OnboardingSoloistStep(
                            onBack: isPreviewMode ? { navigate(to: .connect) } : nil,
                            onContinue: { navigate(to: .extras) },
                            onSkip: { navigate(to: .extras) },
                        )
                    case .extras:
                        OnboardingExtrasStep(
                            onBack: { navigate(to: .soloist) },
                            onFinish: onFinish,
                        )
                    }
                }
                .id(step)
                .transition(stepTransition)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .topTrailing) {
            OnboardingLanguageSwitcher(isPreviewMode: isPreviewMode, isCompact: step != .connect)
                .padding(.top, step != .connect ? 34 : 30)
                .padding(.trailing, 24)
                .animation(.easeOut(duration: 0.20), value: step != .connect)
        }
        .frame(minWidth: 680, minHeight: 540)
        .onChange(of: isSplashVisible, initial: true) { _, splashActive in
            if !splashActive && !didTriggerHeroReveal {
                // Start logo choreography immediately as the launch splash finishes lifting.
                didTriggerHeroReveal = true
            }
        }
        .onChange(of: authViewModel.isSignedIn) { wasSignedIn, nowSignedIn in
            if !wasSignedIn && nowSignedIn && step == .connect && !didAutoAdvanceAfterSignIn {
                didAutoAdvanceAfterSignIn = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(reduceMotion ? 120 : 280))
                    guard step == .connect else { return }
                    navigate(to: .soloist)
                }
            }
        }
        .onAppear {
            if !isPreviewMode && authViewModel.isSignedIn && step == .connect {
                step = .soloist
            }
            if !isSplashVisible {
                didTriggerHeroReveal = true
            }
        }
    }

    private var stepTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        let insertionEdge: Edge = isMovingForward ? .trailing : .leading
        let removalEdge: Edge = isMovingForward ? .leading : .trailing
        return .asymmetric(
            insertion: .opacity.combined(with: .move(edge: insertionEdge)).combined(with: .scale(scale: 0.985)),
            removal: .opacity.combined(with: .move(edge: removalEdge)).combined(with: .scale(scale: 0.985)),
        )
    }

    private func navigate(to target: Step) {
        guard target != step else { return }
        if step == .connect {
            hasCompletedConnectEntrance = true
        }
        isMovingForward = target.rawValue > step.rawValue
        let anim: Animation = reduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.44, dampingFraction: 0.88)
        withAnimation(anim) {
            step = target
        }
    }
}

// MARK: - Backdrop

private struct OnboardingBackdrop: View {
    let isDark: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                stops: isDark
                    ? [
                        .init(color: Color(red: 0.075, green: 0.078, blue: 0.094), location: 0.0),
                        .init(color: Color(red: 0.043, green: 0.047, blue: 0.059), location: 0.55),
                        .init(color: Color(red: 0.024, green: 0.024, blue: 0.031), location: 1.0),
                    ]
                    : [
                        .init(color: Color(red: 0.965, green: 0.968, blue: 0.976), location: 0.0),
                        .init(color: Color(red: 0.925, green: 0.930, blue: 0.945), location: 0.55),
                        .init(color: Color(red: 0.895, green: 0.902, blue: 0.922), location: 1.0),
                    ],
                startPoint: UnitPoint(x: 0.15, y: 0.0),
                endPoint: UnitPoint(x: 0.85, y: 1.0),
            )

            // Single restrained top-center luminance pool behind the focal lockup and step header.
            RadialGradient(
                colors: [
                    Color.white.opacity(isDark ? 0.055 : 0.42),
                    Color(red: 0.72, green: 0.76, blue: 0.84).opacity(isDark ? 0.015 : 0.10),
                    .clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.36),
                startRadius: 20,
                endRadius: 520,
            )
        }
    }
}

// MARK: - Brand Logo Lockup (Bare Ribbon + Wordmark)

/// Horizontal brand lockup using the bare ribbon mark (`ribbon.svg` / `AppKitLaunchSplashView.makeRibbonPath`)
/// paired with the vectorized Inter Bold wordmark. Intentionally omits the dark squircle app tile.
struct GlidifyBrandLogoLockup: View {
    var width: CGFloat = 410
    var reveal: Bool = true
    var skipEntrance: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ribbonSettled = false
    @State private var wordmarkSettled = false

    private static let ribbonPath: CGPath = AppKitLaunchSplashView.makeRibbonPath()
    private static let wordmarkPath: CGPath = AppKitLaunchSplashView.parseSVGPath(AppKitLaunchSplashView.wordmarkPathData)
    // Bounding box derived from ribbon.svg (84..416 x 120..384) and wordmark (228..497 x 69..159).
    private static let designWidth: CGFloat = 468
    private static let designHeight: CGFloat = 132

    private var showRibbon: Bool { skipEntrance || ribbonSettled }
    private var showWordmark: Bool { skipEntrance || wordmarkSettled }

    var body: some View {
        let isDark = colorScheme == .dark
        let s = width / Self.designWidth
        let height = Self.designHeight * s

        ZStack(alignment: .topLeading) {
            // 1. Bare frosted glass ribbon mark (always drawn at full alpha; animated via SwiftUI modifiers).
            Canvas { ctx, _ in
                let markScale: CGFloat = 0.41 * s
                ctx.translateBy(x: 78 * s, y: 60 * s)
                ctx.scaleBy(x: markScale, y: markScale)
                ctx.translateBy(x: -252, y: -254)

                let ribbon = Path(Self.ribbonPath)

                ctx.addFilter(.shadow(
                    color: (isDark ? Color.white : Color.black).opacity(isDark ? 0.14 : 0.12),
                    radius: isDark ? 18 * s : 12 * s,
                    x: 0,
                    y: isDark ? 0 : 4 * s,
                ))

                let bodyGrad = Gradient(stops: isDark
                    ? [
                        .init(color: .white.opacity(0.96), location: 0.0),
                        .init(color: Color(red: 0.91, green: 0.93, blue: 0.96).opacity(0.84), location: 0.42),
                        .init(color: Color(red: 0.62, green: 0.68, blue: 0.77).opacity(0.76), location: 0.74),
                        .init(color: .white.opacity(0.92), location: 1.0),
                    ]
                    : [
                        .init(color: Color(red: 0.08, green: 0.09, blue: 0.12), location: 0.0),
                        .init(color: Color(red: 0.20, green: 0.24, blue: 0.31), location: 0.55),
                        .init(color: Color(red: 0.38, green: 0.43, blue: 0.52), location: 1.0),
                    ])
                ctx.fill(
                    ribbon,
                    with: .linearGradient(bodyGrad, startPoint: CGPoint(x: 92, y: 120), endPoint: CGPoint(x: 404, y: 380)),
                )

                let rimGrad = Gradient(stops: isDark
                    ? [
                        .init(color: .white.opacity(0.95), location: 0.0),
                        .init(color: .white.opacity(0.35), location: 0.55),
                        .init(color: .white.opacity(0.75), location: 1.0),
                    ]
                    : [
                        .init(color: .white.opacity(0.45), location: 0.0),
                        .init(color: .black.opacity(0.18), location: 0.6),
                        .init(color: .white.opacity(0.28), location: 1.0),
                    ])
                ctx.stroke(
                    ribbon,
                    with: .linearGradient(rimGrad, startPoint: CGPoint(x: 88, y: 122), endPoint: CGPoint(x: 406, y: 378)),
                    style: StrokeStyle(lineWidth: 2.6, lineJoin: .round),
                )
            }
            .frame(width: width, height: height)
            .opacity(showRibbon ? 1 : 0)
            .offset(
                x: (showRibbon || reduceMotion) ? 0 : -14 * s,
                y: (showRibbon || reduceMotion) ? 0 : 12 * s,
            )
            .scaleEffect((showRibbon || reduceMotion) ? 1.0 : 0.94)

            // 2. Vectorized Inter Bold "Glidify" wordmark clipped beside the ribbon.
            Canvas { ctx, size in
                let clipRect = CGRect(x: 158 * s, y: 0, width: size.width - 154 * s, height: size.height)
                ctx.clip(to: Path(clipRect))

                let wmScale: CGFloat = 1.08 * s
                ctx.translateBy(x: 170 * s, y: -62 * s)
                ctx.scaleBy(x: wmScale, y: wmScale)
                ctx.translateBy(x: -228, y: 0)

                let wordmark = Path(Self.wordmarkPath)
                let wmGrad = Gradient(stops: isDark
                    ? [
                        .init(color: .white, location: 0.0),
                        .init(color: Color(red: 0.90, green: 0.92, blue: 0.95), location: 0.58),
                        .init(color: Color(red: 0.60, green: 0.66, blue: 0.74), location: 1.0),
                    ]
                    : [
                        .init(color: Color(red: 0.075, green: 0.082, blue: 0.102), location: 0.0),
                        .init(color: Color(red: 0.180, green: 0.215, blue: 0.285), location: 0.58),
                        .init(color: Color(red: 0.340, green: 0.400, blue: 0.490), location: 1.0),
                    ])
                ctx.fill(
                    wordmark,
                    with: .linearGradient(wmGrad, startPoint: CGPoint(x: 230, y: 65), endPoint: CGPoint(x: 230, y: 162)),
                )
            }
            .frame(width: width, height: height)
            .opacity(showWordmark ? 1 : 0)
            .offset(x: (showWordmark || reduceMotion) ? 0 : -18 * s)
        }
        .frame(width: width, height: height)
        .accessibilityLabel(Text("app.name"))
        .onChange(of: reveal, initial: true) { _, shouldReveal in
            guard shouldReveal, !skipEntrance else { return }
            if !ribbonSettled {
                let anim: Animation = reduceMotion
                    ? .easeOut(duration: 0.18)
                    : .spring(response: 0.56, dampingFraction: 0.84)
                withAnimation(anim) {
                    ribbonSettled = true
                }
            }
            if !wordmarkSettled {
                let anim: Animation = reduceMotion
                    ? .easeOut(duration: 0.18)
                    : .spring(response: 0.58, dampingFraction: 0.86).delay(0.08)
                withAnimation(anim) {
                    wordmarkSettled = true
                }
            }
        }
    }
}

// MARK: - Language Switcher

private struct OnboardingLanguageSwitcher: View {
    let isPreviewMode: Bool
    var isCompact: Bool = false

    private let languageState = AppLanguageState.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredLang: AppLanguage?
    @State private var isCompactHovered = false

    var body: some View {
        if isCompact {
            Menu {
                ForEach(AppLanguage.allCases) { lang in
                    Button {
                        guard languageState.selection != lang else { return }
                        languageState.selectAndRestartImmediately(lang, reopenOnboarding: isPreviewMode)
                    } label: {
                        if languageState.selection == lang {
                            Label(lang.nativeName, systemImage: "checkmark")
                        } else {
                            Text(verbatim: lang.nativeName)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "globe")
                        .font(.system(size: 11, weight: .medium))
                    Text(verbatim: AppLanguage.effectiveLanguage().rawValue.uppercased())
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(isCompactHovered ? Color.primary : Color.primary.opacity(0.84))
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    Capsule()
                        .fill(
                            isCompactHovered
                                ? (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06))
                                : .clear,
                        ),
                )
                .modifier(SettingsGlassCapsuleSurface())
                .scaleEffect(isCompactHovered ? 1.04 : 1.0)
                .contentShape(.capsule)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .focusable(false)
            .focusEffectDisabled()
            .onHover { hovering in
                withAnimation(.spring(response: 0.22, dampingFraction: 0.76)) {
                    isCompactHovered = hovering
                }
            }
            .help(languageState.selection.nativeName)
        } else {
            HStack(spacing: 2) {
                Image(systemName: "globe")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)
                    .padding(.trailing, 4)

                ForEach(AppLanguage.allCases) { lang in
                    let isSelected = languageState.selection == lang
                    let isHovered = hoveredLang == lang
                    Button {
                        if isSelected { return }
                        languageState.selectAndRestartImmediately(lang, reopenOnboarding: isPreviewMode)
                    } label: {
                        Text(verbatim: lang == .system ? lang.shortLabel : lang.rawValue.uppercased())
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(
                                isSelected
                                    ? (colorScheme == .dark ? Color.primary : Color(red: 0.08, green: 0.08, blue: 0.09))
                                    : (isHovered ? Color.primary.opacity(0.92) : (colorScheme == .dark ? Color.secondary : Color(red: 0.33, green: 0.33, blue: 0.36))),
                            )
                            .padding(.horizontal, 8)
                            .frame(height: 24)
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
                                } else if isHovered {
                                    Capsule()
                                        .fill(colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.05))
                                }
                            }
                            .scaleEffect(!isSelected && isHovered ? 1.05 : 1.0)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .focusEffectDisabled()
                    .onHover { hovering in
                        withAnimation(.spring(response: 0.20, dampingFraction: 0.78)) {
                            if hovering {
                                hoveredLang = lang
                            } else if hoveredLang == lang {
                                hoveredLang = nil
                            }
                        }
                    }
                    .help(lang.nativeName)
                    .accessibilityLabel(Text(verbatim: lang.nativeName))
                }
            }
            .padding(3)
            .modifier(SettingsGlassCapsuleSurface())
        }
    }
}

// MARK: - Step Progress Header

private struct OnboardingStepHeader: View {
    let currentStep: OnboardingView.Step
    let isSignedIn: Bool
    let onSelect: (OnboardingView.Step) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            ForEach(OnboardingView.Step.allCases) { item in
                let isCurrent = item == currentStep
                let isDone = item.rawValue < currentStep.rawValue || (item == .connect && isSignedIn)
                let canTap = item.rawValue < currentStep.rawValue

                Button {
                    if canTap {
                        onSelect(item)
                    }
                } label: {
                    HStack(spacing: 7) {
                        ZStack {
                            Circle()
                                .fill(
                                    isCurrent
                                        ? Color.primary
                                        : (isDone ? Color.green.opacity(0.20) : Color.primary.opacity(0.10)),
                                )
                                .frame(width: 20, height: 20)

                            if isDone && !isCurrent {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(.green)
                            } else {
                                Text(verbatim: "\(item.rawValue + 1)")
                                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(
                                        isCurrent
                                            ? (colorScheme == .dark ? Color.black : Color.white)
                                            : Color.secondary,
                                    )
                            }
                        }

                        Text(item.titleKey)
                            .font(.system(size: 12.5, weight: isCurrent ? .semibold : .medium))
                            .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(
                                isCurrent
                                    ? (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07))
                                    : Color.clear,
                            ),
                    )
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .disabled(!canTap)

                if item != OnboardingView.Step.allCases.last {
                    Rectangle()
                        .fill(Color.primary.opacity(isDone ? 0.28 : 0.10))
                        .frame(width: 28, height: 1)
                }
            }
        }
        .padding(.horizontal, 20)
    }
}

// MARK: - Step 1: Connect with Spotify

private struct OnboardingConnectStep: View {
    let authViewModel: AuthViewModel
    let isPreviewMode: Bool
    let revealLogo: Bool
    let skipEntrance: Bool
    let onContinue: () -> Void

    @State private var showCopy = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var copyVisible: Bool { skipEntrance || showCopy }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            GlidifyBrandLogoLockup(width: 440, reveal: revealLogo, skipEntrance: skipEntrance)
                .padding(.bottom, 28)

            VStack(spacing: 10) {
                Text("onboarding.welcome.headline")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                Text("onboarding.welcome.subtitle")
                    .font(.system(size: 14.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .frame(maxWidth: 450)
            }
            .opacity(copyVisible ? 1 : 0)
            .offset(y: copyVisible || reduceMotion ? 0 : 12)
            .padding(.bottom, 34)

            VStack(spacing: 14) {
                if authViewModel.isAuthorizing {
                    VStack(spacing: 12) {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("onboarding.welcome.waiting")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 22)
                        .frame(height: 46)
                        .modifier(SettingsGlassCapsuleSurface())

                        SettingsCapsuleButton("action.cancel", size: .regular) {
                            authViewModel.cancelAuthorization()
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else {
                    OnboardingPrimaryCTA(
                        titleKey: "auth.connect.button",
                        systemImage: "person.crop.circle.badge.checkmark",
                    ) {
                        authViewModel.startAuthorization()
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))

                    if isPreviewMode && authViewModel.isSignedIn {
                        SettingsCapsuleButton("onboarding.action.continue", systemImage: "chevron.right", role: .secondary, size: .regular) {
                            onContinue()
                        }
                    }
                }

                if let error = authViewModel.errorMessage {
                    Text(verbatim: error)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
            }
            .opacity(copyVisible ? 1 : 0)
            .offset(y: copyVisible || reduceMotion ? 0 : 10)
            .animation(reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.34, dampingFraction: 0.84), value: authViewModel.isAuthorizing)

            Spacer(minLength: 44)
        }
        .padding(.horizontal, 40)
        .onChange(of: revealLogo, initial: true) { _, active in
            guard active, !skipEntrance, !showCopy else { return }
            let delay = reduceMotion ? 0.0 : 0.14
            withAnimation(reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.50, dampingFraction: 0.86).delay(delay)) {
                showCopy = true
            }
        }
    }
}

// MARK: - Step 2: Soloist Setup

private struct OnboardingSoloistStep: View {
    let onBack: (() -> Void)?
    let onContinue: () -> Void
    let onSkip: () -> Void

    private let engine = SoloistEngine.shared
    @AppStorage(SoloistEngine.setUpKey) private var isSetUp = false
    @State private var keyInput = ""
    @State private var isEditingKey = false
    @State private var showDetailedGuide = false

    private var isInstalled: Bool {
        engine.build != nil && (engine.build?.isUsable(at: Date()) == true)
    }

    private var isReady: Bool {
        engine.status == .ready
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("onboarding.soloist.headline")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.primary)

                        Text("onboarding.soloist.subtitle")
                            .font(.system(size: 13.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 6)

                    // 1. Download & verify official Soloist engine binary (no key required yet).
                    SettingsCard(
                        title: "onboarding.soloist.install_card_title",
                        systemImage: "arrow.down.circle",
                    ) {
                        SettingsRow(
                            title: "onboarding.soloist.install_row_title",
                            subtitle: installSubtitle,
                        ) {
                            installActionControl
                        }

                        if let error = engine.preinstallError {
                            SettingsRowDivider()
                            Text(verbatim: error)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                                .padding(.vertical, 10)
                        }

                        SettingsRowDivider()

                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "clock.badge.exclamationmark")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                            Text("onboarding.soloist.expiry_note")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 10)
                    } trailing: {
                        installBadge
                    }

                    // 2. Create and paste Soloist key + pairing status + expandable full guide.
                    SettingsCard(
                        title: "onboarding.soloist.key_card_title",
                        systemImage: "key",
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            quickStepRow(index: 1, key: "onboarding.soloist.quick_step_1")
                            quickStepRow(index: 2, key: "onboarding.soloist.quick_step_2")
                            quickStepRow(index: 3, key: "onboarding.soloist.quick_step_3")
                        }
                        .padding(.vertical, 12)

                        SettingsRowDivider()

                        if isSetUp && !isEditingKey && KeychainManager.loadSoloistKey()?.isEmpty == false {
                            SettingsRow(title: "soloist.key") {
                                HStack(spacing: 8) {
                                    SettingsStatusBadge("soloist.key_saved", color: .green)
                                    SettingsCapsuleButton("soloist.edit_key", size: .compact) {
                                        isEditingKey = true
                                    }
                                }
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 10) {
                                SettingsSecureField(placeholder: "soloist.key", text: $keyInput)
                                HStack(spacing: 8) {
                                    SettingsLinkCapsule(
                                        titleKey: "soloist.get_key",
                                        destination: URL(string: "https://developer.spotify.com/dashboard/soloist")!,
                                    )
                                    Spacer()
                                    if isEditingKey {
                                        SettingsCapsuleButton("action.cancel", size: .compact) {
                                            keyInput = ""
                                            isEditingKey = false
                                        }
                                    }
                                    SettingsCapsuleButton(
                                        "onboarding.soloist.save_and_start",
                                        role: .primary,
                                        size: .regular,
                                    ) {
                                        let entered = keyInput
                                        keyInput = ""
                                        isEditingKey = false
                                        Task { await engine.choose(key: entered) }
                                    }
                                    .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }
                            .padding(.vertical, 10)
                        }

                        if case .waitingForPairing = engine.status {
                            SettingsRowDivider()
                            HStack(alignment: .top, spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.top, 1)
                                Text("soloist.status.pairing")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 10)
                        } else if case let .failed(message) = engine.status {
                            SettingsRowDivider()
                            Text(verbatim: message)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                                .padding(.vertical, 10)
                        }

                        SettingsRowDivider()

                        SetupGuideAccordion(
                            titleKey: "onboarding.guide.detailed",
                            isExpanded: $showDetailedGuide,
                        ) {
                            VStack(alignment: .leading, spacing: 8) {
                                guideBullet("onboarding.soloist.detail_1")
                                guideBullet("onboarding.soloist.detail_2")
                                guideBullet("onboarding.soloist.detail_3")
                                guideBullet("onboarding.soloist.detail_4")
                            }
                        }
                    } trailing: {
                        soloistStatusBadge
                    }
                }
                .frame(maxWidth: 620)
                .padding(.horizontal, 36)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.automatic)

            OnboardingFooterBar {
                if let onBack {
                    SettingsCapsuleButton("onboarding.action.back", size: .regular, action: onBack)
                }
                Spacer()
                if !isReady {
                    SettingsCapsuleButton("onboarding.action.skip_for_now", size: .regular, action: onSkip)
                }
                OnboardingPrimaryCTA(
                    titleKey: "onboarding.action.continue",
                    height: 36,
                    horizontalPadding: 20,
                    fontSize: 13.5,
                    action: onContinue,
                )
            }
        }
    }

    private var installSubtitle: LocalizedStringKey {
        if let build = engine.build, build.isUsable(at: Date()) {
            let days = max(0, Calendar.current.dateComponents([.day], from: Date(), to: build.expires).day ?? 0)
            return "onboarding.soloist.installed_meta \(build.version) \(days)"
        }
        return "onboarding.soloist.install_row_hint"
    }

    @ViewBuilder
    private var installActionControl: some View {
        if engine.isPreinstalling || engine.status == .installing {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("onboarding.soloist.downloading")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } else if isInstalled {
            SettingsCapsuleButton("onboarding.soloist.recheck", size: .compact) {
                Task { await engine.preinstallBuild() }
            }
        } else {
            SettingsCapsuleButton(
                "onboarding.soloist.install_button",
                systemImage: "arrow.down.circle",
                role: .primary,
                size: .regular,
            ) {
                Task { await engine.preinstallBuild() }
            }
        }
    }

    private var installBadge: some View {
        let (key, color): (LocalizedStringKey, Color) = if engine.isPreinstalling || engine.status == .installing {
            ("onboarding.status.downloading", .orange)
        } else if isInstalled {
            ("onboarding.status.installed", .green)
        } else if engine.preinstallError != nil {
            ("onboarding.status.error", .red)
        } else {
            ("onboarding.status.not_installed", .secondary)
        }
        return SettingsStatusBadge(key, color: color)
    }

    private var soloistStatusBadge: some View {
        let (label, color): (String, Color) = switch engine.status {
        case .off: (String(localized: "soloist.status.off"), .secondary)
        case .installing: (String(localized: "soloist.status.installing"), .orange)
        case .starting: (String(localized: "soloist.status.starting"), .orange)
        case .waitingForPairing: (String(localized: "onboarding.status.pairing"), .orange)
        case .ready: (String(localized: "soloist.status.ready"), .green)
        case .failed: (String(localized: "onboarding.status.error"), .red)
        }
        return SettingsStatusBadge(verbatim: label, color: color)
    }

    private func quickStepRow(index: Int, key: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(verbatim: "\(index)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.primary.opacity(0.08)))
            Text(key)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Step 3: Optional Extras & Integrations

private struct OnboardingExtrasStep: View {
    let onBack: () -> Void
    let onFinish: () -> Void

    private let lyricsPrefs = LyricsPreferences.shared
    private let dictionary = OfflineDictionaryStore.shared
    private let genius = GeniusStore.shared
    private let discord = DiscordRPCService.shared

    @State private var showTranslationGuide = false
    @State private var showGeniusGuide = false
    @State private var showDiscordGuide = false

    @State private var geniusTokenInput = ""
    @State private var isEditingGenius = false
    @State private var geniusError: String?

    @State private var discordAppIdInput = ""
    @State private var isEditingDiscord = false

    private var matchingDictionaryPair: FreeDictPairInfo? {
        dictionary.pairs(forTarget: lyricsPrefs.effectiveTargetLanguage).first
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("onboarding.extras.headline")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.primary)

                        Text("onboarding.extras.subtitle")
                            .font(.system(size: 13.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 6)

                    // 1. Lyrics translation language + offline dictionary
                    translationCard

                    // 2. Genius annotations (optional API token)
                    geniusCard

                    // 3. Discord Rich Presence (optional App ID)
                    discordCard
                }
                .frame(maxWidth: 620)
                .padding(.horizontal, 36)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.automatic)

            OnboardingFooterBar {
                SettingsCapsuleButton("onboarding.action.back", size: .regular, action: onBack)
                Spacer()
                SettingsCapsuleButton("onboarding.action.skip", size: .regular, action: onFinish)
                OnboardingPrimaryCTA(
                    titleKey: "onboarding.action.open_glidify",
                    height: 36,
                    horizontalPadding: 22,
                    fontSize: 13.5,
                    action: onFinish,
                )
            }
        }
        .onAppear {
            dictionary.refreshState()
        }
    }

    // MARK: Translation Card

    private var translationCard: some View {
        SettingsCard(
            title: "onboarding.extras.translation_title",
            systemImage: "translate",
        ) {
            SettingsRow(
                title: "lyrics.settings.target_language",
                subtitle: "onboarding.extras.translation_hint",
            ) {
                Picker("lyrics.settings.target_language", selection: Bindable(lyricsPrefs).targetLanguageCode) {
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
                .frame(maxWidth: 200)
            }

            SettingsRowDivider()

            SettingsToggleRow(
                title: "lyrics.settings.dual_subtitles",
                subtitle: "preferences.lyrics.dual_subtitles_hint",
                isOn: Bindable(lyricsPrefs).dualSubtitlesEnabled,
            )

            if let pair = matchingDictionaryPair {
                SettingsRowDivider()
                SettingsRow(
                    verbatim: pair.displayName,
                    subtitle: "onboarding.extras.dictionary_hint",
                ) {
                    dictionaryControl(for: pair.id)
                }
            }

            SettingsRowDivider()

            SetupGuideAccordion(
                titleKey: "onboarding.guide.show",
                isExpanded: $showTranslationGuide,
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    guideBullet("onboarding.extras.translation_guide_1")
                    guideBullet("onboarding.extras.translation_guide_2")
                    guideBullet("onboarding.extras.translation_guide_3")
                }
            }
        } trailing: {
            SettingsStatusBadge(
                verbatim: LyricsLanguageCatalog.displayName(for: lyricsPrefs.targetLanguageCode),
                color: .secondary,
                showDot: false,
            )
        }
    }

    @ViewBuilder
    private func dictionaryControl(for pairId: String) -> some View {
        switch dictionary.state(for: pairId) {
        case .notInstalled:
            SettingsCapsuleButton("lyrics.settings.dictionary_download", systemImage: "arrow.down.circle", size: .compact) {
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
            SettingsStatusBadge("onboarding.status.installed", color: .green)
        case .failed:
            SettingsCapsuleButton("onboarding.action.retry", size: .compact) {
                dictionary.downloadDictionary(pairId: pairId)
            }
        }
    }

    // MARK: Genius Card

    private var geniusCard: some View {
        SettingsCard(
            title: "Genius",
            systemImage: "text.quote",
        ) {
            if genius.hasToken && !isEditingGenius {
                SettingsRow(title: "lyrics.settings.genius_token") {
                    HStack(spacing: 8) {
                        SettingsCapsuleButton("soloist.edit_key", size: .compact) {
                            isEditingGenius = true
                            geniusError = nil
                        }
                        SettingsCapsuleButton("action.remove", role: .destructive, size: .compact) {
                            KeychainManager.clearGeniusToken()
                            genius.invalidateAll()
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    SettingsSecureField(placeholder: "lyrics.settings.genius_token", text: $geniusTokenInput)
                    HStack(spacing: 8) {
                        SettingsLinkCapsule(
                            titleKey: "lyrics.settings.get_genius_token",
                            destination: URL(string: "https://genius.com/api-clients")!,
                        )
                        Spacer()
                        if isEditingGenius {
                            SettingsCapsuleButton("action.cancel", size: .compact) {
                                geniusTokenInput = ""
                                isEditingGenius = false
                                geniusError = nil
                            }
                        }
                        SettingsCapsuleButton("playlist.edit_details.save", role: .primary, size: .compact) {
                            let trimmed = geniusTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            do {
                                try KeychainManager.saveGeniusToken(trimmed)
                                geniusTokenInput = ""
                                isEditingGenius = false
                                geniusError = nil
                                genius.invalidateAll()
                            } catch {
                                geniusError = error.localizedDescription
                            }
                        }
                        .disabled(geniusTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.vertical, 10)
            }

            if let geniusError {
                Text(verbatim: geniusError)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(.bottom, 8)
            }

            SettingsRowDivider()

            SetupGuideAccordion(
                titleKey: "onboarding.guide.show",
                isExpanded: $showGeniusGuide,
            ) {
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
                SettingsStatusBadge("onboarding.status.optional", color: .secondary, showDot: false)
            }
        }
    }

    // MARK: Discord Card

    private var discordCard: some View {
        SettingsCard(
            title: "Discord Rich Presence",
            systemImage: "waveform",
        ) {
            SettingsToggleRow(
                title: "discord.settings.enable",
                isOn: Bindable(discord).isEnabled,
            )

            SettingsRowDivider()

            if !discord.clientId.isEmpty && !isEditingDiscord {
                SettingsRow(title: "discord.settings.app_id") {
                    HStack(spacing: 8) {
                        SettingsStatusBadge("soloist.key_saved", color: .green)
                        SettingsCapsuleButton("soloist.edit_key", size: .compact) {
                            discordAppIdInput = ""
                            isEditingDiscord = true
                        }
                        SettingsCapsuleButton("action.remove", role: .destructive, size: .compact) {
                            discord.clientId = ""
                            discordAppIdInput = ""
                            isEditingDiscord = false
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    SettingsSecureField(placeholder: "discord.settings.app_id", text: $discordAppIdInput)
                    HStack(spacing: 8) {
                        SettingsLinkCapsule(
                            titleKey: "discord.settings.portal_link",
                            destination: URL(string: "https://discord.com/developers/applications")!,
                        )
                        Spacer()
                        if isEditingDiscord {
                            SettingsCapsuleButton("action.cancel", size: .compact) {
                                discordAppIdInput = ""
                                isEditingDiscord = false
                            }
                        }
                        SettingsCapsuleButton("playlist.edit_details.save", role: .primary, size: .compact) {
                            discord.clientId = discordAppIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            discord.isEnabled = true
                            discordAppIdInput = ""
                            isEditingDiscord = false
                        }
                        .disabled(discordAppIdInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.vertical, 10)
            }

            SettingsRowDivider()

            SetupGuideAccordion(
                titleKey: "onboarding.guide.show",
                isExpanded: $showDiscordGuide,
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    guideBullet("onboarding.extras.discord_guide_1")
                    guideBullet("onboarding.extras.discord_guide_2")
                    guideBullet("onboarding.extras.discord_guide_3")
                }
            }
        } trailing: {
            discordBadge
        }
    }

    private var discordBadge: some View {
        let (label, color): (String, Color) = switch discord.status {
        case .disabled: (String(localized: "onboarding.status.optional"), .secondary)
        case .missingClientId: (String(localized: "discord.status.missing_app_id"), .orange)
        case .waitingForDiscord: (String(localized: "discord.status.waiting"), .orange)
        case .connecting: (String(localized: "discord.status.connecting"), .orange)
        case .connected: (String(localized: "discord.status.connected"), .green)
        case let .error(msg): (msg, .red)
        }
        return SettingsStatusBadge(verbatim: label, color: color, showDot: discord.status != .disabled)
    }
}

// MARK: - Shared Onboarding Building Blocks

func guideBullet(_ key: LocalizedStringKey) -> some View {
    HStack(alignment: .top, spacing: 8) {
        Circle()
            .fill(Color.secondary.opacity(0.6))
            .frame(width: 4, height: 4)
            .padding(.top, 6)
        Text(key)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SetupGuideAccordion<Content: View>: View {
    let titleKey: LocalizedStringKey
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    @State private var measuredHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let anim: Animation = reduceMotion
                    ? .easeOut(duration: 0.14)
                    : .spring(response: 0.30, dampingFraction: 0.88)
                withAnimation(anim) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text(titleKey)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 10)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 0) {
                content()
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { newHeight in
                        measuredHeight = newHeight
                    }
            }
            .frame(height: isExpanded ? (measuredHeight > 0 ? measuredHeight : nil) : 0, alignment: .top)
            .clipped()
            .opacity(isExpanded ? 1 : 0)
            .allowsHitTesting(isExpanded)
            .accessibilityHidden(!isExpanded)
        }
    }
}

private struct OnboardingPrimaryCTA: View {
    let titleKey: LocalizedStringKey
    var systemImage: String?
    var height: CGFloat = 46
    var horizontalPadding: CGFloat = 28
    var fontSize: CGFloat = 15
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: fontSize - 1, weight: .semibold))
                }
                Text(titleKey)
                    .font(.system(size: fontSize, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .buttonStyle(
            OnboardingPrimaryCTAStyle(
                height: height,
                horizontalPadding: horizontalPadding,
                isDark: colorScheme == .dark,
                isEnabled: isEnabled,
                isHovering: $isHovering,
            ),
        )
    }
}

private struct OnboardingPrimaryCTAStyle: ButtonStyle {
    let height: CGFloat
    let horizontalPadding: CGFloat
    let isDark: Bool
    let isEnabled: Bool
    @Binding var isHovering: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let hovering = isHovering && isEnabled
        let baseWash = isDark ? Color.white : Color.black
        let wash = baseWash.opacity(
            pressed
                ? (isDark ? 0.30 : 0.22)
                : (hovering ? (isDark ? 0.24 : 0.16) : (isDark ? 0.16 : 0.11)),
        )

        configuration.label
            .foregroundStyle(.primary)
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .background(Capsule().fill(wash))
            .modifier(SettingsGlassCapsuleSurface())
            .contentShape(.capsule)
            .opacity(isEnabled ? 1.0 : 0.45)
            .scaleEffect(isEnabled ? (pressed ? 0.96 : (hovering ? 1.035 : 1.0)) : 1.0)
            .onHover { isHovering = $0 }
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: hovering)
            .animation(.easeOut(duration: 0.10), value: pressed)
    }
}

private struct OnboardingFooterBar<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
                .frame(height: 0.75)

            HStack(spacing: 10) {
                content()
            }
            .frame(maxWidth: 620)
            .padding(.horizontal, 36)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
    }
}
