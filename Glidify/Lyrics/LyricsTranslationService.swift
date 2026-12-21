//
//  LyricsTranslationService.swift
//  Spotifly
//
//  Shared lyrics intelligence preferences, smart Russian volume estimator, persistent cache,
//  and optimized Apple macOS offline Translation (with batched MyMemory fallback).
//

import CoreServices
import Foundation
import NaturalLanguage
import Observation
@preconcurrency import Translation

@MainActor
@Observable
final class LyricsPreferences {
    static let shared = LyricsPreferences()

    private enum Keys {
        static let geniusTranslateToRussian = "lyricsGeniusTranslateToRussian"
        static let dualSubtitlesEnabled = "lyricsDualSubtitlesEnabled"
        static let globalOffsetMs = "lyricsGlobalOffsetMs.v1"
        static let perTrackOffsetsMs = "lyricsPerTrackOffsetsMs.v1"
    }

    static let minOffsetMs = -10_000
    static let maxOffsetMs = 10_000
    static let minGlobalOffsetMs = -5_000
    static let maxGlobalOffsetMs = 5_000

    var geniusTranslateToRussian: Bool {
        didSet { UserDefaults.standard.set(geniusTranslateToRussian, forKey: Keys.geniusTranslateToRussian) }
    }

    var dualSubtitlesEnabled: Bool {
        didSet { UserDefaults.standard.set(dualSubtitlesEnabled, forKey: Keys.dualSubtitlesEnabled) }
    }

    /// Global default lyric timing offset (milliseconds). Positive shifts lyrics earlier.
    var globalOffsetMs: Int {
        didSet {
            let clamped = max(Self.minGlobalOffsetMs, min(Self.maxGlobalOffsetMs, globalOffsetMs))
            if globalOffsetMs != clamped {
                globalOffsetMs = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Keys.globalOffsetMs)
        }
    }

    /// Individual lyric sync offsets (milliseconds) keyed by track ID, added on top of `globalOffsetMs`.
    private(set) var perTrackOffsetsMs: [String: Int]

    private init() {
        let defaults = UserDefaults.standard
        geniusTranslateToRussian = defaults.object(forKey: Keys.geniusTranslateToRussian) as? Bool ?? true
        dualSubtitlesEnabled = defaults.object(forKey: Keys.dualSubtitlesEnabled) as? Bool ?? false
        globalOffsetMs = max(
            Self.minGlobalOffsetMs,
            min(Self.maxGlobalOffsetMs, defaults.integer(forKey: Keys.globalOffsetMs)),
        )
        if let data = defaults.data(forKey: Keys.perTrackOffsetsMs),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data)
        {
            perTrackOffsetsMs = decoded
        } else {
            perTrackOffsetsMs = [:]
        }
    }

    /// Effective offset for a track (global default + per-track fine-tuning).
    func offsetMs(for trackId: String?) -> Int {
        globalOffsetMs + perTrackOffsetMs(for: trackId)
    }

    func perTrackOffsetMs(for trackId: String?) -> Int {
        guard let trackId, !trackId.isEmpty else { return 0 }
        return perTrackOffsetsMs[trackId] ?? 0
    }

    func setOffsetMs(_ ms: Int, for trackId: String?) {
        guard let trackId, !trackId.isEmpty else { return }
        let clamped = max(Self.minOffsetMs, min(Self.maxOffsetMs, ms))
        if clamped == 0 {
            perTrackOffsetsMs.removeValue(forKey: trackId)
        } else {
            perTrackOffsetsMs[trackId] = clamped
        }
        persistOffsets()
    }

    func adjustOffset(by deltaMs: Int, for trackId: String?) {
        setOffsetMs(perTrackOffsetMs(for: trackId) + deltaMs, for: trackId)
    }

    func resetOffset(for trackId: String?) {
        setOffsetMs(0, for: trackId)
    }

    func clearAllPerTrackOffsets() {
        perTrackOffsetsMs.removeAll()
        persistOffsets()
    }

    private func persistOffsets() {
        let defaults = UserDefaults.standard
        if perTrackOffsetsMs.isEmpty {
            defaults.removeObject(forKey: Keys.perTrackOffsetsMs)
        } else if let data = try? JSONEncoder().encode(perTrackOffsetsMs) {
            defaults.set(data, forKey: Keys.perTrackOffsetsMs)
        }
    }
}

/// Lightweight O(n) estimator that approximates Russian dual-subtitle width and line count from
/// the English source text so skeletons closely match final rendered dimensions.
enum LyricsTranslationEstimator {
    static func estimateLineWidths(
        for sourceText: String,
        maxWidth: CGFloat,
        fontSize: CGFloat,
    ) -> [CGFloat] {
        let trimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let charCount = max(trimmed.count, 1)
        var wordCount = 0
        var inWord = false
        for scalar in trimmed.unicodeScalars {
            let isSpace = CharacterSet.whitespacesAndNewlines.contains(scalar)
            if !isSpace, !inWord {
                wordCount += 1
                inWord = true
            } else if isSpace {
                inWord = false
            }
        }

        let avgWordLen = Double(charCount) / Double(max(wordCount, 1))
        // Short function-word English phrases expand more in Russian (~1.22x) than Latinate terms (~1.07x).
        let expansion: Double = if avgWordLen < 4.3 {
            1.22
        } else if avgWordLen > 6.5 {
            1.07
        } else {
            1.15
        }

        let estimatedChars = Double(charCount) * expansion
        let glyphAdvance = Double(fontSize) * 0.56
        let estimatedTotalWidth = max(Double(fontSize) * 3.2, estimatedChars * glyphAdvance)

        let usableWidth = max(Double(maxWidth), Double(fontSize) * 6.0)
        if estimatedTotalWidth <= usableWidth * 0.92 {
            return [CGFloat(min(usableWidth * 0.94, estimatedTotalWidth))]
        }

        let lineCount = min(3, max(2, Int(ceil(estimatedTotalWidth / usableWidth))))
        let variation = Double(abs(trimmed.hashValue % 9)) / 100.0
        var widths: [CGFloat] = []
        widths.reserveCapacity(lineCount)

        for index in 0 ..< lineCount {
            if index < lineCount - 1 {
                let fraction = 0.88 + (index.isMultiple(of: 2) ? variation : -variation * 0.5)
                widths.append(CGFloat(usableWidth * min(0.96, max(0.80, fraction))))
            } else {
                let remainder = estimatedTotalWidth - Double(lineCount - 1) * usableWidth * 0.90
                let tail = max(usableWidth * 0.30, min(usableWidth * 0.86, remainder))
                widths.append(CGFloat(tail))
            }
        }
        return widths
    }

    static func estimateHeight(
        translatedText: String?,
        sourceText: String,
        maxWidth: CGFloat,
        fontSize: CGFloat,
        lineHeight: CGFloat,
    ) -> CGFloat {
        let lines: Int
        if let translatedText, !translatedText.isEmpty {
            let estimatedWidth = Double(translatedText.count) * Double(fontSize) * 0.56
            let usable = max(Double(maxWidth), Double(fontSize) * 6.0)
            lines = min(4, max(1, Int(ceil(estimatedWidth / (usable * 0.94)))))
        } else {
            lines = max(1, estimateLineWidths(for: sourceText, maxWidth: maxWidth, fontSize: fontSize).count)
        }
        return CGFloat(lines) * lineHeight
    }
}

