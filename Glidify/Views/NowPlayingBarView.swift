//
//  NowPlayingBarView.swift
//  Spotifly
//
//  Persistent now playing bar at the bottom of the window
//

import AppKit
import SwiftUI

struct NowPlayingBarView: View {
    var availableWidth: CGFloat?

    @Environment(AppStore.self) private var store
    @Environment(NavigationCoordinator.self) private var navigationCoordinator
    @Environment(TrackService.self) private var trackService
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(PlayerModel.self) private var player
    @Environment(WindowState.self) private var windowState

    @State private var cachedAlbumArtImage: Image?
    private let network = NetworkMonitor.shared
    @State private var cachedAlbumArtURL: String?
    @State private var showNewPlaylistDialog = false
    @State private var showPlaylistAddedSuccess = false
    /// What the bar's own width leaves room for. A tier rather than the width, so a resize
    /// redraws the bar only when it crosses one.
    @State private var fit = Fit.everything

    @State private var showFullErrorMessage = false
    @State private var isHoveringArt = false
    @State private var isHoveringMenu = false
    @State private var optimisticIsPlaying: Bool?
    @State private var optimisticGeneration = 0
    @State private var shuffleBounceCount = 0
    @State private var repeatBounceCount = 0
    @State private var containerWidth: CGFloat = 1040

    private var responsiveMaxBarWidth: CGFloat {
        let s = UIScaleState.shared.scale
        let effectiveContainer = availableWidth ?? containerWidth
        return min(max(Self.maxBarWidth * s, effectiveContainer * 0.66), 1180 * s)
    }

    private var effectiveIsPlaying: Bool {
        optimisticIsPlaying ?? playbackViewModel.isPlaying
    }

    /// Whether something is currently playing or queued
    private var hasPlayback: Bool {
        playbackViewModel.currentTrackUri != nil
    }

    static let maxBarWidth: CGFloat = 840
    private static let barHeight: CGFloat = 72
    private static let barBottomPadding: CGFloat = 14

    /// Under 680 pt the volume, then under 640 pt the time, make room for the title.
    private nonisolated enum Fit: Equatable {
        case everything
        case noVolume
        case noTime

        init(width: CGFloat) {
            self = width >= 680 ? .everything : (width >= 640 ? .noVolume : .noTime)
        }
    }

    /// The room a scrolling page leaves under its end, which the bar floats over, with 20 to spare.
    static let contentClearance = barHeight + barBottomPadding + 20

    static func barClearance(scale: CGFloat) -> CGFloat {
        (barHeight + barBottomPadding) * scale + 20
    }

    private var isMini: Bool {
        windowState.isMiniPlayerMode
    }

    var body: some View {
        let s = UIScaleState.shared.scale
        let content = playerLayout
            .frame(height: isMini ? nil : (Self.barHeight * s).rounded())
            .frame(maxWidth: isMini ? .infinity : responsiveMaxBarWidth, maxHeight: isMini ? .infinity : nil)
            .onGeometryChange(for: Fit.self) { Fit(width: $0.size.width / max(0.85, s)) } action: { fit = $0 }
            .modifier(NowPlayingBarBackground(isMiniPlayerMode: isMini))
            .padding(.horizontal, isMini ? 0 : 20 * s)
            .padding(.bottom, isMini ? 0 : Self.barBottomPadding * s)

        Group {
            if isMini {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if availableWidth != nil {
                content
            } else {
                content
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        (proxy.size.width / 160).rounded() * 160
                    } action: { newWidth in
                        if newWidth > 0, newWidth != containerWidth {
                            containerWidth = newWidth
                        }
                    }
            }
        }
        .newPlaylistPrompt(
                isPresented: $showNewPlaylistDialog,
                trackId: playbackViewModel.currentTrack?.id,
                onAdded: showSuccessFeedback,
            )
            .task(id: playbackViewModel.currentTrackId) {
                await resolveCurrentTrackMetadataIfNeeded()
            }
            .task(id: playbackViewModel.currentTrackId) {
                await resolveCurrentTrackFavoriteStatusIfNeeded()
            }
            .onChange(of: playbackViewModel.isPlaying) { _, newValue in
                if newValue == optimisticIsPlaying {
                    optimisticIsPlaying = nil
                }
            }
    }

