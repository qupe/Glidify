//
//  LyricsTranslationService.swift
//  Spotifly
//
//  Shared lyrics intelligence preferences, multilingual width estimator, persistent v2 cache,
//  and Apple macOS offline Translation (with Google GTX & MyMemory fallbacks).
//

import CoreServices
import Foundation
import NaturalLanguage
import Observation
@preconcurrency import Translation

nonisolated struct TranslationLanguagePair: Hashable, Sendable, Equatable {
    let source: String
    let target: String

    var key: String { "\(source)->\(target)" }
}

nonisolated enum LyricsLanguageCatalog {
    static let autoCode = "auto"

    /// Curated target languages shown in Settings → Lyrics.
    static let supportedTargetCodes: [String] = [
        "en", "ru", "fr", "de", "es", "it", "pt", "ja", "ko",
        "zh-Hans", "zh-Hant", "uk", "pl", "tr", "nl", "sv",
        "ar", "hi", "vi", "id", "he", "cs", "ro", "el", "th",
    ]

    static func normalize(_ raw: String?) -> String {
        guard let raw else { return "en" }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        guard !cleaned.isEmpty else { return "en" }
        let lower = cleaned.lowercased()
        if lower == autoCode {
            return systemLanguageCode()
        }
        if lower.hasPrefix("zh") {
            if lower.contains("hant") || lower.contains("-tw") || lower.contains("-hk") || lower.contains("-mo") {
                return "zh-Hant"
            }
            return "zh-Hans"
        }
        if let dash = cleaned.firstIndex(of: "-") {
            return String(cleaned[..<dash]).lowercased()
        }
        return lower
    }

    static func systemLanguageCode() -> String {
        if let preferred = Locale.preferredLanguages.first {
            let code = normalize(preferred)
            if code != autoCode { return code }
        }
        return "en"
    }

    static func displayName(for code: String) -> String {
        if code == autoCode {
            let resolved = systemLanguageCode()
            let resolvedName = localizedName(for: resolved)
            return String(localized: "lyrics.settings.target_auto \(resolvedName)")
        }
        return localizedName(for: code)
    }

    static func localizedName(for code: String) -> String {
        let locale = Locale.current
        if let full = locale.localizedString(forIdentifier: code), !full.isEmpty {
            return full.prefix(1).uppercased() + full.dropFirst()
        }
        if let base = locale.localizedString(forLanguageCode: code), !base.isEmpty {
            return base.prefix(1).uppercased() + base.dropFirst()
        }
        return code.uppercased()
    }

    static func shortBadge(for code: String) -> String {
        let normalized = normalize(code)
        if normalized.hasPrefix("zh") { return "ZH" }
        return String(normalized.prefix(2)).uppercased()
    }

    static func googleCode(for code: String) -> String {
        switch normalize(code) {
        case "zh-Hans": "zh-CN"
        case "zh-Hant": "zh-TW"
        case let other: other
        }
    }

    static func myMemoryCode(for code: String) -> String {
        switch normalize(code) {
        case "zh-Hans": "zh-CN"
        case "zh-Hant": "zh-TW"
        case let other: other
        }
    }

    static func isCJK(_ code: String) -> Bool {
        let n = normalize(code)
        return n == "ja" || n == "ko" || n == "zh-Hans" || n == "zh-Hant"
    }
}

@MainActor
@Observable
final class LyricsPreferences {
    static let shared = LyricsPreferences()

    private enum Keys {
        static let legacyGeniusTranslateToRussian = "lyricsGeniusTranslateToRussian"
        static let translateGeniusAnnotations = "lyricsTranslateGeniusAnnotations.v1"
        static let targetLanguageCode = "lyricsTargetLanguageCode.v1"
        static let dualSubtitlesEnabled = "lyricsDualSubtitlesEnabled"
        static let globalOffsetMs = "lyricsGlobalOffsetMs.v1"
        static let perTrackOffsetsMs = "lyricsPerTrackOffsetsMs.v1"
    }

    static let minOffsetMs = -10_000
    static let maxOffsetMs = 10_000
    static let minGlobalOffsetMs = -5_000
    static let maxGlobalOffsetMs = 5_000

    var translateGeniusAnnotations: Bool {
        didSet {
            UserDefaults.standard.set(translateGeniusAnnotations, forKey: Keys.translateGeniusAnnotations)
            UserDefaults.standard.set(translateGeniusAnnotations, forKey: Keys.legacyGeniusTranslateToRussian)
        }
    }

    /// `"auto"` to follow macOS language, or a normalized BCP-47 code such as `"ru"`, `"en"`, `"fr"`, `"ja"`.
    var targetLanguageCode: String {
        didSet {
            guard targetLanguageCode != oldValue else { return }
            UserDefaults.standard.set(targetLanguageCode, forKey: Keys.targetLanguageCode)
            LyricsTranslationStore.shared.handleTargetLanguageChanged()
            WordInsightStore.shared.invalidateAll()
        }
    }

