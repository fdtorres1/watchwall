use std::fmt;

use retina::client::Credentials;
use url::{Position, Url};

const REDACTED: &str = "<redacted>";

/// RTSP session URL with its authentication credentials stored separately.
pub struct ParsedRtspTarget {
    /// Session URL with userinfo removed.
    pub clean_url: Url,
    /// Optional credentials to supply to Retina.
    pub creds: Option<Credentials>,
    /// URL suitable for diagnostic output.
    pub redacted_url: String,
}

impl fmt::Debug for ParsedRtspTarget {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ParsedRtspTarget")
            .field("redacted_url", &self.redacted_url)
            .field("has_creds", &self.creds.is_some())
            .finish()
    }
}

/// Parses an RTSP target, applying explicit credentials over embedded userinfo.
pub fn parse_rtsp_target(
    raw_url: &str,
    username: Option<&str>,
    password: Option<&str>,
) -> Result<ParsedRtspTarget, String> {
    let redacted_url = redact_rtsp_url(raw_url);
    let mut clean_url = Url::parse(raw_url.trim())
        .map_err(|err| format!("invalid RTSP URL {redacted_url}: {err}"))?;
    if clean_url.scheme() != "rtsp" || clean_url.host_str().is_none_or(str::is_empty) {
        return Err(format!("expected rtsp:// with a host: {redacted_url}"));
    }

    let username = match username.filter(|value| !value.is_empty()) {
        Some(value) => value.to_owned(),
        None => decode_userinfo(clean_url.username()),
    };
    let password = password
        .map(str::to_owned)
        .or_else(|| clean_url.password().map(decode_userinfo));
    let creds = if username.is_empty() && password.is_none() {
        None
    } else {
        Some(Credentials {
            username,
            password: password.unwrap_or_default(),
        })
    };

    clean_url
        .set_password(None)
        .and_then(|()| clean_url.set_username(""))
        .map_err(|()| format!("could not remove userinfo from {redacted_url}"))?;
    Ok(ParsedRtspTarget {
        clean_url,
        creds,
        redacted_url,
    })
}

fn decode_userinfo(value: &str) -> String {
    let mut decoded = Vec::with_capacity(value.len());
    let mut bytes = value.as_bytes();
    while let Some((&byte, rest)) = bytes.split_first() {
        if let [b'%', high, low, remaining @ ..] = bytes {
            if let (Some(high), Some(low)) = (
                char::from(*high).to_digit(16),
                char::from(*low).to_digit(16),
            ) {
                decoded.push((high * 16 + low) as u8);
                bytes = remaining;
                continue;
            }
        }
        decoded.push(byte);
        bytes = rest;
    }
    String::from_utf8_lossy(&decoded).into_owned()
}

fn redact_query(url: &str) -> String {
    let (before_fragment, fragment) = url.split_once('#').unwrap_or((url, ""));
    let Some((base, query)) = before_fragment.split_once('?') else {
        return url.to_owned();
    };
    let mut redacted = String::from(base);
    let mut separator = '?';
    for pair in query.split('&') {
        redacted.push(separator);
        separator = '&';
        if let Some((key, _)) = pair.split_once('=') {
            redacted.push_str(key);
            redacted.push('=');
        }
        if !pair.is_empty() {
            redacted.push_str(REDACTED);
        }
    }
    if before_fragment.len() < url.len() {
        redacted.push('#');
        redacted.push_str(fragment);
    }
    redacted
}

fn find_scheme(text: &str) -> Option<(usize, usize)> {
    let bytes = text.as_bytes();
    bytes.windows(7).enumerate().find_map(|(start, prefix)| {
        if prefix.eq_ignore_ascii_case(b"rtsp://") {
            Some((start, 7))
        } else if bytes
            .get(start..start + 8)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"rtsps://"))
        {
            Some((start, 8))
        } else {
            None
        }
    })
}