/// Caches Russian translations of lyric lines & Genius annotations across memory + disk.
@MainActor
@Observable
final class LyricsTranslationStore {
    static let shared = LyricsTranslationStore()

    private(set) var lineTranslations: [String: String] = [:]
    private(set) var textTranslations: [String: String] = [:]
    private(set) var failedLines: Set<String> = []
    private(set) var activeSongTrackIds: Set<String> = []
    private(set) var applePackNeedsDownloadForSource: String?

    private var inFlightLines: Set<String> = []
    private var inFlightTexts: Set<String> = []
    private var lineOrder: [String] = []
    private var textOrder: [String] = []
    private var songBatchTasks: [String: Task<Void, Never>] = [:]
    private var diskSaveTask: Task<Void, Never>?

    private init() {
        guard CachePreferences.shared.isEnabled else { return }
        Task { [weak self] in
            guard let loaded = await LyricsTranslationDiskCache.shared.load() else { return }
            guard let self else { return }
            for (k, v) in loaded.lines where self.lineTranslations[k] == nil {
                self.lineTranslations[k] = v
            }
            if let order = loaded.lineOrder, !order.isEmpty {
                var seen = Set<String>()
                var merged = order.filter { self.lineTranslations[$0] != nil && seen.insert($0).inserted }
                for k in self.lineTranslations.keys where seen.insert(k).inserted {
                    merged.append(k)
                }
                self.lineOrder = merged
            } else {
                self.lineOrder = Array(self.lineTranslations.keys)
            }
            for (k, v) in loaded.texts where self.textTranslations[k] == nil {
                self.textTranslations[k] = v
            }
            if let order = loaded.textOrder, !order.isEmpty {
                var seen = Set<String>()
                var merged = order.filter { self.textTranslations[$0] != nil && seen.insert($0).inserted }
                for k in self.textTranslations.keys where seen.insert(k).inserted {
                    merged.append(k)
                }
                self.textOrder = merged
            } else {
                self.textOrder = Array(self.textTranslations.keys)
            }
        }
    }

    func clearDiskAndMemoryCache() {
        diskSaveTask?.cancel()
        diskSaveTask = nil
        lineTranslations.removeAll()
        textTranslations.removeAll()
        lineOrder.removeAll()
        textOrder.removeAll()
        failedLines.removeAll()
    }

    func pruneDiskCache(maxBytes: Int64, maxLines: Int, maxTexts: Int) async {
        guard CachePreferences.shared.isEnabled else { return }
        let pruned = await LyricsTranslationDiskCache.shared.prune(
            maxBytes: maxBytes,
            maxLines: maxLines,
            maxTexts: maxTexts,
        )
        if let pruned {
            lineTranslations = pruned.lines
            textTranslations = pruned.texts
            lineOrder = pruned.lineOrder ?? Array(pruned.lines.keys)
            textOrder = pruned.textOrder ?? Array(pruned.texts.keys)
        }
    }

    private func touchLineLRU(_ key: String) {
        if let idx = lineOrder.firstIndex(of: key) {
            if idx != lineOrder.count - 1 {
                lineOrder.remove(at: idx)
                lineOrder.append(key)
            }
        } else {
            lineOrder.append(key)
        }
    }

    private func touchTextLRU(_ key: String) {
        if let idx = textOrder.firstIndex(of: key) {
            if idx != textOrder.count - 1 {
                textOrder.remove(at: idx)
                textOrder.append(key)
            }
        } else {
            textOrder.append(key)
        }
    }

    nonisolated static func isLikelyRussian(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        if recognizer.dominantLanguage == .russian {
            return true
        }
        let cyrillicCount = trimmed.unicodeScalars.filter { (0x0400 ... 0x04FF).contains($0.value) }.count
        return cyrillicCount * 2 > max(trimmed.count, 1)
    }

    nonisolated static func detectLanguageCode(_ text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let lang = recognizer.dominantLanguage else { return "en" }
        switch lang {
        case .russian: return "ru"
        case .spanish: return "es"
        case .french: return "fr"
        case .german: return "de"
        case .italian: return "it"
        case .portuguese: return "pt"
        case .japanese: return "ja"
        case .korean: return "ko"
        case .simplifiedChinese, .traditionalChinese: return "zh"
        case .ukrainian: return "uk"
        case .polish: return "pl"
        case .turkish: return "tr"
        default: return "en"
        }
    }

