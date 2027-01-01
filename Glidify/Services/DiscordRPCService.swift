//
//  DiscordRPCService.swift
//  Glidify
//
//  Local Discord Rich Presence client over macOS Unix domain sockets (discord-ipc-0..9).
//  Zero external servers, zero third-party dependencies, off by default, clears activity
//  cleanly on pause and app quit.
//

import Darwin
import Foundation

struct DiscordPlaybackSnapshot: Equatable, Sendable {
    let trackUri: String
    let title: String
    let artist: String
    let album: String?
    let artworkURL: String?
    let durationMs: UInt32
    let positionMs: UInt32
    let isPlaying: Bool
    let capturedAtEpochMs: Int64
}

@MainActor
@Observable
final class DiscordRPCService {
    static let shared = DiscordRPCService()

    enum Status: Equatable {
        case disabled
        case missingClientId
        case waitingForDiscord
        case connecting
        case connected
        case error(String)
    }

    private static let enabledKey = "discordRPC.enabled"
    private static let clientIdKey = "discordRPC.clientId"

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled {
                connectAndSync()
            } else {
                disconnectAndClear()
            }
        }
    }

    var clientId: String {
        didSet {
            let trimmed = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
            if clientId != trimmed {
                clientId = trimmed
                return
            }
            guard clientId != oldValue else { return }
            UserDefaults.standard.set(clientId, forKey: Self.clientIdKey)
            if isEnabled {
                reconnect()
            }
        }
    }

    private(set) var status: Status = .disabled

    nonisolated private final class IPCState: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32 = -1
        private var handshook = false

        func get() -> (fd: Int32, handshook: Bool) {
            lock.withLock { (fd, handshook) }
        }

        func set(fd: Int32, handshook: Bool) {
            lock.withLock {
                self.fd = fd
                self.handshook = handshook
            }
        }

        func take() -> (fd: Int32, handshook: Bool) {
            lock.withLock {
                let current = (fd, handshook)
                fd = -1
                handshook = false
                return current
            }
        }
    }

    @ObservationIgnored private let workerQueue = DispatchQueue(label: "com.qupe.glidify.discord-rpc", qos: .utility)
    @ObservationIgnored private let ipcState = IPCState()
    private var reconnectTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var reconnectDelaySeconds: Double = 5.0
    private var lastSentSnapshot: DiscordPlaybackSnapshot?
    private var latestSnapshot: DiscordPlaybackSnapshot?

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        clientId = UserDefaults.standard.string(forKey: Self.clientIdKey) ?? ""
        updateIdleStatus()
    }

    func startIfEnabled() {
        guard !GlidifyApp.hostsUnitTests, isEnabled else {
            updateIdleStatus()
            return
        }
        connectAndSync()
    }

    func updatePlayback(_ snapshot: DiscordPlaybackSnapshot?) {
        latestSnapshot = snapshot
        guard isEnabled, !GlidifyApp.hostsUnitTests else { return }

        guard !clientId.isEmpty else {
            status = .missingClientId
            return
        }

        // Avoid redundant clear IPC frames while idle or suppressed by Private Session.
        if snapshot == nil, lastSentSnapshot == nil { return }

        // Only send when state meaningfully changed (track, play/pause, or seek drift > 3s).
        if let last = lastSentSnapshot, let next = snapshot,
           last.trackUri == next.trackUri,
           last.isPlaying == next.isPlaying,
           last.title == next.title,
           last.artist == next.artist
        {
            if !next.isPlaying { return }
            let elapsedSinceLast = max(0, next.capturedAtEpochMs - last.capturedAtEpochMs)
            let expectedPos = Double(last.positionMs) + Double(elapsedSinceLast)
            if abs(Double(next.positionMs) - expectedPos) < 3000 {
                return
            }
        }

        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, self.isEnabled else { return }
            self.pushCurrentActivity()
        }
    }

    func reconnect() {
        disconnectAndClear()
        if isEnabled {
            connectAndSync()
        }
    }

    /// Synchronous best-effort clear + close used on app termination.
    func shutdown() {
        reconnectTask?.cancel()
        reconnectTask = nil
        debounceTask?.cancel()
        debounceTask = nil
        let (fd, handshook) = ipcState.take()
        if fd >= 0 {
            if handshook {
                _ = Self.sendClearActivitySync(fd: fd)
                _ = Self.writePacket(fd: fd, opcode: 2, json: "{}")
            }
            Darwin.close(fd)
        }
        lastSentSnapshot = nil
        status = .disabled
    }

    // MARK: - Connection Management

    private func updateIdleStatus() {
        if !isEnabled {
            status = .disabled
        } else if clientId.isEmpty {
            status = .missingClientId
        } else {
            status = .waitingForDiscord
        }
    }

    private func connectAndSync() {
        reconnectTask?.cancel()
        reconnectTask = nil
        guard isEnabled, !GlidifyApp.hostsUnitTests else {
            status = .disabled
            return
        }
        let trimmedId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else {
            status = .missingClientId
            return
        }
        status = .connecting

        workerQueue.async { [weak self] in
            guard let self else { return }
            let result = self.openAndHandshake(clientId: trimmedId)
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else {
                    self?.closeSocketAsync(sendClear: false)
                    return
                }
                switch result {
                case .connected:
                    self.reconnectDelaySeconds = 5.0
                    self.status = .connected
                    self.lastSentSnapshot = nil
                    self.pushCurrentActivity()
                case .discordNotRunning:
                    self.status = .waitingForDiscord
                    self.scheduleReconnect()
                case let .failure(message):
                    self.status = .error(message)
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func disconnectAndClear() {
        reconnectTask?.cancel()
        reconnectTask = nil
        debounceTask?.cancel()
        debounceTask = nil
        lastSentSnapshot = nil
        closeSocketAsync(sendClear: true)
        updateIdleStatus()
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        guard isEnabled, !clientId.isEmpty else { return }
        let delay = reconnectDelaySeconds
        reconnectDelaySeconds = min(30.0, reconnectDelaySeconds * 1.8)
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.isEnabled else { return }
            self.connectAndSync()
        }
    }

    private func pushCurrentActivity() {
        guard isEnabled else { return }
        let snapshot = latestSnapshot
        let activeSnapshot = (snapshot?.isPlaying == true) ? snapshot : nil
        lastSentSnapshot = snapshot

        workerQueue.async { [weak self] in
            guard let self else { return }
            let state = self.ipcState.get()
            guard state.fd >= 0, state.handshook else {
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled, !self.clientId.isEmpty else { return }
                    self.connectAndSync()
                }
                return
            }

            self.drainIncomingFrames(fd: state.fd)
            let fresh = self.ipcState.get()
            guard fresh.fd >= 0, fresh.handshook else { return }

            let ok: Bool
            if let active = activeSnapshot {
                ok = Self.sendSetActivitySync(fd: fresh.fd, snapshot: active)
            } else {
                ok = Self.sendClearActivitySync(fd: fresh.fd)
            }

            if !ok {
                self.closeSocketOnWorker(sendClear: false)
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled else { return }
                    self.status = .waitingForDiscord
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func closeSocketAsync(sendClear: Bool) {
        workerQueue.async { [weak self] in
            self?.closeSocketOnWorker(sendClear: sendClear)
        }
    }

    private nonisolated func closeSocketOnWorker(sendClear: Bool) {
        let (fd, handshook) = ipcState.take()
        guard fd >= 0 else { return }
        if sendClear && handshook {
            _ = Self.sendClearActivitySync(fd: fd)
            _ = Self.writePacket(fd: fd, opcode: 2, json: "{}")
        }
        Darwin.close(fd)
    }

    // MARK: - POSIX Unix Socket IPC

    private enum ConnectResult: Sendable {
        case connected
        case discordNotRunning
        case failure(String)
    }

    private nonisolated func openAndHandshake(clientId: String) -> ConnectResult {
        closeSocketOnWorker(sendClear: false)

        let candidates = Self.socketCandidatePaths()
        var connectedFD: Int32 = -1
        for path in candidates {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let fd = Self.connectUnixSocket(path: path)
            if fd >= 0 {
                connectedFD = fd
                break
            }
        }
        guard connectedFD >= 0 else {
            return .discordNotRunning
        }

        // Prevent SIGPIPE from terminating the app if Discord quits unexpectedly.
        var noSigPipe: Int32 = 1
        setsockopt(connectedFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        guard let payloadData = try? JSONSerialization.data(withJSONObject: ["v": 1, "client_id": clientId]),
              let payload = String(data: payloadData, encoding: .utf8),
              Self.writePacket(fd: connectedFD, opcode: 0, json: payload)
        else {
            Darwin.close(connectedFD)
            return .failure(String(localized: "discord.error.handshake"))
        }

        // Wait up to 2s for Discord READY response.
        guard let (op, body) = Self.readPacket(fd: connectedFD, timeoutMs: 2000) else {
            Darwin.close(connectedFD)
            return .failure(String(localized: "discord.error.no_reply"))
        }
        if op == 2 {
            Darwin.close(connectedFD)
            let msg = Self.extractErrorMessage(from: body) ?? String(localized: "discord.error.rejected")
            return .failure(msg)
        }

        ipcState.set(fd: connectedFD, handshook: true)
        return .connected
    }

    private nonisolated func drainIncomingFrames(fd: Int32) {
        while let (op, _) = Self.readPacket(fd: fd, timeoutMs: 0) {
            if op == 3 {
                // PING -> PONG
                _ = Self.writePacket(fd: fd, opcode: 4, json: "{}")
            } else if op == 2 {
                closeSocketOnWorker(sendClear: false)
                break
            }
        }
    }

    private nonisolated static func socketCandidatePaths() -> [String] {
        var dirs: [String] = []
        if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            dirs.append(tmp.hasSuffix("/") ? String(tmp.dropLast()) : tmp)
        }
        if let xdg = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"], !xdg.isEmpty {
            dirs.append(xdg.hasSuffix("/") ? String(xdg.dropLast()) : xdg)
        }
        dirs.append("/tmp")

        var seen = Set<String>()
        var paths: [String] = []
        for dir in dirs where seen.insert(dir).inserted {
            for idx in 0 ..< 10 {
                paths.append("\(dir)/discord-ipc-\(idx)")
            }
        }
        return paths
    }

    private nonisolated static func connectUnixSocket(path: String) -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            return -1
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (idx, byte) in pathBytes.enumerated() {
                raw[idx] = UInt8(bitPattern: byte)
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res != 0 {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    private nonisolated static func writePacket(fd: Int32, opcode: UInt32, json: String) -> Bool {
        let body = Array(json.utf8)
        var header = Data(capacity: 8)
        var opLE = opcode.littleEndian
        var lenLE = UInt32(body.count).littleEndian
        header.append(Data(bytes: &opLE, count: 4))
        header.append(Data(bytes: &lenLE, count: 4))

        var packet = header
        packet.append(contentsOf: body)

        return packet.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var totalSent = 0
            while totalSent < raw.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), raw.count - totalSent, 0)
                if sent <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                totalSent += sent
            }
            return true
        }
    }

    private nonisolated static func readPacket(fd: Int32, timeoutMs: Int32) -> (UInt32, Data)? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let pollRes = Darwin.poll(&pfd, 1, timeoutMs)
        guard pollRes > 0, (pfd.revents & Int16(POLLIN)) != 0 else { return nil }

        guard let header = readExact(fd: fd, count: 8, timeoutMs: max(timeoutMs, 200)) else { return nil }
        let opcode = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
        let length = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian }
        guard length <= 1_048_576 else { return nil }
        if length == 0 { return (opcode, Data()) }
        guard let body = readExact(fd: fd, count: Int(length), timeoutMs: max(timeoutMs, 500)) else { return nil }
        return (opcode, body)
    }

    private nonisolated static func readExact(fd: Int32, count: Int, timeoutMs: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, timeoutMs)
            guard pr > 0, (pfd.revents & Int16(POLLIN)) != 0 else { return nil }
            let got = buffer.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if got <= 0 {
                if got < 0 && errno == EINTR { continue }
                return nil
            }
            offset += got
        }
        return Data(buffer)
    }

    private nonisolated static func clampDiscordString(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 128 {
            return String(trimmed.prefix(127)) + "…"
        }
        if trimmed.count == 1 {
            return trimmed + " "
        }
        return trimmed
    }

    private nonisolated static func sendSetActivitySync(fd: Int32, snapshot: DiscordPlaybackSnapshot) -> Bool {
        var activity: [String: Any] = [
            "type": 2, // Listening
            "details": clampDiscordString(snapshot.title),
            "state": clampDiscordString(snapshot.artist),
        ]
        var assets: [String: Any] = [:]
        if let art = snapshot.artworkURL, !art.isEmpty {
            assets["large_image"] = art
        }
        if let album = snapshot.album, !album.isEmpty {
            assets["large_text"] = clampDiscordString(album)
        }
        if !assets.isEmpty {
            activity["assets"] = assets
        }
        if snapshot.durationMs > 0 {
            let startMs = snapshot.capturedAtEpochMs - Int64(snapshot.positionMs)
            let endMs = startMs + Int64(snapshot.durationMs)
            activity["timestamps"] = [
                "start": startMs,
                "end": endMs,
            ]
        }

        let msg: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": [
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "activity": activity,
            ],
            "nonce": UUID().uuidString,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: msg),
              let json = String(data: data, encoding: .utf8)
        else { return false }
        return writePacket(fd: fd, opcode: 1, json: json)
    }

    private nonisolated static func sendClearActivitySync(fd: Int32) -> Bool {
        let msg: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": [
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "activity": NSNull(),
            ],
            "nonce": UUID().uuidString,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: msg),
              let json = String(data: data, encoding: .utf8)
        else { return false }
        return writePacket(fd: fd, opcode: 1, json: json)
    }

    private nonisolated static func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let msg = obj["message"] as? String, !msg.isEmpty { return msg }
        if let dataObj = obj["data"] as? [String: Any], let msg = dataObj["message"] as? String, !msg.isEmpty { return msg }
        return nil
    }
}
