//
//  JamLinkParser.swift
//  Glidify
//
//  Parses Spotify Jam invite links/tokens and safely resolves `spotify.link` /
//  `spotify.app.link` short links without sending any Spotify credentials.
//

import Foundation

nonisolated enum JamLinkError: Error, LocalizedError, Equatable {
    case invalidLink
    case disallowedHost(String)
    case tooManyRedirects
    case networkFailure(String)

    var errorDescription: String? {
        switch self {
        case .invalidLink:
            "Not a valid Spotify Jam link or invite token"
        case let .disallowedHost(host):
            "Blocked unexpected redirect host: \(host)"
        case .tooManyRedirects:
            "Too many redirects while opening the Jam link"
        case let .networkFailure(detail):
            "Could not resolve the Jam link: \(detail)"
        }
    }
}

nonisolated enum JamLinkInput: Equatable, Sendable {
    case token(String)
    case shortURL(URL)
}

nonisolated enum JamLinkParser {
    private static let allowedShortHosts: Set<String> = [
        "spotify.link",
        "spotify.app.link",
        "open.spotify.com",
    ]
    private static let maxRedirects = 5
    private static let maxHTMLBytes = 64 * 1024
    // Spotify's short-link edge serves an HTTP 307 -> spotify.app.link redirect to browser UAs
    // while bare HTTP clients get an interstitial HTML page without the resolved target URL.
    private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    /// Parses only explicit Jam URLs / URIs (never bare tokens) — safe for the global search bar.
    static func parseLinkOnly(_ raw: String) -> JamLinkInput? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("glidify://jam")
            || lower.hasPrefix("spotify:socialsession:")
            || lower.contains("open.spotify.com/socialsession/")
            || lower.contains("spotify.link/")
            || lower.contains("spotify.app.link/")
        else {
            return nil
        }
        return parse(trimmed)
    }

    /// Parses a pasted URL, URI, `glidify://jam/join?...` deep link, or bare invite token.
    static func parse(_ raw: String) -> JamLinkInput? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Handle `glidify://jam/join?token=...` or `glidify://jam/join?url=...`.
        if let url = URL(string: trimmed), url.scheme?.lowercased() == "glidify" {
            guard url.host?.lowercased() == "jam",
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            else { return nil }
            let items = components.queryItems ?? []
            if let token = items.first(where: { $0.name == "token" })?.value, isValidToken(token) {
                return .token(token)
            }
            if let nested = items.first(where: { $0.name == "url" })?.value, nested != trimmed {
                return parse(nested)
            }
            return nil
        }

        // Handle `spotify:socialsession:<token>`.
        if let token = SpotifyURI.socialSessionToken(from: trimmed), isValidToken(token) {
            return .token(token)
        }

        // Handle `https://open.spotify.com/socialsession/<token>` or short links (with or without scheme).
        let normalizedURLString: String = {
            let lower = trimmed.lowercased()
            if lower.hasPrefix("spotify.link/") || lower.hasPrefix("spotify.app.link/") || lower.hasPrefix("open.spotify.com/") {
                return "https://\(trimmed)"
            }
            return trimmed
        }()
        if let url = URL(string: normalizedURLString),
           let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http",
           let host = url.host?.lowercased()
        {
            if host == "open.spotify.com" {
                let parts = url.pathComponents.filter { $0 != "/" }
                if parts.count >= 2, parts[0] == "socialsession", isValidToken(parts[1]) {
                    return .token(parts[1])
                }
                if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                   let uri = components.queryItems?.first(where: { $0.name == "uri" })?.value,
                   let token = SpotifyURI.socialSessionToken(from: uri),
                   isValidToken(token)
                {
                    return .token(token)
                }
                return nil
            }
            if host == "spotify.link" || host == "spotify.app.link" {
                return .shortURL(url)
            }
            return nil
        }

        // Handle bare invite token pasted directly into the Jam field.
        if isValidToken(trimmed) {
            return .token(trimmed)
        }

        return nil
    }

    /// Resolves any supported Jam link (including `spotify.link` redirects) into an invite token.
    /// Uses an isolated ephemeral session with zero Spotify Authorization / Client-Token headers.
    static func resolveToken(from raw: String, session: URLSession? = nil) async throws -> String {
        guard let parsed = parse(raw) else {
            throw JamLinkError.invalidLink
        }
        switch parsed {
        case let .token(token):
            return token
        case let .shortURL(initialURL):
            let ownedSession: URLSession
            if let session {
                ownedSession = session
            } else {
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 5
                config.timeoutIntervalForResource = 5
                config.httpShouldSetCookies = false
                config.urlCache = nil
                ownedSession = URLSession(configuration: config, delegate: RejectingRedirectDelegate(), delegateQueue: nil)
            }
            defer {
                if session == nil {
                    ownedSession.finishTasksAndInvalidate()
                }
            }

            var currentURL = initialURL
            for _ in 0 ... maxRedirects {
                guard let host = currentURL.host?.lowercased(), allowedShortHosts.contains(host) else {
                    throw JamLinkError.disallowedHost(currentURL.host ?? "unknown")
                }
                var req = URLRequest(url: currentURL)
                req.httpMethod = "GET"
                req.timeoutInterval = 5
                req.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
                req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
                let data: Data
                let response: URLResponse
                do {
                    (data, response) = try await ownedSession.data(for: req)
                } catch {
                    throw JamLinkError.networkFailure(error.localizedDescription)
                }
                guard let http = response as? HTTPURLResponse else {
                    throw JamLinkError.invalidLink
                }
                if (300 ..< 400).contains(http.statusCode),
                   let location = http.value(forHTTPHeaderField: "Location"),
                   let nextURL = URL(string: location, relativeTo: currentURL)?.absoluteURL
                {
                    if let token = extractToken(from: nextURL.absoluteString) {
                        return token
                    }
                    currentURL = nextURL
                    continue
                }
                if let finalURL = http.url, let token = extractToken(from: finalURL.absoluteString) {
                    return token
                }
                let snippet = String(decoding: data.prefix(maxHTMLBytes), as: UTF8.self)
                if let token = extractTokenFromHTML(snippet) {
                    return token
                }
                throw JamLinkError.invalidLink
            }
            throw JamLinkError.tooManyRedirects
        }
    }

    static func extractToken(from raw: String) -> String? {
        if case let .token(token) = parse(raw) {
            return token
        }
        return nil
    }

    static func extractTokenFromHTML(_ html: String) -> String? {
        // Match plain, JSON-escaped (`\/`, `\u002f`), and percent-encoded (`%2F`, `%3A`) invite URLs.
        let patterns = [
            #"spotify(?:%3A|\\u003a|:)socialsession(?:%3A|\\u003a|:)([A-Za-z0-9_-]{8,128})"#,
            #"open\.spotify\.com(?:\\/|\\u002f|%2F|/)socialsession(?:\\/|\\u002f|%2F|/)([A-Za-z0-9_-]{8,128})"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: html)
            {
                let candidate = String(html[range])
                if isValidToken(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    static func isValidToken(_ token: String) -> Bool {
        let count = token.count
        guard count >= 8, count <= 128 else { return false }
        return token.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || v == 0x2D || v == 0x5F   // - _
        }
    }
}

private final class RejectingRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void,
    ) {
        // Return nil so our loop validates every hop against `allowedShortHosts`.
        completionHandler(nil)
    }
}