    func translation(forLineText text: String) -> String? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return lineTranslations[key]
    }

    /// Zero-allocation Unicode script check safe to call in SwiftUI view bodies.
    nonisolated static func isLikelyRussianFast(_ text: String) -> Bool {
        var cyrillic = 0
        var letters = 0
        for scalar in text.unicodeScalars {
            if (0x0400 ... 0x04FF).contains(scalar.value) {
                cyrillic += 1
                letters += 1
            } else if CharacterSet.letters.contains(scalar) {
                letters += 1
            }
        }
        return letters > 0 && cyrillic * 2 > letters
    }

    func shouldShowDualSkeleton(for text: String) -> Bool {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !Self.isLikelyRussianFast(key) else { return false }
        return lineTranslations[key] == nil && !failedLines.contains(key)
    }

    func isLinePendingTranslation(_ text: String, trackId: String?) -> Bool {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !Self.isLikelyRussianFast(key) else { return false }
        if lineTranslations[key] != nil || failedLines.contains(key) {
            return false
        }
        if inFlightLines.contains(key) {
            return true
        }
        if let trackId, activeSongTrackIds.contains(trackId) {
            return true
        }
        return false
    }

    func translatedAnnotation(forKey key: String) -> String? {
        textTranslations[key]
    }

    func markApplePackInstalled(sourceCode: String) {
        if applePackNeedsDownloadForSource == sourceCode {
            applePackNeedsDownloadForSource = nil
        }
        Task {
            await LyricsTranslatorBackend.shared.invalidateAvailability(from: sourceCode, to: "ru")
        }
    }

    func ensureLineTranslated(_ text: String, sourceHint: String? = nil) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Self.isLikelyRussianFast(trimmed) else { return nil }
        if let cached = lineTranslations[trimmed] {
            touchLineLRU(trimmed)
            return cached
        }
        if inFlightLines.contains(trimmed) {
            for _ in 0 ..< 30 {
                try? await Task.sleep(for: .milliseconds(60))
                if let cached = lineTranslations[trimmed] { return cached }
                if !inFlightLines.contains(trimmed) { break }
            }
            return lineTranslations[trimmed]
        }

        inFlightLines.insert(trimmed)
        defer { inFlightLines.remove(trimmed) }

        let langCode = sourceHint ?? Self.detectLanguageCode(trimmed)
        if let translated = await LyricsTranslatorBackend.shared.translate(trimmed, from: langCode, to: "ru") {
            failedLines.remove(trimmed)
            lineTranslations[trimmed] = translated
            touchLineLRU(trimmed)
            scheduleDiskPersist()
            return translated
        }
        failedLines.insert(trimmed)
        return nil
    }

    func ensureSongTranslated(trackId: String, lines: [TimedLyricLine], priorityIndex: Int? = nil) {
        guard songBatchTasks[trackId] == nil else { return }

        let indexedTranslatable = lines.enumerated().compactMap { index, line -> (index: Int, text: String)? in
            guard !line.isInstrumental else { return nil }
            let trimmed = line.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !Self.isLikelyRussianFast(trimmed) else { return nil }
            return (index, trimmed)
        }
        guard !indexedTranslatable.isEmpty else { return }

        // Deduplicate lines while keeping the earliest occurrence index for priority ordering.
        var seen = Set<String>()
        let uniqueIndexed = indexedTranslatable.filter { seen.insert($0.text).inserted }
        let sample = uniqueIndexed.prefix(6).map(\.text).joined(separator: " ")
        let sourceHint = Self.detectLanguageCode(sample)
        guard sourceHint != "ru" else { return }

        let pendingIndexed = uniqueIndexed.filter { lineTranslations[$0.text] == nil }
        guard !pendingIndexed.isEmpty else { return }

        let orderedPending = Self.prioritize(pendingIndexed, around: priorityIndex ?? 0)
        for item in orderedPending {
            failedLines.remove(item)
        }

        activeSongTrackIds.insert(trackId)
        songBatchTasks[trackId] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.songBatchTasks[trackId] = nil
                self.activeSongTrackIds.remove(trackId)
            }

            let status = await LyricsTranslatorBackend.shared.availabilityStatus(from: sourceHint, to: "ru")
            if status == .supported {
                self.applePackNeedsDownloadForSource = sourceHint
            } else if status == .installed, self.applePackNeedsDownloadForSource == sourceHint {
                self.applePackNeedsDownloadForSource = nil
            }

            // Fast path: stream on-device Apple Translation wave-by-wave starting at priority lines.
            if status == .installed {
                let firstWaveCount = min(12, orderedPending.count)
                let firstWave = Array(orderedPending[..<firstWaveCount])
                let remainder = Array(orderedPending[firstWaveCount...])

                let firstOk = await self.streamOnDevice(firstWave, sourceHint: sourceHint)
                if !remainder.isEmpty, !Task.isCancelled, firstOk {
                    for start in stride(from: 0, to: remainder.count, by: 20) {
                        if Task.isCancelled { return }
                        let chunk = Array(remainder[start ..< min(start + 20, remainder.count)])
                        _ = await self.streamOnDevice(chunk, sourceHint: sourceHint)
                    }
                }
                if firstOk {
                    self.markRemainingFailedIfUntranslated(orderedPending)
                    self.scheduleDiskPersist()
                    return
                }
            }

            // Online fallback: batched MyMemory requests (up to ~380 chars per request) for 4-6x speedup.
            let batches = Self.packBatches(orderedPending, maxBatchChars: 380)
            for batch in batches {
                if Task.isCancelled { return }
                let translatedMap = await LyricsTranslatorBackend.shared.translateBatchFallback(
                    batch,
                    from: sourceHint,
                    to: "ru",
                )
                let span = PerfProbe.beginSpan("Lyrics.translateBatch", detail: "\(translatedMap.count) lines")
                if !translatedMap.isEmpty {
                    var nextFailed = self.failedLines
                    var nextTranslations = self.lineTranslations
                    for (orig, ru) in translatedMap {
                        nextFailed.remove(orig)
                        nextTranslations[orig] = ru
                        self.touchLineLRU(orig)
                    }
                    self.failedLines = nextFailed
                    self.lineTranslations = nextTranslations
                }
                PerfProbe.endSpan(span)
            }
            self.markRemainingFailedIfUntranslated(orderedPending)
            self.scheduleDiskPersist()
        }
    }

    private func streamOnDevice(_ lines: [String], sourceHint: String) async -> Bool {
        guard !lines.isEmpty else { return true }
        var pendingBuffer: [(String, String)] = []
        let ok = await LyricsTranslatorBackend.shared.streamBatchOnDevice(lines, from: sourceHint, to: "ru") { [weak self] orig, ru in
            guard let self else { return }
            pendingBuffer.append((orig, ru))
            if pendingBuffer.count >= 6 {
                let batch = pendingBuffer
                pendingBuffer.removeAll(keepingCapacity: true)
                var nextFailed = self.failedLines
                var nextTranslations = self.lineTranslations
                for (o, r) in batch {
                    nextFailed.remove(o)
                    nextTranslations[o] = r
                    self.touchLineLRU(o)
                }
                self.failedLines = nextFailed
                self.lineTranslations = nextTranslations
            }
        }
        if !pendingBuffer.isEmpty {
            var nextFailed = failedLines
            var nextTranslations = lineTranslations
            for (o, r) in pendingBuffer {
                nextFailed.remove(o)
                nextTranslations[o] = r
                touchLineLRU(o)
            }
            failedLines = nextFailed
            lineTranslations = nextTranslations
        }
        return ok
    }

    private func markRemainingFailedIfUntranslated(_ lines: [String]) {
        let missing = lines.filter { lineTranslations[$0] == nil }
        guard !missing.isEmpty else { return }
        var nextFailed = failedLines
        for line in missing {
            nextFailed.insert(line)
        }
        failedLines = nextFailed
    }

    private nonisolated static func prioritize(
        _ items: [(index: Int, text: String)],
        around pivot: Int,
    ) -> [String] {
        // Order: upcoming lines near pivot, slightly preceding lines, rest forward, then earlier lines.
        let sorted = items.sorted { lhs, rhs in
            let lAhead = lhs.index >= pivot
            let rAhead = rhs.index >= pivot
            let lDist = abs(lhs.index - pivot)
            let rDist = abs(rhs.index - pivot)

            let lNear = lDist <= 10
            let rNear = rDist <= 10
            if lNear != rNear { return lNear }
            if lAhead != rAhead, lNear { return lAhead }
            if lDist != rDist { return lDist < rDist }
            return lhs.index < rhs.index
        }
        return sorted.map(\.text)
    }

    private nonisolated static func packBatches(_ lines: [String], maxBatchChars: Int) -> [[String]] {
        var batches: [[String]] = []
        var current: [String] = []
        var currentLen = 0

        for line in lines {
            let lineCost = line.count + 8
            if !current.isEmpty, currentLen + lineCost > maxBatchChars || current.count >= 6 {
                batches.append(current)
                current = [line]
                currentLen = lineCost
            } else {
                current.append(line)
                currentLen += lineCost
            }
        }
        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    func ensureLongTextTranslated(_ text: String, cacheKey: String) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if Self.isLikelyRussianFast(trimmed) { return trimmed }
        if let cached = textTranslations[cacheKey] { return cached }
        if inFlightTexts.contains(cacheKey) {
            for _ in 0 ..< 40 {
                try? await Task.sleep(for: .milliseconds(75))
                if let cached = textTranslations[cacheKey] { return cached }
                if !inFlightTexts.contains(cacheKey) { break }
            }
            return textTranslations[cacheKey]
        }

        inFlightTexts.insert(cacheKey)
        defer { inFlightTexts.remove(cacheKey) }

        let sourceHint = Self.detectLanguageCode(trimmed)
        let pieces = Self.splitBySentences(trimmed, maxChunkLength: 420)
        var results = Array<String?>(repeating: nil, count: pieces.count)

        await withTaskGroup(of: (Int, String?).self) { group in
            for (index, piece) in pieces.enumerated() {
                group.addTask {
                    let translated = await LyricsTranslatorBackend.shared.translate(piece, from: sourceHint, to: "ru")
                    return (index, translated)
                }
            }
            for await (index, translated) in group {
                results[index] = translated ?? pieces[index]
            }
        }

        let combined = results.compactMap(\.self).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if !combined.isEmpty {
            textTranslations[cacheKey] = combined
            touchTextLRU(cacheKey)
            scheduleDiskPersist()
            return combined
        }
        return nil
    }

    private nonisolated static func splitBySentences(_ text: String, maxChunkLength: Int) -> [String] {
        guard text.count > maxChunkLength else { return [text] }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text

        var sentences: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex ..< text.endIndex) { range, _ in
            let slice = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !slice.isEmpty { sentences.append(slice) }
            return true
        }
        if sentences.isEmpty {
            sentences = [text]
        }

        var chunks: [String] = []
        var current = ""
        for sentence in sentences {
            if sentence.count > maxChunkLength {
                if !current.isEmpty {
                    chunks.append(current)
                    current = ""
                }
                chunks.append(contentsOf: splitWords(sentence, maxChunkLength: maxChunkLength))
            } else if current.isEmpty {
                current = sentence
            } else if current.count + 1 + sentence.count <= maxChunkLength {
                current += " " + sentence
            } else {
                chunks.append(current)
                current = sentence
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private nonisolated static func splitWords(_ text: String, maxChunkLength: Int) -> [String] {
        let words = text.split(separator: " ")
        var chunks: [String] = []
        var current = ""
        for word in words {
            if current.isEmpty {
                current = String(word)
            } else if current.count + 1 + word.count <= maxChunkLength {
                current += " " + word
            } else {
                chunks.append(current)
                current = String(word)
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private func scheduleDiskPersist() {
        guard CachePreferences.shared.isEnabled else { return }
        diskSaveTask?.cancel()
        let linesSnapshot = lineTranslations
        let textsSnapshot = textTranslations
        let lineOrderSnapshot = lineOrder
        let textOrderSnapshot = textOrder
        let budget = CachePreferences.shared.budget
        diskSaveTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, CachePreferences.shared.isEnabled else { return }
            await LyricsTranslationDiskCache.shared.save(
                lines: linesSnapshot,
                texts: textsSnapshot,
                lineOrder: lineOrderSnapshot,
                textOrder: textOrderSnapshot,
                maxBytes: budget.translationsBytes,
                maxLines: budget.translationsMaxLines,
                maxTexts: budget.translationsMaxTexts,
            )
        }
    }
}

// MARK: - On-Device & Fallback Backend

private actor LyricsTranslatorBackend {
    static let shared = LyricsTranslatorBackend()

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    private var availabilityCache: [String: LanguageAvailability.Status] = [:]
    private var installedSessions: [String: TranslationSession] = [:]
    private var preparedSessionKeys: Set<String> = []

    func invalidateAvailability(from sourceCode: String, to targetCode: String) {
        let key = "\(sourceCode)->\(targetCode)"
        availabilityCache.removeValue(forKey: key)
        installedSessions.removeValue(forKey: key)
        preparedSessionKeys.remove(key)
    }

    func availabilityStatus(from sourceCode: String, to targetCode: String) async -> LanguageAvailability.Status {
        let key = "\(sourceCode)->\(targetCode)"
        if let cached = availabilityCache[key] {
            return cached
        }
        let sourceLang = Locale.Language(identifier: sourceCode)
        let targetLang = Locale.Language(identifier: targetCode)
        let status = await LanguageAvailability().status(from: sourceLang, to: targetLang)
        availabilityCache[key] = status
        return status
    }

    private func warmInstalledSession(from sourceCode: String, to targetCode: String) async -> TranslationSession? {
        let status = await availabilityStatus(from: sourceCode, to: targetCode)
        guard status == .installed else { return nil }

        let key = "\(sourceCode)->\(targetCode)"
        let translationSession: TranslationSession
        if let cached = installedSessions[key] {
            translationSession = cached
        } else {
            let sourceLang = Locale.Language(identifier: sourceCode)
            let targetLang = Locale.Language(identifier: targetCode)
            let created = TranslationSession(installedSource: sourceLang, target: targetLang)
            installedSessions[key] = created
            translationSession = created
        }

        if !preparedSessionKeys.contains(key) {
            preparedSessionKeys.insert(key)
            try? await translationSession.prepareTranslation()
        }
        return translationSession
    }

    func warmUpEnglishToRussianIfInstalled() async {
        _ = await warmInstalledSession(from: "en", to: "ru")
    }

    func streamBatchOnDevice(
        _ texts: [String],
        from sourceCode: String,
        to targetCode: String,
        onLineTranslated: @MainActor @Sendable (String, String) -> Void,
    ) async -> Bool {
        guard let translationSession = await warmInstalledSession(from: sourceCode, to: targetCode) else {
            return false
        }
        let requests = texts.enumerated().map { idx, str in
            TranslationSession.Request(sourceText: str, clientIdentifier: String(idx))
        }
        do {
            for try await response in translationSession.translate(batch: requests) {
                let target = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !target.isEmpty {
                    let orig = response.sourceText
                    await onLineTranslated(orig, target)
                }
            }
            return true
        } catch {
            return false
        }
    }

    func translate(_ text: String, from sourceCode: String, to targetCode: String) async -> String? {
        if let translationSession = await warmInstalledSession(from: sourceCode, to: targetCode),
           let response = try? await translationSession.translate(text)
        {
            let out = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !out.isEmpty, out.caseInsensitiveCompare(text) != .orderedSame {
                return out
            }
        }

        if let gtx = await translateViaGoogleGTX(text, from: sourceCode, to: targetCode) {
            return gtx
        }

        return await translateViaMyMemory(text, from: sourceCode, to: targetCode)
    }

    /// Instant word/snippet translator that never blocks on cold `prepareTranslation()` (7s),
    /// using an already-warmed on-device session if ready or fast Google GTX + MyMemory.
    func translateWithoutColdBlock(_ text: String, from sourceCode: String, to targetCode: String) async -> String? {
        let key = "\(sourceCode)->\(targetCode)"
        if preparedSessionKeys.contains(key),
           let cachedSession = installedSessions[key],
           let response = try? await cachedSession.translate(text)
        {
            let out = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !out.isEmpty, out.caseInsensitiveCompare(text) != .orderedSame {
                return out
            }
        }

        if let gtx = await translateViaGoogleGTX(text, from: sourceCode, to: targetCode) {
            return gtx
        }

        return await translateViaMyMemory(text, from: sourceCode, to: targetCode)
    }

    private func translateViaGoogleGTX(_ text: String, from sourceCode: String, to targetCode: String) async -> String? {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        let src = sourceCode == targetCode ? "auto" : sourceCode
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: src),
            URLQueryItem(name: "tl", value: targetCode),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.assumesHTTP3Capable = false
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent",
        )
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  let sentences = json.first as? [Any]
            else { return nil }

            let joined = sentences.compactMap { entry -> String? in
                guard let tuple = entry as? [Any], let piece = tuple.first as? String else { return nil }
                return piece
            }.joined().trimmingCharacters(in: .whitespacesAndNewlines)

            guard !joined.isEmpty, joined.caseInsensitiveCompare(text) != .orderedSame else {
                return nil
            }
            return joined
        } catch {
            return nil
        }
    }

    /// Batches multiple short lines into one MyMemory call via indexed line markers, falling back
    /// to per-line parallel requests if marker alignment fails.
    func translateBatchFallback(_ lines: [String], from sourceCode: String, to targetCode: String) async -> [String: String] {
        guard !lines.isEmpty else { return [:] }
        if lines.count == 1, let single = lines.first {
            if let ru = await translateViaMyMemory(single, from: sourceCode, to: targetCode) {
                return [single: ru]
            }
            return [:]
        }

        let taggedPayload = lines.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n")
        if let translatedBlock = await translateViaMyMemory(taggedPayload, from: sourceCode, to: targetCode) {
            let parsed = Self.parseTaggedBatch(translatedBlock, expectedCount: lines.count)
            if parsed.count == lines.count {
                var result: [String: String] = [:]
                for (index, orig) in lines.enumerated() {
                    if let ru = parsed[index + 1], !ru.isEmpty {
                        result[orig] = ru
                    }
                }
                if result.count == lines.count {
                    return result
                }
            }
        }

        // Per-line parallel fallback if batch markers were altered by MT.
        var fallback: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for line in lines {
                group.addTask {
                    let ru = await self.translateViaMyMemory(line, from: sourceCode, to: targetCode)
                    return (line, ru)
                }
            }
            for await (orig, ru) in group {
                if let ru { fallback[orig] = ru }
            }
        }
        return fallback
    }

    private nonisolated static func parseTaggedBatch(_ output: String, expectedCount: Int) -> [Int: String] {
        var result: [Int: String] = [:]
        let rawLines = output.split(whereSeparator: \.isNewline).map(String.init)
        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("["),
                  let closeIdx = trimmed.firstIndex(of: "]"),
                  let num = Int(trimmed[trimmed.index(after: trimmed.startIndex) ..< closeIdx].trimmingCharacters(in: .whitespaces))
            else { continue }
            guard (1 ... expectedCount).contains(num) else { continue }
            let body = String(trimmed[trimmed.index(after: closeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                result[num] = body
            }
        }
        return result
    }

    private func translateViaMyMemory(_ text: String, from sourceCode: String, to targetCode: String) async -> String? {
        var components = URLComponents(string: "https://api.mymemory.translated.net/get")
        let src = sourceCode == targetCode ? "en" : sourceCode
        components?.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "\(src)|\(targetCode)"),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.assumesHTTP3Capable = false
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent",
        )
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(MyMemoryResponse.self, from: data)
            if decoded.quotaFinished == true { return nil }
            guard let translated = decoded.responseData?.translatedText?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !translated.isEmpty,
                translated.caseInsensitiveCompare(text) != .orderedSame
            else { return nil }
            return translated
        } catch {
            return nil
        }
    }

    func fetchMyMemoryVariants(_ text: String, from sourceCode: String, to targetCode: String) async -> (primary: String?, variants: [String], usagePairs: [(source: String, translation: String)]) {
        var components = URLComponents(string: "https://api.mymemory.translated.net/get")
        let src = sourceCode == targetCode ? "en" : sourceCode
        components?.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "\(src)|\(targetCode)"),
        ]
        guard let url = components?.url else { return (nil, [], []) }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.assumesHTTP3Capable = false

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                return (nil, [], [])
            }
            let decoded = try JSONDecoder().decode(MyMemoryResponse.self, from: data)
            if decoded.quotaFinished == true { return (nil, [], []) }

            let primary = decoded.responseData?.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines)
            var variants: [String] = []
            var seenVariants = Set<String>()
            var usagePairs: [(source: String, translation: String)] = []
            var seenPairs = Set<String>()

            if let primary, !primary.isEmpty, primary.caseInsensitiveCompare(text) != .orderedSame {
                seenVariants.insert(primary.lowercased())
                variants.append(primary)
            }

            let lowerWord = text.lowercased()
            for match in decoded.matches ?? [] {
                guard let seg = match.segment?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let tr = match.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !seg.isEmpty, !tr.isEmpty,
                      seg.caseInsensitiveCompare(tr) != .orderedSame
                else { continue }

                let wordCount = seg.split(whereSeparator: \.isWhitespace).count
                if seg.caseInsensitiveCompare(text) == .orderedSame || wordCount == 1 {
                    let key = tr.lowercased()
                    if seenVariants.insert(key).inserted, variants.count < 4 {
                        variants.append(tr)
                    }
                } else if wordCount >= 2 && wordCount <= 9, seg.lowercased().contains(lowerWord) {
                    let key = seg.lowercased()
                    if seenPairs.insert(key).inserted, usagePairs.count < 3 {
                        usagePairs.append((seg, tr))
                    }
                }
            }
            return (variants.first ?? primary, variants, usagePairs)
        } catch {
            return (nil, [], [])
        }
    }
}