    var effectiveTargetLanguage: String {
        targetLanguageCode == LyricsLanguageCatalog.autoCode
            ? LyricsLanguageCatalog.systemLanguageCode()
            : LyricsLanguageCatalog.normalize(targetLanguageCode)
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
        if let saved = defaults.object(forKey: Keys.translateGeniusAnnotations) as? Bool {
            translateGeniusAnnotations = saved
        } else {
            translateGeniusAnnotations = defaults.object(forKey: Keys.legacyGeniusTranslateToRussian) as? Bool ?? true
        }
        targetLanguageCode = defaults.string(forKey: Keys.targetLanguageCode) ?? LyricsLanguageCatalog.autoCode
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

/// Lightweight O(n) estimator that approximates dual-subtitle width and line count from
/// the source text and target language family so skeletons closely match final rendered dimensions.
enum LyricsTranslationEstimator {
    static func estimateLineWidths(
        for sourceText: String,
        maxWidth: CGFloat,
        fontSize: CGFloat,
        targetLanguage: String = "ru",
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

        let target = LyricsLanguageCatalog.normalize(targetLanguage)
        let avgWordLen = Double(charCount) / Double(max(wordCount, 1))
        let expansion: Double
        let glyphFactor: Double
        if LyricsLanguageCatalog.isCJK(target) {
            expansion = 0.52
            glyphFactor = 0.94
        } else if target == "en" || target == "nl" || target == "sv" || target == "tr" {
            expansion = avgWordLen < 4.3 ? 1.0 : 0.92
            glyphFactor = 0.54
        } else {
            expansion = if avgWordLen < 4.3 {
                1.20
            } else if avgWordLen > 6.5 {
                1.07
            } else {
                1.14
            }
            glyphFactor = 0.56
        }

        let estimatedChars = Double(charCount) * expansion
        let glyphAdvance = Double(fontSize) * glyphFactor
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

/// Caches multilingual translations of lyric lines & Genius annotations across memory + disk,
/// keyed by `source->target|text` on disk with an O(1) `(target, text)` lookup index for SwiftUI rows.
@MainActor
@Observable
final class LyricsTranslationStore {
    static let shared = LyricsTranslationStore()

    /// Primary persisted maps keyed by `"\(source)->\(target)|\(text)"`.
    private(set) var lineTranslations: [String: String] = [:]
    private(set) var textTranslations: [String: String] = [:]
    /// Secondary in-memory index keyed by `"\(target)|\(trimmed)"` for O(1) row lookups without per-row NLP.
    private var lineByTargetAndText: [String: String] = [:]
    private static let maxDetectedSourceEntries = 200

    private(set) var detectedSourceByTrackId: [String: String] = [:]
    private var detectedSourceOrder: [String] = []
    private(set) var failedLines: Set<String> = []
    private(set) var activeSongTrackIds: Set<String> = []
    private(set) var applePackNeedsDownloadPair: TranslationLanguagePair?
    /// Incremented whenever the user changes target language so views re-trigger cleanly.
    private(set) var targetLanguageRevision: UInt64 = 0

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
                self.indexLineLookup(cacheKey: k, value: v)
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

    func handleTargetLanguageChanged() {
        for task in songBatchTasks.values {
            task.cancel()
        }
        songBatchTasks.removeAll()
        activeSongTrackIds.removeAll()
        failedLines.removeAll()
        applePackNeedsDownloadPair = nil
        targetLanguageRevision &+= 1
    }

    func clearDiskAndMemoryCache() {
        diskSaveTask?.cancel()
        diskSaveTask = nil
        lineTranslations.removeAll()
        textTranslations.removeAll()
        lineByTargetAndText.removeAll()
        lineOrder.removeAll()
        textOrder.removeAll()
        detectedSourceByTrackId.removeAll()
        detectedSourceOrder.removeAll()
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
            rebuildLineLookupIndex()
            lineOrder = pruned.lineOrder ?? Array(pruned.lines.keys)
            textOrder = pruned.textOrder ?? Array(pruned.texts.keys)
        }
    }

    nonisolated static func pairCacheKey(source: String, target: String, payload: String) -> String {
        "\(LyricsLanguageCatalog.normalize(source))->\(LyricsLanguageCatalog.normalize(target))|\(payload)"
    }

    private func indexLineLookup(cacheKey: String, value: String) {
        guard let pipeIdx = cacheKey.firstIndex(of: "|"),
              let arrowRange = cacheKey[..<pipeIdx].range(of: "->")
        else { return }
        let target = String(cacheKey[arrowRange.upperBound ..< pipeIdx])
        let text = String(cacheKey[cacheKey.index(after: pipeIdx)...])
        lineByTargetAndText["\(target)|\(text)"] = value
    }

    private func rebuildLineLookupIndex() {
        lineByTargetAndText.removeAll(keepingCapacity: true)
        for (k, v) in lineTranslations {
            indexLineLookup(cacheKey: k, value: v)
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

    nonisolated static func detectLanguageCode(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "en" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        if let lang = recognizer.dominantLanguage, lang != .undetermined {
            return LyricsLanguageCatalog.normalize(lang.rawValue)
        }
        // Script fallback when NaturalLanguage is unsure on very short lyric fragments.
        var cyrillic = 0
        var hangul = 0
        var kana = 0
        var han = 0
        var arabic = 0
        var hebrew = 0
        var greek = 0
        var thai = 0
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if (0x0400 ... 0x04FF).contains(v) { cyrillic += 1 }
            else if (0xAC00 ... 0xD7AF).contains(v) || (0x1100 ... 0x11FF).contains(v) { hangul += 1 }
            else if (0x3040 ... 0x30FF).contains(v) { kana += 1 }
            else if (0x4E00 ... 0x9FFF).contains(v) { han += 1 }
            else if (0x0600 ... 0x06FF).contains(v) { arabic += 1 }
            else if (0x0590 ... 0x05FF).contains(v) { hebrew += 1 }
            else if (0x0370 ... 0x03FF).contains(v) { greek += 1 }
            else if (0x0E00 ... 0x0E7F).contains(v) { thai += 1 }
        }
        if kana > 0 { return "ja" }
        if hangul > 0 { return "ko" }
        if han > 0 { return "zh-Hans" }
        if cyrillic > 0 { return "ru" }
        if arabic > 0 { return "ar" }
        if hebrew > 0 { return "he" }
        if greek > 0 { return "el" }
        if thai > 0 { return "th" }
        return "en"
    }

    /// Samples lines from the start, middle, and end so bilingual songs aren't misclassified by one verse.
    nonisolated static func detectTrackLanguage(from texts: [String]) -> String {
        guard !texts.isEmpty else { return "en" }
        let maxSamples = 9
        let sampled: [String]
        if texts.count <= maxSamples {
            sampled = texts
        } else {
            let stride = max(1, texts.count / maxSamples)
            sampled = Swift.stride(from: 0, to: texts.count, by: stride).prefix(maxSamples).map { texts[$0] }
        }
        let combined = sampled.joined(separator: " ")
        return detectLanguageCode(combined)
    }

    /// Checks whether `text` is already in `target` (safe for click-card & async contexts).
    nonisolated static func isSameLanguage(_ text: String, target: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalizedTarget = LyricsLanguageCatalog.normalize(target)
        if isLikelyTargetScriptFast(trimmed, target: normalizedTarget) {
            return true
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return false
        }
        let detected = LyricsLanguageCatalog.normalize(dominant.rawValue)
        if detected == normalizedTarget {
            let confidence = recognizer.languageHypotheses(withMaximum: 2)[dominant] ?? 0
            return confidence >= 0.60
        }
        // Treat Simplified/Traditional Chinese as same only if exact variant matches.
        return false
    }

    /// Zero-allocation Unicode script check safe to call in SwiftUI view bodies.
    /// Returns true only for unambiguous non-Latin scripts; Latin languages rely on track-level detection.
    nonisolated static func isLikelyTargetScriptFast(_ text: String, target: String) -> Bool {
        let norm = LyricsLanguageCatalog.normalize(target)
        var targetHits = 0
        var kana = 0
        var hangul = 0
        var letters = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isLetter = CharacterSet.letters.contains(scalar)
            if (0x3040 ... 0x30FF).contains(v) {
                kana += 1
                letters += 1
                if norm == "ja" { targetHits += 1 }
            } else if (0xAC00 ... 0xD7AF).contains(v) || (0x1100 ... 0x11FF).contains(v) {
                hangul += 1
                letters += 1
                if norm == "ko" { targetHits += 1 }
            } else if (0x4E00 ... 0x9FFF).contains(v) {
                letters += 1
                if norm == "zh-Hans" || norm == "zh-Hant" || norm == "ja" { targetHits += 1 }
            } else if (0x0400 ... 0x04FF).contains(v) {
                letters += 1
                if norm == "ru" || norm == "uk" { targetHits += 1 }
            } else if (0x0600 ... 0x06FF).contains(v) {
                letters += 1
                if norm == "ar" { targetHits += 1 }
            } else if (0x0590 ... 0x05FF).contains(v) {
                letters += 1
                if norm == "he" { targetHits += 1 }
            } else if (0x0370 ... 0x03FF).contains(v) {
                letters += 1
                if norm == "el" { targetHits += 1 }
            } else if (0x0E00 ... 0x0E7F).contains(v) {
                letters += 1
                if norm == "th" { targetHits += 1 }
            } else if isLetter {
                letters += 1
            }
        }
        guard letters > 0 else { return false }
        switch norm {
        case "ru", "uk", "ar", "he", "el", "th":
            return targetHits * 2 > letters
        case "ko":
            return hangul * 3 > letters
        case "ja":
            return kana > 0 || (targetHits * 2 > letters && hangul == 0)
        case "zh-Hans", "zh-Hant":
            return targetHits * 2 > letters && kana == 0 && hangul == 0
        default:
            return false
        }
    }

    func translation(forLineText text: String, trackId: String? = nil, targetCode: String? = nil) -> String? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let target = LyricsLanguageCatalog.normalize(targetCode ?? LyricsPreferences.shared.effectiveTargetLanguage)
        if let trackId, let source = detectedSourceByTrackId[trackId] {
            if source == target && !hasNonTargetScript(key, target: target) {
                return nil
            }
            if let exact = lineTranslations[Self.pairCacheKey(source: source, target: target, payload: key)] {
                return exact
            }
        }
        return lineByTargetAndText["\(target)|\(key)"]
    }

    private nonisolated func hasNonTargetScript(_ text: String, target: String) -> Bool {
        let norm = LyricsLanguageCatalog.normalize(target)
        var latin = 0
        var cyrillic = 0
        var cjk = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0041 ... 0x024F).contains(v) { latin += 1 }
            else if (0x0400 ... 0x04FF).contains(v) { cyrillic += 1 }
            else if (0x3040 ... 0x30FF).contains(v) || (0x4E00 ... 0x9FFF).contains(v) || (0xAC00 ... 0xD7AF).contains(v) { cjk += 1 }
        }
        switch norm {
        case "ru", "uk": return (latin + cjk) > cyrillic
        case "ja", "ko", "zh-Hans", "zh-Hant": return (latin + cyrillic) > cjk
        default: return (cyrillic + cjk) > latin
        }
    }

