//! Ed25519-verified Server Endpoint Migration Engine (Client Side).
//!
//! Supports zero-reinstall hot migration for both pure-IP intranet deployments
//! and domain changes via three unified ticket sources:
//! 1. Heartbeat push (`POST /api/heartbeat` -> `endpoint_migration`)
//! 2. Same-VLAN LAN UDP signed broadcast discovery (on prolonged server outage)
//! 3. Optional static fallback anchor URL (`migration-anchor-url`)
//!
//! Security guarantees:
//! - Every ticket is verified with the pinned Ed25519 server public key
//!   (`CUSTOM_CLIENT_SIGNING_PUBKEY` for custom clients; server `key` otherwise)
//!   under a dedicated domain-separation prefix.
//! - Before switching, the client performs a live nonce challenge probe
//!   (`GET <new_api>/api/migration/ping?nonce=...`) proving the target IP is
//!   reachable AND holds the exact same `id_ed25519` private key.
//! - Persisted tickets (`endpoint_migration.json`) are re-verified on every cold
//!   start before populating `Config::MIGRATED_SETTINGS` (above `OVERWRITE_SETTINGS`).
//! - Includes a post-switch rollback circuit breaker if the new server immediately
//!   fails consecutive heartbeats after switching.

use crate::hbbs_http::create_http_client_with_url_no_redirect;
use hbb_common::{
    config::{self, Config},
    log,
    rand::Rng,
    sodiumoxide::crypto::sign::{verify_detached, PublicKey, Signature},
    tokio,
};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    net::{Ipv4Addr, SocketAddr, UdpSocket},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};

pub const MIGRATION_SIGN_DOMAIN: &[u8] = b"LandServer endpoint migration v1\n";
pub const MIGRATION_PING_DOMAIN: &[u8] = b"LandServer endpoint migration ping v1\n";
const STATE_FILENAME: &str = "endpoint_migration.json";
const DEFAULT_LAN_DISCOVERY_PORT: u16 = 21120;
const OUTAGE_TRIGGER_FAILS: u64 = 10;
const ROLLBACK_WINDOW_SECS: u64 = 300;
const ROLLBACK_EPOCH_COOLDOWN_SECS: u64 = 1800;
const LAN_PROBE_COOLDOWN_SECS: u64 = 60;
const ANCHOR_PROBE_COOLDOWN_SECS: u64 = 120;
const MAX_MIGRATION_HTTP_BODY_BYTES: u64 = 64 * 1024;

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EndpointMigrationPayload {
    pub schema_version: u32,
    pub epoch: u64,
    pub new_host: String,
    pub new_api: String,
    pub new_relay: String,
    pub issued_at: String,
    pub expires_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SignedEndpointMigration {
    pub payload_json: String,
    pub signature: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedMigrationRecord {
    ticket: SignedEndpointMigration,
    source: String,
    migrated_from: String,
    applied_at: String,
    /// `false` right after switching until the new server answers a valid 2xx JSON
    /// heartbeat. Defaults to `true` for backward compatibility with older records.
    #[serde(default = "default_true")]
    confirmed: bool,
    /// Single-level backup of the prior persisted record (if any) so rollback can
    /// restore disk state cleanly even across a mid-window crash or reboot.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    prev_record: Option<Box<PersistedMigrationRecord>>,
}

#[derive(Debug, Deserialize)]
struct MigrationPingResponse {
    ok: bool,
    nonce: String,
    pubkey: String,
    signature: String,
    #[serde(default)]
    #[allow(dead_code)]
    server_time: String,
}

#[derive(Debug, Deserialize)]
struct LanOfferPacket {
    #[serde(rename = "type")]
    kind: String,
    #[serde(default)]
    nonce: String,
    ticket: SignedEndpointMigration,
}

#[derive(Debug, Clone)]
struct RollbackSnapshot {
    switched_at: Instant,
    prev_migrated: std::collections::HashMap<String, String>,
    prev_epoch: u64,
    prev_source: String,
    prev_migrated_from: String,
    prev_file_bytes: Option<Vec<u8>>,
    prev_record: Option<PersistedMigrationRecord>,
    attempted_epoch: u64,
    target_host: String,
    target_api: String,
}

#[derive(Debug, Default)]
struct RuntimeMigrationState {
    applied_epoch: u64,
    source: String,
    migrated_from: String,
    last_status: String,
    last_error: String,
    pending_rollback: Option<RollbackSnapshot>,
    rolled_back_epochs: std::collections::HashMap<u64, Instant>,
    last_lan_probe: Option<Instant>,
    last_anchor_probe: Option<Instant>,
    migrating_in_flight: bool,
}

#[derive(Debug, Clone)]
pub struct HeartbeatMigrationTelemetry {
    pub migration_epoch: u64,
    pub migrated_from: Option<String>,
    pub migration_source: Option<String>,
    pub migration_status: Option<String>,
    pub migration_error: Option<String>,
}

lazy_static::lazy_static! {
    static ref RUNTIME_STATE: Mutex<RuntimeMigrationState> = Mutex::new(RuntimeMigrationState::default());
}
static CONSECUTIVE_HB_FAILS: AtomicU64 = AtomicU64::new(0);

fn migration_state_path() -> PathBuf {
    Config::path(STATE_FILENAME)
}

fn built_migration_epoch() -> u64 {
    config::HARD_SETTINGS
        .read()
        .unwrap()
        .get("migration-epoch")
        .and_then(|s| s.trim().parse::<u64>().ok())
        .unwrap_or(0)
}

fn resolve_trusted_server_pubkey() -> Option<(String, PublicKey)> {
    // Custom clients strictly pin the compile-time server Ed25519 public key so
    // local config edits can never redirect migration trust.
    if crate::is_custom_client() {
        let pk_b64 = crate::common::CUSTOM_CLIENT_SIGNING_PUBKEY.trim();
        let pk = crate::common::get_rs_pk(pk_b64)?;
        return Some((pk_b64.to_string(), pk));
    }
    // Generic/self-hosted clients fall back to the configured server `key` option.
    let key_opt = Config::get_option("key");
    let trimmed = key_opt.trim();
    if !trimmed.is_empty() {
        if let Some(pk) = crate::common::get_rs_pk(trimmed) {
            return Some((trimmed.to_string(), pk));
        }
    }
    let pk_b64 = crate::common::CUSTOM_CLIENT_SIGNING_PUBKEY.trim();
    let pk = crate::common::get_rs_pk(pk_b64)?;
    Some((pk_b64.to_string(), pk))
}

pub(crate) fn verify_signed_ticket(
    ticket: &SignedEndpointMigration,
    pk: &PublicKey,
    enforce_expiry: bool,
) -> Result<EndpointMigrationPayload, (&'static str, String)> {
    let sig_bytes = crate::decode64(ticket.signature.trim())
        .map_err(|_| ("SIG_INVALID", "Malformed migration signature base64".to_string()))?;
    let sig = Signature::from_bytes(&sig_bytes)
        .map_err(|_| ("SIG_INVALID", "Malformed Ed25519 signature length".to_string()))?;

    let mut message = Vec::with_capacity(MIGRATION_SIGN_DOMAIN.len() + ticket.payload_json.len());
    message.extend_from_slice(MIGRATION_SIGN_DOMAIN);
    message.extend_from_slice(ticket.payload_json.as_bytes());
    if !verify_detached(&sig, &message, pk) {
        return Err((
            "SIG_INVALID",
            "Ed25519 signature verification failed for migration ticket".to_string(),
        ));
    }

    let payload: EndpointMigrationPayload = serde_json::from_str(&ticket.payload_json)
        .map_err(|e| ("PAYLOAD_INVALID", format!("Invalid migration JSON: {}", e)))?;

    if payload.schema_version != 1 {
        return Err((
            "SCHEMA_UNSUPPORTED",
            format!("Unsupported migration schema_version {}", payload.schema_version),
        ));
    }
    if payload.epoch == 0 {
        return Err(("EPOCH_INVALID", "Migration epoch must be > 0".to_string()));
    }
    if payload.new_host.trim().is_empty()
        || payload.new_host.len() > 253
        || payload
            .new_host
            .bytes()
            .any(|b| b.is_ascii_whitespace() || b.is_ascii_control() || b == b'/' || b == b'\\')
    {
        return Err(("HOST_INVALID", "Invalid migration new_host".to_string()));
    }
    let api_trimmed = payload.new_api.trim();
    if !(api_trimmed.starts_with("http://") || api_trimmed.starts_with("https://"))
        || url::Url::parse(api_trimmed).is_err()
    {
        return Err(("API_INVALID", "Invalid migration new_api URL".to_string()));
    }

    if enforce_expiry {
        let expires = chrono::DateTime::parse_from_rfc3339(payload.expires_at.trim()).map_err(
            |_| ("EXPIRY_INVALID", "Invalid expires_at timestamp".to_string()),
        )?;
        // Allow 5 minutes of minor clock skew
        if chrono::Utc::now() > expires.with_timezone(&chrono::Utc) + chrono::Duration::minutes(5) {
            return Err(("TICKET_EXPIRED", "Migration ticket has expired".to_string()));
        }
    }

    Ok(payload)
}

pub(crate) fn verify_ping_signature(
    nonce: &str,
    pubkey_b64: &str,
    signature_b64: &str,
    expected_pk_b64: &str,
    expected_pk: &PublicKey,
) -> Result<(), (&'static str, String)> {
    if pubkey_b64.trim() != expected_pk_b64.trim() {
        return Err((
            "KEY_MISMATCH",
            "Target server public key does not match pinned server key".to_string(),
        ));
    }
    let sig_bytes = crate::decode64(signature_b64.trim())
        .map_err(|_| ("PING_SIG_INVALID", "Malformed ping signature base64".to_string()))?;
    let sig = Signature::from_bytes(&sig_bytes)
        .map_err(|_| ("PING_SIG_INVALID", "Malformed ping signature length".to_string()))?;
    let mut message = Vec::with_capacity(
        MIGRATION_PING_DOMAIN.len() + nonce.len() + 1 + pubkey_b64.len(),
    );
    message.extend_from_slice(MIGRATION_PING_DOMAIN);
    message.extend_from_slice(nonce.as_bytes());
    message.push(b'\n');
    message.extend_from_slice(pubkey_b64.as_bytes());
    if !verify_detached(&sig, &message, expected_pk) {
        return Err((
            "PING_SIG_INVALID",
            "Target server failed Ed25519 challenge verification".to_string(),
        ));
    }
    Ok(())
}

fn write_atomic_bytes(path: &Path, data: &[u8]) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, data)?;
    if let Err(e) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(path);
        fs::rename(&tmp, path).map_err(|_| e)?;
    }
    Ok(())
}