// MARK: - Word Dictionary & Learning Breakdown

nonisolated struct WordUsageExample: Sendable, Equatable, Identifiable {
    let id: String
    let english: String
    let russian: String?
}

nonisolated struct WordSense: Sendable, Equatable, Identifiable {
    let id: String
    let partOfSpeech: String
    let definitionEn: String
    let definitionRu: String?
    let example: WordUsageExample?
    let synonyms: [String]
}

nonisolated struct WordInsightResult: Sendable, Equatable {
    let token: String
    let lookupWord: String
    let lemma: String?
    let phonetic: String?
    let contextualPOS: String?
    let translations: [String]
    let senses: [WordSense]
    let corpusExamples: [WordUsageExample]
}

@MainActor
@Observable
final class WordInsightStore {
    static let shared = WordInsightStore()

    private(set) var cache: [String: WordInsightResult] = [:]
    private(set) var loadingKeys: Set<String> = []
    private(set) var failedKeys: Set<String> = []

    private init() {}

    func invalidateAll() {
        cache.removeAll()
        failedKeys.removeAll()
    }

    static func cacheKey(word: String, line: String) -> String {
        let context = Self.analyzeTokenInLine(word: word, line: line)
        return "\(word.lowercased())|\(context.lemma ?? "")|\(context.posRaw ?? "")"
    }

