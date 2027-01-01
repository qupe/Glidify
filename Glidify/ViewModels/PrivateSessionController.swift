//
//  PrivateSessionController.swift
//  Glidify
//
//  Toggles Spotify's real server-side account-wide Private Session via
//  `PUT clientsettings/api/v1/` (`private-session-duration = "21600"` / `"0"`),
//  reads live state (`private-session-remaining`) via `GET nebula/v1/configuration/attributes`
//  on connect and whenever Dealer pushes `ap://product-state-update`,
//  and pauses Discord Rich Presence while active.
//

import Foundation
import Observation

@MainActor
@Observable
final class PrivateSessionController {
    static let shared = PrivateSessionController()

    /// Matches official Spotify's 6-hour `incognito_mode_timeout`.
    static let sessionDuration: TimeInterval = 6 * 3600

    private static let enabledKey = "privateSession.enabled"
    private static let expiresAtKey = "privateSession.expiresAt"

    private(set) var isEnabled = false
    private(set) var expiresAt: Date?
    private(set) var remotePrivateDeviceName: String?
    private(set) var isUpdating = false
    private(set) var lastError: String?
    /// Rounded up minutes left, ticked once per minute only while enabled locally.
    private(set) var remainingMinutes: Int = 0

    @ObservationIgnored var onEffectiveStateChanged: (() -> Void)?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var minuteTickTask: Task<Void, Never>?
    @ObservationIgnored private var dealerObserverTask: Task<Void, Never>?
    @ObservationIgnored private var refreshDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var requestGeneration = 0

    var isEffectivelyActive: Bool {
        isEnabled || remotePrivateDeviceName != nil
    }

    var isMirroredFromRemote: Bool {
        !isEnabled && remotePrivateDeviceName != nil
    }

    var remainingFormatted: String? {
        guard isEnabled, remainingMinutes > 0 else { return nil }
        let hours = remainingMinutes / 60
        let mins = remainingMinutes % 60
        if hours > 0 && mins > 0 {
            return String(format: "%d:%02d", hours, mins)
        } else if hours > 0 {
            return "\(hours)h"
        } else {
            return "\(mins)m"
        }
    }

    private init() {
        restorePersistedState()
    }

    func start() {
        guard !GlidifyApp.hostsUnitTests else { return }
        restorePersistedState()
        if isEnabled {
            scheduleTimers()
            pushToConnect(true)
        }
        guard dealerObserverTask == nil else { return }
        dealerObserverTask = Task { @MainActor [weak self] in
            for await _ in LibrespotClient.shared.productStateUpdates {
                self?.scheduleServerRefresh()
            }
        }
    }

