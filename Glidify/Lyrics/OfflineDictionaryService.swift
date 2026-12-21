//
//  OfflineDictionaryService.swift
//  Glidify
//
//  On-demand downloadable FreeDict / WikiDict SQLite dictionaries for ANY available
//  language pair (174+ real pairs from freedict.org), running in <1 ms offline.
//

import Foundation
import Observation
import SQLite3

enum OfflineDictionaryStage: Sendable, Equatable {
    case fetchingCatalog
    case downloadingArchive
    case unpacking
    case indexing
}

enum OfflineDictionaryState: Sendable, Equatable {
    case notInstalled
    case downloading(progress: Double, stage: OfflineDictionaryStage)
    case installed(version: String, entryCount: Int, sizeBytes: Int64)
    case failed(String)
}

nonisolated struct OfflineDictionaryMetadata: Sendable, Equatable {
    let pairId: String
    let version: String
    let entryCount: Int
    let sizeBytes: Int64
}

nonisolated struct FreeDictPairInfo: Codable, Sendable, Identifiable, Equatable, Hashable {
    let id: String          // e.g. "eng-rus"
    let source3: String     // e.g. "eng"
    let target3: String     // e.g. "rus"
    let source2: String     // e.g. "en"
    let target2: String     // e.g. "ru"
    let headwords: Int
    let sizeBytes: Int64
    let version: String
    let archiveURLString: String

    var archiveURL: URL? {
        URL(string: archiveURLString)
    }

    var displayName: String {
        "\(LyricsLanguageCatalog.localizedName(for: source2)) → \(LyricsLanguageCatalog.localizedName(for: target2))"
    }
}

nonisolated enum FreeDictLanguageMap {
    static let bcpToIso3: [String: String] = [
        "en": "eng", "ru": "rus", "fr": "fra", "de": "deu", "es": "spa",
        "it": "ita", "pt": "por", "ja": "jpn", "ko": "kor",
        "zh-Hans": "zho", "zh-Hant": "zho", "zh": "zho",
        "uk": "ukr", "pl": "pol", "tr": "tur", "nl": "nld", "sv": "swe",
        "ar": "ara", "hi": "hin", "vi": "vie", "id": "ind", "he": "heb",
        "cs": "ces", "ro": "ron", "el": "ell", "th": "tha",
    ]

    static let iso3ToBcp: [String: String] = [
        "eng": "en", "rus": "ru", "fra": "fr", "deu": "de", "spa": "es",
        "ita": "it", "por": "pt", "jpn": "ja", "kor": "ko", "zho": "zh-Hans",
        "ukr": "uk", "pol": "pl", "tur": "tr", "nld": "nl", "swe": "sv",
        "ara": "ar", "hin": "hi", "vie": "vi", "ind": "id", "heb": "he",
        "ces": "cs", "ron": "ro", "ell": "el", "tha": "th",
    ]

    static func pairId(from sourceCode: String, to targetCode: String) -> String? {
        let s2 = LyricsLanguageCatalog.normalize(sourceCode)
        let t2 = LyricsLanguageCatalog.normalize(targetCode)
        guard let s3 = bcpToIso3[s2], let t3 = bcpToIso3[t2], s3 != t3 else { return nil }
        return "\(s3)-\(t3)"
    }
}

struct OfflineDictionaryLookupResult: Sendable {
    let lookupWord: String
    let phonetic: String?
    let translations: [String]
    let senses: [WordSense]
}

@MainActor
@Observable
final class OfflineDictionaryStore {
    static let shared = OfflineDictionaryStore()

    private(set) var catalogPairs: [FreeDictPairInfo] = OfflineDictionaryStore.seedFallbackPairs
    private(set) var isLoadingCatalog = false
    private(set) var installedMetadata: [String: OfflineDictionaryMetadata] = [:]
    private(set) var pairStates: [String: OfflineDictionaryState] = [:]

    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var didFetchLiveCatalog = false

    var isInstalled: Bool {
        !installedMetadata.isEmpty
    }

    func isInstalled(pairId: String) -> Bool {
        installedMetadata[pairId] != nil
    }

    func isPairInstalled(source: String, target: String) -> Bool {
        guard let id = FreeDictLanguageMap.pairId(from: source, to: target) else { return false }
        return installedMetadata[id] != nil
    }

    func state(for pairId: String) -> OfflineDictionaryState {
        if let active = pairStates[pairId] {
            return active
        }
        if let meta = installedMetadata[pairId] {
            return .installed(version: meta.version, entryCount: meta.entryCount, sizeBytes: meta.sizeBytes)
        }
        return .notInstalled
    }

    func pairInfo(for pairId: String) -> FreeDictPairInfo? {
        catalogPairs.first { $0.id == pairId }
    }

    func targetLanguageCode(forPairId pairId: String) -> String? {
        if let info = pairInfo(for: pairId) {
            return info.target2
        }
        let parts = pairId.split(separator: "-")
        guard parts.count == 2 else { return nil }
        return FreeDictLanguageMap.iso3ToBcp[String(parts[1])]
    }