    func shouldShowDualSkeleton(for text: String, trackId: String? = nil, targetCode: String? = nil) -> Bool {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        let target = LyricsLanguageCatalog.normalize(targetCode ?? LyricsPreferences.shared.effectiveTargetLanguage)
        guard !Self.isLikelyTargetScriptFast(key, target: target) else { return false }
        if let trackId, let source = detectedSourceByTrackId[trackId], source == target, !hasNonTargetScript(key, target: target) {
            return false
        }
        let failKey = "\(target)|\(key)"
        return translation(forLineText: key, trackId: trackId, targetCode: target) == nil && !failedLines.contains(failKey)
    }

    func isLinePendingTranslation(_ text: String, trackId: String?, targetCode: String? = nil) -> Bool {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        let target = LyricsLanguageCatalog.normalize(targetCode ?? LyricsPreferences.shared.effectiveTargetLanguage)
        guard !Self.isLikelyTargetScriptFast(key, target: target) else { return false }
        if translation(forLineText: key, trackId: trackId, targetCode: target) != nil || failedLines.contains("\(target)|\(key)") {
            return false
        }
        if inFlightLines.contains("\(target)|\(key)") {
            return true
        }
        if let trackId, activeSongTrackIds.contains(trackId) {
            return true
        }
        return false
    }

