//
//  LocalFilesView.swift
//  Glidify
//
//  SwiftUI scroll container hosting AppKitLocalFilesPageView (exact Album UI & animations).
//

import SwiftUI

struct LocalFilesView: View {
    static let localBackdropPalette: [Color] = [
        Color(red: 0.30, green: 0.305, blue: 0.32),
        Color(red: 0.27, green: 0.275, blue: 0.29),
        Color(red: 0.23, green: 0.235, blue: 0.25),
        Color(red: 0.29, green: 0.295, blue: 0.31),
    ]

    @Environment(AppStore.self) private var store
    @Environment(TrackService.self) private var trackService
    @Environment(PlaylistService.self) private var playlistService
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(NavigationCoordinator.self) private var navigationCoordinator

    @State private var heightState = AppKitPageHeightState()
    @State private var pageHolder = LocalFilesPageHolder()

    var body: some View {
        let s = UIScaleState.shared.scale
        let page = pageHolder.ensurePage(
            store: store,
            trackService: trackService,
            playlistService: playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
            heightState: heightState,
        )
        ScrollView {
            AppKitDocumentBridge(page: page, heightVersion: heightState.version)
                .frame(maxWidth: .infinity)
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .contentMargins(.bottom, NowPlayingBarView.barClearance(scale: s))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: s) { _, newScale in
            page.setPageScale(newScale)
        }
    }
}

@MainActor
private final class LocalFilesPageHolder {
    private var page: AppKitLocalFilesPageView?

    func ensurePage(
        store: AppStore,
        trackService: TrackService,
        playlistService: PlaylistService,
        playbackViewModel: PlaybackViewModel,
        navigationCoordinator: NavigationCoordinator,
        heightState: AppKitPageHeightState,
    ) -> AppKitLocalFilesPageView {
        if let page { return page }
        let created = AppKitLocalFilesPageView(
            store: store,
            trackService: trackService,
            playlistService: playlistService,
            playbackViewModel: playbackViewModel,
            navigationCoordinator: navigationCoordinator,
        )
        created.onHeightInvalidated = { [weak heightState] in
            heightState?.version &+= 1
        }
        page = created
        return created
    }
}