    func result(for word: String, inLine line: String) -> WordInsightResult? {
        cache[Self.cacheKey(word: word, line: line)]
    }

    func isLoading(word: String, inLine line: String) -> Bool {
        loadingKeys.contains(Self.cacheKey(word: word, line: line))
    }

    func didFail(word: String, inLine line: String) -> Bool {
        failedKeys.contains(Self.cacheKey(word: word, line: line))
    }

    func lookupIfNeeded(word rawWord: String, inLine line: String, forceRetry: Bool = false) async {
        let clean = Self.sanitizeWord(rawWord)
        guard !clean.isEmpty else { return }
        let key = Self.cacheKey(word: clean, line: line)
        if !forceRetry && (cache[key] != nil || failedKeys.contains(key)) { return }
        if loadingKeys.contains(key) { return }

        failedKeys.remove(key)
        loadingKeys.insert(key)
        defer { loadingKeys.remove(key) }

        let context = Self.analyzeTokenInLine(word: clean, line: line)
        let built = await WordLookupBackend.shared.lookup(
            token: clean,
            lemma: context.lemma,
            posRaw: context.posRaw,
            posLocalizedRu: context.posRu,
        )
        if !built.translations.isEmpty || !built.senses.isEmpty {
            cache[key] = built
        } else {
            failedKeys.insert(key)
        }
    }

