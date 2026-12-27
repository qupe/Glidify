//
//  SpclientLyrics.swift
//  Spotifly
//
//  Spotify color-lyrics API models, vitrine-style word-by-word timing estimator,
//  and in-memory track lyrics cache
//

import Foundation
import SwiftUI

nonisolated struct SpclientLyricsResponse: Decodable, Sendable, Equatable {
    let lyrics: SpclientLyrics?
    let colors: SpclientLyricsColors?
}

nonisolated struct SpclientLyricsColors: Decodable, Sendable, Equatable {
    let background: Int32?
    let text: Int32?
    let highlightText: Int32?
}

nonisolated struct SpclientLyrics: Decodable, Sendable, Equatable {
    let syncType: String?
    let lines: [SpclientLyricLine]
    let isRtlLanguage: Bool?
    let providerDisplayName: String?

    var isSynced: Bool {
        syncType == "LINE_SYNCED" || syncType == "SYLLABLE_SYNCED"
    }
}

nonisolated struct SpclientLyricSyllable: Decodable, Sendable, Equatable {
    let startTimeMs: Int
    let numChars: Int

    enum CodingKeys: String, CodingKey {
        case startTimeMs
        case numChars
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        startTimeMs = Self.decodeIntString(container, key: .startTimeMs) ?? 0
        numChars = Self.decodeIntString(container, key: .numChars) ?? 0
    }

    private static func decodeIntString(
        _ container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys,
    ) -> Int? {
        if let intVal = try? container.decode(Int.self, forKey: key) {
            return intVal
        }
        if let strVal = try? container.decode(String.self, forKey: key), let intVal = Int(strVal) {
            return intVal
        }
        return nil
    }
}

nonisolated struct SpclientLyricLine: Decodable, Sendable, Equatable, Identifiable {
    let startTimeMs: Int
    let endTimeMs: Int
    let words: String
    let syllables: [SpclientLyricSyllable]

    var id: String {
        "\(startTimeMs)-\(words)"
    }

    var isInstrumental: Bool {
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "♪" || trimmed == "♫"
    }

    enum CodingKeys: String, CodingKey {
        case startTimeMs
        case endTimeMs
        case words
        case syllables
    }

    init(startTimeMs: Int, endTimeMs: Int, words: String, syllables: [SpclientLyricSyllable] = []) {
        self.startTimeMs = startTimeMs
        self.endTimeMs = endTimeMs
        self.words = words
        self.syllables = syllables
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        startTimeMs = Self.decodeIntString(container, key: .startTimeMs) ?? 0
        endTimeMs = Self.decodeIntString(container, key: .endTimeMs) ?? 0
        words = (try? container.decode(String.self, forKey: .words)) ?? ""
        syllables = (try? container.decode([SpclientLyricSyllable].self, forKey: .syllables)) ?? []
    }

    private static func decodeIntString(
        _ container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys,
    ) -> Int? {
        if let intVal = try? container.decode(Int.self, forKey: key) {
            return intVal
        }
        if let strVal = try? container.decode(String.self, forKey: key), let intVal = Int(strVal) {
            return intVal
        }
        return nil
    }
}

// MARK: - Word-by-Word Karaoke Model (Vitrine KaraokeTiming)

nonisolated struct TimedLyricWord: Codable, Sendable, Equatable, Identifiable {
    let id: Int
    let text: String
    let startTimeMs: Int
    let endTimeMs: Int
    /// True when joined flush to the previous word/syllable with no space (e.g. CJK or split subwords).
    let joined: Bool
}

nonisolated struct TimedLyricLine: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let startTimeMs: Int
    let endTimeMs: Int
    let rawText: String
    let words: [TimedLyricWord]
    let isInstrumental: Bool
    let isRtl: Bool
}

