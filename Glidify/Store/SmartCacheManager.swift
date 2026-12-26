//
//  SmartCacheManager.swift
//  Glidify
//
//  Bounded, LRU+TTL persistent disk cache for artwork, lyrics, translations,
//  Genius notes, and last-session snapshot, with memory-pressure trimming and
//  user-controllable enable/limit/clear preferences.
//

import AppKit
import CryptoKit
import Foundation
import Observation

// MARK: - Preferences

@MainActor
@Observable
final class CachePreferences {
    static let shared = CachePreferences()

    nonisolated static let diskLimitPresetsMB: [Int] = [64, 150, 300, 500]
    nonisolated static let defaultDiskLimitMB = 150

    private enum Keys {
        static let enabled = "cache.smartDiskEnabled.v1"
        static let maxDiskMB = "cache.maxDiskMB.v1"
        static let restoreLastSession = "cache.restoreLastSession.v1"
    }

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            SmartCacheManager.shared.applySettingsChange()
        }
    }

    var maxDiskMB: Int {
        didSet {
            let clamped = Self.clampLimit(maxDiskMB)
            if maxDiskMB != clamped {
                maxDiskMB = clamped
                return
            }
            guard maxDiskMB != oldValue else { return }
            UserDefaults.standard.set(maxDiskMB, forKey: Keys.maxDiskMB)
            SmartCacheManager.shared.applySettingsChange()
        }
    }

    var restoreLastSession: Bool {
        didSet {
            guard restoreLastSession != oldValue else { return }
            UserDefaults.standard.set(restoreLastSession, forKey: Keys.restoreLastSession)
            if !restoreLastSession {
                Task { await SessionSnapshotDiskStore.shared.clear() }
            }
        }
    }

    var budget: SmartCacheBudget {
        SmartCacheBudget(totalMB: maxDiskMB)
    }

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        let savedLimit = defaults.object(forKey: Keys.maxDiskMB) as? Int ?? Self.defaultDiskLimitMB
        maxDiskMB = Self.clampLimit(savedLimit)
        restoreLastSession = defaults.object(forKey: Keys.restoreLastSession) as? Bool ?? true
    }

    private static func clampLimit(_ mb: Int) -> Int {
        if diskLimitPresetsMB.contains(mb) { return mb }
        return max(diskLimitPresetsMB.first ?? 64, min(diskLimitPresetsMB.last ?? 500, mb))
    }
}

nonisolated struct SmartCacheBudget: Sendable, Equatable {
    let totalBytes: Int64
    let artworkBytes: Int64
    let lyricsBytes: Int64
    let lyricsMaxFiles: Int
    let translationsBytes: Int64
    let translationsMaxLines: Int
    let translationsMaxTexts: Int
    let geniusBytes: Int64
    let geniusMaxFiles: Int
    let sessionBytes: Int64
    let urlCacheMemoryBytes: Int
    let urlCacheDiskBytes: Int

    init(totalMB: Int) {
        let clampedTotal = Int64(max(64, min(500, totalMB))) * 1_048_576
        totalBytes = clampedTotal
        artworkBytes = max(48 * 1_048_576, Int64(Double(clampedTotal) * 0.75))
        lyricsBytes = min(40 * 1_048_576, max(8 * 1_048_576, Int64(Double(clampedTotal) * 0.12)))
        lyricsMaxFiles = 1500
        translationsBytes = min(16 * 1_048_576, max(4 * 1_048_576, Int64(Double(clampedTotal) * 0.06)))
        translationsMaxLines = 2500
        translationsMaxTexts = 400
        geniusBytes = min(16 * 1_048_576, max(4 * 1_048_576, Int64(Double(clampedTotal) * 0.05)))
        geniusMaxFiles = 400
        sessionBytes = 2 * 1_048_576
        urlCacheMemoryBytes = 8 * 1_048_576
        urlCacheDiskBytes = 12 * 1_048_576
    }
}

nonisolated struct CacheUsageSnapshot: Sendable, Equatable {
    var artworkBytes: Int64 = 0
    var artworkCount: Int = 0
    var lyricsBytes: Int64 = 0
    var lyricsCount: Int = 0
    var translationsBytes: Int64 = 0
    var geniusBytes: Int64 = 0
    var geniusCount: Int = 0
    var sessionBytes: Int64 = 0
    var legacyURLCacheBytes: Int64 = 0

    var totalBytes: Int64 {
        artworkBytes + lyricsBytes + translationsBytes + geniusBytes + sessionBytes + legacyURLCacheBytes
    }
}

// MARK: - Shared Helpers