    func translatedAnnotation(forKey baseKey: String, source: String, target: String) -> String? {
        textTranslations[Self.pairCacheKey(source: source, target: target, payload: baseKey)]
    }

    func markApplePackInstalled(pair: TranslationLanguagePair) {
        if applePackNeedsDownloadPair == pair {
            applePackNeedsDownloadPair = nil
        }
        Task {
            await LyricsTranslatorBackend.shared.invalidateAvailability(from: pair.source, to: pair.target)
        }
    }

    func ensureLineTranslated(_ text: String, sourceHint: String? = nil, targetCode: String? = nil) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let target = LyricsLanguageCatalog.normalize(targetCode ?? LyricsPreferences.shared.effectiveTargetLanguage)
        let source = LyricsLanguageCatalog.normalize(sourceHint ?? Self.detectLanguageCode(trimmed))
        if source == target { return nil }

        let fullKey = Self.pairCacheKey(source: source, target: target, payload: trimmed)
        let failKey = "\(target)|\(trimmed)"
        if let cached = lineTranslations[fullKey] {
            touchLineLRU(fullKey)
            return cached
        }
        if inFlightLines.contains(failKey) {
            for _ in 0 ..< 30 {
                try? await Task.sleep(for: .milliseconds(60))
                if let cached = lineTranslations[fullKey] { return cached }
                if !inFlightLines.contains(failKey) { break }
            }
            return lineTranslations[fullKey]
        }

        inFlightLines.insert(failKey)
        defer { inFlightLines.remove(failKey) }

