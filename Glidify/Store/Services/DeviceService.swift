//
//  DeviceService.swift
//  Spotifly
//
//  Service for Spotify Connect device operations.
//

import Foundation

/// Transfers playback between Connect devices.
///
/// **Devices are not loaded; they arrive.** The cluster pushes the device list over the
/// dealer socket, and `PlayerModel` holds it. A push alone is not enough to start with: the
/// dealer only carries *changes*, and this device's own registration is answered over HTTP
/// rather than pushed, so on a quiet account nothing arrived at all. `SpircController`
/// adopts the cluster that answers its PutState as well, and both reach the model the same
/// way.
@MainActor
@Observable
final class DeviceService {
    private let player: PlayerModel

    /// The transfer HTTP call currently in flight, if any. Only the POST itself is chained so
    /// the UI never waits seconds on cluster confirmation; retries run silently in `confirmTask`.
    private var transferTask: Task<Bool, Never>?
    private var confirmTask: Task<Void, Never>?
    /// Bumped on every new user tap so an in-flight background retry exits immediately.
    private var transferGeneration: UInt64 = 0

    init(player: PlayerModel = .shared) {
        self.player = player
    }

    // MARK: - Playback Transfer

    private enum ConfirmationResult {
        case confirmed
        case rejectedByCluster
        case unconfirmed
        case superseded
    }

    /// Transfers playback to `device` over connect-state and returns right after Spotify accepts
    /// the HTTP request (~0.3-0.5s) so popovers never stall. Confirmation and one automatic retry
    /// continue silently in the background in case a remote client drops the first request.
    func transferPlayback(to device: Device) async -> Bool {
        transferGeneration &+= 1
        let myGen = transferGeneration
        confirmTask?.cancel()
        confirmTask = nil
        let previous = transferTask
        let task = Task { @MainActor in
            _ = await previous?.value
            guard self.transferGeneration == myGen else { return false }
            return await self.performTransfer(to: device, generation: myGen)
        }
        transferTask = task
        defer {
            if transferTask == task {
                transferTask = nil
            }
        }
        return await task.value
    }

    private func logTransfer(_ line: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Glidify")
        let file = dir.appending(path: "transfer-timing.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("[\(stamp)] \(line)\n".utf8)
        if FileManager.default.fileExists(atPath: file.path),
           let handle = try? FileHandle(forWritingTo: file)
        {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: file)
        }
    }

    private func performTransfer(to device: Device, generation myGen: UInt64) async -> Bool {
        let start = Date()
        let previousActiveDeviceId = player.activeDeviceId
        let revisionBeforeTransfer = player.clusterRevision
        logTransfer("START gen=\(myGen) target=\(device.name)(\(device.id.prefix(6))) prev=\(previousActiveDeviceId?.prefix(6) ?? "nil") rev=\(revisionBeforeTransfer)")
        player.setActiveDevice(device.id)

        let accepted = await transfer(to: device.id)
        let postMs = Int(Date().timeIntervalSince(start) * 1000)
        logTransfer("POST1 gen=\(myGen) accepted=\(accepted) elapsed=\(postMs)ms rev=\(player.clusterRevision)")
        guard transferGeneration == myGen else { return accepted }

        if accepted {
            startBackgroundConfirmation(
                device: device,
                previousActiveDeviceId: previousActiveDeviceId,
                revisionBeforeTransfer: revisionBeforeTransfer,
                generation: myGen,
                startedAt: start,
            )
            return true
        }

        // HTTP rejected outright — retry once right away before rolling back.
        debugLog("DeviceService", "Transfer to \(device.name) rejected by HTTP, retrying once")
        try? await Task.sleep(for: .milliseconds(250))
        guard transferGeneration == myGen,
              player.devices.contains(where: { $0.id == device.id })
        else { return false }

        player.setActiveDevice(device.id)
        let retryAccepted = await transfer(to: device.id)
        let retryMs = Int(Date().timeIntervalSince(start) * 1000)
        logTransfer("POST_HTTP_RETRY gen=\(myGen) accepted=\(retryAccepted) elapsed=\(retryMs)ms rev=\(player.clusterRevision)")
        guard transferGeneration == myGen else { return retryAccepted }

        if retryAccepted {
            startBackgroundConfirmation(
                device: device,
                previousActiveDeviceId: previousActiveDeviceId,
                revisionBeforeTransfer: player.clusterRevision,
                generation: myGen,
                startedAt: start,
            )
            return true
        }

        if player.clusterRevision == revisionBeforeTransfer, player.activeDeviceId == device.id {
            player.setActiveDevice(previousActiveDeviceId)
        }
        return false
    }

