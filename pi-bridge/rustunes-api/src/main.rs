//! rustunes-api — server HTTP per inviare musica alla libreria Musica
//! dell'iPhone tramite rustunes (Wi-Fi, dopo pairing USB iniziale).
//!
//! Endpoint:
//!   GET  /api/sync/health              -> {"ok":true}
//!   GET  /api/sync/devices             -> `rustunes --wifi device list --json`
//!   POST /api/sync/files/{name}        -> upload file audio in MUSIC_DIR/inbox
//!   POST /api/sync                     -> avvia `rustunes --wifi push <dir>`
//!   GET  /api/sync/progress (WS)       -> streaming live dell'output rustunes
//!
//! Env:
//!   SYNC_TOKEN      (obbligatoria) bearer token condiviso con l'app
//!   MUSIC_DIR       (default /home/pi/music; file in inbox/ sotto)
//!   IPHONE_ADDR     (opzionale) IP Wi-Fi iPhone -> --wifi-address
//!   RUSTUNES_BIN    (default /usr/local/bin/rustunes)
//!   LISTEN_HOST     (default 0.0.0.0)
//!   LISTEN_PORT     (default 8787)

use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use axum::{
    Router,
    body::Body,
    extract::{Path, Query, State, WebSocketUpgrade},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Json, Response},
    routing::{get, post},
};
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{Mutex, broadcast};
use tower_http::services::ServeDir;

#[derive(Clone)]
struct AppState {
    token: Arc<String>,
    music_dir: PathBuf,
    rustunes: String,
    iphone_addr: Option<String>,
    running: Arc<AtomicBool>,
    last_run: Arc<Mutex<LastRun>>,
    output_buf: Arc<Mutex<String>>,
    progress_tx: broadcast::Sender<String>,
}

#[derive(Serialize, Clone)]
struct LastRun {
    status: String, // idle | running | success | failed
    output: String,
    rc: Option<i32>,
    started_at: Option<String>,
    finished_at: Option<String>,
}

impl Default for LastRun {
    fn default() -> Self {
        Self {
            status: "idle".into(),
            output: String::new(),
            rc: None,
            started_at: None,
            finished_at: None,
        }
    }
}

fn now_rfc3339() -> String {
    // Formato semplice senza dipendenze extra.
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format!("{}", secs)
}

fn check_auth(state: &AppState, headers: &HeaderMap) -> bool {
    headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .map(|v| v == format!("Bearer {}", state.token.as_str()))
        .unwrap_or(false)
}

fn unauthorized() -> Response {
    (StatusCode::UNAUTHORIZED, Json(json!({"error": "unauthorized"}))).into_response()
}

async fn health(State(s): State<AppState>) -> Json<Value> {
    Json(json!({"ok": true}))
}

/// GET /api/sync/devices — lista i device visibili su Wi-Fi.
async fn devices(State(s): State<AppState>, headers: HeaderMap) -> Response {
    if !check_auth(&s, &headers) {
        return unauthorized();
    }
    let mut cmd = Command::new(&s.rustunes);
    cmd.arg("--wifi").args(["device", "list", "--json"])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    if let Some(ip) = &s.iphone_addr {
        cmd.arg("--wifi-address").arg(ip);
    }
    match tokio::time::timeout(std::time::Duration::from_secs(45), cmd.output()).await {
        Ok(Ok(out)) => {
            let stdout = String::from_utf8_lossy(&out.stdout).to_string();
            let stderr = String::from_utf8_lossy(&out.stderr).to_string();
            // Prova a parsare come JSON, altrimenti restituisce testo.
            let parsed: Value = serde_json::from_str(stdout.trim())
                .unwrap_or_else(|_| json!({"raw": stdout, "stderr": stderr}));
            Json(json!({"devices": parsed, "rc": out.status.code()})).into_response()
        }
        Ok(Err(e)) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"error": format!("spawn: {e}")})),
        )
            .into_response(),
        Err(_) => (
            StatusCode::GATEWAY_TIMEOUT,
            Json(json!({"error": "timeout device list"})),
        )
            .into_response(),
    }
}