/// Processed track lyrics ready for word-by-word karaoke rendering.
nonisolated struct TrackLyrics: Codable, Sendable, Equatable {
    let trackId: String
    let lines: [TimedLyricLine]
    let isSynced: Bool
    let isRtlLanguage: Bool
    let providerName: String?

    /// Returns the index of the active line at `positionMs` (with a slight 80ms lookahead
    /// so spring scrolling and word float-up land cleanly on the beat).
    func activeLineIndex(at positionMs: Int) -> Int? {
        guard isSynced, !lines.isEmpty else { return nil }
        let adjusted = positionMs + 80
        var active: Int?
        for (index, line) in lines.enumerated() {
            if line.startTimeMs <= adjusted {
                active = index
            } else {
                break
            }
        }
        return active
    }

    /// Milliseconds until the next line becomes active after `positionMs`, using the exact same
    /// `+80ms` lead threshold as `activeLineIndex(at:)`. Returns `nil` when unsynced or on the last line.
    func msUntilNextLine(after positionMs: Int) -> Int? {
        guard isSynced, !lines.isEmpty else { return nil }
        let adjusted = positionMs + 80
        for line in lines where line.startTimeMs > adjusted {
            return max(16, line.startTimeMs - adjusted)
        }
        return nil
    }
}

/// Port of Vitrine's `KaraokeTiming`: splits lines into words/syllables and assigns
/// natural word-by-word start/end timestamps (or preserves native Spotify syllables).
nonisolated enum KaraokeTimingBuilder {
    private static let lineBaseMs = 350
    private static let msPerLetter = 75
    private static let minGapShare = 0.6
    private static let maxStretch = 1.8
    private static let wordWeight = 2
    private static let syllableLetters = 3

    static func buildLines(from rawLines: [SpclientLyricLine], isSynced: Bool, defaultRtl: Bool) -> [TimedLyricLine] {
        let cleaned = cleanLines(rawLines)
        guard !cleaned.isEmpty else { return [] }

        return cleaned.enumerated().map { index, line in
            let isRtl = defaultRtl || readsRightToLeft(line.words)
            if line.isInstrumental || !isSynced {
                let nextStart = index + 1 < cleaned.count ? cleaned[index + 1].startTimeMs : line.startTimeMs + 4000
                let words = isSynced ? [] : splitIntoPieces(line.words).enumerated().map { wIdx, piece in
                    TimedLyricWord(id: wIdx, text: piece.text, startTimeMs: 0, endTimeMs: 0, joined: piece.joined)
                }
                return TimedLyricLine(
                    id: "\(index)-\(line.id)",
                    startTimeMs: line.startTimeMs,
                    endTimeMs: max(line.endTimeMs, nextStart),
                    rawText: line.words,
                    words: words,
                    isInstrumental: line.isInstrumental,
                    isRtl: isRtl,
                )
            }

            let nextStart = index + 1 < cleaned.count ? cleaned[index + 1].startTimeMs : 0
            let gap = nextStart > line.startTimeMs ? nextStart - line.startTimeMs : 0

            if !line.syllables.isEmpty {
                let nativeWords = buildFromSyllables(line, gap: gap)
                if !nativeWords.isEmpty {
                    let endMs = max(line.endTimeMs, nativeWords.last?.endTimeMs ?? line.startTimeMs)
                    return TimedLyricLine(
                        id: "\(index)-\(line.id)",
                        startTimeMs: line.startTimeMs,
                        endTimeMs: endMs,
                        rawText: line.words,
                        words: nativeWords,
                        isInstrumental: false,
                        isRtl: isRtl,
                    )
                }
            }

            let (words, sungEnd) = estimateWordTimings(text: line.words, start: line.startTimeMs, gap: gap)
            return TimedLyricLine(
                id: "\(index)-\(line.id)",
                startTimeMs: line.startTimeMs,
                endTimeMs: sungEnd,
                rawText: line.words,
                words: words,
                isInstrumental: false,
                isRtl: isRtl,
            )
        }
    }

    private static func buildFromSyllables(_ line: SpclientLyricLine, gap: Int) -> [TimedLyricWord] {
        let chars = line.words
        var offset = 0
        var result: [TimedLyricWord] = []
        var nextJoined = false

        for (idx, syl) in line.syllables.enumerated() {
            let startIdx = chars.index(chars.startIndex, offsetBy: min(offset, chars.count))
            let endOffset = min(offset + syl.numChars, chars.count)
            let endIdx = chars.index(chars.startIndex, offsetBy: endOffset)
            let slice = String(chars[startIdx ..< endIdx])
            offset = endOffset

            let trimmed = slice.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                nextJoined = false
                continue
            }
            let hasTrailingSpace = slice.last?.isWhitespace == true
            let hasLeadingSpace = slice.first?.isWhitespace == true
            let nextStart = idx + 1 < line.syllables.count
                ? line.syllables[idx + 1].startTimeMs
                : (line.endTimeMs > syl.startTimeMs ? line.endTimeMs : (gap > 0 ? line.startTimeMs + gap : syl.startTimeMs + 350))

            result.append(TimedLyricWord(
                id: result.count,
                text: trimmed,
                startTimeMs: syl.startTimeMs,
                endTimeMs: max(syl.startTimeMs + 80, nextStart),
                joined: !result.isEmpty && !hasLeadingSpace && nextJoined,
            ))
            nextJoined = !hasTrailingSpace
        }
        return result
    }

    private static func estimateWordTimings(text: String, start: Int, gap: Int) -> ([TimedLyricWord], Int) {
        let pieces = splitIntoPieces(text)
        guard !pieces.isEmpty else { return ([], start) }

        var totalLetters = 0
        var totalWeight = 0
        let counts = pieces.map { piece -> Int in
            let c = letterWeightCount(piece.text)
            totalLetters += c
            totalWeight += c + wordWeight
            return c
        }

        let estimate = lineBaseMs + totalLetters * msPerLetter
        var sung = estimate
        if gap > 0 {
            sung = max(Int(Double(gap) * minGapShare), estimate)
            sung = min(sung, Int(Double(estimate) * maxStretch))
            sung = min(sung, gap)
        }

        var cursor = Double(start)
        var timed: [TimedLyricWord] = []
        timed.reserveCapacity(pieces.count)

        for (index, piece) in pieces.enumerated() {
            let wStart = Int(cursor)
            let share = totalWeight > 0 ? Double(sung) * Double(counts[index] + wordWeight) / Double(totalWeight) : 0
            cursor += share
            let wEnd = max(wStart + 40, Int(cursor))
            timed.append(TimedLyricWord(
                id: index,
                text: piece.text,
                startTimeMs: wStart,
                endTimeMs: wEnd,
                joined: piece.joined,
            ))
        }

        return (timed, start + sung)
    }

    private struct Piece {
        let text: String
        let joined: Bool
    }

    private static func splitIntoPieces(_ line: String) -> [Piece] {
        var pieces: [Piece] = []
        let tokens = line.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        for token in tokens {
            let firstIdx = pieces.count
            if !containsUnspacedScript(token) {
                pieces.append(Piece(text: token, joined: false))
            } else {
                var run = ""
                for ch in token {
                    if isUnspacedScalar(ch) {
                        if !run.isEmpty {
                            pieces.append(Piece(text: run, joined: pieces.count > firstIdx))
                            run = ""
                        }
                        pieces.append(Piece(text: String(ch), joined: pieces.count > firstIdx))
                    } else {
                        run.append(ch)
                    }
                }
                if !run.isEmpty {
                    pieces.append(Piece(text: run, joined: pieces.count > firstIdx))
                }
            }
        }
        return pieces
    }

    private static func letterWeightCount(_ text: String) -> Int {
        var count = 0
        for ch in text {
            if isUnspacedScalar(ch) {
                count += syllableLetters
            } else if ch.isLetter || ch.isNumber {
                count += 1
            }
        }
        return count
    }

    private static func containsUnspacedScript(_ text: String) -> Bool {
        text.contains(where: isUnspacedScalar)
    }

    private static func isUnspacedScalar(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            switch scalar.value {
            case 0x3000 ... 0x303F, 0x3040 ... 0x30FF, 0x3400 ... 0x4DBF,
                 0x4E00 ... 0x9FFF, 0xAC00 ... 0xD7A3, 0xF900 ... 0xFAFF, 0xFF66 ... 0xFF9D:
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func readsRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0590 ... 0x08FF, 0xFB1D ... 0xFDFF, 0xFE70 ... 0xFEFF:
                return true
            default:
                if CharacterSet.letters.contains(scalar) {
                    return false
                }
            }
        }
        return false
    }

    private static func cleanLines(_ raw: [SpclientLyricLine]) -> [SpclientLyricLine] {
        var result: [SpclientLyricLine] = []
        for line in raw {
            if line.isInstrumental {
                if result.isEmpty || result.last?.isInstrumental == true {
                    continue
                }
            }
            result.append(line)
        }
        while result.last?.isInstrumental == true {
            result.removeLast()
        }
        return result
    }
}