    nonisolated static func tokenizeWords(from line: String) -> [String] {
        line
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !sanitizeWord($0).isEmpty }
    }

    nonisolated static func sanitizeWord(_ raw: String) -> String {
        let trimSet = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'’")).inverted
        var cleaned = raw.trimmingCharacters(in: trimSet)
        if cleaned.hasPrefix("'") || cleaned.hasPrefix("’") {
            cleaned = String(cleaned.dropFirst())
        }
        if cleaned.hasSuffix("'") || cleaned.hasSuffix("’") {
            cleaned = String(cleaned.dropLast())
        }
        return cleaned
    }

    private nonisolated static func analyzeTokenInLine(word: String, line: String) -> (lemma: String?, posRaw: String?, posRu: String?) {
        let cleanLower = word.lowercased()
        let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
        tagger.string = line

        var matchedLemma: String?
        var matchedPOS: NLTag?

        let range = line.startIndex ..< line.endIndex
        tagger.enumerateTags(in: range, unit: .word, scheme: .lexicalClass, options: [.omitPunctuation, .omitWhitespace]) { tag, tokenRange in
            let tokenStr = String(line[tokenRange]).lowercased()
            if tokenStr == cleanLower || cleanLower.hasPrefix(tokenStr) || tokenStr.hasPrefix(cleanLower) {
                matchedPOS = tag
                let (lemmaTag, _) = tagger.tag(at: tokenRange.lowerBound, unit: .word, scheme: .lemma)
                if let lemmaValue = lemmaTag?.rawValue.trimmingCharacters(in: .whitespacesAndNewlines),
                   !lemmaValue.isEmpty,
                   lemmaValue.caseInsensitiveCompare(cleanLower) != .orderedSame
                {
                    matchedLemma = lemmaValue.lowercased()
                }
                return false
            }
            return true
        }

        let posRaw = matchedPOS?.rawValue.lowercased()
        let posRu = matchedPOS.flatMap { localizePOS($0) }
        return (matchedLemma, posRaw, posRu)
    }

    nonisolated static func localizePOS(_ tag: NLTag) -> String? {
        switch tag {
        case .noun: "сущ."
        case .verb: "глагол"
        case .adjective: "прил."
        case .adverb: "нареч."
        case .pronoun: "мест."
        case .preposition: "предлог"
        case .conjunction: "союз"
        case .determiner: "артикль"
        case .interjection: "межд."
        case .number: "числ."
        default: nil
        }
    }

    nonisolated static func localizePOSString(_ raw: String) -> String {
        switch raw.lowercased() {
        case "noun": "сущ."
        case "verb": "глагол"
        case "adjective": "прил."
        case "adverb": "нареч."
        case "pronoun": "мест."
        case "preposition": "предлог"
        case "conjunction": "союз"
        case "determiner": "артикль"
        case "interjection": "межд."
        case "exclamation": "межд."
        default: raw
        }
    }
}