/// POST /api/sync/files/{name} — salva il body su MUSIC_DIR/inbox/<name>.
async fn upload_file(
    State(s): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
    body: Body,
) -> Response {
    if !check_auth(&s, &headers) {
        return unauthorized();
    }
    // Sanitizza il nome: niente path traversal.
    let safe: String = name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | ' ' | '(' | ')' | '[' | ']') {
                c
            } else {
                '_'
            }
        })
        .collect();
    if safe.is_empty() || safe == "." || safe == ".." {
        return (StatusCode::BAD_REQUEST, Json(json!({"error": "invalid name"})))
            .into_response();
    }
    let dir = s.music_dir.join("inbox");
    if let Err(e) = tokio::fs::create_dir_all(&dir).await {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"error": format!("mkdir: {e}")})),
        )
            .into_response();
    }
    let path = dir.join(&safe);
    let mut file = match tokio::fs::File::create(&path).await {
        Ok(f) => f,
        Err(e) => {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({"error": format!("create: {e}")})),
            )
                .into_response()
        }
    };
    let mut stream = body.into_data_stream();
    use futures_util::TryStreamExt;
    let mut written = 0u64;
    loop {
        match stream.try_next().await {
            Ok(Some(chunk)) => {
                if let Err(e) = file.write_all(&chunk).await {
                    let _ = tokio::fs::remove_file(&path).await;
                    return (
                        StatusCode::INTERNAL_SERVER_ERROR,
                        Json(json!({"error": format!("write: {e}")})),
                    )
                        .into_response();
                }
                written += chunk.len() as u64;
            }
            Ok(None) => break,
            Err(e) => {
                let _ = tokio::fs::remove_file(&path).await;
                return (
                    StatusCode::BAD_REQUEST,
                    Json(json!({"error": format!("body: {e}")})),
                )
                    .into_response();
            }
        }
    }
    let _ = file.flush().await;
    Json(json!({"ok": true, "file": safe, "bytes": written})).into_response()
}

/// POST /api/sync — avvia `rustunes --wifi push <inbox>` e streamma
/// l'output su /api/sync/progress. Ritorna subito {"started":true}.
async fn run_sync(State(s): State<AppState>, headers: HeaderMap) -> Response {
    if !check_auth(&s, &headers) {
        return unauthorized();
    }
    if s.running.swap(true, Ordering::SeqCst) {
        return (
            StatusCode::CONFLICT,
            Json(json!({"error": "sync già in corso", "status": "running"})),
        )
            .into_response();
    }

    let dir = s.music_dir.join("inbox");
    let mut cmd = Command::new(&s.rustunes);
    cmd.arg("--wifi");
    if let Some(ip) = &s.iphone_addr {
        cmd.arg("--wifi-address").arg(ip);
    }
    cmd.arg("push").arg(&dir)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            s.running.store(false, Ordering::SeqCst);
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({"error": format!("spawn rustunes: {e}")})),
            )
                .into_response();
        }
    };

    // Stato iniziale
    {
        let mut last = s.last_run.lock().await;
        let mut buf = s.output_buf.lock().await;
        buf.clear();
        *last = LastRun {
            status: "running".into(),
            output: String::new(),
            rc: None,
            started_at: Some(now_rfc3339()),
            finished_at: None,
        };
    }
    let _ = s.progress_tx.send("__START__".to_string());

    // Legge stdout+stderr riga per riga: broadcast WS + buffer per /status.
    let tx = s.progress_tx.clone();
    let tx_err = tx.clone();
    let out_buf = s.output_buf.clone();
    let stdout = child.stdout.take().unwrap();
    let stderr = child.stderr.take().unwrap();
    let out_task = tokio::spawn(async move {
        let mut lines = BufReader::new(stdout).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let _ = tx.send(format!("[out] {line}"));
            let mut buf = out_buf.lock().await;
            buf.push_str(&line);
            buf.push('\n');
            if buf.len() > 65536 {
                let cut = buf.len() - 32768;
                buf.drain(..cut);
            }
        }
    });
    let err_buf = s.output_buf.clone();
    let err_task = tokio::spawn(async move {
        let mut lines = BufReader::new(stderr).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let _ = tx_err.send(format!("[err] {line}"));
            let mut buf = err_buf.lock().await;
            buf.push_str(&line);
            buf.push('\n');
        }
    });

    // Attende la fine in background: lo stato finale arriva via WS/status.
    let state = s.clone();
    tokio::spawn(async move {
        let status = child.wait().await;
        let _ = out_task.await;
        let _ = err_task.await;
        let rc = status.ok().and_then(|s| s.code());
        let ok = rc == Some(0);
        let output = state.output_buf.lock().await.clone();
        let mut last = state.last_run.lock().await;
        last.status = if ok { "success" } else { "failed" }.into();
        last.output = output;
        last.rc = rc;
        last.finished_at = Some(now_rfc3339());
        state.running.store(false, Ordering::SeqCst);
        let _ = state.progress_tx.send(if ok {
            "__DONE__:success".to_string()
        } else {
            format!("__DONE__:failed:{}", rc.unwrap_or(-1))
        });
    });

    Json(json!({"started": true, "dir": dir})).into_response()
}

