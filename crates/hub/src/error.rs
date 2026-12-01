use axum::extract::rejection::{JsonRejection, QueryRejection};
use axum::extract::{FromRequest, FromRequestParts, Query, Request};
use axum::http::{header, request::Parts, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::de::DeserializeOwned;
use thiserror::Error;
use watchwall_protocol::{ApiError, ApiErrorCode};

/// Unified error type mapped cleanly to `watchwall_protocol::ApiError` HTTP/WS responses.
#[derive(Clone, Debug, Error)]
pub enum HubError {
    /// Caller is missing or presented an invalid bearer token.
    #[error("unauthorized: {0}")]
    Unauthorized(String),
    /// Requested camera, snapshot, event, or route was not found.
    #[error("not found: {0}")]
    NotFound(String),
    /// Request body, query parameter, path, or WS message was invalid.
    #[error("invalid request: {0}")]
    InvalidRequest(String),
    /// Request conflicts with current state.
    #[error("conflict: {0}")]
    Conflict(String),
    /// Camera lacks the requested capability.
    #[error("unsupported capability: {0}")]
    UnsupportedCapability(String),
    /// Sidecar bridge is not currently connected.
    #[error("bridge unavailable: {0}")]
    BridgeUnavailable(String),
    /// Camera is offline.
    #[error("camera offline: {0}")]
    CameraOffline(String),
    /// Operation timed out.
    #[error("timeout: {0}")]
    Timeout(String),
    /// Internal hub error (details are logged server-side, sanitized on the wire).
    #[error("internal hub error: {0}")]
    Internal(String),
}

impl HubError {
    /// Corresponding HTTP status code.
    pub const fn status_code(&self) -> StatusCode {
        match self {
            Self::Unauthorized(_) => StatusCode::UNAUTHORIZED,
            Self::NotFound(_) => StatusCode::NOT_FOUND,
            Self::InvalidRequest(_) => StatusCode::BAD_REQUEST,
            Self::Conflict(_) => StatusCode::CONFLICT,
            Self::UnsupportedCapability(_) => StatusCode::UNPROCESSABLE_ENTITY,
            Self::BridgeUnavailable(_) | Self::CameraOffline(_) => StatusCode::SERVICE_UNAVAILABLE,
            Self::Timeout(_) => StatusCode::GATEWAY_TIMEOUT,
            Self::Internal(_) => StatusCode::INTERNAL_SERVER_ERROR,
        }
    }

    /// Corresponding protocol error code.
    pub const fn error_code(&self) -> ApiErrorCode {
        match self {
            Self::Unauthorized(_) => ApiErrorCode::Unauthorized,
            Self::NotFound(_) => ApiErrorCode::NotFound,
            Self::InvalidRequest(_) => ApiErrorCode::InvalidRequest,
            Self::Conflict(_) => ApiErrorCode::Conflict,
            Self::UnsupportedCapability(_) => ApiErrorCode::UnsupportedCapability,
            Self::BridgeUnavailable(_) => ApiErrorCode::BridgeUnavailable,
            Self::CameraOffline(_) => ApiErrorCode::CameraOffline,
            Self::Timeout(_) => ApiErrorCode::Timeout,
            Self::Internal(_) => ApiErrorCode::Internal,
        }
    }

    /// Convert into the wire `ApiError` payload, sanitizing internal failures.
    pub fn to_api_error(&self) -> ApiError {
        match self {
            Self::Unauthorized(msg)
            | Self::NotFound(msg)
            | Self::InvalidRequest(msg)
            | Self::Conflict(msg)
            | Self::UnsupportedCapability(msg)
            | Self::BridgeUnavailable(msg)
            | Self::CameraOffline(msg)
            | Self::Timeout(msg) => ApiError::new(self.error_code(), msg.clone()),
            Self::Internal(_) => ApiError::new(ApiErrorCode::Internal, "internal hub error"),
        }
    }
}

impl IntoResponse for HubError {
    fn into_response(self) -> Response {
        if let Self::Internal(ref details) = self {
            tracing::error!(error = %details, "hub internal error");
        }
        let status = self.status_code();
        let body = Json(self.to_api_error());
        let mut response = (status, body).into_response();
        if matches!(self, Self::Unauthorized(_)) {
            response
                .headers_mut()
                .insert(header::WWW_AUTHENTICATE, HeaderValue::from_static("Bearer"));
        }
        response
    }
}

/// JSON extractor that converts Axum rejections into `ApiError` (`400 invalid_request`).
pub struct ApiJson<T>(pub T);

impl<T, S> FromRequest<S> for ApiJson<T>
where
    T: DeserializeOwned,
    S: Send + Sync,
{
    type Rejection = HubError;

    async fn from_request(req: Request, state: &S) -> Result<Self, Self::Rejection> {
        match Json::<T>::from_request(req, state).await {
            Ok(Json(value)) => Ok(Self(value)),
            Err(rejection) => Err(HubError::InvalidRequest(format_json_rejection(rejection))),
        }
    }
}

/// Query extractor that converts Axum rejections into `ApiError` (`400 invalid_request`).
pub struct ApiQuery<T>(pub T);

impl<T, S> FromRequestParts<S> for ApiQuery<T>
where
    T: DeserializeOwned,
    S: Send + Sync,
{
    type Rejection = HubError;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, Self::Rejection> {
        match Query::<T>::from_request_parts(parts, state).await {
            Ok(Query(value)) => Ok(Self(value)),
            Err(rejection) => Err(HubError::InvalidRequest(format_query_rejection(rejection))),
        }
    }
}

fn format_json_rejection(rejection: JsonRejection) -> String {
    rejection.body_text()
}

fn format_query_rejection(rejection: QueryRejection) -> String {
    rejection.body_text()
}