fn save_persisted_record(path: &Path, rec: &PersistedMigrationRecord) -> std::io::Result<()> {
    let data = serde_json::to_string_pretty(rec)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    write_atomic_bytes(path, data.as_bytes())
}

fn mark_persisted_record_confirmed(path: &Path) {
    let Ok(content) = fs::read_to_string(path) else {
        return;
    };
    let Ok(mut rec) = serde_json::from_str::<PersistedMigrationRecord>(&content) else {
        return;
    };
    if rec.confirmed && rec.prev_record.is_none() {
        return;
    }
    rec.confirmed = true;
    rec.prev_record = None;
    if let Err(e) = save_persisted_record(path, &rec) {
        log::warn!("Failed to mark endpoint_migration.json confirmed: {}", e);
    }
}

fn restore_persisted_record_on_rollback(path: &Path, snap: &RollbackSnapshot) {
    if let Some(ref raw_bytes) = snap.prev_file_bytes {
        if let Err(e) = write_atomic_bytes(path, raw_bytes) {
            log::error!("Failed to restore previous endpoint_migration.json on rollback: {}", e);
            let _ = fs::remove_file(path);
        }
    } else if let Some(ref prev_rec) = snap.prev_record {
        if let Err(e) = save_persisted_record(path, prev_rec) {
            log::error!("Failed to write prev_record to endpoint_migration.json on rollback: {}", e);
            let _ = fs::remove_file(path);
        }
    } else if path.exists() {
        if let Err(e) = fs::remove_file(path) {
            log::error!("Failed to remove unconfirmed endpoint_migration.json on rollback: {}", e);
        }
    }
}

fn is_epoch_in_rollback_cooldown(st: &mut RuntimeMigrationState, epoch: u64) -> bool {
    st.rolled_back_epochs
        .retain(|_, ts| ts.elapsed().as_secs() < ROLLBACK_EPOCH_COOLDOWN_SECS);
    st.rolled_back_epochs.contains_key(&epoch)
}

