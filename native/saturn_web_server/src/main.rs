mod blowfish;

use axum::{
    body::Body,
    extract::{Path as AxumPath, Query, Request, State},
    http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode},
    response::{IntoResponse, Response},
    routing::{any, get},
    Json, Router,
};
use base64::Engine as _;
use blowfish::{StreamingDeezerDecryptor, DEEZER_STRIPE_SIZE};
use bytes::Bytes;
use futures_util::StreamExt;
use reqwest::Client;
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio::sync::Mutex;
use tower_http::{
    cors::CorsLayer,
    services::{ServeDir, ServeFile},
    trace::TraceLayer,
};
use tracing::{info, warn};
use url::Url;

#[derive(Clone)]
struct AppState {
    client: Client,
    stream_client: Client,
    data_dir: PathBuf,
    shared_mode: bool,
    state_lock: Arc<Mutex<()>>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ConfigResponse {
    shared_mode: bool,
    version: &'static str,
    proxy_path: &'static str,
    stream_path: &'static str,
}

#[derive(Deserialize)]
struct ProxyQuery {
    url: String,
}

#[derive(Deserialize)]
struct StreamQuery {
    url: String,
    /// Optional Deezer Blowfish key (16-byte ASCII or 32-char hex)
    bf_key: Option<String>,
    /// Optional base64url-encoded JSON map of upstream request headers
    h: Option<String>,
    /// Optional fallback Content-Type
    ct: Option<String>,
}

fn env_bool(name: &str, default: bool) -> bool {
    match std::env::var(name) {
        Ok(v) => matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        ),
        Err(_) => default,
    }
}

fn validate_upstream_url(raw: &str) -> Result<Url, (StatusCode, String)> {
    let parsed = Url::parse(raw)
        .map_err(|e| (StatusCode::BAD_REQUEST, format!("Invalid target url: {e}")))?;
    match parsed.scheme() {
        "http" | "https" => Ok(parsed),
        other => Err((
            StatusCode::BAD_REQUEST,
            format!("Unsupported URL scheme: {other}"),
        )),
    }
}

fn is_valid_state_key(key: &str) -> bool {
    !key.is_empty()
        && key.len() <= 64
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn parse_range_header(range: &str) -> Option<(u64, Option<u64>)> {
    let trimmed = range.trim();
    let rest = trimmed.strip_prefix("bytes=")?;
    // Only handle single-range requests
    let first = rest.split(',').next()?.trim();
    let (start_s, end_s) = first.split_once('-')?;
    if start_s.is_empty() {
        return None;
    }
    let start = start_s.parse::<u64>().ok()?;
    let end = if end_s.is_empty() {
        None
    } else {
        Some(end_s.parse::<u64>().ok()?)
    };
    Some((start, end))
}

fn parse_content_range_total(cr: &str) -> Option<u64> {
    let (_, total_s) = cr.rsplit_once('/')?;
    if total_s == "*" {
        return None;
    }
    total_s.trim().parse::<u64>().ok()
}

fn decode_blowfish_key(raw: &str) -> Result<Vec<u8>, String> {
    let trimmed = raw.trim();
    if trimmed.len() == 16 {
        return Ok(trimmed.as_bytes().to_vec());
    }
    if trimmed.len() == 32 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        let mut out = Vec::with_capacity(16);
        for i in (0..32).step_by(2) {
            let byte = u8::from_str_radix(&trimmed[i..i + 2], 16)
                .map_err(|e| format!("Invalid hex bf_key: {e}"))?;
            out.push(byte);
        }
        return Ok(out);
    }
    Ok(trimmed.as_bytes().to_vec())
}