/// GET /api/sync/status — ultimo stato del run.
async fn status(State(s): State<AppState>, headers: HeaderMap) -> Response {
    if !check_auth(&s, &headers) {
        return unauthorized();
    }
    let last = s.last_run.lock().await.clone();
    Json(json!(last)).into_response()
}

// ---------------- Lora / Apple Music (amp-api) ----------------

/// Developer JWT pubblico del web player Apple Music (fallback).
const LORA_FALLBACK_JWT: &str = "eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiIsImtpZCI6IldlYlBsYXlLaWQifQ.eyJpc3MiOiJBTVBXZWJQbGF5IiwiaWF0IjoxNzkzOTAwNzA4LCJleHAiOjE3OTk5NDg3MDgsInJvb3RfaHR0cHNfb3JpZ2luIjpbImFwcGxlLmNvbSJdfQ.7L-PYJHjO8PpFdhKS-OSkf_snyFvg5cq-JDERUs_N_UcUX9Vk0kf1WLatgDeEvhB_Arg1b5Tl-99G1v6hUwH0A";
const LORA_CLIENT_VERSION: &str = "2646.4.0-external";
const LORA_STOREFRONT: &str = "it";

#[derive(Deserialize)]
struct LoraAuth {
    /// media-user-token catturato dalla webview del client (richiesto).
    media_user_token: String,
    /// Developer JWT: quello catturato dalla pagina, o omesso per fallback.
    developer_token: Option<String>,
}

#[derive(Deserialize)]
struct LoraSearch {
    #[serde(flatten)]
    auth: LoraAuth,
    term: String,
}

#[derive(Deserialize)]
struct LoraLibrary {
    #[serde(flatten)]
    auth: LoraAuth,
    /// id catalogo Apple Music (opzionale se c'è `query`).
    ids: Option<Vec<String>>,
    query: Option<String>,
}

fn lora_headers(auth: &LoraAuth) -> Vec<(&'static str, String)> {
    vec![
        (
            "authorization",
            format!(
                "Bearer {}",
                auth.developer_token
                    .clone()
                    .filter(|t| !t.is_empty())
                    .unwrap_or_else(|| LORA_FALLBACK_JWT.to_string())
            ),
        ),
        ("media-user-token", auth.media_user_token.clone()),
        ("x-apple-client-version", LORA_CLIENT_VERSION.to_string()),
        ("origin", "https://music.apple.com".to_string()),
    ]
}

