//
//  SectionHeader.swift
//  Spotifly
//
//  A page section's title and the row of cards under it, as the start page and search draw them
//

import SwiftUI

/// A section's title on the page's 28 pt inset, with an optional control on its right, such as a
/// range picker or "Alle anzeigen".
struct SectionHeader<Trailing: View>: View {
    let title: Text
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let s = UIScaleState.shared.scale
        HStack(spacing: 8 * s) {
            title
                .font(.system(size: (22 * s).rounded(), weight: .bold))
            Spacer()
            trailing
        }
        .padding(.horizontal, 28 * s)
        .padding(.top, 24 * s)
        .padding(.bottom, 10 * s)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(_ title: Text) {
        self.title = title
        trailing = EmptyView()
    }
}

/// A wrapping grid of cards at least 150 pt wide, 16 pt apart, on the page's 28 pt inset.
struct CardGrid<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        let s = UIScaleState.shared.scale
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 156 * s, maximum: 196 * s), spacing: 18 * s, alignment: .top)], spacing: 18 * s) {
            content
        }
        .padding(.horizontal, 28 * s)
        .padding(.vertical, 10 * s)
    }
}

/// A horizontal row of cards, 16 pt apart, on the page's 28 pt inset.
struct CardRow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        let s = UIScaleState.shared.scale
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 16 * s) {
                content
            }
            .padding(.horizontal, 28 * s)
            .padding(.vertical, 12 * s)
        }
        .scrollClipDisabled()
        .scrollIndicators(.hidden)
    }
}
