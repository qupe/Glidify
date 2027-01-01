//
//  JamService.swift
//  Glidify
//
//  Owns Spotify Jam / Social Connect state for the signed-in account:
//  hydrates via `GET /social-connect/v3/sessions/current`, listens to Dealer
//  `social-connect/v2/session_update` pushes with timestamp deduplication,
//  resyncs after reconnects, and drives invite parsing / join / host controls.
//

import AppKit
import Foundation
import OSLog

private let jamServiceLog = Logger(subsystem: "com.qupe.Glidify", category: "JamService")

struct PendingJamInvite: Equatable {
    var rawInput: String
    var token: String?
    var preview: JamSessionPreview?
    var isLoadingPreview: Bool = false
    var errorMessage: String?
    var needsLeaveConfirmation: Bool = false
}

@MainActor
@Observable
final class JamService {
    private(set) var currentSession: JamSession?
    private(set) var isLoading = false
    private(set) var isMutating = false
    private(set) var lastError: String?
    private(set) var noticeMessage: String?
    private(set) var activeShortShareURL: String?
    private(set) var activeShortQRURL: String?
    var pendingInvite: PendingJamInvite?
    var isJoinSheetPresented = false
    var isQRSheetPresented = false

    private let api: SocialConnectAPI
    private let events: AsyncStream<LibrespotClient.SocialSessionEvent>?
    private var eventTask: Task<Void, Never>?
    private var actionGeneration: UInt64 = 0
    private var queueModeGeneration: UInt64 = 0
    private var queueModeTask: Task<Void, Never>?
    private var noticeGeneration: UInt64 = 0
    private var noticeDismissTask: Task<Void, Never>?
    private var shortLinkCache: [String: String] = [:]
    private var shortQRLinkCache: [String: String] = [:]
    private var shortLinkTask: Task<Void, Never>?
    private var active = false

    static let noticeAutoDismissDuration: Duration = .seconds(4)

    var isInJam: Bool {
        currentSession != nil
    }

    var memberCount: Int {
        currentSession?.members.count ?? 0
    }

    init(
        api: SocialConnectAPI = SocialConnectAPI(),
        events: AsyncStream<LibrespotClient.SocialSessionEvent>? = LibrespotClient.shared.socialSessionEvents,
    ) {
        self.api = api
        self.events = events
    }

    // MARK: - Lifecycle

    func activate() {
        guard !active else { return }
        active = true
        if let events {
            eventTask = Task { @MainActor [weak self] in
                for await event in events {
                    guard let self, !Task.isCancelled else { break }
                    self.handle(event)
                }
            }
        }
        Task { @MainActor [weak self] in
            await self?.refreshCurrentSession()
        }
    }

    func deactivate() {
        active = false
        eventTask?.cancel()
        eventTask = nil
        queueModeTask?.cancel()
        queueModeTask = nil
        queueModeGeneration &+= 1
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        noticeGeneration &+= 1
        shortLinkTask?.cancel()
        shortLinkTask = nil
        shortLinkCache.removeAll()
        shortQRLinkCache.removeAll()
        activeShortShareURL = nil
        activeShortQRURL = nil
        actionGeneration &+= 1
        currentSession = nil
        pendingInvite = nil
        isJoinSheetPresented = false
        isQRSheetPresented = false
        isLoading = false
        isMutating = false
        lastError = nil
        noticeMessage = nil
    }

    func clearError() {
        lastError = nil
    }

    func clearNotice() {
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        noticeGeneration &+= 1
        noticeMessage = nil
    }

