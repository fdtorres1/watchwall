use std::time::Instant;

use retina::{codec::VideoParameters, Timestamp};
use thiserror::Error;
use watchwall_protocol::MediaCodec;

/// A failure to convert RTSP codec metadata or a media access unit.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum RtspCodecError {
    /// Invalid or empty AVC decoder configuration record.
    #[error("malformed avcC parameter sets")]
    MalformedAvcc,
    /// Invalid or empty HEVC decoder configuration record.
    #[error("malformed hvcC parameter sets")]
    MalformedHvcc,
    /// The codec cannot be used for the requested conversion.
    #[error("unsupported codec: {0}")]
    UnsupportedCodec(&'static str),
    /// A length-prefixed NAL was empty, truncated, or had an incomplete header.
    #[error("malformed length-prefixed video access unit")]
    MalformedAccessUnit,
    /// Raw AAC access unit cannot be wrapped in an ADTS frame.
    #[error("AAC access unit cannot be framed as ADTS")]
    UnframeableAac,
}

fn append_nal(output: &mut Vec<u8>, nal: &[u8]) {
    output.extend_from_slice(&[0, 0, 0, 1]);
    output.extend_from_slice(nal);
}

fn read_u16(data: &mut &[u8]) -> Option<u16> {
    let [high, low, remaining @ ..] = *data else {
        return None;
    };
    *data = remaining;
    Some(u16::from_be_bytes([*high, *low]))
}

fn read_nal<'a>(data: &mut &'a [u8], len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        return None;
    }
    let (nal, remaining) = data.split_at_checked(len)?;
    *data = remaining;
    Some(nal)
}

fn read_config_nal<'a>(data: &mut &'a [u8]) -> Option<&'a [u8]> {
    let len = usize::from(read_u16(data)?);
    read_nal(data, len)
}

/// Extracts Annex-B SPS and PPS NALs from an AVC decoder configuration record.
pub fn h264_param_sets_from_avcc(extra_data: &[u8]) -> Result<Vec<u8>, RtspCodecError> {
    let malformed = RtspCodecError::MalformedAvcc;
    let [_, _, _, _, _, sps_count, data @ ..] = extra_data else {
        return Err(malformed);
    };
    let mut data = data;
    let mut output = Vec::new();
    for _ in 0..(*sps_count & 0x1f) {
        append_nal(
            &mut output,
            read_config_nal(&mut data).ok_or(malformed.clone())?,
        );
    }
    let (&pps_count, mut data) = data.split_first().ok_or(malformed.clone())?;
    for _ in 0..pps_count {
        append_nal(
            &mut output,
            read_config_nal(&mut data).ok_or(malformed.clone())?,
        );
    }
    if output.is_empty() {
        return Err(malformed);
    }
    Ok(output)
}

/// Extracts Annex-B VPS, SPS, and PPS NALs in that order from an HEVC configuration record.
pub fn h265_param_sets_from_hvcc(extra_data: &[u8]) -> Result<Vec<u8>, RtspCodecError> {
    let malformed = RtspCodecError::MalformedHvcc;
    let (array_count, mut data) = extra_data
        .get(22..)
        .and_then(<[u8]>::split_first)
        .ok_or(malformed.clone())?;
    let mut sets = [Vec::new(), Vec::new(), Vec::new()];
    for _ in 0..*array_count {
        let (&array_type, rest) = data.split_first().ok_or(malformed.clone())?;
        data = rest;
        let nal_type = array_type & 0x3f;
        let count = read_u16(&mut data).ok_or(malformed.clone())?;
        for _ in 0..count {
            let nal = read_config_nal(&mut data).ok_or(malformed.clone())?;
            if (32..=34).contains(&nal_type) {
                append_nal(&mut sets[usize::from(nal_type - 32)], nal);
            }
        }
    }
    let output = sets.concat();
    if output.is_empty() {
        return Err(malformed);
    }
    Ok(output)
}

/// Converts Retina video configuration metadata to Annex-B parameter sets.
pub fn video_param_sets_from_retina(
    codec: MediaCodec,
    params: &VideoParameters,
) -> Result<Vec<u8>, RtspCodecError> {
    match codec {
        MediaCodec::H264 => h264_param_sets_from_avcc(params.extra_data()),
        MediaCodec::H265 => h265_param_sets_from_hvcc(params.extra_data()),
        MediaCodec::Aac => Err(RtspCodecError::UnsupportedCodec("aac is not a video codec")),
    }
}