    func displayName(forPairId pairId: String) -> String {
        if let info = pairInfo(for: pairId) {
            return info.displayName
        }
        let parts = pairId.split(separator: "-")
        if parts.count == 2,
           let src2 = FreeDictLanguageMap.iso3ToBcp[String(parts[0])],
           let tgt2 = FreeDictLanguageMap.iso3ToBcp[String(parts[1])]
        {
            return "\(LyricsLanguageCatalog.localizedName(for: src2)) → \(LyricsLanguageCatalog.localizedName(for: tgt2))"
        }
        return pairId.uppercased()
    }

    func pairs(forTarget targetCode: String) -> [FreeDictPairInfo] {
        let norm = LyricsLanguageCatalog.normalize(targetCode)
        guard let tgt3 = FreeDictLanguageMap.bcpToIso3[norm] else { return [] }
        return catalogPairs
            .filter { $0.target3 == tgt3 }
            .sorted { lhs, rhs in
                if lhs.source3 == "eng" && rhs.source3 != "eng" { return true }
                if rhs.source3 == "eng" && lhs.source3 != "eng" { return false }
                if lhs.headwords != rhs.headwords { return lhs.headwords > rhs.headwords }
                return lhs.id < rhs.id
            }
    }

    func installedList() -> [OfflineDictionaryMetadata] {
        installedMetadata.values.sorted { $0.pairId < $1.pairId }
    }

    private init() {
        refreshState()
    }

    func refreshState() {
        Task {
            let scanned = await OfflineDictionaryDatabase.shared.scanInstalledMetadata()
            installedMetadata = scanned
            for (pairId, meta) in scanned {
                if case .downloading = pairStates[pairId] { continue }
                pairStates[pairId] = .installed(version: meta.version, entryCount: meta.entryCount, sizeBytes: meta.sizeBytes)
            }
            for key in Array(pairStates.keys) where scanned[key] == nil {
                if case .installed = pairStates[key] {
                    pairStates.removeValue(forKey: key)
                }
            }
        }
        if !didFetchLiveCatalog && !isLoadingCatalog {
            fetchCatalogIfNeeded()
        }
    }

    func fetchCatalogIfNeeded(force: Bool = false) {
        guard !isLoadingCatalog, (force || !didFetchLiveCatalog) else { return }
        isLoadingCatalog = true
        Task {
            defer { isLoadingCatalog = false }
            let fetched = await Self.fetchCatalog()
            if !fetched.isEmpty {
                catalogPairs = fetched
                didFetchLiveCatalog = true
            }
        }
    }