private nonisolated enum SmartCacheIO {
    static let rootDirectory: URL? = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Glidify", isDirectory: true)
    }()

    static func sha256Hex(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func ensureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func touchAccessTimeIfStale(_ url: URL, minInterval: TimeInterval = 3600) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return }
        let mod = attrs[.modificationDate] as? Date ?? .distantPast
        if Date().timeIntervalSince(mod) >= minInterval {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
    }

    static func directoryUsage(at dir: URL) -> (bytes: Int64, count: Int) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles],
        ) else {
            return (0, 0)
        }
        var bytes: Int64 = 0
        var count = 0
        for file in entries {
            guard let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true
            else { continue }
            bytes += Int64(vals.fileSize ?? 0)
            count += 1
        }
        return (bytes, count)
    }

    static func pruneDirectory(
        at dir: URL,
        maxBytes: Int64,
        maxFiles: Int?,
        maxAge: TimeInterval,
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles],
        ) else { return }

        struct Entry {
            let url: URL
            let size: Int64
            let modDate: Date
        }

        let now = Date()
        var survivors: [Entry] = []
        survivors.reserveCapacity(entries.count)
        var totalSize: Int64 = 0

        for file in entries {
            guard let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true
            else { continue }
            let size = Int64(vals.fileSize ?? 0)
            let mod = vals.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(mod) > maxAge {
                try? fm.removeItem(at: file)
                continue
            }
            survivors.append(Entry(url: file, size: size, modDate: mod))
            totalSize += size
        }

        let byteTarget = Int64(Double(maxBytes) * 0.85)
        let countTarget = maxFiles.map { Int(Double($0) * 0.85) }
        let overBytes = totalSize > maxBytes
        let overFiles = maxFiles.map { survivors.count > $0 } ?? false
        guard overBytes || overFiles else { return }

        survivors.sort { $0.modDate < $1.modDate }
        var remaining = survivors.count
        for entry in survivors {
            let stillOverBytes = totalSize > byteTarget
            let stillOverFiles = countTarget.map { remaining > $0 } ?? false
            guard stillOverBytes || stillOverFiles else { break }
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
            remaining -= 1
        }
    }

    static func clearDirectory(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    static func fileSize(at url: URL?) -> Int64 {
        guard let url,
              let vals = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = vals.fileSize
        else { return 0 }
        return Int64(size)
    }
}

// MARK: - Smart Cache Manager

@MainActor
@Observable
final class SmartCacheManager {
    static let shared = SmartCacheManager()

    private(set) var usage = CacheUsageSnapshot()
    private(set) var isClearing = false

    @ObservationIgnored private var didConfigure = false
    @ObservationIgnored private var memoryPressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private var memoryTrimHandlers: [() -> Void] = []
    @ObservationIgnored private var pruneTask: Task<Void, Never>?

    private init() {}

    func registerMemoryTrimHandler(_ handler: @escaping () -> Void) {
        memoryTrimHandlers.append(handler)
    }

    func configureOnLaunch() {
        guard !didConfigure, !GlidifyApp.hostsUnitTests else { return }
        didConfigure = true

        applyURLCacheLimits()
        installMemoryPressureMonitor()

        let enabled = CachePreferences.shared.isEnabled
        let restore = CachePreferences.shared.restoreLastSession
        let budget = CachePreferences.shared.budget
        Task.detached(priority: .utility) {
            await SmartArtworkStore.shared.setConfig(enabled: enabled, maxBytes: budget.artworkBytes)
            await SmartLyricsDiskCache.shared.setConfig(enabled: enabled, maxBytes: budget.lyricsBytes, maxFiles: budget.lyricsMaxFiles)
            await SmartGeniusDiskCache.shared.setConfig(enabled: enabled, maxBytes: budget.geniusBytes, maxFiles: budget.geniusMaxFiles)
            await SessionSnapshotDiskStore.shared.setConfig(enabled: enabled && restore, maxBytes: budget.sessionBytes)
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            await SmartCacheManager.shared.pruneAll()
        }
    }

    func applySettingsChange() {
        applyURLCacheLimits()
        let enabled = CachePreferences.shared.isEnabled
        let restore = CachePreferences.shared.restoreLastSession
        let budget = CachePreferences.shared.budget
        Task {
            await SmartArtworkStore.shared.setConfig(enabled: enabled, maxBytes: budget.artworkBytes)
            await SmartLyricsDiskCache.shared.setConfig(enabled: enabled, maxBytes: budget.lyricsBytes, maxFiles: budget.lyricsMaxFiles)
            await SmartGeniusDiskCache.shared.setConfig(enabled: enabled, maxBytes: budget.geniusBytes, maxFiles: budget.geniusMaxFiles)
            await SessionSnapshotDiskStore.shared.setConfig(enabled: enabled && restore, maxBytes: budget.sessionBytes)
            if enabled {
                pruneAll()
            }
            await refreshUsage()
        }
    }

    func applyURLCacheLimits() {
        let budget = CachePreferences.shared.budget
        let enabled = CachePreferences.shared.isEnabled
        let cache = URLCache.shared
        cache.memoryCapacity = budget.urlCacheMemoryBytes
        cache.diskCapacity = enabled ? budget.urlCacheDiskBytes : 0
    }

    func trimMemoryCaches() {
        URLCache.shared.removeAllCachedResponses()
        for handler in memoryTrimHandlers {
            handler()
        }
        debugLog("SmartCache", "Trimmed in-memory artwork caches on memory pressure")
    }

    func pruneAll() {
        guard CachePreferences.shared.isEnabled else { return }
        pruneTask?.cancel()
        let budget = CachePreferences.shared.budget
        pruneTask = Task.detached(priority: .utility) {
            await SmartArtworkStore.shared.prune(maxBytes: budget.artworkBytes)
            await SmartLyricsDiskCache.shared.prune(maxBytes: budget.lyricsBytes, maxFiles: budget.lyricsMaxFiles)
            await SmartGeniusDiskCache.shared.prune(maxBytes: budget.geniusBytes, maxFiles: budget.geniusMaxFiles)
            await LyricsTranslationDiskCacheBridge.prune(budget: budget)
            await SmartCacheManager.shared.refreshUsage()
        }
    }

    func refreshUsage() async {
        async let art = SmartArtworkStore.shared.usage()
        async let lyr = SmartLyricsDiskCache.shared.usage()
        async let gen = SmartGeniusDiskCache.shared.usage()
        async let tr = LyricsTranslationDiskCacheBridge.usageBytes()
        async let ses = SessionSnapshotDiskStore.shared.usageBytes()

        let (artU, lyrU, genU, trB, sesB) = await (art, lyr, gen, tr, ses)
        let urlCacheBytes = Int64(URLCache.shared.currentDiskUsage)
        usage = CacheUsageSnapshot(
            artworkBytes: artU.bytes,
            artworkCount: artU.count,
            lyricsBytes: lyrU.bytes,
            lyricsCount: lyrU.count,
            translationsBytes: trB,
            geniusBytes: genU.bytes,
            geniusCount: genU.count,
            sessionBytes: sesB,
            legacyURLCacheBytes: urlCacheBytes,
        )
    }