/// An Annex-B access unit with decoder parameter sets separated from frame data.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConvertedVideoAccessUnit {
    /// Annex-B media NALs, in the order received.
    pub annex_b_payload: Vec<u8>,
    /// Annex-B parameter sets carried in-band, if any.
    pub inband_param_sets: Option<Vec<u8>>,
    /// Whether the access unit is a random access point.
    pub is_keyframe: bool,
    /// Whether the access unit contains video coding layer NALs.
    pub has_vcl_nal: bool,
}

/// Converts Retina's four-byte length-prefixed video NALs to Annex-B.
pub fn convert_length_prefixed_video_au(
    codec: MediaCodec,
    mut data: &[u8],
    retina_is_rap: bool,
) -> Result<ConvertedVideoAccessUnit, RtspCodecError> {
    if codec == MediaCodec::Aac {
        return Err(RtspCodecError::UnsupportedCodec("aac is not a video codec"));
    }
    let mut annex_b_payload = Vec::new();
    let mut param_sets = Vec::new();
    let mut has_random_access_slice = false;
    let mut has_non_random_access_slice = false;
    let malformed = RtspCodecError::MalformedAccessUnit;
    while !data.is_empty() {
        let [a, b, c, d, rest @ ..] = data else {
            return Err(malformed);
        };
        let len = u32::from_be_bytes([*a, *b, *c, *d]) as usize;
        data = rest;
        let nal = read_nal(&mut data, len).ok_or(malformed.clone())?;
        let (is_param_set, is_random_access, is_non_random_access) = if codec == MediaCodec::H264 {
            let nal_type = nal[0] & 0x1f;
            (
                matches!(nal_type, 7 | 8),
                nal_type == 5,
                matches!(nal_type, 1..=4),
            )
        } else {
            if nal.len() < 2 {
                return Err(malformed);
            }
            let nal_type = (nal[0] >> 1) & 0x3f;
            (
                matches!(nal_type, 32..=34),
                matches!(nal_type, 16..=21),
                matches!(nal_type, 0..=15 | 22..=31),
            )
        };
        has_random_access_slice |= is_random_access;
        has_non_random_access_slice |= is_non_random_access;
        if is_param_set {
            append_nal(&mut param_sets, nal);
        } else {
            append_nal(&mut annex_b_payload, nal);
        }
    }
    let has_vcl_nal = has_random_access_slice || has_non_random_access_slice;
    Ok(ConvertedVideoAccessUnit {
        annex_b_payload,
        inband_param_sets: (!param_sets.is_empty()).then_some(param_sets),
        is_keyframe: has_vcl_nal
            && (has_random_access_slice || (retina_is_rap && !has_non_random_access_slice)),
        has_vcl_nal,
    })
}

/// AAC AudioSpecificConfig fields that fit in an ADTS header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AacAdtsConfig {
    /// MPEG-4 audio object type, from 1 to 4.
    pub audio_object_type: u8,
    /// AAC sampling frequency table index, from 0 to 12.
    pub sampling_freq_index: u8,
    /// AAC channel configuration, from 1 to 7.
    pub channel_config: u8,
}

impl AacAdtsConfig {
    /// Reads the ADTS-compatible audio settings from an AudioSpecificConfig.
    pub fn from_audio_specific_config(asc: &[u8]) -> Option<Self> {
        let [high, low, ..] = asc else { return None };
        let bits = u16::from_be_bytes([*high, *low]);
        let config = Self {
            audio_object_type: ((bits >> 11) & 0x1f) as u8,
            sampling_freq_index: ((bits >> 7) & 0x0f) as u8,
            channel_config: ((bits >> 3) & 0x0f) as u8,
        };
        config.is_valid().then_some(config)
    }

    fn is_valid(self) -> bool {
        (1..=4).contains(&self.audio_object_type)
            && self.sampling_freq_index <= 12
            && (1..=7).contains(&self.channel_config)
    }
}

