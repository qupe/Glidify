//
//  SocialConnect.swift
//  Glidify
//
//  Spotify Social Connect / Jam models and decoders matching the MIT-licensed
//  `social_connect_v2.proto` schema and the live `v3/sessions/current` JSON payload
//  documented in `docs/SPOTIFY_JAM_AUDIT.md`.
//

import Foundation

public nonisolated enum JamSessionType: Equatable, Sendable {
    case unknown(Int)
    case inPerson
    case remote
    case remoteV2

    init(rawNumber: Int) {
        switch rawNumber {
        case 3: self = .inPerson
        case 4: self = .remote
        case 5: self = .remoteV2
        default: self = .unknown(rawNumber)
        }
    }

    init(wireName: String) {
        switch wireName.uppercased() {
        case "IN_PERSON": self = .inPerson
        case "REMOTE": self = .remote
        case "REMOTE_V2": self = .remoteV2
        default: self = .unknown(0)
        }
    }
}

public nonisolated enum JamPlaybackControl: Equatable, Sendable {
    case unknown(String)
    case controlOnly
    case listenOnly
    case listenAndControl

    init(rawNumber: Int) {
        switch rawNumber {
        case 1: self = .controlOnly
        case 2: self = .listenAndControl
        case 3: self = .listenOnly
        default: self = .unknown("ENUM_\(rawNumber)")
        }
    }

    init(wireName: String) {
        switch wireName.uppercased() {
        case "CONTROL", "CONTROL_ONLY", "QUEUE_ONLY": self = .controlOnly
        case "LISTEN_ONLY": self = .listenOnly
        case "LISTEN_AND_CONTROL": self = .listenAndControl
        default: self = .unknown(wireName)
        }
    }
}

public nonisolated enum JamParticipantVolumeControl: Equatable, Sendable {
    case unknown(String)
    case unavailable
    case available

    init(wireName: String) {
        switch wireName.uppercased() {
        case "UNAVAILABLE": self = .unavailable
        case "AVAILABLE": self = .available
        default: self = .unknown(wireName)
        }
    }
}

public nonisolated enum JamSessionUpdateReason: Equatable, Sendable {
    case unknown(String)
    case newSession
    case userJoined
    case userLeft
    case sessionDeleted
    case youLeft
    case youWereKicked
    case youJoined
    case participantPromotedToHost
    case discoverabilityChanged
    case userKicked
    case queueOnlyModeControlChanged
    case wifiBroadcastChanged
    case volumeControlPermissionsChanged
    case activeDeviceChanged
    case sessionMemberUpdated
    case sessionActivated
    case sessionMemberPauseChanged
    case jamCappingStatusChanged

    init(rawNumber: Int) {
        switch rawNumber {
        case 1: self = .newSession
        case 2: self = .userJoined
        case 3: self = .userLeft
        case 4: self = .sessionDeleted
        case 5: self = .youLeft
        case 6: self = .youWereKicked
        case 7: self = .youJoined
        case 8: self = .participantPromotedToHost
        case 9: self = .discoverabilityChanged
        case 10: self = .userKicked
        default: self = .unknown("ENUM_\(rawNumber)")
        }
    }

    init(wireName: String) {
        switch wireName.uppercased() {
        case "NEW_SESSION": self = .newSession
        case "USER_JOINED": self = .userJoined
        case "USER_LEFT": self = .userLeft
        case "SESSION_DELETED": self = .sessionDeleted
        case "YOU_LEFT": self = .youLeft
        case "YOU_WERE_KICKED": self = .youWereKicked
        case "YOU_JOINED": self = .youJoined
        case "PARTICIPANT_PROMOTED_TO_HOST": self = .participantPromotedToHost
        case "DISCOVERABILITY_CHANGED": self = .discoverabilityChanged
        case "USER_KICKED": self = .userKicked
        case "QUEUE_ONLY_MODE_CONTROL_CHANGED": self = .queueOnlyModeControlChanged
        case "WIFI_BROADCAST_CHANGED": self = .wifiBroadcastChanged
        case "VOLUME_CONTROL_PERMISSIONS_CHANGED": self = .volumeControlPermissionsChanged
        case "ACTIVE_DEVICE_CHANGED": self = .activeDeviceChanged
        case "SESSION_MEMBER_UPDATED": self = .sessionMemberUpdated
        case "SESSION_ACTIVATED": self = .sessionActivated
        case "SESSION_MEMBER_PAUSE_CHANGED": self = .sessionMemberPauseChanged
        case "JAM_CAPPING_STATUS_CHANGED": self = .jamCappingStatusChanged
        default: self = .unknown(wireName)
        }
    }

    /// True when the local user is no longer part of the session.
    public var endsLocalMembership: Bool {
        switch self {
        case .sessionDeleted, .youLeft, .youWereKicked:
            true
        default:
            false
        }
    }
}

