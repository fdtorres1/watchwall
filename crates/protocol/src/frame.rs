//! Binary media frame wire format.
use serde::{Deserialize, Serialize};
use std::ops::{BitAnd, BitAndAssign, BitOr, BitOrAssign};
/// Current binary frame version.
pub const BINARY_PROTOCOL_VERSION: u8 = 1;
/// Frame magic bytes.
pub const FRAME_MAGIC: [u8; 2] = *b"WW";
/// Fixed header length in bytes.
pub const FRAME_HEADER_LEN: usize = 24;
/// Maximum payload size.
pub const MAX_FRAME_PAYLOAD_BYTES: u32 = 16 * 1024 * 1024;
/// Encoded media codec.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MediaCodec {
    /// H.264 video.
    H264,
    /// H.265 video.
    H265,
    /// AAC audio.
    Aac,
}
impl MediaCodec {
    /// Returns the wire representation.
    pub const fn to_wire_byte(self) -> u8 {
        match self {
            Self::H264 => 1,
            Self::H265 => 2,
            Self::Aac => 3,
        }
    }
    /// Parses a wire codec.
    pub fn from_wire_byte(byte: u8) -> Result<Self, FrameError> {
        match byte {
            1 => Ok(Self::H264),
            2 => Ok(Self::H265),
            3 => Ok(Self::Aac),
            _ => Err(FrameError::UnknownCodec(byte)),
        }
    }
    /// Whether this is video.
    pub const fn is_video(self) -> bool {
        matches!(self, Self::H264 | Self::H265)
    }
    /// Whether this is audio.
    pub const fn is_audio(self) -> bool {
        matches!(self, Self::Aac)
    }
}
/// Validated media frame flags.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct FrameFlags(u16);
impl FrameFlags {
    /// No flags.
    pub const NONE: Self = Self(0);
    /// Keyframe.
    pub const KEYFRAME: Self = Self(1);
    /// Parameter set.
    pub const PARAM_SET: Self = Self(2);
    /// End of stream.
    pub const END_OF_STREAM: Self = Self(4);
    /// Timestamp discontinuity.
    pub const DISCONTINUITY: Self = Self(8);
    /// All known flags.
    pub const ALL_KNOWN: Self = Self(15);
    /// Validates raw bits.
    pub const fn from_bits(bits: u16) -> Result<Self, FrameError> {
        if bits & !Self::ALL_KNOWN.0 != 0 {
            Err(FrameError::UnknownFlags(bits))
        } else {
            Ok(Self(bits))
        }
    }
    /// Returns raw bits.
    pub const fn bits(self) -> u16 {
        self.0
    }
    /// Tests whether all requested bits are set.
    pub const fn contains(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }
    /// Tests for no flags.
    pub const fn is_empty(self) -> bool {
        self.0 == 0
    }
    /// Tests the keyframe flag.
    pub const fn is_keyframe(self) -> bool {
        self.contains(Self::KEYFRAME)
    }
    /// Tests the parameter-set flag.
    pub const fn is_param_set(self) -> bool {
        self.contains(Self::PARAM_SET)
    }
    /// Tests the end-of-stream flag.
    pub const fn is_end_of_stream(self) -> bool {
        self.contains(Self::END_OF_STREAM)
    }
    /// Tests the discontinuity flag.
    pub const fn is_discontinuity(self) -> bool {
        self.contains(Self::DISCONTINUITY)
    }
}
impl BitOr for FrameFlags {
    type Output = Self;
    fn bitor(self, rhs: Self) -> Self {
        Self(self.0 | rhs.0)
    }
}
impl BitOrAssign for FrameFlags {
    fn bitor_assign(&mut self, rhs: Self) {
        self.0 |= rhs.0;
    }
}
impl BitAnd for FrameFlags {
    type Output = Self;
    fn bitand(self, rhs: Self) -> Self {
        Self(self.0 & rhs.0)
    }
}
impl BitAndAssign for FrameFlags {
    fn bitand_assign(&mut self, rhs: Self) {
        self.0 &= rhs.0;
    }
}
/// Invalid frame input.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameError {
    /// Header is incomplete.
    TruncatedHeader {
        /// Received bytes.
        actual: usize,
        /// Required bytes.
        expected: usize,
    },
    /// Invalid magic.
    InvalidMagic([u8; 2]),
    /// Unsupported version.
    UnsupportedVersion(u8),
    /// Unknown codec.
    UnknownCodec(u8),
    /// Unknown flag bits.
    UnknownFlags(u16),
    /// Reserved field is nonzero.
    NonZeroReserved(u16),
    /// Payload exceeds the maximum.
    PayloadTooLarge {
        /// Requested length.
        len: u32,
        /// Maximum length.
        max: u32,
    },
    /// Payload disagrees with its header.
    PayloadLengthMismatch {
        /// Header length.
        header_len: u32,
        /// Actual length.
        actual_len: usize,
    },
    /// Payload is incomplete.
    TruncatedPayload {
        /// Required bytes.
        expected: usize,
        /// Received bytes.
        actual: usize,
    },
    /// Unexpected trailing bytes.
    TrailingBytes {
        /// Expected total length.
        expected: usize,
        /// Actual total length.
        actual: usize,
    },
}
impl std::fmt::Display for FrameError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "invalid media frame: {self:?}")
    }
}
impl std::error::Error for FrameError {}
/// Fixed media frame header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MediaFrameHeader {
    /// Binary protocol version.
    pub version: u8,
    /// Stream identifier.
    pub stream_id: u32,
    /// Codec.
    pub codec: MediaCodec,
    /// Frame flags.
    pub flags: FrameFlags,
    /// Monotonic presentation timestamp in microseconds.
    pub pts_us: u64,
    /// Payload size in bytes.
    pub payload_len: u32,
}
impl MediaFrameHeader {
    /// Creates a validated header.
    pub fn new(
        stream_id: u32,
        codec: MediaCodec,
        flags: FrameFlags,
        pts_us: u64,
        payload_len: u32,
    ) -> Result<Self, FrameError> {
        if payload_len > MAX_FRAME_PAYLOAD_BYTES {
            return Err(FrameError::PayloadTooLarge {
                len: payload_len,
                max: MAX_FRAME_PAYLOAD_BYTES,
            });
        }
        Ok(Self {
            version: BINARY_PROTOCOL_VERSION,
            stream_id,
            codec,
            flags,
            pts_us,
            payload_len,
        })
    }
    /// Encodes the fixed header in network byte order.
    pub fn encode(&self) -> Result<[u8; FRAME_HEADER_LEN], FrameError> {
        if self.version != BINARY_PROTOCOL_VERSION {
            return Err(FrameError::UnsupportedVersion(self.version));
        }
        Self::new(
            self.stream_id,
            self.codec,
            self.flags,
            self.pts_us,
            self.payload_len,
        )?;
        let [a, b] = FRAME_MAGIC;
        let [f0, f1] = self.flags.bits().to_be_bytes();
        let [s0, s1, s2, s3] = self.stream_id.to_be_bytes();
        let [l0, l1, l2, l3] = self.payload_len.to_be_bytes();
        let [p0, p1, p2, p3, p4, p5, p6, p7] = self.pts_us.to_be_bytes();
        Ok([
            a,
            b,
            self.version,
            self.codec.to_wire_byte(),
            f0,
            f1,
            0,
            0,
            s0,
            s1,
            s2,
            s3,
            l0,
            l1,
            l2,
            l3,
            p0,
            p1,
            p2,
            p3,
            p4,
            p5,
            p6,
            p7,
        ])
    }
    /// Parses and validates a fixed header.
    pub fn decode(bytes: &[u8]) -> Result<Self, FrameError> {
        let header: [u8; FRAME_HEADER_LEN] = bytes
            .get(..FRAME_HEADER_LEN)
            .ok_or(FrameError::TruncatedHeader {
                actual: bytes.len(),
                expected: FRAME_HEADER_LEN,
            })?
            .try_into()
            .map_err(|_| FrameError::TruncatedHeader {
                actual: bytes.len(),
                expected: FRAME_HEADER_LEN,
            })?;
        let [a, b, version, codec, f0, f1, r0, r1, s0, s1, s2, s3, l0, l1, l2, l3, p0, p1, p2, p3, p4, p5, p6, p7] =
            header;
        if [a, b] != FRAME_MAGIC {
            return Err(FrameError::InvalidMagic([a, b]));
        }
        if version != BINARY_PROTOCOL_VERSION {
            return Err(FrameError::UnsupportedVersion(version));
        }
        let codec = MediaCodec::from_wire_byte(codec)?;
        let flags = FrameFlags::from_bits(u16::from_be_bytes([f0, f1]))?;
        let reserved = u16::from_be_bytes([r0, r1]);
        if reserved != 0 {
            return Err(FrameError::NonZeroReserved(reserved));
        }
        Self::new(
            u32::from_be_bytes([s0, s1, s2, s3]),
            codec,
            flags,
            u64::from_be_bytes([p0, p1, p2, p3, p4, p5, p6, p7]),
            u32::from_be_bytes([l0, l1, l2, l3]),
        )
    }
}
/// Borrowed media frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MediaFrameRef<'a> {
    /// Validated header.
    pub header: MediaFrameHeader,
    /// Raw payload.
    pub payload: &'a [u8],
}
impl<'a> MediaFrameRef<'a> {
    /// Creates a borrowed frame.
    pub fn new(
        stream_id: u32,
        codec: MediaCodec,
        flags: FrameFlags,
        pts_us: u64,
        payload: &'a [u8],
    ) -> Result<Self, FrameError> {
        let len = u32::try_from(payload.len()).map_err(|_| FrameError::PayloadTooLarge {
            len: u32::MAX,
            max: MAX_FRAME_PAYLOAD_BYTES,
        })?;
        Ok(Self {
            header: MediaFrameHeader::new(stream_id, codec, flags, pts_us, len)?,
            payload,
        })
    }
    /// Parses exactly one frame.
    pub fn decode(bytes: &'a [u8]) -> Result<Self, FrameError> {
        let header = MediaFrameHeader::decode(bytes)?;
        let payload_len = header.payload_len as usize;
        let expected =
            FRAME_HEADER_LEN
                .checked_add(payload_len)
                .ok_or(FrameError::TruncatedPayload {
                    expected: payload_len,
                    actual: bytes.len().saturating_sub(FRAME_HEADER_LEN),
                })?;
        if bytes.len() < expected {
            return Err(FrameError::TruncatedPayload {
                expected: payload_len,
                actual: bytes.len().saturating_sub(FRAME_HEADER_LEN),
            });
        }
        if bytes.len() > expected {
            return Err(FrameError::TrailingBytes {
                expected,
                actual: bytes.len(),
            });
        }
        let payload =
            bytes
                .get(FRAME_HEADER_LEN..expected)
                .ok_or(FrameError::TruncatedPayload {
                    expected: payload_len,
                    actual: bytes.len().saturating_sub(FRAME_HEADER_LEN),
                })?;
        Ok(Self { header, payload })
    }
    /// Appends an encoded frame after validating it.
    pub fn encode_into(&self, out: &mut Vec<u8>) -> Result<(), FrameError> {
        if self.payload.len() != self.header.payload_len as usize {
            return Err(FrameError::PayloadLengthMismatch {
                header_len: self.header.payload_len,
                actual_len: self.payload.len(),
            });
        }
        let header = self.header.encode()?;
        out.extend_from_slice(&header);
        out.extend_from_slice(self.payload);
        Ok(())
    }
    /// Encodes a frame into a new buffer.
    pub fn encode(&self) -> Result<Vec<u8>, FrameError> {
        let mut out = Vec::new();
        self.encode_into(&mut out)?;
        Ok(out)
    }
    /// Copies the frame into owned storage.
    pub fn to_owned_frame(&self) -> MediaFrame {
        MediaFrame {
            header: self.header,
            payload: self.payload.to_vec(),
        }
    }
}
/// Owned media frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MediaFrame {
    /// Frame header.
    pub header: MediaFrameHeader,
    /// Raw media bytes.
    pub payload: Vec<u8>,
}
impl MediaFrame {
    /// Creates a frame.
    pub fn new(
        stream_id: u32,
        codec: MediaCodec,
        flags: FrameFlags,
        pts_us: u64,
        payload: Vec<u8>,
    ) -> Result<Self, FrameError> {
        let header = MediaFrameRef::new(stream_id, codec, flags, pts_us, &payload)?.header;
        Ok(Self { header, payload })
    }
    /// Creates an empty end-of-stream frame.
    pub fn end_of_stream(stream_id: u32, codec: MediaCodec, pts_us: u64) -> Self {
        Self {
            header: MediaFrameHeader {
                version: BINARY_PROTOCOL_VERSION,
                stream_id,
                codec,
                flags: FrameFlags::END_OF_STREAM,
                pts_us,
                payload_len: 0,
            },
            payload: Vec::new(),
        }
    }
    /// Borrows the frame.
    pub fn as_ref(&self) -> MediaFrameRef<'_> {
        MediaFrameRef {
            header: self.header,
            payload: &self.payload,
        }
    }
    /// Encodes into a new buffer.
    pub fn encode(&self) -> Result<Vec<u8>, FrameError> {
        self.as_ref().encode()
    }
    /// Appends the encoded frame.
    pub fn encode_into(&self, out: &mut Vec<u8>) -> Result<(), FrameError> {
        self.as_ref().encode_into(out)
    }
    /// Decodes an owned frame.
    pub fn decode(bytes: &[u8]) -> Result<Self, FrameError> {
        Ok(MediaFrameRef::decode(bytes)?.to_owned_frame())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn golden_and_round_trips() {
        let flags = FrameFlags::KEYFRAME | FrameFlags::PARAM_SET | FrameFlags::DISCONTINUITY;
        let frame = MediaFrame::new(
            0x01020304,
            MediaCodec::H264,
            flags,
            0x0102030405060708,
            vec![1, 2],
        )
        .unwrap();
        assert_eq!(
            frame.header.encode().unwrap(),
            [0x57, 0x57, 1, 1, 0, 11, 0, 0, 1, 2, 3, 4, 0, 0, 0, 2, 1, 2, 3, 4, 5, 6, 7, 8]
        );
        for codec in [MediaCodec::H264, MediaCodec::H265, MediaCodec::Aac] {
            let f = MediaFrame::new(4, codec, flags, 42, vec![0, 1, 2]).unwrap();
            assert_eq!(MediaFrame::decode(&f.encode().unwrap()).unwrap(), f);
        }
        let eos = MediaFrame::end_of_stream(1, MediaCodec::H264, 2);
        assert_eq!(MediaFrame::decode(&eos.encode().unwrap()).unwrap(), eos);
    }
    #[test]
    fn rejects_invalid_frames() {
        let frame = MediaFrame::new(1, MediaCodec::H264, FrameFlags::NONE, 0, vec![1]).unwrap();
        let bytes = frame.encode().unwrap();
        for len in 0..FRAME_HEADER_LEN {
            assert!(matches!(
                MediaFrame::decode(&bytes[..len]),
                Err(FrameError::TruncatedHeader { .. })
            ));
        }
        for (offset, value, expected) in [(0, 0, 0), (2, 2, 1), (3, 99, 2), (4, 128, 3), (6, 1, 4)]
        {
            let mut bad = bytes.clone();
            bad[offset] = value;
            let err = MediaFrame::decode(&bad).unwrap_err();
            assert!(match expected {
                0 => matches!(err, FrameError::InvalidMagic(_)),
                1 => matches!(err, FrameError::UnsupportedVersion(_)),
                2 => matches!(err, FrameError::UnknownCodec(_)),
                3 => matches!(err, FrameError::UnknownFlags(_)),
                _ => matches!(err, FrameError::NonZeroReserved(_)),
            });
        }
        let mut huge = bytes.clone();
        huge[12..16].copy_from_slice(&u32::MAX.to_be_bytes());
        assert!(matches!(
            MediaFrame::decode(&huge),
            Err(FrameError::PayloadTooLarge { .. })
        ));
        assert!(matches!(
            MediaFrame::decode(&bytes[..24]),
            Err(FrameError::TruncatedPayload { .. })
        ));
        let mut extra = bytes.clone();
        extra.push(0);
        assert!(matches!(
            MediaFrame::decode(&extra),
            Err(FrameError::TrailingBytes { .. })
        ));
        let mut mismatch = frame;
        mismatch.header.payload_len = 2;
        assert!(matches!(
            mismatch.encode(),
            Err(FrameError::PayloadLengthMismatch { .. })
        ));
    }
}
