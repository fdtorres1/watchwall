use std::{fmt, hint::black_box, sync::Arc};

use axum::{
    extract::{Request, State},
    http::{header, HeaderValue},
    middleware::Next,
    response::{IntoResponse, Response},
};

use crate::{config::HubConfig, error::HubError};

/// Optional bearer credentials for HTTP routes and WebSocket upgrades.
#[derive(Clone)]
pub struct AuthConfig {
    token: Option<Arc<String>>,
}

impl fmt::Debug for AuthConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AuthConfig")
            .field("token", &self.token.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

impl AuthConfig {
    pub fn new(token: Option<String>) -> Self {
        let token = token
            .as_deref()
            .map(str::trim)
            .filter(|token| !token.is_empty())
            .map(|token| Arc::new(token.to_owned()));
        Self { token }
    }

    pub fn from_hub_config(config: &HubConfig) -> Self {
        Self::new(config.auth_token.clone())
    }

    pub fn is_enabled(&self) -> bool {
        self.token.is_some()
    }
}

/// Compare bytes without exiting early on a mismatch.
/// The first slice sets the number of iterations.
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    let mut differences = a.len() ^ b.len();
    for (index, &expected) in a.iter().enumerate() {
        let actual = b.get(index).copied().unwrap_or(0);
        differences |= usize::from(black_box(expected ^ actual));
    }
    differences == 0
}

pub fn verify_bearer_header(
    expected_token: &str,
    header_value: Option<&HeaderValue>,
) -> Result<(), HubError> {
    let token = header_value
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .filter(|token| !token.is_empty());
    match token {
        Some(token) if constant_time_eq(expected_token.as_bytes(), token.as_bytes()) => Ok(()),
        _ => Err(HubError::Unauthorized(
            "missing or invalid bearer token".into(),
        )),
    }
}

pub async fn bearer_auth_middleware(
    State(auth): State<AuthConfig>,
    req: Request,
    next: Next,
) -> Response {
    if let Some(expected) = &auth.token {
        if let Err(err) = verify_bearer_header(expected, req.headers().get(header::AUTHORIZATION)) {
            return err.into_response();
        }
    }
    next.run(req).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{body::Body, http::StatusCode, middleware, routing::get, Router};
    use http_body_util::BodyExt;
    use tower::ServiceExt;
    use watchwall_protocol::{ApiError, ApiErrorCode};

    const TOKEN: &str = "example-token-do-not-use";
    const BEARER: &str = "Bearer example-token-do-not-use";

    #[test]
    fn compares_content_and_length() {
        assert!(constant_time_eq(b"", b""));
        assert!(constant_time_eq(b"match", b"match"));
        assert!(!constant_time_eq(b"match", b"patch"));
        assert!(!constant_time_eq(b"match", b"matcy"));
        assert!(!constant_time_eq(b"match", b"mat"));
        assert!(!constant_time_eq(b"mat", b"match"));
        assert!(!constant_time_eq(b"x\0", b"x"));
    }

    #[test]
    fn validates_bearer_header() {
        assert!(verify_bearer_header(TOKEN, Some(&HeaderValue::from_static(BEARER))).is_ok());
        for value in [
            None,
            Some("Basic example-token-do-not-use"),
            Some("bearer example-token-do-not-use"),
            Some("Bearer "),
            Some("Bearer example-wrong-token"),
        ] {
            let header = value.map(HeaderValue::from_static);
            assert!(matches!(
                verify_bearer_header(TOKEN, header.as_ref()),
                Err(HubError::Unauthorized(_))
            ));
        }
    }

    #[test]
    fn normalizes_configuration_and_redacts_debug() {
        assert!(!AuthConfig::new(Some(" \t".into())).is_enabled());
        let config = HubConfig {
            auth_token: Some(format!(" {TOKEN} ")),
            ..HubConfig::default()
        };
        let auth = AuthConfig::from_hub_config(&config);
        assert!(auth.is_enabled());
        assert_eq!(auth.token.as_deref().map(String::as_str), Some(TOKEN));
        let debug = format!("{auth:?}");
        assert!(debug.contains("<redacted>"));
        assert!(!debug.contains(TOKEN));
    }

    fn app(auth: AuthConfig) -> Router {
        Router::new()
            .route("/", get(|| async { StatusCode::NO_CONTENT }))
            .layer(middleware::from_fn_with_state(auth, bearer_auth_middleware))
    }

    #[tokio::test]
    async fn middleware_passes_disabled_auth_and_valid_credentials() {
        let response = app(AuthConfig::new(None))
            .oneshot(Request::new(Body::empty()))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NO_CONTENT);

        let mut req = Request::new(Body::empty());
        req.headers_mut()
            .insert(header::AUTHORIZATION, HeaderValue::from_static(BEARER));
        let response = app(AuthConfig::new(Some(TOKEN.into())))
            .oneshot(req)
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
    }

    #[tokio::test]
    async fn middleware_rejects_missing_credentials_with_bearer_challenge() {
        let response = app(AuthConfig::new(Some(TOKEN.into())))
            .oneshot(Request::new(Body::empty()))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(response.headers()[header::WWW_AUTHENTICATE], "Bearer");
        let body = response.into_body().collect().await.unwrap().to_bytes();
        let error: ApiError = serde_json::from_slice(&body).unwrap();
        assert_eq!(error.code, ApiErrorCode::Unauthorized);
    }
}