private actor WordLookupBackend {
    static let shared = WordLookupBackend()

    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private static let contractionsMap: [String: String] = [
        "ain't": "be", "aren't": "be", "can't": "cannot", "couldn't": "could",
        "didn't": "do", "doesn't": "do", "don't": "do", "hadn't": "have",
        "hasn't": "have", "haven't": "have", "he'd": "he", "he'll": "will",
        "he's": "he", "i'd": "I", "i'll": "will", "i'm": "am", "i've": "have",
        "isn't": "be", "it'd": "it", "it'll": "will", "it's": "it",
        "let's": "let", "mightn't": "might", "mustn't": "must", "shan't": "shall",
        "she'd": "she", "she'll": "will", "she's": "she", "shouldn't": "should",
        "that's": "that", "there's": "there", "they'd": "they", "they'll": "will",
        "they're": "they", "they've": "have", "wasn't": "be", "we'd": "we",
        "we'll": "will", "we're": "we", "we've": "have", "weren't": "be",
        "what's": "what", "where's": "where", "who's": "who", "won't": "will",
        "wouldn't": "would", "you'd": "you", "you'll": "will", "you're": "you",
        "you've": "have", "gonna": "going", "wanna": "want", "gotta": "got",
        "tryna": "trying", "kinda": "kind", "sorta": "sort", "outta": "out",
        "lotta": "lot", "cuz": "because", "imma": "going", "ima": "going",
        "dunno": "know", "lemme": "let", "gimme": "give", "gotcha": "got",
        "ya": "you", "cause": "because",
    ]

    func lookup(token: String, lemma: String?, posRaw: String?, posLocalizedRu: String?) async -> WordInsightResult {
        let normalizedLower = token.lowercased().replacingOccurrences(of: "’", with: "'")
        let mappedBase = Self.contractionsMap[normalizedLower]
        let primaryQuery = normalizedLower
        let lemmaQuery = mappedBase ?? (lemma?.caseInsensitiveCompare(normalizedLower) != .orderedSame ? lemma : nil)

        // 1. Instant <1 ms local offline EN->RU FreeDict SQLite lookup when installed.
        if let offlineDict = await OfflineDictionaryDatabase.shared.lookup(
            primaryQuery: primaryQuery,
            mappedBase: mappedBase,
            lemmaQuery: lemmaQuery,
            matchingPOS: posRaw,
        ) {
            return WordInsightResult(
                token: token,
                lookupWord: offlineDict.lookupWord,
                lemma: lemmaQuery,
                phonetic: offlineDict.phonetic,
                contextualPOS: posLocalizedRu,
                translations: offlineDict.translations,
                senses: offlineDict.senses,
                corpusExamples: [],
            )
        }

        let dictCandidates = Array(NSOrderedSet(array: [
            normalizedLower.replacingOccurrences(of: "'", with: ""),
            lemma ?? "",
            mappedBase ?? "",
        ].filter { !$0.isEmpty })) as? [String] ?? [normalizedLower]

        async let gtxDict = fetchGoogleDictionary(query: mappedBase ?? primaryQuery, fallbackLemma: lemmaQuery)
        async let dictFetch = fetchDictionary(candidates: dictCandidates)
        async let fastRuWord = LyricsTranslatorBackend.shared.translateWithoutColdBlock(
            mappedBase ?? primaryQuery,
            from: "en",
            to: "ru",
        )
        async let fastRuLemma: String? = {
            if let lemmaQuery {
                return await LyricsTranslatorBackend.shared.translateWithoutColdBlock(lemmaQuery, from: "en", to: "ru")
            }
            return nil
        }()

        let google = await gtxDict
        let dictionary = await dictFetch
        let directWordRu = await fastRuWord
        let directLemmaRu = await fastRuLemma

        var translations: [String] = []
        var seen = Set<String>()
        for cand in [google.primary, directWordRu, directLemmaRu] + google.variants {
            guard let t = cand?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !t.isEmpty,
                  t.caseInsensitiveCompare(token) != .orderedSame,
                  t.caseInsensitiveCompare(lemmaQuery ?? "") != .orderedSame,
                  seen.insert(t.lowercased()).inserted
            else { continue }
            translations.append(t)
            if translations.count >= 5 { break }
        }

        // Last-resort backup: warm offline Apple session or MyMemory if both Google & warmed session yielded nothing.
        var corpusExamples: [WordUsageExample] = []
        if translations.isEmpty {
            if let offlineGuaranteed = await LyricsTranslatorBackend.shared.translate(
                mappedBase ?? lemmaQuery ?? primaryQuery,
                from: "en",
                to: "ru",
            ),
            offlineGuaranteed.caseInsensitiveCompare(token) != .orderedSame
            {
                translations.append(offlineGuaranteed)
            }
        }
        if translations.isEmpty {
            let myMemory = await LyricsTranslatorBackend.shared.fetchMyMemoryVariants(
                lemmaQuery ?? mappedBase ?? primaryQuery,
                from: "en",
                to: "ru",
            )
            for cand in [myMemory.primary] + myMemory.variants {
                guard let t = cand?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !t.isEmpty,
                      t.caseInsensitiveCompare(token) != .orderedSame,
                      seen.insert(t.lowercased()).inserted
                else { continue }
                translations.append(t)
                if translations.count >= 5 { break }
            }
            corpusExamples = myMemory.usagePairs.enumerated().map { idx, pair in
                WordUsageExample(id: "corpus-\(idx)", english: pair.source, russian: pair.translation)
            }
        }

        // Prioritize senses matching contextual POS when available, up to 3 senses.
        let orderedMeanings = Self.prioritizeMeanings(dictionary?.meanings ?? [], matchingPOS: posRaw)
        var rawSenses: [(id: String, pos: String, defEn: String, exampleEn: String?, synonyms: [String])] = []

        for meaning in orderedMeanings {
            let pos = meaning.partOfSpeech ?? ""
            for (idx, def) in (meaning.definitions ?? []).enumerated() {
                guard let defText = def.definition?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !defText.isEmpty
                else { continue }
                let ex = def.example?.trimmingCharacters(in: .whitespacesAndNewlines)
                let syns = Array(((def.synonyms ?? []) + (meaning.synonyms ?? [])).prefix(4))
                rawSenses.append((
                    id: "\(pos)-\(idx)",
                    pos: WordInsightStore.localizePOSString(pos),
                    defEn: defText,
                    exampleEn: ex?.isEmpty == false ? ex : nil,
                    synonyms: syns,
                ))
                if rawSenses.count >= 3 { break }
            }
            if rawSenses.count >= 3 { break }
        }

        // Instant offline macOS Oxford Dictionary fallback if DictionaryAPI had no entry.
        var fallbackPhonetic: String?
        if rawSenses.isEmpty, let offline = Self.lookupSystemDictionary(candidates: dictCandidates) {
            fallbackPhonetic = offline.phonetic
            if !offline.summary.isEmpty {
                rawSenses.append((
                    id: "dcs-0",
                    pos: posLocalizedRu ?? "",
                    defEn: offline.summary,
                    exampleEn: nil,
                    synonyms: [],
                ))
            }
        }

        // If dictionary had no example sentences, translate up to 2 Google usage examples instead.
        let fallbackExamplesEn: [String] = rawSenses.allSatisfy({ $0.exampleEn == nil })
            ? Array(google.examples.prefix(2))
            : []

        // Fast non-blocking parallel translation of definitions & examples.
        var translatedDefs: [String: String] = [:]
        var translatedExamples: [String: String] = [:]
        var translatedFallbackExamples: [Int: String] = [:]

        await withTaskGroup(of: (String, Int, String?).self) { group in
            for sense in rawSenses {
                let defKey = sense.id
                let defEn = sense.defEn
                group.addTask {
                    (defKey, 0, await LyricsTranslatorBackend.shared.translateWithoutColdBlock(defEn, from: "en", to: "ru"))
                }
                if let exEn = sense.exampleEn {
                    group.addTask {
                        (defKey, 1, await LyricsTranslatorBackend.shared.translateWithoutColdBlock(exEn, from: "en", to: "ru"))
                    }
                }
            }
            for (idx, exEn) in fallbackExamplesEn.enumerated() {
                group.addTask {
                    ("", 100 + idx, await LyricsTranslatorBackend.shared.translateWithoutColdBlock(exEn, from: "en", to: "ru"))
                }
            }
            for await (id, kind, ru) in group {
                guard let ru else { continue }
                if kind == 0 {
                    translatedDefs[id] = ru
                } else if kind == 1 {
                    translatedExamples[id] = ru
                } else if kind >= 100 {
                    translatedFallbackExamples[kind - 100] = ru
                }
            }
        }

        let senses = rawSenses.map { raw in
            WordSense(
                id: raw.id,
                partOfSpeech: raw.pos,
                definitionEn: raw.defEn,
                definitionRu: translatedDefs[raw.id],
                example: raw.exampleEn.map {
                    WordUsageExample(id: "\(raw.id)-ex", english: $0, russian: translatedExamples[raw.id])
                },
                synonyms: raw.synonyms,
            )
        }

        if corpusExamples.isEmpty, !fallbackExamplesEn.isEmpty {
            corpusExamples = fallbackExamplesEn.enumerated().map { idx, en in
                WordUsageExample(id: "gtx-ex-\(idx)", english: en, russian: translatedFallbackExamples[idx])
            }
        }

        let phonetic = dictionary?.phonetic
            ?? dictionary?.phonetics?.compactMap(\.text).first(where: { !$0.isEmpty })
            ?? fallbackPhonetic

        return WordInsightResult(
            token: token,
            lookupWord: dictionary?.word ?? mappedBase ?? lemmaQuery ?? token,
            lemma: lemmaQuery,
            phonetic: phonetic,
            contextualPOS: posLocalizedRu,
            translations: translations,
            senses: senses,
            corpusExamples: corpusExamples,
        )
    }

    private func fetchGoogleDictionary(
        query: String,
        fallbackLemma: String?,
    ) async -> (primary: String?, variants: [String], examples: [String]) {
        let first = await queryGoogleGTXDict(query)
        if !first.variants.isEmpty || !first.examples.isEmpty {
            return first
        }
        if let fallbackLemma, fallbackLemma.caseInsensitiveCompare(query) != .orderedSame {
            let lemmaRes = await queryGoogleGTXDict(fallbackLemma)
            let primary = first.primary ?? lemmaRes.primary
            return (primary, lemmaRes.variants, lemmaRes.examples)
        }
        return first
    }

    private func queryGoogleGTXDict(_ query: String) async -> (primary: String?, variants: [String], examples: [String]) {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "en"),
            URLQueryItem(name: "tl", value: "ru"),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "dt", value: "bd"),
            URLQueryItem(name: "dt", value: "ex"),
            URLQueryItem(name: "q", value: query),
        ]
        guard let url = components?.url else { return (nil, [], []) }

        var request = URLRequest(url: url, timeoutInterval: 6)
        request.assumesHTTP3Capable = false
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [Any]
            else { return (nil, [], []) }

            var primary: String?
            if let sentences = root.first as? [Any] {
                let joined = sentences.compactMap { entry -> String? in
                    guard let arr = entry as? [Any], let s = arr.first as? String else { return nil }
                    return s
                }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty, joined.caseInsensitiveCompare(query) != .orderedSame {
                    primary = joined
                }
            }

            var variants: [String] = []
            if root.count > 1, let dictGroups = root[1] as? [Any] {
                for groupAny in dictGroups {
                    guard let group = groupAny as? [Any],
                          group.count > 1,
                          let terms = group[1] as? [String]
                    else { continue }
                    for term in terms.prefix(3) {
                        let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            variants.append(clean)
                        }
                    }
                    if variants.count >= 5 { break }
                }
            }

            var examples: [String] = []
            if root.count > 13, let exWrapper = root[13] as? [Any], let exList = exWrapper.first as? [Any] {
                for itemAny in exList {
                    guard let item = itemAny as? [Any],
                          let rawExample = item.first as? String
                    else { continue }
                    let cleaned = rawExample
                        .replacingOccurrences(of: "<b>", with: "")
                        .replacingOccurrences(of: "</b>", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        examples.append(cleaned)
                    }
                    if examples.count >= 3 { break }
                }
            }

            return (primary, variants, examples)
        } catch {
            return (nil, [], [])
        }
    }

    private func fetchDictionary(candidates: [String]) async -> DictAPIEntry? {
        for word in candidates {
            guard let encoded = word.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let url = URL(string: "https://api.dictionaryapi.dev/api/v2/entries/en/\(encoded)")
            else { continue }
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.assumesHTTP3Capable = false
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { continue }
                let entries = try JSONDecoder().decode([DictAPIEntry].self, from: data)
                if let first = entries.first {
                    return first
                }
            } catch {
                continue
            }
        }
        return nil
    }

    private nonisolated static func lookupSystemDictionary(candidates: [String]) -> (phonetic: String?, summary: String)? {
        for word in candidates where !word.isEmpty {
            let range = CFRangeMake(0, word.utf16.count)
            guard let raw = DCSCopyTextDefinition(nil, word as CFString, range)?.takeRetainedValue() as String? else {
                continue
            }
            let normalized = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }
            let parts = normalized.components(separatedBy: "|")
            let phonetic = parts.count >= 2 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
            let bodyRaw = parts.count >= 3 ? parts.dropFirst(2).joined(separator: " ") : normalized
            let trimmedBody = String(bodyRaw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
            return (phonetic?.isEmpty == false ? "/\(phonetic!)/" : nil, trimmedBody)
        }
        return nil
    }

    private static func prioritizeMeanings(_ meanings: [DictAPIMeaning], matchingPOS: String?) -> [DictAPIMeaning] {
        guard let matchingPOS, !matchingPOS.isEmpty else { return meanings }
        let matched = meanings.filter { ($0.partOfSpeech ?? "").lowercased() == matchingPOS }
        let rest = meanings.filter { ($0.partOfSpeech ?? "").lowercased() != matchingPOS }
        return matched + rest
    }
}