    private func showNotice(_ message: String, autoDismissAfter duration: Duration = noticeAutoDismissDuration) {
        noticeDismissTask?.cancel()
        noticeGeneration &+= 1
        let gen = noticeGeneration
        noticeMessage = message
        noticeDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.noticeGeneration == gen else { return }
            self.noticeDismissTask = nil
            self.noticeMessage = nil
        }
    }

    // MARK: - Dealer Stream

    private func handle(_ event: LibrespotClient.SocialSessionEvent) {
        switch event {
        case .connected:
            Task { @MainActor [weak self] in
                await self?.refreshCurrentSession()
            }
        case let .update(data):
            applyDealerUpdate(data)
        }
    }

    private func applyDealerUpdate(_ data: Data) {
        guard let update = JamSessionUpdate.decodeJSON(from: data) else {
            jamServiceLog.warning("Could not decode Dealer session_update (len=\(data.count, privacy: .public))")
            return
        }
        jamServiceLog.info("Dealer session_update reason=\(String(describing: update.reason), privacy: .public) hasSession=\(update.session != nil, privacy: .public)")

        if update.reason.endsLocalMembership {
            setCurrentSession(nil)
            switch update.reason {
            case .youWereKicked:
                showNotice(String(localized: "jam.notice.kicked"))
            case .sessionDeleted:
                showNotice(String(localized: "jam.notice.ended"))
            case .youLeft:
                break
            default:
                break
            }
            return
        }

        if let incoming = update.session {
            adopt(incoming)
        } else {
            Task { @MainActor [weak self] in
                await self?.refreshCurrentSession()
            }
        }
    }

    private func adopt(_ incoming: JamSession) {
        guard incoming.active, !incoming.sessionId.isEmpty else {
            setCurrentSession(nil)
            return
        }
        // Ignore stale updates for the same session so the member list never jumps backwards.
        if let cur = currentSession,
           cur.sessionId == incoming.sessionId,
           incoming.timestamp > 0,
           cur.timestamp > 0,
           incoming.timestamp < cur.timestamp
        {
            jamServiceLog.debug("Ignored stale Jam update (ts \(incoming.timestamp, privacy: .public) < \(cur.timestamp, privacy: .public))")
            return
        }
        setCurrentSession(incoming)
        lastError = nil
    }

    private func setCurrentSession(_ next: JamSession?) {
        let oldToken = currentSession?.joinSessionToken ?? ""
        currentSession = next
        let newToken = next?.joinSessionToken ?? ""
        if newToken.isEmpty {
            shortLinkTask?.cancel()
            shortLinkTask = nil
            activeShortShareURL = nil
            activeShortQRURL = nil
        } else if newToken != oldToken {
            activeShortShareURL = shortLinkCache[newToken]
            activeShortQRURL = shortQRLinkCache[newToken]
            prefetchShortInviteLinks(for: newToken)
        }
    }

    // MARK: - Session Queries

    func refreshCurrentSession() async {
        actionGeneration &+= 1
        let gen = actionGeneration
        isLoading = true
        defer {
            if actionGeneration == gen {
                isLoading = false
            }
        }
        do {
            let localId = SoloistEngine.shared.readyDeviceId
            let fetched = try await api.currentSession(localDeviceId: localId)
            guard actionGeneration == gen else { return }
            setCurrentSession(fetched)
            jamServiceLog.info("Refreshed current Jam: active=\(fetched != nil, privacy: .public) members=\(fetched?.members.count ?? 0, privacy: .public)")
        } catch {
            guard actionGeneration == gen else { return }
            jamServiceLog.warning("Refresh current Jam failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Invites & Preview

    func presentJoinSheet(prefill raw: String = "") {
        lastError = nil
        clearNotice()
        if pendingInvite == nil || !raw.isEmpty {
            pendingInvite = PendingJamInvite(rawInput: raw)
        }
        isJoinSheetPresented = true
        if !raw.isEmpty {
            Task { @MainActor [weak self] in
                await self?.inspectInvite(from: raw)
            }
        }
    }

    func dismissJoinSheet() {
        isJoinSheetPresented = false
        pendingInvite = nil
    }

    func openInvite(from raw: String, presentSheet: Bool = true) async {
        if presentSheet {
            isJoinSheetPresented = true
        }
        await inspectInvite(from: raw)
    }

    func inspectInvite(from raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            pendingInvite = PendingJamInvite(rawInput: "")
            return
        }
        actionGeneration &+= 1
        let gen = actionGeneration
        pendingInvite = PendingJamInvite(rawInput: trimmed, isLoadingPreview: true)

        let token: String
        do {
            token = try await JamLinkParser.resolveToken(from: trimmed)
        } catch {
            guard actionGeneration == gen else { return }
            pendingInvite = PendingJamInvite(
                rawInput: trimmed,
                errorMessage: error.localizedDescription,
            )
            return
        }
        guard actionGeneration == gen else { return }

        if let cur = currentSession, cur.joinSessionToken == token {
            pendingInvite = PendingJamInvite(
                rawInput: trimmed,
                token: token,
                errorMessage: String(localized: "jam.error.already_in_jam"),
            )
            return
        }

        do {
            let preview = try await api.sessionInfo(joinToken: token)
            guard actionGeneration == gen else { return }
            let needsLeave = currentSession != nil && currentSession?.sessionId != preview.sessionId
            pendingInvite = PendingJamInvite(
                rawInput: trimmed,
                token: token,
                preview: preview,
                needsLeaveConfirmation: needsLeave,
            )
        } catch SocialConnectError.sessionNotFound {
            guard actionGeneration == gen else { return }
            // Official Web Player also calls `sessions/current` when `info/<token>` returns 404
            // (for example, if the caller already owns that session or the link rotated).
            let localId = SoloistEngine.shared.readyDeviceId
            if let existing = try? await api.currentSession(localDeviceId: localId) {
                setCurrentSession(existing)
            }
            guard actionGeneration == gen else { return }
            pendingInvite = PendingJamInvite(
                rawInput: trimmed,
                token: token,
                errorMessage: currentSession != nil
                    ? String(localized: "jam.error.info_not_found_in_jam")
                    : String(localized: "jam.error.not_found"),
                needsLeaveConfirmation: currentSession != nil,
            )
        } catch {
            guard actionGeneration == gen else { return }
            pendingInvite = PendingJamInvite(
                rawInput: trimmed,
                token: token,
                errorMessage: error.localizedDescription,
            )
        }
    }

    // MARK: - Actions

    func startJam() async {
        guard !isMutating else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        isMutating = true
        lastError = nil
        clearNotice()
        defer {
            if actionGeneration == gen {
                isMutating = false
            }
        }

        do {
            let localId = await resolveSoloistDeviceIdIfAvailable()
            let session = try await api.createSession(localDeviceId: localId)
            guard actionGeneration == gen else { return }
            adopt(session)
            showNotice(String(localized: "jam.notice.started"))
        } catch {
            guard actionGeneration == gen else { return }
            lastError = error.localizedDescription
            jamServiceLog.error("Start Jam failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func joinPendingInvite(listening: Bool, replaceCurrent: Bool = false) async {
        guard !isMutating, let token = pendingInvite?.token else { return }
        if currentSession != nil, !replaceCurrent {
            pendingInvite?.needsLeaveConfirmation = true
            return
        }
        actionGeneration &+= 1
        let gen = actionGeneration
        isMutating = true
        lastError = nil
        clearNotice()
        defer {
            if actionGeneration == gen {
                isMutating = false
            }
        }

        do {
            if let existing = currentSession, replaceCurrent {
                try? await api.leaveSession(sessionId: existing.sessionId)
            }
            let localId: String? = listening ? await resolveSoloistDeviceIdIfAvailable() : nil
            let session = try await api.joinSession(joinToken: token, localDeviceId: localId, listening: listening)
            guard actionGeneration == gen else { return }
            let me = session.members.first(where: \.isCurrentUser)
            jamServiceLog.info("Joined Jam mode=\(String(describing: session.initialSessionType), privacy: .public) listening=\(session.isListening, privacy: .public) controlling=\(session.isControlling, privacy: .public) meListenMode=\(me?.listenMode ?? false, privacy: .public) meCtrl=\(String(describing: me?.playbackControl), privacy: .public) hostIsLocal=\(localId != nil && session.hostActiveDeviceId == localId, privacy: .public)")
            adopt(session)
            pendingInvite = nil
            isJoinSheetPresented = false
            showNotice(String(localized: "jam.notice.joined"))
        } catch {
            guard actionGeneration == gen else { return }
            pendingInvite?.errorMessage = error.localizedDescription
            lastError = error.localizedDescription
            jamServiceLog.error("Join Jam failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func leaveJam() async {
        guard !isMutating, let session = currentSession else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        isMutating = true
        lastError = nil
        defer {
            if actionGeneration == gen {
                isMutating = false
            }
        }
        do {
            try await api.leaveSession(sessionId: session.sessionId)
            guard actionGeneration == gen else { return }
            setCurrentSession(nil)
            showNotice(String(localized: "jam.notice.left"))
        } catch {
            guard actionGeneration == gen else { return }
            lastError = error.localizedDescription
        }
    }

    func endJam() async {
        guard !isMutating, let session = currentSession else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        isMutating = true
        lastError = nil
        defer {
            if actionGeneration == gen {
                isMutating = false
            }
        }
        do {
            try await api.deleteSession(sessionId: session.sessionId)
            guard actionGeneration == gen else { return }
            setCurrentSession(nil)
            isQRSheetPresented = false
            showNotice(String(localized: "jam.notice.ended"))
        } catch {
            guard actionGeneration == gen else { return }
            lastError = error.localizedDescription
        }
    }

    func kickMember(_ member: JamSessionMember) async {
        guard !isMutating, let session = currentSession, session.canRemoveParticipants else { return }
        isMutating = true
        lastError = nil
        defer { isMutating = false }
        do {
            try await api.kickMember(sessionId: session.sessionId, memberId: member.id)
            await refreshCurrentSession()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func setQueueOnlyMode(_ enabled: Bool) {
        guard let session = currentSession, session.canManageParticipantSettings else { return }
        let previous = session.queueOnlyMode
        guard previous != enabled else { return }

        // Flip immediately so the switch glides without stalling on the HTTP round-trip;
        // roll back cleanly if Spotify rejects the write.
        queueModeGeneration &+= 1
        let myGen = queueModeGeneration
        queueModeTask?.cancel()
        currentSession?.queueOnlyMode = enabled
        lastError = nil

        let sessionId = session.sessionId
        let api = self.api
        queueModeTask = Task { @MainActor [weak self] in
            do {
                try await api.setQueueOnlyMode(sessionId: sessionId, enabled: enabled)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.queueModeGeneration == myGen else { return }
                self.currentSession?.queueOnlyMode = previous
                self.lastError = error.localizedDescription
            }
        }
    }

    func copyInviteLink() {
        guard let session = currentSession, let fallback = session.shareURLString else { return }
        let token = session.joinSessionToken
        if let cached = shortLinkCache[token] {
            writePasteboardAndNotify(cached)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let url = await self.resolveShortShareURL(forToken: token, forQR: false) ?? fallback
            self.writePasteboardAndNotify(url)
        }
    }

    func resolveShortShareURL(forQR: Bool) async -> String? {
        guard let session = currentSession, !session.joinSessionToken.isEmpty else { return nil }
        return await resolveShortShareURL(forToken: session.joinSessionToken, forQR: forQR) ?? session.shareURLString
    }

    private func prefetchShortInviteLinks(for token: String) {
        guard shortLinkCache[token] == nil || shortQRLinkCache[token] == nil else { return }
        shortLinkTask?.cancel()
        shortLinkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let shareURL = self.resolveShortShareURL(forToken: token, forQR: false)
            async let qrURL = self.resolveShortShareURL(forToken: token, forQR: true)
            _ = await (shareURL, qrURL)
        }
    }

    private func resolveShortShareURL(forToken token: String, forQR: Bool) async -> String? {
        if forQR, let hit = shortQRLinkCache[token] { return hit }
        if !forQR, let hit = shortLinkCache[token] { return hit }
        do {
            let short = try await api.generateShortInviteURL(joinToken: token, forQR: forQR)
            if forQR {
                shortQRLinkCache[token] = short
                if currentSession?.joinSessionToken == token {
                    activeShortQRURL = short
                }
            } else {
                shortLinkCache[token] = short
                if currentSession?.joinSessionToken == token {
                    activeShortShareURL = short
                }
            }
            return short
        } catch {
            jamServiceLog.warning("Short Jam link generation failed (qr=\(forQR, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func writePasteboardAndNotify(_ urlString: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(urlString, forType: .string)
        showNotice(String(localized: "jam.notice.link_copied"))
    }

    // MARK: - Helpers

    private func resolveSoloistDeviceIdIfAvailable() async -> String? {
        if let ready = SoloistEngine.shared.readyDeviceId {
            return ready
        }
        guard SoloistEngine.isSetUp else { return nil }
        return await SoloistEngine.shared.waitUntilReady(timeoutSeconds: 8.0)
    }
}
