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
    @AppStorage(OnboardingView.completedKey) private var hasCompletedOnboarding = false
    @State private var showSplash = !GlidifyApp.hostsUnitTests
    @State private var isPreviewingOnboarding = CommandLine.arguments.contains("--preview-onboarding")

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
    }
}

#Preview {
    ContentView()
        .environment(WindowState())
}