fn record_rolled_back_epoch(st: &mut RuntimeMigrationState, epoch: u64) {
    st.rolled_back_epochs
        .retain(|_, ts| ts.elapsed().as_secs() < ROLLBACK_EPOCH_COOLDOWN_SECS);
    if st.rolled_back_epochs.len() >= 32 {
        st.rolled_back_epochs.clear();
    }
    st.rolled_back_epochs.insert(epoch, Instant::now());
}

/// Cold-start loader called immediately after `load_custom_client()`.
/// Re-verifies the persisted signed migration ticket against the pinned Ed25519
/// public key before populating `Config::MIGRATED_SETTINGS`.
pub fn load_and_apply_persisted_migration() {
    let path = migration_state_path();
    let Ok(content) = fs::read_to_string(&path) else {
        return;
    };
    let Ok(rec) = serde_json::from_str::<PersistedMigrationRecord>(&content) else {
        log::warn!("Ignoring malformed endpoint_migration.json");
        return;
    };
    let Some((_pk_b64, pk)) = resolve_trusted_server_pubkey() else {
        log::warn!("No trusted server public key available to verify persisted migration");
        return;
    };
    // Persisted tickets are NOT rejected by expires_at: once legitimately migrated,
    // the client must continue connecting to the new server indefinitely.
    let payload = match verify_signed_ticket(&rec.ticket, &pk, false) {
        Ok(p) => p,
        Err((code, msg)) => {
            log::warn!(
                "Rejected persisted endpoint migration ticket ({}): {}",
                code,
                msg
            );
            return;
        }
    };

    let min_epoch = built_migration_epoch();
    if payload.epoch <= min_epoch {
        log::info!(
            "Skipping persisted migration epoch {} (binary already at built epoch {})",
            payload.epoch,
            min_epoch
        );
        return;
    }

    // Re-arm rollback circuit breaker on cold start if the machine restarted before
    // the newly migrated server ever confirmed a healthy heartbeat.
    let pending_rollback = if !rec.confirmed {
        let (prev_migrated, prev_epoch, prev_source, prev_from, prev_rec_opt) =
            if let Some(prev_box) = rec.prev_record.clone() {
                if let Ok(prev_p) = verify_signed_ticket(&prev_box.ticket, &pk, false) {
                    let mut m = std::collections::HashMap::new();
                    if !prev_p.new_host.trim().is_empty() {
                        m.insert(
                            "custom-rendezvous-server".to_owned(),
                            prev_p.new_host.trim().to_owned(),
                        );
                    }
                    if !prev_p.new_api.trim().is_empty() {
                        m.insert("api-server".to_owned(), prev_p.new_api.trim().to_owned());
                    }
                    m.insert("relay-server".to_owned(), prev_p.new_relay.trim().to_owned());
                    (
                        m,
                        prev_p.epoch,
                        prev_box.source.clone(),
                        prev_box.migrated_from.clone(),
                        Some(*prev_box),
                    )
                } else {
                    (
                        std::collections::HashMap::new(),
                        min_epoch,
                        String::new(),
                        String::new(),
                        None,
                    )
                }
            } else {
                (
                    std::collections::HashMap::new(),
                    min_epoch,
                    String::new(),
                    String::new(),
                    None,
                )
            };
        Some(RollbackSnapshot {
            switched_at: Instant::now(),
            prev_migrated,
            prev_epoch,
            prev_source,
            prev_migrated_from: prev_from,
            prev_file_bytes: None,
            prev_record: prev_rec_opt,
            attempted_epoch: payload.epoch,
            target_host: payload.new_host.clone(),
            target_api: payload.new_api.clone(),
        })
    } else {
        None
    };

    Config::set_migrated_endpoints(
        payload.new_host.clone(),
        payload.new_api.clone(),
        payload.new_relay.clone(),
    );
    if let Ok(mut st) = RUNTIME_STATE.lock() {
        st.applied_epoch = payload.epoch;
        st.source = rec.source;
        st.migrated_from = rec.migrated_from;
        st.pending_rollback = pending_rollback;
    }
    log::info!(
        "Loaded verified persisted endpoint migration epoch={} host={} api={} confirmed={}",
        payload.epoch,
        payload.new_host,
        payload.new_api,
        rec.confirmed
    );
}

/// Snapshot of migration telemetry fields to attach to every `POST /api/heartbeat`.
pub fn heartbeat_telemetry() -> HeartbeatMigrationTelemetry {
    let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
    let status = if st.last_status.is_empty() {
        None
    } else {
        Some(st.last_status.clone())
    };
    let error = if st.last_error.is_empty() {
        None
    } else {
        Some(st.last_error.clone())
    };
    // Clear one-shot transient status after capturing once so we don't spam errors forever
    if st.last_status == "rollback_triggered" {
        st.last_status.clear();
        st.last_error.clear();
    }
    HeartbeatMigrationTelemetry {
        migration_epoch: st.applied_epoch.max(built_migration_epoch()),
        migrated_from: if st.migrated_from.is_empty() {
            None
        } else {
            Some(st.migrated_from.clone())
        },
        migration_source: if st.source.is_empty() {
            None
        } else {
            Some(st.source.clone())
        },
        migration_status: status,
        migration_error: error,
    }
}

fn generate_hex_nonce() -> String {
    let mut bytes = [0u8; 16];
    hbb_common::rand::thread_rng().fill(&mut bytes);
    hex::encode(bytes)
}

fn read_response_json_capped<T: serde::de::DeserializeOwned>(
    resp: reqwest::blocking::Response,
    max_bytes: u64,
) -> Result<T, String> {
    use std::io::Read;
    let mut buf = Vec::new();
    resp.take(max_bytes + 1)
        .read_to_end(&mut buf)
        .map_err(|e| format!("Failed reading HTTP response body: {}", e))?;
    if buf.len() as u64 > max_bytes {
        return Err(format!(
            "HTTP response body exceeded {} bytes limit",
            max_bytes
        ));
    }
    serde_json::from_slice(&buf).map_err(|e| format!("Invalid JSON response: {}", e))
}

fn is_tls_cert_error_message(msg: &str) -> bool {
    let low = msg.to_ascii_lowercase();
    low.contains("certificate")
        || low.contains("unknownissuer")
        || low.contains("unknown issuer")
        || low.contains("self-signed")
        || low.contains("self signed")
        || low.contains("invalid peer")
        || low.contains("webpki")
        || low.contains("tls handshake")
        || low.contains("ssl")
}