/// Preserves an existing ADTS frame or wraps a raw AAC access unit in ADTS.
pub fn wrap_aac_adts(
    config: Option<AacAdtsConfig>,
    raw_au: &[u8],
) -> Result<Vec<u8>, RtspCodecError> {
    if raw_au.len() >= 7 && raw_au[0] == 0xff && (raw_au[1] & 0xf6) == 0xf0 {
        let adts_len = (usize::from(raw_au[3] & 0x03) << 11)
            | (usize::from(raw_au[4]) << 3)
            | (usize::from(raw_au[5]) >> 5);
        if adts_len == raw_au.len() {
            return Ok(raw_au.to_vec());
        }
    }
    if raw_au.is_empty() {
        return Err(RtspCodecError::UnframeableAac);
    }
    let config = config
        .filter(|config| config.is_valid())
        .ok_or(RtspCodecError::UnframeableAac)?;
    let frame_len = raw_au
        .len()
        .checked_add(7)
        .filter(|&len| len <= 0x1fff)
        .ok_or(RtspCodecError::UnframeableAac)?;
    let profile = config.audio_object_type - 1;
    let channels = config.channel_config;
    let header = [
        0xff,
        0xf1,
        (profile << 6) | (config.sampling_freq_index << 2) | (channels >> 2),
        ((channels & 3) << 6) | ((frame_len >> 11) as u8),
        (frame_len >> 3) as u8,
        ((frame_len as u8 & 7) << 5) | 0x1f,
        0xfc,
    ];
    let mut framed = Vec::with_capacity(frame_len);
    framed.extend_from_slice(&header);
    framed.extend_from_slice(raw_au);
    Ok(framed)
}

/// Normalizes audio and video RTP timestamps to nondecreasing hub microseconds.
#[derive(Debug)]
pub struct MonotonicPtsNormalizer {
    started_at: Instant,
    session_base_us: u64,
    video_origin: Option<i64>,
    audio_origin: Option<i64>,
    last_published_pts_us: u64,
    has_published: bool,
}

impl Default for MonotonicPtsNormalizer {
    fn default() -> Self {
        Self::new()
    }
}

impl MonotonicPtsNormalizer {
    /// Starts a timeline at zero with independent audio and video origins.
    pub fn new() -> Self {
        Self {
            started_at: Instant::now(),
            session_base_us: 0,
            video_origin: None,
            audio_origin: None,
            last_published_pts_us: 0,
            has_published: false,
        }
    }

    /// Resets track origins and advances the timeline for a new RTSP session.
    pub fn begin_session(&mut self) {
        self.video_origin = None;
        self.audio_origin = None;
        if self.has_published {
            let elapsed = u64::try_from(self.started_at.elapsed().as_micros()).unwrap_or(u64::MAX);
            self.session_base_us = self.next_eos_pts().max(elapsed);
        }
    }

    /// Converts a video timestamp relative to the current session's video origin.
    pub fn normalize_video(&mut self, ts: Timestamp) -> u64 {
        let origin = *self.video_origin.get_or_insert(ts.timestamp());
        self.normalize(ts, origin)
    }

    /// Converts an audio timestamp relative to the current session's audio origin.
    pub fn normalize_audio(&mut self, ts: Timestamp) -> u64 {
        let origin = *self.audio_origin.get_or_insert(ts.timestamp());
        self.normalize(ts, origin)
    }

    fn normalize(&mut self, ts: Timestamp, origin: i64) -> u64 {
        let delta_ticks = ts.timestamp().saturating_sub(origin).max(0) as u128;
        let clock_hz = u128::from(ts.clock_rate().get());
        let rel_us =
            u64::try_from(delta_ticks.saturating_mul(1_000_000) / clock_hz).unwrap_or(u64::MAX);
        let pts = self
            .session_base_us
            .saturating_add(rel_us)
            .max(self.last_published_pts_us);
        self.last_published_pts_us = pts;
        self.has_published = true;
        pts
    }

