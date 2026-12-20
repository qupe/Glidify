//
//  KeychainManager.swift
//  Spotifly
//
//  Manages secure storage of Spotify OAuth tokens in the macOS/iOS Keychain
//

import Foundation
import Security

/// Manages secure storage of authentication tokens in the Keychain
nonisolated enum KeychainManager {
    /// Shared keychain access group - allows both dev and release builds to access the same items
    /// Format: TeamID.groupName (must match keychain-access-groups in entitlements)
    private static let accessGroup = "89S4HZY343.com.glidify.keychain"

    // MARK: - The dashboard grant, which no longer exists

    /// Deletes what the dashboard app left behind: the Web API access and refresh tokens, and
    /// the client id the user typed in to obtain them.
    ///
    /// Housekeeping on someone else's machine, run once per launch because there is nowhere
    /// cheaper to run it. The refresh token is a live credential for an app Glidify no longer
    /// speaks to, and leaving it in the user's keychain forever is not ours to do. Delete this
    /// once enough releases have passed that no installed copy still holds one.
    static func purgeDashboardGrant() {
        for key in ["spotify_access_token", "spotify_refresh_token", "spotify_expires_at"] {
            delete(key: key, service: "com.glidify.oauth")
        }
        delete(key: "spotify_custom_client_id", service: "com.glidify.config")
    }

    // MARK: - Keymaster grant

    private static let keymasterService = "com.glidify.keymaster"
    private static let keymasterTokensKey = "keymaster_tokens"

    /// Stored as one item rather than a key per field, which is how the Web API tokens were
    /// kept. The four values are only meaningful together — an access token paired with another
    /// grant's expiry, or with a refresh token that has since rotated, is worse than nothing —
    /// and a single write cannot leave them half-updated.
    static func saveKeymasterTokens(_ tokens: KeymasterTokens) throws {
        try save(
            key: keymasterTokensKey,
            data: JSONEncoder().encode(tokens),
            service: keymasterService,
        )
    }

    static func loadKeymasterTokens() -> KeymasterTokens? {
        guard let data = load(key: keymasterTokensKey, service: keymasterService) else {
            return nil
        }
        return try? JSONDecoder().decode(KeymasterTokens.self, from: data)
    }

    static func clearKeymasterTokens() {
        delete(key: keymasterTokensKey, service: keymasterService)
    }

    // MARK: - Stored accesspoint login, which no longer exists

    private static let storedLoginService = "com.glidify.librespot"
    private static let storedLoginKey = "stored_login"

    /// Set once the stored login has been deleted, so the launch after does not ask again.
    static let storedLoginClearedKey = "clearedStoredLogin"

    /// Deletes the reusable accesspoint login the built-in player kept, which nothing reads
    /// since Soloist became the only player, and which is a live credential for the account.
    /// Once, at launch (`GlidifyApp.init`), beside `ContainerMigration`, which deletes the file
    /// an older version kept it in: nothing writes it any more, so once is enough.
    static func clearStoredLoginOnce(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: storedLoginClearedKey) else { return }
        delete(key: storedLoginKey, service: storedLoginService)
        defaults.set(true, forKey: storedLoginClearedKey)
    }

    // MARK: - Soloist key

    private static let soloistService = "com.glidify.soloist"
    private static let soloistKey = "api_key"

    /// The key from Spotify's Soloist dashboard, which Soloist needs to start (`SoloistEngine`).
    static func saveSoloistKey(_ key: String) throws {
        try save(key: soloistKey, data: Data(key.utf8), service: soloistService)
    }

    static func loadSoloistKey() -> String? {
        load(key: soloistKey, service: soloistService).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: - Genius API token

    private static let geniusService = "com.glidify.genius"
    private static let geniusTokenKey = "client_access_token"

    static func saveGeniusToken(_ token: String) throws {
        try save(key: geniusTokenKey, data: Data(token.utf8), service: geniusService)
    }

    static func loadGeniusToken() -> String? {
        load(key: geniusTokenKey, service: geniusService).map { String(decoding: $0, as: UTF8.self) }
    }

    static func clearGeniusToken() {
        delete(key: geniusTokenKey, service: geniusService)
    }

    // MARK: - Last.fm credentials & session

    struct LastFMCredentials: Codable, Sendable {
        let apiKey: String
        let apiSecret: String
    }

    struct LastFMSession: Codable, Sendable {
        let sessionKey: String
        let username: String
    }

    private static let lastFMService = "com.glidify.lastfm"
    private static let lastFMCredentialsKey = "api_credentials"
    private static let lastFMSessionKey = "session"

    static func saveLastFMCredentials(apiKey: String, apiSecret: String) throws {
        let data = try JSONEncoder().encode(LastFMCredentials(apiKey: apiKey, apiSecret: apiSecret))
        try save(key: lastFMCredentialsKey, data: data, service: lastFMService)
    }

    static func loadLastFMCredentials() -> LastFMCredentials? {
        guard let data = load(key: lastFMCredentialsKey, service: lastFMService) else { return nil }
        return try? JSONDecoder().decode(LastFMCredentials.self, from: data)
    }

    static func clearLastFMCredentials() {
        delete(key: lastFMCredentialsKey, service: lastFMService)
    }

    static func saveLastFMSession(sessionKey: String, username: String) throws {
        let data = try JSONEncoder().encode(LastFMSession(sessionKey: sessionKey, username: username))
        try save(key: lastFMSessionKey, data: data, service: lastFMService)
    }

    static func loadLastFMSession() -> LastFMSession? {
        guard let data = load(key: lastFMSessionKey, service: lastFMService) else { return nil }
        return try? JSONDecoder().decode(LastFMSession.self, from: data)
    }

    static func clearLastFMSession() {
        delete(key: lastFMSessionKey, service: lastFMService)
    }

    // MARK: - Private Storage (Local 0600 store + one-time legacy Keychain migration)

    private static let store = LocalCredentialStore(accessGroup: accessGroup)

    private static func save(key: String, data: Data, service: String) throws {
        try store.save(key: key, data: data, service: service)
    }

    private static func load(key: String, service: String) -> Data? {
        store.load(key: key, service: service)
    }

    private static func delete(key: String, service: String) {
        store.delete(key: key, service: service)
    }
}