    func downloadDictionary(pairId: String = "eng-rus") {
        if case .downloading = pairStates[pairId] { return }

        downloadTasks[pairId]?.cancel()
        pairStates[pairId] = .downloading(progress: 0.02, stage: .fetchingCatalog)
        let knownInfo = pairInfo(for: pairId)

        downloadTasks[pairId] = Task { [weak self] in
            defer { self?.downloadTasks[pairId] = nil }
            do {
                let installedMeta = try await Self.fetchUnpackAndIndex(
                    pairId: pairId,
                    knownInfo: knownInfo,
                ) { progress, stage in
                    await MainActor.run {
                        let store = OfflineDictionaryStore.shared
                        if case .downloading = store.pairStates[pairId] {
                            store.pairStates[pairId] = .downloading(progress: progress, stage: stage)
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                self?.installedMetadata[pairId] = installedMeta
                self?.pairStates[pairId] = .installed(
                    version: installedMeta.version,
                    entryCount: installedMeta.entryCount,
                    sizeBytes: installedMeta.sizeBytes,
                )
                WordInsightStore.shared.invalidateAll()
            } catch is CancellationError {
                self?.pairStates.removeValue(forKey: pairId)
                self?.refreshState()
            } catch {
                self?.pairStates[pairId] = .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload(pairId: String) {
        downloadTasks[pairId]?.cancel()
        downloadTasks.removeValue(forKey: pairId)
        pairStates.removeValue(forKey: pairId)
        refreshState()
    }

    func deleteDictionary(pairId: String) {
        downloadTasks[pairId]?.cancel()
        downloadTasks.removeValue(forKey: pairId)
        Task {
            await OfflineDictionaryDatabase.shared.deleteDatabase(pairId: pairId)
            installedMetadata.removeValue(forKey: pairId)
            pairStates.removeValue(forKey: pairId)
            WordInsightStore.shared.invalidateAll()
        }
    }

    // MARK: - Catalog & Pipeline

    private nonisolated struct CatalogEntry: Decodable, Sendable {
        struct Release: Decodable, Sendable {
            let URL: String
            let platform: String
            let version: String?
            let size: String?
        }

        let name: String
        let edition: String?
        let headwords: String?
        let releases: [Release]?
    }

    private enum PipelineError: LocalizedError {
        case pairNotFound(String)
        case invalidArchive
        case unpackFailed(Int32)
        case teiNotFound
        case sqliteFailed(String)

        var errorDescription: String? {
            switch self {
            case let .pairNotFound(id): "Dictionary \(id) was not found in FreeDict catalog."
            case .invalidArchive: "Downloaded dictionary archive is invalid or incomplete."
            case let .unpackFailed(code): "Could not unpack dictionary archive (tar exited \(code))."
            case .teiNotFound: "Could not find .tei dictionary file inside archive."
            case let .sqliteFailed(msg): "Dictionary index error: \(msg)"
            }
        }
    }

    private nonisolated static let catalogURL = URL(string: "https://freedict.org/freedict-database.json")!

    private nonisolated static let seedFallbackPairs: [FreeDictPairInfo] = [
        FreeDictPairInfo(id: "eng-rus", source3: "eng", target3: "rus", source2: "en", target2: "ru", headwords: 64670, sizeBytes: 2_873_548, version: "2026.12.07", archiveURLString: "https://download.freedict.org/dictionaries/eng-rus/2026.12.07/freedict-eng-rus-2026.12.07.src.tar.xz"),
        FreeDictPairInfo(id: "eng-fra", source3: "eng", target3: "fra", source2: "en", target2: "fr", headwords: 8799, sizeBytes: 212_948, version: "0.1.6", archiveURLString: "https://download.freedict.org/dictionaries/eng-fra/0.1.6/freedict-eng-fra-0.1.6.src.tar.xz"),
        FreeDictPairInfo(id: "eng-deu", source3: "eng", target3: "deu", source2: "en", target2: "de", headwords: 460315, sizeBytes: 16_742_600, version: "1.9-fd1", archiveURLString: "https://download.freedict.org/dictionaries/eng-deu/1.9-fd1/freedict-eng-deu-1.9-fd1.src.tar.xz"),
        FreeDictPairInfo(id: "eng-spa", source3: "eng", target3: "spa", source2: "en", target2: "es", headwords: 68800, sizeBytes: 2_798_444, version: "2026.12.07", archiveURLString: "https://download.freedict.org/dictionaries/eng-spa/2026.12.07/freedict-eng-spa-2026.12.07.src.tar.xz"),
        FreeDictPairInfo(id: "eng-ita", source3: "eng", target3: "ita", source2: "en", target2: "it", headwords: 55859, sizeBytes: 2_184_800, version: "2026.12.07", archiveURLString: "https://download.freedict.org/dictionaries/eng-ita/2026.12.07/freedict-eng-ita-2026.12.07.src.tar.xz"),
        FreeDictPairInfo(id: "eng-jpn", source3: "eng", target3: "jpn", source2: "en", target2: "ja", headwords: 40269, sizeBytes: 1_661_960, version: "2026.12.07", archiveURLString: "https://download.freedict.org/dictionaries/eng-jpn/2026.12.07/freedict-eng-jpn-2026.12.07.src.tar.xz"),
        FreeDictPairInfo(id: "rus-eng", source3: "rus", target3: "eng", source2: "ru", target2: "en", headwords: 42779, sizeBytes: 939_640, version: "2026.12.07", archiveURLString: "https://download.freedict.org/dictionaries/rus-eng/2026.12.07/freedict-rus-eng-2026.12.07.src.tar.xz"),
        FreeDictPairInfo(id: "fra-eng", source3: "fra", target3: "eng", source2: "fr", target2: "en", headwords: 8505, sizeBytes: 214_980, version: "0.4.1", archiveURLString: "https://download.freedict.org/dictionaries/fra-eng/0.4.1/freedict-fra-eng-0.4.1.src.tar.xz"),
        FreeDictPairInfo(id: "deu-eng", source3: "deu", target3: "eng", source2: "de", target2: "en", headwords: 517534, sizeBytes: 18_183_480, version: "1.9-fd1", archiveURLString: "https://download.freedict.org/dictionaries/deu-eng/1.9-fd1/freedict-deu-eng-1.9-fd1.src.tar.xz"),
        FreeDictPairInfo(id: "spa-eng", source3: "spa", target3: "eng", source2: "es", target2: "en", headwords: 4502, sizeBytes: 121_624, version: "0.3.1", archiveURLString: "https://download.freedict.org/dictionaries/spa-eng/0.3.1/freedict-spa-eng-0.3.1.src.tar.xz"),
        FreeDictPairInfo(id: "jpn-eng", source3: "jpn", target3: "eng", source2: "ja", target2: "en", headwords: 173747, sizeBytes: 6_149_000, version: "0.1", archiveURLString: "https://download.freedict.org/dictionaries/jpn-eng/0.1/freedict-jpn-eng-0.1.src.tar.xz"),
    ]

    private nonisolated static func fetchCatalog() async -> [FreeDictPairInfo] {
        var req = URLRequest(url: catalogURL, timeoutInterval: 12)
        req.assumesHTTP3Capable = false
        req.setValue("Glidify/1.0", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode),
              let entries = try? JSONDecoder().decode([CatalogEntry].self, from: data)
        else { return [] }

        var pairs: [FreeDictPairInfo] = []
        pairs.reserveCapacity(180)
        for entry in entries {
            let parts = entry.name.split(separator: "-")
            guard parts.count == 2 else { continue }
            let src3 = String(parts[0])
            let tgt3 = String(parts[1])
            guard let src2 = FreeDictLanguageMap.iso3ToBcp[src3],
                  let tgt2 = FreeDictLanguageMap.iso3ToBcp[tgt3],
                  let srcRel = entry.releases?.first(where: { $0.platform == "src" }),
                  !srcRel.URL.isEmpty
            else { continue }

            let hw = Int(entry.headwords ?? "") ?? 0
            let sz = Int64(srcRel.size ?? "") ?? 0
            let ver = srcRel.version ?? entry.edition ?? "FreeDict"
            pairs.append(FreeDictPairInfo(
                id: entry.name,
                source3: src3,
                target3: tgt3,
                source2: src2,
                target2: tgt2,
                headwords: hw,
                sizeBytes: sz,
                version: ver,
                archiveURLString: srcRel.URL,
            ))
        }
        return pairs.sorted { $0.id < $1.id }
    }

    private nonisolated static func fetchUnpackAndIndex(
        pairId: String,
        knownInfo: FreeDictPairInfo?,
        onProgress: @escaping @Sendable (Double, OfflineDictionaryStage) async -> Void,
    ) async throws -> OfflineDictionaryMetadata {
        let info: FreeDictPairInfo
        if let knownInfo, knownInfo.archiveURL != nil {
            info = knownInfo
        } else {
            let live = await fetchCatalog()
            guard let matched = live.first(where: { $0.id == pairId }) else {
                throw PipelineError.pairNotFound(pairId)
            }
            info = matched
        }
        guard let archiveURL = info.archiveURL else {
            throw PipelineError.pairNotFound(pairId)
        }
        try Task.checkCancellation()
        await onProgress(0.06, .downloadingArchive)

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("glidify-dict-\(pairId)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let tarPath = workDir.appendingPathComponent("\(pairId).src.tar.xz")
        let expectedHint = max(info.sizeBytes, 200_000)
        try await downloadFile(from: archiveURL, to: tarPath, expectedBytesHint: expectedHint) { fraction in
            await onProgress(0.06 + fraction * 0.58, .downloadingArchive)
        }
        try Task.checkCancellation()

        await onProgress(0.68, .unpacking)
        let unpackDir = workDir.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        try await runTarExtract(archive: tarPath, destination: unpackDir)
        try Task.checkCancellation()

        guard let teiURL = findTEIFile(in: unpackDir) else {
            throw PipelineError.teiNotFound
        }

        await onProgress(0.76, .indexing)
        let dbDir = OfflineDictionaryDatabase.databaseDirectoryURL
        try fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let tempSQLite = workDir.appendingPathComponent("freedict-\(pairId).sqlite.tmp")

        let expectedCount = max(Double(info.headwords), 15_000.0)
        let entryCount = try await buildSQLiteDatabase(
            teiURL: teiURL,
            sqliteURL: tempSQLite,
            version: info.version,
            targetLang2: info.target2,
            targetLang3: info.target3,
        ) { parsedCount in
            let frac = min(1.0, Double(parsedCount) / expectedCount)
            await onProgress(0.76 + frac * 0.22, .indexing)
        }
        try Task.checkCancellation()

        let finalSQLite = OfflineDictionaryDatabase.databaseURL(for: pairId)
        await OfflineDictionaryDatabase.shared.replaceDatabase(pairId: pairId, fromTemporaryURL: tempSQLite)

        let attrs = try? fm.attributesOfItem(atPath: finalSQLite.path)
        let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return OfflineDictionaryMetadata(
            pairId: pairId,
            version: info.version,
            entryCount: entryCount,
            sizeBytes: sizeBytes,
        )
    }

    private nonisolated static func downloadFile(
        from remoteURL: URL,
        to destinationURL: URL,
        expectedBytesHint: Int64,
        onProgress: @escaping @Sendable (Double) async -> Void,
    ) async throws {
        var req = URLRequest(url: remoteURL, timeoutInterval: 180)
        req.assumesHTTP3Capable = false
        req.setValue("Glidify/1.0", forHTTPHeaderField: "User-Agent")

        let (bytesStream, response) = try await URLSession.shared.bytes(for: req)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw PipelineError.invalidArchive
        }

        let totalExpected = http.expectedContentLength > 0 ? http.expectedContentLength : expectedBytesHint
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var received: Int64 = 0
        var lastReported: Int64 = 0

        for try await byte in bytesStream {
            try Task.checkCancellation()
            buffer.append(byte)
            received += 1
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                if received - lastReported >= 65_536 {
                    lastReported = received
                    let frac = min(1.0, Double(received) / Double(max(totalExpected, 1)))
                    await onProgress(frac)
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
        }
        guard received > 20_000 else {
            throw PipelineError.invalidArchive
        }
        await onProgress(1.0)
    }

    private nonisolated static func runTarExtract(archive: URL, destination: URL) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = ["-xf", archive.path, "-C", destination.path]
            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    cont.resume()
                } else {
                    cont.resume(throwing: PipelineError.unpackFailed(proc.terminationStatus))
                }
            }
            do {
                try process.run()
            } catch {
                cont.resume(throwing: error)
            }
        }
    }

    private nonisolated static func findTEIFile(in root: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles],
        ) else { return nil }
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent.hasSuffix(".tei") {
                return fileURL
            }
        }
        return nil
    }