/// Masks embedded userinfo, all query values, and bare query segments.
pub fn redact_rtsp_url(raw: &str) -> String {
    let raw = raw.trim();
    if let Ok(url) = Url::parse(raw) {
        if !url.username().is_empty() || url.password().is_some() {
            return redact_query(&format!(
                "{}{REDACTED}@{}",
                &url[..Position::BeforeUsername],
                &url[Position::BeforeHost..],
            ));
        }
        // Opaque URLs and malformed RTSP authorities may contain raw userinfo.
        if url.has_host() && (url.scheme() != "rtsp" || raw.contains("://")) {
            return redact_query(url.as_str());
        }
    }

    let Some((start, len)) = find_scheme(raw) else {
        return REDACTED.to_owned();
    };
    let authority_start = start + len;
    let authority = raw[authority_start..]
        .split(|ch: char| matches!(ch, '/' | '?' | '#') || ch.is_whitespace())
        .next()
        .unwrap_or_default();
    if let Some(at) = authority.rfind('@') {
        return redact_query(&format!(
            "{}{REDACTED}{}",
            &raw[start..authority_start],
            &raw[authority_start + at..],
        ));
    }
    if raw[authority_start + authority.len()..].contains('@') {
        return REDACTED.to_owned();
    }
    redact_query(&raw[start..])
}

fn url_token_end(url: &str, scheme_len: usize) -> usize {
    let mut end = url.find(char::is_whitespace).unwrap_or(url.len());
    if let Some((next, _)) = find_scheme(&url[scheme_len..end]) {
        end = scheme_len + next;
    }
    let body = &url[scheme_len..end];
    let authority_end = body.find(['/', '?', '#']).unwrap_or(body.len());
    let authority = &body[..authority_end];
    let mut delimiter_start = authority.rfind('@').map_or(0, |at| at + 1);
    // A closing IPv6 bracket in the authority is part of the target.
    if let Some(bracket) = authority[delimiter_start..]
        .strip_prefix('[')
        .and_then(|literal| literal.find(']'))
    {
        delimiter_start += bracket + 2;
    }
    let remainder = &body[delimiter_start..];
    remainder
        .match_indices(['"', '\'', '>', ')', ']'])
        .find(|(index, delimiter)| {
            let suffix = &remainder[index + delimiter.len()..];
            suffix.is_empty() || suffix.starts_with([',', '"', '\'', '>', ')', ']'])
        })
        .map_or(end, |(index, _)| scheme_len + delimiter_start + index)
}

