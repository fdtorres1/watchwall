//! Authentication challenge contracts.
use serde::{Deserialize, Serialize};
/// Available second-factor delivery methods.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TwoFactorMethod {
    /// Email.
    Email,
    /// Text message.
    Sms,
    /// Authenticator application.
    AuthenticatorApp,
    /// Unrecognized method.
    #[serde(other)]
    Unknown,
}
/// CaptchaChallenge payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct CaptchaChallenge {
    /// challenge id.
    pub challenge_id: String,
    /// image base64.
    pub image_base64: String,
    /// mime type.
    pub mime_type: String,
    /// expires at ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}
/// TwoFactorChallenge payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct TwoFactorChallenge {
    /// challenge id.
    pub challenge_id: String,
    /// method.
    pub method: TwoFactorMethod,
    /// destination hint.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destination_hint: Option<String>,
    /// expires at ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}
/// Authentication lifecycle state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum AuthState {
    /// No credentials configured.
    Unconfigured,
    /// Connecting.
    Connecting,
    /// Authenticated session.
    Authenticated {
        /// Session expiry timestamp.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        session_expires_at_ms: Option<u64>,
        /// Authentication timestamp.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        authenticated_at_ms: Option<u64>,
    },
    /// CAPTCHA is required.
    CaptchaRequired {
        /// Challenge details.
        challenge: CaptchaChallenge,
    },
    /// Second factor is required.
    TwoFactorRequired {
        /// Challenge details.
        challenge: TwoFactorChallenge,
    },
    /// Authentication failed.
    Failed {
        /// Error code.
        code: String,
        /// Error message.
        message: String,
        /// Whether retry is possible.
        #[serde(default)]
        retryable: bool,
    },
}
/// AuthStatusResponse payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct AuthStatusResponse {
    /// auth.
    pub auth: AuthState,
    /// bridge connected.
    #[serde(default)]
    pub bridge_connected: bool,
    /// updated at ms.
    pub updated_at_ms: u64,
}
/// A response to an authentication challenge.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AuthChallengeSubmission {
    /// CAPTCHA answer.
    Captcha {
        /// Challenge identifier.
        challenge_id: String,
        /// Submitted answer.
        answer: String,
    },
    /// Second factor code.
    TwoFactor {
        /// Challenge identifier.
        challenge_id: String,
        /// Submitted code.
        code: String,
    },
}

impl std::fmt::Debug for AuthChallengeSubmission {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Captcha { challenge_id, .. } => f
                .debug_struct("Captcha")
                .field("challenge_id", challenge_id)
                .field("answer", &"<redacted>")
                .finish(),
            Self::TwoFactor { challenge_id, .. } => f
                .debug_struct("TwoFactor")
                .field("challenge_id", challenge_id)
                .field("code", &"<redacted>")
                .finish(),
        }
    }
}
/// AuthChallengeResponse payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct AuthChallengeResponse {
    /// accepted.
    #[serde(default)]
    pub accepted: bool,
    /// auth.
    pub auth: AuthState,
    /// message.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn states_and_submissions_round_trip() {
        let states = [
            AuthState::Unconfigured,
            AuthState::Connecting,
            AuthState::Authenticated {
                session_expires_at_ms: None,
                authenticated_at_ms: Some(1),
            },
            AuthState::CaptchaRequired {
                challenge: CaptchaChallenge {
                    challenge_id: "challenge".into(),
                    image_base64: "AA==".into(),
                    mime_type: "image/png".into(),
                    expires_at_ms: None,
                },
            },
            AuthState::TwoFactorRequired {
                challenge: TwoFactorChallenge {
                    challenge_id: "challenge".into(),
                    method: TwoFactorMethod::Email,
                    destination_hint: Some("u***@example.com".into()),
                    expires_at_ms: None,
                },
            },
            AuthState::Failed {
                code: "failed".into(),
                message: "error".into(),
                retryable: true,
            },
        ];
        for state in states {
            assert_eq!(
                serde_json::from_str::<AuthState>(&serde_json::to_string(&state).unwrap()).unwrap(),
                state
            );
        }
        for value in [
            AuthChallengeSubmission::Captcha {
                challenge_id: "id".into(),
                answer: "answer".into(),
            },
            AuthChallengeSubmission::TwoFactor {
                challenge_id: "id".into(),
                code: "123456".into(),
            },
        ] {
            assert_eq!(
                serde_json::from_str::<AuthChallengeSubmission>(
                    &serde_json::to_string(&value).unwrap()
                )
                .unwrap(),
                value
            );
        }
        assert_eq!(
            serde_json::from_str::<TwoFactorMethod>("\"future\"").unwrap(),
            TwoFactorMethod::Unknown
        );
    }

    #[test]
    fn auth_challenge_submission_debug_redacts_secrets() {
        let captcha = AuthChallengeSubmission::Captcha {
            challenge_id: "cap-123".into(),
            answer: "secret-captcha-answer".into(),
        };
        let captcha_dbg = format!("{captcha:?}");
        assert!(captcha_dbg.contains("cap-123"));
        assert!(captcha_dbg.contains("<redacted>"));
        assert!(!captcha_dbg.contains("secret-captcha-answer"));

        let two_factor = AuthChallengeSubmission::TwoFactor {
            challenge_id: "2fa-456".into(),
            code: "987654".into(),
        };
        let two_factor_dbg = format!("{two_factor:?}");
        assert!(two_factor_dbg.contains("2fa-456"));
        assert!(two_factor_dbg.contains("<redacted>"));
        assert!(!two_factor_dbg.contains("987654"));
    }
}