private nonisolated struct DictAPIEntry: Decodable, Sendable {
    let word: String?
    let phonetic: String?
    let phonetics: [DictAPIPhonetic]?
    let meanings: [DictAPIMeaning]?
}

private nonisolated struct DictAPIPhonetic: Decodable, Sendable {
    let text: String?
}

private nonisolated struct DictAPIMeaning: Decodable, Sendable {
    let partOfSpeech: String?
    let definitions: [DictAPIDefinition]?
    let synonyms: [String]?
}

private nonisolated struct DictAPIDefinition: Decodable, Sendable {
    let definition: String?
    let example: String?
    let synonyms: [String]?
}

// MARK: - Persistent Disk Cache

private actor LyricsTranslationDiskCache {
    static let shared = LyricsTranslationDiskCache()

    struct Payload: Codable, Sendable {
        var lines: [String: String]
        var texts: [String: String]
        var lineOrder: [String]?
        var textOrder: [String]?
    }

    private var cacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Glidify", isDirectory: true)
            .appendingPathComponent("lyrics_translations_v1.json", isDirectory: false)
    }

    func load() -> Payload? {
        guard let url = cacheURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Payload.self, from: data)
        else { return nil }
        return decoded
    }

    func save(
        lines: [String: String],
        texts: [String: String],
        lineOrder: [String],
        textOrder: [String],
        maxBytes: Int64,
        maxLines: Int,
        maxTexts: Int,
    ) {
        guard let url = cacheURL else { return }
        let payload = Self.trimmedPayload(
            lines: lines,
            texts: texts,
            lineOrder: lineOrder,
            textOrder: textOrder,
            maxBytes: maxBytes,
            maxLines: maxLines,
            maxTexts: maxTexts,
        )
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        if let data = try? JSONEncoder().encode(payload.payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func prune(maxBytes: Int64, maxLines: Int, maxTexts: Int) -> Payload? {
        guard let url = cacheURL, let loaded = load() else { return nil }
        let result = Self.trimmedPayload(
            lines: loaded.lines,
            texts: loaded.texts,
            lineOrder: loaded.lineOrder ?? Array(loaded.lines.keys),
            textOrder: loaded.textOrder ?? Array(loaded.texts.keys),
            maxBytes: maxBytes,
            maxLines: maxLines,
            maxTexts: maxTexts,
        )
        if result.didTrim, let data = try? JSONEncoder().encode(result.payload) {
            try? data.write(to: url, options: .atomic)
        }
        return result.didTrim ? result.payload : nil
    }

    private nonisolated static func trimmedPayload(
        lines: [String: String],
        texts: [String: String],
        lineOrder: [String],
        textOrder: [String],
        maxBytes: Int64,
        maxLines: Int,
        maxTexts: Int,
    ) -> (payload: Payload, didTrim: Bool) {
        var didTrim = false
        var seenLines = Set<String>()
        var orderedLines = lineOrder.filter { lines[$0] != nil && seenLines.insert($0).inserted }
        for k in lines.keys where seenLines.insert(k).inserted {
            orderedLines.append(k)
        }

        var seenTexts = Set<String>()
        var orderedTexts = textOrder.filter { texts[$0] != nil && seenTexts.insert($0).inserted }
        for k in texts.keys where seenTexts.insert(k).inserted {
            orderedTexts.append(k)
        }

        if orderedLines.count > maxLines {
            orderedLines = Array(orderedLines.suffix(maxLines))
            didTrim = true
        }
        if orderedTexts.count > maxTexts {
            orderedTexts = Array(orderedTexts.suffix(maxTexts))
            didTrim = true
        }

        func build() -> Payload {
            let trimmedLines = Dictionary(uniqueKeysWithValues: orderedLines.compactMap { k in lines[k].map { (k, $0) } })
            let trimmedTexts = Dictionary(uniqueKeysWithValues: orderedTexts.compactMap { k in texts[k].map { (k, $0) } })
            return Payload(lines: trimmedLines, texts: trimmedTexts, lineOrder: orderedLines, textOrder: orderedTexts)
        }

        var payload = build()
        let encoder = JSONEncoder()
        while let encoded = try? encoder.encode(payload), Int64(encoded.count) > maxBytes {
            didTrim = true
            if orderedLines.count > 50 {
                let drop = max(1, orderedLines.count / 5)
                orderedLines.removeFirst(drop)
            } else if orderedTexts.count > 10 {
                let drop = max(1, orderedTexts.count / 5)
                orderedTexts.removeFirst(drop)
            } else {
                break
            }
            payload = build()
        }
        return (payload, didTrim)
    }
}

private nonisolated struct MyMemoryResponse: Decodable, Sendable {
    struct ResponseData: Decodable, Sendable {
        let translatedText: String?
    }

    struct MatchEntry: Decodable, Sendable {
        let segment: String?
        let translation: String?
    }

    let responseData: ResponseData?
    let quotaFinished: Bool?
    let matches: [MatchEntry]?
}