/// Masks RTSP targets embedded in diagnostic text.
pub fn redact_error_text(mut text: &str) -> String {
    let mut redacted = String::with_capacity(text.len());
    while let Some((start, len)) = find_scheme(text) {
        redacted.push_str(&text[..start]);
        let url = &text[start..];
        let end = url_token_end(url, len);
        let bare = url[..end].trim_end_matches(',');
        redacted.push_str(&redact_rtsp_url(bare));
        redacted.push_str(&url[bare.len()..end]);
        text = &url[end..];
    }
    redacted.push_str(text);
    redacted
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_and_decodes_embedded_credentials() {
        let parsed = parse_rtsp_target(
            " RTSP://test%2Buser:sample%40%3A%E2%98%83+%ZZ@camera.example:8554/live ",
            None,
            None,
        )
        .unwrap();
        assert_eq!(parsed.clean_url.as_str(), "rtsp://camera.example:8554/live");
        assert_eq!(
            parsed.redacted_url,
            "rtsp://<redacted>@camera.example:8554/live"
        );
        let creds = parsed.creds.unwrap();
        assert_eq!(creds.username, "test+user");
        assert_eq!(creds.password, "sample@:☃+%ZZ");
        assert_eq!(decode_userinfo("%FF"), "�");
    }

    #[test]
    fn explicit_credentials_override_independently() {
        let url = "rtsp://sample-user:sample-password@camera.example/live";
        let creds = parse_rtsp_target(url, Some("explicit%20user"), None)
            .unwrap()
            .creds
            .unwrap();
        assert_eq!(creds.username, "explicit%20user");
        assert_eq!(creds.password, "sample-password");
        let creds = parse_rtsp_target(url, Some(""), Some(""))
            .unwrap()
            .creds
            .unwrap();
        assert_eq!(creds.username, "sample-user");
        assert_eq!(creds.password, "");
        let url = "rtsp://camera.example/live";
        assert!(parse_rtsp_target(url, None, None).unwrap().creds.is_none());
        let creds = parse_rtsp_target(url, None, Some("explicit-password"))
            .unwrap()
            .creds
            .unwrap();
        assert!(creds.username.is_empty());
        assert_eq!(creds.password, "explicit-password");
    }

    #[test]
    fn redacts_query_values_and_keeps_request_url_intact() {
        let url = concat!(
            "rtsp://camera.example/live?plain=1&credential=sample-cred&username=sample-user",
            "&signature=sample%2Bsig&To%6ben=s&bare-token&&empty=#view"
        );
        let parsed = parse_rtsp_target(url, None, Some("explicit-password")).unwrap();
        let redacted = concat!(
            "rtsp://camera.example/live?plain=<redacted>&credential=<redacted>&username=<redacted>",
            "&signature=<redacted>&To%6ben=<redacted>&<redacted>&&empty=<redacted>#view"
        );
        assert_eq!(parsed.clean_url.as_str(), url);
        assert_eq!(parsed.redacted_url, redacted);
        let debug = format!("{parsed:?}");
        assert!(!debug.contains("explicit-password"));
        assert!(!debug.contains(url));
        assert!(debug.contains(redacted));
        assert!(debug.contains("has_creds: true"));
        let empty_query = "rtsp://camera.example/live?";
        assert_eq!(redact_rtsp_url(empty_query), empty_query);
    }

    #[test]
    fn redacts_malformed_urls_and_errors() {
        let url =
            "RTSP://sample-user:sample-password@[bad/live?credential=sample-secret&bare-token";
        assert_eq!(
            redact_rtsp_url(url),
            "RTSP://<redacted>@[bad/live?credential=<redacted>&<redacted>"
        );
        let err = parse_rtsp_target(url, None, None).unwrap_err();
        for secret in [
            "sample-user",
            "sample-password",
            "sample-secret",
            "bare-token",
        ] {
            assert!(!err.contains(secret));
        }
        assert_eq!(redact_rtsp_url("sample-user:sample-password"), "<redacted>");
        assert_eq!(
            redact_rtsp_url("rtsp://sample-user:bad pass@[bad/live"),
            "<redacted>"
        );
    }

    #[test]
    fn redacts_multiple_targets_in_error_text() {
        let error = "request ('RTSP://sample-user:sample'pass@camera.example/live?auth=sample-auth') failed [rtsps://second:sample-password@[::1]]";
        assert_eq!(redact_error_text(error), "request ('rtsp://<redacted>@camera.example/live?auth=<redacted>') failed [rtsps://<redacted>@[::1]]");
        assert_eq!(
            redact_error_text("connection refused"),
            "connection refused"
        );
        assert_eq!(
            redact_error_text("[\"rtsp://u:p@camera.example?token=x\"],failed"),
            "[\"rtsp://<redacted>@camera.example?token=<redacted>\"],failed"
        );
        assert_eq!(
            redact_error_text("(rtsp://camera.example?token=sample)secret) failed"),
            "(rtsp://camera.example?token=<redacted>) failed"
        );
    }

    #[test]
    fn validates_scheme_and_host() {
        for url in [
            "rtsps://camera.example",
            "https://camera.example",
            "rtsp:///live",
            "rtsp:live",
            "",
        ] {
            assert!(parse_rtsp_target(url, None, None).is_err(), "{url}");
        }
    }
}
