//
//  PlayerModel.swift
//  Spotifly
//
//  What the UI shows of the player.
//

import Foundation
import Observation

/// What the UI shows of the player, on the main actor.
///
/// The client yields a snapshot on every change and never waits for this side
/// to take it; one task applies them here. Nothing that reads the model needs a
/// subscription or a hop to the main queue, and a main thread that stalls finds
/// the newest state afterwards instead of working through every state in
/// between. Observation tracks what each view reads.
@MainActor
@Observable
final class PlayerModel {
    static let shared = PlayerModel(snapshots: LibrespotClient.shared.snapshots)

    /// The streaming session, as the connection dashboard shows it.
    private(set) var connection: SpotifyConnection?

    /// Whichever device is playing, Soloist included, mirrored from the cluster.
    private(set) var playback: PlaybackState?

    /// The queue around the current track, and the context it plays from.
    private(set) var queue: QueueState?

    /// `queue` as the app's rows, written with it in `apply(_:)`.
    ///
    /// Here rather than as a copy in the store: that one was written by a task after each
    /// change, so it could describe another queue than the context named here in the same frame,
    /// and it kept the last non-empty one when the player had moved on. Written in the same call
    /// as `queue`, the rows and the queue's context always come from one snapshot. Kept rather
    /// than worked out on each read, because the queue panel reads it once per row.
    private(set) var queueEntries = Queue(nil)

    /// The active Connect device, or nil while none is. A transfer sets it ahead
    /// of the cluster; see `setActiveDevice(_:holdSeconds:)`.
    private(set) var activeDeviceId: String?

    /// The last active device reported verbatim by the cluster, even while an
    /// optimistic transfer hold keeps `activeDeviceId` pinned in the UI.
    private(set) var lastReportedActiveDeviceId: String?

    /// The cluster report last applied. A transfer compares it before and after,
    /// to tell whether one landed while it waited.
    private(set) var clusterRevision = 0

    /// Cluster-level `is_private_player_state` (field 14) reported by Spotify Connect.
    private(set) var isClusterPrivateSession = false

    /// Holds an optimistic Connect device transfer briefly so stale heartbeats
    /// never bounce the UI back to the old device for a few milliseconds.
    private var pendingActiveDevice: (id: String?, expiresAt: Double)?

    /// Fired synchronously whenever `activeDeviceId` or its reported volume changes,
    /// so `PlaybackViewModel` can emit a volume glide *before* UI observers snap the slider.
    var onActiveDeviceTransition: ((_ previousDeviceId: String?, _ previousVolume: Double?, _ nextDeviceId: String?, _ nextVolume: Double?) -> Void)?

    /// Guards an optimistic queue reorder against stale pre-reorder cluster echoes
    /// so rows never bounce back and forth during the Spotify Connect round-trip.
    private var pendingQueueReorder: (expected: [String], previous: [String], currentUri: String?, expiresAt: Double)?
    /// Holds transient partial queue snapshots (e.g. Spotify emitting only 3-4 rows mid-reload
    /// when jumping to a `.previous` track) so the Queue tab never collapses to y=0 or flashes `Up Next`.
    private var deferredPartialQueue: QueueState?
    private var deferredPartialQueueTask: Task<Void, Never>?

    /// The devices as the cluster reported them; nil until it has.
    private var reportedDevices: [Device]?

    /// Starts applying `snapshots`; without them, the model changes only
    /// through `apply(_:)`, which is what tests use.
    init(snapshots: AsyncStream<PlayerSnapshot>? = nil) {
        guard let snapshots else { return }
        Task { [weak self] in
            for await snapshot in snapshots {
                self?.apply(snapshot)
            }
        }
    }

    /// The Connect devices, each marked active by `activeDeviceId`.
    var devices: [Device] {
        (reportedDevices ?? []).map { $0.marked(active: $0.id == activeDeviceId) }
    }

    var activeDevice: Device? {
        devices.first { $0.isActive }
    }

    /// The session's own Connect id, which commands are sent from. A hidden device that never
    /// plays; see `thisMacDeviceId`.
    var ownDeviceId: String? {
        connection?.deviceId
    }

    /// The device that plays for this Mac: Spotify's Soloist (`SoloistEngine`), once it has
    /// started. The session's own device is hidden and plays nothing.
    var thisMacDeviceId: String? {
        SoloistEngine.shared.deviceId
    }

    /// Whether this Mac plays: its player is the active device.
    var isPlayingHere: Bool {
        activeDeviceId != nil && activeDeviceId == thisMacDeviceId
    }