public nonisolated struct JamOutputDeviceInfo: Equatable, Sendable {
    public var outputDeviceType: String = ""
    public var deviceName: String = ""

    public init(outputDeviceType: String = "", deviceName: String = "") {
        self.outputDeviceType = outputDeviceType
        self.deviceName = deviceName
    }

    static func parse(from data: Data) -> JamOutputDeviceInfo {
        var info = JamOutputDeviceInfo()
        for field in ProtobufReader.fields(in: data) {
            switch field.number {
            case 1: info.outputDeviceType = String(field.int64)
            case 2: info.deviceName = field.string
            default: break
            }
        }
        return info
    }

    fileprivate static func decode(from dict: [String: Any]) -> JamOutputDeviceInfo {
        JamOutputDeviceInfo(
            outputDeviceType: SocialConnectJSON.string(dict, ["output_device_type", "outputDeviceType"]) ?? "",
            deviceName: SocialConnectJSON.string(dict, ["device_name", "deviceName"]) ?? "",
        )
    }
}

public nonisolated struct JamHostDeviceInfo: Equatable, Sendable {
    public var deviceId: String = ""
    public var outputDeviceInfo: JamOutputDeviceInfo?
    public var deviceName: String = ""
    public var deviceType: String = ""
    public var isGroup: Bool = false

    public init(
        deviceId: String = "",
        outputDeviceInfo: JamOutputDeviceInfo? = nil,
        deviceName: String = "",
        deviceType: String = "",
        isGroup: Bool = false,
    ) {
        self.deviceId = deviceId
        self.outputDeviceInfo = outputDeviceInfo
        self.deviceName = deviceName
        self.deviceType = deviceType
        self.isGroup = isGroup
    }

    static func parse(from data: Data) -> JamHostDeviceInfo {
        var info = JamHostDeviceInfo()
        for field in ProtobufReader.fields(in: data) {
            switch field.number {
            case 1: info.deviceId = field.string
            case 2: info.outputDeviceInfo = JamOutputDeviceInfo.parse(from: field.bytes)
            case 3: info.deviceName = field.string
            case 4: info.deviceType = String(field.int64)
            case 5: info.isGroup = field.bool
            default: break
            }
        }
        return info
    }

    fileprivate static func decode(from dict: [String: Any]) -> JamHostDeviceInfo {
        let outputDict = (dict["output_device_info"] ?? dict["outputDeviceInfo"]) as? [String: Any]
        return JamHostDeviceInfo(
            deviceId: SocialConnectJSON.string(dict, ["device_id", "deviceId"]) ?? "",
            outputDeviceInfo: outputDict.map(JamOutputDeviceInfo.decode(from:)),
            deviceName: SocialConnectJSON.string(dict, ["device_name", "deviceName"]) ?? "",
            deviceType: SocialConnectJSON.string(dict, ["device_type", "deviceType"]) ?? "",
            isGroup: SocialConnectJSON.bool(dict, ["is_group", "isGroup"]) ?? false,
        )
    }
}

