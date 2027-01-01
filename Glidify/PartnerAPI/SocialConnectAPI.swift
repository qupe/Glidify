//
//  SocialConnectAPI.swift
//  Glidify
//
//  Thin HTTP client over `SpotifyCredentials` for Spotify Social Connect / Jam
//  (`spclient.wg.spotify.com/social-connect/v2|v3/...`).
//

import Foundation
import OSLog

private nonisolated let jamLog = Logger(subsystem: "com.qupe.Glidify", category: "Jam")

nonisolated enum SocialConnectError: Error, LocalizedError, Equatable {
    case sessionNotFound
    case forbidden(String)
    case unsupportedOnServer(Int, String)
    case endpointUnavailable(String, Int)
    case requestFailed(Int, String)
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .sessionNotFound:
            String(localized: "jam.error.not_found")
        case let .forbidden(detail):
            detail.isEmpty
                ? String(localized: "jam.error.forbidden")
                : "\(String(localized: "jam.error.forbidden")) (\(detail))"
        case let .endpointUnavailable(action, status):
            "\(String(localized: "jam.error.endpoint_unavailable")) (\(action), HTTP \(status))"
        case let .unsupportedOnServer(status, detail):
            detail.isEmpty
                ? "Spotify Social Connect returned HTTP \(status)"
                : "Spotify Social Connect returned HTTP \(status): \(detail)"
        case let .requestFailed(status, detail):
            detail.isEmpty
                ? "Spotify Jam request failed (HTTP \(status))"
                : "Spotify Jam request failed (HTTP \(status)): \(detail)"
        case .malformedResponse:
            String(localized: "jam.error.malformed")
        }
    }
}

