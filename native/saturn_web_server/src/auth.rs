use argon2::{
    password_hash::{PasswordHash, PasswordHasher, PasswordVerifier, SaltString},
    Argon2,
};
use axum::http::{HeaderMap, HeaderValue};
use base64::Engine as _;
use hmac::{Hmac, Mac};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

type HmacSha256 = Hmac<Sha256>;

pub const SESSION_COOKIE_NAME: &str = "saturn_session";
const SESSION_TTL_SECS: u64 = 60 * 60 * 24 * 30; // 30 days
const OIDC_STATE_TTL_SECS: u64 = 600; // 10 minutes

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LockType {
    None,
    Pin,
    Password,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProfileRecord {
    pub id: String,
    pub name: String,
    pub avatar_color: String,
    #[serde(default)]
    pub avatar_url: Option<String>,
    pub is_admin: bool,
    pub lock_type: LockType,
    #[serde(default)]
    pub secret_hash: Option<String>,
    #[serde(default)]
    pub oidc_sub: Option<String>,
    #[serde(default)]
    pub oidc_email: Option<String>,
    pub created_at: u64,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PublicProfile {
    pub id: String,
    pub name: String,
    pub avatar_color: String,
    pub avatar_url: Option<String>,
    pub is_admin: bool,
    pub lock_type: LockType,
    pub is_oidc: bool,
    pub oidc_email: Option<String>,
}

impl From<&ProfileRecord> for PublicProfile {
    fn from(p: &ProfileRecord) -> Self {
        Self {
            id: p.id.clone(),
            name: p.name.clone(),
            avatar_color: p.avatar_color.clone(),
            avatar_url: p.avatar_url.clone(),
            is_admin: p.is_admin,
            lock_type: p.lock_type.clone(),
            is_oidc: p.oidc_sub.is_some(),
            oidc_email: p.oidc_email.clone(),
        }
    }
}

#[derive(Clone, Debug)]
pub struct OidcConfig {
    pub issuer_url: String,
    pub client_id: String,
    pub client_secret: Option<String>,
    pub display_name: String,
    pub scopes: String,
    pub redirect_uri: Option<String>,
}

impl OidcConfig {
    pub fn from_env() -> Option<Self> {
        let issuer = std::env::var("OIDC_ISSUER_URL")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())?;
        let client_id = std::env::var("OIDC_CLIENT_ID")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())?;
        let client_secret = std::env::var("OIDC_CLIENT_SECRET")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let display_name = std::env::var("OIDC_DISPLAY_NAME")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "SSO".to_string());
        let scopes = std::env::var("OIDC_SCOPES")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "openid profile email".to_string());
        let redirect_uri = std::env::var("OIDC_REDIRECT_URI")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        Some(Self {
            issuer_url: issuer,
            client_id,
            client_secret,
            display_name,
            scopes,
            redirect_uri,
        })
    }
}

#[derive(Clone, Debug, Deserialize)]
pub struct OidcDiscoveryDoc {
    pub authorization_endpoint: String,
    pub token_endpoint: String,
    #[serde(default)]
    pub userinfo_endpoint: Option<String>,
}

#[derive(Clone, Debug)]
pub struct OidcPendingAuth {
    pub code_verifier: String,
    pub redirect_uri: String,
    pub expires_at: u64,
}

#[derive(Default)]
pub struct OidcRuntime {
    pub discovery: Option<OidcDiscoveryDoc>,
    pub pending: HashMap<String, OidcPendingAuth>,
}

impl OidcRuntime {
    pub fn prune_expired(&mut self) {
        let now = unix_now();
        self.pending.retain(|_, v| v.expires_at > now);
    }
}

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub fn random_hex(num_bytes: usize) -> String {
    let mut buf = vec![0u8; num_bytes];
    rand::rngs::OsRng.fill_bytes(&mut buf);
    hex::encode(buf)
}

pub fn random_urlsafe(num_bytes: usize) -> String {
    let mut buf = vec![0u8; num_bytes];
    rand::rngs::OsRng.fill_bytes(&mut buf);
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(buf)
}

pub fn pkce_s256_challenge(verifier: &str) -> String {
    let digest = Sha256::digest(verifier.as_bytes());
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(digest)
}

pub fn hash_secret(secret: &str) -> Result<String, String> {
    let salt = SaltString::generate(&mut rand::rngs::OsRng);
    Argon2::default()
        .hash_password(secret.as_bytes(), &salt)
        .map(|h| h.to_string())
        .map_err(|e| format!("Password hash error: {e}"))
}

pub fn verify_secret(secret: &str, phc_hash: &str) -> bool {
    let Ok(parsed) = PasswordHash::new(phc_hash) else {
        return false;
    };
    Argon2::default()
        .verify_password(secret.as_bytes(), &parsed)
        .is_ok()
}

pub async fn load_or_create_session_secret(data_dir: &Path) -> Vec<u8> {
    if let Ok(env_secret) = std::env::var("SATURN_SESSION_SECRET") {
        let trimmed = env_secret.trim();
        if trimmed.len() >= 16 {
            return trimmed.as_bytes().to_vec();
        }
    }
    let key_path = data_dir.join("auth_secret.key");
    if let Ok(existing) = tokio::fs::read_to_string(&key_path).await {
        if let Ok(bytes) = hex::decode(existing.trim()) {
            if bytes.len() >= 32 {
                return bytes;
            }
        }
    }
    let generated = random_hex(32);
    let _ = tokio::fs::write(&key_path, &generated).await;
    hex::decode(&generated).unwrap_or_else(|_| generated.into_bytes())
}

