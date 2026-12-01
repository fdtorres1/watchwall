import Foundation
import WatchWallProtocol
import XCTest

final class ProtocolCodableTests: XCTestCase {
    private let cameraId = "cam-porch-solar"
    private let telemetryJSON = #"{"state":"live","active_profile":"p2p_hd","stream_id":7,"video_codec":"h265","audio_codec":"aac","width":1920,"height":1080,"fps":15.5,"bitrate_kbps":2048,"last_frame_age_ms":40,"viewer_count":2,"updated_at_ms":100}"#
    private let snapshotJSON = #"{"camera_id":"cam-porch-solar","captured_at_ms":100,"content_type":"image/jpeg","byte_len":1024,"width":640,"height":360,"etag":"example-etag"}"#
    private let eventJSON = #"{"id":"evt-1","camera_id":"cam-porch-solar","kind":"motion","occurred_at_ms":100,"duration_ms":30,"label":"Example motion","confidence":0.5,"thumbnail_url":"/example.jpg","recording_id":"rec-1","acknowledged":true}"#
    private let recordingJSON = #"{"recording_id":"rec-1","camera_id":"cam-porch-solar","start_time_ms":100,"end_time_ms":130,"duration_ms":30,"trigger_kind":"motion","thumbnail_url":"/example.jpg","size_bytes":4096,"storage_path":"example/rec-1"}"#
    private let sessionJSON = #"{"session_id":"sess-1","camera_id":"cam-porch-solar","recording_id":"rec-1","stream_id":7,"started_at_ms":100}"#
    private let batteryJSON = #"{"battery_percent":82,"charging_status":"solar_charging","solar_panel_connected":true,"solar_charging_mw":4800,"temperature_c":-2,"wifi_rssi_dbm":-60,"updated_at_ms":100}"#

    private var cameraJSON: String {
        #"{"id":"cam-porch-solar","name":"Porch","model":"Example model","power_mode":"battery_solar","capabilities":["p2p","sd_playback"],"preferred_profile":"p2p_hd","stream":\#(telemetryJSON),"battery_solar":\#(batteryJSON),"last_snapshot_at_ms":100,"idle_sleep_timeout_secs":30,"enabled":false}"#
    }

    func testCameraAndTelemetryWireShapes() throws {
        let telemetry = try assertWire(StreamTelemetry.self, telemetryJSON)
        XCTAssertEqual(telemetry.streamId, 7)
        XCTAssertEqual(telemetry.activeProfile, .p2pHd)
        XCTAssertEqual(telemetry.fps, 15.5)

        let battery = try assertWire(BatterySolarTelemetry.self, batteryJSON)
        XCTAssertEqual(battery.temperatureC, -2)
        XCTAssertEqual(battery.chargingStatus, .solarCharging)

        let camera = try assertWire(CameraInfo.self, cameraJSON)
        XCTAssertEqual(camera.id, cameraId)
        XCTAssertEqual(camera.stream, telemetry)
        XCTAssertEqual(camera.batterySolar, battery)
        XCTAssertTrue(camera.isBatterySolar)
        XCTAssertTrue(camera.hasCapability(.sdPlayback))
        XCTAssertFalse(camera.hasCapability(.rtsp))
        XCTAssertFalse(camera.enabled)
        try assertWire(SnapshotMetadata.self, snapshotJSON)
    }