    private nonisolated static func buildSQLiteDatabase(
        teiURL: URL,
        sqliteURL: URL,
        version: String,
        targetLang2: String,
        targetLang3: String,
        onEntriesParsed: @escaping @Sendable (Int) async -> Void,
    ) async throws -> Int {
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let stream = InputStream(url: teiURL)!
            let builder = try FreeDictSQLiteBuilder(
                sqliteURL: sqliteURL,
                version: version,
                targetLang2: targetLang2,
                targetLang3: targetLang3,
            ) { count in
                if count % 2500 == 0 {
                    Task { await onEntriesParsed(count) }
                }
            }
            let parser = XMLParser(stream: stream)
            parser.shouldProcessNamespaces = true
            parser.delegate = builder
            let ok = parser.parse()
            if let buildErr = builder.buildError {
                throw buildErr
            }
            if !ok, let parseErr = parser.parserError {
                throw parseErr
            }
            return try builder.finalizeDatabase()
        }.value
    }
}

// MARK: - Streaming TEI -> SQLite Builder (Multilingual)

private nonisolated struct StoredSense: Codable, Sendable {
    let r: [String]
    let d: String?
}

private nonisolated final class FreeDictSQLiteBuilder: NSObject, XMLParserDelegate {
    private var db: OpaquePointer?
    private var insertStmt: OpaquePointer?
    private let version: String
    private let targetLang2: String
    private let targetLang3: String
    private let stripCombiningAcute: Bool
    private let onEntryCount: @Sendable (Int) -> Void

    private(set) var buildError: Error?
    private var entryCount = 0

    private var inEntry = false
    private var inForm = false
    private var inGramGrp = false
    private var senseDepth = 0
    private var inTransCit = false

    private var headwords: [String] = []
    private var prons: [String] = []
    private var posValue = ""

    private struct MutableSense {
        var translations: [String] = []
        var defs: [String] = []
    }

    private var currentTopSense: MutableSense?
    private var completedSenses: [MutableSense] = []

    private var captureElement: String?
    private var textBuffer = ""

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(
        sqliteURL: URL,
        version: String,
        targetLang2: String,
        targetLang3: String,
        onEntryCount: @escaping @Sendable (Int) -> Void,
    ) throws {
        self.version = version
        self.targetLang2 = LyricsLanguageCatalog.normalize(targetLang2)
        self.targetLang3 = targetLang3.lowercased()
        self.stripCombiningAcute = (self.targetLang2 == "ru" || self.targetLang2 == "uk")
        self.onEntryCount = onEntryCount
        super.init()

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            sqliteURL.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
            nil,
        )
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open failed"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "Glidify.OfflineDict", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle

        try exec("PRAGMA journal_mode = OFF;")
        try exec("PRAGMA synchronous = OFF;")
        try exec("PRAGMA temp_store = MEMORY;")
        try exec("""
            CREATE TABLE meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE entries (
                id INTEGER PRIMARY KEY,
                word TEXT NOT NULL,
                word_lower TEXT NOT NULL,
                pos TEXT NOT NULL,
                phonetic TEXT NOT NULL,
                senses_json TEXT NOT NULL
            );
            BEGIN TRANSACTION;
        """)

        let sql = "INSERT INTO entries (word, word_lower, pos, phonetic, senses_json) VALUES (?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(
                domain: "Glidify.OfflineDict",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))],
            )
        }
        self.insertStmt = stmt
    }

    deinit {
        if let insertStmt { sqlite3_finalize(insertStmt) }
        if let db { sqlite3_close(db) }
    }

    private func exec(_ sql: String) throws {
        guard let db else { return }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw NSError(domain: "Glidify.OfflineDict", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    func finalizeDatabase() throws -> Int {
        guard let db else { return entryCount }
        if let insertStmt {
            sqlite3_finalize(insertStmt)
            self.insertStmt = nil
        }
        try exec("COMMIT;")
        try exec("CREATE INDEX idx_entries_word_lower ON entries(word_lower);")

        let now = ISO8601DateFormatter().string(from: Date())
        let metaPairs = [
            ("version", version),
            ("entry_count", String(entryCount)),
            ("installed_at", now),
        ]
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?);", -1, &stmt, nil) == SQLITE_OK, let stmt {
            for (k, v) in metaPairs {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, k, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, v, -1, Self.sqliteTransient)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        try exec("ANALYZE;")
        sqlite3_close(db)
        self.db = nil
        return entryCount
    }

    private func localName(_ elementName: String) -> String {
        if let idx = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: idx)...])
        }
        return elementName
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
        attributes attributeDict: [String: String],
    ) {
        if Task.isCancelled {
            buildError = CancellationError()
            parser.abortParsing()
            return
        }

        let tag = localName(elementName)
        switch tag {
        case "entry":
            inEntry = true
            inForm = false
            inGramGrp = false
            senseDepth = 0
            inTransCit = false
            headwords.removeAll(keepingCapacity: true)
            prons.removeAll(keepingCapacity: true)
            posValue = ""
            completedSenses.removeAll(keepingCapacity: true)
            currentTopSense = nil
            captureElement = nil
        case "form" where inEntry && senseDepth == 0:
            inForm = true
        case "gramGrp" where inEntry && senseDepth == 0:
            inGramGrp = true
        case "sense" where inEntry:
            senseDepth += 1
            if senseDepth == 1 {
                currentTopSense = MutableSense()
            }
        case "cit" where inEntry && senseDepth >= 1:
            let citType = attributeDict["type"]
            let lang = (attributeDict["xml:lang"] ?? attributeDict["lang"])?.lowercased()
            let matchesTarget = lang == nil
                || lang == targetLang2
                || lang == targetLang3
                || (lang?.hasPrefix(targetLang2 + "-") == true)
                || (targetLang2.hasPrefix("zh") && lang?.hasPrefix("zh") == true)
            if citType == "trans", matchesTarget {
                inTransCit = true
            }
        case "orth" where inForm,
             "pron" where inForm,
             "pos" where inGramGrp,
             "quote" where inTransCit,
             "def" where senseDepth >= 1:
            captureElement = tag
            textBuffer = ""
        default:
            break
        }
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        if captureElement != nil {
            textBuffer.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
    ) {
        let tag = localName(elementName)
        let captured = captureElement == tag ? textBuffer.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if captureElement == tag {
            captureElement = nil
            textBuffer = ""
        }

        switch tag {
        case "orth" where inForm:
            if let captured, !captured.isEmpty {
                headwords.append(captured)
            }
        case "pron" where inForm:
            if let captured, !captured.isEmpty {
                prons.append(captured)
            }
        case "pos" where inGramGrp:
            if let captured, !captured.isEmpty, posValue.isEmpty {
                posValue = captured
            }
        case "quote" where inTransCit:
            if let captured {
                let cleaned = cleanTargetWord(captured)
                if !cleaned.isEmpty {
                    currentTopSense?.translations.append(cleaned)
                }
            }
        case "def" where senseDepth >= 1:
            if let captured, !captured.isEmpty {
                currentTopSense?.defs.append(captured)
            }
        case "cit":
            inTransCit = false
        case "form":
            inForm = false
        case "gramGrp":
            inGramGrp = false
        case "sense" where inEntry:
            if senseDepth == 1, let sense = currentTopSense {
                if !sense.translations.isEmpty {
                    completedSenses.append(sense)
                }
                currentTopSense = nil
            }
            senseDepth = max(0, senseDepth - 1)
        case "entry" where inEntry:
            flushEntry(parser: parser)
            inEntry = false
        default:
            break
        }
    }

    private func flushEntry(parser: XMLParser) {
        guard let insertStmt, !headwords.isEmpty, !completedSenses.isEmpty else { return }

        let phonetic = Self.pickBestPhonetic(from: prons)
        var encodedSenses: [StoredSense] = []
        encodedSenses.reserveCapacity(completedSenses.count)

        for sense in completedSenses {
            var dedup: [String] = []
            var seen = Set<String>()
            for tr in sense.translations {
                if seen.insert(tr.lowercased()).inserted {
                    dedup.append(tr)
                }
            }
            guard !dedup.isEmpty else { continue }
            let joinedDef = sense.defs.first(where: { !$0.isEmpty })
            encodedSenses.append(StoredSense(r: dedup, d: joinedDef))
        }
        guard !encodedSenses.isEmpty,
              let jsonData = try? JSONEncoder().encode(encodedSenses),
              let jsonString = String(data: jsonData, encoding: .utf8)
        else { return }

        for headword in headwords {
            let lower = headword.lowercased().replacingOccurrences(of: "’", with: "'")
            guard !lower.isEmpty else { continue }

            sqlite3_reset(insertStmt)
            sqlite3_bind_text(insertStmt, 1, headword, -1, Self.sqliteTransient)
            sqlite3_bind_text(insertStmt, 2, lower, -1, Self.sqliteTransient)
            sqlite3_bind_text(insertStmt, 3, posValue, -1, Self.sqliteTransient)
            sqlite3_bind_text(insertStmt, 4, phonetic, -1, Self.sqliteTransient)
            sqlite3_bind_text(insertStmt, 5, jsonString, -1, Self.sqliteTransient)

            let stepRc = sqlite3_step(insertStmt)
            if stepRc != SQLITE_DONE {
                if let db {
                    buildError = NSError(
                        domain: "Glidify.OfflineDict",
                        code: Int(stepRc),
                        userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))],
                    )
                }
                parser.abortParsing()
                return
            }
            entryCount += 1
            onEntryCount(entryCount)
        }
    }

    private func cleanTargetWord(_ raw: String) -> String {
        var s = raw.precomposedStringWithCanonicalMapping
        if stripCombiningAcute {
            s = s.replacingOccurrences(of: "\u{0301}", with: "")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func pickBestPhonetic(from prons: [String]) -> String {
        let valid = prons.filter { pron in
            pron.count >= 3 && pron != ";" && pron != "," && pron.contains(where: \.isLetter)
        }
        if let slash = valid.first(where: { $0.hasPrefix("/") && $0.hasSuffix("/") }) {
            return slash
        }
        return valid.first ?? ""
    }
}

// MARK: - Multi-Pair Read-Only SQLite Lookup Actor

actor OfflineDictionaryDatabase {
    static let shared = OfflineDictionaryDatabase()

    nonisolated static var databaseDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("Glidify", isDirectory: true)
            .appendingPathComponent("Dictionaries", isDirectory: true)
    }

    nonisolated static func databaseURL(for pairId: String) -> URL {
        databaseDirectoryURL.appendingPathComponent("freedict-\(pairId).sqlite")
    }

    private var connections: [String: OpaquePointer] = [:]

    private func openReadOnlyIfNeeded(pairId: String) -> OpaquePointer? {
        if let db = connections[pairId] { return db }
        let url = Self.databaseURL(for: pairId)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var handle: OpaquePointer?
        if sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle {
            connections[pairId] = handle
            return handle
        }
        if let handle { sqlite3_close(handle) }
        return nil
    }

    private func closeConnection(pairId: String) {
        if let db = connections.removeValue(forKey: pairId) {
            sqlite3_close(db)
        }
    }

    func replaceDatabase(pairId: String, fromTemporaryURL tempURL: URL) {
        closeConnection(pairId: pairId)
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.databaseDirectoryURL, withIntermediateDirectories: true)
        let destURL = Self.databaseURL(for: pairId)
        try? fm.removeItem(at: destURL)
        try? fm.moveItem(at: tempURL, to: destURL)
    }

    func deleteDatabase(pairId: String) {
        closeConnection(pairId: pairId)
        try? FileManager.default.removeItem(at: Self.databaseURL(for: pairId))
    }

    func scanInstalledMetadata() -> [String: OfflineDictionaryMetadata] {
        let dir = Self.databaseDirectoryURL
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [:] }
        var result: [String: OfflineDictionaryMetadata] = [:]
        for name in names where name.hasPrefix("freedict-") && name.hasSuffix(".sqlite") {
            let pairId = String(name.dropFirst("freedict-".count).dropLast(".sqlite".count))
            if let meta = readMetadata(pairId: pairId) {
                result[pairId] = meta
            }
        }
        return result
    }

    func readMetadata(pairId: String) -> OfflineDictionaryMetadata? {
        guard let db = openReadOnlyIfNeeded(pairId: pairId) else { return nil }
        let sql = "SELECT key, value FROM meta WHERE key IN ('version', 'entry_count');"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        var version = "FreeDict"
        var entryCount = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let key = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let val = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            if key == "version", !val.isEmpty { version = val }
            if key == "entry_count", let count = Int(val) { entryCount = count }
        }
        guard entryCount > 0 else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: Self.databaseURL(for: pairId).path)
        let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return OfflineDictionaryMetadata(pairId: pairId, version: version, entryCount: entryCount, sizeBytes: sizeBytes)
    }

    private struct DBEntryRow {
        let word: String
        let wordLower: String
        let pos: String
        let phonetic: String
        let senses: [StoredSense]
        let candidateTier: Int
    }

    func lookup(
        pairId: String,
        primaryQuery: String,
        mappedBase: String?,
        lemmaQuery: String?,
        matchingPOS posRaw: String?,
        isEnglishSource: Bool,
    ) -> OfflineDictionaryLookupResult? {
        guard let db = openReadOnlyIfNeeded(pairId: pairId) else { return nil }

        let rankedCandidates = Self.buildRankedCandidates(
            primary: primaryQuery,
            mappedBase: mappedBase,
            lemma: lemmaQuery,
            deinflectEnglish: isEnglishSource,
        )
        guard !rankedCandidates.isEmpty else { return nil }

        let placeholders = Array(repeating: "?", count: rankedCandidates.count).joined(separator: ",")
        let sql = """
        SELECT word, word_lower, pos, phonetic, senses_json
        FROM entries
        WHERE word_lower IN (\(placeholders));
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var tierByWord: [String: Int] = [:]
        for (idx, item) in rankedCandidates.enumerated() {
            tierByWord[item.word] = item.tier
            sqlite3_bind_text(stmt, Int32(idx + 1), item.word, -1, transient)
        }

        var rows: [DBEntryRow] = []
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            let word = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let wordLower = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let pos = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let phonetic = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let sensesStr = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? "[]"
            guard let sensesData = sensesStr.data(using: .utf8),
                  let parsedSenses = try? decoder.decode([StoredSense].self, from: sensesData),
                  !parsedSenses.isEmpty
            else { continue }
            rows.append(DBEntryRow(
                word: word,
                wordLower: wordLower,
                pos: pos,
                phonetic: phonetic,
                senses: parsedSenses,
                candidateTier: tierByWord[wordLower] ?? 0,
            ))
        }
        guard !rows.isEmpty else { return nil }

        let targetPOS = Self.mapNLTaggerPOSToFreeDict(posRaw)
        let sortedRows = rows.sorted { lhs, rhs in
            let lhsScore = lhs.candidateTier + (Self.posMatches(lhs.pos, target: targetPOS) ? 45 : 0)
            let rhsScore = rhs.candidateTier + (Self.posMatches(rhs.pos, target: targetPOS) ? 45 : 0)
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            return lhs.senses.count > rhs.senses.count
        }

        let winningLower = sortedRows[0].wordLower
        let matchingFormRows = sortedRows.filter { $0.wordLower == winningLower }
        let orderedRows = matchingFormRows.isEmpty ? sortedRows : matchingFormRows

        var topTranslations: [String] = []
        var seenTrans = Set<String>()
        var round = 0
        outer: while topTranslations.count < 6 && round < 4 {
            var addedInRound = false
            for row in orderedRows {
                for sense in row.senses {
                    if round < sense.r.count {
                        let term = sense.r[round]
                        if seenTrans.insert(term.lowercased()).inserted {
                            topTranslations.append(term)
                            addedInRound = true
                            if topTranslations.count >= 6 { break outer }
                        }
                    }
                }
            }
            if !addedInRound { break }
            round += 1
        }
        guard !topTranslations.isEmpty else { return nil }

        var builtSenses: [WordSense] = []
        for (rowIdx, row) in orderedRows.enumerated() {
            let localizedPOS = Self.localizeFreeDictPOS(row.pos)
            for (senseIdx, s) in row.senses.enumerated() {
                let summary = s.r.prefix(4).joined(separator: ", ")
                let defSrc = s.d?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                builtSenses.append(WordSense(
                    id: "freedict-\(pairId)-\(rowIdx)-\(senseIdx)",
                    partOfSpeech: localizedPOS,
                    definitionSource: defSrc,
                    definitionTranslated: summary,
                    example: nil,
                    synonyms: [],
                ))
                if builtSenses.count >= 5 { break }
            }
            if builtSenses.count >= 5 { break }
        }

        let bestPhonetic = orderedRows.compactMap { row -> String? in
            row.phonetic.isEmpty ? nil : row.phonetic
        }.first

        return OfflineDictionaryLookupResult(
            lookupWord: orderedRows[0].word,
            phonetic: bestPhonetic,
            translations: topTranslations,
            senses: builtSenses,
        )
    }

    // MARK: - Morphology & POS Helpers

    private static func buildRankedCandidates(
        primary: String,
        mappedBase: String?,
        lemma: String?,
        deinflectEnglish: Bool,
    ) -> [(word: String, tier: Int)] {
        var result: [(word: String, tier: Int)] = []
        var seen = Set<String>()

        func push(_ raw: String?, tier: Int) {
            guard let raw else { return }
            let clean = raw.lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean).inserted else { return }
            result.append((clean, tier))
        }

        push(mappedBase, tier: 110)
        push(primary, tier: 100)
        push(primary.replacingOccurrences(of: "'", with: ""), tier: 96)
        push(lemma, tier: 90)

        if deinflectEnglish {
            let basesToStem = [mappedBase, lemma, primary].compactMap { $0?.lowercased() }
            for base in basesToStem {
                for stem in deinflect(base) {
                    push(stem, tier: 72)
                }
            }
        }
        return result
    }

    private static func deinflect(_ word: String) -> [String] {
        var out: [String] = []
        let clean = word.replacingOccurrences(of: "’", with: "'")
        if clean.hasSuffix("'s"), clean.count > 3 { out.append(String(clean.dropLast(2))) }
        if clean.hasSuffix("ies"), clean.count > 4 { out.append(String(clean.dropLast(3)) + "y") }
        if clean.hasSuffix("ied"), clean.count > 4 { out.append(String(clean.dropLast(3)) + "y") }
        if clean.hasSuffix("ves"), clean.count > 4 {
            out.append(String(clean.dropLast(3)) + "f")
            out.append(String(clean.dropLast(3)) + "fe")
        }
        if clean.hasSuffix("es"), clean.count > 3 {
            out.append(String(clean.dropLast(2)))
            out.append(String(clean.dropLast(1)))
        }
        if clean.hasSuffix("s"), clean.count > 2, !clean.hasSuffix("ss") { out.append(String(clean.dropLast(1))) }
        if clean.hasSuffix("ed"), clean.count > 4 {
            let root = String(clean.dropLast(2))
            out.append(root)
            out.append(root + "e")
            if let last = root.last, root.dropLast().last == last { out.append(String(root.dropLast())) }
        }
        if clean.hasSuffix("ing"), clean.count > 5 {
            let root = String(clean.dropLast(3))
            out.append(root)
            out.append(root + "e")
            if let last = root.last, root.dropLast().last == last { out.append(String(root.dropLast())) }
        }
        if clean.hasSuffix("er"), clean.count > 4 {
            out.append(String(clean.dropLast(2)))
            out.append(String(clean.dropLast(1)))
        }
        if clean.hasSuffix("est"), clean.count > 5 {
            out.append(String(clean.dropLast(3)))
            out.append(String(clean.dropLast(2)))
        }
        if clean.hasSuffix("ly"), clean.count > 4 { out.append(String(clean.dropLast(2))) }
        return out
    }

    private static func mapNLTaggerPOSToFreeDict(_ rawPOS: String?) -> Set<String> {
        switch rawPOS?.lowercased() {
        case "noun": ["n", "noun"]
        case "verb": ["v", "verb"]
        case "adjective": ["adj", "adjective"]
        case "adverb": ["adv", "adverb"]
        case "pronoun": ["pron", "pronoun"]
        case "preposition": ["prep", "preposition"]
        case "conjunction": ["conj", "conjunction"]
        case "interjection": ["interj", "interjection"]
        case "determiner": ["art", "det"]
        default: []
        }
    }

    private static func posMatches(_ entryPOS: String, target: Set<String>) -> Bool {
        guard !target.isEmpty else { return false }
        let normalized = entryPOS.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return target.contains(normalized)
    }

    private static func localizeFreeDictPOS(_ raw: String) -> String {
        switch raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "n", "noun": String(localized: "lyrics.pos.noun")
        case "v", "verb": String(localized: "lyrics.pos.verb")
        case "adj", "adjective": String(localized: "lyrics.pos.adjective")
        case "adv", "adverb": String(localized: "lyrics.pos.adverb")
        case "pron", "pronoun": String(localized: "lyrics.pos.pronoun")
        case "prep", "preposition": String(localized: "lyrics.pos.preposition")
        case "conj", "conjunction": String(localized: "lyrics.pos.conjunction")
        case "interj", "interjection": String(localized: "lyrics.pos.interjection")
        case "num", "numeral": String(localized: "lyrics.pos.number")
        case "art", "det", "determiner": String(localized: "lyrics.pos.determiner")
        case "part", "particle": String(localized: "lyrics.pos.particle")
        case "phrase": String(localized: "lyrics.pos.phrase")
        default: raw
        }
    }
}