/// Caches Spotify lyrics in memory per track id so toggling or revisiting a track is instant.
@MainActor
@Observable
final class LyricsStore {
    static let shared = LyricsStore()

    enum State: Equatable {
        case idle
        case loading
        case loaded(TrackLyrics)
        case unavailable
        case failed(String)
    }

    private static let maxCachedStates = 40

    private(set) var states: [String: State] = [:]
    private var stateOrder: [String] = []
    private var inFlight: [String: Task<Void, Never>] = [:]

    private init() {}

    func state(for trackId: String?) -> State {
        guard let trackId else { return .idle }
        return states[trackId] ?? .idle
    }

    private func touchOrder(for trackId: String) {
        if let idx = stateOrder.firstIndex(of: trackId) {
            if idx != stateOrder.count - 1 {
                stateOrder.remove(at: idx)
                stateOrder.append(trackId)
            }
        } else {
            stateOrder.append(trackId)
        }
    }

    private func storeState(_ state: State, for trackId: String) {
        states[trackId] = state
        touchOrder(for: trackId)
        guard states.count > Self.maxCachedStates else { return }
        var scanIndex = 0
        while states.count > Self.maxCachedStates && scanIndex < stateOrder.count {
            let candidate = stateOrder[scanIndex]
            if candidate != trackId, inFlight[candidate] == nil, states[candidate] != .loading {
                stateOrder.remove(at: scanIndex)
                states.removeValue(forKey: candidate)
            } else {
                scanIndex += 1
            }
        }
    }