    private func scheduleServerRefresh() {
        refreshDebounceTask?.cancel()
        refreshDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await self?.refreshFromServer()
        }
    }

    func refreshFromServer() async {
        guard !GlidifyApp.hostsUnitTests, !isUpdating else { return }
        let gen = requestGeneration
        do {
            let remaining = try await SpclientAPI().privateSessionRemainingSeconds()
            guard requestGeneration == gen, !isUpdating else { return }
            applyServerRemaining(remaining)
        } catch {
            debugLog("PrivateSession", "Failed to read nebula attributes: \(error.localizedDescription)")
        }
    }

    private func applyServerRemaining(_ remainingSeconds: Int?) {
        let wasEffective = isEffectivelyActive
        let wasEnabled = isEnabled
        if let secs = remainingSeconds, secs > 0 {
            let expiry = Date().addingTimeInterval(TimeInterval(secs))
            isEnabled = true
            expiresAt = expiry
            remotePrivateDeviceName = nil
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
            UserDefaults.standard.set(expiry.timeIntervalSince1970, forKey: Self.expiresAtKey)
            updateRemainingMinutes()
            scheduleTimers()
            if !wasEnabled {
                pushToConnect(true)
            }
        } else {
            clearLocalState()
            remotePrivateDeviceName = nil
            if wasEnabled {
                pushToConnect(false)
            }
        }
        if wasEffective != isEffectivelyActive {
            onEffectiveStateChanged?()
        }
    }

    func setEnabled(_ enabled: Bool) {
        let wasEnabled = isEnabled
        let wasExpiresAt = expiresAt
        let wasRemote = remotePrivateDeviceName
        let wasEffective = isEffectivelyActive

        guard enabled != isEnabled || (!enabled && remotePrivateDeviceName != nil) else { return }

        lastError = nil
        requestGeneration += 1
        let gen = requestGeneration

        if enabled {
            let expiry = Date().addingTimeInterval(Self.sessionDuration)
            isEnabled = true
            expiresAt = expiry
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
            UserDefaults.standard.set(expiry.timeIntervalSince1970, forKey: Self.expiresAtKey)
            updateRemainingMinutes()
            scheduleTimers()
        } else {
            clearLocalState()
            remotePrivateDeviceName = nil
        }

        pushToConnect(enabled)
        if wasEffective != isEffectivelyActive {
            onEffectiveStateChanged?()
        }

        guard !GlidifyApp.hostsUnitTests else { return }
        isUpdating = true
        Task { @MainActor [weak self] in
            defer {
                if let self, self.requestGeneration == gen {
                    self.isUpdating = false
                }
            }
            do {
                try await SpclientAPI().setPrivateSession(
                    enabled,
                    durationSeconds: Int(Self.sessionDuration),
                )
            } catch {
                guard let self, self.requestGeneration == gen else { return }
                let effectiveBeforeRollback = self.isEffectivelyActive
                self.isEnabled = wasEnabled
                self.expiresAt = wasExpiresAt
                self.remotePrivateDeviceName = wasRemote
                if let wasExpiresAt, wasEnabled {
                    UserDefaults.standard.set(true, forKey: Self.enabledKey)
                    UserDefaults.standard.set(wasExpiresAt.timeIntervalSince1970, forKey: Self.expiresAtKey)
                    self.updateRemainingMinutes()
                    self.scheduleTimers()
                } else {
                    self.clearLocalState()
                }
                self.lastError = error.localizedDescription
                self.pushToConnect(wasEnabled)
                if effectiveBeforeRollback != self.isEffectivelyActive {
                    self.onEffectiveStateChanged?()
                }
            }
        }
    }

    func setRemotePrivateDevice(name: String?) {
        let normalized = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = (normalized?.isEmpty == false) ? normalized : nil
        guard resolved != remotePrivateDeviceName else { return }
        let wasEffective = isEffectivelyActive
        remotePrivateDeviceName = resolved
        if wasEffective != isEffectivelyActive {
            onEffectiveStateChanged?()
        }
    }

    private func restorePersistedState() {
        let defaults = UserDefaults.standard
        let savedEnabled = defaults.bool(forKey: Self.enabledKey)
        let savedExpiryTs = defaults.double(forKey: Self.expiresAtKey)
        guard savedEnabled, savedExpiryTs > 0 else {
            if savedEnabled {
                defaults.set(false, forKey: Self.enabledKey)
            }
            isEnabled = false
            expiresAt = nil
            remainingMinutes = 0
            return
        }

        let expiry = Date(timeIntervalSince1970: savedExpiryTs)
        if expiry <= Date() {
            clearLocalState()
        } else {
            isEnabled = true
            expiresAt = expiry
            updateRemainingMinutes()
        }
    }

    private func clearLocalState() {
        expiryTask?.cancel()
        expiryTask = nil
        minuteTickTask?.cancel()
        minuteTickTask = nil
        isEnabled = false
        expiresAt = nil
        remainingMinutes = 0
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        UserDefaults.standard.removeObject(forKey: Self.expiresAtKey)
    }

    private func updateRemainingMinutes() {
        guard let expiresAt else {
            remainingMinutes = 0
            return
        }
        let secs = expiresAt.timeIntervalSinceNow
        if secs <= 0 {
            remainingMinutes = 0
        } else {
            remainingMinutes = Int(ceil(secs / 60.0))
        }
    }

    private func scheduleTimers() {
        expiryTask?.cancel()
        minuteTickTask?.cancel()
        guard let expiresAt else { return }

        let delay = max(0, expiresAt.timeIntervalSinceNow)
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.isEnabled else { return }
            self.setEnabled(false)
        }

        minuteTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let target = self.expiresAt else { break }
                let remaining = target.timeIntervalSinceNow
                if remaining <= 0 { break }
                let secsIntoMinute = remaining.truncatingRemainder(dividingBy: 60.0)
                let wait = secsIntoMinute > 1.0 ? secsIntoMinute : 60.0
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { break }
                self.updateRemainingMinutes()
            }
        }
    }

    private func pushToConnect(_ enabled: Bool) {
        guard !GlidifyApp.hostsUnitTests else { return }
        Task {
            await LibrespotClient.shared.setPrivateSession(enabled)
        }
    }
}