async fn lora_http(
    method: reqwest::Method,
    url: String,
    auth: &LoraAuth,
    body: Option<Value>,
) -> Result<(u16, Value), String> {
    let client = reqwest::Client::new();
    let mut req = client.request(method, &url);
    for (k, v) in lora_headers(auth) {
        req = req.header(k, v);
    }
    if let Some(b) = body {
        req = req.json(&b);
    }
    let resp = req.send().await.map_err(|e| format!("http: {e}"))?;
    let status = resp.status().as_u16();
    let text = resp.text().await.map_err(|e| format!("body: {e}"))?;
    let json: Value = serde_json::from_str(&text).unwrap_or_else(|_| json!({"raw": text}));
    Ok((status, json))
}

/// POST /api/lora/search {media_user_token, developer_token?, term}
async fn lora_search(
    State(s): State<AppState>,
    headers: HeaderMap,
    Json(payload): Json<LoraSearch>,
) -> Response {
    if !check_auth(&s, &headers) {
        return unauthorized();
    }
    let q = urlencoding(&payload.term);
    let url = format!(
        "https://amp-api.music.apple.com/v1/catalog/{}/search?term={}&types=songs&limit=5&l={}",
        LORA_STOREFRONT, q, LORA_STOREFRONT
    );
    match lora_http(reqwest::Method::GET, url, &payload.auth, None).await {
        Ok((status, data)) => {
            // Semplifica: solo id/title/artist/album/artwork per ogni canzone.
            let mut songs = Vec::new();
            if let Some(results) = data
                .pointer("/results/songs/data")
                .and_then(|v| v.as_array())
            {
                for e in results {
                    let attrs = e.get("attributes").cloned().unwrap_or(json!({}));
                    songs.push(json!({
                        "id": e.get("id"),
                        "title": attrs.get("name"),
                        "artist": attrs.get("artistName"),
                        "album": attrs.get("albumName"),
                        "artwork": attrs.pointer("/artwork/url"),
                    }));
                }
            }
            Json(json!({"status": status, "songs": songs})).into_response()
        }
        Err(e) => (
            StatusCode::BAD_GATEWAY,
            Json(json!({"error": e})),
        )
            .into_response(),
    }
}

fn urlencoding(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.' | '~' | ' ') {
                if c == ' ' { "%20".to_string() } else { c.to_string() }
            } else {
                let mut buf = [0u8; 4];
                c.encode_utf8(&mut buf)
                    .bytes()
                    .map(|b| format!("%{b:02X}"))
                    .collect()
            }
        })
        .collect()
}

/// POST /api/lora/library {media_user_token, developer_token?, ids:[...]}
/// Aggiunge i brani catalogo alla libreria Apple Music dell'utente.
async fn lora_library(
    State(s): State<AppState>,
    headers: HeaderMap,
    Json(payload): Json<LoraLibrary>,
) -> Response {
    if !check_auth(&s, &headers) {
        return unauthorized();
    }
    // Se c'è `query` invece di `ids`: cerca e aggiunge il primo risultato.
    let ids: Vec<String> = match (&payload.ids, &payload.query) {
        (Some(ids), _) if !ids.is_empty() => ids.clone(),
        (_, Some(q)) => {
            // Cerca il primo risultato e usa il suo id.
            let qq = urlencoding(q);
            let url = format!(
                "https://amp-api.music.apple.com/v1/catalog/{}/search?term={}&types=songs&limit=1&l={}",
                LORA_STOREFRONT, qq, LORA_STOREFRONT
            );
            match lora_http(reqwest::Method::GET, url, &payload.auth, None).await {
                Ok((_, data)) => data
                    .pointer("/results/songs/data/0/id")
                    .and_then(|v| v.as_str())
                    .map(|id| vec![id.to_string()])
                    .unwrap_or_default(),
                Err(_) => Vec::new(),
            }
        }
        _ => Vec::new(),
    };
    if ids.is_empty() {
        return Json(json!({"status": 0, "added": 0, "error": "nessun brano"})).into_response();
    }
    let qs = ids
        .iter()
        .map(|id| format!("ids[songs]={id}"))
        .collect::<Vec<_>>()
        .join("&");
    let url = format!(
        "https://amp-api.music.apple.com/v1/me/library?{}&l={}",
        qs, LORA_STOREFRONT
    );
    match lora_http(reqwest::Method::POST, url, &payload.auth, None).await {
        Ok((status, data)) => Json(json!({
            "status": status,
            "added": if status == 200 || status == 202 { ids.len() } else { 0 },
            "data": data,
        }))
        .into_response(),
        Err(e) => (
            StatusCode::BAD_GATEWAY,
            Json(json!({"error": e})),
        )
            .into_response(),
    }
}