        if let translated = await LyricsTranslatorBackend.shared.translate(trimmed, from: source, to: target) {
            failedLines.remove(failKey)
            lineTranslations[fullKey] = translated
            lineByTargetAndText[failKey] = translated
            touchLineLRU(fullKey)
            scheduleDiskPersist()
            return translated
        }
        failedLines.insert(failKey)
        return nil
    }

    func ensureSongTranslated(trackId: String, lines: [TimedLyricLine], priorityIndex: Int? = nil) {
        let target = LyricsPreferences.shared.effectiveTargetLanguage
        let taskKey = "\(trackId)|\(target)"
        guard songBatchTasks[taskKey] == nil else { return }

        let nonInstrumentalTexts = lines.compactMap { line -> String? in
            guard !line.isInstrumental else { return nil }
            let trimmed = line.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard !nonInstrumentalTexts.isEmpty else { return }

        let trackSource = Self.detectTrackLanguage(from: nonInstrumentalTexts)
        detectedSourceByTrackId[trackId] = trackSource
        if let idx = detectedSourceOrder.firstIndex(of: trackId) {
            if idx != detectedSourceOrder.count - 1 {
                detectedSourceOrder.remove(at: idx)
                detectedSourceOrder.append(trackId)
            }
        } else {
            detectedSourceOrder.append(trackId)
        }
        while detectedSourceByTrackId.count > Self.maxDetectedSourceEntries, !detectedSourceOrder.isEmpty {
            let evicted = detectedSourceOrder.removeFirst()
            if evicted != trackId {
                detectedSourceByTrackId.removeValue(forKey: evicted)
            }
        }

        let indexedTranslatable = lines.enumerated().compactMap { index, line -> (index: Int, text: String)? in
            guard !line.isInstrumental else { return nil }
            let trimmed = line.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !Self.isLikelyTargetScriptFast(trimmed, target: target) else { return nil }
            if trackSource == target && !hasNonTargetScript(trimmed, target: target) {
                return nil
            }
            return (index, trimmed)
        }
        guard !indexedTranslatable.isEmpty else {
            applePackNeedsDownloadPair = nil
            return
        }

        // Deduplicate lines while keeping the earliest occurrence index for priority ordering.
        var seen = Set<String>()
        let uniqueIndexed = indexedTranslatable.filter { seen.insert($0.text).inserted }
        let sourceHint = trackSource == target
            ? Self.detectTrackLanguage(from: uniqueIndexed.map(\.text))
            : trackSource
        guard sourceHint != target else {
            applePackNeedsDownloadPair = nil
            return
        }

        let pendingIndexed = uniqueIndexed.filter {
            lineTranslations[Self.pairCacheKey(source: sourceHint, target: target, payload: $0.text)] == nil
        }
        guard !pendingIndexed.isEmpty else { return }

        let orderedPending = Self.prioritize(pendingIndexed, around: priorityIndex ?? 0)
        for item in orderedPending {
            failedLines.remove("\(target)|\(item)")
        }

        let pair = TranslationLanguagePair(source: sourceHint, target: target)
        activeSongTrackIds.insert(trackId)
        songBatchTasks[taskKey] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.songBatchTasks[taskKey] = nil
                self.activeSongTrackIds.remove(trackId)
            }

            let status = await LyricsTranslatorBackend.shared.availabilityStatus(from: sourceHint, to: target)
            if status == .supported {
                self.applePackNeedsDownloadPair = pair
            } else if status == .installed, self.applePackNeedsDownloadPair == pair {
                self.applePackNeedsDownloadPair = nil
            }

            // Fast path: stream on-device Apple Translation wave-by-wave starting at priority lines.
            if status == .installed {
                let firstWaveCount = min(12, orderedPending.count)
                let firstWave = Array(orderedPending[..<firstWaveCount])
                let remainder = Array(orderedPending[firstWaveCount...])

                let firstOk = await self.streamOnDevice(firstWave, sourceHint: sourceHint, targetCode: target)
                if !remainder.isEmpty, !Task.isCancelled, firstOk {
                    for start in stride(from: 0, to: remainder.count, by: 20) {
                        if Task.isCancelled { return }
                        let chunk = Array(remainder[start ..< min(start + 20, remainder.count)])
                        _ = await self.streamOnDevice(chunk, sourceHint: sourceHint, targetCode: target)
                    }
                }
                if firstOk {
                    self.markRemainingFailedIfUntranslated(orderedPending, sourceHint: sourceHint, targetCode: target)
                    self.scheduleDiskPersist()
                    return
                }
            }

            // Online fallback: batched Google GTX first (fast, no tight anonymous quota), then MyMemory.
            let batches = Self.packBatches(orderedPending, maxBatchChars: 420)
            for batch in batches {
                if Task.isCancelled { return }
                let translatedMap = await LyricsTranslatorBackend.shared.translateBatchFallback(
                    batch,
                    from: sourceHint,
                    to: target,
                )
                let span = PerfProbe.beginSpan("Lyrics.translateBatch", detail: "\(translatedMap.count) lines")
                if !translatedMap.isEmpty {
                    var nextFailed = self.failedLines
                    var nextTranslations = self.lineTranslations
                    var nextIndex = self.lineByTargetAndText
                    for (orig, translated) in translatedMap {
                        let fullKey = Self.pairCacheKey(source: sourceHint, target: target, payload: orig)
                        let failKey = "\(target)|\(orig)"
                        nextFailed.remove(failKey)
                        nextTranslations[fullKey] = translated
                        nextIndex[failKey] = translated
                        self.touchLineLRU(fullKey)
                    }
                    self.failedLines = nextFailed
                    self.lineTranslations = nextTranslations
                    self.lineByTargetAndText = nextIndex
                }
                PerfProbe.endSpan(span)
            }
            self.markRemainingFailedIfUntranslated(orderedPending, sourceHint: sourceHint, targetCode: target)
            self.scheduleDiskPersist()
        }
    }

    private func streamOnDevice(_ lines: [String], sourceHint: String, targetCode: String) async -> Bool {
        guard !lines.isEmpty else { return true }
        var pendingBuffer: [(String, String)] = []
        let ok = await LyricsTranslatorBackend.shared.streamBatchOnDevice(lines, from: sourceHint, to: targetCode) { [weak self] orig, translated in
            guard let self else { return }
            pendingBuffer.append((orig, translated))
            if pendingBuffer.count >= 6 {
                let batch = pendingBuffer
                pendingBuffer.removeAll(keepingCapacity: true)
                var nextFailed = self.failedLines
                var nextTranslations = self.lineTranslations
                var nextIndex = self.lineByTargetAndText
                for (o, r) in batch {
                    let fullKey = Self.pairCacheKey(source: sourceHint, target: targetCode, payload: o)
                    let failKey = "\(targetCode)|\(o)"
                    nextFailed.remove(failKey)
                    nextTranslations[fullKey] = r
                    nextIndex[failKey] = r
                    self.touchLineLRU(fullKey)
                }
                self.failedLines = nextFailed
                self.lineTranslations = nextTranslations
                self.lineByTargetAndText = nextIndex
            }
        }
        if !pendingBuffer.isEmpty {
            var nextFailed = failedLines
            var nextTranslations = lineTranslations
            var nextIndex = lineByTargetAndText
            for (o, r) in pendingBuffer {
                let fullKey = Self.pairCacheKey(source: sourceHint, target: targetCode, payload: o)
                let failKey = "\(targetCode)|\(o)"
                nextFailed.remove(failKey)
                nextTranslations[fullKey] = r
                nextIndex[failKey] = r
                touchLineLRU(fullKey)
            }
            failedLines = nextFailed
            lineTranslations = nextTranslations
            lineByTargetAndText = nextIndex
        }
        return ok
    }

    private func markRemainingFailedIfUntranslated(_ lines: [String], sourceHint: String, targetCode: String) {
        let missing = lines.filter {
            lineTranslations[Self.pairCacheKey(source: sourceHint, target: targetCode, payload: $0)] == nil
        }
        guard !missing.isEmpty else { return }
        var nextFailed = failedLines
        for line in missing {
            nextFailed.insert("\(targetCode)|\(line)")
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

    func ensureLongTextTranslated(_ text: String, cacheKey: String, sourceHint: String? = nil, targetCode: String? = nil) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let target = LyricsLanguageCatalog.normalize(targetCode ?? LyricsPreferences.shared.effectiveTargetLanguage)
        let source = LyricsLanguageCatalog.normalize(sourceHint ?? Self.detectLanguageCode(trimmed))
        if source == target { return nil }

        let fullKey = Self.pairCacheKey(source: source, target: target, payload: cacheKey)
        if let cached = textTranslations[fullKey] { return cached }
        if inFlightTexts.contains(fullKey) {
            for _ in 0 ..< 40 {
                try? await Task.sleep(for: .milliseconds(75))
                if let cached = textTranslations[fullKey] { return cached }
                if !inFlightTexts.contains(fullKey) { break }
            }
            return textTranslations[fullKey]
        }

        inFlightTexts.insert(fullKey)
        defer { inFlightTexts.remove(fullKey) }

        let pieces = Self.splitBySentences(trimmed, maxChunkLength: 420)
        var results = Array<String?>(repeating: nil, count: pieces.count)

        await withTaskGroup(of: (Int, String?).self) { group in
            for (index, piece) in pieces.enumerated() {
                group.addTask {
                    let translated = await LyricsTranslatorBackend.shared.translate(piece, from: source, to: target)
                    return (index, translated)
                }
            }
            for await (index, translated) in group {
                results[index] = translated ?? pieces[index]
            }
        }

        let combined = results.compactMap(\.self).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if !combined.isEmpty, combined.caseInsensitiveCompare(trimmed) != .orderedSame {
            textTranslations[fullKey] = combined
            touchTextLRU(fullKey)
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
        guard #available(macOS 26.0, *) else { return nil }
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

    func warmUpIfInstalled(from sourceCode: String, to targetCode: String) async {
        _ = await warmInstalledSession(
            from: LyricsLanguageCatalog.normalize(sourceCode),
            to: LyricsLanguageCatalog.normalize(targetCode),
        )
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
        let normSrc = LyricsLanguageCatalog.normalize(sourceCode)
        let normTgt = LyricsLanguageCatalog.normalize(targetCode)
        let src = normSrc == normTgt ? "auto" : LyricsLanguageCatalog.googleCode(for: normSrc)
        let tgt = LyricsLanguageCatalog.googleCode(for: normTgt)
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: src),
            URLQueryItem(name: "tl", value: tgt),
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

    /// Batches multiple short lines into one Google GTX call via indexed markers, falling back to
    /// MyMemory batch and then per-line parallel requests if marker alignment fails.
    func translateBatchFallback(_ lines: [String], from sourceCode: String, to targetCode: String) async -> [String: String] {
        guard !lines.isEmpty else { return [:] }
        if lines.count == 1, let single = lines.first {
            if let gtx = await translateViaGoogleGTX(single, from: sourceCode, to: targetCode) {
                return [single: gtx]
            }
            if let mm = await translateViaMyMemory(single, from: sourceCode, to: targetCode) {
                return [single: mm]
            }
            return [:]
        }

        let taggedPayload = lines.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n")
        if let gtxBlock = await translateViaGoogleGTX(taggedPayload, from: sourceCode, to: targetCode) {
            let parsed = Self.parseTaggedBatch(gtxBlock, expectedCount: lines.count)
            if parsed.count == lines.count {
                var result: [String: String] = [:]
                for (index, orig) in lines.enumerated() {
                    if let translated = parsed[index + 1], !translated.isEmpty {
                        result[orig] = translated
                    }
                }
                if result.count == lines.count {
                    return result
                }
            }
        }

        if let mmBlock = await translateViaMyMemory(taggedPayload, from: sourceCode, to: targetCode) {
            let parsed = Self.parseTaggedBatch(mmBlock, expectedCount: lines.count)
            if parsed.count == lines.count {
                var result: [String: String] = [:]
                for (index, orig) in lines.enumerated() {
                    if let translated = parsed[index + 1], !translated.isEmpty {
                        result[orig] = translated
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
                    if let gtx = await self.translateViaGoogleGTX(line, from: sourceCode, to: targetCode) {
                        return (line, gtx)
                    }
                    let mm = await self.translateViaMyMemory(line, from: sourceCode, to: targetCode)
                    return (line, mm)
                }
            }
            for await (orig, translated) in group {
                if let translated { fallback[orig] = translated }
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
        let normSrc = LyricsLanguageCatalog.normalize(sourceCode)
        let normTgt = LyricsLanguageCatalog.normalize(targetCode)
        let src = LyricsLanguageCatalog.myMemoryCode(for: normSrc == normTgt ? "en" : normSrc)
        let tgt = LyricsLanguageCatalog.myMemoryCode(for: normTgt)
        components?.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "\(src)|\(tgt)"),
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
        let normSrc = LyricsLanguageCatalog.normalize(sourceCode)
        let normTgt = LyricsLanguageCatalog.normalize(targetCode)
        let src = LyricsLanguageCatalog.myMemoryCode(for: normSrc == normTgt ? "en" : normSrc)
        let tgt = LyricsLanguageCatalog.myMemoryCode(for: normTgt)
        components?.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "\(src)|\(tgt)"),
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
    let sourceText: String
    let translatedText: String?
}

nonisolated struct WordSense: Sendable, Equatable, Identifiable {
    let id: String
    let partOfSpeech: String
    let definitionSource: String
    let definitionTranslated: String?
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

    private static let maxCacheEntries = 200
    private static let maxFailedEntries = 400

    private(set) var cache: [String: WordInsightResult] = [:]
    private var cacheOrder: [String] = []
    private(set) var loadingKeys: Set<String> = []
    private(set) var failedKeys: Set<String> = []

    private init() {}

    func invalidateAll() {
        cache.removeAll()
        cacheOrder.removeAll()
        failedKeys.removeAll()
    }

    private func storeCached(_ result: WordInsightResult, for key: String) {
        cache[key] = result
        if let idx = cacheOrder.firstIndex(of: key) {
            if idx != cacheOrder.count - 1 {
                cacheOrder.remove(at: idx)
                cacheOrder.append(key)
            }
        } else {
            cacheOrder.append(key)
        }
        while cache.count > Self.maxCacheEntries, !cacheOrder.isEmpty {
            let evicted = cacheOrder.removeFirst()
            if evicted != key {
                cache.removeValue(forKey: evicted)
            }
        }
    }

    static func cacheKey(word: String, line: String, sourceCode: String, targetCode: String) -> String {
        let context = Self.analyzeTokenInLine(word: word, line: line)
        let s = LyricsLanguageCatalog.normalize(sourceCode)
        let t = LyricsLanguageCatalog.normalize(targetCode)
        return "\(s)->\(t)|\(word.lowercased())|\(context.lemma ?? "")|\(context.posRaw ?? "")"
    }

    func result(for word: String, inLine line: String, sourceCode: String, targetCode: String) -> WordInsightResult? {
        cache[Self.cacheKey(word: word, line: line, sourceCode: sourceCode, targetCode: targetCode)]
    }

    func isLoading(word: String, inLine line: String, sourceCode: String, targetCode: String) -> Bool {
        loadingKeys.contains(Self.cacheKey(word: word, line: line, sourceCode: sourceCode, targetCode: targetCode))
    }

    func didFail(word: String, inLine line: String, sourceCode: String, targetCode: String) -> Bool {
        failedKeys.contains(Self.cacheKey(word: word, line: line, sourceCode: sourceCode, targetCode: targetCode))
    }

    func lookupIfNeeded(
        word rawWord: String,
        inLine line: String,
        sourceCode: String? = nil,
        targetCode: String? = nil,
        forceRetry: Bool = false,
    ) async {
        let clean = Self.sanitizeWord(rawWord)
        guard !clean.isEmpty else { return }
        let source = LyricsLanguageCatalog.normalize(sourceCode ?? LyricsTranslationStore.detectLanguageCode(line))
        let target = LyricsLanguageCatalog.normalize(targetCode ?? LyricsPreferences.shared.effectiveTargetLanguage)
        let key = Self.cacheKey(word: clean, line: line, sourceCode: source, targetCode: target)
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
            posLocalized: context.posLocalized,
            sourceCode: source,
            targetCode: target,
        )
        if !built.translations.isEmpty || !built.senses.isEmpty {
            storeCached(built, for: key)
        } else {
            if failedKeys.count >= Self.maxFailedEntries {
                failedKeys.removeAll()
            }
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

    private nonisolated static func analyzeTokenInLine(word: String, line: String) -> (lemma: String?, posRaw: String?, posLocalized: String?) {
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
        let posLocalized = matchedPOS.flatMap { localizePOS($0) }
        return (matchedLemma, posRaw, posLocalized)
    }

    nonisolated static func localizePOS(_ tag: NLTag) -> String? {
        switch tag {
        case .noun: String(localized: "lyrics.pos.noun")
        case .verb: String(localized: "lyrics.pos.verb")
        case .adjective: String(localized: "lyrics.pos.adjective")
        case .adverb: String(localized: "lyrics.pos.adverb")
        case .pronoun: String(localized: "lyrics.pos.pronoun")
        case .preposition: String(localized: "lyrics.pos.preposition")
        case .conjunction: String(localized: "lyrics.pos.conjunction")
        case .determiner: String(localized: "lyrics.pos.determiner")
        case .interjection: String(localized: "lyrics.pos.interjection")
        case .number: String(localized: "lyrics.pos.number")
        default: nil
        }
    }

    nonisolated static func localizePOSString(_ raw: String) -> String {
        switch raw.lowercased() {
        case "noun": String(localized: "lyrics.pos.noun")
        case "verb": String(localized: "lyrics.pos.verb")
        case "adjective": String(localized: "lyrics.pos.adjective")
        case "adverb": String(localized: "lyrics.pos.adverb")
        case "pronoun": String(localized: "lyrics.pos.pronoun")
        case "preposition": String(localized: "lyrics.pos.preposition")
        case "conjunction": String(localized: "lyrics.pos.conjunction")
        case "determiner": String(localized: "lyrics.pos.determiner")
        case "interjection", "exclamation": String(localized: "lyrics.pos.interjection")
        case "number": String(localized: "lyrics.pos.number")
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

    func lookup(
        token: String,
        lemma: String?,
        posRaw: String?,
        posLocalized: String?,
        sourceCode: String,
        targetCode: String,
    ) async -> WordInsightResult {
        let source = LyricsLanguageCatalog.normalize(sourceCode)
        let target = LyricsLanguageCatalog.normalize(targetCode)
        let normalizedLower = token.lowercased().replacingOccurrences(of: "’", with: "'")
        let mappedBase = source == "en" ? Self.contractionsMap[normalizedLower] : nil
        let primaryQuery = normalizedLower
        let lemmaQuery = mappedBase ?? (lemma?.caseInsensitiveCompare(normalizedLower) != .orderedSame ? lemma : nil)

        // 1. Instant <1 ms local offline FreeDict SQLite lookup when this (source, target) pair is installed.
        if let pairId = FreeDictLanguageMap.pairId(from: source, to: target),
           let offlineDict = await OfflineDictionaryDatabase.shared.lookup(
               pairId: pairId,
               primaryQuery: primaryQuery,
               mappedBase: mappedBase,
               lemmaQuery: lemmaQuery,
               matchingPOS: posRaw,
               isEnglishSource: source == "en",
           )
        {
            return WordInsightResult(
                token: token,
                lookupWord: offlineDict.lookupWord,
                lemma: lemmaQuery,
                phonetic: offlineDict.phonetic,
                contextualPOS: posLocalized,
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

        async let gtxDict = fetchGoogleDictionary(
            query: mappedBase ?? primaryQuery,
            fallbackLemma: lemmaQuery,
            sourceCode: source,
            targetCode: target,
        )
        async let dictFetch: DictAPIEntry? = source == "en" ? fetchDictionary(candidates: dictCandidates) : nil
        async let fastWord = LyricsTranslatorBackend.shared.translateWithoutColdBlock(
            mappedBase ?? primaryQuery,
            from: source,
            to: target,
        )
        async let fastLemma: String? = {
            if let lemmaQuery {
                return await LyricsTranslatorBackend.shared.translateWithoutColdBlock(lemmaQuery, from: source, to: target)
            }
            return nil
        }()

        let google = await gtxDict
        let dictionary = await dictFetch
        let directWord = await fastWord
        let directLemma = await fastLemma

        var translations: [String] = []
        var seen = Set<String>()
        for cand in [google.primary, directWord, directLemma] + google.variants {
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
                from: source,
                to: target,
            ),
            offlineGuaranteed.caseInsensitiveCompare(token) != .orderedSame
            {
                translations.append(offlineGuaranteed)
            }
        }
        if translations.isEmpty {
            let myMemory = await LyricsTranslatorBackend.shared.fetchMyMemoryVariants(
                lemmaQuery ?? mappedBase ?? primaryQuery,
                from: source,
                to: target,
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
                WordUsageExample(id: "corpus-\(idx)", sourceText: pair.source, translatedText: pair.translation)
            }
        }

        // Prioritize senses matching contextual POS when available, up to 3 senses.
        let orderedMeanings = Self.prioritizeMeanings(dictionary?.meanings ?? [], matchingPOS: posRaw)
        var rawSenses: [(id: String, pos: String, defSrc: String, exampleSrc: String?, synonyms: [String])] = []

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
                    defSrc: defText,
                    exampleSrc: ex?.isEmpty == false ? ex : nil,
                    synonyms: syns,
                ))
                if rawSenses.count >= 3 { break }
            }
            if rawSenses.count >= 3 { break }
        }

        // Instant offline macOS system Dictionary fallback if DictionaryAPI had no entry.
        var fallbackPhonetic: String?
        if rawSenses.isEmpty, let offline = Self.lookupSystemDictionary(candidates: dictCandidates) {
            fallbackPhonetic = offline.phonetic
            if !offline.summary.isEmpty {
                rawSenses.append((
                    id: "dcs-0",
                    pos: posLocalized ?? "",
                    defSrc: offline.summary,
                    exampleSrc: nil,
                    synonyms: [],
                ))
            }
        }

        // If dictionary had no example sentences, translate up to 2 Google usage examples instead.
        let fallbackExamplesSrc: [String] = rawSenses.allSatisfy({ $0.exampleSrc == nil })
            ? Array(google.examples.prefix(2))
            : []

        // Fast non-blocking parallel translation of definitions & examples.
        var translatedDefs: [String: String] = [:]
        var translatedExamples: [String: String] = [:]
        var translatedFallbackExamples: [Int: String] = [:]

        await withTaskGroup(of: (String, Int, String?).self) { group in
            for sense in rawSenses {
                let defKey = sense.id
                let defSrc = sense.defSrc
                if target != "en" || source != "en" {
                    let defLang = source == "en" ? "en" : LyricsTranslationStore.detectLanguageCode(defSrc)
                    if defLang != target {
                        group.addTask {
                            (defKey, 0, await LyricsTranslatorBackend.shared.translateWithoutColdBlock(defSrc, from: defLang, to: target))
                        }
                    }
                }
                if let exSrc = sense.exampleSrc, source != target {
                    group.addTask {
                        (defKey, 1, await LyricsTranslatorBackend.shared.translateWithoutColdBlock(exSrc, from: source, to: target))
                    }
                }
            }
            for (idx, exSrc) in fallbackExamplesSrc.enumerated() where source != target {
                group.addTask {
                    ("", 100 + idx, await LyricsTranslatorBackend.shared.translateWithoutColdBlock(exSrc, from: source, to: target))
                }
            }
            for await (id, kind, tr) in group {
                guard let tr else { continue }
                if kind == 0 {
                    translatedDefs[id] = tr
                } else if kind == 1 {
                    translatedExamples[id] = tr
                } else if kind >= 100 {
                    translatedFallbackExamples[kind - 100] = tr
                }
            }
        }

        let senses = rawSenses.map { raw in
            WordSense(
                id: raw.id,
                partOfSpeech: raw.pos,
                definitionSource: raw.defSrc,
                definitionTranslated: translatedDefs[raw.id],
                example: raw.exampleSrc.map {
                    WordUsageExample(id: "\(raw.id)-ex", sourceText: $0, translatedText: translatedExamples[raw.id])
                },
                synonyms: raw.synonyms,
            )
        }

        if corpusExamples.isEmpty, !fallbackExamplesSrc.isEmpty {
            corpusExamples = fallbackExamplesSrc.enumerated().map { idx, src in
                WordUsageExample(id: "gtx-ex-\(idx)", sourceText: src, translatedText: translatedFallbackExamples[idx])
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
            contextualPOS: posLocalized,
            translations: translations,
            senses: senses,
            corpusExamples: corpusExamples,
        )
    }

    private func fetchGoogleDictionary(
        query: String,
        fallbackLemma: String?,
        sourceCode: String,
        targetCode: String,
    ) async -> (primary: String?, variants: [String], examples: [String]) {
        let first = await queryGoogleGTXDict(query, sourceCode: sourceCode, targetCode: targetCode)
        if !first.variants.isEmpty || !first.examples.isEmpty {
            return first
        }
        if let fallbackLemma, fallbackLemma.caseInsensitiveCompare(query) != .orderedSame {
            let lemmaRes = await queryGoogleGTXDict(fallbackLemma, sourceCode: sourceCode, targetCode: targetCode)
            let primary = first.primary ?? lemmaRes.primary
            return (primary, lemmaRes.variants, lemmaRes.examples)
        }
        return first
    }

    private func queryGoogleGTXDict(
        _ query: String,
        sourceCode: String,
        targetCode: String,
    ) async -> (primary: String?, variants: [String], examples: [String]) {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: LyricsLanguageCatalog.googleCode(for: sourceCode)),
            URLQueryItem(name: "tl", value: LyricsLanguageCatalog.googleCode(for: targetCode)),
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
            .appendingPathComponent("lyrics_translations_v2.json", isDirectory: false)
    }

    private var legacyV1CacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Glidify", isDirectory: true)
            .appendingPathComponent("lyrics_translations_v1.json", isDirectory: false)
    }

    func load() -> Payload? {
        if let url = cacheURL,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(Payload.self, from: data)
        {
            return decoded
        }
        // Migrate v1 cache entries as `en->ru|...` once.
        guard let legacyURL = legacyV1CacheURL,
              let legacyData = try? Data(contentsOf: legacyURL),
              let legacy = try? JSONDecoder().decode(Payload.self, from: legacyData)
        else { return nil }
        var migratedLines: [String: String] = [:]
        for (k, v) in legacy.lines {
            migratedLines["en->ru|\(k)"] = v
        }
        var migratedTexts: [String: String] = [:]
        for (k, v) in legacy.texts {
            migratedTexts["en->ru|\(k)"] = v
        }
        let migratedLineOrder = legacy.lineOrder?.map { "en->ru|\($0)" }
        let migratedTextOrder = legacy.textOrder?.map { "en->ru|\($0)" }
        return Payload(
            lines: migratedLines,
            texts: migratedTexts,
            lineOrder: migratedLineOrder,
            textOrder: migratedTextOrder,
        )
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