    /// Adopts a snapshot. Each part is written only when it changed, so what
    /// observes one part does not hear about another.
    func apply(_ snapshot: PlayerSnapshot) {
        let connection = snapshot.connection.map(SpotifyConnection.init)
        if connection != self.connection {
            self.connection = connection
        }
        if snapshot.playback != playback {
            playback = snapshot.playback
        }
        if snapshot.queue != queue {
            if let pending = pendingQueueReorder {
                let now = ProcessInfo.processInfo.systemUptime
                let incomingSig = Self.queueSignature(snapshot.queue?.nextTracks)
                let sameCurrent = snapshot.queue?.currentTrack?.uri == pending.currentUri
                if now >= pending.expiresAt {
                    pendingQueueReorder = nil
                    commitQueueWithPartialGuard(snapshot.queue)
                } else if incomingSig == pending.expected {
                    pendingQueueReorder = nil
                    commitQueueWithPartialGuard(snapshot.queue)
                } else if incomingSig == pending.previous && sameCurrent {
                    // Ignore stale pre-reorder echo until Spotify commits `set_queue`.
                } else {
                    pendingQueueReorder = nil
                    commitQueueWithPartialGuard(snapshot.queue)
                }
            } else {
                commitQueueWithPartialGuard(snapshot.queue)
            }
        }
        let prevActiveId = activeDeviceId
        let prevActiveVol = activeDevice?.volumePercent.map { Double($0) / 100 }
        if snapshot.devices != reportedDevices {
            reportedDevices = snapshot.devices
        }
        if snapshot.isClusterPrivateSession != isClusterPrivateSession {
            isClusterPrivateSession = snapshot.isClusterPrivateSession
        }
        if snapshot.clusterRevision != clusterRevision {
            clusterRevision = snapshot.clusterRevision
            let reported = snapshot.activeDeviceId.isEmpty ? nil : snapshot.activeDeviceId
            lastReportedActiveDeviceId = reported
            if let pending = pendingActiveDevice {
                let now = ProcessInfo.processInfo.systemUptime
                if reported == pending.id || now >= pending.expiresAt {
                    pendingActiveDevice = nil
                    if reported != activeDeviceId {
                        activeDeviceId = reported
                    }
                }
            } else if reported != activeDeviceId {
                activeDeviceId = reported
            }
        }
        let nextActiveId = activeDeviceId
        let nextActiveVol = activeDevice?.volumePercent.map { Double($0) / 100 }
        if nextActiveId != prevActiveId || nextActiveVol != prevActiveVol {
            onActiveDeviceTransition?(prevActiveId, prevActiveVol, nextActiveId, nextActiveVol)
        }
    }

    /// Marks a device active ahead of the cluster, so a transfer shows at once.
    /// When `holdSeconds > 0`, stale cluster reports naming a different device
    /// are ignored for UI display until the target confirms or the hold expires.
    func setActiveDevice(_ deviceId: String?, holdSeconds: Double = 0) {
        let prevActiveId = activeDeviceId
        let prevActiveVol = activeDevice?.volumePercent.map { Double($0) / 100 }
        if holdSeconds > 0 {
            pendingActiveDevice = (id: deviceId, expiresAt: ProcessInfo.processInfo.systemUptime + holdSeconds)
        } else {
            pendingActiveDevice = nil
        }
        activeDeviceId = deviceId
        let nextActiveVol = activeDevice?.volumePercent.map { Double($0) / 100 }
        if deviceId != prevActiveId || nextActiveVol != prevActiveVol {
            onActiveDeviceTransition?(prevActiveId, prevActiveVol, deviceId, nextActiveVol)
        }
    }

    /// Optimistically replaces the displayed queue during drag-and-drop reorder;
    /// ignores stale pre-reorder cluster echoes briefly until Spotify confirms or times out.
    func setQueueOptimistically(_ next: QueueState, previous: QueueState? = nil, holdSeconds: Double = 2.5) {
        deferredPartialQueueTask?.cancel()
        deferredPartialQueueTask = nil
        deferredPartialQueue = nil
        if let previous {
            pendingQueueReorder = (
                expected: Self.queueSignature(next.nextTracks),
                previous: Self.queueSignature(previous.nextTracks),
                currentUri: next.currentTrack?.uri,
                expiresAt: ProcessInfo.processInfo.systemUptime + holdSeconds,
            )
        }
        queue = next
        queueEntries = Queue(next)
    }

    func clearPendingQueueReorder(revertingTo previous: QueueState? = nil) {
        deferredPartialQueueTask?.cancel()
        deferredPartialQueueTask = nil
        deferredPartialQueue = nil
        pendingQueueReorder = nil
        if let previous {
            queue = previous
            queueEntries = Queue(previous)
        }
    }