async fn seed_env_credentials(data_dir: &Path) {
    let Ok(arl) = std::env::var("SATURN_DEEZER_ARL") else {
        return;
    };
    let arl = arl.trim().to_string();
    if arl.is_empty() {
        return;
    }
    let settings_path = data_dir.join("settings.json");
    let mut doc: serde_json::Value = match tokio::fs::read_to_string(&settings_path).await {
        Ok(raw) => serde_json::from_str(&raw).unwrap_or_else(|_| serde_json::json!({})),
        Err(_) => serde_json::json!({}),
    };
    if let Some(obj) = doc.as_object_mut() {
        let needs_seed = obj
            .get("arl")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().is_empty())
            .unwrap_or(true);
        if needs_seed {
            obj.insert("arl".to_string(), serde_json::Value::String(arl));
            if let Ok(serialized) = serde_json::to_string_pretty(&doc) {
                let tmp = data_dir.join("settings.json.tmp");
                if tokio::fs::write(&tmp, serialized).await.is_ok() {
                    let _ = tokio::fs::rename(&tmp, &settings_path).await;
                    info!("Seeded SATURN_DEEZER_ARL into {}", settings_path.display());
                }
            }
        }
    }
}

async fn health_handler() -> impl IntoResponse {
    Json(serde_json::json!({ "status": "ok" }))
}

async fn config_handler(State(state): State<AppState>) -> impl IntoResponse {
    Json(ConfigResponse {
        shared_mode: state.shared_mode,
        version: env!("CARGO_PKG_VERSION"),
        proxy_path: "/api/proxy",
        stream_path: "/api/stream",
    })
}

async fn get_all_state_handler(State(state): State<AppState>) -> impl IntoResponse {
    if !state.shared_mode {
        return (
            StatusCode::FORBIDDEN,
            Json(serde_json::json!({ "error": "Shared state mode is disabled" })),
        )
            .into_response();
    }

    let _guard = state.state_lock.lock().await;
    let mut map = serde_json::Map::new();
    if let Ok(mut entries) = tokio::fs::read_dir(&state.data_dir).await {
        while let Ok(Some(entry)) = entries.next_entry().await {
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) != Some("json") {
                continue;
            }
            let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            if !is_valid_state_key(stem) {
                continue;
            }
            if let Ok(raw) = tokio::fs::read_to_string(&path).await {
                map.insert(stem.to_string(), serde_json::Value::String(raw));
            }
        }
    }
    Json(serde_json::Value::Object(map)).into_response()
}

async fn get_state_key_handler(
    State(state): State<AppState>,
    AxumPath(key): AxumPath<String>,
) -> impl IntoResponse {
    if !state.shared_mode {
        return (StatusCode::FORBIDDEN, "Shared state mode is disabled").into_response();
    }
    if !is_valid_state_key(&key) {
        return (StatusCode::BAD_REQUEST, "Invalid state key").into_response();
    }
    let _guard = state.state_lock.lock().await;
    let path = state.data_dir.join(format!("{key}.json"));
    match tokio::fs::read(&path).await {
        Ok(bytes) => Response::builder()
            .status(StatusCode::OK)
            .header("content-type", "application/json; charset=utf-8")
            .header("cache-control", "no-store")
            .body(Body::from(bytes))
            .unwrap(),
        Err(_) => StatusCode::NOT_FOUND.into_response(),
    }
}

async fn put_state_key_handler(
    State(state): State<AppState>,
    AxumPath(key): AxumPath<String>,
    body: Bytes,
) -> impl IntoResponse {
    if !state.shared_mode {
        return (StatusCode::FORBIDDEN, "Shared state mode is disabled").into_response();
    }
    if !is_valid_state_key(&key) {
        return (StatusCode::BAD_REQUEST, "Invalid state key").into_response();
    }
    // Cap individual state blobs at 32 MiB to prevent accidental runaway writes.
    if body.len() > 32 * 1024 * 1024 {
        return (StatusCode::PAYLOAD_TOO_LARGE, "State payload too large").into_response();
    }

    let _guard = state.state_lock.lock().await;
    if let Err(e) = tokio::fs::create_dir_all(&state.data_dir).await {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("Failed to create data dir: {e}"),
        )
            .into_response();
    }
    let path = state.data_dir.join(format!("{key}.json"));
    let tmp_path = state.data_dir.join(format!("{key}.json.tmp"));
    if let Err(e) = tokio::fs::write(&tmp_path, &body).await {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("Failed to write state: {e}"),
        )
            .into_response();
    }
    if let Err(e) = tokio::fs::rename(&tmp_path, &path).await {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("Failed to commit state: {e}"),
        )
            .into_response();
    }
    StatusCode::NO_CONTENT.into_response()
}