/// Persists Glidify tokens in a private owner-only (`0600`) file inside Application Support
/// so ad-hoc local builds (`codesign -s -`) do not trigger macOS Keychain password prompts
/// on every rebuild, while seamlessly migrating existing legacy Keychain items once.
private nonisolated final class LocalCredentialStore: @unchecked Sendable {
    private let accessGroup: String
    private let lock = NSLock()
    private var memoryCache: [String: Data] = [:]
    private var diskMap: [String: String]?
    private var skippedLegacyKeys: Set<String> = []

    init(accessGroup: String) {
        self.accessGroup = accessGroup
    }

    private var storeURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Glidify", isDirectory: true)
            .appendingPathComponent(".credentials.json", isDirectory: false)
    }

    private func compositeKey(service: String, key: String) -> String {
        "\(service)::\(key)"
    }

    func load(key: String, service: String) -> Data? {
        let id = compositeKey(service: service, key: key)

        lock.lock()
        if let cached = memoryCache[id] {
            lock.unlock()
            return cached
        }
        let disk = loadDiskMapLocked()
        if let b64 = disk[id], let decoded = Data(base64Encoded: b64) {
            memoryCache[id] = decoded
            lock.unlock()
            return decoded
        }
        let alreadySkipped = skippedLegacyKeys.contains(id)
        lock.unlock()

        guard !alreadySkipped else { return nil }

        // One-time migration from legacy macOS Keychain if present
        if let legacyData = loadFromLegacyKeychain(key: key, service: service) {
            try? save(key: key, data: legacyData, service: service)
            return legacyData
        }

        lock.lock()
        skippedLegacyKeys.insert(id)
        lock.unlock()
        return nil
    }

    func save(key: String, data: Data, service: String) throws {
        let id = compositeKey(service: service, key: key)

        lock.lock()
        memoryCache[id] = data
        skippedLegacyKeys.remove(id)
        var disk = loadDiskMapLocked()
        disk[id] = data.base64EncodedString()
        let writeError = persistDiskMapLocked(disk)
        lock.unlock()

        if let writeError {
            throw writeError
        }

        // Remove signature-bound Keychain entry so macOS never prompts for it again.
        deleteFromLegacyKeychain(key: key, service: service)
    }

    func delete(key: String, service: String) {
        let id = compositeKey(service: service, key: key)

        lock.lock()
        memoryCache.removeValue(forKey: id)
        skippedLegacyKeys.insert(id)
        var disk = loadDiskMapLocked()
        if disk.removeValue(forKey: id) != nil {
            _ = persistDiskMapLocked(disk)
        }
        lock.unlock()

        deleteFromLegacyKeychain(key: key, service: service)
    }

    private func loadDiskMapLocked() -> [String: String] {
        if let diskMap {
            return diskMap
        }
        guard let url = storeURL,
              let raw = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode([String: String].self, from: raw)
        else {
            diskMap = [:]
            return [:]
        }
        diskMap = parsed
        return parsed
    }

    private func persistDiskMapLocked(_ map: [String: String]) -> Error? {
        diskMap = map
        guard let url = storeURL else {
            return KeychainError.saveFailed(errSecParam)
        }
        do {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let encoded = try JSONEncoder().encode(map)
            try encoded.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return nil
        } catch {
            return error
        }
    }

    private func legacyQuery(key: String, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }

    private func loadFromLegacyKeychain(key: String, service: String) -> Data? {
        var query = legacyQuery(key: key, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteFromLegacyKeychain(key: String, service: String) {
        SecItemDelete(legacyQuery(key: key, service: service) as CFDictionary)
    }
}

/// Errors that can occur during keychain operations
enum KeychainError: Error, LocalizedError {
    case saveFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case let .saveFailed(status):
            "Failed to save to keychain: \(status)"
        }
    }
}
