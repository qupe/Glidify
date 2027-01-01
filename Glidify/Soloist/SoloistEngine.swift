//
//  SoloistEngine.swift
//  Spotifly
//
//  Runs Spotify's Soloist as this Mac's player, and says whether it is ready
//

import Darwin
import Foundation
import OSLog

private let soloistLogger = Logger(subsystem: "com.qupe.Glidify", category: "Soloist")

/// Spotify's Soloist, run as a child process, is this Mac's player, once the user has set it up
/// with a key. There is no other: nothing plays on this Mac without it.
///
/// Soloist is a Spotify Connect receiver that plays with Spotify's own engine and needs no audio
/// keys. Spotifly starts it, and controls it like any other Connect device: plays and commands
/// go over connect-state, and what it plays, and whether it is active, comes back in the
/// cluster. Its loopback WebSocket says what the cluster cannot, whether it is paired, and
/// takes the one command Connect cannot send in time: play after a restart (`chooseOutput`).
/// Spotifly's own Connect device registers hidden (`SpotifyPlayer.initialize`), so the account
/// sees one device for this Mac, named `deviceName`.
///
/// `plans/done/soloist-playback.md` has the research behind it.
@MainActor
@Observable
final class SoloistEngine {
    static let shared = SoloistEngine()

    enum Status: Equatable {
        case off
        case installing
        case starting
        /// Running, and waiting to be picked once in an official Spotify app.
        case waitingForPairing
        case ready
        case failed(String)
    }

    private(set) var status: Status = .off

    /// Soloist's Connect device id, which the cluster lists it by.
    private(set) var deviceId: String?

    /// The build that runs, or ran last: its version and when it expires.
    private(set) var build = SoloistInstaller.current(in: SoloistEngine.root)

    /// While `reinstall()` downloads, and why its last download failed.
    private(set) var isReinstalling = false
    private(set) var reinstallError: String?

    /// While onboarding pre-downloads and verifies the Soloist build before a key is entered.
    private(set) var isPreinstalling = false
    private(set) var preinstallError: String?

    /// The quality Spotify streams to Soloist at, once read, and why the last change failed.
    /// Spotify stores it for the device (`PlaybackSettings`), so the phone can change it too.
    private(set) var audioQuality: AudioQuality?
    private(set) var audioQualityError: String?

    /// The name the account's device lists show for this Mac.
    static let deviceName = "Glidify"

    /// The `UserDefaults` key that records whether the user set Soloist up. Its stored name stays
    /// as it is, so a Mac set up under it stays set up.
    nonisolated static let setUpKey = "soloistEngine"

    nonisolated static var isSetUp: Bool {
        UserDefaults.standard.bool(forKey: setUpKey)
    }

    /// The device to play on: Soloist, while it is set up and ready.
    var readyDeviceId: String? {
        status == .ready ? deviceId : nil
    }

    var isConnecting: Bool {
        status == .installing || status == .starting || status == .waitingForPairing
    }

    /// Last known Soloist volume (0...100), updated from WS state/events and user drags.
    private(set) var currentVolumePercent: Int? = {
        let key = "soloistLastVolumePercent"
        guard UserDefaults.standard.object(forKey: key) != nil else { return nil }
        return min(max(UserDefaults.standard.integer(forKey: key), 0), 100)
    }()

    /// Whether Soloist itself currently reports being the active Spotify Connect device.
    private(set) var isActiveDevice = false
    private(set) var reportedPlaybackStatus: String?
    private(set) var reportedTrackUri: String?
    /// Last playable track reported over Soloist's loopback WS (bridges the `active=false`
    /// gap right after launch so UI shows the restored track instead of "Nothing Playing").
    private(set) var restoredTrack: SoloistRestoredTrack?

    private static let lastVolumeKey = "soloistLastVolumePercent"