fn format_reqwest_error_chain(err: &reqwest::Error) -> String {
    use std::error::Error as _;
    let mut parts = vec![err.to_string()];
    let mut src = err.source();
    while let Some(cur) = src {
        let s = cur.to_string();
        if !s.is_empty() && parts.last().map(|p| p != &s).unwrap_or(true) {
            parts.push(s);
        }
        src = cur.source();
    }
    parts.join(": ")
}

/// Synchronously probes `<new_api>/api/migration/ping?nonce=<hex>` and verifies the
/// target server holds the identical Ed25519 private key.
fn probe_target_server_blocking(
    new_api: &str,
    expected_pk_b64: &str,
    expected_pk: &PublicKey,
) -> Result<(), (&'static str, String)> {
    let nonce = generate_hex_nonce();
    let base = new_api.trim().trim_end_matches('/');
    let url = format!("{}/api/migration/ping?nonce={}", base, nonce);
    let client = create_http_client_with_url_no_redirect(&url, Duration::from_secs(10));
    let resp = client.get(&url).send().map_err(|e| {
        let detail = format_reqwest_error_chain(&e);
        if is_tls_cert_error_message(&detail) {
            (
                "PROBE_TLS_ERROR",
                format!("TLS certificate error reaching {}: {}", base, detail),
            )
        } else {
            (
                "PROBE_UNREACHABLE",
                format!("Failed to reach {}: {}", base, detail),
            )
        }
    })?;
    let status = resp.status();
    if !status.is_success() {
        return Err((
            "PROBE_HTTP_ERROR",
            format!("Target ping returned HTTP {}", status.as_u16()),
        ));
    }
    let body: MigrationPingResponse =
        read_response_json_capped(resp, MAX_MIGRATION_HTTP_BODY_BYTES).map_err(|e| {
            (
                "PROBE_BAD_JSON",
                format!("Malformed ping JSON from {}: {}", base, e),
            )
        })?;
    if !body.ok || body.nonce != nonce {
        return Err((
            "PROBE_NONCE_MISMATCH",
            "Target ping response nonce mismatch".to_string(),
        ));
    }
    verify_ping_signature(
        &nonce,
        &body.pubkey,
        &body.signature,
        expected_pk_b64,
        expected_pk,
    )
}

fn send_report_blocking(
    api_base: &str,
    id: &str,
    uuid_b64: &str,
    epoch: u64,
    state: &str,
    source: &str,
    from_endpoint: &str,
    target_host: &str,
    target_api: &str,
    error_code: &str,
    error_detail: &str,
) {
    let trimmed = api_base.trim().trim_end_matches('/');
    if trimmed.is_empty() || crate::is_public(trimmed) {
        return;
    }
    let url = format!("{}/api/migration/report", trimmed);
    let payload = serde_json::json!({
        "id": id,
        "uuid": uuid_b64,
        "epoch": epoch,
        "state": state,
        "source": source,
        "from_endpoint": from_endpoint,
        "target_host": target_host,
        "target_api": target_api,
        "error_code": error_code,
        "error_detail": error_detail,
        "client_version": crate::VERSION,
    });
    let client = create_http_client_with_url_no_redirect(&url, Duration::from_secs(4));
    let _ = client
        .post(&url)
        .header("Content-Type", "application/json")
        .body(payload.to_string())
        .send();
}