    func clearAll() async {
        guard !isClearing else { return }
        isClearing = true
        defer { isClearing = false }

        pruneTask?.cancel()
        URLCache.shared.removeAllCachedResponses()
        for handler in memoryTrimHandlers {
            handler()
        }
        LyricsStore.shared.clearCache()
        LyricsTranslationStore.shared.clearDiskAndMemoryCache()
        GeniusStore.shared.clearCache()
        SessionSnapshotStore.shared.clearInMemoryPreview()

        await SmartArtworkStore.shared.clear()
        await SmartLyricsDiskCache.shared.clear()
        await SmartGeniusDiskCache.shared.clear()
        await SessionSnapshotDiskStore.shared.clear()
        await LyricsTranslationDiskCacheBridge.clear()

        await refreshUsage()
    }

    func clearSessionSnapshot() {
        SessionSnapshotStore.shared.clearInMemoryPreview()
        Task {
            await SessionSnapshotDiskStore.shared.clear()
            await refreshUsage()
        }
    }

    private func installMemoryPressureMonitor() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.trimMemoryCaches()
            }
        }
        source.resume()
        memoryPressureSource = source
    }
}

// MARK: - Artwork Disk Store (Dedicated LRU + TTL, Zero Duplicate URLCache Writes)

actor SmartArtworkStore {
    static let shared = SmartArtworkStore()

    private static let maxSingleImageBytes = 2_000_000
    private static let maxAgeSeconds: TimeInterval = 21 * 24 * 3600
    private static let pruneEveryWrites = 40

    private var isEnabled: Bool = true
    private var maxBytes: Int64 = SmartCacheBudget(totalMB: CachePreferences.defaultDiskLimitMB).artworkBytes
    private var writesSincePrune = 0
    private var inFlightFetches: [URL: Task<Data?, Never>] = [:]
    private var isPruningInBackground = false

    let urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    private var directoryURL: URL? {
        SmartCacheIO.rootDirectory?.appendingPathComponent("artwork_v1", isDirectory: true)
    }

    func setConfig(enabled: Bool, maxBytes: Int64) {
        isEnabled = enabled
        self.maxBytes = maxBytes
    }

    private func fileURL(for url: URL) -> URL? {
        directoryURL?.appendingPathComponent("\(SmartCacheIO.sha256Hex(url.absoluteString)).img", isDirectory: false)
    }

    func cachedData(for url: URL) -> Data? {
        if url.isFileURL {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            return data
        }
        guard isEnabled else { return nil }
        if let fileURL = fileURL(for: url),
           let data = try? Data(contentsOf: fileURL),
           !data.isEmpty
        {
            SmartCacheIO.touchAccessTimeIfStale(fileURL)
            return data
        }
        // Seamless read-only fallback for existing entries left in URLCache.shared before migration.
        let req = URLRequest(url: url, cachePolicy: .returnCacheDataDontLoad)
        if let legacy = URLCache.shared.cachedResponse(for: req), !legacy.data.isEmpty {
            return legacy.data
        }
        return nil
    }

    func fetchData(for url: URL) async -> Data? {
        if url.isFileURL {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            return data
        }
        if let hit = cachedData(for: url) {
            return hit
        }
        if let existing = inFlightFetches[url] {
            return await existing.value
        }
        let session = urlSession
        // Unstructured task so one cancelled scrolling row doesn't abort a fetch shared by visible views.
        let task = Task<Data?, Never> {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 15
            guard let (data, response) = try? await session.data(for: request) else {
                return nil
            }
            guard !data.isEmpty else { return nil }
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                return nil
            }
            await SmartArtworkStore.shared.store(data: data, response: response, for: url)
            return data
        }
        inFlightFetches[url] = task
        let result = await task.value
        inFlightFetches.removeValue(forKey: url)
        return result
    }

    func store(data: Data, response: URLResponse?, for url: URL) {
        guard isEnabled,
              !data.isEmpty,
              data.count <= Self.maxSingleImageBytes,
              let dir = directoryURL,
              let fileURL = fileURL(for: url)
        else { return }

        if let http = response as? HTTPURLResponse {
            guard (200 ..< 300).contains(http.statusCode) else { return }
            if let mime = http.mimeType?.lowercased(), !mime.isEmpty, !mime.hasPrefix("image/") {
                return
            }
        }

        SmartCacheIO.ensureDirectory(dir)
        try? data.write(to: fileURL, options: .atomic)
        writesSincePrune += 1
        if writesSincePrune >= Self.pruneEveryWrites, !isPruningInBackground {
            writesSincePrune = 0
            isPruningInBackground = true
            let limit = maxBytes
            Task.detached(priority: .utility) {
                SmartCacheIO.pruneDirectory(at: dir, maxBytes: limit, maxFiles: nil, maxAge: Self.maxAgeSeconds)
                await SmartArtworkStore.shared.finishBackgroundPrune()
            }
        }
    }

    private func finishBackgroundPrune() {
        isPruningInBackground = false
    }

    func prune(maxBytes: Int64) {
        self.maxBytes = maxBytes
        guard let dir = directoryURL else { return }
        SmartCacheIO.pruneDirectory(at: dir, maxBytes: maxBytes, maxFiles: nil, maxAge: Self.maxAgeSeconds)
    }

    func usage() -> (bytes: Int64, count: Int) {
        guard let dir = directoryURL else { return (0, 0) }
        return SmartCacheIO.directoryUsage(at: dir)
    }

    func clear() {
        guard let dir = directoryURL else { return }
        SmartCacheIO.clearDirectory(dir)
        writesSincePrune = 0
    }
}