pub fn sign_session_token(profile_id: &str, secret: &[u8]) -> String {
    let exp = unix_now() + SESSION_TTL_SECS;
    let payload = format!("{profile_id}.{exp}");
    let mut mac = HmacSha256::new_from_slice(secret).expect("HMAC key");
    mac.update(payload.as_bytes());
    let sig = hex::encode(mac.finalize().into_bytes());
    format!("{payload}.{sig}")
}

pub fn verify_session_token(token: &str, secret: &[u8]) -> Option<String> {
    let mut parts = token.splitn(3, '.');
    let profile_id = parts.next()?;
    let exp_str = parts.next()?;
    let sig_hex = parts.next()?;
    if profile_id.is_empty() || exp_str.is_empty() || sig_hex.is_empty() {
        return None;
    }
    let exp: u64 = exp_str.parse().ok()?;
    if exp <= unix_now() {
        return None;
    }
    let sig_bytes = hex::decode(sig_hex).ok()?;
    let payload = format!("{profile_id}.{exp_str}");
    let mut mac = HmacSha256::new_from_slice(secret).ok()?;
    mac.update(payload.as_bytes());
    mac.verify_slice(&sig_bytes).ok()?;
    Some(profile_id.to_string())
}

pub fn extract_cookie(headers: &HeaderMap, name: &str) -> Option<String> {
    for raw in headers.get_all("cookie") {
        let Ok(s) = raw.to_str() else { continue };
        for part in s.split(';') {
            let trimmed = part.trim();
            if let Some((k, v)) = trimmed.split_once('=') {
                if k.trim() == name {
                    return Some(v.trim().to_string());
                }
            }
        }
    }
    None
}

pub fn is_https_request(headers: &HeaderMap, force_secure: bool) -> bool {
    if force_secure {
        return true;
    }
    headers
        .get("x-forwarded-proto")
        .and_then(|v| v.to_str().ok())
        .map(|s| s.eq_ignore_ascii_case("https"))
        .unwrap_or(false)
}

pub fn build_session_cookie(token: &str, secure: bool) -> HeaderValue {
    let secure_attr = if secure { "; Secure" } else { "" };
    let val = format!(
        "{SESSION_COOKIE_NAME}={token}; Path=/; HttpOnly; SameSite=Lax; Max-Age={SESSION_TTL_SECS}{secure_attr}"
    );
    HeaderValue::from_str(&val).expect("valid set-cookie header")
}

pub fn build_clear_session_cookie(secure: bool) -> HeaderValue {
    let secure_attr = if secure { "; Secure" } else { "" };
    let val = format!(
        "{SESSION_COOKIE_NAME}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0{secure_attr}"
    );
    HeaderValue::from_str(&val).expect("valid clear-cookie header")
}

pub fn profiles_file_path(data_dir: &Path) -> PathBuf {
    data_dir.join("profiles.json")
}

pub fn profile_dir(data_dir: &Path, profile_id: &str) -> PathBuf {
    data_dir.join("profiles").join(profile_id)
}

pub async fn load_profiles(data_dir: &Path) -> Vec<ProfileRecord> {
    let path = profiles_file_path(data_dir);
    match tokio::fs::read_to_string(&path).await {
        Ok(raw) => serde_json::from_str(&raw).unwrap_or_default(),
        Err(_) => Vec::new(),
    }
}

pub async fn save_profiles(data_dir: &Path, profiles: &[ProfileRecord]) -> Result<(), String> {
    let path = profiles_file_path(data_dir);
    let tmp = data_dir.join("profiles.json.tmp");
    let json = serde_json::to_string_pretty(profiles).map_err(|e| e.to_string())?;
    tokio::fs::write(&tmp, json)
        .await
        .map_err(|e| e.to_string())?;
    tokio::fs::rename(&tmp, &path)
        .await
        .map_err(|e| e.to_string())?;
    Ok(())
}

/// Migrates legacy single-user `data_dir/<key>.json` files into the first created profile.
pub async fn migrate_legacy_state_if_present(data_dir: &Path, profile_id: &str) {
    let dst_dir = profile_dir(data_dir, profile_id);
    if tokio::fs::create_dir_all(&dst_dir).await.is_err() {
        return;
    }
    let Ok(mut entries) = tokio::fs::read_dir(data_dir).await else {
        return;
    };
    while let Ok(Some(entry)) = entries.next_entry().await {
        let path = entry.path();
        if path.extension().and_then(|s| s.to_str()) != Some("json") {
            continue;
        }
        let Some(file_name) = path.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        if file_name == "profiles.json" {
            continue;
        }
        let dst = dst_dir.join(file_name);
        if tokio::fs::metadata(&dst).await.is_err() {
            let _ = tokio::fs::copy(&path, &dst).await;
        }
    }
}

pub const AVATAR_PALETTE: &[&str] = &[
    "#D0BCFF", "#F2B8B5", "#80CBC4", "#FFCC80", "#90CAF9", "#CE93D8", "#A5D6A7", "#EF9A9A",
];

pub fn pick_avatar_color(index: usize) -> String {
    AVATAR_PALETTE[index % AVATAR_PALETTE.len()].to_string()
}

pub fn decode_jwt_payload(jwt: &str) -> Option<serde_json::Value> {
    let payload_b64 = jwt.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload_b64)
        .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(payload_b64))
        .ok()?;
    serde_json::from_slice(&bytes).ok()
}

pub fn default_oidc_state_expiry() -> u64 {
    unix_now() + OIDC_STATE_TTL_SECS
}
