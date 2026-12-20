//
//  LastFMService.swift
//  Glidify
//
//  Official Last.fm AudioScrobbler 2.0 client.
//  Stores API key, API secret, and session key in KeychainManager, sends Now Playing
//  updates, and scrobbles after 50% of track length or 4 minutes (tracks >= 30s).
//

import AppKit
import CryptoKit
import Foundation

struct LastFMPlaybackSnapshot: Equatable, Sendable {
    let trackUri: String
    let title: String
    let artist: String
    let album: String?
    let durationSeconds: Double
    let positionSeconds: Double
    let isPlaying: Bool
}

@MainActor
@Observable
final class LastFMService {
    static let shared = LastFMService()

    private static let enabledKey = "lastfm.enabled"
    private static let apiEndpoint = URL(string: "https://ws.audioscrobbler.com/2.0/")!
    private static let maxQueuedScrobbles = 50

    private struct TrackSession {
        let trackUri: String
        let title: String
        let artist: String
        let album: String?
        let durationSeconds: Double
        let startedAtEpoch: Int
        var accumulatedPlaySeconds: Double = 0
        var lastTickTime: Date?
        var lastReportedPosition: Double = 0
        var didSendNowPlaying = false
        var didScrobble = false
    }

    private struct PendingScrobble: Sendable {
        let artist: String
        let track: String
        let album: String?
        let durationSeconds: Int
        let timestamp: Int
    }

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                syncTimerState()
                if let snap = latestSnapshot, snap.isPlaying {
                    handlePlayback(snap)
                }
            } else {
                stopTimer()
            }
        }
    }

    private(set) var hasCredentials = false
    private(set) var username: String?
    private(set) var isAuthorizing = false
    private(set) var hasPendingBrowserToken = false
    private(set) var sessionScrobbleCount = 0
    private(set) var lastError: String?

    var isSignedIn: Bool {
        username != nil
    }

    private var credentials: KeychainManager.LastFMCredentials?
    private var session: KeychainManager.LastFMSession?
    private var pendingAuthToken: String?
    private var currentTrack: TrackSession?
    private var latestSnapshot: LastFMPlaybackSnapshot?
    private var pendingQueue: [PendingScrobble] = []
    private var isFlushingQueue = false
    private var tickTimer: Timer?

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        reloadCredentialsFromKeychain()
    }

    func reloadCredentialsFromKeychain() {
        credentials = KeychainManager.loadLastFMCredentials()
        session = KeychainManager.loadLastFMSession()
        hasCredentials = (credentials != nil)
        username = session?.username
        syncTimerState()
    }

    func saveCredentials(apiKey: String, apiSecret: String) throws {
        let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        try KeychainManager.saveLastFMCredentials(apiKey: k, apiSecret: s)
        credentials = KeychainManager.LastFMCredentials(apiKey: k, apiSecret: s)
        hasCredentials = true
        lastError = nil
    }

    func signOut() {
        KeychainManager.clearLastFMSession()
        session = nil
        username = nil
        pendingAuthToken = nil
        hasPendingBrowserToken = false
        isAuthorizing = false
        lastError = nil
        stopTimer()
    }

    func removeAllCredentials() {
        signOut()
        KeychainManager.clearLastFMCredentials()
        credentials = nil
        hasCredentials = false
        pendingQueue.removeAll()
    }

    // MARK: - Auth Flow (Official Last.fm Desktop Token -> Browser -> Session)

    func beginAuthorization() async {
        guard let creds = credentials else {
            lastError = String(localized: "lastfm.error.missing_credentials")
            return
        }
        isAuthorizing = true
        lastError = nil
        defer { isAuthorizing = false }

        do {
            let json = try await sendRequest(
                params: [
                    "method": "auth.getToken",
                    "api_key": creds.apiKey,
                ],
                secret: nil,
                httpMethod: "GET",
            )
            guard let token = json["token"] as? String, !token.isEmpty else {
                lastError = Self.extractAPIError(json) ?? String(localized: "lastfm.error.token")
                return
            }
            pendingAuthToken = token
            hasPendingBrowserToken = true
            var comps = URLComponents(string: "https://www.last.fm/api/auth/")!
            comps.queryItems = [
                URLQueryItem(name: "api_key", value: creds.apiKey),
                URLQueryItem(name: "token", value: token),
            ]
            if let authURL = comps.url {
                NSWorkspace.shared.open(authURL)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func finishAuthorization() async {
        guard let creds = credentials, let token = pendingAuthToken, !token.isEmpty else {
            lastError = String(localized: "lastfm.error.no_pending_token")
            return
        }
        isAuthorizing = true
        lastError = nil
        defer { isAuthorizing = false }

        do {
            let json = try await sendRequest(
                params: [
                    "method": "auth.getSession",
                    "api_key": creds.apiKey,
                    "token": token,
                ],
                secret: creds.apiSecret,
                httpMethod: "POST",
            )
            guard let sessionDict = json["session"] as? [String: Any],
                  let key = sessionDict["key"] as? String, !key.isEmpty,
                  let name = sessionDict["name"] as? String, !name.isEmpty
            else {
                lastError = Self.extractAPIError(json) ?? String(localized: "lastfm.error.session")
                return
            }
            try KeychainManager.saveLastFMSession(sessionKey: key, username: name)
            session = KeychainManager.LastFMSession(sessionKey: key, username: name)
            username = name
            pendingAuthToken = nil
            hasPendingBrowserToken = false
            syncTimerState()
            if let snap = latestSnapshot, snap.isPlaying {
                handlePlayback(snap)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func cancelAuthorization() {
        pendingAuthToken = nil
        hasPendingBrowserToken = false
        isAuthorizing = false
    }

    // MARK: - Playback Tracking & Scrobble Thresholds

    func handlePlayback(_ snapshot: LastFMPlaybackSnapshot?) {
        let now = Date()
        advanceCurrentTrack(to: now)
        latestSnapshot = snapshot

        guard isEnabled, !GlidifyApp.hostsUnitTests, session != nil, credentials != nil else {
            stopTimer()
            return
        }

        guard let snapshot else {
            currentTrack = nil
            stopTimer()
            return
        }

        let isNewTrack = currentTrack?.trackUri != snapshot.trackUri
        let isLoopRestart: Bool = if let cur = currentTrack, cur.trackUri == snapshot.trackUri {
            cur.didScrobble && cur.lastReportedPosition > max(15.0, cur.durationSeconds * 0.3) && snapshot.positionSeconds < 5.0
        } else {
            false
        }

        if isNewTrack || isLoopRestart {
            currentTrack = TrackSession(
                trackUri: snapshot.trackUri,
                title: snapshot.title,
                artist: snapshot.artist,
                album: snapshot.album,
                durationSeconds: snapshot.durationSeconds,
                startedAtEpoch: Int(now.timeIntervalSince1970),
                lastTickTime: snapshot.isPlaying ? now : nil,
                lastReportedPosition: snapshot.positionSeconds,
            )
        } else if var cur = currentTrack {
            cur.lastTickTime = snapshot.isPlaying ? now : nil
            cur.lastReportedPosition = snapshot.positionSeconds
            currentTrack = cur
        }

        if snapshot.isPlaying, var cur = currentTrack, !cur.didSendNowPlaying,
           !cur.title.isEmpty, !cur.artist.isEmpty
        {
            cur.didSendNowPlaying = true
            currentTrack = cur
            Task { await sendNowPlaying(cur) }
        }

        evaluateScrobbleIfReady()
        syncTimerState()
    }

    private func syncTimerState() {
        let shouldTick = isEnabled
            && !GlidifyApp.hostsUnitTests
            && session != nil
            && credentials != nil
            && (latestSnapshot?.isPlaying == true)
            && currentTrack != nil
        if shouldTick {
            guard tickTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.onSecondTick()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            tickTimer = timer
        } else {
            stopTimer()
        }
    }

    private func stopTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func onSecondTick() {
        guard isEnabled, session != nil, credentials != nil, latestSnapshot?.isPlaying == true else {
            stopTimer()
            return
        }
        advanceCurrentTrack(to: Date())
        evaluateScrobbleIfReady()
    }

    private func advanceCurrentTrack(to now: Date) {
        guard var cur = currentTrack, let prev = cur.lastTickTime else { return }
        let delta = max(0, min(5.0, now.timeIntervalSince(prev)))
        cur.accumulatedPlaySeconds += delta
        cur.lastTickTime = now
        currentTrack = cur
    }

    private func evaluateScrobbleIfReady() {
        guard var cur = currentTrack, !cur.didScrobble else { return }
        guard !cur.title.isEmpty, !cur.artist.isEmpty else { return }
        // Official Last.fm rules: track must be at least 30s long; scrobble at 50% or 4 minutes.
        guard cur.durationSeconds >= 30.0 else { return }
        let threshold = min(cur.durationSeconds * 0.5, 240.0)
        guard cur.accumulatedPlaySeconds >= threshold else { return }

        cur.didScrobble = true
        currentTrack = cur

        let item = PendingScrobble(
            artist: cur.artist,
            track: cur.title,
            album: cur.album,
            durationSeconds: Int(cur.durationSeconds.rounded()),
            timestamp: cur.startedAtEpoch,
        )
        enqueueAndFlush(item)
    }

    private func sendNowPlaying(_ cur: TrackSession) async {
        guard let creds = credentials, let sess = session else { return }
        var params: [String: String] = [
            "method": "track.updateNowPlaying",
            "api_key": creds.apiKey,
            "sk": sess.sessionKey,
            "artist": cur.artist,
            "track": cur.title,
        ]
        if let album = cur.album, !album.isEmpty {
            params["album"] = album
        }
        if cur.durationSeconds >= 1 {
            params["duration"] = String(Int(cur.durationSeconds.rounded()))
        }
        do {
            let json = try await sendRequest(params: params, secret: creds.apiSecret, httpMethod: "POST")
            if let err = Self.extractAPIError(json) {
                lastError = err
            } else {
                lastError = nil
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func enqueueAndFlush(_ scrobble: PendingScrobble) {
        pendingQueue.append(scrobble)
        if pendingQueue.count > Self.maxQueuedScrobbles {
            pendingQueue.removeFirst(pendingQueue.count - Self.maxQueuedScrobbles)
        }
        Task { await flushPendingQueue() }
    }

    private func flushPendingQueue() async {
        guard !isFlushingQueue, let creds = credentials, let sess = session, !pendingQueue.isEmpty else { return }
        isFlushingQueue = true
        defer { isFlushingQueue = false }

        while !pendingQueue.isEmpty {
            let item = pendingQueue[0]
            var params: [String: String] = [
                "method": "track.scrobble",
                "api_key": creds.apiKey,
                "sk": sess.sessionKey,
                "artist": item.artist,
                "track": item.track,
                "timestamp": String(item.timestamp),
            ]
            if let album = item.album, !album.isEmpty {
                params["album"] = album
            }
            if item.durationSeconds >= 1 {
                params["duration"] = String(item.durationSeconds)
            }
            do {
                let json = try await sendRequest(params: params, secret: creds.apiSecret, httpMethod: "POST")
                if let err = Self.extractAPIError(json) {
                    lastError = err
                    // Permanent auth/session errors stay visible; break to avoid hammering.
                    break
                }
                pendingQueue.removeFirst()
                sessionScrobbleCount += 1
                lastError = nil
            } catch {
                lastError = error.localizedDescription
                break
            }
        }
    }

    // MARK: - Signed AudioScrobbler 2.0 HTTP Client

    private func sendRequest(
        params: [String: String],
        secret: String?,
        httpMethod: String,
    ) async throws -> [String: Any] {
        var allParams = params
        if let secret {
            allParams["api_sig"] = Self.sign(params: allParams, secret: secret)
        }
        allParams["format"] = "json"

        let encoded = allParams
            .sorted { $0.key < $1.key }
            .map { "\(Self.formEncode($0.key))=\(Self.formEncode($0.value))" }
            .joined(separator: "&")

        var request: URLRequest
        if httpMethod == "GET" {
            var comps = URLComponents(url: Self.apiEndpoint, resolvingAgainstBaseURL: false)!
            comps.percentEncodedQuery = encoded
            request = URLRequest(url: comps.url!)
            request.httpMethod = "GET"
        } else {
            request = URLRequest(url: Self.apiEndpoint)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(encoded.utf8)
        }
        request.timeoutInterval = 15

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private static func sign(params: [String: String], secret: String) -> String {
        let base = params
            .filter { $0.key != "format" && $0.key != "callback" }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)\($0.value)" }
            .joined() + secret
        let digest = Insecure.MD5.hash(data: Data(base.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func extractAPIError(_ json: [String: Any]) -> String? {
        guard let message = json["message"] as? String, json["error"] != nil else { return nil }
        return message
    }
}