// MARK: - Lyrics Disk Cache (Per-Track Atomic JSON, LRU + TTL)

nonisolated enum SmartLyricsCacheLookup: Sendable {
    case miss
    case unavailable
    case loaded(TrackLyrics)
}

actor SmartLyricsDiskCache {
    static let shared = SmartLyricsDiskCache()

    private struct Entry: Codable, Sendable {
        let savedAt: Date
        let unavailable: Bool
        let lyrics: TrackLyrics?
    }

    private static let positiveTTL: TimeInterval = 60 * 24 * 3600
    private static let negativeTTL: TimeInterval = 24 * 3600
    private static let pruneEveryWrites = 25

    private var isEnabled = true
    private var maxBytes: Int64 = SmartCacheBudget(totalMB: CachePreferences.defaultDiskLimitMB).lyricsBytes
    private var maxFiles: Int = 1500
    private var writesSincePrune = 0

    private var directoryURL: URL? {
        SmartCacheIO.rootDirectory?.appendingPathComponent("lyrics_v1", isDirectory: true)
    }

    func setConfig(enabled: Bool, maxBytes: Int64, maxFiles: Int) {
        isEnabled = enabled
        self.maxBytes = maxBytes
        self.maxFiles = maxFiles
    }

    private func fileURL(for trackId: String) -> URL? {
        directoryURL?.appendingPathComponent("\(SmartCacheIO.sha256Hex(trackId)).json", isDirectory: false)
    }

    func load(trackId: String) -> SmartLyricsCacheLookup {
        guard isEnabled,
              !trackId.isEmpty,
              let url = fileURL(for: trackId),
              let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(Entry.self, from: data)
        else { return .miss }

        let age = Date().timeIntervalSince(entry.savedAt)
        if entry.unavailable {
            if age > Self.negativeTTL {
                try? FileManager.default.removeItem(at: url)
                return .miss
            }
            return .unavailable
        }
        if age > Self.positiveTTL {
            try? FileManager.default.removeItem(at: url)
            return .miss
        }
        guard let lyrics = entry.lyrics, !lyrics.lines.isEmpty else {
            return .miss
        }
        SmartCacheIO.touchAccessTimeIfStale(url)
        return .loaded(lyrics)
    }

    func save(lyrics: TrackLyrics, for trackId: String) {
        write(Entry(savedAt: Date(), unavailable: false, lyrics: lyrics), for: trackId)
    }

    func saveUnavailable(trackId: String) {
        write(Entry(savedAt: Date(), unavailable: true, lyrics: nil), for: trackId)
    }

    private func write(_ entry: Entry, for trackId: String) {
        guard isEnabled,
              !trackId.isEmpty,
              let dir = directoryURL,
              let url = fileURL(for: trackId),
              let data = try? JSONEncoder().encode(entry),
              data.count <= 512_000
        else { return }
        SmartCacheIO.ensureDirectory(dir)
        try? data.write(to: url, options: .atomic)
        writesSincePrune += 1
        if writesSincePrune >= Self.pruneEveryWrites {
            writesSincePrune = 0
            SmartCacheIO.pruneDirectory(at: dir, maxBytes: maxBytes, maxFiles: maxFiles, maxAge: Self.positiveTTL)
        }
    }

    func prune(maxBytes: Int64, maxFiles: Int) {
        self.maxBytes = maxBytes
        self.maxFiles = maxFiles
        guard let dir = directoryURL else { return }
        SmartCacheIO.pruneDirectory(at: dir, maxBytes: maxBytes, maxFiles: maxFiles, maxAge: Self.positiveTTL)
    }

    func usage() -> (bytes: Int64, count: Int) {
        guard let dir = directoryURL else { return (0, 0) }
        return SmartCacheIO.directoryUsage(at: dir)
    }

    func clear() {
        guard let dir = directoryURL else { return }
        SmartCacheIO.clearDirectory(dir)
        writesSincePrune = 0
    }
}

// MARK: - Genius Disk Cache (Per-Track Atomic JSON, LRU + TTL)