nonisolated struct SocialConnectAPI: Sendable {
    static let baseURL = URL(string: "https://spclient.wg.spotify.com")!

    private let credentials: SpotifyCredentials

    init(credentials: SpotifyCredentials = .live) {
        self.credentials = credentials
    }

    // MARK: - Reads

    /// Fetches the account's active Jam session via `GET /social-connect/v3/sessions/current`
    /// (verified HTTP 200 live on `spclient.wg.spotify.com`). Returns `nil` when not in a Jam.
    func currentSession(localDeviceId: String?) async throws -> JamSession? {
        var components = URLComponents(
            url: Self.baseURL.appendingPathComponent("social-connect/v3/sessions/current"),
            resolvingAgainstBaseURL: false,
        )!
        if let localDeviceId, !localDeviceId.isEmpty {
            components.queryItems = [URLQueryItem(name: "local_device_id", value: localDeviceId)]
        }
        guard let url = components.url else { throw SocialConnectError.malformedResponse }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let sent = try await credentials.read(request)
        if sent.status == 204 || sent.status == 404 {
            return nil
        }
        guard (200 ..< 300).contains(sent.status) else {
            throw Self.mapError(status: sent.status, body: sent.body, pathLabel: "v3/sessions/current")
        }
        guard !sent.body.isEmpty else { return nil }
        guard let session = JamSession.decodeJSON(from: sent.body) else {
            jamLog.error("Failed to decode v3/sessions/current payload (len=\(sent.body.count, privacy: .public))")
            throw SocialConnectError.malformedResponse
        }
        guard session.active, !session.sessionId.isEmpty else {
            return nil
        }
        return session
    }

    /// Previews a Jam invite before joining via `GET /social-connect/v2/sessions/info/<token>`
    /// (verified directly from Spotify Web Player traffic for `open.spotify.com/socialsession/<token>`).
    func sessionInfo(joinToken: String) async throws -> JamSessionPreview {
        let encoded = Self.pathEscape(joinToken)
        let url = Self.baseURL.appendingPathComponent("social-connect/v2/sessions/info/\(encoded)")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let sent = try await credentials.read(request)
        jamLog.info("GET v2/sessions/info/<token> -> HTTP \(sent.status, privacy: .public)")
        guard (200 ..< 300).contains(sent.status) else {
            throw Self.mapError(status: sent.status, body: sent.body, pathLabel: "v2/sessions/info")
        }
        guard let preview = JamSessionPreview.decodeJSON(from: sent.body, fallbackToken: joinToken) else {
            throw SocialConnectError.malformedResponse
        }
        return preview
    }

    // MARK: - Writes

    /// Starts a new Jam session (or returns the active one) via
    /// `GET /social-connect/v2/sessions/current_or_new?activate=<bool>&local_device_id=<id>`
    /// (verified `Allow: GET, HEAD, OPTIONS` live on `spclient.wg.spotify.com`).
    func createSession(localDeviceId: String?, sessionType _: String = "IN_PERSON", discoverable _: Bool = true) async throws -> JamSession {
        var components = URLComponents(
            url: Self.baseURL.appendingPathComponent("social-connect/v2/sessions/current_or_new"),
            resolvingAgainstBaseURL: false,
        )!
        let hasDevice = (localDeviceId?.isEmpty == false)
        var queryItems = [URLQueryItem(name: "activate", value: hasDevice ? "true" : "false")]
        if let localDeviceId, !localDeviceId.isEmpty {
            queryItems.append(URLQueryItem(name: "local_device_id", value: localDeviceId))
        }
        components.queryItems = queryItems
        guard let url = components.url else { throw SocialConnectError.malformedResponse }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let sent = try await credentials.send(request)
        jamLog.info("GET v2/sessions/current_or_new -> HTTP \(sent.status, privacy: .public)")
        guard (200 ..< 300).contains(sent.status) else {
            throw Self.mapError(status: sent.status, body: sent.body, pathLabel: "v2/sessions/current_or_new", isSessionLookup: false)
        }
        if !sent.body.isEmpty, let session = JamSession.decodeJSON(from: sent.body), !session.sessionId.isEmpty {
            return session
        }
        if let hydrated = try? await currentSession(localDeviceId: localDeviceId) {
            return hydrated
        }
        throw SocialConnectError.malformedResponse
    }

    /// Joins an existing Jam session via `POST /social-connect/v2/sessions/join/<token>`
    /// requesting `REMOTE` + `LISTEN_AND_CONTROL` when `listening == true` (verified live
    /// from official Spotify state when selecting "I'll listen on <my device>").
    func joinSession(joinToken: String, localDeviceId: String?, listening: Bool) async throws -> JamSession {
        let encoded = Self.pathEscape(joinToken)
        let sessionType = listening ? "REMOTE" : "IN_PERSON"
        let playbackControl = listening ? "LISTEN_AND_CONTROL" : "CONTROL"

        var components = URLComponents(
            url: Self.baseURL.appendingPathComponent("social-connect/v2/sessions/join/\(encoded)"),
            resolvingAgainstBaseURL: false,
        )!
        var queryItems = [
            URLQueryItem(name: "listening", value: listening ? "true" : "false"),
            URLQueryItem(name: "join_type", value: "DEEPLINKING"),
            URLQueryItem(name: "session_type", value: sessionType),
            URLQueryItem(name: "playback_control", value: playbackControl),
        ]
        if listening, let localDeviceId, !localDeviceId.isEmpty {
            queryItems.append(URLQueryItem(name: "local_device_id", value: localDeviceId))
        }
        components.queryItems = queryItems
        guard let url = components.url else { throw SocialConnectError.malformedResponse }

        var payload: [String: Any] = [
            "join_type": "DEEPLINKING",
            "session_type": sessionType,
            "playback_control": playbackControl,
            "listening": listening,
        ]
        if listening, let localDeviceId, !localDeviceId.isEmpty {
            payload["local_device_id"] = localDeviceId
        }
        let jsonBody = try JSONSerialization.data(withJSONObject: payload)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonBody
        request.timeoutInterval = 15

        var sent = try await credentials.send(request)
        jamLog.info("POST v2/sessions/join/<token> (listening=\(listening, privacy: .public) mode=\(sessionType, privacy: .public)) -> HTTP \(sent.status, privacy: .public)")

        // Fall back to empty body if the server rejects extra JSON fields with HTTP 400.
        if sent.status == 400 {
            request.httpBody = Data("{}".utf8)
            sent = try await credentials.send(request)
            jamLog.info("POST v2/sessions/join/<token> retry empty-body -> HTTP \(sent.status, privacy: .public)")
        }

        guard (200 ..< 300).contains(sent.status) else {
            throw Self.mapError(status: sent.status, body: sent.body, pathLabel: "v2/sessions/join")
        }
        if !sent.body.isEmpty, let session = JamSession.decodeJSON(from: sent.body), !session.sessionId.isEmpty {
            return session
        }
        if let hydrated = try await currentSession(localDeviceId: localDeviceId) {
            return hydrated
        }
        throw SocialConnectError.malformedResponse
    }

    /// Leaves the active Jam via `POST /social-connect/v3/sessions/<id>/leave?reason=...`
    /// (path verified in `soloist 2.0.0.24`), falling back to `v2` only on `404`/`405`.
    func leaveSession(sessionId: String, reason: String = "USER_INITIATED") async throws {
        let encoded = Self.pathEscape(sessionId)
        let paths = [
            "social-connect/v3/sessions/\(encoded)/leave",
            "social-connect/v2/sessions/\(encoded)/leave",
        ]
        var lastError: SocialConnectError = .malformedResponse
        for path in paths {
            var components = URLComponents(
                url: Self.baseURL.appendingPathComponent(path),
                resolvingAgainstBaseURL: false,
            )!
            components.queryItems = [URLQueryItem(name: "reason", value: reason)]
            guard let url = components.url else { throw SocialConnectError.malformedResponse }

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 15

            let sent = try await credentials.send(request)
            let safeLabel = path.contains("v3/") ? "v3/sessions/<id>/leave" : "v2/sessions/<id>/leave"
            jamLog.info("POST \(safeLabel, privacy: .public) -> HTTP \(sent.status, privacy: .public)")
            if (200 ..< 300).contains(sent.status) || sent.status == 404 {
                return
            }
            let err = Self.mapError(status: sent.status, body: sent.body, pathLabel: safeLabel)
            lastError = err
            if sent.status != 405 {
                throw err
            }
        }
        throw lastError
    }

    /// Ends the Jam as host via `DELETE /social-connect/v2/sessions/<id>`
    /// (route confirmed to return HTTP 405 on GET).
    func deleteSession(sessionId: String) async throws {
        let encoded = Self.pathEscape(sessionId)
        let url = Self.baseURL.appendingPathComponent("social-connect/v2/sessions/\(encoded)")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let sent = try await credentials.send(request)
        jamLog.info("DELETE v2/sessions/<id> -> HTTP \(sent.status, privacy: .public)")
        guard (200 ..< 300).contains(sent.status) || sent.status == 404 else {
            throw Self.mapError(status: sent.status, body: sent.body, pathLabel: "v2/sessions/<id>")
        }
    }

    /// Removes a guest participant as host via
    /// `POST /social-connect/v3/sessions/<id>/member/<memberId>/kick`
    /// (verified verbatim from `/Applications/Spotify.app/Contents/MacOS/Spotify`).
    func kickMember(sessionId: String, memberId: String) async throws {
        let encodedSid = Self.pathEscape(sessionId)
        let encodedMember = Self.pathEscape(memberId)
        let url = Self.baseURL.appendingPathComponent("social-connect/v3/sessions/\(encodedSid)/member/\(encodedMember)/kick")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let sent = try await credentials.send(request)
        jamLog.info("POST v3/sessions/<id>/member/<member>/kick -> HTTP \(sent.status, privacy: .public)")
        guard (200 ..< 300).contains(sent.status) else {
            throw Self.mapError(status: sent.status, body: sent.body, pathLabel: "v3/sessions/<id>/member/<member>/kick", isSessionLookup: false)
        }
    }

    /// Toggles guest queue-only mode as host via
    /// `PUT /social-connect/v2/sessions/current/queue_only_mode/<enabled|disabled>`
    /// (verified `Allow: OPTIONS, PUT` live on `spclient.wg.spotify.com`).
    func setQueueOnlyMode(sessionId _: String, enabled: Bool) async throws {
        let mode = enabled ? "enabled" : "disabled"
        let url = Self.baseURL.appendingPathComponent("social-connect/v2/sessions/current/queue_only_mode/\(mode)")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let sent = try await credentials.send(request)
        jamLog.info("PUT v2/sessions/current/queue_only_mode/\(mode, privacy: .public) -> HTTP \(sent.status, privacy: .public)")
        guard (200 ..< 300).contains(sent.status) else {
            throw Self.mapError(status: sent.status, body: sent.body, pathLabel: "v2/sessions/current/queue_only_mode/\(mode)", isSessionLookup: false)
        }
    }

    /// Generates an official `https://spotify.link/...` short invite URL via
    /// `POST /url-dispenser/v1/generate-url` (verified from Spotify Web Player bundle; returns HTTP 201).
    func generateShortInviteURL(joinToken: String, forQR: Bool = false) async throws -> String {
        guard !joinToken.isEmpty else { throw SocialConnectError.malformedResponse }
        let url = Self.baseURL.appendingPathComponent("url-dispenser/v1/generate-url")
        let payload: [String: Any] = [
            "spotify_uri": "spotify:socialsession:\(joinToken)",
            "utm_parameters": [
                "utm_campaign": NSNull(),
                "utm_term": NSNull(),
                "utm_medium": forQR ? "qr" : "share-link",
                "utm_content": NSNull(),
                "utm_source": "share-options-sheet",
            ],
            "custom_data": [
                ["key": "ssp", "value": "1"],
                ["key": "app_destination", "value": "socialsession"],
            ],
            "link_preview": [
                "title": "Join my Jam on Spotify",
                "image_url": "https://shareables.scdn.co/publish/socialsession/\(joinToken)",
            ],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.timeoutInterval = 10

        let sent = try await credentials.send(request)
        jamLog.info("POST url-dispenser/v1/generate-url (qr=\(forQR, privacy: .public)) -> HTTP \(sent.status, privacy: .public)")
        guard (200 ..< 300).contains(sent.status) else {
            throw Self.mapError(status: sent.status, body: sent.body, pathLabel: "url-dispenser/v1/generate-url", isSessionLookup: false)
        }
        guard let dict = try? JSONSerialization.jsonObject(with: sent.body) as? [String: Any],
              let shareable = dict["shareable_url"] as? String,
              let parsed = URL(string: shareable),
              parsed.scheme?.lowercased() == "https"
        else {
            throw SocialConnectError.malformedResponse
        }
        return shareable
    }

    // MARK: - Helpers

    private static func pathEscape(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func mapError(status: Int, body: Data, pathLabel: String, isSessionLookup: Bool = true) -> SocialConnectError {
        let detail = safeErrorSummary(from: body)
        jamLog.warning("Social Connect \(pathLabel, privacy: .public) failed HTTP \(status, privacy: .public) detail=\(detail, privacy: .public)")
        switch status {
        case 404, 410:
            return isSessionLookup ? .sessionNotFound : .endpointUnavailable(pathLabel, status)
        case 403:
            return .forbidden(detail)
        case 405:
            return .unsupportedOnServer(status, detail)
        default:
            return .requestFailed(status, detail)
        }
    }

    /// Extracts only non-sensitive error metadata (`error_type` / `message` truncated) without logging tokens.
    private static func safeErrorSummary(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let errType = dict["error_type"] as? String ?? dict["error"] as? String ?? ""
            let msg = dict["message"] as? String ?? ""
            let joined = [errType, msg].filter { !$0.isEmpty }.joined(separator: ": ")
            if !joined.isEmpty {
                return String(joined.prefix(120))
            }
        }
        return "bytes=\(data.count)"
    }
}