    /// Waits briefly for a launching Soloist process to become ready for playback.
    func waitUntilReady(timeoutSeconds: Double = 12.0) async -> String? {
        if let id = readyDeviceId {
            return id
        }
        if Self.isSetUp, status == .off, !isStarting {
            Task { await start() }
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let id = readyDeviceId {
                return id
            }
            guard isConnecting || isStarting || status == .off else { return nil }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return readyDeviceId
    }

    /// Asks Soloist to claim active Connect status over loopback WS and waits briefly for confirmation.
    @discardableResult
    func waitUntilActive(timeoutSeconds: Double = 2.0) async -> Bool {
        if isActiveDevice {
            return true
        }
        guard status == .ready, socket != nil else { return false }
        await activate()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if isActiveDevice {
                return true
            }
            guard status == .ready, socket != nil else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return isActiveDevice
    }

    /// Running child process id for local CoreAudio beat analysis.
    var runningProcessIdentifier: pid_t? {
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    /// The CoreAudio UID of the device Soloist plays on, or nil for the system output, which
    /// Soloist follows by itself. `plans/done/choose-the-output-device.md` has the probes.
    private(set) var outputDevice = UserDefaults.standard.string(forKey: outputDeviceKey)

    nonisolated static let outputDeviceKey = "soloistOutputDevice"

    private var process: Process?
    private var socket: URLSessionWebSocketTask?
    private var wsPort: Int?
    private var lastSentVolumePercent: Int?
    private var zeroconfService: NetService?
    private var isStarting = false
    private var restartsInARow = 0
    /// Set by a restart onto another device while Soloist played, until it is logged in again.
    private var playsOnWhenReady = false
    private var watchesOutputs = false

    private init() {}

    // MARK: - Files

    /// Private to this user: Soloist writes its stored login readable by everyone (probe 4 of
    /// the plan), so the folder above it is what keeps others out.
    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Glidify/Soloist")
    }

    private static var data: URL {
        root.appending(path: "data")
    }

    /// Max Soloist audio cache size in MB (0 = unlimited, >= 100 otherwise).
    nonisolated static let cacheSizeMBKey = "soloistCacheSizeMB"
    nonisolated static let cacheSizePresetsMB: [Int] = [256, 512, 1024, 2048, 0]

    nonisolated static var cacheSizeMB: Int {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: cacheSizeMBKey) != nil else { return 512 }
        let raw = defaults.integer(forKey: cacheSizeMBKey)
        if raw == 0 { return 0 }
        return max(100, min(16_384, raw))
    }

    static var cacheDirectoryURL: URL {
        root.appending(path: "cache")
    }