    // MARK: - Player Layout

    /// The handoff's three groups: transport, the track, and the track's and output's controls.
    private var playerLayout: some View {
        let s = UIScaleState.shared.scale
        return HStack(spacing: 6 * s) {
            playbackControls

            HStack(spacing: 12 * s) {
                Button {
                    windowState.enterFullScreenPlayer()
                } label: {
                    albumArt(size: (46 * s).rounded())
                        .overlay {
                            if isHoveringArt {
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(.black.opacity(0.45))
                                    .overlay {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.white)
                                    }
                            }
                        }
                        .scaleEffect(isHoveringArt ? 1.1 : 1.0)
                        .offset(y: isHoveringArt ? -2 : 0)
                        .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isHoveringArt)
                }
                .buttonStyle(.plain)
                .onHover { isHoveringArt = $0 }
                .help("full_screen_player.menu")

                TrackProgress(showsTime: fit != .noTime, info: trackInfo)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)

            trailingControls
        }
        .padding(.leading, 16)
        .padding(.trailing, 18)
    }

    private var trailingControls: some View {
        HStack(spacing: 4) {
            favoriteButton
                .dockMagnify()

            trackMenu
                .dockMagnify()

            // The way to Wiedergabe auf, where the device it plays on is chosen.
            Button {
                exitMiniPlayerIfNeeded()
                navigationCoordinator.selectNavigationItem(.speakers)
            } label: {
                Image(systemName: "hifispeaker.2")
                    .font(.system(size: 14.5, weight: .medium))
            }
            .buttonStyle(BarControlButtonStyle(size: 34))
            .dockMagnify()
            .named("now_playing.playing_on")

            if fit == .everything {
                VolumeControl()
            }

            // The mini player has no inspector, and this is its only way back to the full window
            // that is not in a menu.
            if isMini {
                Button {
                    windowState.toggleMiniPlayerMode()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .medium))
                }
                .buttonStyle(BarControlButtonStyle(size: 34))
                .dockMagnify()
                .named("mini_player.restore")
            } else {
                Button {
                    windowState.enterFullScreenPlayer()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .medium))
                }
                .buttonStyle(BarControlButtonStyle(size: 34))
                .dockMagnify()
                .named("full_screen_player.menu")

                Button {
                    windowState.isInspectorPresented.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(windowState.isInspectorPresented ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                }
                .buttonStyle(BarControlButtonStyle(size: 34, isActive: windowState.isInspectorPresented))
                .dockMagnify()
                .accessibilityAddTraits(windowState.isInspectorPresented ? .isSelected : [])
                .named("inspector.title")
            }
        }
        .focusEffectDisabled()
    }

    // MARK: - Shared Components

    @ViewBuilder
    private func albumArt(size: CGFloat) -> some View {
        if let url = playbackViewModel.currentTrack?.images.url(for: size, scale: displayScale) {
            let urlString = url.absoluteString
            if let cachedImage = cachedAlbumArtImage, cachedAlbumArtURL == urlString {
                // Use cached image
                cachedImage
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(.rect(cornerRadius: 6))
            } else {
                // Load new image
                RetryingAsyncImage(url: url) { phase in
                    switch phase {
                    case .empty:
                        // Offline, nothing loads until the network returns; see `Artwork`.
                        if network.isOnline {
                            ArtworkShimmerPlaceholder(size: size, shape: AnyShape(.rect(cornerRadius: 6)))
                        } else {
                            placeholderAlbumArt(size: size)
                        }
                    case let .success(image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: size, height: size)
                            .clipShape(.rect(cornerRadius: 6))
                            .onAppear {
                                cachedAlbumArtImage = image
                                cachedAlbumArtURL = urlString
                            }
                    case .failure:
                        placeholderAlbumArt(size: size)
                    @unknown default:
                        EmptyView()
                    }
                }
            }
        } else {
            placeholderAlbumArt(size: size)
        }
    }

    private func placeholderAlbumArt(size: CGFloat) -> some View {
        Image(systemName: "music.note")
            .font(.title3)
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .background(.quaternary)
            .clipShape(.rect(cornerRadius: 6))
    }

    /// The track's title and artist, or `PlaybackViewModel.errorMessage` in their place while
    /// it is set — the one place it is shown. Two caption lines fit the same height, and the
    /// mini player has no room above the bar for a banner.
    private var trackInfo: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let message = playbackViewModel.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    // Without it the row offers one line's height, and the second line the
                    // bar has room for went unused.
                    .fixedSize(horizontal: false, vertical: true)
                    // The full text at once, not as a tooltip: a tooltip waits for the
                    // pointer to rest, and the error was often gone before it appeared.
                    .onHover { hovering in
                        playbackViewModel.isErrorMessageHeld = hovering
                        showFullErrorMessage = hovering
                    }
                    // Removed under the pointer, as when a new play clears the error, the
                    // label gets no hover exit, and a hold left on would keep later errors up.
                    .onDisappear {
                        playbackViewModel.isErrorMessageHeld = false
                        showFullErrorMessage = false
                    }
                    .popover(isPresented: $showFullErrorMessage, arrowEdge: .top) {
                        Text(message)
                            .font(.callout)
                            .frame(width: 280, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(12)
                    }
            } else if let track = playbackViewModel.currentTrack {
                Text(track.name)
                    .font(.headline)
                    .lineLimit(1)
                if let artistId = track.artistId {
                    ClickableMetadataText(text: track.artistName, font: .subheadline) {
                        exitMiniPlayerIfNeeded()
                        navigationCoordinator.navigateToArtistSection(artistId: artistId)
                    }
                } else {
                    Text(track.artistName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: playbackViewModel.errorMessage)
    }

    private var playbackControls: some View {
        let s = UIScaleState.shared.scale
        return HStack(spacing: 4 * s) {
            shuffleToggle
                .dockMagnify()

            Button {
                playbackViewModel.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 15 * s, weight: .semibold))
            }
            .buttonStyle(BarControlButtonStyle(size: (34 * s).rounded()))
            .dockMagnify()
            .named("menu.previous_track")
            .disabled(!hasPlayback)

            Button {
                let nextPlaying = !effectiveIsPlaying
                optimisticGeneration += 1
                let gen = optimisticGeneration
                optimisticIsPlaying = nextPlaying
                if nextPlaying {
                    playbackViewModel.resume()
                } else {
                    playbackViewModel.pause()
                }
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    if optimisticGeneration == gen {
                        optimisticIsPlaying = nil
                    }
                }
            } label: {
                PlayPauseMorphIcon(
                    isPlaying: effectiveIsPlaying,
                    size: 22 * s,
                    color: .primary,
                )
            }
            .buttonStyle(BarControlButtonStyle(size: (42 * s).rounded()))
            .dockMagnify()
            .named(effectiveIsPlaying ? "action.pause" : "action.play")

            Button {
                playbackViewModel.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 15 * s, weight: .semibold))
            }
            .buttonStyle(BarControlButtonStyle(size: (34 * s).rounded()))
            .dockMagnify()
            .named("menu.next_track")
            .disabled(!playbackViewModel.hasNext)

            repeatButton
                .dockMagnify()
        }
        .focusEffectDisabled()
    }

    private var shuffleName: LocalizedStringKey {
        playbackViewModel.isShuffleEnabled ? "shuffle.disable" : "shuffle.enable"
    }

    private var shuffleToggle: some View {
        Button {
            playbackViewModel.toggleShuffle()
        } label: {
            Image(systemName: "shuffle")
                .font(.system(size: 14, weight: playbackViewModel.isShuffleEnabled ? .bold : .regular))
                .foregroundStyle(.primary.opacity(playbackViewModel.isShuffleEnabled ? 1.0 : 0.54))
                .animation(.easeInOut(duration: 0.20), value: playbackViewModel.isShuffleEnabled)
        }
        .buttonStyle(BarControlButtonStyle(size: 34, isActive: playbackViewModel.isShuffleEnabled))
        .disabled(!hasPlayback || !playbackViewModel.canShuffle)
        .accessibilityLabel(shuffleName)
        .accessibilityAddTraits(playbackViewModel.isShuffleEnabled ? .isSelected : [])
        // Greyed out, it says why; a radio cannot be shuffled.
        .help(playbackViewModel.canShuffle ? shuffleName : "shuffle.unavailable")
    }

    /// Three states, so a button that steps through them rather than a toggle: off, the
    /// context, the track, as on Spotify's clients.
    private var repeatButton: some View {
        let mode = playbackViewModel.repeatMode
        return Button {
            playbackViewModel.cycleRepeat()
        } label: {
            ZStack {
                Image(systemName: "repeat")
                    .font(.system(size: 14, weight: mode == .off ? .regular : .bold))
                    .opacity(mode == .track ? 0 : 1)
                Image(systemName: "repeat.1")
                    .font(.system(size: 14, weight: .bold))
                    .opacity(mode == .track ? 1 : 0)
            }
            .foregroundStyle(.primary.opacity(mode == .off ? 0.54 : 1.0))
            .animation(.easeInOut(duration: 0.18), value: mode)
        }
        .buttonStyle(BarControlButtonStyle(size: 34, isActive: mode != .off))
        // Greyed out only where it would switch repeat on and cannot: a radio. Once on, as
        // repeat-one carried into a radio, its next step leads back to off, which is allowed.
        .disabled(!hasPlayback || (mode == .off && !playbackViewModel.canRepeat))
        .accessibilityLabel(repeatName(mode))
        .help(mode == .off && !playbackViewModel.canRepeat ? "repeat.unavailable" : repeatName(mode))
    }

    private func repeatName(_ mode: RepeatMode) -> LocalizedStringKey {
        switch mode {
        case .off: "repeat.off"
        case .context: "repeat.context"
        case .track: "repeat.track"
        }
    }

    /// Whether the current track is favorited (from global store)
    private var isCurrentTrackFavorited: Bool {
        guard let trackId = playbackViewModel.currentTrackId else { return false }
        return store.isFavorite(trackId)
    }

    private var favoriteButton: some View {
        let heartTint: Color = if NowPlayingBarAppearanceState.shared.isArtworkHeartEnabled,
                                  let visual = CurrentTrackVisualCache.cachedVisual(for: playbackViewModel.currentTrack?.images, scale: displayScale)
        {
            ArtworkColorExtractor.heartColor(from: visual.palette, surface: .bottomBar(isDark: colorScheme == .dark))
        } else {
            .red
        }
        return Button {
            Task {
                await playbackViewModel.toggleCurrentTrackFavorite()
            }
        } label: {
            Image(systemName: isCurrentTrackFavorited ? "heart.fill" : "heart")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(isCurrentTrackFavorited ? heartTint : Color.primary)
                .animation(MotionTokens.fadeSlow, value: playbackViewModel.currentTrackId)
                .symbolEffect(.bounce, value: isCurrentTrackFavorited)
        }
        .buttonStyle(BarControlButtonStyle(size: 34))
        .named(.favoriteToggle(isFavorited: isCurrentTrackFavorited))
    }

    private func resolveCurrentTrackMetadataIfNeeded() async {
        guard let trackId = playbackViewModel.currentTrackId else { return }

        do {
            try await trackService.ensureTracksLoaded(trackIds: [trackId])
            // The task may have outlived this ID. The update is still safe because it
            // resolves PlaybackViewModel's current logical URI rather than `trackId`.
            playbackViewModel.updateNowPlayingInfo()
        } catch {
            debugLog("NowPlayingBarView", "Failed to load metadata for \(trackId): \(error)")
        }
    }

    /// Resolves the heart for whatever is playing.
    ///
    /// `ensureFavoriteStatuses`, not `refreshFavoriteStatuses`: this runs from `.task(id:)`,
    /// which restarts every time the view *appears*, not only when the track changes — and this
    /// bar re-appears often, since it is an overlay on a region that swaps between two- and
    /// three-column layouts as you navigate. A forced refresh made each of those a real
    /// `/me/tracks/contains` request: one continuously playing track drew seven of them in under
    /// two minutes, all returning the same answer.
    ///
    /// What that costs is picking up a favorite toggled on another device while this track plays.
    /// It is a fair trade — every other list in the app already resolves statuses through the
    /// cache, so this makes the bar consistent rather than uniquely stale — and the real fix is
    /// Spotify's collection change feed, which the Rust path received over Mercury and dropped
    /// unread, and which nothing subscribes to at all now (`plans/done/single-grant-partner-api.md`,
    /// task 12). Polling on view re-appearance was never going to be the right mechanism for that.
    private func resolveCurrentTrackFavoriteStatusIfNeeded() async {
        guard let trackId = playbackViewModel.currentTrackId else { return }

        await trackService.ensureFavoriteStatuses(trackIds: [trackId])
    }

    @ViewBuilder
    private var trackMenu: some View {
        if let track = playbackViewModel.currentTrack {
            Menu {
                TrackContextMenu(
                    track: track,
                    currentSection: .queue,
                    selectionId: nil,
                    // The now-playing bar knows the song, never which playlist row it came
                    // from — and with no playlist selected there is nothing to remove from
                    // anyway.
                    itemUid: nil,
                    showNewPlaylistDialog: $showNewPlaylistDialog,
                    onPlaylistAdded: showSuccessFeedback,
                    onNavigate: exitMiniPlayerIfNeeded,
                )
            } label: {
                // A menu takes its accessibility name from its label, not from a modifier.
                Label("action.more", systemImage: showPlaylistAddedSuccess ? "checkmark.circle.fill" : "ellipsis")
                    .font(.system(size: 14.5, weight: .medium))
                    .labelStyle(.iconOnly)
                    .foregroundStyle(showPlaylistAddedSuccess ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.primary.opacity(isHoveringMenu ? 0.10 : 0)))
                    .contentShape(.circle)
                    .animation(.easeInOut(duration: 0.16), value: showPlaylistAddedSuccess)
                    .animation(.easeOut(duration: 0.14), value: isHoveringMenu)
            }
            .onHover { isHoveringMenu = $0 }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .focusable(false)
            .focusEffectDisabled()
            .fixedSize()
            .disabled(showPlaylistAddedSuccess)
            .help("action.more")
        }
    }

    private func exitMiniPlayerIfNeeded() {
        if isMini {
            windowState.toggleMiniPlayerMode()
        }
    }

    private func showSuccessFeedback() {
        showPlaylistAddedSuccess = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            showPlaylistAddedSuccess = false
        }
    }
}

