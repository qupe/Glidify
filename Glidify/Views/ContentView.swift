//
//  ContentView.swift
//  Spotifly
//
//  Created by Ralph von der Heyden on 30.12.25.
//

import SwiftUI

struct ContentView: View {
    /// The app's, not the window's, like the session it ends; see `GlidifyApp`.
    @Environment(AuthViewModel.self) private var viewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    @AppStorage(OnboardingView.completedKey) private var hasCompletedOnboarding = false
    @State private var showSplash: Bool = {
        if GlidifyApp.hostsUnitTests { return false }
        if UserDefaults.standard.bool(forKey: AppLanguageState.skipSplashOnceKey) {
            UserDefaults.standard.removeObject(forKey: AppLanguageState.skipSplashOnceKey)
            return false
        }
        return true
    }()
    @State private var isPreviewingOnboarding: Bool = {
        if CommandLine.arguments.contains("--preview-onboarding") { return true }
        if UserDefaults.standard.bool(forKey: AppLanguageState.reopenOnboardingKey) {
            UserDefaults.standard.removeObject(forKey: AppLanguageState.reopenOnboardingKey)
            return true
        }
        return false
    }()
    @State private var didHandleLaunchOpenSettings = false

    private var shouldShowOnboarding: Bool {
        if viewModel.isLoading {
            return false
        }
        return isPreviewingOnboarding || !viewModel.isSignedIn || !hasCompletedOnboarding
    }

    var body: some View {
        ZStack {
            Group {
                if viewModel.isLoading {
                    Color.clear
                        .frame(minWidth: 680, minHeight: 540)
                } else if !shouldShowOnboarding, viewModel.isSignedIn, let session = viewModel.sessions.current {
                    // Started as the account signed in (`AuthViewModel.startSession`); read here only.
                    LoggedInView(session: session, onLogout: { Task { await viewModel.logout() } })
                        .transition(.opacity)
                } else {
                    OnboardingView(
                        authViewModel: viewModel,
                        isPreviewMode: isPreviewingOnboarding,
                        isSplashVisible: showSplash,
                        onFinish: {
                            let anim: Animation = reduceMotion
                                ? .easeOut(duration: 0.20)
                                : .spring(response: 0.46, dampingFraction: 0.88)
                            withAnimation(anim) {
                                hasCompletedOnboarding = true
                                isPreviewingOnboarding = false
                            }
                        },
                    )
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
                }
            }

            if showSplash {
                LaunchSplashOverlay(isAuthLoading: viewModel.isLoading) {
                    showSplash = false
                }
                .ignoresSafeArea(.all)
                .zIndex(100)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: GlidifyCLIConstants.localPreviewOnboardingNotification)) { _ in
            withAnimation(reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.42, dampingFraction: 0.88)) {
                isPreviewingOnboarding = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: GlidifyCLIConstants.localSettingsTabNotification)) { note in
            let target = (note.object as? String) ?? "general"
            openSettingsAndSelect(target)
        }
        .onAppear {
            guard !didHandleLaunchOpenSettings else { return }
            didHandleLaunchOpenSettings = true
            let args = CommandLine.arguments
            if let idx = args.firstIndex(of: "--open-settings"), args.indices.contains(idx + 1) {
                let target = args[idx + 1]
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(900))
                    openSettingsAndSelect(target)
                }
            }
        }
    }

    private func openSettingsAndSelect(_ target: String) {
        openSettings()
        UserDefaults.standard.set(target, forKey: "pendingSettingsTab")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            NotificationCenter.default.post(name: .glidifyApplySettingsTab, object: target)
        }
    }
}

#Preview {
    ContentView()
        .environment(WindowState())
}