    func clearCache() {
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        states.removeAll()
        stateOrder.removeAll()
    }

    func loadIfNeeded(
        trackId: String,
        imageURL: URL?,
        trackName: String? = nil,
        artistName: String? = nil,
        albumName: String? = nil,
        durationMs: Int = 0,
        force: Bool = false,
    ) async {
        // Local offline files have no Spotify/LRCLIB lyrics: mark unavailable immediately.
        if LocalTrackURI.isLocal(trackId) || LocalLibraryStore.shared.track(forId: trackId) != nil {
            storeState(.unavailable, for: trackId)
            return
        }
        if !force {
            switch states[trackId] {
            case .loaded, .unavailable, .loading:
                touchOrder(for: trackId)
                if let task = inFlight[trackId] {
                    await task.value
                }
                return
            case .failed, .idle, nil:
                break
            }
        }

        if let existing = inFlight[trackId] {
            await existing.value
            return
        }

        storeState(.loading, for: trackId)
        let task = Task {
            if !force {
                switch await SmartLyricsDiskCache.shared.load(trackId: trackId) {
                case let .loaded(cached):
                    storeState(.loaded(cached), for: trackId)
                    inFlight[trackId] = nil
                    return
                case .unavailable:
                    storeState(.unavailable, for: trackId)
                    inFlight[trackId] = nil
                    return
                case .miss:
                    break
                }
            }

            var spotifyFailed = false
            do {
                if let response = try await SpclientAPI().lyrics(trackId: trackId, imageURL: imageURL),
                   let lyrics = response.lyrics,
                   !lyrics.lines.isEmpty
                {
                    let timedLines = KaraokeTimingBuilder.buildLines(
                        from: lyrics.lines,
                        isSynced: lyrics.isSynced,
                        defaultRtl: lyrics.isRtlLanguage ?? false,
                    )
                    if !timedLines.isEmpty {
                        let resolved = TrackLyrics(
                            trackId: trackId,
                            lines: timedLines,
                            isSynced: lyrics.isSynced,
                            isRtlLanguage: lyrics.isRtlLanguage ?? false,
                            providerName: lyrics.providerDisplayName,
                        )
                        storeState(.loaded(resolved), for: trackId)
                        Task.detached(priority: .utility) {
                            await SmartLyricsDiskCache.shared.save(lyrics: resolved, for: trackId)
                        }
                        inFlight[trackId] = nil
                        return
                    }
                }
            } catch {
                debugLog("LyricsStore", "Spotify lyrics failed for \(trackId): \(error)")
                spotifyFailed = true
            }

            // Fallback to LRCLIB when Spotify has no lyrics for this track
            if let trackName, !trackName.isEmpty, let artistName, !artistName.isEmpty {
                do {
                    if let fallback = try await LRCLIBClient.fetchLyrics(
                        trackId: trackId,
                        trackName: trackName,
                        artistName: artistName,
                        albumName: albumName,
                        durationMs: durationMs,
                    ) {
                        storeState(.loaded(fallback), for: trackId)
                        Task.detached(priority: .utility) {
                            await SmartLyricsDiskCache.shared.save(lyrics: fallback, for: trackId)
                        }
                        inFlight[trackId] = nil
                        return
                    }
                } catch {
                    debugLog("LyricsStore", "LRCLIB fallback failed for \(trackId): \(error)")
                    if spotifyFailed {
                        storeState(.failed(error.localizedDescription), for: trackId)
                        inFlight[trackId] = nil
                        return
                    }
                }
            }

            if spotifyFailed {
                storeState(.failed(String(localized: "lyrics.load_failed")), for: trackId)
            } else {
                storeState(.unavailable, for: trackId)
                Task.detached(priority: .utility) {
                    await SmartLyricsDiskCache.shared.saveUnavailable(trackId: trackId)
                }
            }
            inFlight[trackId] = nil
        }
        inFlight[trackId] = task
        await task.value
    }
}