// MARK: - Progress

/// The title row with the time beside it, and the seek slider under it, on one timeline: 10 FPS
/// under the pointer, where a drag wants it, once a second otherwise, and paused while nothing
/// plays, since each tick costs the main thread ~5 ms of SwiftUI update, all of the app's CPU
/// when idle. A seek or a new position still redraws it, through the view model. A view of its
/// own, so the ticks and the hover redraw this alone and not the bar.
private struct TrackProgress<Info: View>: View {
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(WindowState.self) private var windowState

    let showsTime: Bool
    let info: Info

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var dragPositionMs: Double = 0

    var body: some View {
        TimelineView(.animation(minimumInterval: isHovering ? 0.1 : 1.0, paused: !playbackViewModel.isPlaying || isDragging || !AppRenderLifecycle.shared.isWindowVisible || windowState.isFullScreenPlayer)) { _ in
            let liveMs = Double(playbackViewModel.interpolatedPositionMs)
            let displayedMs = isDragging ? dragPositionMs : liveMs
            // The length Control Center shows too, 0 while none is known.
            let durationMs = playbackViewModel.displayedDurationMs ?? 0
            let position = formatTrackTime(milliseconds: Int(displayedMs))
            let duration = formatTrackTime(milliseconds: Int(durationMs))

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    info
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if showsTime {
                        Text(verbatim: "\(position) / \(duration)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                    }
                }

                Slider(
                    value: Binding(
                        get: { min(displayedMs, Double(max(durationMs, 1))) },
                        set: { newValue in
                            dragPositionMs = newValue
                            if !isDragging {
                                playbackViewModel.seek(to: UInt32(newValue))
                            }
                        },
                    ),
                    in: 0 ... Double(max(durationMs, 1)),
                    onEditingChanged: { editing in
                        if editing {
                            dragPositionMs = liveMs
                            isDragging = true
                        } else {
                            let target = UInt32(dragPositionMs)
                            isDragging = false
                            playbackViewModel.seek(to: target)
                        }
                    },
                )
                .controlSize(.mini)
                .frame(height: 10)
                // Its value is milliseconds, which accessibility would read out as they are.
                .accessibilityLabel("now_playing.position")
                .accessibilityValue(Text("now_playing.position_value \(position) \(duration)"))
                .onHover { isHovering = $0 }
            }
        }
    }
}