    nonisolated static func currentCacheUsageBytes() -> Int64 {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Glidify/Soloist/cache")
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles],
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  vals.isRegularFile == true
            else { continue }
            total += Int64(vals.totalFileAllocatedSize ?? vals.fileSize ?? 0)
        }
        return total
    }

    func updateCacheLimitMB(_ mb: Int) async {
        let normalized = mb == 0 ? 0 : max(100, min(16_384, mb))
        UserDefaults.standard.set(normalized, forKey: Self.cacheSizeMBKey)
        if process != nil {
            await stop()
            await start()
        }
    }

    func clearAudioCache() async {
        let wasRunning = process != nil
        if wasRunning {
            await stop()
        }
        let cacheURL = Self.cacheDirectoryURL
        try? FileManager.default.removeItem(at: cacheURL)
        try? FileManager.default.createDirectory(at: cacheURL, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheURL.path)
        if wasRunning && Self.isSetUp {
            await start()
        }
    }

    private static func makePrivateDirectories() throws {
        for directory in [root, data, root.appending(path: "cache")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
    }

    // MARK: - Setting it up

    /// Stores the key, sets Soloist up, and starts it, again if it was running: a changed key
    /// takes effect only at a start. The key goes to Soloist as it starts, so the one running
    /// is stopped first.
    func choose(key: String) async {
        do {
            try KeychainManager.saveSoloistKey(key.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            status = .failed(error.localizedDescription)
            return
        }
        UserDefaults.standard.set(true, forKey: Self.setUpKey)
        restartsInARow = 0
        await stop()
        await start()
    }

    /// Starts Soloist if it is set up and not running: installs or renews the build first.
    func start() async {
        #if DEBUG
            // The demo's Soloist only looks ready (`showDemo`); the real one would play for the account.
            if DemoLibrary.isOn { return }
        #endif
        guard Self.isSetUp, process == nil, !isStarting else { return }
        guard let key = KeychainManager.loadSoloistKey(), !key.isEmpty else {
            status = .failed(String(localized: "soloist.error.no_key"))
            return
        }
        isStarting = true
        defer { isStarting = false }

        do {
            try Self.makePrivateDirectories()
            let build = try await currentBuild()
            self.build = build
            let executable = SoloistInstaller.executable(of: build, in: Self.root)
            guard await SoloistInstaller.isSpotifys(executable) else {
                throw SoloistInstaller.Failure.notSpotifys
            }
            status = .starting
            await stopLeftoverChild()
            watchOutputs()
            if Self.isGone(outputDevice, from: AudioOutputs.shared.devices) {
                forgetOutputDevice()
            }
            try launch(executable, key: key)
            try await connectSocket()
        } catch {
            debugLog("Soloist", "Start failed: \(error)")
            await stop()
            status = .failed(error.localizedDescription)
        }
    }

    /// The build to run: the recorded one while it is usable, renewed in its last 30 days.
    private func currentBuild() async throws -> SoloistBuild {
        let now = Date()
        if let build = SoloistInstaller.current(in: Self.root), build.isUsable(at: now),
           FileManager.default.fileExists(atPath: SoloistInstaller.executable(of: build, in: Self.root).path)
        {
            guard build.isDue(at: now) else { return build }
            // A failed renewal leaves the old build running until the next launch tries again.
            status = .installing
            return await (try? SoloistInstaller.install(into: Self.root)) ?? build
        }
        status = .installing
        return try await SoloistInstaller.install(into: Self.root)
    }

    // MARK: - The process

    private func launch(_ executable: URL, key: String) throws {
        try? FileManager.default.removeItem(at: Self.data.appending(path: "ws.port"))

        let process = Process()
        process.executableURL = executable
        // The key can only be passed as an argument (soloist#12): `ps` shows it to local users.
        let initialVolume = currentVolumePercent ?? 40
        process.arguments = [
            "-n", Self.deviceName,
            "-k", key,
            "-D", Self.data.path,
            "-C", Self.root.appending(path: "cache").path,
            "-z", String(Self.cacheSizeMB),
            "-i", String(initialVolume),
            "-w", "127.0.0.1:0",
        ] + Self.outputArguments(outputDevice)
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        // Its log names the account and the track; the key is taken out in case it names that too.
        // At end of file the handler would be called again and again with nothing, so it goes.
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                debugLog("Soloist", line.replacingOccurrences(of: key, with: "<key>"))
            }
        }
        process.terminationHandler = { process in
            let (pid, status) = (process.processIdentifier, process.terminationStatus)
            Task { @MainActor in SoloistEngine.shared.processEnded(pid: pid, status: status) }
        }

        try process.run()
        self.process = process
        debugLog("Soloist", "Started pid \(process.processIdentifier)")
        soloistLogger.info("Started Soloist pid=\(process.processIdentifier, privacy: .public) initialVolume=\(initialVolume, privacy: .public)")
    }

    /// Restarts a child that ended on its own; one `stop()` ended is no longer `process`. Exit
    /// code 10 means the build expired, which a fresh download fixes.
    private func processEnded(pid: Int32, status exitStatus: Int32) {
        debugLog("Soloist", "Exited with status \(exitStatus)")
        guard process?.processIdentifier == pid else { return }
        process = nil
        socket?.cancel()
        socket = nil
        wsPort = nil
        isActiveDevice = false
        reportedPlaybackStatus = nil
        reportedTrackUri = nil
        stopZeroconf()
        AudioSettingsController.shared.pushToEngine()

        if exitStatus == 10 {
            SoloistInstaller.forget(in: Self.root)
            build = nil
        }
        restartsInARow += 1
        guard restartsInARow <= 5 else {
            status = .failed(String(localized: "soloist.error.keeps_stopping"))
            return
        }
        status = .starting
        Task {
            try? await Task.sleep(for: .seconds(2))
            await start()
        }
    }

    /// Stops the child: on quit (`AppDelegate`), on logout (`forgetLogin`), when the user enters
    /// a key, and when a start fails. A moment to leave Spotify Connect cleanly, then it goes
    /// regardless. A crash of the app leaves it running, and the next start stops it
    /// (`stopLeftoverChild`).
    func stop() async {
        socket?.cancel()
        socket = nil
        wsPort = nil
        isActiveDevice = false
        reportedPlaybackStatus = nil
        reportedTrackUri = nil
        restoredTrack = nil
        stopZeroconf()
        playsOnWhenReady = false
        AudioFXEngine.shared.shutdown()
        guard let process else { return }
        self.process = nil
        process.terminate()
        for _ in 0 ..< 20 where process.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    /// Stops the child and deletes its data, the stored login with it: on logout, so the next
    /// account does not play through a Soloist still paired to this one. The key and the
    /// build stay; the next start pairs anew.
    func forgetLogin() async {
        await stop()
        for directory in [Self.data, Self.root.appending(path: "cache")] {
            try? FileManager.default.removeItem(at: directory)
        }
        deviceId = nil
        restoredTrack = nil
        reportedPlaybackStatus = nil
        reportedTrackUri = nil
        isActiveDevice = false
        audioQuality = nil
        audioQualityError = nil
        restartsInARow = 0
        status = .off
    }

    /// Downloads and verifies Spotify's Soloist build without requiring a key yet, so onboarding
    /// can prepare this Mac while the user generates a key in the Spotify Developer Dashboard.
    func preinstallBuild() async {
        guard !isPreinstalling, !isReinstalling else { return }
        let now = Date()
        if let existing = SoloistInstaller.current(in: Self.root),
           existing.isUsable(at: now),
           FileManager.default.fileExists(atPath: SoloistInstaller.executable(of: existing, in: Self.root).path)
        {
            build = existing
            preinstallError = nil
            return
        }
        isPreinstalling = true
        preinstallError = nil
        defer { isPreinstalling = false }
        do {
            try Self.makePrivateDirectories()
            let installed = try await SoloistInstaller.install(into: Self.root)
            SoloistInstaller.removeBuilds(in: Self.root, except: installed)
            build = installed
        } catch {
            debugLog("Soloist", "Preinstall failed: \(error)")
            preinstallError = error.localizedDescription
        }
    }

    /// Downloads the current build again and restarts Soloist with it, deleting every other
    /// build: for a build that misbehaves, or to renew before Spotifly would on its own. The
    /// download comes first, so a failed one leaves the running build as it was.
    func reinstall() async {
        guard !isReinstalling else { return }
        isReinstalling = true
        defer { isReinstalling = false }
        reinstallError = nil
        do {
            let fresh = try await SoloistInstaller.install(into: Self.root)
            await stop()
            SoloistInstaller.removeBuilds(in: Self.root, except: fresh)
            build = fresh
            restartsInARow = 0
            await start()
        } catch {
            debugLog("Soloist", "Download again failed: \(error)")
            reinstallError = error.localizedDescription
        }
    }

    // MARK: - Streaming quality

    /// Reads the quality Spotify has stored for Soloist. An answer that arrives after the user
    /// changed it is dropped: the change is newer.
    func loadAudioQuality() async {
        guard let deviceId else { return }
        let before = audioQuality
        do {
            let stored = try await SpclientAPI().audioQuality(deviceId: deviceId)
            if audioQuality == before {
                audioQuality = stored
                audioQualityError = nil
            }
        } catch {
            debugLog("Soloist", "Reading the streaming quality failed: \(error)")
            if audioQuality == nil {
                audioQualityError = String(localized: "soloist.quality.unreadable")
            }
        }
    }

    /// Stores a new quality for Soloist. The picker shows it at once, and the one before again
    /// if Spotify does not take it.
    func setAudioQuality(_ quality: AudioQuality) async {
        guard let deviceId else { return }
        let previous = audioQuality
        audioQuality = quality
        audioQualityError = nil
        do {
            try await SpclientAPI().setAudioQuality(quality, deviceId: deviceId)
        } catch {
            debugLog("Soloist", "Setting the streaming quality failed: \(error)")
            if audioQuality == quality {
                audioQuality = previous
            }
            audioQualityError = String(localized: "soloist.quality.failed")
        }
    }

    /// A child left over from a run of the app that did not stop it: Soloist refuses to share
    /// its data directory, so it would block this start.
    private func stopLeftoverChild() async {
        guard let text = try? String(contentsOf: Self.data.appending(path: "soloist.pid"), encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
        else { return }
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        guard length > 0, String(decoding: path.prefix(Int(length)), as: UTF8.self).hasPrefix(Self.root.path)
        else { return }
        debugLog("Soloist", "Stopping leftover pid \(pid)")
        kill(pid, SIGTERM)
        try? await Task.sleep(for: .milliseconds(500))
    }

    // MARK: - The socket

    /// Waits for the port Soloist writes once it listens, while the child still runs.
    private func connectSocket() async throws {
        let portFile = Self.data.appending(path: "ws.port")
        var port: Int?
        for _ in 0 ..< 100 where process != nil {
            if let text = try? String(contentsOf: portFile, encoding: .utf8) {
                port = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
                if port != nil {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let port, let url = URL(string: "ws://127.0.0.1:\(port)") else {
            throw SoloistInstaller.Failure.unpack
        }
        deviceId = try? String(contentsOf: Self.data.appending(path: ".device_id"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let socket = URLSession.shared.webSocketTask(with: url)
        socket.maximumMessageSize = 4 * 1024 * 1024
        socket.resume()
        self.socket = socket
        wsPort = port
        Task { await listen(to: socket) }
        Task {
            try? await socket.send(.string(#"{"type":"command","command":"get_state"}"#))
        }
    }

    private func listen(to socket: URLSessionWebSocketTask) async {
        while let message = try? await socket.receive() {
            guard case let .string(text) = message else { continue }
            let data = Data(text.utf8)
            if let diag = try? JSONDecoder().decode(SoloistDiagnosticEvent.self, from: data) {
                logDiagnostic(diag)
            }
            if let event = try? JSONDecoder().decode(SoloistEvent.self, from: data) {
                apply(event)
            }
        }
        debugLog("Soloist", "Socket closed")
        soloistLogger.warning("Soloist WebSocket closed while process running=\(self.process?.isRunning == true, privacy: .public)")
    }

    private func logDiagnostic(_ diag: SoloistDiagnosticEvent) {
        if let err = diag.error, !err.isEmpty {
            soloistLogger.error("Soloist WS error: \(err, privacy: .public)")
        }
        if diag.type == "playback_state" {
            let nextStatus = diag.status
            let nextUri = diag.item?.uri
            if nextStatus != reportedPlaybackStatus || nextUri != reportedTrackUri {
                reportedPlaybackStatus = nextStatus
                reportedTrackUri = nextUri
                soloistLogger.info(
                    "Soloist playback_state status=\(nextStatus ?? "nil", privacy: .public) hasItem=\(!(nextUri ?? "").isEmpty, privacy: .public) posMs=\(diag.position?.positionMs ?? -1, privacy: .public) speed=\(diag.position?.speed ?? -1, privacy: .public) active=\(diag.isActive ?? false, privacy: .public) vol=\(diag.volume ?? -1, privacy: .public)",
                )
            }
            if let restored = diag.restoredTrack, restored != restoredTrack {
                restoredTrack = restored
            }
        }
    }

    func apply(_ event: SoloistEvent) {
        if let volume = event.volume {
            let clamped = min(max(volume, 0), 100)
            currentVolumePercent = clamped
            lastSentVolumePercent = clamped
            UserDefaults.standard.set(clamped, forKey: Self.lastVolumeKey)
        }
        if let isActive = event.isActive {
            let becameActive = (isActive && !isActiveDevice)
            isActiveDevice = isActive
            if becameActive {
                AudioSettingsController.shared.pushToEngine()
            }
        }
        guard let loggedIn = event.loggedIn else { return }
        if loggedIn, (deviceId?.isEmpty ?? true) {
            deviceId = try? String(contentsOf: Self.data.appending(path: ".device_id"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        status = loggedIn ? .ready : .waitingForPairing
        soloistLogger.info("Soloist auth_state logged_in=\(loggedIn, privacy: .public) active=\(self.isActiveDevice, privacy: .public)")
        if loggedIn {
            restartsInARow = 0
            stopZeroconf()
            AudioSettingsController.shared.pushToEngine()
            if currentVolumePercent == nil {
                Task {
                    try? await socket?.send(.string(#"{"type":"command","command":"get_state"}"#))
                }
            }
        } else {
            publishZeroconfIfNeeded()
        }
        if loggedIn, playsOnWhenReady {
            playsOnWhenReady = false
            playOn()
        }
    }

    /// Advertises Soloist's Zeroconf endpoint through macOS `mDNSResponder` so devices on the
    /// local network discover it even when a VPN/TUN interface intercepts raw UDP 5353 multicast.
    private func publishZeroconfIfNeeded() {
        guard zeroconfService == nil,
              let pid = process?.processIdentifier,
              let wsPort
        else { return }
        Task {
            for _ in 0 ..< 10 {
                guard zeroconfService == nil, status == .waitingForPairing,
                      process?.processIdentifier == pid
                else { return }
                if let zcPort = Self.zeroconfPort(for: pid, wsPort: wsPort) {
                    let service = NetService(
                        domain: "local.",
                        type: "_spotify-connect._tcp.",
                        name: Self.deviceName,
                        port: Int32(zcPort),
                    )
                    service.setTXTRecord(NetService.data(fromTXTRecord: [
                        "VERSION": Data("1.0".utf8),
                        "CPath": Data("/zc".utf8),
                    ]))
                    service.publish()
                    zeroconfService = service
                    debugLog("Soloist", "Published Bonjour _spotify-connect._tcp on port \(zcPort)")
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func stopZeroconf() {
        zeroconfService?.stop()
        zeroconfService = nil
    }

    nonisolated private static func zeroconfPort(for pid: Int32, wsPort: Int) -> Int? {
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize > 0 else { return nil }
        let count = Int(bufferSize) / MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let actualSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bufferSize)
        guard actualSize > 0 else { return nil }
        let actualCount = Int(actualSize) / MemoryLayout<proc_fdinfo>.stride
        for fd in fds.prefix(actualCount) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { continue }
            guard info.psi.soi_kind == SOCKINFO_TCP,
                  info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN
            else { continue }
            let rawPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport))
            let port = Int(rawPort)
            if port != wsPort, port > 0 {
                return port
            }
        }
        return nil
    }

    /// Plays what Soloist restored, as `soloist ctl play` does. A restarted Soloist keeps the
    /// track and the position but is no longer the active device, and Spotify does not list
    /// the new process for a second or two, so a transfer fails; this local command does not
    /// (probe 4 of `plans/done/choose-the-output-device.md`).
    func playOn() {
        guard let socket else { return }
        Task {
            do {
                try await socket.send(.string(#"{"type":"command","command":"play"}"#))
            } catch {
                debugLog("Soloist", "Playing on after the restart failed: \(error)")
            }
        }
    }

    /// Asks Soloist directly over loopback WebSocket to claim active Connect status.
    func activate() async {
        guard let socket else { return }
        do {
            try await socket.send(.string(#"{"type":"command","command":"activate"}"#))
        } catch {
            debugLog("Soloist", "Activate failed: \(error)")
        }
    }

    /// Plays a Spotify URI directly on Soloist over loopback WebSocket as a warm fallback.
    func play(uri: String) async {
        guard let socket,
              let data = try? JSONSerialization.data(withJSONObject: [
                  "type": "command",
                  "command": "play",
                  "uri": uri,
              ]),
              let json = String(data: data, encoding: .utf8)
        else { return }
        do {
            try await socket.send(.string(json))
        } catch {
            debugLog("Soloist", "Direct WS play failed: \(error)")
        }
    }

    /// Applies volume immediately over Soloist's local loopback WebSocket while cloud sync catches up.
    func setVolume(_ percent: Int, force: Bool = false) {
        let clamped = min(max(percent, 0), 100)
        currentVolumePercent = clamped
        UserDefaults.standard.set(clamped, forKey: Self.lastVolumeKey)
        guard (force || clamped != lastSentVolumePercent), let socket, status == .ready else { return }
        lastSentVolumePercent = clamped
        Task { [weak self] in
            do {
                try await socket.send(.string("{\"type\":\"command\",\"command\":\"set_volume\",\"volume\":\(clamped)}"))
            } catch {
                self?.lastSentVolumePercent = nil
                soloistLogger.error("Soloist set_volume(\(clamped, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Sends an intermediate ramp step over loopback WS without overwriting the target saved volume.
    func sendVolumeStep(_ percent: Int) {
        let clamped = min(max(percent, 0), 100)
        guard clamped != lastSentVolumePercent, let socket, status == .ready else { return }
        lastSentVolumePercent = clamped
        Task { [weak self] in
            do {
                try await socket.send(.string("{\"type\":\"command\",\"command\":\"set_volume\",\"volume\":\(clamped)}"))
            } catch {
                self?.lastSentVolumePercent = nil
                soloistLogger.error("Soloist sendVolumeStep(\(clamped, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    #if DEBUG
        /// `DemoLibrary`'s Soloist: ready under the device id its device list names as this Mac,
        /// without running.
        func showDemo(deviceId: String) {
            self.deviceId = deviceId
            status = .ready
        }
    #endif

    // MARK: - Output device

    /// Plays on another device, or on the system output for nil. Soloist reads it only as it
    /// starts, so a running Soloist starts again at once, and plays on if it was playing.
    func chooseOutput(_ uid: String?) async {
        #if DEBUG
            if DemoLibrary.isOn { return }
        #endif
        guard uid != outputDevice else { return }
        outputDevice = uid
        UserDefaults.standard.set(uid, forKey: Self.outputDeviceKey)
        debugLog("Soloist", "Output: \(uid ?? "system output")")
        // A start in progress, an earlier choice's included, would fail if its process were
        // stopped under it; once it is done, this one restarts onto the latest choice.
        while isStarting {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard process != nil else { return }
        let wasPlaying = PlayerModel.shared.isPlayingHere && PlayerModel.shared.playback?.isPlaying == true
        await stop()
        playsOnWhenReady = wasPlaying
        await start()
    }

    private func forgetOutputDevice() {
        debugLog("Soloist", "Output \(outputDevice ?? "") is gone, playing on the system output")
        outputDevice = nil
        UserDefaults.standard.removeObject(forKey: Self.outputDeviceKey)
    }

    /// A chosen device that goes away is forgotten, and Soloist moves to the system output.
    private func watchOutputs() {
        guard !watchesOutputs else { return }
        watchesOutputs = true
        Task {
            for await devices in glidifyObserve({ AudioOutputs.shared.devices }) {
                if Self.isGone(outputDevice, from: devices) {
                    await chooseOutput(nil)
                }
            }
        }
    }

    nonisolated static func isGone(_ uid: String?, from devices: [AudioOutput]) -> Bool {
        guard let uid else { return false }
        return !devices.contains { $0.uid == uid }
    }

    nonisolated static func outputArguments(_ uid: String?) -> [String] {
        uid.map { ["-d", $0] } ?? []
    }
}

/// What Spotifly reads from Soloist's loopback WebSocket events (`auth_state`, `playback_state`,
/// `volume_changed`, `device_changed`).
nonisolated struct SoloistEvent: Decodable, Equatable {
    let loggedIn: Bool?
    let volume: Int?
    let isActive: Bool?

    enum CodingKeys: String, CodingKey {
        case loggedIn = "logged_in"
        case volume
        case isActive = "is_active"
    }
}

struct SoloistRestoredTrack: Equatable {
    let track: Track
    let positionMs: UInt32
}

private nonisolated struct SoloistDiagnosticEvent: Decodable {
    struct Identity: Decodable {
        let name: String?
    }

    struct Cover: Decodable {
        let url: String?
        let size: String?
    }

    struct VisualIdentity: Decodable {
        let cover: [Cover]?
    }

    struct EntityDecorations: Decodable {
        let identity: Identity?
    }

    struct EntityRef: Decodable {
        let uri: String?
        let decorations: EntityDecorations?
    }

    struct Parent: Decodable {
        let entity: EntityRef?
    }

    struct PlaybackInfo: Decodable {
        let durationMs: Int?

        enum CodingKeys: String, CodingKey {
            case durationMs = "duration_ms"
        }
    }

    struct Decorations: Decodable {
        let identity: Identity?
        let visualIdentity: VisualIdentity?
        let parent: Parent?
        let creators: [Parent]?
        let playback: PlaybackInfo?

        enum CodingKeys: String, CodingKey {
            case identity
            case visualIdentity = "visual_identity"
            case parent
            case creators
            case playback
        }
    }

    struct Item: Decodable {
        let uri: String?
        let decorations: Decorations?
    }

    struct Position: Decodable {
        let positionMs: Int?
        let speed: Double?

        enum CodingKeys: String, CodingKey {
            case positionMs = "position_ms"
            case speed
        }
    }

    let type: String?
    let status: String?
    let item: Item?
    let position: Position?
    let volume: Int?
    let isActive: Bool?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case type
        case status
        case item
        case position
        case volume
        case isActive = "is_active"
        case error
    }

    @MainActor
    var restoredTrack: SoloistRestoredTrack? {
        guard let item,
              let uri = item.uri,
              !uri.isEmpty,
              let trackId = SpotifyURI.trackId(from: uri),
              !trackId.isEmpty,
              let title = item.decorations?.identity?.name,
              !title.isEmpty
        else { return nil }

        let artistNames = (item.decorations?.creators ?? [])
            .compactMap { $0.entity?.decorations?.identity?.name }
            .filter { !$0.isEmpty }
        let artistName = artistNames.isEmpty ? "" : artistNames.joined(separator: ", ")
        let artistId = item.decorations?.creators?.first?.entity?.uri.flatMap { SpotifyURI.id(from: $0, kind: "artist") }
        let albumEntity = item.decorations?.parent?.entity
        let albumName = albumEntity?.decorations?.identity?.name
        let albumId = albumEntity?.uri.flatMap { SpotifyURI.id(from: $0, kind: "album") }
        let durationMs = max(0, item.decorations?.playback?.durationMs ?? 0)
        let posMs = UInt32(max(0, min(position?.positionMs ?? 0, Int(UInt32.max))))

        var seenURLs = Set<String>()
        var variants: [ImageVariant] = []
        for cover in item.decorations?.visualIdentity?.cover ?? [] {
            guard let raw = cover.url, seenURLs.insert(raw).inserted, let url = URL(string: raw) else { continue }
            let px: Int = switch cover.size {
            case "xlarge": 640
            case "large": 640
            case "default": 300
            case "small": 64
            default: 300
            }
            variants.append(ImageVariant(url: url, size: px))
        }
        variants.sort { $0.size > $1.size }

        let track = Track(
            id: trackId,
            name: title,
            uri: uri,
            durationMs: durationMs,
            trackNumber: nil,
            albumId: albumId,
            artistId: artistId,
            artistName: artistName,
            albumName: albumName,
            images: ImageSet(variants: variants),
        )
        return SoloistRestoredTrack(track: track, positionMs: posMs)
    }
}
