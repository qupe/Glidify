//
//  LocalModels.swift
//  Glidify
//
//  Data models for locally stored audio folders and tracks (100% offline playback).
//

import Foundation

nonisolated enum LocalTrackURI {
    static let prefix = "glidify:local:"

    static func make(id: String) -> String {
        prefix + id
    }

    static func isLocal(_ uri: String?) -> Bool {
        guard let uri else { return false }
        return uri.hasPrefix(prefix)
    }

    static func trackId(from uri: String?) -> String? {
        guard let uri, uri.hasPrefix(prefix) else { return nil }
        let id = String(uri.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }
}

nonisolated struct LocalFolderBookmark: Codable, Sendable, Identifiable, Equatable {
    let id: String
    var displayName: String
    var lastKnownPath: String
    var bookmarkData: Data
    let addedAt: Date
}

nonisolated struct LocalTrack: Codable, Sendable, Identifiable, Equatable, Hashable {
    let id: String
    var filePath: String
    var bookmarkData: Data?
    var folderId: String?
    var title: String
    var artist: String
    var album: String
    var durationMs: Int
    var fileSizeBytes: Int64
    var formatLabel: String
    var artworkFileName: String?
    let addedAt: Date

    var uri: String {
        LocalTrackURI.make(id: id)
    }

    var durationFormatted: String {
        formatTrackTime(milliseconds: durationMs)
    }

    var fileURL: URL {
        URL(fileURLWithPath: filePath)
    }

    var artworkURL: URL? {
        guard let artworkFileName, !artworkFileName.isEmpty else { return nil }
        return LocalLibraryPaths.artworkDirectory?.appendingPathComponent(artworkFileName, isDirectory: false)
    }

    var asTrack: Track {
        let variants: [ImageVariant]
        if let artURL = artworkURL, FileManager.default.fileExists(atPath: artURL.path) {
            variants = [ImageVariant(url: artURL, size: 600)]
        } else {
            variants = []
        }
        return Track(
            id: id,
            name: title,
            uri: uri,
            durationMs: durationMs,
            trackNumber: nil,
            albumId: nil,
            artistId: nil,
            artistName: artist.isEmpty ? String(localized: "local.unknown_artist") : artist,
            albumName: album.isEmpty ? nil : album,
            images: ImageSet(variants: variants),
            playability: .playable,
            playCount: nil,
        )
    }
}

nonisolated enum LocalLibraryPaths {
    static let supportedExtensions: Set<String> = [
        "flac", "mp3", "m4a", "alac", "aac", "wav", "aiff", "aif", "caf", "ogg",
    ]

    static var libraryFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Glidify", isDirectory: true)
            .appendingPathComponent("local_library_v1.json", isDirectory: false)
    }

    static var artworkDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Glidify", isDirectory: true)
            .appendingPathComponent("LocalArtwork", isDirectory: true)
    }
}