async fn delete_state_key_handler(
    State(state): State<AppState>,
    AxumPath(key): AxumPath<String>,
) -> impl IntoResponse {
    if !state.shared_mode {
        return (StatusCode::FORBIDDEN, "Shared state mode is disabled").into_response();
    }
    if !is_valid_state_key(&key) {
        return (StatusCode::BAD_REQUEST, "Invalid state key").into_response();
    }
    let _guard = state.state_lock.lock().await;
    let path = state.data_dir.join(format!("{key}.json"));
    let _ = tokio::fs::remove_file(&path).await;
    StatusCode::NO_CONTENT.into_response()
}

async fn proxy_handler(
    State(state): State<AppState>,
    Query(query): Query<ProxyQuery>,
    req: Request,
) -> Response {
    let target = match validate_upstream_url(&query.url) {
        Ok(u) => u,
        Err((code, msg)) => return (code, msg).into_response(),
    };

    let method = req.method().clone();
    let req_headers = req.headers().clone();

    let body_bytes = match axum::body::to_bytes(req.into_body(), 64 * 1024 * 1024).await {
        Ok(b) => b,
        Err(e) => return (StatusCode::BAD_REQUEST, format!("Body read error: {e}")).into_response(),
    };

    let mut upstream_req = state.client.request(method, target);

    // Forward selected safe headers from browser request first
    for name in [
        "content-type",
        "accept",
        "accept-language",
        "range",
        "if-none-match",
        "if-modified-since",
        "authorization",
    ] {
        if let Some(val) = req_headers.get(name) {
            upstream_req = upstream_req.header(name, val.clone());
        }
    }

    // Apply custom headers packed into X-Saturn-Headers (JSON map), overriding browser defaults
    if let Some(packed) = req_headers.get("x-saturn-headers") {
        if let Ok(packed_str) = packed.to_str() {
            if let Ok(map) = serde_json::from_str::<HashMap<String, String>>(packed_str) {
                for (k, v) in map {
                    let lower = k.to_ascii_lowercase();
                    if matches!(
                        lower.as_str(),
                        "host" | "connection" | "content-length" | "transfer-encoding" | "accept-encoding"
                    ) {
                        continue;
                    }
                    if let (Ok(hn), Ok(hv)) = (
                        HeaderName::from_bytes(k.as_bytes()),
                        HeaderValue::from_str(&v),
                    ) {
                        upstream_req = upstream_req.header(hn, hv);
                    }
                }
            }
        }
    }

    if !body_bytes.is_empty() {
        upstream_req = upstream_req.body(body_bytes);
    }

    let upstream_resp = match upstream_req.send().await {
        Ok(r) => r,
        Err(e) => {
            warn!("Proxy upstream error for {}: {e}", query.url);
            return (
                StatusCode::BAD_GATEWAY,
                format!("Upstream request failed: {e}"),
            )
                .into_response();
        }
    };

    let status = upstream_resp.status();
    let mut resp_builder = Response::builder().status(status);
    let mut set_cookies: Vec<String> = Vec::new();

    for (name, val) in upstream_resp.headers() {
        let lower = name.as_str().to_ascii_lowercase();
        if lower == "set-cookie" {
            if let Ok(s) = val.to_str() {
                set_cookies.push(s.to_string());
            }
            continue;
        }
        if matches!(
            lower.as_str(),
            "transfer-encoding"
                | "connection"
                | "keep-alive"
                | "content-encoding"
                | "content-length"
                | "access-control-allow-origin"
                | "access-control-allow-credentials"
                | "strict-transport-security"
                | "content-security-policy"
        ) {
            continue;
        }
        resp_builder = resp_builder.header(name, val);
    }

    if !set_cookies.is_empty() {
        if let Ok(json) = serde_json::to_string(&set_cookies) {
            if let Ok(hv) = HeaderValue::from_str(&json) {
                resp_builder = resp_builder.header("x-saturn-set-cookie", hv);
            }
        }
    }

    let stream = upstream_resp
        .bytes_stream()
        .map(|res| res.map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e)));

    resp_builder
        .body(Body::from_stream(stream))
        .unwrap_or_else(|e| {
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("Response build error: {e}"),
            )
                .into_response()
        })
}