public nonisolated struct JamUserCapabilities: Equatable, Sendable {
    public var invite: Bool = false
    public var removeParticipants: Bool = false
    public var manageParticipantSettings: Bool = false
    public var askToUpgrade: Bool = false

    public init(
        invite: Bool = false,
        removeParticipants: Bool = false,
        manageParticipantSettings: Bool = false,
        askToUpgrade: Bool = false,
    ) {
        self.invite = invite
        self.removeParticipants = removeParticipants
        self.manageParticipantSettings = manageParticipantSettings
        self.askToUpgrade = askToUpgrade
    }

    static func parse(from data: Data) -> JamUserCapabilities {
        var caps = JamUserCapabilities()
        for field in ProtobufReader.fields(in: data) {
            switch field.number {
            case 1: caps.invite = field.bool
            case 2: caps.removeParticipants = field.bool
            case 3: caps.manageParticipantSettings = field.bool
            case 4: caps.askToUpgrade = field.bool
            default: break
            }
        }
        return caps
    }

    fileprivate static func decode(from dict: [String: Any]) -> JamUserCapabilities {
        JamUserCapabilities(
            invite: SocialConnectJSON.bool(dict, ["invite"]) ?? false,
            removeParticipants: SocialConnectJSON.bool(dict, ["remove_participants", "removeParticipants"]) ?? false,
            manageParticipantSettings: SocialConnectJSON.bool(dict, ["manage_participant_settings", "manageParticipantSettings"]) ?? false,
            askToUpgrade: SocialConnectJSON.bool(dict, ["ask_to_upgrade", "askToUpgrade"]) ?? false,
        )
    }
}

public nonisolated struct JamSessionConfig: Equatable, Sendable {
    public var receiveDegradedAdsExperience: Bool = false

    public init(receiveDegradedAdsExperience: Bool = false) {
        self.receiveDegradedAdsExperience = receiveDegradedAdsExperience
    }

    fileprivate static func decode(from dict: [String: Any]) -> JamSessionConfig {
        JamSessionConfig(
            receiveDegradedAdsExperience: SocialConnectJSON.bool(dict, ["receive_degraded_ads_experience", "receiveDegradedAdsExperience"]) ?? false,
        )
    }
}

public nonisolated struct JamSessionMember: Identifiable, Equatable, Sendable {
    public var timestamp: Int64 = 0
    public var id: String = ""
    public var username: String = ""
    public var displayName: String = ""
    public var imageURL: String = ""
    public var largeImageURL: String = ""
    public var isListening: Bool = false
    public var isControlling: Bool = false
    public var playbackControl: JamPlaybackControl = .unknown("")
    public var isCurrentUser: Bool = false
    public var listenMode: Bool = false
    public var isAnonymous: Bool = false

    public init(
        timestamp: Int64 = 0,
        id: String = "",
        username: String = "",
        displayName: String = "",
        imageURL: String = "",
        largeImageURL: String = "",
        isListening: Bool = false,
        isControlling: Bool = false,
        playbackControl: JamPlaybackControl = .unknown(""),
        isCurrentUser: Bool = false,
        listenMode: Bool = false,
        isAnonymous: Bool = false,
    ) {
        self.timestamp = timestamp
        self.id = id
        self.username = username
        self.displayName = displayName
        self.imageURL = imageURL
        self.largeImageURL = largeImageURL
        self.isListening = isListening
        self.isControlling = isControlling
        self.playbackControl = playbackControl
        self.isCurrentUser = isCurrentUser
        self.listenMode = listenMode
        self.isAnonymous = isAnonymous
    }

    public var effectiveName: String {
        if !displayName.isEmpty { return displayName }
        if !username.isEmpty { return username }
        return id
    }

    public static func parse(from data: Data) -> JamSessionMember {
        var member = JamSessionMember()
        for field in ProtobufReader.fields(in: data) {
            switch field.number {
            case 1: member.timestamp = field.int64
            case 2: member.id = field.string
            case 3: member.username = field.string
            case 4: member.displayName = field.string
            case 5: member.imageURL = field.string
            case 6: member.largeImageURL = field.string
            case 7: member.isListening = field.bool
            case 8: member.isControlling = field.bool
            case 9: member.playbackControl = JamPlaybackControl(rawNumber: Int(field.int64))
            case 10: member.isCurrentUser = field.bool
            default: break
            }
        }
        return member
    }

    fileprivate static func decode(from dict: [String: Any]) -> JamSessionMember {
        var control: JamPlaybackControl = .unknown("")
        if let rawControl = dict["playbackControl"] ?? dict["playback_control"] {
            if let s = rawControl as? String {
                control = JamPlaybackControl(wireName: s)
            } else if let n = rawControl as? NSNumber {
                control = JamPlaybackControl(rawNumber: n.intValue)
            }
        }
        return JamSessionMember(
            timestamp: SocialConnectJSON.int64(dict, ["joined_timestamp", "joinedTimestamp", "timestamp"]) ?? 0,
            id: SocialConnectJSON.string(dict, ["id"]) ?? "",
            username: SocialConnectJSON.string(dict, ["username"]) ?? "",
            displayName: SocialConnectJSON.string(dict, ["display_name", "displayName"]) ?? "",
            imageURL: SocialConnectJSON.string(dict, ["image_url", "imageUrl"]) ?? "",
            largeImageURL: SocialConnectJSON.string(dict, ["large_image_url", "largeImageUrl"]) ?? "",
            isListening: SocialConnectJSON.bool(dict, ["is_listening", "isListening"]) ?? false,
            isControlling: SocialConnectJSON.bool(dict, ["is_controlling", "isControlling"]) ?? false,
            playbackControl: control,
            isCurrentUser: SocialConnectJSON.bool(dict, ["is_current_user", "isCurrentUser"]) ?? false,
            listenMode: SocialConnectJSON.bool(dict, ["listen_mode", "listenMode"]) ?? false,
            isAnonymous: SocialConnectJSON.bool(dict, ["is_anonymous", "isAnonymous"]) ?? false,
        )
    }
}