actor SmartGeniusDiskCache {
    static let shared = SmartGeniusDiskCache()

    private struct Entry: Codable, Sendable {
        let savedAt: Date
        let knowledge: GeniusSongKnowledge
    }

    private static let maxAgeSeconds: TimeInterval = 30 * 24 * 3600
    private static let pruneEveryWrites = 20

    private var isEnabled = true
    private var maxBytes: Int64 = SmartCacheBudget(totalMB: CachePreferences.defaultDiskLimitMB).geniusBytes
    private var maxFiles: Int = 400
    private var writesSincePrune = 0

    private var directoryURL: URL? {
        SmartCacheIO.rootDirectory?.appendingPathComponent("genius_v1", isDirectory: true)
    }

    func setConfig(enabled: Bool, maxBytes: Int64, maxFiles: Int) {
        isEnabled = enabled
        self.maxBytes = maxBytes
        self.maxFiles = maxFiles
    }

    private func fileURL(for trackId: String) -> URL? {
        directoryURL?.appendingPathComponent("\(SmartCacheIO.sha256Hex(trackId)).json", isDirectory: false)
    }

    func load(trackId: String) -> GeniusSongKnowledge? {
        guard isEnabled,
              !trackId.isEmpty,
              let url = fileURL(for: trackId),
              let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(Entry.self, from: data)
        else { return nil }
        if Date().timeIntervalSince(entry.savedAt) > Self.maxAgeSeconds {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        SmartCacheIO.touchAccessTimeIfStale(url)
        return entry.knowledge
    }

    func save(knowledge: GeniusSongKnowledge, for trackId: String) {
        guard isEnabled,
              !trackId.isEmpty,
              let dir = directoryURL,
              let url = fileURL(for: trackId),
              let data = try? JSONEncoder().encode(Entry(savedAt: Date(), knowledge: knowledge)),
              data.count <= 512_000
        else { return }
        SmartCacheIO.ensureDirectory(dir)
        try? data.write(to: url, options: .atomic)
        writesSincePrune += 1
        if writesSincePrune >= Self.pruneEveryWrites {
            writesSincePrune = 0
            SmartCacheIO.pruneDirectory(at: dir, maxBytes: maxBytes, maxFiles: maxFiles, maxAge: Self.maxAgeSeconds)
        }
    }

    func prune(maxBytes: Int64, maxFiles: Int) {
        self.maxBytes = maxBytes
        self.maxFiles = maxFiles
        guard let dir = directoryURL else { return }
        SmartCacheIO.pruneDirectory(at: dir, maxBytes: maxBytes, maxFiles: maxFiles, maxAge: Self.maxAgeSeconds)
    }

    func usage() -> (bytes: Int64, count: Int) {
        guard let dir = directoryURL else { return (0, 0) }
        return SmartCacheIO.directoryUsage(at: dir)
    }

    func clear() {
        guard let dir = directoryURL else { return }
        SmartCacheIO.clearDirectory(dir)
        writesSincePrune = 0
    }
}

// MARK: - Last Session Snapshot (Instant Warm Launch, Account-Scoped)

nonisolated struct RestoredQueuePreview: Sendable, Equatable {
    let contextUri: String?
    let contextName: String?
    let previousTrackIds: [String]
    let currentTrackId: String?
    let nextTrackIds: [String]

    var isEmpty: Bool {
        previousTrackIds.isEmpty && currentTrackId == nil && nextTrackIds.isEmpty
    }
}

private nonisolated enum SnapshotModels {
    struct CodableImageVariant: Codable, Sendable {
        let url: String
        let size: Int
    }

    struct CodableImageSet: Codable, Sendable {
        let variants: [CodableImageVariant]

        init(_ set: ImageSet) {
            variants = set.variants.map { CodableImageVariant(url: $0.url.absoluteString, size: $0.size) }
        }

        func toModel() -> ImageSet {
            ImageSet(variants: variants.compactMap { v in
                guard let url = URL(string: v.url) else { return nil }
                return ImageVariant(url: url, size: v.size)
            })
        }
    }

    struct CodableTrack: Codable, Sendable {
        let id: String
        let name: String
        let uri: String
        let durationMs: Int
        let trackNumber: Int?
        let albumId: String?
        let artistId: String?
        let artistName: String
        let albumName: String?
        let images: CodableImageSet
        let unplayable: Bool
        let unplayableReason: String?
        let playCount: Int64?

        init(_ t: Track) {
            id = t.id
            name = t.name
            uri = t.uri
            durationMs = t.durationMs
            trackNumber = t.trackNumber
            albumId = t.albumId
            artistId = t.artistId
            artistName = t.artistName
            albumName = t.albumName
            images = CodableImageSet(t.images)
            switch t.playability {
            case .playable:
                unplayable = false
                unplayableReason = nil
            case let .unplayable(reason):
                unplayable = true
                unplayableReason = reason
            }
            playCount = t.playCount
        }

        func toModel() -> Track {
            Track(
                id: id,
                name: name,
                uri: uri,
                durationMs: durationMs,
                trackNumber: trackNumber,
                albumId: albumId,
                artistId: artistId,
                artistName: artistName,
                albumName: albumName,
                images: images.toModel(),
                playability: unplayable ? .unplayable(reason: unplayableReason) : .playable,
                playCount: playCount,
            )
        }
    }

    struct CodableAlbum: Codable, Sendable {
        let id: String
        let name: String
        let uri: String
        let images: CodableImageSet
        let releaseDate: String?
        let albumType: String?
        let artistId: String?
        let artistName: String
        let knownTrackCount: Int?

        @MainActor init(_ a: Album) {
            id = a.id
            name = a.name
            uri = a.uri
            images = CodableImageSet(a.images)
            releaseDate = a.releaseDate
            albumType = a.albumType
            artistId = a.artistId
            artistName = a.artistName
            knownTrackCount = a.trackCount > 0 ? a.trackCount : nil
        }

        @MainActor func toModel() -> Album {
            Album(
                id: id,
                name: name,
                uri: uri,
                images: images.toModel(),
                releaseDate: releaseDate,
                albumType: albumType,
                artistId: artistId,
                artistName: artistName,
                trackIds: [],
                totalDurationMs: nil,
                knownTrackCount: knownTrackCount,
                detailsLoaded: false,
                tracksLoaded: false,
            )
        }
    }

    struct CodableArtist: Codable, Sendable {
        let id: String
        let name: String
        let uri: String
        let images: CodableImageSet

        init(_ a: Artist) {
            id = a.id
            name = a.name
            uri = a.uri
            images = CodableImageSet(a.images)
        }

        func toModel() -> Artist {
            Artist(id: id, name: name, uri: uri, images: images.toModel())
        }
    }

    struct CodablePlaylist: Codable, Sendable {
        let id: String
        let name: String
        let description: String?
        let images: CodableImageSet
        let uri: String
        let isPublic: Bool
        let ownerId: String
        let ownerName: String
        let knownTrackCount: Int?

        @MainActor init(_ p: Playlist) {
            id = p.id
            name = p.name
            description = p.description
            images = CodableImageSet(p.images)
            uri = p.uri
            isPublic = p.isPublic
            ownerId = p.ownerId
            ownerName = p.ownerName
            knownTrackCount = p.trackCount > 0 ? p.trackCount : nil
        }

        @MainActor func toModel() -> Playlist {
            Playlist(
                id: id,
                name: name,
                description: description,
                images: images.toModel(),
                uri: uri,
                isPublic: isPublic,
                ownerId: ownerId,
                ownerName: ownerName,
                items: [],
                totalDurationMs: nil,
                knownTrackCount: knownTrackCount,
                tracksLoaded: false,
            )
        }
    }

    struct CodableHomeItem: Codable, Sendable {
        let kind: String
        let id: String

        init(_ item: HomeItem) {
            switch item {
            case let .album(id): kind = "album"; self.id = id
            case let .playlist(id): kind = "playlist"; self.id = id
            case let .artist(id): kind = "artist"; self.id = id
            }
        }

        func toModel() -> HomeItem? {
            switch kind {
            case "album": .album(id)
            case "playlist": .playlist(id)
            case "artist": .artist(id)
            default: nil
            }
        }
    }

    struct CodableHomeSection: Codable, Sendable {
        let id: String
        let title: String?
        let items: [CodableHomeItem]
        let isRecentlyPlayed: Bool

        init(_ s: HomeSection) {
            id = s.id
            title = s.title
            items = s.items.map(CodableHomeItem.init)
            isRecentlyPlayed = s.isRecentlyPlayed
        }

        func toModel() -> HomeSection {
            HomeSection(
                id: id,
                title: title,
                items: items.compactMap { $0.toModel() },
                isRecentlyPlayed: isRecentlyPlayed,
            )
        }
    }

    struct CodableTopContent: Codable, Sendable {
        let rangeRaw: String
        let trackIds: [String]
        let artistIds: [String]
    }

    struct CodableUserProfile: Codable, Sendable {
        let id: String
        let displayName: String
        let imageURL: String?
        let externalUrl: String?
        let uri: String?

        init(_ p: UserProfile) {
            id = p.id
            displayName = p.displayName
            imageURL = p.imageURL?.absoluteString
            externalUrl = p.externalUrl
            uri = p.uri
        }

        func toModel() -> UserProfile {
            UserProfile(
                id: id,
                displayName: displayName,
                imageURL: imageURL.flatMap(URL.init(string:)),
                externalUrl: externalUrl,
                uri: uri,
            )
        }
    }

    struct CodableRoute: Codable, Sendable {
        let sectionId: String
        let selectionKind: String?
        let selectionId: String?

        @MainActor init?(_ route: Route) {
            guard let section = route.section, section != .searchResults else { return nil }
            sectionId = section.id
            switch route.selection {
            case let .album(id): selectionKind = "album"; selectionId = id
            case let .artist(id): selectionKind = "artist"; selectionId = id
            case let .playlist(id): selectionKind = "playlist"; selectionId = id
            case nil: selectionKind = nil; selectionId = nil
            }
        }

        @MainActor func toModel() -> Route? {
            let section: NavigationItem? = switch sectionId {
            case "startpage": .startpage
            case "favorites": .favorites
            case "playlists": .playlists
            case "albums": .albums
            case "artists": .artists
            case "queue": .queue
            case "speakers": .speakers
            case "localFiles": .localFiles
            case "profile": .profile
            default: nil
            }
            guard let section else { return nil }
            let selection: Selection? = if let selectionId {
                switch selectionKind {
                case "album": .album(id: selectionId)
                case "artist": .artist(id: selectionId)
                case "playlist": .playlist(id: selectionId)
                default: nil
                }
            } else {
                nil
            }
            return Route(section: section, selection: selection)
        }
    }

    struct Payload: Codable, Sendable {
        let schemaVersion: Int
        let savedAt: Date
        let accountId: String?
        let lastRoute: CodableRoute?
        let userProfile: CodableUserProfile?
        let homeSections: [CodableHomeSection]
        let topContent: [CodableTopContent]
        let userPlaylistIds: [String]
        let userAlbumIds: [String]
        let userArtistIds: [String]
        let albums: [CodableAlbum]
        let playlists: [CodablePlaylist]
        let artists: [CodableArtist]
        let tracks: [CodableTrack]
        let queuePreview: RestoredQueuePreviewPayload?
    }

    struct RestoredQueuePreviewPayload: Codable, Sendable {
        let contextUri: String?
        let contextName: String?
        let previousTrackIds: [String]
        let currentTrackId: String?
        let nextTrackIds: [String]
    }
}

actor SessionSnapshotDiskStore {
    static let shared = SessionSnapshotDiskStore()

    static let schemaVersion = 1
    static let maxAgeSeconds: TimeInterval = 7 * 24 * 3600

    private var isEnabled = true
    private var maxBytes: Int64 = 2 * 1_048_576

    nonisolated static var fileURL: URL? {
        SmartCacheIO.rootDirectory?.appendingPathComponent("session_snapshot_v1.json", isDirectory: false)
    }

    func setConfig(enabled: Bool, maxBytes: Int64) {
        isEnabled = enabled
        self.maxBytes = maxBytes
    }

    fileprivate nonisolated static func loadSynchronously() -> SnapshotModels.Payload? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              data.count <= 2 * 1_048_576,
              let payload = try? JSONDecoder().decode(SnapshotModels.Payload.self, from: data),
              payload.schemaVersion == schemaVersion,
              Date().timeIntervalSince(payload.savedAt) <= maxAgeSeconds
        else { return nil }
        return payload
    }

    fileprivate func save(_ payload: SnapshotModels.Payload) {
        guard isEnabled, let url = Self.fileURL else { return }
        guard let data = try? JSONEncoder().encode(payload), Int64(data.count) <= maxBytes else {
            return
        }
        SmartCacheIO.ensureDirectory(url.deletingLastPathComponent())
        try? data.write(to: url, options: .atomic)
    }

    func usageBytes() -> Int64 {
        SmartCacheIO.fileSize(at: Self.fileURL)
    }

    func clear() {
        guard let url = Self.fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

@MainActor
@Observable
final class SessionSnapshotStore {
    static let shared = SessionSnapshotStore()

    private(set) var restoredQueuePreview: RestoredQueuePreview?

    @ObservationIgnored private var pendingInitialRoute: Route?
    @ObservationIgnored private var snapshotAccountId: String?
    @ObservationIgnored private var hydratedIntoStore = false
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private weak var observedStore: AppStore?
    @ObservationIgnored private weak var observedNavigation: NavigationCoordinator?
    @ObservationIgnored private weak var observedPlayer: PlayerModel?

    private init() {}

    func consumeInitialRoute() -> Route? {
        let route = pendingInitialRoute
        pendingInitialRoute = nil
        return route
    }

    func clearInMemoryPreview() {
        restoredQueuePreview = nil
        pendingInitialRoute = nil
        snapshotAccountId = nil
        hydratedIntoStore = false
        debounceTask?.cancel()
        debounceTask = nil
    }

    func hydrateIfAvailable(into store: AppStore) {
        guard !GlidifyApp.hostsUnitTests,
              CachePreferences.shared.isEnabled,
              CachePreferences.shared.restoreLastSession,
              !hydratedIntoStore
        else { return }
        guard let payload = SessionSnapshotDiskStore.loadSynchronously() else { return }
        hydratedIntoStore = true
        snapshotAccountId = payload.accountId

        if let profile = payload.userProfile?.toModel() {
            store.setUserProfile(profile)
        }
        store.upsertAlbums(payload.albums.map { $0.toModel() })
        store.upsertPlaylists(payload.playlists.map { $0.toModel() })
        store.upsertArtists(payload.artists.map { $0.toModel() })
        store.upsertTracks(payload.tracks.map { $0.toModel() })

        if !payload.homeSections.isEmpty {
            store.setHomePage(sections: payload.homeSections.map { $0.toModel() })
        }
        var staleRanges = Set<TopContentRange>()
        for entry in payload.topContent {
            if let range = TopContentRange(rawValue: entry.rangeRaw) {
                store.setTopContent(TopContent(trackIds: entry.trackIds, artistIds: entry.artistIds), for: range)
                staleRanges.insert(range)
            }
        }
        store.staleSnapshotTopRanges = staleRanges

        if !payload.userPlaylistIds.isEmpty {
            store.setUserPlaylistIds(payload.userPlaylistIds)
        }
        if !payload.userAlbumIds.isEmpty {
            store.setUserAlbumIds(payload.userAlbumIds)
        }
        if !payload.userArtistIds.isEmpty {
            store.setUserArtistIds(payload.userArtistIds)
        }

        if let q = payload.queuePreview {
            let preview = RestoredQueuePreview(
                contextUri: q.contextUri,
                contextName: q.contextName,
                previousTrackIds: q.previousTrackIds,
                currentTrackId: q.currentTrackId,
                nextTrackIds: q.nextTrackIds,
            )
            restoredQueuePreview = preview.isEmpty ? nil : preview
        }

        if let route = payload.lastRoute?.toModel() {
            pendingInitialRoute = route
        }
    }

    func attach(store: AppStore, navigation: NavigationCoordinator, player: PlayerModel) {
        observedStore = store
        observedNavigation = navigation
        observedPlayer = player
        observationTask?.cancel()
        observationTask = Task { [weak self, weak store, weak navigation, weak player] in
            while !Task.isCancelled {
                guard let self, let store, let navigation, let player else { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    withObservationTracking {
                        _ = navigation.current
                        _ = store.userProfile?.id
                        _ = store.homeSections.count
                        _ = store.hasLoadedHome
                        _ = store.topContent.count
                        _ = store.userPlaylistIds.count
                        _ = store.userAlbumIds.count
                        _ = store.userArtistIds.count
                        _ = player.queue?.currentTrack?.uid
                        _ = player.queue?.nextTracks.count
                    } onChange: {
                        continuation.resume()
                    }
                }
                guard !Task.isCancelled else { return }
                self.handleObservedChange()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func detach() {
        observationTask?.cancel()
        observationTask = nil
        debounceTask?.cancel()
        debounceTask = nil
    }

    private func handleObservedChange() {
        guard let store = observedStore else { return }
        if let realId = store.userProfile?.id,
           let snapId = snapshotAccountId,
           !snapId.isEmpty,
           snapId != realId
        {
            // Account changed on disk: wipe mismatched snapshot immediately.
            restoredQueuePreview = nil
            snapshotAccountId = realId
            Task { await SessionSnapshotDiskStore.shared.clear() }
        }
        if observedPlayer?.queue != nil, restoredQueuePreview != nil {
            restoredQueuePreview = nil
        }
        scheduleSave()
    }

    func scheduleSave() {
        guard !GlidifyApp.hostsUnitTests,
              CachePreferences.shared.isEnabled,
              CachePreferences.shared.restoreLastSession
        else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            self.persistCurrentSnapshot(synchronous: false)
        }
    }

    func flushNow() {
        guard !GlidifyApp.hostsUnitTests,
              CachePreferences.shared.isEnabled,
              CachePreferences.shared.restoreLastSession
        else { return }
        debounceTask?.cancel()
        debounceTask = nil
        persistCurrentSnapshot(synchronous: true)
    }

    private func persistCurrentSnapshot(synchronous: Bool) {
        guard let store = observedStore,
              let navigation = observedNavigation,
              let player = observedPlayer
        else { return }
        #if DEBUG
            if DemoLibrary.isOn { return }
        #endif
        guard let payload = buildPayload(store: store, navigation: navigation, player: player) else {
            return
        }
        if synchronous {
            guard let url = SessionSnapshotDiskStore.fileURL,
                  let data = try? JSONEncoder().encode(payload),
                  data.count <= 2 * 1_048_576
            else { return }
            SmartCacheIO.ensureDirectory(url.deletingLastPathComponent())
            try? data.write(to: url, options: .atomic)
        } else {
            Task.detached(priority: .utility) {
                await SessionSnapshotDiskStore.shared.save(payload)
            }
        }
    }

    private func buildPayload(
        store: AppStore,
        navigation: NavigationCoordinator,
        player: PlayerModel,
    ) -> SnapshotModels.Payload? {
        let playlistIds = Array(store.userPlaylistIds.prefix(60))
        let albumIds = Array(store.userAlbumIds.prefix(60))
        let artistIds = Array(store.userArtistIds.prefix(60))

        var neededAlbums = Set(albumIds)
        var neededPlaylists = Set(playlistIds)
        var neededArtists = Set(artistIds)
        var neededTracks = Set<String>()

        for section in store.homeSections {
            for item in section.items {
                switch item {
                case let .album(id): neededAlbums.insert(id)
                case let .playlist(id): neededPlaylists.insert(id)
                case let .artist(id): neededArtists.insert(id)
                }
            }
        }

        var topEntries: [SnapshotModels.CodableTopContent] = []
        for (range, content) in store.topContent {
            topEntries.append(SnapshotModels.CodableTopContent(
                rangeRaw: range.rawValue,
                trackIds: content.trackIds,
                artistIds: content.artistIds,
            ))
            neededTracks.formUnion(content.trackIds)
            neededArtists.formUnion(content.artistIds)
        }

        var queuePayload: SnapshotModels.RestoredQueuePreviewPayload?
        if let q = player.queue {
            let entries = player.queueEntries
            let prevIds = Array(entries.previousTracks.suffix(5).map(\.trackId))
            let curId = entries.currentTrack?.trackId
            let nextIds = Array(entries.nextTracks.prefix(25).map(\.trackId))
            neededTracks.formUnion(prevIds)
            if let curId { neededTracks.insert(curId) }
            neededTracks.formUnion(nextIds)
            if !prevIds.isEmpty || curId != nil || !nextIds.isEmpty {
                queuePayload = SnapshotModels.RestoredQueuePreviewPayload(
                    contextUri: q.context,
                    contextName: q.contextName,
                    previousTrackIds: prevIds,
                    currentTrackId: curId,
                    nextTrackIds: nextIds,
                )
            }
        } else if let prev = restoredQueuePreview {
            neededTracks.formUnion(prev.previousTrackIds)
            if let cur = prev.currentTrackId { neededTracks.insert(cur) }
            neededTracks.formUnion(prev.nextTrackIds)
            queuePayload = SnapshotModels.RestoredQueuePreviewPayload(
                contextUri: prev.contextUri,
                contextName: prev.contextName,
                previousTrackIds: prev.previousTrackIds,
                currentTrackId: prev.currentTrackId,
                nextTrackIds: prev.nextTrackIds,
            )
        }

        let albums = neededAlbums.compactMap { store.albums[$0] }.map(SnapshotModels.CodableAlbum.init)
        let playlists = neededPlaylists.compactMap { store.playlists[$0] }.map(SnapshotModels.CodablePlaylist.init)
        let artists = neededArtists.compactMap { store.artists[$0] }.map(SnapshotModels.CodableArtist.init)
        let tracks = neededTracks.compactMap { store.tracks[$0] }.map(SnapshotModels.CodableTrack.init)

        guard store.userProfile != nil
            || !store.homeSections.isEmpty
            || !playlistIds.isEmpty
            || !albumIds.isEmpty
            || !artistIds.isEmpty
            || queuePayload != nil
        else { return nil }

        return SnapshotModels.Payload(
            schemaVersion: SessionSnapshotDiskStore.schemaVersion,
            savedAt: Date(),
            accountId: store.userProfile?.id,
            lastRoute: SnapshotModels.CodableRoute(navigation.current),
            userProfile: store.userProfile.map(SnapshotModels.CodableUserProfile.init),
            homeSections: store.homeSections.map(SnapshotModels.CodableHomeSection.init),
            topContent: topEntries,
            userPlaylistIds: playlistIds,
            userAlbumIds: albumIds,
            userArtistIds: artistIds,
            albums: albums,
            playlists: playlists,
            artists: artists,
            tracks: tracks,
            queuePreview: queuePayload,
        )
    }
}

// MARK: - Translation Cache Bridge

nonisolated enum LyricsTranslationDiskCacheBridge {
    static var fileURL: URL? {
        SmartCacheIO.rootDirectory?.appendingPathComponent("lyrics_translations_v2.json", isDirectory: false)
    }

    static var legacyFileURL: URL? {
        SmartCacheIO.rootDirectory?.appendingPathComponent("lyrics_translations_v1.json", isDirectory: false)
    }

    static func usageBytes() -> Int64 {
        SmartCacheIO.fileSize(at: fileURL) + SmartCacheIO.fileSize(at: legacyFileURL)
    }

    static func prune(budget: SmartCacheBudget) async {
        await LyricsTranslationStore.shared.pruneDiskCache(
            maxBytes: budget.translationsBytes,
            maxLines: budget.translationsMaxLines,
            maxTexts: budget.translationsMaxTexts,
        )
    }

    static func clear() async {
        if let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        if let legacy = legacyFileURL {
            try? FileManager.default.removeItem(at: legacy)
        }
    }
}