// MARK: - Volume

/// The icon and a 72 pt slider: what `PlaybackViewModel.sliderVolume` shows, the active device's
/// volume. With no device active it is greyed. A device that controls its own volume greys it
/// too, and says so as the tooltip: a greyed-out slider says "not now", not that the device is
/// the reason. A view of its own, so a drag or a device's report redraws this alone and not the
/// bar.
private struct VolumeControl: View {
    @Environment(PlaybackViewModel.self) private var playbackViewModel
    @Environment(PlayerModel.self) private var player

    @State private var isDragging = false
    @State private var dragVolume: Double = 0

    var body: some View {
        let liveVolume = playbackViewModel.sliderVolume * 100
        let volume = isDragging ? dragVolume : liveVolume
        let refused = playbackViewModel.sliderRefused

        HStack(spacing: 6) {
            Image(systemName: volume == 0 ? "speaker.fill" : (volume < 50 ? "speaker.wave.1.fill" : "speaker.wave.3.fill"))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)

            Slider(
                value: Binding(
                    get: { volume },
                    set: { newValue in
                        dragVolume = newValue
                        playbackViewModel.setVolumeFromSlider(newValue / 100)
                    },
                ),
                in: 0 ... 100,
                onEditingChanged: { editing in
                    playbackViewModel.setVolumeDragging(editing)
                    if editing {
                        dragVolume = liveVolume
                        isDragging = true
                    } else {
                        isDragging = false
                        playbackViewModel.setVolumeFromSlider(dragVolume / 100)
                    }
                },
            )
            .controlSize(.small)
            .frame(width: 84)
            .disabled(refused)
            .accessibilityLabel("volume.title")
            .accessibilityValue(Text(volume / 100, format: .percent.precision(.fractionLength(0))))
        }
        .padding(.horizontal, 4)
        .help(helpText(refused: refused))
    }

    /// Why the slider is greyed, if a device is the reason.
    private func helpText(refused: Bool) -> Text {
        if refused, let device = player.activeDevice {
            Text("volume.device_controls_itself \(device.name)")
        } else {
            Text("volume.title")
        }
    }
}