    private func commitQueueWithPartialGuard(_ incoming: QueueState?) {
        if let incoming, let current = queue, Self.isLikelyTransientPartialQueue(incoming: incoming, current: current) {
            deferredPartialQueue = incoming
            deferredPartialQueueTask?.cancel()
            deferredPartialQueueTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled, let self, let held = self.deferredPartialQueue else { return }
                self.deferredPartialQueue = nil
                self.deferredPartialQueueTask = nil
                self.queue = held
                self.queueEntries = Queue(held)
            }
            return
        }
        deferredPartialQueueTask?.cancel()
        deferredPartialQueueTask = nil
        deferredPartialQueue = nil
        queue = incoming
        queueEntries = Queue(incoming)
    }

    private static func isLikelyTransientPartialQueue(incoming: QueueState, current: QueueState) -> Bool {
        let currentTotal = current.previousTracks.count + (current.currentTrack != nil ? 1 : 0) + current.nextTracks.count
        let incomingTotal = incoming.previousTracks.count + (incoming.currentTrack != nil ? 1 : 0) + incoming.nextTracks.count
        guard incoming.previousTracks.isEmpty else { return false }
        let sameContext = (incoming.context != nil && incoming.context == current.context)
            || (incoming.contextName != nil && incoming.contextName == current.contextName)
        guard sameContext else { return false }
        // Transient empty `prev_tracks` burst while `next_tracks` stays full would yank rows up and back down.
        if current.previousTracks.count >= 3 {
            return true
        }
        return currentTotal >= 10 && incomingTotal <= 12 && incomingTotal * 3 < currentTotal
    }

    private static func queueSignature(_ items: [QueueItem]?) -> [String] {
        guard let items else { return [] }
        return items.map { "\($0.uri)|\($0.uid ?? "")|\($0.provider)" }
    }
}

// MARK: - Queue

/// A row of the queue: a track, by its id into the store's tables, which hold its name and
/// artwork, and where it comes from.
struct QueueEntry {
    let trackId: String
    let provider: TrackProvider
    /// The row's uid, where the cluster gives it one.
    let uid: String?
}

/// The player's queue as rows of track ids. See `PlayerModel.queueEntries`.
struct Queue {
    /// What played before the current track, in play order: the most recent last, from the
    /// cluster's `prev_tracks`.
    let previousTracks: [QueueEntry]
    let currentTrack: QueueEntry?
    let nextTracks: [QueueEntry]

    /// The rows of `state` that name a track. The cluster can carry episodes and ads, which
    /// this app has no row for. No state, before the first snapshot or after a logout, is an
    /// empty queue.
    init(_ state: QueueState?) {
        previousTracks = state?.previousTracks.compactMap(Self.entry(from:)) ?? []
        currentTrack = state?.currentTrack.flatMap(Self.entry(from:))
        nextTracks = state?.nextTracks.compactMap(Self.entry(from:)) ?? []
    }

    /// How many rows there are, the current one included.
    var length: Int {
        previousTracks.count + (currentTrack != nil ? 1 : 0) + nextTracks.count
    }

    /// The next tracks the store has metadata for, each with the row a click on it plays. A track
    /// whose metadata has not arrived has no row, so each keeps its index among `nextTracks`.
    func nextRows(in tracks: [String: Track]) -> [(entry: QueueEntry, track: Track, row: PlaybackViewModel.QueueRow)] {
        nextTracks.enumerated().compactMap { index, entry in
            tracks[entry.trackId].map { track in
                (entry, track, .next(index: index, trackUri: track.uri, uid: entry.uid))
            }
        }
    }

    /// Bounded variant that stops once `limit` resolved rows are gathered (avoids scanning long queues).
    func nextRows(in tracks: [String: Track], limit: Int) -> [(entry: QueueEntry, track: Track, row: PlaybackViewModel.QueueRow)] {
        guard limit > 0 else { return [] }
        var result: [(entry: QueueEntry, track: Track, row: PlaybackViewModel.QueueRow)] = []
        result.reserveCapacity(min(limit, nextTracks.count))
        for (index, entry) in nextTracks.enumerated() {
            if let track = tracks[entry.trackId] {
                result.append((entry, track, .next(index: index, trackUri: track.uri, uid: entry.uid)))
                if result.count >= limit { break }
            }
        }
        return result
    }

    /// Every row's track id, in play order, which is what a metadata fetch needs.
    var trackIds: [String] {
        (previousTracks + (currentTrack.map { [$0] } ?? []) + nextTracks).map(\.trackId)
    }

    private static func entry(from item: QueueItem) -> QueueEntry? {
        guard let trackId = SpotifyURI.trackId(from: item.uri) else { return nil }
        return QueueEntry(trackId: trackId, provider: TrackProvider(from: item.provider), uid: item.uid)
    }
}

extension SpotifyConnection {
    init(_ state: LibrespotConnectionState) {
        self.init(
            deviceId: state.deviceId,
            deviceName: state.deviceName,
            isConnected: state.sessionConnected,
            connectedSince: state.connectedSinceMs.map { Date(timeIntervalSince1970: Double($0) / 1000) },
            lastError: state.sessionConnected ? nil : state.lastError,
        )
    }
}

private extension Device {
    func marked(active: Bool) -> Device {
        guard active != isActive else { return self }
        return Device(
            id: id,
            name: name,
            type: type,
            isActive: active,
            isRestricted: isRestricted,
            volumePercent: volumePercent,
            disableVolume: disableVolume,
            isPrivateSession: isPrivateSession,
        )
    }
}
