//
//  SearchHomeView.swift
//  Spotifly
//
//  The search page before a search: polished recent searches list with hover feedback and Liquid Glass clear button.
//

import SwiftUI

/// The search page with nothing typed: the searches made last, which run again on a click, kept
/// on this Mac only. The toolbar's field takes the focus as it opens.
struct SearchHomeView: View {
    @Environment(SearchService.self) private var searchService
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var appeared = false

    var body: some View {
        let s = UIScaleState.shared.scale

        Group {
            if searchService.recentSearches.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(.secondary.opacity(0.65))
                        .padding(.bottom, 2)

                    Text("search.no_recent")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text("search.no_recent_description")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                .padding(.horizontal, 32)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 12 * s) {
                            Text("search.recent")
                                .font(.system(size: (22 * s).rounded(), weight: .bold))
                                .foregroundStyle(.primary)

                            Spacer(minLength: 12)

                            ClearHistoryGlassButton {
                                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                                    searchService.clearRecentSearches()
                                }
                            }
                        }
                        .padding(.horizontal, 28 * s)
                        .padding(.top, 20 * s)
                        .padding(.bottom, 14 * s)

                        VStack(spacing: 4 * s) {
                            ForEach(Array(searchService.recentSearches.enumerated()), id: \.element) { index, query in
                                RecentSearchRow(
                                    query: query,
                                    scale: s,
                                    onSelect: {
                                        Task {
                                            await searchService.search(query: query)
                                            navigationCoordinator.navigateToSearchResults(query: query)
                                        }
                                    },
                                    onRemove: {
                                        withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84)) {
                                            searchService.removeRecentSearch(query)
                                        }
                                    },
                                )
                                .opacity(reduceMotion || appeared ? 1 : 0)
                                .offset(y: reduceMotion || appeared ? 0 : 8)
                                .animation(
                                    reduceMotion
                                        ? nil
                                        : .spring(response: 0.34, dampingFraction: 0.84).delay(Double(min(index, 8)) * 0.025),
                                    value: appeared,
                                )
                                .transition(
                                    reduceMotion
                                        ? .opacity
                                        : .asymmetric(
                                            insertion: .opacity.combined(with: .offset(y: 6)),
                                            removal: .opacity.combined(with: .offset(x: -10)),
                                        ),
                                )
                            }
                        }
                        .padding(.horizontal, 20 * s)

                        Text("search.recent_footer")
                            .font(.caption)
                            .foregroundStyle(.secondary.opacity(0.75))
                            .padding(.horizontal, 28 * s)
                            .padding(.top, 14 * s)
                    }
                    .padding(.bottom, 28 * s)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86), value: searchService.recentSearches)
        .onAppear {
            appeared = true
            focusToolbarSearchField()
        }
    }
}

private struct RecentSearchRow: View {
    let query: String
    let scale: CGFloat
    let onSelect: () -> Void
    let onRemove: () -> Void

    @State private var isHovering = false
    @State private var isHoveringRemove = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12 * scale) {
            Button(action: onSelect) {
                HStack(spacing: 12 * scale) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8 * scale, style: .continuous)
                            .fill(Color.primary.opacity(isHovering ? 0.11 : 0.06))
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 13 * scale, weight: .medium))
                            .foregroundStyle(.primary.opacity(isHovering ? 0.88 : 0.56))
                    }
                    .frame(width: (32 * scale).rounded(), height: (32 * scale).rounded())

                    Text(verbatim: query)
                        .font(.system(size: 13.5 * scale, weight: isHovering ? .semibold : .medium))
                        .foregroundStyle(.primary.opacity(isHovering ? 0.98 : 0.84))
                        .lineLimit(1)
                        .offset(x: !reduceMotion && isHovering ? 2 : 0)

                    Spacer(minLength: 8)

                    Image(systemName: "arrow.up.left")
                        .font(.system(size: 11 * scale, weight: .medium))
                        .foregroundStyle(.secondary.opacity(isHovering ? 0.72 : 0.0))
                        .offset(x: !reduceMotion && isHovering ? 0 : 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5 * scale, weight: .bold))
                    .foregroundStyle(.primary.opacity(isHoveringRemove ? 0.95 : 0.58))
                    .frame(width: (24 * scale).rounded(), height: (24 * scale).rounded())
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(isHoveringRemove ? 0.16 : 0.08)),
                    )
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .scaleEffect(!reduceMotion && isHoveringRemove ? 1.08 : (isHovering ? 1.0 : 0.84))
            .opacity(isHovering ? 1.0 : 0.0)
            .allowsHitTesting(isHovering)
            .onHover { isHoveringRemove = $0 }
            .help("search.remove_recent")
            .named("search.remove_recent")
        }
        .padding(.horizontal, 10 * scale)
        .padding(.vertical, 7 * scale)
        .background(
            RoundedRectangle(cornerRadius: 11 * scale, style: .continuous)
                .fill(Color.primary.opacity(isHovering ? 0.065 : 0.0)),
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11 * scale, style: .continuous)
                .strokeBorder(Color.primary.opacity(isHovering ? 0.08 : 0.0), lineWidth: 0.6),
        )
        .scaleEffect(!reduceMotion && isHovering ? 1.006 : 1.0)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.80), value: isHovering)
        .animation(reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 0.78), value: isHoveringRemove)
    }
}

private struct ClearHistoryGlassButton: View {
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "trash")
                    .font(.system(size: 11, weight: .medium))
                Text("search.clear_recent")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(.primary.opacity(isHovering ? 0.96 : 0.74))
            .padding(.horizontal, 13)
            .padding(.vertical, 6.5)
            .contentShape(.capsule)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(ClearHistoryPressStyle(isHovering: isHovering, reduceMotion: reduceMotion))
        .onHover { isHovering = $0 }
    }
}

private struct ClearHistoryPressStyle: ButtonStyle {
    let isHovering: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1.0 : (configuration.isPressed ? 0.95 : (isHovering ? 1.035 : 1.0)))
            .brightness(isHovering && !configuration.isPressed ? 0.04 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.76), value: isHovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
