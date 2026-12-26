//
//  LocalLibraryStore.swift
//  Glidify
//
//  Indexes local audio folders and files via security-scoped bookmarks, reads metadata/artwork
//  off the main thread, and persists the index to Application Support.
//

import AppKit
import AVFoundation
import CryptoKit
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class LocalLibraryStore {
    static let shared = LocalLibraryStore()

    private static let showInSidebarKey = "localFiles.showInSidebar.v1"

    var showInSidebar: Bool {
        didSet {
            UserDefaults.standard.set(showInSidebar, forKey: Self.showInSidebarKey)
        }
    }

    private(set) var folders: [LocalFolderBookmark] = []
    private(set) var tracks: [LocalTrack] = [] {
        didSet {
            rebuildTrackIndexes()
        }
    }
    private(set) var isScanning = false
    private(set) var lastError: String?

    @ObservationIgnored private var tracksById: [String: LocalTrack] = [:]
    @ObservationIgnored private var cachedTotalSizeBytes: Int64 = 0
    @ObservationIgnored private var cachedTotalDurationMs: Int = 0
    private var activeScopedFolders: [String: URL] = [:]
    private var scanTask: Task<Void, Never>?

    var totalSizeBytes: Int64 {
        _ = tracks.count
        return cachedTotalSizeBytes
    }

    var totalDurationMs: Int {
        _ = tracks.count
        return cachedTotalDurationMs
    }

    private func rebuildTrackIndexes() {
        var map: [String: LocalTrack] = [:]
        map.reserveCapacity(tracks.count)
        var sizeSum: Int64 = 0
        var durSum: Int = 0
        for track in tracks {
            map[track.id] = track
            sizeSum += track.fileSizeBytes
            durSum += track.durationMs
        }
        tracksById = map
        cachedTotalSizeBytes = sizeSum
        cachedTotalDurationMs = durSum
    }

    private nonisolated struct PersistedPayload: Codable, Sendable {
        var folders: [LocalFolderBookmark]
        var tracks: [LocalTrack]
    }

    private init() {
        showInSidebar = UserDefaults.standard.object(forKey: Self.showInSidebarKey) as? Bool ?? true
        loadFromDisk()
        refreshIncompleteMetadataIfNeeded()
    }

    /// Re-parses previously saved tracks whose FLAC tags/artwork were missed or whose artist was parsed as a track number.
    private func refreshIncompleteMetadataIfNeeded() {
        let candidates = tracks.filter { track in
            let isFlacMissingMeta = track.formatLabel.uppercased() == "FLAC"
                && (track.artworkFileName == nil || track.album.isEmpty || track.artist.isEmpty || track.artist.allSatisfy(\.isNumber))
            let hasNumericArtist = !track.artist.isEmpty && track.artist.allSatisfy(\.isNumber)
            return isFlacMissingMeta || hasNumericArtist
        }
        guard !candidates.isEmpty else { return }
        Task { [weak self] in
            var updates: [String: LocalTrack] = [:]
            for old in candidates {
                let url = Self.resolveBookmarkStatic(data: old.bookmarkData ?? Data(), fallbackPath: old.filePath)
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let refreshed = await Self.extractTrackMetadata(
                    url: url,
                    id: old.id,
                    folderId: old.folderId,
                    bookmarkData: old.bookmarkData,
                ) {
                    updates[old.id] = refreshed
                }
            }
            guard let self, !updates.isEmpty else { return }
            self.tracks = self.tracks.map { updates[$0.id] ?? $0 }
            self.persistToDisk()
        }
    }

    func track(forId id: String?) -> LocalTrack? {
        guard let id else { return nil }
        _ = tracks.count
        return tracksById[id]
    }

    func track(forUri uri: String?) -> LocalTrack? {
        guard let id = LocalTrackURI.trackId(from: uri) else { return nil }
        return track(forId: id)
    }

    /// Resolves a live URL for playback, re-activating the owning folder bookmark when available.
    func resolveAccessibleURL(for track: LocalTrack) -> URL {
        if let folderId = track.folderId,
           let folder = folders.first(where: { $0.id == folderId }),
           let folderURL = resolvedFolderURL(folder)
        {
            if folderURL.startAccessingSecurityScopedResource() {
                activeScopedFolders[folderId] = folderURL
            }
        }
        if let data = track.bookmarkData {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale,
            ) {
                return resolved
            }
        }
        return track.fileURL
    }

    private func resolvedFolderURL(_ folder: LocalFolderBookmark) -> URL? {
        var stale = false
        if let url = try? URL(
            resolvingBookmarkData: folder.bookmarkData,
            options: [.withSecurityScope, .withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale,
        ) {
            return url
        }
        let fallback = URL(fileURLWithPath: folder.lastKnownPath)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    // MARK: - Open Panels

    func presentAddFilesOrFoldersPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Self.allowedContentTypes()
        panel.prompt = String(localized: "local.add_panel.prompt")
        panel.message = String(localized: "local.add_panel.message")

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.addURLs(panel.urls)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    func presentAddFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "local.add_folder")
        panel.message = String(localized: "local.add_panel.message")

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.addURLs(panel.urls)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private static func allowedContentTypes() -> [UTType] {
        var types: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
        for ext in ["flac", "alac", "m4a", "aac", "ogg", "caf"] {
            if let ut = UTType(filenameExtension: ext) {
                types.append(ut)
            }
        }
        return types
    }

    // MARK: - Mutations

    func addURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        lastError = nil

        var newFolders: [LocalFolderBookmark] = []
        var individualFiles: [(url: URL, bookmark: Data?)] = []

        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let bookmark = try? url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil,
            )

            if isDir.boolValue {
                let canonicalPath = url.standardizedFileURL.path
                if !folders.contains(where: { $0.lastKnownPath == canonicalPath })
                    && !newFolders.contains(where: { $0.lastKnownPath == canonicalPath })
                {
                    let folder = LocalFolderBookmark(
                        id: Self.sha256(canonicalPath),
                        displayName: url.lastPathComponent,
                        lastKnownPath: canonicalPath,
                        bookmarkData: bookmark ?? Data(),
                        addedAt: Date(),
                    )
                    newFolders.append(folder)
                }
            } else {
                let ext = url.pathExtension.lowercased()
                if LocalLibraryPaths.supportedExtensions.contains(ext) {
                    individualFiles.append((url.standardizedFileURL, bookmark))
                }
            }
        }

        if !newFolders.isEmpty {
            folders.append(contentsOf: newFolders)
            persistToDisk()
        }

        scan(foldersToScan: newFolders, filesToAdd: individualFiles, replaceFolderIds: [])
    }

    func rescanAllFolders() {
        let allFolderIds = Set(folders.map(\.id))
        scan(foldersToScan: folders, filesToAdd: [], replaceFolderIds: allFolderIds)
    }

    func rescanFolder(id: String) {
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        scan(foldersToScan: [folder], filesToAdd: [], replaceFolderIds: [id])
    }

    func removeFolder(id: String) {
        if let scoped = activeScopedFolders.removeValue(forKey: id) {
            scoped.stopAccessingSecurityScopedResource()
        }
        folders.removeAll { $0.id == id }
        let removedTracks = tracks.filter { $0.folderId == id }
        tracks.removeAll { $0.folderId == id }
        cleanupArtwork(for: removedTracks)
        persistToDisk()
    }

    func removeTrack(id: String) {
        let removed = tracks.filter { $0.id == id }
        tracks.removeAll { $0.id == id }
        cleanupArtwork(for: removed)
        persistToDisk()
    }

    func trackCount(inFolder id: String) -> Int {
        tracks.count(where: { $0.folderId == id })
    }

    func sizeBytes(inFolder id: String) -> Int64 {
        tracks.filter { $0.folderId == id }.reduce(0) { $0 + $1.fileSizeBytes }
    }

    func revealInFinder(track: LocalTrack) {
        let url = track.fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func revealInFinder(folder: LocalFolderBookmark) {
        let url = resolvedFolderURL(folder) ?? URL(fileURLWithPath: folder.lastKnownPath)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    // MARK: - Background Scanning

    private func scan(
        foldersToScan: [LocalFolderBookmark],
        filesToAdd: [(url: URL, bookmark: Data?)],
        replaceFolderIds: Set<String>,
    ) {
        guard !foldersToScan.isEmpty || !filesToAdd.isEmpty else { return }
        scanTask?.cancel()
        isScanning = true

        let existingTracksById = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })

        scanTask = Task { [weak self] in
            defer {
                self?.isScanning = false
                self?.scanTask = nil
            }

            var scannedTracks: [LocalTrack] = []

            for folder in foldersToScan {
                if Task.isCancelled { return }
                let folderURL = Self.resolveBookmarkStatic(data: folder.bookmarkData, fallbackPath: folder.lastKnownPath)
                let accessed = folderURL.startAccessingSecurityScopedResource()
                defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }

                let discovered = await Self.scanFolderFiles(
                    folderURL: folderURL,
                    folderId: folder.id,
                    existingById: existingTracksById,
                )
                scannedTracks.append(contentsOf: discovered)
            }

            for item in filesToAdd {
                if Task.isCancelled { return }
                let accessed = item.url.startAccessingSecurityScopedResource()
                defer { if accessed { item.url.stopAccessingSecurityScopedResource() } }

                let id = Self.sha256(item.url.standardizedFileURL.path)
                if let existing = existingTracksById[id] {
                    scannedTracks.append(existing)
                    continue
                }
                if let built = await Self.extractTrackMetadata(
                    url: item.url,
                    id: id,
                    folderId: nil,
                    bookmarkData: item.bookmark,
                ) {
                    scannedTracks.append(built)
                }
            }

            guard let self, !Task.isCancelled else { return }
            var merged = self.tracks.filter { track in
                guard let fid = track.folderId else { return true }
                return !replaceFolderIds.contains(fid)
            }
            var seenIds = Set(merged.map(\.id))
            for track in scannedTracks {
                if seenIds.insert(track.id).inserted {
                    merged.append(track)
                } else if let idx = merged.firstIndex(where: { $0.id == track.id }) {
                    merged[idx] = track
                }
            }
            merged.sort { lhs, rhs in
                let artistCmp = lhs.artist.localizedCaseInsensitiveCompare(rhs.artist)
                if artistCmp != .orderedSame { return artistCmp == .orderedAscending }
                let albumCmp = lhs.album.localizedCaseInsensitiveCompare(rhs.album)
                if albumCmp != .orderedSame { return albumCmp == .orderedAscending }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            self.tracks = merged
            self.persistToDisk()
        }
    }

    private nonisolated static func resolveBookmarkStatic(data: Data, fallbackPath: String) -> URL {
        if !data.isEmpty {
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale,
            ) {
                return url
            }
        }
        return URL(fileURLWithPath: fallbackPath)
    }

    private nonisolated static func collectAudioURLs(in folderURL: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles],
        ) else { return [] }
        var urls: [URL] = []
        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            if LocalLibraryPaths.supportedExtensions.contains(ext) {
                urls.append(fileURL.standardizedFileURL)
            }
        }
        return urls
    }

    private nonisolated static func scanFolderFiles(
        folderURL: URL,
        folderId: String,
        existingById: [String: LocalTrack],
    ) async -> [LocalTrack] {
        let urls = collectAudioURLs(in: folderURL)

        var result: [LocalTrack] = []
        result.reserveCapacity(urls.count)
        for url in urls {
            if Task.isCancelled { break }
            let id = sha256(url.path)
            if let existing = existingById[id], FileManager.default.fileExists(atPath: existing.filePath) {
                var refreshed = existing
                refreshed.folderId = folderId
                result.append(refreshed)
                continue
            }
            if let built = await extractTrackMetadata(
                url: url,
                id: id,
                folderId: folderId,
                bookmarkData: nil,
            ) {
                result.append(built)
            }
        }
        return result
    }

    private nonisolated static func extractTrackMetadata(
        url: URL,
        id: String,
        folderId: String?,
        bookmarkData: Data?,
    ) async -> LocalTrack? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        let asset = AVURLAsset(url: url)
        var durationMs = 0
        if let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 {
            durationMs = Int((duration.seconds * 1000.0).rounded())
        }

        var title = ""
        var artist = ""
        var album = ""
        var artworkData: Data?

        if let metadata = try? await asset.load(.commonMetadata) {
            for item in metadata {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    if title.isEmpty, let v = try? await item.load(.stringValue) {
                        title = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyArtist:
                    if artist.isEmpty, let v = try? await item.load(.stringValue) {
                        artist = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyAlbumName:
                    if album.isEmpty, let v = try? await item.load(.stringValue) {
                        album = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyArtwork:
                    if artworkData == nil, let data = try? await item.load(.dataValue), !data.isEmpty {
                        artworkData = data
                    }
                default:
                    break
                }
            }
        }

        // Native FLAC metadata & embedded PICTURE parser (AVURLAsset skips Vorbis comments / FLAC pictures on macOS).
        if url.pathExtension.lowercased() == "flac" {
            let flacMeta = parseFLACMetadata(url: url)
            if title.isEmpty, let v = flacMeta.title { title = v }
            if artist.isEmpty, let v = flacMeta.artist { artist = v }
            if album.isEmpty, let v = flacMeta.album { album = v }
            if artworkData == nil, let d = flacMeta.artwork { artworkData = d }
        }

        // Fallback filename parsing: strip leading track numbers ("01 - Title" or "Artist - Title").
        if title.isEmpty {
            var stem = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if let numRange = stem.range(of: #"^\d{1,3}[\s._-]+(?=\S)"#, options: .regularExpression) {
                stem = String(stem[numRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let range = stem.range(of: " - ") {
                let lhs = String(stem[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rhs = String(stem[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !lhs.isEmpty, !lhs.allSatisfy(\.isNumber), artist.isEmpty {
                    artist = lhs
                }
                title = rhs.isEmpty ? stem : rhs
            } else {
                title = stem
            }
        }

        // Fallback sidecar folder cover if embedded artwork is absent.
        if artworkData == nil {
            let parent = url.deletingLastPathComponent()
            for candidate in ["cover.jpg", "cover.jpeg", "cover.png", "folder.jpg", "album.jpg"] {
                let artPath = parent.appendingPathComponent(candidate)
                if fm.fileExists(atPath: artPath.path),
                   let data = try? Data(contentsOf: artPath),
                   data.count <= 8_000_000
                {
                    artworkData = data
                    break
                }
            }
        }

        let artworkFileName = artworkData.flatMap { persistArtwork($0, trackId: id) }
        let ext = url.pathExtension.uppercased()

        return LocalTrack(
            id: id,
            filePath: url.path,
            bookmarkData: bookmarkData,
            folderId: folderId,
            title: title.isEmpty ? url.lastPathComponent : title,
            artist: artist,
            album: album,
            durationMs: durationMs,
            fileSizeBytes: fileSize,
            formatLabel: ext.isEmpty ? "AUDIO" : ext,
            artworkFileName: artworkFileName,
            addedAt: Date(),
        )
    }

    private nonisolated static func parseFLACMetadata(
        url: URL,
    ) -> (title: String?, artist: String?, album: String?, artwork: Data?) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return (nil, nil, nil, nil) }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4),
              magic.count == 4,
              String(data: magic, encoding: .ascii) == "fLaC"
        else { return (nil, nil, nil, nil) }

        var title: String?
        var artist: String?
        var album: String?
        var artwork: Data?

        func readBE32(_ data: Data, _ offset: Int) -> Int {
            guard offset + 4 <= data.count else { return 0 }
            return (Int(data[offset]) << 24)
                | (Int(data[offset + 1]) << 16)
                | (Int(data[offset + 2]) << 8)
                | Int(data[offset + 3])
        }

        func readLE32(_ data: Data, _ offset: Int) -> Int {
            guard offset + 4 <= data.count else { return 0 }
            return Int(data[offset])
                | (Int(data[offset + 1]) << 8)
                | (Int(data[offset + 2]) << 16)
                | (Int(data[offset + 3]) << 24)
        }

        var isLast = false
        var safetyCount = 0
        while !isLast && safetyCount < 64 {
            safetyCount += 1
            guard let hdr = try? handle.read(upToCount: 4), hdr.count == 4 else { break }
            isLast = (hdr[0] & 0x80) != 0
            let blockType = hdr[0] & 0x7F
            let blockLen = (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
            guard blockLen > 0, blockLen <= 20_000_000 else { break }

            if blockType == 4 || blockType == 6 {
                guard let body = try? handle.read(upToCount: blockLen), body.count == blockLen else { break }
                if blockType == 4 {
                    // VORBIS_COMMENT (little-endian lengths)
                    var pos = 0
                    let vendorLen = readLE32(body, pos)
                    pos += 4 + max(0, vendorLen)
                    if pos + 4 <= body.count {
                        let count = min(256, readLE32(body, pos))
                        pos += 4
                        for _ in 0 ..< count {
                            guard pos + 4 <= body.count else { break }
                            let len = readLE32(body, pos)
                            pos += 4
                            guard len >= 0, pos + len <= body.count else { break }
                            if let entry = String(data: body[pos ..< (pos + len)], encoding: .utf8),
                               let eq = entry.firstIndex(of: "=")
                            {
                                let key = entry[..<eq].uppercased()
                                let val = String(entry[entry.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                                if !val.isEmpty {
                                    switch key {
                                    case "TITLE": if title == nil { title = val }
                                    case "ARTIST": if artist == nil { artist = val }
                                    case "ALBUM": if album == nil { album = val }
                                    default: break
                                    }
                                }
                            }
                            pos += len
                        }
                    }
                } else if blockType == 6, artwork == nil {
                    // PICTURE (big-endian lengths)
                    var pos = 4 // picture type
                    let mimeLen = readBE32(body, pos)
                    pos += 4 + max(0, mimeLen)
                    let descLen = readBE32(body, pos)
                    pos += 4 + max(0, descLen)
                    pos += 16 // width, height, depth, colors
                    if pos + 4 <= body.count {
                        let picLen = readBE32(body, pos)
                        pos += 4
                        if picLen > 0, pos + picLen <= body.count {
                            artwork = Data(body[pos ..< (pos + picLen)])
                        }
                    }
                }
            } else {
                let current = (try? handle.offset()) ?? 0
                try? handle.seek(toOffset: current + UInt64(blockLen))
            }
        }
        return (title, artist, album, artwork)
    }

    private nonisolated static func persistArtwork(_ rawData: Data, trackId: String) -> String? {
        guard let dir = LocalLibraryPaths.artworkDirectory else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let image = NSImage(data: rawData) else { return nil }

        let maxSide: CGFloat = 512
        let srcSize = image.size
        guard srcSize.width > 0, srcSize.height > 0 else { return nil }
        let scale = min(1.0, maxSide / max(srcSize.width, srcSize.height))
        let dstSize = NSSize(width: (srcSize.width * scale).rounded(), height: (srcSize.height * scale).rounded())

        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(dstSize.width)),
            pixelsHigh: max(1, Int(dstSize.height)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0,
        )
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: dstSize), from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.84]) else { return nil }
        let fileName = "\(trackId).jpg"
        let outURL = dir.appendingPathComponent(fileName, isDirectory: false)
        do {
            try jpeg.write(to: outURL, options: .atomic)
            return fileName
        } catch {
            return nil
        }
    }

    private func cleanupArtwork(for removed: [LocalTrack]) {
        guard let dir = LocalLibraryPaths.artworkDirectory else { return }
        for track in removed {
            guard let name = track.artworkFileName, !name.isEmpty else { continue }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        guard let url = LocalLibraryPaths.libraryFileURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PersistedPayload.self, from: data)
        else { return }
        folders = decoded.folders
        tracks = decoded.tracks
        rebuildTrackIndexes()
    }

    private func persistToDisk() {
        guard let url = LocalLibraryPaths.libraryFileURL else { return }
        let payload = PersistedPayload(folders: folders, tracks: tracks)
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
            )
            if let data = try? JSONEncoder().encode(payload) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private nonisolated static func sha256(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