/// GET /api/sync/progress — WebSocket: streaming output rustunes.
async fn progress_ws(
    ws: WebSocketUpgrade,
    State(s): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if !check_auth(&s, &headers) {
        return unauthorized();
    }
    ws.on_upgrade(move |socket| handle_socket(socket, s))
}

async fn handle_socket(mut socket: axum::extract::ws::WebSocket, s: AppState) {
    let mut rx = s.progress_tx.subscribe();
    // Snapshot iniziale dello stato
    let last = s.last_run.lock().await.clone();
    let _ = socket
        .send(axum::extract::ws::Message::Text(
            json!({"type": "status", "data": last}).to_string().into(),
        ))
        .await;

    loop {
        match rx.recv().await {
            Ok(line) => {
                let msg = if line.starts_with("__DONE__:") {
                    json!({"type": "done", "data": line.trim_start_matches("__DONE__:")})
                } else if line == "__START__" {
                    json!({"type": "start"})
                } else {
                    json!({"type": "log", "data": line})
                };
                if socket
                    .send(axum::extract::ws::Message::Text(msg.to_string().into()))
                    .await
                    .is_err()
                {
                    break;
                }
            }
            Err(broadcast::error::RecvError::Lagged(_)) => continue,
            Err(_) => break,
        }
    }
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "rustunes_api=info".into()),
        )
        .init();

    let token = std::env::var("SYNC_TOKEN").expect("SYNC_TOKEN env richiesta");
    let music_dir = PathBuf::from(
        std::env::var("MUSIC_DIR").unwrap_or_else(|_| "/home/pi/music".into()),
    );
    let rustunes =
        std::env::var("RUSTUNES_BIN").unwrap_or_else(|_| "/usr/local/bin/rustunes".into());
    let iphone_addr = std::env::var("IPHONE_ADDR").ok().filter(|v| !v.is_empty());
    let host = std::env::var("LISTEN_HOST").unwrap_or_else(|_| "0.0.0.0".into());
    let port: u16 = std::env::var("LISTEN_PORT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(8787);

    let (tx, _) = broadcast::channel::<String>(256);
    let state = AppState {
        token: Arc::new(token),
        music_dir,
        rustunes,
        iphone_addr,
        running: Arc::new(AtomicBool::new(false)),
        last_run: Arc::new(Mutex::new(LastRun::default())),
        output_buf: Arc::new(Mutex::new(String::new())),
        progress_tx: tx,
    };

    let app = Router::new()
        .route("/api/sync/health", get(health))
        .route("/api/sync/devices", get(devices))
        .route("/api/sync/files/{name}", post(upload_file))
        .route("/api/sync", post(run_sync))
        .route("/api/sync/status", get(status))
        .route("/api/sync/progress", get(progress_ws))
        .route("/api/lora/search", post(lora_search))
        .route("/api/lora/library", post(lora_library))
        .nest_service("/music", ServeDir::new("/home/pi/music"));

    let listener = tokio::net::TcpListener::bind(format!("{host}:{port}"))
        .await
        .expect("bind");
    tracing::info!("rustunes-api in ascolto su {host}:{port}");
    axum::serve(listener, app.with_state(state)).await.unwrap();
}
