//
//  GeniusService.swift
//  Spotifly
//
//  Fetches track metadata and line-by-line annotations via the official Genius REST API.
//

import Foundation
import Observation

nonisolated struct GeniusReferent: Codable, Sendable, Equatable, Identifiable {
    let id: Int
    let fragment: String
    let annotation: String
    let url: URL?
}

nonisolated struct GeniusSongKnowledge: Codable, Sendable, Equatable {
    let songId: Int
    let title: String
    let artist: String
    let songURL: URL?
    let songDescription: String?
    let referents: [GeniusReferent]

    func bestReferent(forLine line: String) -> GeniusReferent? {
        let normalizedLine = Self.normalize(line)
        guard !normalizedLine.isEmpty else { return nil }
        let lineWords = Set(normalizedLine.split(separator: " ").map(String.init))
        guard !lineWords.isEmpty else { return nil }

        var best: (referent: GeniusReferent, score: Double)?
        for referent in referents {
            let normFrag = Self.normalize(referent.fragment)
            guard !normFrag.isEmpty else { continue }

            var score = 0.0
            if normFrag.contains(normalizedLine) || normalizedLine.contains(normFrag) {
                score = 0.85 + 0.15 * Double(min(normFrag.count, normalizedLine.count)) / Double(max(normFrag.count, normalizedLine.count))
            } else {
                let fragWords = Set(normFrag.split(separator: " ").map(String.init))
                let intersection = lineWords.intersection(fragWords).count
                if intersection >= 2 || (lineWords.count == 1 && intersection == 1) {
                    let union = max(lineWords.union(fragWords).count, 1)
                    score = Double(intersection) / Double(union)
                }
            }

            if score >= 0.34, best == nil || score > best!.score {
                best = (referent, score)
            }
        }
        return best?.referent
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

enum GeniusLookupState: Equatable {
    case missingToken
    case idle
    case loading
    case loaded(GeniusSongKnowledge)
    case notFound
    case failed(String)
}

@MainActor
@Observable
final class GeniusStore {
    static let shared = GeniusStore()

    private(set) var statesByTrackId: [String: GeniusLookupState] = [:]
    private var inFlightTracks: Set<String> = []

    var hasToken: Bool {
        guard let token = KeychainManager.loadGeniusToken() else { return false }
        return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private init() {}

    func state(for trackId: String) -> GeniusLookupState {
        if !hasToken { return .missingToken }
        return statesByTrackId[trackId] ?? .idle
    }

    func invalidateAll() {
        statesByTrackId.removeAll()
    }

    func clearCache() {
        statesByTrackId.removeAll()
        inFlightTracks.removeAll()
    }

    func loadIfNeeded(trackId: String, trackName: String, artistName: String, force: Bool = false) async {
        guard let token = KeychainManager.loadGeniusToken()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else {
            statesByTrackId[trackId] = .missingToken
            return
        }

        if !force, case .loaded = statesByTrackId[trackId] {
            return
        }
        guard !inFlightTracks.contains(trackId) else { return }

        inFlightTracks.insert(trackId)
        statesByTrackId[trackId] = .loading
        defer { inFlightTracks.remove(trackId) }

        if !force, let cached = await SmartGeniusDiskCache.shared.load(trackId: trackId) {
            statesByTrackId[trackId] = .loaded(cached)
            return
        }

        do {
            if let knowledge = try await GeniusAPIClient.shared.fetchKnowledge(
                trackName: trackName,
                artistName: artistName,
                token: token,
            ) {
                statesByTrackId[trackId] = .loaded(knowledge)
                Task.detached(priority: .utility) {
                    await SmartGeniusDiskCache.shared.save(knowledge: knowledge, for: trackId)
                }
            } else {
                statesByTrackId[trackId] = .notFound
            }
        } catch {
            statesByTrackId[trackId] = .failed(error.localizedDescription)
        }
    }

    static func webSearchURL(trackName: String, artistName: String) -> URL? {
        var components = URLComponents(string: "https://genius.com/search")
        components?.queryItems = [
            URLQueryItem(name: "q", value: "\(cleanTitle(trackName)) \(artistName)"),
        ]
        return components?.url
    }

    nonisolated static func cleanTitle(_ title: String) -> String {
        title
            .replacing(/(?i)\s*[\(\[](?:feat\.?|ft\.?|with|remaster(?:ed)?|live|deluxe|bonus|version|radio edit)[^\)\]]*[\)\]]/, with: "")
            .replacing(/(?i)\s+-\s+(?:remaster(?:ed)?|\d{4}\s+remaster|live|single version|radio edit).*$/, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private actor GeniusAPIClient {
    static let shared = GeniusAPIClient()

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    func fetchKnowledge(trackName: String, artistName: String, token: String) async throws -> GeniusSongKnowledge? {
        let cleanedTitle = GeniusStore.cleanTitle(trackName)
        let primaryArtist = artistName.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? artistName

        var foundSong = try await searchBestSong(
            query: "\(cleanedTitle) \(primaryArtist)",
            expectedTitle: cleanedTitle,
            expectedArtist: primaryArtist,
            token: token,
        )
        if foundSong == nil {
            foundSong = try await searchBestSong(
                query: cleanedTitle,
                expectedTitle: cleanedTitle,
                expectedArtist: primaryArtist,
                token: token,
            )
        }
        guard let song = foundSong else {
            return nil
        }

        async let referentsTask = fetchReferents(songId: song.id, token: token)
        async let descriptionTask = fetchSongDescription(songId: song.id, token: token)

        let referents = (try? await referentsTask) ?? []
        let description = try? await descriptionTask

        return GeniusSongKnowledge(
            songId: song.id,
            title: song.title ?? cleanedTitle,
            artist: song.primaryArtist?.name ?? primaryArtist,
            songURL: song.url.flatMap(URL.init(string:)),
            songDescription: description,
            referents: referents,
        )
    }

    private func searchBestSong(
        query: String,
        expectedTitle: String,
        expectedArtist: String,
        token: String,
    ) async throws -> GeniusSearchSong? {
        var components = URLComponents(string: "https://api.genius.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components?.url else { return nil }

        let data = try await get(url, token: token)
        let decoded = try JSONDecoder().decode(GeniusSearchResponse.self, from: data)
        let hits = (decoded.response?.hits ?? []).compactMap(\.result)
        guard !hits.isEmpty else { return nil }

        let targetTitle = expectedTitle.lowercased()
        let targetArtist = expectedArtist.lowercased()

        return hits.max { lhs, rhs in
            score(song: lhs, targetTitle: targetTitle, targetArtist: targetArtist)
                < score(song: rhs, targetTitle: targetTitle, targetArtist: targetArtist)
        }
    }

    private func score(song: GeniusSearchSong, targetTitle: String, targetArtist: String) -> Int {
        var total = 0
        let t = (song.title ?? "").lowercased()
        let a = (song.primaryArtist?.name ?? "").lowercased()
        if t == targetTitle { total += 60 } else if t.contains(targetTitle) || targetTitle.contains(t) { total += 35 }
        if a == targetArtist { total += 50 } else if a.contains(targetArtist) || targetArtist.contains(a) { total += 30 }
        return total
    }

    private func fetchReferents(songId: Int, token: String) async throws -> [GeniusReferent] {
        var components = URLComponents(string: "https://api.genius.com/referents")
        components?.queryItems = [
            URLQueryItem(name: "song_id", value: String(songId)),
            URLQueryItem(name: "text_format", value: "plain"),
            URLQueryItem(name: "per_page", value: "50"),
        ]
        guard let url = components?.url else { return [] }

        let data = try await get(url, token: token)
        let decoded = try JSONDecoder().decode(GeniusReferentsResponse.self, from: data)
        return (decoded.response?.referents ?? []).compactMap { ref in
            guard let id = ref.id,
                  let fragment = ref.fragment?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !fragment.isEmpty,
                  let body = ref.annotations?.first?.body?.plain?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !body.isEmpty
            else { return nil }
            return GeniusReferent(
                id: id,
                fragment: fragment,
                annotation: body,
                url: ref.url.flatMap(URL.init(string:)),
            )
        }
    }

    private func fetchSongDescription(songId: Int, token: String) async throws -> String? {
        var components = URLComponents(string: "https://api.genius.com/songs/\(songId)")
        components?.queryItems = [URLQueryItem(name: "text_format", value: "plain")]
        guard let url = components?.url else { return nil }

        let data = try await get(url, token: token)
        let decoded = try JSONDecoder().decode(GeniusSongDetailResponse.self, from: data)
        let text = decoded.response?.song?.description?.plain?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, !text.isEmpty, text != "?" else { return nil }
        return text
    }

    private func get(_ url: URL, token: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw NSError(
                domain: "GeniusAPI",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Genius HTTP \(http.statusCode)"],
            )
        }
        return data
    }
}

private nonisolated struct GeniusSearchResponse: Decodable, Sendable {
    struct Payload: Decodable, Sendable {
        struct Hit: Decodable, Sendable {
            let result: GeniusSearchSong?
        }

        let hits: [Hit]?
    }

    let response: Payload?
}

private nonisolated struct GeniusSearchSong: Decodable, Sendable {
    struct PrimaryArtist: Decodable, Sendable {
        let name: String?
    }

    let id: Int
    let title: String?
    let url: String?
    let primaryArtist: PrimaryArtist?

    enum CodingKeys: String, CodingKey {
        case id, title, url
        case primaryArtist = "primary_artist"
    }
}

private nonisolated struct GeniusReferentsResponse: Decodable, Sendable {
    struct Payload: Decodable, Sendable {
        struct Referent: Decodable, Sendable {
            struct Annotation: Decodable, Sendable {
                struct Body: Decodable, Sendable {
                    let plain: String?
                }

                let body: Body?
            }

            let id: Int?
            let fragment: String?
            let url: String?
            let annotations: [Annotation]?
        }

        let referents: [Referent]?
    }

    let response: Payload?
}

private nonisolated struct GeniusSongDetailResponse: Decodable, Sendable {
    struct Payload: Decodable, Sendable {
        struct Song: Decodable, Sendable {
            struct Description: Decodable, Sendable {
                let plain: String?
            }

            let description: Description?
        }

        let song: Song?
    }

    let response: Payload?
}