    /// Returns the next timestamp for an end-of-stream marker without changing the timeline.
    pub fn next_eos_pts(&self) -> u64 {
        if self.has_published {
            self.last_published_pts_us.saturating_add(1)
        } else {
            0
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::num::NonZeroU32;

    fn annex_b(nals: &[&[u8]]) -> Vec<u8> {
        nals.iter()
            .flat_map(|nal| [0, 0, 0, 1].into_iter().chain(nal.iter().copied()))
            .collect()
    }

    fn length_prefixed(nals: &[&[u8]]) -> Vec<u8> {
        nals.iter()
            .flat_map(|nal| {
                (nal.len() as u32)
                    .to_be_bytes()
                    .into_iter()
                    .chain(nal.iter().copied())
            })
            .collect()
    }

    #[test]
    fn avcc_extracts_all_sps_then_pps() {
        let avcc = [
            1, 0, 0, 0, 0xff, 0xe2, 0, 2, 0x67, 1, 0, 2, 0x67, 2, 1, 0, 2, 0x68, 3,
        ];
        assert_eq!(
            h264_param_sets_from_avcc(&avcc).unwrap(),
            annex_b(&[&[0x67, 1], &[0x67, 2], &[0x68, 3]])
        );
        for len in 0..avcc.len() {
            assert_eq!(
                h264_param_sets_from_avcc(&avcc[..len]),
                Err(RtspCodecError::MalformedAvcc)
            );
        }
        let sps_only = [1, 0, 0, 0, 0xff, 0xe1, 0, 1, 0x67, 0];
        assert_eq!(
            h264_param_sets_from_avcc(&sps_only).unwrap(),
            annex_b(&[&[0x67]])
        );
        let pps_only = [1, 0, 0, 0, 0xff, 0xe0, 1, 0, 1, 0x68];
        assert_eq!(
            h264_param_sets_from_avcc(&pps_only).unwrap(),
            annex_b(&[&[0x68]])
        );
        for malformed in [
            &[0; 7][..],
            &[1, 0, 0, 0, 0xff, 0xe1, 0, 0, 0],
            &[1, 0, 0, 0, 0xff, 0xe0, 1, 0, 0],
        ] {
            assert_eq!(
                h264_param_sets_from_avcc(malformed),
                Err(RtspCodecError::MalformedAvcc)
            );
        }
    }

    #[test]
    fn hvcc_sorts_parameter_sets_and_validates_all_arrays() {
        let mut hvcc = vec![0; 22];
        hvcc.push(5);
        hvcc.extend([0xa2, 0, 1, 0, 2, 68, 1]);
        hvcc.extend([39, 0, 1, 0, 2, 78, 1]);
        hvcc.extend([33, 0, 2, 0, 2, 66, 1, 0, 2, 66, 2]);
        hvcc.extend([0xa0, 0, 1, 0, 2, 64, 1]);
        hvcc.extend([33, 0, 0]);
        assert_eq!(
            h265_param_sets_from_hvcc(&hvcc).unwrap(),
            annex_b(&[&[64, 1], &[66, 1], &[66, 2], &[68, 1]])
        );
        for len in 0..hvcc.len() {
            assert_eq!(
                h265_param_sets_from_hvcc(&hvcc[..len]),
                Err(RtspCodecError::MalformedHvcc)
            );
        }
        let mut no_sets = vec![0; 22];
        no_sets.extend([1, 39, 0, 1, 0, 2, 78, 1]);
        assert_eq!(
            h265_param_sets_from_hvcc(&no_sets),
            Err(RtspCodecError::MalformedHvcc)
        );
        no_sets.truncate(26);
        no_sets.extend([0, 0]);
        assert_eq!(
            h265_param_sets_from_hvcc(&no_sets),
            Err(RtspCodecError::MalformedHvcc)
        );
    }

    #[test]
    fn dispatches_using_retina_video_parameters() {
        use base64::{engine::general_purpose::STANDARD, Engine};
        use retina::codec::{Depacketizer, ParametersRef};

        // Parameter sets from one generated black 64×64 frame per codec.
        let avc_sps = "Z2QACqzZRCbARAAAAwAEAAADAAg8SJZY";
        let avc_pps = "aOvjyyLA";
        let hevc_vps = "QAEMAf//AWAAAAMAkAAAAwAAAwAelZgJ";
        let hevc_sps = "QgEBAWAAAAMAkAAAAwAAAwAeoCCBBZZWaSTK8BaAgAAAAwCAAAADAIQ=";
        let hevc_pps = "RAHBcrQiQA==";
        for (encoding, codec, fmtp, parameter_sets) in [
            (
                "h264",
                MediaCodec::H264,
                format!("packetization-mode=1;sprop-parameter-sets={avc_sps},{avc_pps}"),
                &[avc_sps, avc_pps][..],
            ),
            (
                "h265",
                MediaCodec::H265,
                format!("sprop-vps={hevc_vps};sprop-sps={hevc_sps};sprop-pps={hevc_pps}"),
                &[hevc_vps, hevc_sps, hevc_pps][..],
            ),
        ] {
            let depacketizer =
                Depacketizer::new("video", encoding, 90_000, None, Some(&fmtp)).unwrap();
            let Some(ParametersRef::Video(params)) = depacketizer.parameters() else {
                panic!("expected {encoding} parameters");
            };
            let mut expected = Vec::new();
            for nal in parameter_sets {
                append_nal(&mut expected, &STANDARD.decode(nal).unwrap());
            }
            assert_eq!(
                video_param_sets_from_retina(codec, params).unwrap(),
                expected
            );
            assert_eq!(
                video_param_sets_from_retina(MediaCodec::Aac, params),
                Err(RtspCodecError::UnsupportedCodec("aac is not a video codec"))
            );
        }
    }

    #[test]
    fn h264_separates_parameter_sets_and_classifies_slices() {
        let data = length_prefixed(&[&[0x67, 1], &[0x06, 2], &[0x68, 3], &[0x65, 4], &[0x41, 5]]);
        let au = convert_length_prefixed_video_au(MediaCodec::H264, &data, false).unwrap();
        assert_eq!(
            au.annex_b_payload,
            annex_b(&[&[0x06, 2], &[0x65, 4], &[0x41, 5]])
        );
        assert_eq!(
            au.inband_param_sets,
            Some(annex_b(&[&[0x67, 1], &[0x68, 3]]))
        );
        assert!(au.is_keyframe && au.has_vcl_nal);
        for header in [1, 2, 3, 4] {
            let au = convert_length_prefixed_video_au(
                MediaCodec::H264,
                &length_prefixed(&[&[header]]),
                true,
            )
            .unwrap();
            assert!(au.has_vcl_nal);
            assert!(!au.is_keyframe);
            assert!(au.inband_param_sets.is_none());
        }
        let au = convert_length_prefixed_video_au(
            MediaCodec::H264,
            &length_prefixed(&[&[0x67, 1]]),
            true,
        )
        .unwrap();
        assert!(au.annex_b_payload.is_empty());
        assert!(!au.has_vcl_nal && !au.is_keyframe);
    }

    #[test]
    fn h265_separates_parameter_sets_and_classifies_slices() {
        let data = length_prefixed(&[&[64, 1], &[66, 1], &[68, 1], &[78, 1], &[42, 1]]);
        let au = convert_length_prefixed_video_au(MediaCodec::H265, &data, false).unwrap();
        assert_eq!(au.annex_b_payload, annex_b(&[&[78, 1], &[42, 1]]));
        assert_eq!(
            au.inband_param_sets,
            Some(annex_b(&[&[64, 1], &[66, 1], &[68, 1]]))
        );
        assert!(au.is_keyframe && au.has_vcl_nal);
        for nal_type in 0..=31 {
            let data = length_prefixed(&[&[nal_type << 1, 1]]);
            let au = convert_length_prefixed_video_au(MediaCodec::H265, &data, true).unwrap();
            assert!(au.has_vcl_nal);
            assert_eq!(au.is_keyframe, (16..=21).contains(&nal_type));
        }
        let au =
            convert_length_prefixed_video_au(MediaCodec::H265, &length_prefixed(&[&[78, 1]]), true)
                .unwrap();
        assert!(!au.has_vcl_nal && !au.is_keyframe);
    }

    #[test]
    fn validates_access_unit_lengths_and_codec() {
        for codec in [MediaCodec::H264, MediaCodec::H265] {
            let empty = convert_length_prefixed_video_au(codec, &[], false).unwrap();
            assert!(empty.annex_b_payload.is_empty());
            assert!(empty.inband_param_sets.is_none());
            assert!(!empty.is_keyframe && !empty.has_vcl_nal);
            for invalid in [&[0, 0, 0][..], &[0, 0, 0, 0], &[0, 0, 0, 2, 1], &[0xff; 4]] {
                assert_eq!(
                    convert_length_prefixed_video_au(codec, invalid, false),
                    Err(RtspCodecError::MalformedAccessUnit)
                );
            }
        }
        assert_eq!(
            convert_length_prefixed_video_au(MediaCodec::H265, &[0, 0, 0, 1, 42], false),
            Err(RtspCodecError::MalformedAccessUnit)
        );
        assert_eq!(
            convert_length_prefixed_video_au(MediaCodec::Aac, &[], false),
            Err(RtspCodecError::UnsupportedCodec("aac is not a video codec"))
        );
    }

    #[test]
    fn validates_asc_fields_and_encodes_adts() {
        let config = AacAdtsConfig::from_audio_specific_config(&[0x12, 0x10]);
        assert_eq!(
            config,
            Some(AacAdtsConfig {
                audio_object_type: 2,
                sampling_freq_index: 4,
                channel_config: 2
            })
        );
        for (object, freq, channels) in [
            (0u16, 4u16, 2u16),
            (5, 4, 2),
            (2, 13, 2),
            (2, 15, 2),
            (2, 4, 0),
            (2, 4, 8),
        ] {
            assert!(AacAdtsConfig::from_audio_specific_config(
                &((object << 11) | (freq << 7) | (channels << 3)).to_be_bytes()
            )
            .is_none());
        }
        assert!(AacAdtsConfig::from_audio_specific_config(&[0x12]).is_none());
        let raw = [0x21, 0x34, 0x56];
        let framed = wrap_aac_adts(config, &raw).unwrap();
        assert_eq!(
            framed,
            [0xff, 0xf1, 0x50, 0x80, 0x01, 0x5f, 0xfc, 0x21, 0x34, 0x56]
        );
        assert_eq!(wrap_aac_adts(None, &framed), Ok(framed.clone()));
        let mut syncword_collision = framed;
        syncword_collision.push(0);
        assert_eq!(
            wrap_aac_adts(None, &syncword_collision),
            Err(RtspCodecError::UnframeableAac)
        );
        let wrapped = wrap_aac_adts(config, &syncword_collision).unwrap();
        assert_eq!(&wrapped[7..], syncword_collision);
        assert_eq!(
            wrap_aac_adts(None, &raw),
            Err(RtspCodecError::UnframeableAac)
        );
        assert_eq!(
            wrap_aac_adts(config, &[]),
            Err(RtspCodecError::UnframeableAac)
        );
        let invalid = AacAdtsConfig {
            audio_object_type: 0,
            ..config.unwrap()
        };
        assert_eq!(
            wrap_aac_adts(Some(invalid), &raw),
            Err(RtspCodecError::UnframeableAac)
        );
        let config = AacAdtsConfig {
            audio_object_type: 4,
            sampling_freq_index: 12,
            channel_config: 7,
        };
        let at_limit = vec![0; 0x1fff - 7];
        let framed = wrap_aac_adts(Some(config), &at_limit).unwrap();
        assert_eq!(&framed[..7], &[0xff, 0xf1, 0xf1, 0xc3, 0xff, 0xff, 0xfc]);
        assert_eq!(framed.len(), 0x1fff);
        let too_large = vec![0; 0x2000 - 7];
        assert_eq!(
            wrap_aac_adts(Some(config), &too_large),
            Err(RtspCodecError::UnframeableAac)
        );
    }

    fn ts(ticks: i64, rate: u32) -> Timestamp {
        Timestamp::new(ticks, NonZeroU32::new(rate).unwrap(), 0).unwrap()
    }

    #[test]
    fn normalizes_track_clocks_and_session_changes() {
        let mut pts = MonotonicPtsNormalizer::default();
        assert_eq!(pts.next_eos_pts(), 0);
        pts.begin_session();
        assert_eq!(pts.normalize_video(ts(300, 90_000)), 0);
        assert_eq!(pts.normalize_audio(ts(12, 48_000)), 0);
        assert_eq!(pts.normalize_video(ts(4_800, 90_000)), 50_000);
        assert_eq!(pts.normalize_audio(ts(4_812, 48_000)), 100_000);
        assert_eq!(pts.normalize_video(ts(299, 90_000)), 100_000);
        assert_eq!(pts.next_eos_pts(), 100_001);
        pts.begin_session();
        let base = pts.normalize_video(ts(-100, 90_000));
        assert!(base >= 100_001);
        assert_eq!(pts.normalize_audio(ts(70_000, 48_000)), base);
        assert_eq!(pts.normalize_audio(ts(74_800, 48_000)), base + 100_000);
    }

    #[test]
    fn saturates_normalized_timestamps_without_wrapping() {
        let mut pts = MonotonicPtsNormalizer::new();
        assert_eq!(pts.normalize_video(ts(i64::MIN, 1)), 0);
        assert_eq!(pts.normalize_video(ts(i64::MAX, 1)), u64::MAX);
        assert_eq!(pts.next_eos_pts(), u64::MAX);
        pts.begin_session();
        assert_eq!(pts.normalize_video(ts(0, 1)), u64::MAX);
        assert_eq!(pts.normalize_video(ts(1, 1)), u64::MAX);
    }
}