    func testRestWireShapes() throws {
        let health = try assertWire(HealthResponse.self, #"{"status":"ok","version":"0.1.0","protocol_version":1}"#)
        XCTAssertEqual(health, .ok(version: "0.1.0"))
        try assertWire(CameraListResponse.self, #"{"cameras":[\#(cameraJSON)]}"#)
        try assertWire(SnapshotRefreshResponse.self, #"{"snapshot":\#(snapshotJSON)}"#)
        try assertWire(StreamStartRequest.self, #"{"camera_id":"cam-porch-solar","profile":"p2p_hd","idle_timeout_secs":30}"#)
        try assertWire(StreamStartRequest.self, #"{"camera_id":"cam-porch-solar"}"#)
        try assertWire(StreamStartResponse.self, #"{"camera_id":"cam-porch-solar","stream_id":7,"profile":"p2p","state":"connecting"}"#)
        try assertWire(StreamStopRequest.self, #"{"camera_id":"cam-porch-solar","stream_id":7}"#)
        try assertWire(StreamStopRequest.self, #"{"camera_id":"cam-porch-solar"}"#)
        try assertWire(StreamStopResponse.self, #"{"camera_id":"cam-porch-solar","stopped":false,"active_viewers":2}"#)
        try assertWire(PtzCommandRequest.self, #"{"camera_id":"cam-porch-solar","command":{"action":"preset","preset_id":"preset-1"}}"#)
        try assertWire(PtzCommandResponse.self, #"{"camera_id":"cam-porch-solar","accepted":true,"message":"Example result"}"#)
        try assertWire(EventRecord.self, eventJSON)
        try assertWire(EventQuery.self, #"{"camera_id":"cam-porch-solar","kind":"motion","since_ms":100,"until_ms":130,"limit":10,"cursor":"example-cursor"}"#)
        try assertWire(EventQuery.self, #"{}"#)
        try assertWire(EventListResponse.self, #"{"events":[\#(eventJSON)],"next_cursor":"example-cursor"}"#)
        try assertWire(SdRecording.self, recordingJSON)
        try assertWire(SdRecordingListRequest.self, #"{"camera_id":"cam-porch-solar","from_ms":100,"to_ms":130,"limit":10}"#)
        try assertWire(SdRecordingListResponse.self, #"{"camera_id":"cam-porch-solar","recordings":[\#(recordingJSON)]}"#)
        try assertWire(SdPlaybackStartRequest.self, #"{"camera_id":"cam-porch-solar","recording_id":"rec-1","start_offset_ms":10,"storage_path":"example/rec-1"}"#)
        try assertWire(SdPlaybackStopRequest.self, #"{"camera_id":"cam-porch-solar","session_id":"sess-1"}"#)
        try assertWire(SdPlaybackSession.self, sessionJSON)
        try assertWire(AuthStatusResponse.self, #"{"auth":{"state":"connecting"},"bridge_connected":true,"updated_at_ms":100}"#)
        try assertWire(AuthChallengeResponse.self, #"{"accepted":true,"auth":{"state":"authenticated"},"message":"Example result"}"#)
        let error = try assertWire(ApiError.self, #"{"code":"internal","message":"Example error","details":"Example details"}"#)
        XCTAssertEqual(error, ApiError(code: .internalError, message: "Example error").withDetails("Example details"))
    }

    func testPtzCommandTagsAndPayloads() throws {
        let cases: [(PtzCommand, String)] = [
            (.step(direction: .left, durationMs: 250, speed: 2),
             #"{"action":"step","direction":"left","duration_ms":250,"speed":2}"#),
            (.step(direction: .up), #"{"action":"step","direction":"up"}"#),
            (.stop, #"{"action":"stop"}"#),
            (.preset(presetId: "preset-1"), #"{"action":"preset","preset_id":"preset-1"}"#),
            (.sweep360, #"{"action":"sweep_360"}"#),
            (.calibrate, #"{"action":"calibrate"}"#)
        ]
        for (command, json) in cases {
            XCTAssertEqual(try assertWire(PtzCommand.self, json), command)
        }
    }

    func testAuthStateTagsAndPayloads() throws {
        let cases: [(AuthState, String)] = [
            (.unconfigured, #"{"state":"unconfigured"}"#),
            (.connecting, #"{"state":"connecting"}"#),
            (.authenticated(sessionExpiresAtMs: 200, authenticatedAtMs: 100),
             #"{"state":"authenticated","session_expires_at_ms":200,"authenticated_at_ms":100}"#),
            (.authenticated(), #"{"state":"authenticated"}"#),
            (.captchaRequired(challenge: CaptchaChallenge(
                challengeId: "ch-1", imageBase64: "AA==", mimeType: "image/png", expiresAtMs: 200
            )), #"{"state":"captcha_required","challenge":{"challenge_id":"ch-1","image_base64":"AA==","mime_type":"image/png","expires_at_ms":200}}"#),
            (.twoFactorRequired(challenge: TwoFactorChallenge(
                challengeId: "ch-2", method: .authenticatorApp, destinationHint: "u***@example.com"
            )), #"{"state":"two_factor_required","challenge":{"challenge_id":"ch-2","method":"authenticator_app","destination_hint":"u***@example.com"}}"#),
            (.failed(code: "example_failure", message: "Example failure", retryable: true),
             #"{"state":"failed","code":"example_failure","message":"Example failure","retryable":true}"#)
        ]
        for (state, json) in cases {
            XCTAssertEqual(try assertWire(AuthState.self, json), state)
        }
    }

    func testAuthChallengeSubmissionWireAndRedaction() throws {
        let captcha = try assertWire(
            AuthChallengeSubmission.self,
            #"{"kind":"captcha","challenge_id":"ch-1","answer":"example-secret-answer"}"#
        )
        let twoFactor = try assertWire(
            AuthChallengeSubmission.self,
            #"{"kind":"two_factor","challenge_id":"ch-2","code":"000000"}"#
        )
        XCTAssertEqual(captcha, .captcha(challengeId: "ch-1", answer: "example-secret-answer"))
        XCTAssertEqual(twoFactor, .twoFactor(challengeId: "ch-2", code: "000000"))
        for (submission, secret) in [(captcha, "example-secret-answer"), (twoFactor, "000000")] {
            let envelope = WsClientEnvelope(message: .submitAuthChallenge(submission: submission))
            for description in [
                String(describing: submission),
                String(reflecting: submission),
                String(describing: envelope),
                String(reflecting: envelope)
            ] {
                XCTAssertTrue(description.contains("<redacted>"))
                XCTAssertFalse(description.contains(secret))
            }
        }
    }

    func testAllClientMessageWireShapes() throws {
        let messages = [
            #"{"type":"ping","timestamp_ms":100}"#,
            #"{"type":"subscribe_stream","camera_id":"cam-porch-solar","profile":"p2p_hd","idle_timeout_secs":30}"#,
            #"{"type":"unsubscribe_stream","camera_id":"cam-porch-solar","stream_id":7}"#,
            #"{"type":"subscribe_events","camera_ids":["cam-porch-solar"]}"#,
            #"{"type":"unsubscribe_events"}"#,
            #"{"type":"ptz_command","camera_id":"cam-porch-solar","command":{"action":"sweep_360"}}"#,
            #"{"type":"start_sd_playback","request":{"camera_id":"cam-porch-solar","recording_id":"rec-1"}}"#,
            #"{"type":"stop_sd_playback","request":{"camera_id":"cam-porch-solar","session_id":"sess-1"}}"#,
            #"{"type":"submit_auth_challenge","submission":{"kind":"two_factor","challenge_id":"ch-2","code":"000000"}}"#
        ]
        for message in messages {
            let value = try assertWire(WsClientMessage.self, message)
            let envelope = try assertWire(
                WsClientEnvelope.self, #"{"protocol_version":1,"request_id":"req-1","message":\#(message)}"#
            )
            XCTAssertEqual(envelope, WsClientEnvelope(requestId: "req-1", message: value))
        }
        try assertWire(WsClientMessage.self, #"{"type":"subscribe_stream","camera_id":"cam-porch-solar"}"#)
        try assertWire(WsClientMessage.self, #"{"type":"unsubscribe_stream","camera_id":"cam-porch-solar"}"#)
    }

    func testAllServerMessageWireShapes() throws {
        let messages = [
            #"{"type":"hello","hub_version":"0.1.0","protocol_version":1,"cameras":[\#(cameraJSON)],"auth":{"state":"unconfigured"}}"#,
            #"{"type":"pong","timestamp_ms":100,"server_time_ms":200}"#,
            #"{"type":"stream_subscribed","camera_id":"cam-porch-solar","stream_id":7,"profile":"p2p","state":"live"}"#,
            #"{"type":"stream_unsubscribed","camera_id":"cam-porch-solar","stream_id":7}"#,
            #"{"type":"camera_updated","camera":\#(cameraJSON)}"#,
            #"{"type":"stream_telemetry_updated","camera_id":"cam-porch-solar","telemetry":\#(telemetryJSON)}"#,
            #"{"type":"snapshot_updated","snapshot":\#(snapshotJSON)}"#,
            #"{"type":"event_received","event":\#(eventJSON)}"#,
            #"{"type":"ptz_result","result":{"camera_id":"cam-porch-solar","accepted":false}}"#,
            #"{"type":"sd_playback_started","session":\#(sessionJSON)}"#,
            #"{"type":"sd_playback_stopped","camera_id":"cam-porch-solar","session_id":"sess-1","stream_id":7}"#,
            #"{"type":"auth_state_changed","auth":{"state":"connecting"},"bridge_connected":true,"updated_at_ms":100}"#,
            #"{"type":"error","error":{"code":"camera_offline","message":"Example error"}}"#
        ]
        for message in messages {
            let value = try assertWire(WsServerMessage.self, message)
            let envelope = try assertWire(WsServerEnvelope.self, #"{"protocol_version":1,"message":\#(message)}"#)
            XCTAssertEqual(envelope, WsServerEnvelope(message: value))
        }
    }

    func testDefaultValuesAndUnknownObjectFields() throws {
        let camera = try decode(CameraInfo.self, """
            {"id":"cam-living-room","name":"Living Room","power_mode":"wired","preferred_profile":"rtsp",
             "stream":{"state":"idle","future_metric":42},"future_value":{"value":42}}
            """)
        XCTAssertEqual(camera.capabilities, [])
        XCTAssertTrue(camera.enabled)
        XCTAssertEqual(camera.stream.viewerCount, 0)
        XCTAssertNil(camera.stream.streamId)
        XCTAssertEqual(try decode(CameraListResponse.self, #"{}"#).cameras, [])
        XCTAssertEqual(try decode(EventListResponse.self, #"{}"#).events, [])
        XCTAssertEqual(try decode(SdRecordingListResponse.self, #"{"camera_id":"cam-porch-solar"}"#).recordings, [])

        let event = try decode(
            EventRecord.self,
            #"{"id":"evt-1","camera_id":"cam-porch-solar","kind":"motion","occurred_at_ms":100}"#
        )
        XCTAssertFalse(event.acknowledged)
        XCTAssertFalse(try decode(PtzCommandResponse.self, #"{"camera_id":"cam-porch-solar"}"#).accepted)
        XCTAssertFalse(try decode(AuthChallengeResponse.self, #"{"auth":{"state":"unconfigured"}}"#).accepted)
        XCTAssertFalse(try decode(AuthStatusResponse.self, #"{"auth":{"state":"connecting"},"updated_at_ms":100}"#).bridgeConnected)
        XCTAssertEqual(
            try decode(AuthState.self, #"{"state":"failed","code":"example_failure","message":"Example"}"#),
            .failed(code: "example_failure", message: "Example", retryable: false)
        )

        let client = try decode(
            WsClientEnvelope.self,
            #"{"message":{"type":"subscribe_events","future_message_field":true},"future_envelope_field":{"value":42}}"#
        )
        XCTAssertEqual(client.protocolVersion, WatchWallProtocol.version)
        XCTAssertNil(client.requestId)
        XCTAssertEqual(client.message, .subscribeEvents(cameraIds: []))

        let server = try decode(
            WsServerEnvelope.self,
            #"{"message":{"type":"auth_state_changed","auth":{"state":"connecting"},"updated_at_ms":100}}"#
        )
        XCTAssertEqual(server.protocolVersion, WatchWallProtocol.version)
        XCTAssertEqual(server.message, .authStateChanged(auth: .connecting, bridgeConnected: false, updatedAtMs: 100))
        XCTAssertEqual(
            try decode(WsServerMessage.self, #"{"type":"hello","hub_version":"0.1.0","protocol_version":1,"auth":{"state":"unconfigured"}}"#),
            .hello(hubVersion: "0.1.0", protocolVersion: 1, cameras: [], auth: .unconfigured)
        )
    }

    func testExplicitNullForDefaultedModelFieldsThrows() {
        assertNullRejected(StreamTelemetry.self, "viewer_count", #"{"state":"idle","viewer_count":null}"#)
        assertNullRejected(CameraInfo.self, "capabilities", """
            {"id":"cam-living-room","name":"Living Room","power_mode":"wired","preferred_profile":"rtsp",
             "stream":{"state":"idle"},"capabilities":null}
            """)
        assertNullRejected(CameraInfo.self, "enabled", """
            {"id":"cam-living-room","name":"Living Room","power_mode":"wired","preferred_profile":"rtsp",
             "stream":{"state":"idle"},"enabled":null}
            """)
        assertNullRejected(PtzCommandResponse.self, "accepted", #"{"camera_id":"cam-porch-solar","accepted":null}"#)
        assertNullRejected(EventRecord.self, "acknowledged", """
            {"id":"evt-1","camera_id":"cam-porch-solar","kind":"motion","occurred_at_ms":100,"acknowledged":null}
            """)
        assertNullRejected(EventListResponse.self, "events", #"{"events":null}"#)
        assertNullRejected(
            SdRecordingListResponse.self, "recordings", #"{"camera_id":"cam-porch-solar","recordings":null}"#
        )
        assertNullRejected(AuthState.self, "retryable", """
            {"state":"failed","code":"example_failure","message":"Example","retryable":null}
            """)
        assertNullRejected(AuthStatusResponse.self, "bridge_connected", """
            {"auth":{"state":"connecting"},"updated_at_ms":100,"bridge_connected":null}
            """)
        assertNullRejected(AuthChallengeResponse.self, "accepted", #"{"auth":{"state":"unconfigured"},"accepted":null}"#)
    }

    func testExplicitNullForDefaultedApiMessageFieldsThrows() {
        assertNullRejected(CameraListResponse.self, "cameras", #"{"cameras":null}"#)
        assertNullRejected(WsClientEnvelope.self, "protocol_version", """
            {"protocol_version":null,"message":{"type":"subscribe_events"}}
            """)
        assertNullRejected(WsServerEnvelope.self, "protocol_version", """
            {"protocol_version":null,"message":{"type":"auth_state_changed","auth":{"state":"connecting"},"updated_at_ms":100}}
            """)
        assertNullRejected(WsClientMessage.self, "camera_ids", #"{"type":"subscribe_events","camera_ids":null}"#)
        assertNullRejected(WsServerMessage.self, "cameras", """
            {"type":"hello","hub_version":"0.1.0","protocol_version":1,"auth":{"state":"unconfigured"},"cameras":null}
            """)
        assertNullRejected(WsServerMessage.self, "bridge_connected", """
            {"type":"auth_state_changed","auth":{"state":"connecting"},"updated_at_ms":100,"bridge_connected":null}
            """)
    }

    func testOptionalNullDecodesAndIsOmittedOnEncode() throws {
        let request = try decode(StreamStartRequest.self, #"{"camera_id":"cam-porch-solar","profile":null,"idle_timeout_secs":null}"#)
        XCTAssertEqual(request, StreamStartRequest(cameraId: cameraId))
        XCTAssertEqual(try encode(request), Data(#"{"camera_id":"cam-porch-solar"}"#.utf8))

        let telemetry = try decode(StreamTelemetry.self, #"{"state":"idle","stream_id":null}"#)
        XCTAssertNil(telemetry.streamId)
        XCTAssertEqual(telemetry.viewerCount, 0)

        let envelope = try decode(WsClientEnvelope.self, #"{"request_id":null,"message":{"type":"subscribe_events"}}"#)
        XCTAssertNil(envelope.requestId)
        XCTAssertEqual(envelope.protocolVersion, WatchWallProtocol.version)
        XCTAssertEqual(envelope.message, .subscribeEvents(cameraIds: []))
    }

    func testUnknownEnumsAndTags() throws {
        let unknown = #""future_value""#
        XCTAssertEqual(try decode(EventKind.self, unknown), .unknown)
        XCTAssertEqual(try decode(ChargingStatus.self, unknown), .unknown)
        XCTAssertEqual(try decode(TwoFactorMethod.self, unknown), .unknown)
        XCTAssertEqual(try decode(ApiErrorCode.self, unknown), .unknown)
        try assertWire(EventKind.self, #""unknown""#)
        try assertWire(ChargingStatus.self, #""unknown""#)
        try assertWire(TwoFactorMethod.self, #""unknown""#)
        try assertWire(ApiErrorCode.self, #""unknown""#)

        XCTAssertThrowsError(try decode(PowerMode.self, unknown))
        XCTAssertThrowsError(try decode(CameraCapability.self, unknown))
        XCTAssertThrowsError(try decode(StreamProfile.self, unknown))
        XCTAssertThrowsError(try decode(StreamState.self, unknown))
        XCTAssertThrowsError(try decode(PtzDirection.self, unknown))
        XCTAssertThrowsError(try decode(MediaCodec.self, unknown))
        XCTAssertThrowsError(try decode(WsClientMessage.self, #"{"type":"future_value"}"#))
        XCTAssertThrowsError(try decode(WsServerMessage.self, #"{"type":"future_value"}"#))
        XCTAssertThrowsError(try decode(PtzCommand.self, #"{"action":"future_value"}"#))
        XCTAssertThrowsError(try decode(AuthState.self, #"{"state":"future_value"}"#))
        XCTAssertThrowsError(try decode(AuthChallengeSubmission.self, #"{"kind":"future_value"}"#))
    }

    func testStandardJSONCoderAndUnsignedIntegerBoundary() throws {
        let message = WsClientMessage.ping(timestampMs: .max)
        let wire = try JSONEncoder().encode(message)
        XCTAssertEqual(try JSONDecoder().decode(WsClientMessage.self, from: wire), message)
        XCTAssertEqual(
            try decode(WsClientMessage.self, #"{"type":"ping","timestamp_ms":18446744073709551615}"#),
            message
        )
        XCTAssertThrowsError(try decode(WsClientMessage.self, #"{"type":"ping","timestamp_ms":-1}"#))
    }

    private func assertNullRejected<T: Decodable>(
        _ type: T.Type,
        _ field: String,
        _ json: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try decode(type, json), "\(type).\(field) accepted null", file: file, line: line) { error in
            let context: DecodingError.Context
            switch error {
            case DecodingError.valueNotFound(_, let ctx), DecodingError.typeMismatch(_, let ctx):
                context = ctx
            default:
                XCTFail("Expected valueNotFound or typeMismatch for \(type).\(field), got \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(context.codingPath.last?.stringValue, field, file: file, line: line)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try WatchWallJSON.makeDecoder().decode(type, from: Data(json.utf8))
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = WatchWallJSON.makeEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    @discardableResult
    private func assertWire<T: Codable & Equatable>(
        _ type: T.Type, _ json: String, file: StaticString = #filePath, line: UInt = #line
    ) throws -> T {
        let value = try decode(type, json)
        let wire = try encode(value)
        let expected = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        let actual = try JSONSerialization.jsonObject(with: wire, options: [.fragmentsAllowed])
        XCTAssertEqual(actual as? NSObject, expected as? NSObject, file: file, line: line)
        XCTAssertEqual(
            try WatchWallJSON.makeDecoder().decode(type, from: wire), value, file: file, line: line
        )
        return value
    }
}