public nonisolated struct JamSession: Identifiable, Equatable, Sendable {
    public var timestamp: Int64 = 0
    public var sessionId: String = ""
    public var joinSessionToken: String = ""
    public var joinSessionURL: String = ""
    public var joinSessionURI: String = ""
    public var sessionOwnerId: String = ""
    public var members: [JamSessionMember] = []
    public var isSessionOwner: Bool = false
    public var isListening: Bool = false
    public var isControlling: Bool = false
    public var isDiscoverable: Bool = false
    public var initialSessionType: JamSessionType = .unknown(0)
    public var hostActiveDeviceId: String?
    public var maxMemberCount: Int = 32
    public var participantVolumeControl: JamParticipantVolumeControl = .unknown("")
    public var active: Bool = true
    public var queueOnlyMode: Bool = false
    public var wifiBroadcast: Bool = false
    public var hostDeviceInfo: JamHostDeviceInfo?
    public var broadcastMode: Bool = false
    public var redirectCommands: Bool = false
    public var isPaused: Bool = false
    public var userCapabilities: JamUserCapabilities = JamUserCapabilities()
    public var isJamPaused: Bool = false
    public var isJamCapped: Bool = false
    public var sessionConfig: JamSessionConfig?
    public var requiresJamLens: Bool = false

    public var id: String { sessionId }

    /// Web invite link that can be pasted into Spotify, Glidify, or encoded into a QR code.
    public var shareURLString: String? {
        guard !joinSessionToken.isEmpty else { return nil }
        return "https://open.spotify.com/socialsession/\(joinSessionToken)"
    }

    public var hostMember: JamSessionMember? {
        members.first { $0.id == sessionOwnerId } ?? members.first
    }

    public var canInvite: Bool {
        userCapabilities.invite || isSessionOwner
    }

    public var canRemoveParticipants: Bool {
        userCapabilities.removeParticipants || isSessionOwner
    }

    public var canManageParticipantSettings: Bool {
        userCapabilities.manageParticipantSettings || isSessionOwner
    }

    public init() {}

    /// Decodes a `socialconnect.Session` protobuf payload (`social_connect_v2.proto` + live v2 tags).
    public static func parse(from data: Data) -> JamSession {
        var session = JamSession()
        for field in ProtobufReader.fields(in: data) {
            switch field.number {
            case 1: session.timestamp = field.int64
            case 2: session.sessionId = field.string
            case 3: session.joinSessionToken = field.string
            case 4: session.joinSessionURL = field.string
            case 5: session.sessionOwnerId = field.string
            case 6: session.members.append(JamSessionMember.parse(from: field.bytes))
            case 7: session.joinSessionURI = field.string
            // Field 8 is reserved in `social_connect_v2.proto`.
            case 9: session.isSessionOwner = field.bool
            case 10: session.isListening = field.bool
            case 11: session.isControlling = field.bool
            case 12: session.isDiscoverable = field.bool
            case 13: session.initialSessionType = JamSessionType(rawNumber: Int(field.int64))
            case 14: session.hostActiveDeviceId = field.string
            case 15: session.maxMemberCount = Int(field.int64)
            case 17: session.active = field.bool
            case 23: session.hostDeviceInfo = JamHostDeviceInfo.parse(from: field.bytes)
            case 27: session.userCapabilities = JamUserCapabilities.parse(from: field.bytes)
            case 31: session.requiresJamLens = field.bool
            default: break
            }
        }
        return session
    }

    /// Decodes a JSON representation returned by Dealer or `social-connect/v2|v3` HTTP endpoints.
    public static func decodeJSON(from data: Data) -> JamSession? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return decode(from: object)
    }

    fileprivate static func decode(from dict: [String: Any]) -> JamSession {
        var session = JamSession()
        session.timestamp = SocialConnectJSON.int64(dict, ["timestamp"]) ?? 0
        session.sessionId = SocialConnectJSON.string(dict, ["session_id", "sessionId"]) ?? ""
        session.joinSessionToken = SocialConnectJSON.string(dict, ["join_session_token", "joinSessionToken"]) ?? ""
        session.joinSessionURL = SocialConnectJSON.string(dict, ["join_session_url", "joinSessionUrl"]) ?? ""
        session.joinSessionURI = SocialConnectJSON.string(dict, ["join_session_uri", "joinSessionUri"]) ?? ""
        session.sessionOwnerId = SocialConnectJSON.string(dict, ["session_owner_id", "sessionOwnerId"]) ?? ""
        if let rawMembers = (dict["session_members"] ?? dict["sessionMembers"]) as? [[String: Any]] {
            session.members = rawMembers.map(JamSessionMember.decode(from:))
        }
        session.isSessionOwner = SocialConnectJSON.bool(dict, ["is_session_owner", "isSessionOwner"]) ?? false
        session.isListening = SocialConnectJSON.bool(dict, ["is_listening", "isListening"]) ?? false
        session.isControlling = SocialConnectJSON.bool(dict, ["is_controlling", "isControlling"]) ?? false
        session.isDiscoverable = SocialConnectJSON.bool(dict, ["is_discoverable", "isDiscoverable"]) ?? false
        if let rawType = dict["initial_session_type"] ?? dict["initialSessionType"] {
            if let s = rawType as? String {
                session.initialSessionType = JamSessionType(wireName: s)
            } else if let n = rawType as? NSNumber {
                session.initialSessionType = JamSessionType(rawNumber: n.intValue)
            }
        }
        session.hostActiveDeviceId = SocialConnectJSON.string(dict, ["host_active_device_id", "hostActiveDeviceId"])
        if let maxCount = SocialConnectJSON.int64(dict, ["maxMemberCount", "max_member_count"]) {
            session.maxMemberCount = Int(maxCount)
        }
        if let pvc = SocialConnectJSON.string(dict, ["participantVolumeControl", "participant_volume_control"]) {
            session.participantVolumeControl = JamParticipantVolumeControl(wireName: pvc)
        }
        session.active = SocialConnectJSON.bool(dict, ["active"]) ?? true
        session.queueOnlyMode = SocialConnectJSON.bool(dict, ["queue_only_mode", "queueOnlyMode"]) ?? false
        session.wifiBroadcast = SocialConnectJSON.bool(dict, ["wifi_broadcast", "wifiBroadcast"]) ?? false
        if let rawHost = (dict["host_device_info"] ?? dict["hostDeviceInfo"]) as? [String: Any] {
            session.hostDeviceInfo = JamHostDeviceInfo.decode(from: rawHost)
        }
        session.broadcastMode = SocialConnectJSON.bool(dict, ["broadcast_mode", "broadcastMode"]) ?? false
        session.redirectCommands = SocialConnectJSON.bool(dict, ["redirectCommands", "redirect_commands"]) ?? false
        session.isPaused = SocialConnectJSON.bool(dict, ["is_paused", "isPaused"]) ?? false
        if let rawCaps = (dict["user_capabilities"] ?? dict["userCapabilities"]) as? [String: Any] {
            session.userCapabilities = JamUserCapabilities.decode(from: rawCaps)
        }
        session.isJamPaused = SocialConnectJSON.bool(dict, ["is_jam_paused", "isJamPaused"]) ?? false
        session.isJamCapped = SocialConnectJSON.bool(dict, ["is_jam_capped", "isJamCapped"]) ?? false
        if let rawCfg = (dict["session_config"] ?? dict["sessionConfig"]) as? [String: Any] {
            session.sessionConfig = JamSessionConfig.decode(from: rawCfg)
        }
        session.requiresJamLens = SocialConnectJSON.bool(dict, ["requires_jam_lens", "requiresJamLens"]) ?? false
        return session
    }
}