async fn stream_handler(
    State(state): State<AppState>,
    Query(query): Query<StreamQuery>,
    method: Method,
    req_headers: HeaderMap,
) -> Response {
    let target = match validate_upstream_url(&query.url) {
        Ok(u) => u,
        Err((code, msg)) => return (code, msg).into_response(),
    };

    let mut custom_headers: HashMap<String, String> = HashMap::new();
    if let Some(ref encoded) = query.h {
        if let Ok(decoded) = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(encoded)
            .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(encoded))
        {
            if let Ok(map) = serde_json::from_slice::<HashMap<String, String>>(&decoded) {
                custom_headers = map;
            }
        }
    }

    let incoming_range = req_headers
        .get("range")
        .and_then(|v| v.to_str().ok())
        .map(|s| s.to_string());

    // Plain passthrough streaming (no Blowfish decryption)
    let Some(ref bf_key_raw) = query.bf_key.filter(|s| !s.trim().is_empty()) else {
        let mut upstream = state.stream_client.request(method, target);
        for (k, v) in custom_headers {
            let lower = k.to_ascii_lowercase();
            if matches!(lower.as_str(), "host" | "connection" | "accept-encoding") {
                continue;
            }
            if let (Ok(hn), Ok(hv)) = (
                HeaderName::from_bytes(k.as_bytes()),
                HeaderValue::from_str(&v),
            ) {
                upstream = upstream.header(hn, hv);
            }
        }
        if let Some(range) = incoming_range {
            upstream = upstream.header("range", range);
        }

        let resp = match upstream.send().await {
            Ok(r) => r,
            Err(e) => {
                return (StatusCode::BAD_GATEWAY, format!("Stream upstream error: {e}"))
                    .into_response()
            }
        };

        let status = resp.status();
        let mut builder = Response::builder()
            .status(status)
            .header("accept-ranges", "bytes");
        let mut has_ct = false;
        for (name, val) in resp.headers() {
            let lower = name.as_str().to_ascii_lowercase();
            if lower == "content-type" {
                has_ct = true;
            }
            if matches!(
                lower.as_str(),
                "content-type" | "content-length" | "content-range" | "etag" | "last-modified"
            ) {
                builder = builder.header(name, val);
            }
        }
        if !has_ct {
            if let Some(ref ct) = query.ct {
                builder = builder.header("content-type", ct.as_str());
            }
        }

        let stream = resp
            .bytes_stream()
            .map(|res| res.map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e)));
        return builder.body(Body::from_stream(stream)).unwrap();
    };

    // Deezer Blowfish-CBC on-the-fly decrypting stream with arbitrary HTTP Range support
    let bf_key = match decode_blowfish_key(bf_key_raw) {
        Ok(k) => k,
        Err(e) => return (StatusCode::BAD_REQUEST, e).into_response(),
    };

    let parsed_range = incoming_range.as_deref().and_then(parse_range_header);
    let (req_start, req_end) = parsed_range.unwrap_or((0, None));
    let aligned_start = (req_start / DEEZER_STRIPE_SIZE as u64) * DEEZER_STRIPE_SIZE as u64;
    let skip_prefix = (req_start - aligned_start) as usize;

    let mut upstream = state.stream_client.request(method.clone(), target);
    for (k, v) in custom_headers {
        let lower = k.to_ascii_lowercase();
        if matches!(lower.as_str(), "host" | "connection" | "accept-encoding" | "range") {
            continue;
        }
        if let (Ok(hn), Ok(hv)) = (
            HeaderName::from_bytes(k.as_bytes()),
            HeaderValue::from_str(&v),
        ) {
            upstream = upstream.header(hn, hv);
        }
    }

    if parsed_range.is_some() {
        // Align end up to stripe boundary if a finite end was requested so the last stripe decrypts cleanly
        let upstream_range = match req_end {
            Some(end) => {
                let aligned_end =
                    ((end / DEEZER_STRIPE_SIZE as u64) + 1) * DEEZER_STRIPE_SIZE as u64 - 1;
                format!("bytes={aligned_start}-{aligned_end}")
            }
            None => format!("bytes={aligned_start}-"),
        };
        upstream = upstream.header("range", upstream_range);
    }

    let resp = match upstream.send().await {
        Ok(r) => r,
        Err(e) => {
            return (StatusCode::BAD_GATEWAY, format!("Deezer stream error: {e}")).into_response()
        }
    };

    if !resp.status().is_success() {
        return (resp.status(), "Upstream stream rejected request").into_response();
    }

    // Determine total file length from Content-Range or Content-Length
    let total_len: Option<u64> = resp
        .headers()
        .get("content-range")
        .and_then(|v| v.to_str().ok())
        .and_then(parse_content_range_total)
        .or_else(|| {
            if parsed_range.is_none() || aligned_start == 0 {
                resp.content_length()
            } else {
                None
            }
        });

    let content_type = query
        .ct
        .clone()
        .or_else(|| {
            resp.headers()
                .get("content-type")
                .and_then(|v| v.to_str().ok())
                .map(|s| s.to_string())
        })
        .unwrap_or_else(|| "audio/mpeg".to_string());

    let mut builder = Response::builder()
        .header("content-type", content_type)
        .header("accept-ranges", "bytes");

    let max_emit: Option<u64> = if let Some((start, opt_end)) = parsed_range {
        if let Some(total) = total_len {
            let actual_end = opt_end
                .map(|e| e.min(total.saturating_sub(1)))
                .unwrap_or_else(|| total.saturating_sub(1));
            if start > actual_end || start >= total {
                return (
                    StatusCode::RANGE_NOT_SATISFIABLE,
                    [("content-range", format!("bytes */{total}"))],
                )
                    .into_response();
            }
            let len = actual_end - start + 1;
            builder = builder
                .status(StatusCode::PARTIAL_CONTENT)
                .header("content-length", len.to_string())
                .header("content-range", format!("bytes {start}-{actual_end}/{total}"));
            Some(len)
        } else {
            builder = builder.status(StatusCode::OK);
            None
        }
    } else {
        builder = builder.status(StatusCode::OK);
        if let Some(total) = total_len {
            builder = builder.header("content-length", total.to_string());
        }
        None
    };

    if method == Method::HEAD {
        return builder.body(Body::empty()).unwrap();
    }

    let upstream_stream = resp.bytes_stream();
    let decryptor = StreamingDeezerDecryptor::new(bf_key, aligned_start, skip_prefix);
    let body_stream = futures_util::stream::unfold(
        (upstream_stream, decryptor, max_emit, false),
        |(mut upstream, mut dec, mut remaining, done)| async move {
            if done {
                return None;
            }
            loop {
                if let Some(0) = remaining {
                    return None;
                }
                match upstream.next().await {
                    Some(Ok(chunk)) => {
                        match dec.push(&chunk) {
                            Ok(mut plain) => {
                                if plain.is_empty() {
                                    continue;
                                }
                                if let Some(rem) = remaining.as_mut() {
                                    if (plain.len() as u64) > *rem {
                                        plain.truncate(*rem as usize);
                                    }
                                    *rem -= plain.len() as u64;
                                }
                                return Some((
                                    Ok::<Bytes, std::io::Error>(Bytes::from(plain)),
                                    (upstream, dec, remaining, false),
                                ));
                            }
                            Err(e) => {
                                return Some((
                                    Err(std::io::Error::new(std::io::ErrorKind::InvalidData, e)),
                                    (upstream, dec, remaining, true),
                                ));
                            }
                        }
                    }
                    Some(Err(e)) => {
                        return Some((
                            Err(std::io::Error::new(std::io::ErrorKind::Other, e)),
                            (upstream, dec, remaining, true),
                        ));
                    }
                    None => {
                        let mut tail = dec.finish();
                        if tail.is_empty() {
                            return None;
                        }
                        if let Some(rem) = remaining.as_mut() {
                            if (tail.len() as u64) > *rem {
                                tail.truncate(*rem as usize);
                            }
                            *rem -= tail.len() as u64;
                        }
                        if tail.is_empty() {
                            return None;
                        }
                        return Some((
                            Ok::<Bytes, std::io::Error>(Bytes::from(tail)),
                            (upstream, dec, remaining, true),
                        ));
                    }
                }
            }
        },
    );

    builder.body(Body::from_stream(body_stream)).unwrap()
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "saturn_web_server=info,tower_http=info".into()),
        )
        .init();

    let host = std::env::var("SATURN_HOST").unwrap_or_else(|_| "0.0.0.0".to_string());
    let port: u16 = std::env::var("SATURN_PORT")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(8080);
    let web_dir = PathBuf::from(
        std::env::var("SATURN_WEB_DIR").unwrap_or_else(|_| "./build/web".to_string()),
    );
    let data_dir = PathBuf::from(
        std::env::var("SATURN_DATA_DIR").unwrap_or_else(|_| "./saturn_web_data".to_string()),
    );
    let shared_mode = env_bool("SATURN_SHARED_MODE", true);

    if let Err(e) = tokio::fs::create_dir_all(&data_dir).await {
        warn!("Could not create data dir {}: {e}", data_dir.display());
    }
    if shared_mode {
        seed_env_credentials(&data_dir).await;
    }

    let client = Client::builder()
        .redirect(reqwest::redirect::Policy::limited(10))
        .build()
        .expect("Failed to build reqwest client");

    let stream_client = Client::builder()
        .redirect(reqwest::redirect::Policy::limited(10))
        .no_gzip()
        .no_brotli()
        .no_deflate()
        .build()
        .expect("Failed to build streaming reqwest client");

    let state = AppState {
        client,
        stream_client,
        data_dir: data_dir.clone(),
        shared_mode,
        state_lock: Arc::new(Mutex::new(())),
    };

    let index_file = web_dir.join("index.html");
    let static_service = ServeDir::new(&web_dir).fallback(ServeFile::new(index_file));

    let app = Router::new()
        .route("/api/health", get(health_handler))
        .route("/api/config", get(config_handler))
        .route("/api/state", get(get_all_state_handler))
        .route(
            "/api/state/{key}",
            get(get_state_key_handler)
                .put(put_state_key_handler)
                .delete(delete_state_key_handler),
        )
        .route("/api/proxy", any(proxy_handler))
        .route("/api/stream", get(stream_handler).head(stream_handler))
        .fallback_service(static_service)
        .layer(CorsLayer::permissive())
        .layer(TraceLayer::new_for_http())
        .with_state(state);

    let addr: SocketAddr = format!("{host}:{port}")
        .parse()
        .expect("Invalid SATURN_HOST / SATURN_PORT");
    info!(
        "Saturn Web Server listening on http://{addr} (web_dir={}, data_dir={}, shared_mode={})",
        web_dir.display(),
        data_dir.display(),
        shared_mode
    );

    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .expect("Failed to bind listener");
    axum::serve(listener, app).await.expect("Server failed");
}
