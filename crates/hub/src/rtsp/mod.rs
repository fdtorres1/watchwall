//! Configuration and media conversion primitives for direct RTSP ingest.

/// Retry timing for an RTSP session.
pub mod backoff;
/// Codec and timestamp conversion for the hub's media pipeline.
pub mod codec;
/// RTSP target parsing and credential redaction.
pub mod sanitize;
/// Camera workers and configured ingest lifecycle.
pub mod worker;

pub use backoff::ExponentialBackoff;
pub use codec::{AacAdtsConfig, ConvertedVideoAccessUnit, MonotonicPtsNormalizer, RtspCodecError};
pub use sanitize::{parse_rtsp_target, redact_error_text, redact_rtsp_url, ParsedRtspTarget};
pub use worker::{RtspCameraWorker, RtspIngestManager};