    private func startBackgroundConfirmation(
        device: Device,
        previousActiveDeviceId: String?,
        revisionBeforeTransfer: Int,
        generation myGen: UInt64,
        startedAt: Date,
    ) {
        confirmTask?.cancel()
        confirmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var lastKnownRealActiveId = previousActiveDeviceId
            let outcome = await self.waitForClusterConfirmation(
                deviceId: device.id,
                afterRevision: revisionBeforeTransfer,
                timeoutSeconds: 2.0,
                generation: myGen,
                startedAt: startedAt,
                onClusterActiveId: { lastKnownRealActiveId = $0 },
            )
            let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
            self.logTransfer("CONFIRM1 gen=\(myGen) outcome=\(outcome) elapsed=\(ms)ms rev=\(self.player.clusterRevision)")
            switch outcome {
            case .confirmed:
                debugLog("DeviceService", "Transfer to \(device.name) confirmed by cluster")
                return
            case .superseded:
                return
            case .rejectedByCluster, .unconfirmed:
                guard self.transferGeneration == myGen,
                      self.player.devices.contains(where: { $0.id == device.id })
                else { return }
                debugLog("DeviceService", "Transfer to \(device.name) unconfirmed after 2.0s, retrying silently")
                let revBeforeRetry = self.player.clusterRevision
                self.player.setActiveDevice(device.id)
                let retryOK = await self.transfer(to: device.id)
                let rMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                self.logTransfer("POST2 gen=\(myGen) accepted=\(retryOK) elapsed=\(rMs)ms rev=\(self.player.clusterRevision)")
                guard self.transferGeneration == myGen else { return }
                if retryOK {
                    let retryOutcome = await self.waitForClusterConfirmation(
                        deviceId: device.id,
                        afterRevision: revBeforeRetry,
                        timeoutSeconds: 3.5,
                        generation: myGen,
                        startedAt: startedAt,
                        onClusterActiveId: { lastKnownRealActiveId = $0 },
                    )
                    let fMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                    self.logTransfer("CONFIRM2 gen=\(myGen) outcome=\(retryOutcome) elapsed=\(fMs)ms rev=\(self.player.clusterRevision)")
                    if retryOutcome == .confirmed || retryOutcome == .superseded {
                        return
                    }
                }
                guard self.transferGeneration == myGen else { return }
                let restoreId = self.player.clusterRevision > revisionBeforeTransfer ? lastKnownRealActiveId : previousActiveDeviceId
                if self.player.activeDeviceId == device.id {
                    self.player.setActiveDevice(restoreId)
                }
            }
        }
    }

    private func waitForClusterConfirmation(
        deviceId: String,
        afterRevision: Int,
        timeoutSeconds: Double,
        generation myGen: UInt64,
        startedAt: Date,
        onClusterActiveId: (String?) -> Void,
    ) async -> ConfirmationResult {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastSeenRev = afterRevision
        var sawDifferentClusterActive = false
        while Date() < deadline {
            if transferGeneration != myGen {
                return .superseded
            }
            let curRev = player.clusterRevision
            if curRev > lastSeenRev {
                lastSeenRev = curRev
                let active = player.activeDeviceId
                let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
                logTransfer("CLUSTER_PUSH gen=\(myGen) rev=\(curRev) active=\(active?.prefix(6) ?? "nil") target=\(deviceId.prefix(6)) elapsed=\(ms)ms")
                if active == deviceId {
                    return .confirmed
                }
                // Keep waiting until deadline rather than aborting and restarting the handshake
                // on a stale heartbeat that was already in flight before the remote device took over.
                sawDifferentClusterActive = true
                onClusterActiveId(active)
                player.setActiveDevice(deviceId)
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
        if transferGeneration != myGen {
            return .superseded
        }
        if player.activeDeviceId == deviceId && player.clusterRevision > afterRevision && !sawDifferentClusterActive {
            return .confirmed
        }
        return sawDifferentClusterActive ? .rejectedByCluster : .unconfirmed
    }

    /// Hands playback to a Connect device, Soloist included, from whichever device holds it.
    ///
    /// Goes over connect-state, beside every other Connect command this app sends. It used to
    /// go to `PUT /me/player` on `api.spotify.com` with the keymaster token, which cannot work:
    /// that grant uses the desktop client id, and Spotify answers it with 429 on every Web API
    /// endpoint.
    /// - Returns: `true` if the transfer was accepted.
    private func transfer(to deviceId: String) async -> Bool {
        // The session's own device, which the backend does not check; it derives the source
        // from the session.
        guard let from = player.ownDeviceId, !from.isEmpty, !deviceId.isEmpty else {
            debugLog("DeviceService", "Transfer skipped: no session to send it from yet")
            return false
        }

        do {
            try await SpclientAPI().transferPlayback(from: from, to: deviceId)
            return true
        } catch {
            debugLog("DeviceService", "Transfer to \(deviceId) failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Helpers

    /// What a device type is called, as the Connect list says it: "Computer", "Smartphone",
    /// "Speaker", and the cluster's own word for a type with no name here.
    func deviceTypeName(for type: String) -> String {
        switch type.lowercased() {
        case "computer": String(localized: "device_type.computer")
        case "smartphone": String(localized: "device_type.smartphone")
        case "tablet": String(localized: "device_type.tablet")
        case "speaker": String(localized: "device_type.speaker")
        case "tv": String(localized: "device_type.tv")
        case "avr": String(localized: "device_type.avr")
        case "stb": String(localized: "device_type.stb")
        case "automobile": String(localized: "device_type.automobile")
        default: type
        }
    }

    /// Get appropriate icon name for device type
    func deviceIcon(for type: String) -> String {
        switch type.lowercased() {
        case "computer":
            "desktopcomputer"
        case "smartphone":
            "iphone"
        case "speaker":
            "hifispeaker"
        case "tv":
            "tv"
        case "avr", "stb":
            "appletv"
        case "automobile":
            "car"
        default:
            "speaker.wave.2"
        }
    }
}
