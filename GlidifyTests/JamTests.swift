//
//  JamTests.swift
//  GlidifyTests
//
//  Unit tests for Spotify Jam / Social Connect models, link parsing, and API client.
//  All fixtures are anonymized (no real tokens, user IDs, or session IDs).
//

import Foundation
import Testing
@testable import Glidify

struct JamTests {
    @Test func decodeV3CurrentSessionJSON() {
        let json = """
        {
          "timestamp": "1700000000123",
          "session_id": "00000000000000000000000000000001",
          "join_session_token": "AbCdEfGhIjKlMnOpQrStUv",
          "join_session_url": "hm://social-connect/v2/sessions/join/AbCdEfGhIjKlMnOpQrStUv",
          "join_session_uri": "spotify:socialsession:AbCdEfGhIjKlMnOpQrStUv",
          "session_owner_id": "owner_id_placeholder_00000000001",
          "session_members": [
            {
              "joined_timestamp": "1700000000000",
              "id": "owner_id_placeholder_00000000001",
              "username": "example_user_name_0000000001",
              "display_name": "Alex",
              "image_url": "https://example.invalid/avatar.jpg",
              "large_image_url": "https://example.invalid/avatar_lg.jpg",
              "is_listening": true,
              "is_controlling": true,
              "playbackControl": "LISTEN_AND_CONTROL",
              "is_current_user": true,
              "listen_mode": false,
              "is_anonymous": false
            }
          ],
          "is_session_owner": true,
          "is_listening": true,
          "is_controlling": true,
          "initialSessionType": "IN_PERSON",
          "hostActiveDeviceId": "device_id_placeholder_000000000000000001",
          "maxMemberCount": 32,
          "participantVolumeControl": "UNAVAILABLE",
          "active": true,
          "queue_only_mode": false,
          "wifi_broadcast": false,
          "host_device_info": {
            "device_id": "device_id_placeholder_000000000000000001",
            "output_device_info": {
              "output_device_type": "LINE_OUT",
              "device_name": "Test Speaker"
            },
            "device_name": "Test Mac",
            "device_type": "COMPUTER",
            "is_group": false
          },
          "broadcast_mode": false,
          "redirectCommands": false,
          "is_paused": false,
          "user_capabilities": {
            "invite": true,
            "remove_participants": true,
            "manage_participant_settings": true,
            "ask_to_upgrade": false
          },
          "is_jam_paused": false,
          "is_jam_capped": false,
          "session_config": {
            "receive_degraded_ads_experience": false
          },
          "requires_jam_lens": true
        }
        """

        let session = JamSession.decodeJSON(from: Data(json.utf8))
        #expect(session != nil)
        #expect(session?.timestamp == 1_700_000_000_123)
        #expect(session?.sessionId == "00000000000000000000000000000001")
        #expect(session?.joinSessionToken == "AbCdEfGhIjKlMnOpQrStUv")
        #expect(session?.shareURLString == "https://open.spotify.com/socialsession/AbCdEfGhIjKlMnOpQrStUv")
        #expect(session?.initialSessionType == .inPerson)
        #expect(session?.maxMemberCount == 32)
        #expect(session?.participantVolumeControl == .unavailable)
        #expect(session?.hostDeviceInfo?.deviceName == "Test Mac")
        #expect(session?.hostDeviceInfo?.outputDeviceInfo?.outputDeviceType == "LINE_OUT")
        #expect(session?.userCapabilities.invite == true)
        #expect(session?.requiresJamLens == true)
        #expect(session?.members.count == 1)
        #expect(session?.members.first?.displayName == "Alex")
        #expect(session?.members.first?.playbackControl == .listenAndControl)
        #expect(session?.members.first?.isCurrentUser == true)
    }

    @Test func decodeSessionUpdateWithUnknownFutureReason() {
        let json = """
        {
          "reason": "SOME_FUTURE_REASON_2027",
          "session": {
            "session_id": "sid_123456",
            "timestamp": 42,
            "active": true
          }
        }
        """
        let update = JamSessionUpdate.decodeJSON(from: Data(json.utf8))
        #expect(update?.reason == .unknown("SOME_FUTURE_REASON_2027"))
        #expect(update?.reason.endsLocalMembership == false)
        #expect(update?.session?.sessionId == "sid_123456")
        #expect(update?.session?.timestamp == 42)
    }

    @Test func parseSupportedJamLinks() {
        #expect(JamLinkParser.parse("https://open.spotify.com/socialsession/AbCdEfGh12345678?si=xyz") == .token("AbCdEfGh12345678"))
        #expect(JamLinkParser.parse("spotify:socialsession:AbCdEfGh12345678") == .token("AbCdEfGh12345678"))
        #expect(JamLinkParser.parse("glidify://jam/join?token=AbCdEfGh12345678") == .token("AbCdEfGh12345678"))
        #expect(JamLinkParser.parse("glidify://jam/join?url=https%3A%2F%2Fopen.spotify.com%2Fsocialsession%2FAbCdEfGh12345678") == .token("AbCdEfGh12345678"))
        #expect(JamLinkParser.parse("AbCdEfGh12345678") == .token("AbCdEfGh12345678"))
        #expect(JamLinkParser.parseLinkOnly("Radiohead") == nil)
        #expect(JamLinkParser.parseLinkOnly("https://open.spotify.com/socialsession/AbCdEfGh12345678") == .token("AbCdEfGh12345678"))
        if case .shortURL = JamLinkParser.parseLinkOnly("https://spotify.link/abc123") {
            // ok
        } else {
            Issue.record("Expected shortURL for spotify.link")
        }
    }

    @Test func socialConnectAPICurrentSessionHandles204And404() async throws {
        for status in [204, 404] {
            let creds = SpotifyCredentials(
                accessToken: { "fake-bearer" },
                clientToken: { "fake-client" },
                invalidateClientToken: { _ in },
                transport: { req in
                    let resp = HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                pause: { _ in },
            )
            let api = SocialConnectAPI(credentials: creds)
            let session = try await api.currentSession(localDeviceId: "dev123")
            #expect(session == nil)
        }
    }
}