/// Verifies, pre-flight probes, persists, and hot-applies a signed migration ticket.
pub async fn try_apply_signed_ticket(
    ticket: SignedEndpointMigration,
    source: &'static str,
    old_api_base: Option<String>,
) -> bool {
    // Guard against concurrent migration attempts
    {
        let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
        if st.migrating_in_flight {
            return false;
        }
        st.migrating_in_flight = true;
    }

    struct InFlightGuard;
    impl Drop for InFlightGuard {
        fn drop(&mut self) {
            if let Ok(mut st) = RUNTIME_STATE.lock() {
                st.migrating_in_flight = false;
            }
        }
    }
    let _guard = InFlightGuard;

    let Some((pk_b64, pk)) = resolve_trusted_server_pubkey() else {
        log::warn!("Cannot verify migration ticket: trusted server pubkey missing");
        return false;
    };

    let payload = match verify_signed_ticket(&ticket, &pk, true) {
        Ok(p) => p,
        Err((code, msg)) => {
            log::warn!("Rejected migration ticket ({}): {}", code, msg);
            return false;
        }
    };

    let (current_epoch, in_cooldown) = {
        let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
        (
            st.applied_epoch.max(built_migration_epoch()),
            is_epoch_in_rollback_cooldown(&mut st, payload.epoch),
        )
    };
    if payload.epoch <= current_epoch {
        return false;
    }
    if in_cooldown {
        log::info!(
            "Skipping endpoint migration epoch={} (recently rolled back; cooling down)",
            payload.epoch
        );
        return false;
    }

    // Current effective endpoints before switch
    let old_host = crate::get_custom_rendezvous_server(Config::get_option("custom-rendezvous-server"));
    let old_api = old_api_base.unwrap_or_else(|| {
        crate::common::get_api_server(
            Config::get_option("api-server"),
            Config::get_option("custom-rendezvous-server"),
        )
    });
    let from_endpoint = if !old_host.is_empty() {
        old_host.clone()
    } else {
        old_api.clone()
    };

    // Pre-flight challenge probe against the target server (runs on blocking pool)
    let probe_api = payload.new_api.clone();
    let probe_pk_b64 = pk_b64.clone();
    let probe_res = tokio::task::spawn_blocking(move || {
        probe_target_server_blocking(&probe_api, &probe_pk_b64, &pk)
    })
    .await;

    let peer_id = Config::get_id();
    let peer_uuid = crate::encode64(hbb_common::get_uuid());

    match probe_res {
        Ok(Ok(())) => {}
        Ok(Err((code, detail))) => {
            log::warn!(
                "Endpoint migration epoch={} pre-flight probe failed ({}): {}",
                payload.epoch,
                code,
                detail
            );
            {
                let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
                st.last_status = "probe_failed".to_string();
                st.last_error = format!("{}: {}", code, detail);
            }
            // Best-effort immediate failure report to old server
            let old_api_rep = old_api.clone();
            let target_host = payload.new_host.clone();
            let target_api = payload.new_api.clone();
            let code_s = code.to_string();
            let detail_s = detail.clone();
            let _ = tokio::task::spawn_blocking(move || {
                send_report_blocking(
                    &old_api_rep,
                    &peer_id,
                    &peer_uuid,
                    payload.epoch,
                    "probe_failed",
                    source,
                    &from_endpoint,
                    &target_host,
                    &target_api,
                    &code_s,
                    &detail_s,
                );
            })
            .await;
            return false;
        }
        Err(join_err) => {
            log::warn!("Endpoint migration probe task error: {}", join_err);
            return false;
        }
    }

    // Target server is verified alive and holds the exact same id_ed25519 key!
    // Snapshot previous in-memory & on-disk state for post-switch rollback protection.
    let state_path = migration_state_path();
    let prev_migrated = Config::get_migrated_endpoints();
    let prev_file_bytes = fs::read(&state_path).ok();
    let prev_record = prev_file_bytes
        .as_deref()
        .and_then(|b| serde_json::from_slice::<PersistedMigrationRecord>(b).ok())
        .map(|mut r| {
            r.prev_record = None; // Keep single-level nesting
            r.confirmed = true;
            r
        });
    let (prev_epoch, prev_source, prev_migrated_from) = {
        let st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
        (
            st.applied_epoch.max(built_migration_epoch()),
            st.source.clone(),
            st.migrated_from.clone(),
        )
    };
    let rec = PersistedMigrationRecord {
        ticket: ticket.clone(),
        source: source.to_string(),
        migrated_from: from_endpoint.clone(),
        applied_at: chrono::Utc::now().to_rfc3339(),
        confirmed: false,
        prev_record: prev_record.clone().map(Box::new),
    };
    if let Err(e) = save_persisted_record(&state_path, &rec) {
        log::error!("Failed to persist endpoint_migration.json: {}", e);
        return false;
    }

    // Apply in-memory highest-priority override
    Config::set_migrated_endpoints(
        payload.new_host.clone(),
        payload.new_api.clone(),
        payload.new_relay.clone(),
    );
    CONSECUTIVE_HB_FAILS.store(0, Ordering::SeqCst);
    {
        let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
        st.applied_epoch = payload.epoch;
        st.source = source.to_string();
        st.migrated_from = from_endpoint.clone();
        st.last_status.clear();
        st.last_error.clear();
        st.pending_rollback = Some(RollbackSnapshot {
            switched_at: Instant::now(),
            prev_migrated,
            prev_epoch,
            prev_source,
            prev_migrated_from,
            prev_file_bytes,
            prev_record,
            attempted_epoch: payload.epoch,
            target_host: payload.new_host.clone(),
            target_api: payload.new_api.clone(),
        });
    }

    log::info!(
        "Endpoint migration applied (epoch={}, source={}, {} -> {} / {})",
        payload.epoch,
        source,
        from_endpoint,
        payload.new_host,
        payload.new_api
    );

    // Best-effort switched receipt to old server (fire-and-forget blocking task)
    if !old_api.is_empty() && old_api.trim_end_matches('/') != payload.new_api.trim_end_matches('/') {
        let old_api_rep = old_api.clone();
        let target_host = payload.new_host.clone();
        let target_api = payload.new_api.clone();
        let from_ep_rep = from_endpoint.clone();
        tokio::task::spawn_blocking(move || {
            send_report_blocking(
                &old_api_rep,
                &peer_id,
                &peer_uuid,
                payload.epoch,
                "switched",
                source,
                &from_ep_rep,
                &target_host,
                &target_api,
                "",
                "",
            );
        });
    }

    // Hot-restart RendezvousMediator so UDP/TCP signaling reconnects to new_host immediately
    #[cfg(not(target_os = "ios"))]
    crate::RendezvousMediator::restart();

    true
}

fn lan_discovery_port() -> u16 {
    let opt = Config::get_option("migration-lan-discovery-port");
    opt.trim()
        .parse::<u16>()
        .ok()
        .filter(|p| *p > 0)
        .unwrap_or(DEFAULT_LAN_DISCOVERY_PORT)
}

fn compute_subnet_broadcast(addr: Ipv4Addr, prefix_len: u8) -> Ipv4Addr {
    let ip = u32::from(addr);
    let mask = if prefix_len == 0 {
        0u32
    } else if prefix_len >= 32 {
        u32::MAX
    } else {
        !0u32 << (32 - prefix_len)
    };
    Ipv4Addr::from(ip | !mask)
}

fn is_acceptable_lan_offer(
    offer: &LanOfferPacket,
    expected_nonce: &str,
    expected_pk: &PublicKey,
    min_epoch: u64,
    blocked_epochs: &std::collections::HashSet<u64>,
) -> bool {
    if offer.kind != "landserver_migration_offer" {
        return false;
    }
    if !offer.nonce.is_empty() && offer.nonce != expected_nonce {
        return false;
    }
    match verify_signed_ticket(&offer.ticket, expected_pk, true) {
        Ok(payload) => payload.epoch > min_epoch && !blocked_epochs.contains(&payload.epoch),
        Err(_) => false,
    }
}

