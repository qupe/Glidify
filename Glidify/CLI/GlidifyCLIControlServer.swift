//
//  GlidifyCLIControlServer.swift
//  Glidify
//
//  Private owner-only Unix-domain socket (0600) in Application Support so the
//  headless `glidify` CLI can query playback status and control playback without
//  opening any TCP ports or exposing credentials.
//

import Darwin
import Foundation

nonisolated enum GlidifyCLIIPC {
    static var socketURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appendingPathComponent("Glidify", isDirectory: true)
            .appendingPathComponent("cli.sock", isDirectory: false)
    }

    struct Request: Codable, Sendable {
        let command: String
        let arg: String?
    }

    struct Response: Codable, Sendable {
        let ok: Bool
        let error: String?
        let status: StatusPayload?
    }

    struct StatusPayload: Codable, Sendable {
        let is_playing: Bool
        let source: String
        let title: String?
        let artist: String?
        let album: String?
        let uri: String?
        let position_ms: Int
        let duration_ms: Int
        let volume_percent: Int
        let volume_controllable: Bool
        let shuffle: Bool
        let repeat_mode: String
        let device: String?
    }

    static func send(_ request: Request, timeoutSeconds: TimeInterval = 2.0) -> Response? {
        let path = socketURL.path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var nosigpipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: Int(timeoutSeconds), tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dest in
                for i in 0 ..< pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connected == 0 else { return nil }

        guard var payload = try? JSONEncoder().encode(request) else { return nil }
        payload.append(0x0A)
        let sent = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        guard sent else { return nil }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < 65_536 {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0 ..< n])
            if buffer.contains(0x0A) { break }
        }
        if let newlineIdx = buffer.firstIndex(of: 0x0A) {
            buffer = buffer[..<newlineIdx]
        }
        guard !buffer.isEmpty else { return nil }
        return try? JSONDecoder().decode(Response.self, from: buffer)
    }
}

final class GlidifyCLIControlServer {
    static let shared = GlidifyCLIControlServer()

