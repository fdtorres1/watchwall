use serde::{de::DeserializeOwned, Serialize};
use serde_json::{json, Value};
use watchwall_protocol::*;

fn golden<T: DeserializeOwned + Serialize>(raw: &str) -> T {
    let value: T = serde_json::from_str(raw).unwrap();
    assert_eq!(
        serde_json::to_value(&value).unwrap(),
        serde_json::from_str::<Value>(raw).unwrap()
    );
    value
}

#[test]
fn camera_and_ptz_json_contracts() {
    let wired: CameraInfo = golden(
        r#"{"id":"cam-living-room","name":"Living room","power_mode":"wired","capabilities":["rtsp","p2p"],"preferred_profile":"p2p","stream":{"state":"live","active_profile":"p2p_hd","viewer_count":1},"enabled":true}"#,
    );
    assert_eq!(wired.capabilities[1], CameraCapability::P2P);
    let solar: CameraInfo = golden(
        r#"{"id":"cam-porch-solar","name":"Porch","power_mode":"battery_solar","capabilities":["p2p"],"preferred_profile":"p2p_hd","stream":{"state":"idle","viewer_count":0},"battery_solar":{"battery_percent":80,"charging_status":"solar_charging","solar_panel_connected":true},"enabled":true}"#,
    );
    assert_eq!(solar.power_mode, PowerMode::BatterySolar);
    assert_eq!(solar.preferred_profile, StreamProfile::P2PHd);
    assert_eq!(serde_json::to_value(StreamProfile::P2P).unwrap(), "p2p");
    for raw in [
        r#"{"action":"step","direction":"left","duration_ms":250,"speed":2}"#,
        r#"{"action":"stop"}"#,
        r#"{"action":"preset","preset_id":"preset-1"}"#,
        r#"{"action":"sweep_360"}"#,
        r#"{"action":"calibrate"}"#,
    ] {
        let _: PtzCommand = golden(raw);
    }
}