// MARK: - LRCLIB Fallback Client

private nonisolated struct LRCLIBRecord: Decodable, Sendable {
    let syncedLyrics: String?
    let plainLyrics: String?
    let duration: Double?
    let instrumental: Bool?
}

private nonisolated enum LRCLIBClient {
    static func fetchLyrics(
        trackId: String,
        trackName: String,
        artistName: String,
        albumName: String?,
        durationMs: Int,
    ) async throws -> TrackLyrics? {
        if let exact = try await getExact(
            trackName: trackName,
            artistName: artistName,
            albumName: albumName,
            durationMs: durationMs,
        ) {
            return buildTrackLyrics(from: exact, trackId: trackId)
        }

        if let searched = try await searchBest(
            trackName: trackName,
            artistName: artistName,
            durationMs: durationMs,
        ) {
            return buildTrackLyrics(from: searched, trackId: trackId)
        }

        return nil
    }

    private static func getExact(
        trackName: String,
        artistName: String,
        albumName: String?,
        durationMs: Int,
    ) async throws -> LRCLIBRecord? {
        var components = URLComponents(string: "https://lrclib.net/api/get")
        var items = [
            URLQueryItem(name: "track_name", value: trackName),
            URLQueryItem(name: "artist_name", value: artistName),
        ]
        if let albumName, !albumName.isEmpty {
            items.append(URLQueryItem(name: "album_name", value: albumName))
        }
        if durationMs > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int((Double(durationMs) / 1000.0).rounded()))))
        }
        components?.queryItems = items
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue("Glidify/\(DeviceInfo.appVersion) (https://github.com/qupe/Glidify)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(LRCLIBRecord.self, from: data)
    }

    private static func searchBest(
        trackName: String,
        artistName: String,
        durationMs: Int,
    ) async throws -> LRCLIBRecord? {
        var components = URLComponents(string: "https://lrclib.net/api/search")
        components?.queryItems = [
            URLQueryItem(name: "track_name", value: trackName),
            URLQueryItem(name: "artist_name", value: artistName),
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue("Glidify/\(DeviceInfo.appVersion) (https://github.com/qupe/Glidify)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        let results = try JSONDecoder().decode([LRCLIBRecord].self, from: data)
        let targetSec = Double(durationMs) / 1000.0
        let candidates = results.filter { record in
            guard record.instrumental != true else { return false }
            let hasText = !(record.syncedLyrics ?? "").isEmpty || !(record.plainLyrics ?? "").isEmpty
            guard hasText else { return false }
            if targetSec > 0, let dur = record.duration {
                return abs(dur - targetSec) <= 10.0
            }
            return true
        }
        return candidates.first(where: { !($0.syncedLyrics ?? "").isEmpty }) ?? candidates.first
    }

    private static func buildTrackLyrics(from record: LRCLIBRecord, trackId: String) -> TrackLyrics? {
        guard record.instrumental != true else { return nil }
        if let synced = record.syncedLyrics, !synced.isEmpty {
            let parsed = parseLRC(synced)
            let timed = KaraokeTimingBuilder.buildLines(from: parsed, isSynced: true, defaultRtl: false)
            if !timed.isEmpty {
                return TrackLyrics(
                    trackId: trackId,
                    lines: timed,
                    isSynced: true,
                    isRtlLanguage: timed.first?.isRtl ?? false,
                    providerName: "LRCLIB",
                )
            }
        }
        if let plain = record.plainLyrics, !plain.isEmpty {
            let rawLines = plain
                .components(separatedBy: .newlines)
                .map { SpclientLyricLine(startTimeMs: 0, endTimeMs: 0, words: $0) }
            let built = KaraokeTimingBuilder.buildLines(from: rawLines, isSynced: false, defaultRtl: false)
            if !built.isEmpty {
                return TrackLyrics(
                    trackId: trackId,
                    lines: built,
                    isSynced: false,
                    isRtlLanguage: built.first?.isRtl ?? false,
                    providerName: "LRCLIB",
                )
            }
        }
        return nil
    }

    private static func parseLRC(_ lrc: String) -> [SpclientLyricLine] {
        let regex = /\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]/
        var parsed: [SpclientLyricLine] = []

        for rawLine in lrc.components(separatedBy: .newlines) {
            let matches = rawLine.matches(of: regex)
            guard !matches.isEmpty else { continue }
            let lastEnd = matches.last?.range.upperBound ?? rawLine.startIndex
            let text = String(rawLine[lastEnd...]).trimmingCharacters(in: .whitespaces)
            for match in matches {
                let mins = Int(match.1) ?? 0
                let secs = Int(match.2) ?? 0
                let fracStr = match.3.map(String.init) ?? "0"
                let ms: Int = switch fracStr.count {
                case 1: (Int(fracStr) ?? 0) * 100
                case 2: (Int(fracStr) ?? 0) * 10
                default: Int(fracStr.prefix(3)) ?? 0
                }
                let totalMs = (mins * 60 + secs) * 1000 + ms
                parsed.append(SpclientLyricLine(startTimeMs: totalMs, endTimeMs: 0, words: text))
            }
        }
        return parsed.sorted { $0.startTimeMs < $1.startTimeMs }
    }
}