public nonisolated struct JamSessionUpdate: Equatable, Sendable {
    public var session: JamSession?
    public var reason: JamSessionUpdateReason = .unknown("")
    public var updatedMembers: [JamSessionMember] = []

    /// Decodes a `socialconnect.SessionUpdate` protobuf payload.
    public static func parse(from data: Data) -> JamSessionUpdate {
        var update = JamSessionUpdate()
        for field in ProtobufReader.fields(in: data) {
            switch field.number {
            case 1: update.session = JamSession.parse(from: field.bytes)
            case 2: update.reason = JamSessionUpdateReason(rawNumber: Int(field.int64))
            case 3: update.updatedMembers.append(JamSessionMember.parse(from: field.bytes))
            default: break
            }
        }
        return update
    }

    /// Decodes a Dealer `social-connect/v2/session_update` JSON message leniently so unknown
    /// future enum values (e.g. `WIFI_BROADCAST_CHANGED`) never drop the update.
    public static func decodeJSON(from data: Data) -> JamSessionUpdate? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var update = JamSessionUpdate()
        if let rawSession = object["session"] as? [String: Any] {
            update.session = JamSession.decode(from: rawSession)
        }
        if let rawReason = object["reason"] {
            if let s = rawReason as? String {
                update.reason = JamSessionUpdateReason(wireName: s)
            } else if let n = rawReason as? NSNumber {
                update.reason = JamSessionUpdateReason(rawNumber: n.intValue)
            }
        }
        if let rawMembers = (object["updated_session_members"] ?? object["updatedSessionMembers"]) as? [[String: Any]] {
            update.updatedMembers = rawMembers.map(JamSessionMember.decode(from:))
        }
        return update
    }
}

