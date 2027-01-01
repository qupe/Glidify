//
//  DeviceService.swift
//  Spotifly
//
//  Service for Spotify Connect device operations.
//

import Foundation
import OSLog

private let connectLogger = Logger(subsystem: "com.qupe.Glidify", category: "Connect")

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

    private func performTransfer(to device: Device, generation myGen: UInt64) async -> Bool {
        let previousActiveDeviceId = player.lastReportedActiveDeviceId ?? player.activeDeviceId
        let revisionBeforeTransfer = player.clusterRevision
        player.setActiveDevice(device.id, holdSeconds: 3.2)
        connectLogger.info("Transfer start type=\(device.type, privacy: .public) name=\(device.name, privacy: .private) rev=\(revisionBeforeTransfer, privacy: .public)")

        let accepted = await transfer(to: device.id)
        guard transferGeneration == myGen else { return accepted }

        if accepted {
            startBackgroundConfirmation(
                device: device,
                previousActiveDeviceId: previousActiveDeviceId,
                revisionBeforeTransfer: revisionBeforeTransfer,
                generation: myGen,
            )
            return true
        }

        // HTTP rejected outright — retry once right away before rolling back.
        debugLog("DeviceService", "Transfer to \(device.name) rejected by HTTP, retrying once")
        connectLogger.warning("Transfer HTTP rejected type=\(device.type, privacy: .public) name=\(device.name, privacy: .private); retrying once")
        try? await Task.sleep(for: .milliseconds(250))
        guard transferGeneration == myGen,
              player.devices.contains(where: { $0.id == device.id })
        else { return false }

        if player.clusterRevision > revisionBeforeTransfer && player.lastReportedActiveDeviceId == device.id {
            player.setActiveDevice(device.id)
            connectLogger.info("Transfer confirmed during retry wait type=\(device.type, privacy: .public)")
            return true
        }

        player.setActiveDevice(device.id, holdSeconds: 3.2)
        let retryAccepted = await transfer(to: device.id)
        guard transferGeneration == myGen else { return retryAccepted }

        if retryAccepted {
            startBackgroundConfirmation(
                device: device,
                previousActiveDeviceId: previousActiveDeviceId,
                revisionBeforeTransfer: revisionBeforeTransfer,
                generation: myGen,
            )
            return true
        }

        connectLogger.error("Transfer retry rejected type=\(device.type, privacy: .public) name=\(device.name, privacy: .private); restoring previous device")
        if player.clusterRevision == revisionBeforeTransfer, player.activeDeviceId == device.id {
            player.setActiveDevice(previousActiveDeviceId)
        } else if player.activeDeviceId == device.id {
            player.setActiveDevice(player.lastReportedActiveDeviceId ?? previousActiveDeviceId)
        }
        return false
    }

    private func startBackgroundConfirmation(
        device: Device,
        previousActiveDeviceId: String?,
        revisionBeforeTransfer: Int,
        generation myGen: UInt64,
    ) {
        confirmTask?.cancel()
        confirmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var lastKnownRealActiveId = previousActiveDeviceId
            let isSoloistTarget = (device.id == SoloistEngine.shared.readyDeviceId)
            // Allow enough time (~2.5s) for waking remote PCs/devices (incl. over VPN) and for
            // Soloist AUHAL initialization (~1.1-1.5s) before issuing a second wake-up POST.
            let outcome = await self.waitForClusterConfirmation(
                deviceId: device.id,
                afterRevision: revisionBeforeTransfer,
                timeoutSeconds: 2.5,
                generation: myGen,
                onClusterActiveId: { lastKnownRealActiveId = $0 },
            )
            switch outcome {
            case .confirmed:
                debugLog("DeviceService", "Transfer to \(device.name) confirmed by cluster")
                connectLogger.info("Transfer confirmed type=\(device.type, privacy: .public)")
                return
            case .superseded:
                return
            case .rejectedByCluster, .unconfirmed:
                guard self.transferGeneration == myGen,
                      self.player.devices.contains(where: { $0.id == device.id })
                else { return }
                // Avoid firing a duplicate transfer POST at Soloist while it already reports
                // active locally — Spotify rejects redundant transfers with 403 playback_error.
                if outcome == .unconfirmed, isSoloistTarget, SoloistEngine.shared.isActiveDevice {
                    connectLogger.info("Transfer awaiting cluster while Soloist is already active locally; skipping duplicate retry")
                    let graceOutcome = await self.waitForClusterConfirmation(
                        deviceId: device.id,
                        afterRevision: revisionBeforeTransfer,
                        timeoutSeconds: 2.5,
                        generation: myGen,
                        onClusterActiveId: { lastKnownRealActiveId = $0 },
                    )
                    if graceOutcome == .confirmed || graceOutcome == .superseded {
                        if graceOutcome == .confirmed {
                            connectLogger.info("Transfer confirmed during Soloist grace wait")
                        }
                        return
                    }
                    if graceOutcome == .unconfirmed, SoloistEngine.shared.isActiveDevice {
                        connectLogger.info("Keeping Soloist active locally despite silent cluster")
                        return
                    }
                }
                debugLog("DeviceService", "Transfer to \(device.name) unconfirmed after 2.5s, retrying silently")
                connectLogger.warning("Transfer unconfirmed after 2.5s type=\(device.type, privacy: .public) outcome=\(String(describing: outcome), privacy: .public); retrying silently")
                let revBeforeRetry = self.player.clusterRevision
                self.player.setActiveDevice(device.id, holdSeconds: 4.0)
                let retryOK = await self.transfer(to: device.id)
                guard self.transferGeneration == myGen else { return }
                if retryOK {
                    let retryOutcome = await self.waitForClusterConfirmation(
                        deviceId: device.id,
                        afterRevision: revBeforeRetry,
                        timeoutSeconds: 3.5,
                        generation: myGen,
                        onClusterActiveId: { lastKnownRealActiveId = $0 },
                    )
                    if retryOutcome == .confirmed || retryOutcome == .superseded {
                        if retryOutcome == .confirmed {
                            connectLogger.info("Transfer confirmed on retry type=\(device.type, privacy: .public)")
                        }
                        return
                    }
                }
                guard self.transferGeneration == myGen else { return }
                if isSoloistTarget, SoloistEngine.shared.isActiveDevice, self.player.clusterRevision == revisionBeforeTransfer {
                    connectLogger.warning("Keeping Soloist active after failed retry because Soloist reports is_active=true")
                    return
                }
                let restoreId = self.player.clusterRevision > revisionBeforeTransfer ? lastKnownRealActiveId : previousActiveDeviceId
                connectLogger.error("Transfer failed after retry type=\(device.type, privacy: .public); reverting active device")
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
        onClusterActiveId: (String?) -> Void,
    ) async -> ConfirmationResult {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastSeenRev = afterRevision
        var sawDifferentClusterActive = false
        while true {
            if transferGeneration != myGen {
                return .superseded
            }
            let curRev = player.clusterRevision
            if curRev > lastSeenRev {
                lastSeenRev = curRev
                let active = player.lastReportedActiveDeviceId ?? player.activeDeviceId
                if active == deviceId {
                    return .confirmed
                }
                // Keep holding the optimistic selection in PlayerModel until deadline rather than
                // bouncing back to the stale heartbeat device and forcing another write.
                sawDifferentClusterActive = true
                onClusterActiveId(active)
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let stepMs = max(1, min(60, Int((remaining * 1000).rounded(.up))))
            try? await Task.sleep(for: .milliseconds(stepMs))
        }
        if transferGeneration != myGen {
            return .superseded
        }
        if player.clusterRevision > afterRevision,
           (player.lastReportedActiveDeviceId ?? player.activeDeviceId) == deviceId
        {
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
            connectLogger.error("Transfer POST failed: \(error.localizedDescription, privacy: .public)")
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