fn discover_lan_ticket_blocking(
    expected_pk: PublicKey,
    min_epoch: u64,
    blocked_epochs: std::collections::HashSet<u64>,
) -> Option<SignedEndpointMigration> {
    let port = lan_discovery_port();
    let nonce = generate_hex_nonce();
    let query = serde_json::json!({
        "type": "landserver_migration_discover",
        "nonce": nonce,
    })
    .to_string();

    // Bind one non-blocking UDP socket per non-loopback local IPv4 interface (plus 0.0.0.0
    // fallback) so multi-NIC Windows hosts (physical LAN + VMware/Hyper-V virtual NICs)
    // reach every attached VLAN/subnet reliably.
    let mut targets: Vec<(Ipv4Addr, Vec<Ipv4Addr>)> = Vec::new();
    #[cfg(not(target_os = "ios"))]
    for iface in default_net::get_interfaces() {
        for v4 in &iface.ipv4 {
            if v4.addr.is_loopback() || v4.addr.is_unspecified() {
                continue;
            }
            let sub_bcast = compute_subnet_broadcast(v4.addr, v4.prefix_len);
            let mut dests = vec![Ipv4Addr::BROADCAST];
            if sub_bcast != Ipv4Addr::BROADCAST && sub_bcast != v4.addr {
                dests.push(sub_bcast);
            }
            targets.push((v4.addr, dests));
        }
    }
    targets.push((Ipv4Addr::UNSPECIFIED, vec![Ipv4Addr::BROADCAST]));

    let mut sockets = Vec::new();
    for (bind_ip, dest_ips) in targets {
        if let Ok(sock) = UdpSocket::bind(SocketAddr::from((bind_ip, 0))) {
            if sock.set_broadcast(true).is_ok() && sock.set_nonblocking(true).is_ok() {
                for dest in dest_ips {
                    let _ = sock.send_to(query.as_bytes(), SocketAddr::from((dest, port)));
                }
                sockets.push(sock);
            }
        }
    }
    if sockets.is_empty() {
        return None;
    }

    // Verify Ed25519 signature, expiry, and epoch monotonicity inside the receive loop so
    // rogue/stale LAN replies cannot burn our discovery cooldown or mask the real server.
    let deadline = Instant::now() + Duration::from_millis(1500);
    let mut buf = [0u8; 4096];
    while Instant::now() < deadline {
        for sock in &sockets {
            if let Ok((len, _peer)) = sock.recv_from(&mut buf) {
                if let Ok(offer) = serde_json::from_slice::<LanOfferPacket>(&buf[..len]) {
                    if is_acceptable_lan_offer(
                        &offer,
                        &nonce,
                        &expected_pk,
                        min_epoch,
                        &blocked_epochs,
                    ) {
                        return Some(offer.ticket);
                    }
                }
            }
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    None
}

fn fetch_anchor_ticket_blocking(anchor_url: &str) -> Option<SignedEndpointMigration> {
    let trimmed = anchor_url.trim();
    if !(trimmed.starts_with("http://") || trimmed.starts_with("https://")) {
        return None;
    }
    let client = create_http_client_with_url_no_redirect(trimmed, Duration::from_secs(10));
    let resp = client.get(trimmed).send().ok()?;
    if !resp.status().is_success() {
        return None;
    }
    read_response_json_capped::<SignedEndpointMigration>(resp, MAX_MIGRATION_HTTP_BODY_BYTES).ok()
}

/// Called after every heartbeat attempt in `hbbs_http::sync`.
/// - On success: confirms any pending migration (clears rollback snapshot) and resets outage counter.
/// - On prolonged failure: triggers rollback circuit breaker (if just switched) or fallback
///   disaster discovery (LAN UDP signed broadcast + optional static anchor URL).
pub async fn on_heartbeat_outcome(succeeded: bool) {
    if succeeded {
        CONSECUTIVE_HB_FAILS.store(0, Ordering::SeqCst);
        let confirmed_now = {
            let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
            if st.pending_rollback.is_some() {
                log::info!("Post-migration heartbeat succeeded; migration confirmed.");
                st.pending_rollback = None;
                true
            } else {
                false
            }
        };
        if confirmed_now {
            let path = migration_state_path();
            let _ = tokio::task::spawn_blocking(move || mark_persisted_record_confirmed(&path)).await;
        }
        return;
    }

    let fails = CONSECUTIVE_HB_FAILS.fetch_add(1, Ordering::SeqCst) + 1;
    if fails < OUTAGE_TRIGGER_FAILS {
        return;
    }

    // 1. Check post-switch rollback circuit breaker
    let rollback_opt = {
        let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(ref snap) = st.pending_rollback {
            if snap.switched_at.elapsed().as_secs() <= ROLLBACK_WINDOW_SECS {
                st.pending_rollback.take()
            } else {
                st.pending_rollback = None;
                None
            }
        } else {
            None
        }
    };

    if let Some(snap) = rollback_opt {
        log::warn!(
            "Endpoint migration epoch={} failed {} consecutive heartbeats; rolling back to previous endpoint",
            snap.attempted_epoch,
            fails
        );
        if snap.prev_migrated.is_empty() {
            Config::clear_migrated_endpoints();
        } else {
            let h = snap
                .prev_migrated
                .get("custom-rendezvous-server")
                .cloned()
                .unwrap_or_default();
            let a = snap.prev_migrated.get("api-server").cloned().unwrap_or_default();
            let r = snap
                .prev_migrated
                .get("relay-server")
                .cloned()
                .unwrap_or_default();
            Config::set_migrated_endpoints(h, a, r);
        }
        // Clean up or restore endpoint_migration.json on disk so rebooting after rollback
        // never re-applies the broken target server.
        let path = migration_state_path();
        let snap_for_disk = snap.clone();
        let _ = tokio::task::spawn_blocking(move || {
            restore_persisted_record_on_rollback(&path, &snap_for_disk);
        })
        .await;
        CONSECUTIVE_HB_FAILS.store(0, Ordering::SeqCst);
        {
            let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
            st.applied_epoch = snap.prev_epoch;
            st.source = snap.prev_source;
            st.migrated_from = snap.prev_migrated_from;
            record_rolled_back_epoch(&mut st, snap.attempted_epoch);
            st.last_status = "rollback_triggered".to_string();
            st.last_error = format!(
                "New target {} ({}) unreachable after switch",
                snap.target_host, snap.target_api
            );
        }
        #[cfg(not(target_os = "ios"))]
        crate::RendezvousMediator::restart();
        return;
    }

    // 2. Disaster Discovery Channel A: Same-VLAN LAN UDP Signed Broadcast
    let lan_enabled = !matches!(
        Config::get_option("enable-lan-migration-discovery")
            .trim()
            .to_ascii_lowercase()
            .as_str(),
        "n" | "no" | "false" | "0"
    );
    if lan_enabled {
        let should_probe_lan = {
            let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
            let due = st
                .last_lan_probe
                .map_or(true, |t| t.elapsed().as_secs() >= LAN_PROBE_COOLDOWN_SECS);
            if due {
                st.last_lan_probe = Some(Instant::now());
            }
            due
        };
        if should_probe_lan {
            if let Some((_pk_b64, expected_pk)) = resolve_trusted_server_pubkey() {
                let (min_epoch, blocked_epochs) = {
                    let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
                    st.rolled_back_epochs
                        .retain(|_, ts| ts.elapsed().as_secs() < ROLLBACK_EPOCH_COOLDOWN_SECS);
                    (
                        st.applied_epoch.max(built_migration_epoch()),
                        st.rolled_back_epochs
                            .keys()
                            .copied()
                            .collect::<std::collections::HashSet<u64>>(),
                    )
                };
                if let Ok(Some(ticket)) = tokio::task::spawn_blocking(move || {
                    discover_lan_ticket_blocking(expected_pk, min_epoch, blocked_epochs)
                })
                .await
                {
                    if try_apply_signed_ticket(ticket, "lan_broadcast", None).await {
                        return;
                    }
                }
            }
        }
    }

    // 3. Disaster Discovery Channel B: Optional Cross-VLAN Static Anchor URL
    let anchor_url = {
        let opt = Config::get_option("migration-anchor-url");
        if !opt.trim().is_empty() {
            opt
        } else {
            crate::common::get_builtin_option("migration-anchor-url")
        }
    };
    if !anchor_url.trim().is_empty() {
        let should_probe_anchor = {
            let mut st = RUNTIME_STATE.lock().unwrap_or_else(|e| e.into_inner());
            let due = st
                .last_anchor_probe
                .map_or(true, |t| t.elapsed().as_secs() >= ANCHOR_PROBE_COOLDOWN_SECS);
            if due {
                st.last_anchor_probe = Some(Instant::now());
            }
            due
        };
        if should_probe_anchor {
            let url_owned = anchor_url.trim().to_string();
            if let Ok(Some(ticket)) =
                tokio::task::spawn_blocking(move || fetch_anchor_ticket_blocking(&url_owned)).await
            {
                let _ = try_apply_signed_ticket(ticket, "anchor_url", None).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::sodiumoxide::crypto::sign;

    fn sign_ticket(payload: &EndpointMigrationPayload, sk: &sign::SecretKey) -> SignedEndpointMigration {
        let payload_json = serde_json::to_string(payload).unwrap();
        let mut msg = Vec::new();
        msg.extend_from_slice(MIGRATION_SIGN_DOMAIN);
        msg.extend_from_slice(payload_json.as_bytes());
        let sig = sign::sign_detached(&msg, sk);
        SignedEndpointMigration {
            payload_json,
            signature: crate::encode64(sig.as_ref()),
        }
    }

    #[test]
    fn verify_ticket_accepts_valid_and_rejects_tampered_or_expired() {
        let (pk, sk) = sign::gen_keypair();
        let (other_pk, _) = sign::gen_keypair();
        let future = (chrono::Utc::now() + chrono::Duration::days(7)).to_rfc3339();
        let past = (chrono::Utc::now() - chrono::Duration::days(1)).to_rfc3339();

        let payload = EndpointMigrationPayload {
            schema_version: 1,
            epoch: 2,
            new_host: "10.157.89.200".to_string(),
            new_api: "http://10.157.89.200:21114".to_string(),
            new_relay: String::new(),
            issued_at: chrono::Utc::now().to_rfc3339(),
            expires_at: future,
        };
        let ticket = sign_ticket(&payload, &sk);
        assert_eq!(verify_signed_ticket(&ticket, &pk, true).unwrap(), payload);
        assert!(verify_signed_ticket(&ticket, &other_pk, true).is_err());

        let mut tampered = ticket.clone();
        tampered.payload_json = tampered.payload_json.replace("10.157.89.200", "10.157.89.250");
        assert!(verify_signed_ticket(&tampered, &pk, true).is_err());

        // Expired ticket rejected when live (enforce_expiry = true),
        // accepted on cold start when already persisted (enforce_expiry = false).
        let expired_payload = EndpointMigrationPayload {
            expires_at: past,
            ..payload
        };
        let expired_ticket = sign_ticket(&expired_payload, &sk);
        assert_eq!(
            verify_signed_ticket(&expired_ticket, &pk, true).unwrap_err().0,
            "TICKET_EXPIRED"
        );
        assert!(verify_signed_ticket(&expired_ticket, &pk, false).is_ok());
    }

    #[test]
    fn verify_ping_signature_checks_nonce_key_and_sig() {
        let (pk, sk) = sign::gen_keypair();
        let pk_b64 = crate::encode64(pk.as_ref());
        let nonce = "abcdef0123456789abcdef0123456789";

        let mut msg = Vec::new();
        msg.extend_from_slice(MIGRATION_PING_DOMAIN);
        msg.extend_from_slice(nonce.as_bytes());
        msg.push(b'\n');
        msg.extend_from_slice(pk_b64.as_bytes());
        let sig = sign::sign_detached(&msg, &sk);
        let sig_b64 = crate::encode64(sig.as_ref());

        assert!(verify_ping_signature(nonce, &pk_b64, &sig_b64, &pk_b64, &pk).is_ok());
        assert_eq!(
            verify_ping_signature(nonce, "different_pk", &sig_b64, &pk_b64, &pk).unwrap_err().0,
            "KEY_MISMATCH"
        );
        assert_eq!(
            verify_ping_signature("0000000000000000", &pk_b64, &sig_b64, &pk_b64, &pk)
                .unwrap_err()
                .0,
            "PING_SIG_INVALID"
        );
    }

    #[test]
    fn migrated_settings_override_overwrite_settings_including_empty_relay() {
        Config::clear_migrated_endpoints();
        {
            let mut ow = config::OVERWRITE_SETTINGS.write().unwrap();
            ow.insert("custom-rendezvous-server".to_owned(), "10.1.1.1".to_owned());
            ow.insert("api-server".to_owned(), "http://10.1.1.1:21114".to_owned());
            ow.insert("relay-server".to_owned(), "10.1.1.1".to_owned());
        }

        assert_eq!(Config::get_option("custom-rendezvous-server"), "10.1.1.1");
        assert_eq!(Config::get_option("relay-server"), "10.1.1.1");

        Config::set_migrated_endpoints(
            "10.1.1.2".to_owned(),
            "http://10.1.1.2:21114".to_owned(),
            String::new(),
        );
        assert_eq!(Config::get_option("custom-rendezvous-server"), "10.1.1.2");
        assert_eq!(Config::get_option("api-server"), "http://10.1.1.2:21114");
        assert_eq!(Config::get_option("relay-server"), "");

        // Verify strategy/settings saves never leak MIGRATED_SETTINGS into CONFIG2 (*2.toml),
        // even when OVERWRITE_SETTINGS does not hold the key.
        {
            let mut ow = config::OVERWRITE_SETTINGS.write().unwrap();
            ow.remove("custom-rendezvous-server");
            ow.remove("api-server");
            ow.remove("relay-server");
        }
        let snapshot = Config::get_options();
        Config::set_options(snapshot);
        Config::clear_migrated_endpoints();
        assert_eq!(Config::get_option("custom-rendezvous-server"), "");
        assert_eq!(Config::get_option("api-server"), "");
        assert_eq!(Config::get_option("relay-server"), "");
    }

    #[test]
    fn compute_subnet_broadcast_handles_common_prefixes() {
        assert_eq!(
            compute_subnet_broadcast(Ipv4Addr::new(192, 168, 201, 1), 24),
            Ipv4Addr::new(192, 168, 201, 255)
        );
        assert_eq!(
            compute_subnet_broadcast(Ipv4Addr::new(10, 157, 89, 174), 16),
            Ipv4Addr::new(10, 157, 255, 255)
        );
    }

    #[test]
    fn rollback_disk_cleanup_and_epoch_cooldown_prevent_brick_and_flap() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "rd_mig_rollback_test_{}",
            std::process::id()
        ));
        let _ = fs::create_dir_all(&tmp_dir);
        let path = tmp_dir.join("endpoint_migration.json");

        let (_pk, sk) = sign::gen_keypair();
        let make_rec = |epoch: u64, host: &str, confirmed: bool| {
            let payload = EndpointMigrationPayload {
                schema_version: 1,
                epoch,
                new_host: host.to_string(),
                new_api: format!("http://{}:21114", host),
                new_relay: String::new(),
                issued_at: chrono::Utc::now().to_rfc3339(),
                expires_at: (chrono::Utc::now() + chrono::Duration::days(7)).to_rfc3339(),
            };
            PersistedMigrationRecord {
                ticket: sign_ticket(&payload, &sk),
                source: "heartbeat".to_string(),
                migrated_from: "10.0.0.1".to_string(),
                applied_at: chrono::Utc::now().to_rfc3339(),
                confirmed,
                prev_record: None,
            }
        };

        // Case 1: No previous file -> rollback removes endpoint_migration.json completely
        let rec1 = make_rec(1, "10.0.0.2", false);
        save_persisted_record(&path, &rec1).unwrap();
        assert!(path.exists());
        let snap_empty = RollbackSnapshot {
            switched_at: Instant::now(),
            prev_migrated: std::collections::HashMap::new(),
            prev_epoch: 0,
            prev_source: String::new(),
            prev_migrated_from: String::new(),
            prev_file_bytes: None,
            prev_record: None,
            attempted_epoch: 1,
            target_host: "10.0.0.2".to_string(),
            target_api: "http://10.0.0.2:21114".to_string(),
        };
        restore_persisted_record_on_rollback(&path, &snap_empty);
        assert!(!path.exists());

        // Case 2: Previous confirmed record existed -> rollback restores previous bytes
        let rec_old = make_rec(1, "10.0.0.2", true);
        save_persisted_record(&path, &rec_old).unwrap();
        let old_bytes = fs::read(&path).unwrap();
        let rec_new = make_rec(2, "10.0.0.3", false);
        save_persisted_record(&path, &rec_new).unwrap();
        let snap_prev = RollbackSnapshot {
            switched_at: Instant::now(),
            prev_migrated: std::collections::HashMap::new(),
            prev_epoch: 1,
            prev_source: "heartbeat".to_string(),
            prev_migrated_from: "10.0.0.1".to_string(),
            prev_file_bytes: Some(old_bytes.clone()),
            prev_record: Some(rec_old),
            attempted_epoch: 2,
            target_host: "10.0.0.3".to_string(),
            target_api: "http://10.0.0.3:21114".to_string(),
        };
        restore_persisted_record_on_rollback(&path, &snap_prev);
        assert_eq!(fs::read(&path).unwrap(), old_bytes);

        // Case 3: Confirmation flips confirmed=true and strips prev_record
        let mut rec_unconf = make_rec(3, "10.0.0.4", false);
        rec_unconf.prev_record = Some(Box::new(make_rec(1, "10.0.0.2", true)));
        save_persisted_record(&path, &rec_unconf).unwrap();
        mark_persisted_record_confirmed(&path);
        let reloaded: PersistedMigrationRecord =
            serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert!(reloaded.confirmed);
        assert!(reloaded.prev_record.is_none());

        // Case 4: Rolled-back epoch cooldown blocks same epoch, allows newer epoch
        let mut st = RuntimeMigrationState::default();
        record_rolled_back_epoch(&mut st, 2);
        assert!(is_epoch_in_rollback_cooldown(&mut st, 2));
        assert!(!is_epoch_in_rollback_cooldown(&mut st, 3));

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn lan_offer_filter_rejects_forged_stale_and_cooled_down_offers() {
        let (pk, sk) = sign::gen_keypair();
        let (_other_pk, other_sk) = sign::gen_keypair();
        let future = (chrono::Utc::now() + chrono::Duration::days(7)).to_rfc3339();
        let payload = EndpointMigrationPayload {
            schema_version: 1,
            epoch: 3,
            new_host: "10.157.89.200".to_string(),
            new_api: "http://10.157.89.200:21114".to_string(),
            new_relay: String::new(),
            issued_at: chrono::Utc::now().to_rfc3339(),
            expires_at: future,
        };
        let valid_offer = LanOfferPacket {
            kind: "landserver_migration_offer".to_string(),
            nonce: "abcd1234abcd1234".to_string(),
            ticket: sign_ticket(&payload, &sk),
        };
        let forged_offer = LanOfferPacket {
            kind: "landserver_migration_offer".to_string(),
            nonce: "abcd1234abcd1234".to_string(),
            ticket: sign_ticket(&payload, &other_sk),
        };
        let empty_blocked = std::collections::HashSet::new();
        assert!(!is_acceptable_lan_offer(
            &forged_offer,
            "abcd1234abcd1234",
            &pk,
            0,
            &empty_blocked
        ));
        assert!(is_acceptable_lan_offer(
            &valid_offer,
            "abcd1234abcd1234",
            &pk,
            2,
            &empty_blocked
        ));
        assert!(!is_acceptable_lan_offer(
            &valid_offer,
            "abcd1234abcd1234",
            &pk,
            3,
            &empty_blocked
        ));
        let mut blocked = std::collections::HashSet::new();
        blocked.insert(3);
        assert!(!is_acceptable_lan_offer(
            &valid_offer,
            "abcd1234abcd1234",
            &pk,
            0,
            &blocked
        ));
    }

    #[test]
    fn tls_cert_error_classifier_distinguishes_cert_failures() {
        assert!(is_tls_cert_error_message("invalid peer certificate: UnknownIssuer"));
        assert!(is_tls_cert_error_message("error sending request: self-signed certificate"));
        assert!(!is_tls_cert_error_message("tcp connect error: connection refused"));
    }
}