private struct BarControlButtonStyle: ButtonStyle {
    let size: CGFloat
    var isActive: Bool = false

    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .background(
                Circle()
                    .fill(
                        configuration.isPressed
                            ? AnyShapeStyle(Color.primary.opacity(0.16))
                            : (isHovering
                                ? AnyShapeStyle(Color.primary.opacity(0.10))
                                : (isActive ? AnyShapeStyle(.tint.opacity(0.14)) : AnyShapeStyle(Color.clear)))
                    ),
            )
            .scaleEffect(configuration.isPressed ? 0.88 : 1.0)
            .contentShape(.circle)
            .focusable(false)
            .focusEffectDisabled()
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.14), value: isHovering)
    }
}

/// Smooth hover lift with a stationary background tracking hit-box so scaling/lifting
/// never shifts the hover area out from under the pointer and causes jitter.
private struct DockMagnifyModifier: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(isHovered ? 1.15 : 1.0)
            .offset(y: isHovered ? -2 : 0)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isHovered)
            .background {
                Color.clear
                    .contentShape(.rect)
                    .onHover { isHovered = $0 }
            }
    }
}

private extension View {
    func dockMagnify() -> some View {
        modifier(DockMagnifyModifier())
    }
}

// MARK: - Glass Effect Background

/// Applies either a solid background (mini player) or liquid glass effect (expanded mode)
private struct NowPlayingBarBackground: ViewModifier {
    let isMiniPlayerMode: Bool

    func body(content: Content) -> some View {
        if isMiniPlayerMode {
            content
                .background(Color(NSColor.windowBackgroundColor))
        } else {
            content
                .glidifyGlassSurface(in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 8, x: 0, y: 4)
        }
    }
}

extension View {
    /// Room under the end of a form, list or table, which the bar floats over: the content
    /// margin the logged-in view sets reaches a scroll view but none of these, not the region's
    /// nor their own (seen at the end of Favorites).
    func playerBarClearance() -> some View {
        safeAreaPadding(.bottom, NowPlayingBarView.barClearance(scale: UIScaleState.shared.scale))
    }
}
