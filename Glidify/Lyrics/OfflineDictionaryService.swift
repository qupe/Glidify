//
//  OfflineDictionaryService.swift
//  Spotifly
//
//  On-demand downloadable FreeDict (WikiDict) English–Russian SQLite dictionary:
//  ~64,000 headwords with IPA transcriptions, parts of speech, Russian translations,
//  and English glosses, running in <1 ms with virtually zero RAM overhead.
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

    private(set) var state: OfflineDictionaryState = .notInstalled
    private var downloadTask: Task<Void, Never>?

    var isInstalled: Bool {
        if case .installed = state { return true }
        return false
    }

    var isBusy: Bool {
        if case .downloading = state { return true }
        return false
    }

    private init() {
        refreshState()
    }

    func refreshState() {
        guard !isBusy else { return }
        Task {
            if let meta = await OfflineDictionaryDatabase.shared.readMetadata() {
                if !isBusy {
                    state = .installed(version: meta.version, entryCount: meta.entryCount, sizeBytes: meta.sizeBytes)
                }
            } else if !isBusy {
                state = .notInstalled
            }
        }
    }

    func downloadDictionary() {
        guard !isBusy else { return }

        downloadTask?.cancel()
        state = .downloading(progress: 0.02, stage: .fetchingCatalog)

        downloadTask = Task { [weak self] in
            guard self != nil else { return }
            do {
                let installedMeta = try await Self.fetchUnpackAndIndex { progress, stage in
                    await MainActor.run {
                        let store = OfflineDictionaryStore.shared
                        guard store.isBusy else { return }
                        store.state = .downloading(progress: progress, stage: stage)
                    }
                }
                guard !Task.isCancelled else { return }
                self?.state = .installed(
                    version: installedMeta.version,
                    entryCount: installedMeta.entryCount,
                    sizeBytes: installedMeta.sizeBytes,
                )
                WordInsightStore.shared.invalidateAll()
            } catch is CancellationError {
                self?.state = .notInstalled
                self?.refreshState()
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
            self?.downloadTask = nil
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        state = .notInstalled
        refreshState()
    }

    func deleteDictionary() {
        downloadTask?.cancel()
        downloadTask = nil
        Task {
            await OfflineDictionaryDatabase.shared.deleteDatabase()
            state = .notInstalled
            WordInsightStore.shared.invalidateAll()
        }
    }

    // MARK: - Pipeline

    private struct CatalogEntry: Decodable {
        struct Release: Decodable {
            let URL: String
            let platform: String
            let version: String?
            let size: String?
        }

        let name: String
        let edition: String?
        let releases: [Release]?
    }

    private enum PipelineError: LocalizedError {
        case invalidArchive
        case unpackFailed(Int32)
        case teiNotFound
        case sqliteFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidArchive: "Downloaded dictionary archive is invalid or incomplete."
            case let .unpackFailed(code): "Could not unpack dictionary archive (tar exited \(code))."
            case .teiNotFound: "Could not find eng-rus.tei inside dictionary archive."
            case let .sqliteFailed(msg): "Dictionary index error: \(msg)"
            }
        }
    }

    private nonisolated static let catalogURL = URL(string: "https://freedict.org/freedict-database.json")!
    private nonisolated static let fallbackSourceURL = URL(
        string: "https://download.freedict.org/dictionaries/eng-rus/2026.12.07/freedict-eng-rus-2026.12.07.src.tar.xz",
    )!
    private nonisolated static let fallbackVersion = "2026.12.07"

    private nonisolated static func fetchUnpackAndIndex(
        onProgress: @escaping @Sendable (Double, OfflineDictionaryStage) async -> Void,
    ) async throws -> (version: String, entryCount: Int, sizeBytes: Int64) {
        let (archiveURL, version, expectedBytes) = await resolveReleaseInfo()
        try Task.checkCancellation()
        await onProgress(0.06, .downloadingArchive)

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("glidify-dict-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let tarPath = workDir.appendingPathComponent("eng-rus.src.tar.xz")
        try await downloadFile(from: archiveURL, to: tarPath, expectedBytesHint: expectedBytes) { fraction in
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
        let tempSQLite = workDir.appendingPathComponent("freedict-eng-rus.sqlite.tmp")

        let entryCount = try await buildSQLiteDatabase(teiURL: teiURL, sqliteURL: tempSQLite, version: version) { parsedCount in
            let frac = min(1.0, Double(parsedCount) / 65_000.0)
            await onProgress(0.76 + frac * 0.22, .indexing)
        }
        try Task.checkCancellation()

        let finalSQLite = OfflineDictionaryDatabase.databaseURL
        await OfflineDictionaryDatabase.shared.replaceDatabase(fromTemporaryURL: tempSQLite)

        let attrs = try? fm.attributesOfItem(atPath: finalSQLite.path)
        let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return (version: version, entryCount: entryCount, sizeBytes: sizeBytes)
    }

    private nonisolated static func resolveReleaseInfo() async -> (url: URL, version: String, expectedBytes: Int64) {
        var req = URLRequest(url: catalogURL, timeoutInterval: 10)
        req.assumesHTTP3Capable = false
        req.setValue("Glidify/1.0", forHTTPHeaderField: "User-Agent")

        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode),
           let catalog = try? JSONDecoder().decode([CatalogEntry].self, from: data),
           let engRus = catalog.first(where: { $0.name == "eng-rus" }),
           let srcRelease = engRus.releases?.first(where: { $0.platform == "src" }),
           let url = URL(string: srcRelease.URL)
        {
            let bytes = Int64(srcRelease.size ?? "") ?? 2_900_000
            let ver = srcRelease.version ?? engRus.edition ?? fallbackVersion
            return (url, ver, bytes)
        }
        return (fallbackSourceURL, fallbackVersion, 2_900_000)
    }

    private nonisolated static func downloadFile(
        from remoteURL: URL,
        to destinationURL: URL,
        expectedBytesHint: Int64,
        onProgress: @escaping @Sendable (Double) async -> Void,
    ) async throws {
        var req = URLRequest(url: remoteURL, timeoutInterval: 120)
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
        guard received > 100_000 else {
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
        onEntriesParsed: @escaping @Sendable (Int) async -> Void,
    ) async throws -> Int {
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let stream = InputStream(url: teiURL)!
            let builder = try FreeDictSQLiteBuilder(sqliteURL: sqliteURL, version: version) { count in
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
            let total = try builder.finalizeDatabase()
            return total
        }.value
    }
}

// MARK: - Streaming TEI -> SQLite Builder

private nonisolated struct StoredSense: Codable, Sendable {
    let r: [String]
    let d: String?
}

private nonisolated final class FreeDictSQLiteBuilder: NSObject, XMLParserDelegate {
    private var db: OpaquePointer?
    private var insertStmt: OpaquePointer?
    private let version: String
    private let onEntryCount: @Sendable (Int) -> Void

    private(set) var buildError: Error?
    private var entryCount = 0

    // Per-entry parser state
    private var inEntry = false
    private var inForm = false
    private var inGramGrp = false
    private var senseDepth = 0
    private var inTransCit = false

    private var headwords: [String] = []
    private var prons: [String] = []
    private var posValue = ""

    private struct MutableSense {
        var ru: [String] = []
        var defs: [String] = []
    }

    private var currentTopSense: MutableSense?
    private var completedSenses: [MutableSense] = []

    private var captureElement: String?
    private var textBuffer = ""

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(sqliteURL: URL, version: String, onEntryCount: @escaping @Sendable (Int) -> Void) throws {
        self.version = version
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

    // MARK: XMLParserDelegate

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
            let lang = attributeDict["xml:lang"] ?? attributeDict["lang"]
            if citType == "trans", (lang == nil || lang == "ru") {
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
                let cleaned = Self.cleanRussianWord(captured)
                if !cleaned.isEmpty {
                    currentTopSense?.ru.append(cleaned)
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
                if !sense.ru.isEmpty {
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
            var dedupRu: [String] = []
            var seen = Set<String>()
            for ru in sense.ru {
                if seen.insert(ru.lowercased()).inserted {
                    dedupRu.append(ru)
                }
            }
            guard !dedupRu.isEmpty else { continue }
            let joinedDef = sense.defs.first(where: { !$0.isEmpty })
            encodedSenses.append(StoredSense(r: dedupRu, d: joinedDef))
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

    private static func cleanRussianWord(_ raw: String) -> String {
        raw.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\u{0301}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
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

// MARK: - Fast Read-Only SQLite Lookup Actor

actor OfflineDictionaryDatabase {
    static let shared = OfflineDictionaryDatabase()

    nonisolated static var databaseDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("Glidify", isDirectory: true)
            .appendingPathComponent("Dictionaries", isDirectory: true)
    }

    nonisolated static var databaseURL: URL {
        databaseDirectoryURL.appendingPathComponent("freedict-eng-rus.sqlite")
    }

    private var db: OpaquePointer?

    private func openReadOnlyIfNeeded() -> OpaquePointer? {
        if let db { return db }
        let url = Self.databaseURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var handle: OpaquePointer?
        if sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle {
            db = handle
            return handle
        }
        if let handle { sqlite3_close(handle) }
        return nil
    }

    private func closeConnection() {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    func replaceDatabase(fromTemporaryURL tempURL: URL) {
        closeConnection()
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.databaseDirectoryURL, withIntermediateDirectories: true)
        let destURL = Self.databaseURL
        try? fm.removeItem(at: destURL)
        try? fm.moveItem(at: tempURL, to: destURL)
    }

    func deleteDatabase() {
        closeConnection()
        try? FileManager.default.removeItem(at: Self.databaseURL)
    }

    func readMetadata() -> (version: String, entryCount: Int, sizeBytes: Int64)? {
        guard let db = openReadOnlyIfNeeded() else { return nil }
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
        let attrs = try? FileManager.default.attributesOfItem(atPath: Self.databaseURL.path)
        let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return (version, entryCount, sizeBytes)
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
        primaryQuery: String,
        mappedBase: String?,
        lemmaQuery: String?,
        matchingPOS posRaw: String?,
    ) -> OfflineDictionaryLookupResult? {
        guard let db = openReadOnlyIfNeeded() else { return nil }

        let rankedCandidates = Self.buildRankedCandidates(
            primary: primaryQuery,
            mappedBase: mappedBase,
            lemma: lemmaQuery,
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

        // Only keep rows sharing the winning surface form (or its inflected/lemma sibling) so unrelated stems don't mix.
        let winningLower = sortedRows[0].wordLower
        let matchingFormRows = sortedRows.filter { $0.wordLower == winningLower }
        let orderedRows = matchingFormRows.isEmpty ? sortedRows : matchingFormRows

        // Breadth-first collection of top Russian translations across prioritized POS senses.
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
                let ruSummary = s.r.prefix(4).joined(separator: ", ")
                let defEn = s.d?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                builtSenses.append(WordSense(
                    id: "freedict-\(rowIdx)-\(senseIdx)",
                    partOfSpeech: localizedPOS,
                    definitionEn: defEn,
                    definitionRu: ruSummary,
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

        let basesToStem = [mappedBase, lemma, primary].compactMap { $0?.lowercased() }
        for base in basesToStem {
            for stem in deinflect(base) {
                push(stem, tier: 72)
            }
        }
        return result
    }

    private static func deinflect(_ word: String) -> [String] {
        var out: [String] = []
        let clean = word.replacingOccurrences(of: "’", with: "'")
        if clean.hasSuffix("'s"), clean.count > 3 {
            out.append(String(clean.dropLast(2)))
        }
        if clean.hasSuffix("ies"), clean.count > 4 {
            out.append(String(clean.dropLast(3)) + "y")
        }
        if clean.hasSuffix("ied"), clean.count > 4 {
            out.append(String(clean.dropLast(3)) + "y")
        }
        if clean.hasSuffix("ves"), clean.count > 4 {
            out.append(String(clean.dropLast(3)) + "f")
            out.append(String(clean.dropLast(3)) + "fe")
        }
        if clean.hasSuffix("es"), clean.count > 3 {
            out.append(String(clean.dropLast(2)))
            out.append(String(clean.dropLast(1)))
        }
        if clean.hasSuffix("s"), clean.count > 2, !clean.hasSuffix("ss") {
            out.append(String(clean.dropLast(1)))
        }
        if clean.hasSuffix("ed"), clean.count > 4 {
            let root = String(clean.dropLast(2))
            out.append(root)
            out.append(root + "e")
            if let last = root.last, root.dropLast().last == last {
                out.append(String(root.dropLast()))
            }
        }
        if clean.hasSuffix("ing"), clean.count > 5 {
            let root = String(clean.dropLast(3))
            out.append(root)
            out.append(root + "e")
            if let last = root.last, root.dropLast().last == last {
                out.append(String(root.dropLast()))
            }
        }
        if clean.hasSuffix("er"), clean.count > 4 {
            out.append(String(clean.dropLast(2)))
            out.append(String(clean.dropLast(1)))
        }
        if clean.hasSuffix("est"), clean.count > 5 {
            out.append(String(clean.dropLast(3)))
            out.append(String(clean.dropLast(2)))
        }
        if clean.hasSuffix("ly"), clean.count > 4 {
            out.append(String(clean.dropLast(2)))
        }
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
        case "n", "noun": "сущ."
        case "v", "verb": "гл."
        case "adj", "adjective": "прил."
        case "adv", "adverb": "нареч."
        case "pron", "pronoun": "мест."
        case "prep", "preposition": "предл."
        case "conj", "conjunction": "союз"
        case "interj", "interjection": "межд."
        case "num", "numeral": "числ."
        case "art", "det", "determiner": "арт."
        case "part", "particle": "част."
        case "phrase": "фраза"
        default: raw
        }
    }
}