/// Summary returned by `GET /social-connect/v2/sessions/info/<token>` before joining.
public nonisolated struct JamSessionPreview: Equatable, Sendable {
    public var joinToken: String
    public var sessionId: String
    public var ownerName: String
    public var ownerImageURL: String
    public var memberCount: Int
    public var members: [JamSessionMember]
    public var hostDeviceName: String?
    public var queueOnlyMode: Bool

    public static func decodeJSON(from data: Data, fallbackToken: String) -> JamSessionPreview? {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        // Spotify sometimes returns the session fields directly or wrapped under `session`.
        let root = (dict["session"] as? [String: Any]) ?? dict
        let session = JamSession.decode(from: root)
        let ownerName = SocialConnectJSON.string(root, ["session_owner_name", "sessionOwnerName", "host_name", "hostName"])
            ?? session.hostMember?.effectiveName
            ?? ""
        let ownerImage = [
            SocialConnectJSON.string(root, ["session_owner_image_url", "sessionOwnerImageUrl"]),
            session.hostMember?.largeImageURL,
            session.hostMember?.imageURL,
        ].compactMap(\.self).first(where: { !$0.isEmpty }) ?? ""
        let memberCount = Int(SocialConnectJSON.int64(root, ["member_count", "memberCount", "session_members_count"]) ?? Int64(session.members.count))
        let hostDevice = session.hostDeviceInfo?.deviceName.isEmpty == false ? session.hostDeviceInfo?.deviceName : nil
        let token = session.joinSessionToken.isEmpty ? fallbackToken : session.joinSessionToken
        return JamSessionPreview(
            joinToken: token,
            sessionId: session.sessionId,
            ownerName: ownerName,
            ownerImageURL: ownerImage,
            memberCount: max(memberCount, session.members.count),
            members: session.members,
            hostDeviceName: hostDevice,
            queueOnlyMode: session.queueOnlyMode,
        )
    }
}

private nonisolated enum SocialConnectJSON {
    static func string(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let val = dict[key] as? String {
                return val
            }
        }
        return nil
    }

    static func bool(_ dict: [String: Any], _ keys: [String]) -> Bool? {
        for key in keys {
            if let val = dict[key] as? Bool {
                return val
            }
            if let val = dict[key] as? NSNumber {
                return val.boolValue
            }
        }
        return nil
    }

    static func int64(_ dict: [String: Any], _ keys: [String]) -> Int64? {
        for key in keys {
            if let val = dict[key] as? NSNumber {
                return val.int64Value
            }
            if let str = dict[key] as? String, let parsed = Int64(str) {
                return parsed
            }
        }
        return nil
    }
}