    private nonisolated(unsafe) var listenFD: Int32 = -1
    private nonisolated(unsafe) var acceptSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "com.qupe.Glidify.cliIPC", qos: .utility)

    private init() {}

    func start() {
        guard listenFD < 0 else { return }
        let sockURL = GlidifyCLIIPC.socketURL
        let dirURL = sockURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        unlink(sockURL.path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = sockURL.path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dest in
                for i in 0 ..< pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + pathBytes.count)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, addrLen)
            }
        }
        guard bound == 0 else {
            close(fd)
            return
        }

        // Restrict socket strictly to current OS user.
        chmod(sockURL.path, 0o600)

        guard listen(fd, 8) == 0 else {
            close(fd)
            unlink(sockURL.path)
            return
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptClient()
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        acceptSource = source
        source.resume()
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        unlink(GlidifyCLIIPC.socketURL.path)
    }

    nonisolated private func acceptClient() {
        guard listenFD >= 0 else { return }
        let clientFD = Darwin.accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }

        var nosigpipe: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        while buffer.count < 8192 {
            let n = Darwin.recv(clientFD, &chunk, chunk.count, 0)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0 ..< n])
            if buffer.contains(0x0A) { break }
        }
        if let newlineIdx = buffer.firstIndex(of: 0x0A) {
            buffer = buffer[..<newlineIdx]
        }

        guard let request = try? JSONDecoder().decode(GlidifyCLIIPC.Request.self, from: buffer) else {
            Self.writeResponse(.init(ok: false, error: "Invalid request", status: nil), to: clientFD)
            close(clientFD)
            return
        }

        Task { @MainActor in
            let response = Self.handle(request)
            Self.writeResponse(response, to: clientFD)
            close(clientFD)
        }
    }

    nonisolated private static func writeResponse(_ response: GlidifyCLIIPC.Response, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if n <= 0 { break }
                offset += n
            }
        }
    }

    @MainActor
    private static func handle(_ request: GlidifyCLIIPC.Request) -> GlidifyCLIIPC.Response {
        let vm = PlaybackViewModel.shared
        let cmd = request.command.lowercased()
        let arg = request.arg?.trimmingCharacters(in: .whitespacesAndNewlines)

        switch cmd {
        case "status":
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "play":
            if !vm.isPlaying {
                vm.resume()
            }
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "pause":
            if vm.isPlaying {
                vm.pause()
            }
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "toggle":
            if vm.isPlaying {
                vm.pause()
            } else {
                vm.resume()
            }
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "next":
            vm.next()
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "prev", "previous":
            vm.previous()
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "shuffle":
            vm.toggleShuffle()
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "repeat":
            vm.cycleRepeat()
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "seek":
            guard let arg, !arg.isEmpty else {
                return .init(ok: false, error: "Usage: glidify seek <seconds|+N|-N>", status: nil)
            }
            if arg.hasPrefix("+") || arg.hasPrefix("-") {
                guard let delta = Double(arg), delta.isFinite else {
                    return .init(ok: false, error: "Invalid seek offset '\(arg)'", status: nil)
                }
                vm.seekBy(seconds: delta)
            } else {
                guard let seconds = Double(arg), seconds.isFinite, seconds >= 0 else {
                    return .init(ok: false, error: "Invalid seek time '\(arg)'", status: nil)
                }
                let ms = UInt32(min(Double(UInt32.max), (seconds * 1000.0).rounded()))
                vm.seek(to: ms)
            }
            return .init(ok: true, error: nil, status: currentStatus(vm))

        case "volume":
            guard let arg, !arg.isEmpty else {
                return .init(ok: true, error: nil, status: currentStatus(vm))
            }
            if vm.sliderRefused {
                return .init(ok: false, error: "Active device does not allow remote volume changes.", status: currentStatus(vm))
            }
            if arg.hasPrefix("+") || arg.hasPrefix("-") {
                guard let deltaPct = Double(arg), deltaPct.isFinite else {
                    return .init(ok: false, error: "Invalid volume delta '\(arg)'", status: nil)
                }
                vm.stepVolume(by: deltaPct / 100.0)
            } else {
                guard let pct = Double(arg), pct.isFinite else {
                    return .init(ok: false, error: "Invalid volume '\(arg)' (expected 0..100, +N, or -N)", status: nil)
                }
                let clamped = min(1.0, max(0.0, pct / 100.0))
                vm.setVolumeFromSlider(clamped, glideThumb: true)
            }
            return .init(ok: true, error: nil, status: currentStatus(vm))

        default:
            return .init(ok: false, error: "Unknown player command '\(cmd)'.", status: nil)
        }
    }

    @MainActor
    private static func currentStatus(_ vm: PlaybackViewModel) -> GlidifyCLIIPC.StatusPayload {
        let title: String?
        let artist: String?
        let album: String?
        let durationMs: Int
        let source: String
        let device: String?

        if vm.isPlayingLocal, let local = vm.currentLocalTrack {
            title = local.title
            artist = local.artist
            album = local.album
            durationMs = local.durationMs
            source = "local"
            device = "Local Files"
        } else if let track = vm.currentTrack {
            title = track.name
            artist = track.artistName
            album = track.albumName
            durationMs = Int(vm.displayedDurationMs ?? UInt32(max(0, track.durationMs)))
            source = "spotify"
            device = PlayerModel.shared.activeDevice?.name
        } else {
            title = nil
            artist = nil
            album = nil
            durationMs = 0
            source = vm.isPlayingLocal ? "local" : "spotify"
            device = PlayerModel.shared.activeDevice?.name
        }

        let repeatStr: String = switch vm.repeatMode {
        case .off: "off"
        case .context: "context"
        case .track: "track"
        }

        return .init(
            is_playing: vm.isPlaying,
            source: source,
            title: title,
            artist: artist,
            album: album,
            uri: vm.currentTrackUri,
            position_ms: Int(vm.interpolatedPositionMs),
            duration_ms: durationMs,
            volume_percent: Int((vm.sliderVolume * 100.0).rounded()),
            volume_controllable: !vm.sliderRefused,
            shuffle: vm.isShuffleEnabled,
            repeat_mode: repeatStr,
            device: device,
        )
    }
}