#[test]
fn envelope_and_auth_json_contracts() {
    let _: WsClientEnvelope = golden(
        r#"{"protocol_version":1,"request_id":"req-1","message":{"type":"subscribe_stream","camera_id":"cam-living-room","profile":"p2p_hd"}}"#,
    );
    let _: WsServerEnvelope = golden(
        r#"{"protocol_version":1,"message":{"type":"hello","hub_version":"0.1.0","protocol_version":1,"cameras":[],"auth":{"state":"unconfigured"}}}"#,
    );
    let _: HubToBridgeEnvelope = golden(
        r#"{"protocol_version":1,"request_id":"req-2","message":{"type":"start_p2p_stream","camera_id":"cam-porch-solar","stream_id":7,"profile":"p2p"}}"#,
    );
    let _: BridgeToHubEnvelope = golden(
        r#"{"protocol_version":1,"message":{"type":"snapshot_captured","metadata":{"camera_id":"cam-living-room","captured_at_ms":123,"content_type":"image/jpeg","byte_len":3},"image_base64":"AQID"}}"#,
    );
    for raw in [
        r#"{"state":"unconfigured"}"#,
        r#"{"state":"connecting"}"#,
        r#"{"state":"authenticated","authenticated_at_ms":123}"#,
        r#"{"state":"captcha_required","challenge":{"challenge_id":"challenge-1","image_base64":"AQID","mime_type":"image/png"}}"#,
        r#"{"state":"two_factor_required","challenge":{"challenge_id":"challenge-2","method":"email","destination_hint":"u***@example.com"}}"#,
        r#"{"state":"failed","code":"failure","message":"Failed","retryable":false}"#,
    ] {
        let _: AuthState = golden(raw);
    }
    for raw in [
        r#"{"kind":"captcha","challenge_id":"challenge-1","answer":"synthetic"}"#,
        r#"{"kind":"two_factor","challenge_id":"challenge-2","code":"000000"}"#,
    ] {
        let _: AuthChallengeSubmission = golden(raw);
    }
    let _: AuthStatusResponse =
        golden(r#"{"auth":{"state":"unconfigured"},"bridge_connected":false,"updated_at_ms":123}"#);
    let _: AuthChallengeResponse =
        golden(r#"{"accepted":true,"auth":{"state":"connecting"},"message":"Accepted"}"#);
}

#[test]
fn additive_fields_and_defaults_are_compatible() {
    let camera: CameraInfo = serde_json::from_value(json!({"id":"cam-living-room","name":"Living room","power_mode":"wired","preferred_profile":"rtsp","stream":{"state":"idle","future":1},"future":true})).unwrap();
    assert!(camera.enabled);
    assert!(camera.capabilities.is_empty());
    assert!(camera.battery_solar.is_none());
    assert_eq!(camera.stream.viewer_count, 0);
    assert!(camera.stream.active_profile.is_none());
    let battery: BatterySolarTelemetry = serde_json::from_str(r#"{"future":1}"#).unwrap();
    assert!(battery.battery_percent.is_none());
    let event: EventRecord = serde_json::from_str(r#"{"id":"event-1","camera_id":"cam-living-room","kind":"motion","occurred_at_ms":1,"future":true}"#).unwrap();
    assert!(!event.acknowledged);
    assert!(event.duration_ms.is_none());
    let recording: SdRecording = serde_json::from_str(r#"{"recording_id":"recording-1","camera_id":"cam-living-room","start_time_ms":1,"end_time_ms":2,"duration_ms":1,"future":true}"#).unwrap();
    assert!(recording.storage_path.is_none());
    let status: AuthStatusResponse = serde_json::from_str(
        r#"{"auth":{"state":"unconfigured"},"updated_at_ms":1,"future":true}"#,
    )
    .unwrap();
    assert!(!status.bridge_connected);
    let client: WsClientEnvelope =
        serde_json::from_str(r#"{"message":{"type":"ping","timestamp_ms":1},"future":true}"#)
            .unwrap();
    let server: WsServerEnvelope = serde_json::from_str(
        r#"{"message":{"type":"pong","timestamp_ms":1,"server_time_ms":2},"future":true}"#,
    )
    .unwrap();
    let hub: HubToBridgeEnvelope =
        serde_json::from_str(r#"{"message":{"type":"list_cameras"},"future":true}"#).unwrap();
    let bridge: BridgeToHubEnvelope = serde_json::from_str(
        r#"{"message":{"type":"pong","timestamp_ms":1,"bridge_time_ms":2},"future":true}"#,
    )
    .unwrap();
    assert_eq!(
        [
            client.protocol_version,
            server.protocol_version,
            hub.protocol_version,
            bridge.protocol_version
        ],
        [PROTOCOL_VERSION; 4]
    );
    assert!(
        client.request_id.is_none()
            && server.request_id.is_none()
            && hub.request_id.is_none()
            && bridge.request_id.is_none()
    );
    assert_eq!(PROTOCOL_VERSION, 1);
}

#[test]
fn future_enum_values_map_to_unknown() {
    assert_eq!(
        serde_json::from_str::<EventKind>(r#""future""#).unwrap(),
        EventKind::Unknown
    );
    assert_eq!(
        serde_json::from_str::<ChargingStatus>(r#""future""#).unwrap(),
        ChargingStatus::Unknown
    );
    assert_eq!(
        serde_json::from_str::<TwoFactorMethod>(r#""future""#).unwrap(),
        TwoFactorMethod::Unknown
    );
    assert_eq!(
        serde_json::from_str::<ApiErrorCode>(r#""future""#).unwrap(),
        ApiErrorCode::Unknown
    );
    assert_eq!(
        serde_json::from_str::<BridgeErrorCode>(r#""future""#).unwrap(),
        BridgeErrorCode::Unknown
    );
}

#[test]
fn binary_golden_vectors() {
    let cases: &[(u8, u16, &[u8])] = &[
        (1, 2, &[0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xce]),
        (1, 1, &[0, 0, 0, 1, 0x65, 0x88]),
        (
            2,
            2,
            &[
                0, 0, 0, 1, 0x40, 1, 0, 0, 0, 1, 0x42, 1, 0, 0, 0, 1, 0x44, 1,
            ],
        ),
        (3, 0, &[0xff, 0xf1, 0x50, 0x80, 0, 0xff, 0xfc]),
        (1, 4, &[]),
    ];
    for &(codec, flags, payload) in cases {
        let mut bytes = vec![
            0x57,
            0x57,
            1,
            codec,
            0,
            flags as u8,
            0,
            0,
            1,
            2,
            3,
            4,
            0,
            0,
            0,
            payload.len() as u8,
            1,
            2,
            3,
            4,
            5,
            6,
            7,
            8,
        ];
        bytes.extend_from_slice(payload);
        let frame = MediaFrameRef::decode(&bytes).unwrap();
        assert_eq!(&bytes[0..2], b"WW");
        assert_eq!(bytes[2], 1);
        assert_eq!(bytes[3], codec);
        assert_eq!(&bytes[4..6], &flags.to_be_bytes());
        assert_eq!(&bytes[6..8], &[0, 0]);
        assert_eq!(&bytes[8..12], &0x01020304_u32.to_be_bytes());
        assert_eq!(&bytes[12..16], &(payload.len() as u32).to_be_bytes());
        assert_eq!(&bytes[16..24], &0x0102030405060708_u64.to_be_bytes());
        assert_eq!(&bytes[24..], payload);
        assert_eq!(frame.payload, payload);
        assert_eq!(frame.encode().unwrap(), bytes);
        assert_eq!(MediaFrame::decode(&bytes).unwrap().encode().unwrap(), bytes);
    }
}

fn reject(bytes: &[u8], expected: FrameError) {
    assert_eq!(
        std::panic::catch_unwind(|| MediaFrameRef::decode(bytes).unwrap_err()).unwrap(),
        expected
    );
    assert_eq!(
        std::panic::catch_unwind(|| MediaFrame::decode(bytes).unwrap_err()).unwrap(),
        expected
    );
}

#[test]
fn malformed_binary_frames_never_panic() {
    let base = [
        0x57, 0x57, 1, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
    ];
    for len in 0..24 {
        reject(
            &base[..len],
            FrameError::TruncatedHeader {
                actual: len,
                expected: 24,
            },
        );
    }
    let mut b = base;
    b[0] = 0;
    reject(&b, FrameError::InvalidMagic([0, 0x57]));
    for version in [0, 2, 255] {
        let mut b = base;
        b[2] = version;
        reject(&b, FrameError::UnsupportedVersion(version));
    }
    for codec in [0, 4, 255] {
        let mut b = base;
        b[3] = codec;
        reject(&b, FrameError::UnknownCodec(codec));
    }
    for flags in [0x10_u16, 0xffff] {
        let mut b = base;
        b[4..6].copy_from_slice(&flags.to_be_bytes());
        reject(&b, FrameError::UnknownFlags(flags));
    }
    let mut b = base;
    b[6..8].copy_from_slice(&1_u16.to_be_bytes());
    reject(&b, FrameError::NonZeroReserved(1));
    for len in [MAX_FRAME_PAYLOAD_BYTES + 1, u32::MAX] {
        let mut b = base;
        b[12..16].copy_from_slice(&len.to_be_bytes());
        reject(
            &b,
            FrameError::PayloadTooLarge {
                len,
                max: MAX_FRAME_PAYLOAD_BYTES,
            },
        );
    }
    let mut b = base;
    b[15] = 1;
    reject(
        &b,
        FrameError::TruncatedPayload {
            expected: 1,
            actual: 0,
        },
    );
    let mut b = base.to_vec();
    b.push(0);
    reject(
        &b,
        FrameError::TrailingBytes {
            expected: 24,
            actual: 25,
        },
    );
    let mut frame = MediaFrame::decode(&base).unwrap();
    frame.header.payload_len = 1;
    assert_eq!(
        frame.encode().unwrap_err(),
        FrameError::PayloadLengthMismatch {
            header_len: 1,
            actual_len: 0
        }
    );
    assert_eq!(
        frame.as_ref().encode().unwrap_err(),
        FrameError::PayloadLengthMismatch {
            header_len: 1,
            actual_len: 0
        }
    );
}
