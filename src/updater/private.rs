use crate::hbbs_http::create_http_client_with_url_no_redirect;
use crate::update_hash::{verify_sha256_reader, Sha256VerificationError};
use hbb_common::{
    anyhow::anyhow,
    bail,
    config::{self, Config},
    log,
    rand::Rng,
    sodiumoxide::crypto::sign::{verify_detached, Signature},
    ResultType,
};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

pub(crate) const MANIFEST_SIGN_DOMAIN: &[u8] = b"LandServer client update v1\n";
const DEFAULT_POLL_INTERVAL_SECS: u64 = 4 * 60 * 60;
const MIN_POLL_INTERVAL_SECS: u64 = 60;
const MAX_POLL_INTERVAL_SECS: u64 = 24 * 60 * 60;
const DEFAULT_MAX_FAILURES: u32 = 3;
const MAX_PRIVATE_BINARY_BYTES: u64 = 300 * 1024 * 1024;
const STATE_FILENAME: &str = "private_update_state.json";
const CACHE_DIRNAME: &str = "private_updates";
const MSI_OLE_MAGIC: [u8; 8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];

pub(crate) fn current_private_update_format() -> &'static str {
    #[cfg(target_os = "windows")]
    {
        if crate::platform::is_msi_installed().unwrap_or(false) {
            return "msi";
        }
        "exe"
    }
    #[cfg(not(target_os = "windows"))]
    {
        "exe"
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct UpdateManifest {
    pub schema_version: u32,
    pub release_guid: String,
    pub channel_guid: String,
    pub app_name: String,
    pub platform: String,
    pub arch: String,
    pub variant: String,
    pub format: String,
    pub version: String,
    pub build_seq: i64,
    pub download_path: String,
    pub file_name: String,
    pub size: u64,
    pub sha256: String,
    pub published_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub migrate_to_channel_guid: Option<String>,
}

#[derive(Debug, Deserialize)]
struct DownloadAuthPayload {
    exp: i64,
    sig: String,
}

#[derive(Debug, Deserialize)]
struct CheckUpdateResponse {
    has_update: bool,
    manifest_json: Option<String>,
    signature_b64: Option<String>,
    download_auth: Option<DownloadAuthPayload>,
    #[serde(default)]
    poll_interval_secs: Option<u64>,
    #[serde(default)]
    max_failures: Option<u32>,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct PendingVerify {
    pub release_guid: String,
    #[serde(default)]
    pub expected_channel_guid: String,
    pub expected_build_seq: i64,
    pub from_version: String,
    pub from_build_seq: i64,
    pub to_version: String,
    pub started_at: i64,
    #[serde(default)]
    pub format: String,
    #[serde(default)]
    pub staged_file_path: String,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct PrivateUpdateState {
    pub last_release_guid: String,
    pub fail_count: u32,
    pub circuit_broken: bool,
    pub pending_verify: Option<PendingVerify>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum PrivateCheckOutcome {
    /// No update available, disabled, or circuit-broken; wait `next_poll_secs` + jitter.
    Idle { next_poll_secs: u64 },
    /// Update is ready or applicable, but an active remote session is in progress.
    DeferredBusy,
    /// Server concurrency limit hit (`429 Retry-After`); back off for `retry_after_secs`.
    RateLimited { retry_after_secs: u64 },
    /// Update process was launched successfully (`--update --silent`).
    Launched,
}

#[derive(Debug)]
enum DownloadFailure {
    RateLimited(u64),
    Gone,
    Error { code: &'static str, detail: String },
}

fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub(crate) fn clamp_poll_interval(secs: Option<u64>) -> u64 {
    secs.unwrap_or(DEFAULT_POLL_INTERVAL_SECS)
        .clamp(MIN_POLL_INTERVAL_SECS, MAX_POLL_INTERVAL_SECS)
}

pub(crate) fn compute_jittered_interval(base_secs: u64) -> Duration {
    let clamped = base_secs.clamp(MIN_POLL_INTERVAL_SECS, MAX_POLL_INTERVAL_SECS);
    let max_jitter = (clamped / 8).min(30 * 60).max(1);
    let jitter = hbb_common::rand::thread_rng().gen_range(0..=max_jitter);
    Duration::from_secs(clamped.saturating_add(jitter))
}

fn state_file_path() -> PathBuf {
    Config::path(STATE_FILENAME)
}

fn cache_dir_path() -> PathBuf {
    Config::path(CACHE_DIRNAME)
}

pub(crate) fn load_state_from_path(path: &Path) -> PrivateUpdateState {
    match fs::read_to_string(path) {
        Ok(content) => serde_json::from_str(&content).unwrap_or_default(),
        Err(_) => PrivateUpdateState::default(),
    }
}

pub(crate) fn save_state_to_path(path: &Path, state: &PrivateUpdateState) -> ResultType<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = path.with_extension("json.tmp");
    let data = serde_json::to_string_pretty(state)?;
    fs::write(&tmp, data)?;
    if let Err(e) = fs::rename(&tmp, path) {
        // On Windows, rename fails if target exists; fall back to direct overwrite.
        let _ = fs::remove_file(path);
        fs::rename(&tmp, path).map_err(|_| e)?;
    }
    Ok(())
}

fn resolve_api_base_url() -> Option<String> {
    let base = crate::common::get_api_server(
        Config::get_option("api-server"),
        Config::get_option("custom-rendezvous-server"),
    );
    let trimmed = base.trim().trim_end_matches('/');
    if trimmed.is_empty() || crate::is_public(trimmed) {
        return None;
    }
    if !trimmed.starts_with("http://") && !trimmed.starts_with("https://") {
        return None;
    }
    Some(trimmed.to_string())
}

/// Cryptographically verifies `manifest_json` against `pubkey_b64` using Ed25519
/// detached signature + domain separation, and validates every identity, version,
/// path, size, and SHA-256 invariant before trusting the manifest.
pub(crate) fn verify_and_validate_manifest(
    manifest_json: &str,
    signature_b64: &str,
    pubkey_b64: &str,
    expected_channel_guid: &str,
    expected_app_name: &str,
    expected_platform: &str,
    expected_arch: &str,
    expected_variant: &str,
    expected_format: &str,
    local_build_seq: i64,
) -> Result<UpdateManifest, (&'static str, String)> {
    let pk = crate::common::get_rs_pk(pubkey_b64).ok_or_else(|| {
        (
            "SIG_INVALID",
            "Embedded server public key is invalid".to_string(),
        )
    })?;
    let sig_bytes = crate::decode64(signature_b64.trim())
        .map_err(|_| ("SIG_INVALID", "Malformed signature base64".to_string()))?;
    let sig = Signature::from_bytes(&sig_bytes)
        .map_err(|_| ("SIG_INVALID", "Malformed Ed25519 signature length".to_string()))?;

    let mut signed_msg = Vec::with_capacity(MANIFEST_SIGN_DOMAIN.len() + manifest_json.len());
    signed_msg.extend_from_slice(MANIFEST_SIGN_DOMAIN);
    signed_msg.extend_from_slice(manifest_json.as_bytes());
    if !verify_detached(&sig, &signed_msg, &pk) {
        return Err((
            "SIG_INVALID",
            "Ed25519 signature verification failed for update manifest".to_string(),
        ));
    }

    let manifest: UpdateManifest = serde_json::from_str(manifest_json).map_err(|e| {
        (
            "MANIFEST_INVALID",
            format!("Failed to parse signed manifest JSON: {}", e),
        )
    })?;

    if manifest.schema_version != 1 {
        return Err((
            "MANIFEST_INVALID",
            format!("Unsupported manifest schema_version {}", manifest.schema_version),
        ));
    }
    if !manifest
        .channel_guid
        .eq_ignore_ascii_case(expected_channel_guid)
    {
        return Err((
            "CHANNEL_MISMATCH",
            format!(
                "Manifest channel '{}' does not match local '{}'",
                manifest.channel_guid, expected_channel_guid
            ),
        ));
    }
    if manifest.app_name != expected_app_name {
        return Err((
            "APP_NAME_MISMATCH",
            format!(
                "Manifest app_name '{}' does not match local '{}'",
                manifest.app_name, expected_app_name
            ),
        ));
    }
    if (expected_format != "exe" && expected_format != "msi")
        || manifest.platform != expected_platform
        || manifest.arch != expected_arch
        || manifest.variant != expected_variant
        || manifest.format != expected_format
    {
        return Err((
            "ARCH_MISMATCH",
            format!(
                "Manifest target {}/{}/{}/{} does not match local {}/{}/{}/{}",
                manifest.platform,
                manifest.arch,
                manifest.variant,
                manifest.format,
                expected_platform,
                expected_arch,
                expected_variant,
                expected_format
            ),
        ));
    }
    let is_migration = match manifest
        .migrate_to_channel_guid
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(target_ch) if !target_ch.eq_ignore_ascii_case(expected_channel_guid) => {
            if manifest.build_seq <= 0 {
                return Err((
                    "MANIFEST_INVALID",
                    format!(
                        "Cross-channel migration manifest build_seq {} must be positive",
                        manifest.build_seq
                    ),
                ));
            }
            true
        }
        _ => false,
    };
    if !is_migration && manifest.build_seq <= local_build_seq {
        return Err((
            "DOWNGRADE_BLOCKED",
            format!(
                "Manifest build_seq {} is not newer than local {}",
                manifest.build_seq, local_build_seq
            ),
        ));
    }
    let expected_prefix = format!("/api/client-update/download/{}", manifest.release_guid);
    if manifest.download_path != expected_prefix
        || manifest.download_path.contains("..")
        || manifest.download_path.contains("://")
        || manifest.download_path.contains('?')
    {
        return Err((
            "URL_INVALID",
            format!("Rejected unsafe download_path '{}'", manifest.download_path),
        ));
    }
    if manifest.size == 0 || manifest.size > MAX_PRIVATE_BINARY_BYTES {
        return Err((
            "SIZE_INVALID",
            format!("Invalid manifest binary size {}", manifest.size),
        ));
    }
    if manifest.sha256.len() != 64 || !manifest.sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err((
            "SHA256_INVALID",
            "Manifest sha256 is malformed".to_string(),
        ));
    }

    Ok(manifest)
}

/// Applies failure accounting and trips the circuit breaker after `max_failures`
/// consecutive failures for the same `release_guid`.
pub(crate) fn record_release_failure(
    state: &mut PrivateUpdateState,
    release_guid: &str,
    max_failures: u32,
) -> (u32, bool) {
    let limit = max_failures.clamp(1, 10);
    if state.last_release_guid != release_guid {
        state.last_release_guid = release_guid.to_string();
        state.fail_count = 1;
        state.circuit_broken = false;
    } else {
        state.fail_count = state.fail_count.saturating_add(1);
    }
    if state.fail_count >= limit {
        state.circuit_broken = true;
    }
    (state.fail_count, state.circuit_broken)
}

pub(crate) fn is_release_circuit_broken(state: &PrivateUpdateState, release_guid: &str) -> bool {
    state.circuit_broken && state.last_release_guid == release_guid
}

/// Reconciles `pending_verify` after service startup and returns an optional report payload.
pub(crate) fn reconcile_pending_verify_in_state(
    state: &mut PrivateUpdateState,
    current_channel_guid: &str,
    current_build_seq: i64,
    max_failures: u32,
) -> Option<(PendingVerify, &'static str, u32, &'static str, String)> {
    let pending = state.pending_verify.take()?;
    let expected_ch = pending.expected_channel_guid.trim();
    if !expected_ch.is_empty() && !current_channel_guid.eq_ignore_ascii_case(expected_ch) {
        let (fails, tripped) =
            record_release_failure(state, &pending.release_guid, max_failures);
        let report_state = if tripped { "circuit_broken" } else { "failed" };
        let detail = format!(
            "Service restarted on channel '{}' (expected '{}')",
            current_channel_guid, expected_ch
        );
        return Some((
            pending,
            report_state,
            fails,
            "POST_UPDATE_CHANNEL_MISMATCH",
            detail,
        ));
    }
    if current_build_seq >= pending.expected_build_seq {
        state.last_release_guid = pending.release_guid.clone();
        state.fail_count = 0;
        state.circuit_broken = false;
        Some((pending, "succeeded", 0, "", String::new()))
    } else {
        let (fails, tripped) =
            record_release_failure(state, &pending.release_guid, max_failures);
        let report_state = if tripped { "circuit_broken" } else { "failed" };
        let detail = format!(
            "Service restarted on build_seq {} (expected >= {})",
            current_build_seq, pending.expected_build_seq
        );
        Some((
            pending,
            report_state,
            fails,
            "POST_UPDATE_SEQ_MISMATCH",
            detail,
        ))
    }
}

fn post_report(
    api_base: &str,
    release_guid: &str,
    from_version: &str,
    from_build_seq: i64,
    to_version: &str,
    to_build_seq: i64,
    state: &str,
    fail_count: u32,
    error_code: &str,
    error_detail: &str,
) {
    let url = format!("{}/api/client-update/report", api_base);
    let body = serde_json::json!({
        "id": Config::get_id(),
        "uuid": crate::encode64(hbb_common::get_uuid()),
        "custom_client_guid": crate::common::get_custom_client_guid(),
        "release_guid": release_guid,
        "from_version": from_version,
        "from_build_seq": from_build_seq,
        "to_version": to_version,
        "to_build_seq": to_build_seq,
        "state": state,
        "fail_count": fail_count,
        "error_code": error_code,
        "error_detail": error_detail,
        "platform": super::current_update_platform(),
        "arch": std::env::consts::ARCH,
        "variant": crate::common::current_client_variant(),
        "format": current_private_update_format(),
    });
    let client = create_http_client_with_url_no_redirect(&url, Duration::from_secs(20));
    if let Err(e) = client.post(&url).json(&body).send() {
        log::warn!(
            "[private-update] failed to report state={} for {}: {}",
            state,
            release_guid,
            e
        );
    }
}

pub(crate) fn reconcile_pending_verify_on_startup() {
    if !crate::is_custom_client() {
        return;
    }
    let cc_guid = crate::common::get_custom_client_guid();
    let local_seq = crate::common::get_custom_client_build_seq();
    if cc_guid.is_empty() || local_seq <= 0 {
        return;
    }
    let path = state_file_path();
    let mut state = load_state_from_path(&path);
    let Some((pending, report_state, fail_count, err_code, err_detail)) =
        reconcile_pending_verify_in_state(&mut state, &cc_guid, local_seq, DEFAULT_MAX_FAILURES)
    else {
        return;
    };
    let _ = save_state_to_path(&path, &state);
    if !pending.staged_file_path.is_empty() {
        super::remove_update_file(Path::new(&pending.staged_file_path));
    }
    if report_state == "succeeded" {
        // Clean up cached installer on successful upgrade
        for ext in ["exe", "msi"] {
            let cached = cache_dir_path().join(format!("{}.{}", pending.release_guid, ext));
            super::remove_update_file(&cached);
            let part = cache_dir_path().join(format!("{}.{}.part", pending.release_guid, ext));
            super::remove_update_file(&part);
        }
        log::info!(
            "[private-update] upgrade to {} (#{}) verified on startup",
            pending.release_guid,
            local_seq
        );
    } else {
        log::error!(
            "[private-update] post-update verification failed for {}: {} (fails={})",
            pending.release_guid,
            err_detail,
            fail_count
        );
    }
    if let Some(api_base) = resolve_api_base_url() {
        post_report(
            &api_base,
            &pending.release_guid,
            &pending.from_version,
            pending.from_build_seq,
            &pending.to_version,
            pending.expected_build_seq,
            report_state,
            fail_count,
            err_code,
            &err_detail,
        );
    }
}

fn verify_artifact_and_sha256(
    path: &Path,
    expected_format: &str,
    expected_size: u64,
    expected_sha256: &str,
) -> ResultType<()> {
    let meta = fs::symlink_metadata(path)?;
    if !meta.file_type().is_file() {
        bail!("Cached update artifact is not a regular file");
    }
    if meta.len() != expected_size {
        bail!(
            "Update artifact size mismatch: expected {}, got {}",
            expected_size,
            meta.len()
        );
    }
    let mut file = fs::File::open(path)?;
    match expected_format {
        "exe" => {
            let mut magic = [0u8; 2];
            file.read_exact(&mut magic)?;
            if &magic != b"MZ" {
                bail!("Update artifact is not a valid Windows PE executable");
            }
        }
        "msi" => {
            let mut magic = [0u8; 8];
            file.read_exact(&mut magic)?;
            if magic != MSI_OLE_MAGIC {
                bail!("Update artifact is not a valid Windows MSI package");
            }
        }
        other => bail!("Unsupported private update format '{}'", other),
    }
    file.seek(SeekFrom::Start(0))?;
    match verify_sha256_reader(&mut file, expected_sha256) {
        Ok(()) => Ok(()),
        Err(Sha256VerificationError::InvalidExpected) => bail!("Invalid expected SHA256"),
        Err(Sha256VerificationError::Mismatch {
            expected_sha256,
            actual_sha256,
        }) => bail!(
            "SHA256 mismatch: expected {}, got {}",
            expected_sha256,
            actual_sha256
        ),
        Err(Sha256VerificationError::Io(e)) => Err(e.into()),
    }
}

fn download_verified_private_binary(
    api_base: &str,
    manifest: &UpdateManifest,
    auth: &DownloadAuthPayload,
) -> Result<PathBuf, DownloadFailure> {
    let dir = cache_dir_path();
    fs::create_dir_all(&dir).map_err(|e| DownloadFailure::Error {
        code: "CACHE_DIR_ERROR",
        detail: format!("Failed to create private_updates dir: {}", e),
    })?;
    let ext = if manifest.format == "msi" { "msi" } else { "exe" };
    let final_path = dir.join(format!("{}.{}", manifest.release_guid, ext));
    let part_path = dir.join(format!("{}.{}.part", manifest.release_guid, ext));

    // Reuse previously downloaded & verified binary (e.g., after pending_idle deferral)
    if final_path.exists() {
        if verify_artifact_and_sha256(
            &final_path,
            &manifest.format,
            manifest.size,
            &manifest.sha256,
        )
        .is_ok()
        {
            return Ok(final_path);
        }
        super::remove_update_file(&final_path);
    }

    let peer_id = Config::get_id();
    let download_url = format!(
        "{}{}?pid={}&exp={}&sig={}",
        api_base, manifest.download_path, peer_id, auth.exp, auth.sig
    );

    let mut resume_offset: u64 = fs::symlink_metadata(&part_path)
        .ok()
        .filter(|m| m.file_type().is_file())
        .map(|m| m.len())
        .unwrap_or(0);
    if resume_offset >= manifest.size {
        super::remove_update_file(&part_path);
        resume_offset = 0;
    }

    let client = create_http_client_with_url_no_redirect(&download_url, Duration::from_secs(600));
    let mut req = client.get(&download_url);
    if resume_offset > 0 {
        req = req.header(
            reqwest::header::RANGE,
            format!("bytes={}-", resume_offset),
        );
    }
    let mut resp = req.send().map_err(|e| DownloadFailure::Error {
        code: "DOWNLOAD_FAILED",
        detail: format!("HTTP download request failed: {}", e),
    })?;

    let status = resp.status();
    if status == reqwest::StatusCode::TOO_MANY_REQUESTS {
        let retry_after = resp
            .headers()
            .get(reqwest::header::RETRY_AFTER)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(30)
            .clamp(5, 600);
        return Err(DownloadFailure::RateLimited(retry_after));
    }
    if status == reqwest::StatusCode::GONE {
        super::remove_update_file(&part_path);
        return Err(DownloadFailure::Gone);
    }
    if status.is_redirection() {
        return Err(DownloadFailure::Error {
            code: "REDIRECT_BLOCKED",
            detail: format!("Blocked unexpected redirect ({}) during update download", status),
        });
    }
    if status == reqwest::StatusCode::RANGE_NOT_SATISFIABLE && resume_offset > 0 {
        super::remove_update_file(&part_path);
        return Err(DownloadFailure::Error {
            code: "RANGE_RESET",
            detail: "Partial update file range reset; will retry cleanly".to_string(),
        });
    }
    if status != reqwest::StatusCode::OK && status != reqwest::StatusCode::PARTIAL_CONTENT {
        return Err(DownloadFailure::Error {
            code: "DOWNLOAD_HTTP_ERROR",
            detail: format!("Unexpected HTTP status {} downloading update", status),
        });
    }

    let append_mode = status == reqwest::StatusCode::PARTIAL_CONTENT && resume_offset > 0;
    let mut file = if append_mode {
        fs::OpenOptions::new()
            .write(true)
            .append(true)
            .open(&part_path)
    } else {
        fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&part_path)
    }
    .map_err(|e| DownloadFailure::Error {
        code: "DISK_WRITE_ERROR",
        detail: format!("Failed to open partial update file: {}", e),
    })?;

    let max_remaining = if append_mode {
        manifest.size.saturating_sub(resume_offset)
    } else {
        manifest.size
    };
    let mut limited = (&mut resp).take(max_remaining.saturating_add(1));
    let mut buf = [0u8; 64 * 1024];
    let mut written: u64 = 0;
    loop {
        let n = limited.read(&mut buf).map_err(|e| DownloadFailure::Error {
            code: "DOWNLOAD_INTERRUPTED",
            detail: format!("Stream read error: {}", e),
        })?;
        if n == 0 {
            break;
        }
        written = written.saturating_add(n as u64);
        if written > max_remaining {
            drop(file);
            super::remove_update_file(&part_path);
            return Err(DownloadFailure::Error {
                code: "SIZE_MISMATCH",
                detail: "Downloaded stream exceeded declared manifest size".to_string(),
            });
        }
        file.write_all(&buf[..n]).map_err(|e| DownloadFailure::Error {
            code: "DISK_WRITE_ERROR",
            detail: format!("Failed writing update chunk: {}", e),
        })?;
    }
    file.flush().ok();
    drop(file);

    if let Err(e) = verify_artifact_and_sha256(
        &part_path,
        &manifest.format,
        manifest.size,
        &manifest.sha256,
    ) {
        super::remove_update_file(&part_path);
        return Err(DownloadFailure::Error {
            code: "SHA256_MISMATCH",
            detail: e.to_string(),
        });
    }

    let _ = fs::remove_file(&final_path);
    fs::rename(&part_path, &final_path).map_err(|e| DownloadFailure::Error {
        code: "DISK_WRITE_ERROR",
        detail: format!("Failed to finalize verified update binary: {}", e),
    })?;

    Ok(final_path)
}

#[cfg(target_os = "windows")]
fn launch_silent_windows_update(
    file_path: &Path,
    expected_format: &str,
    expected_sha256: &str,
    on_staged: &mut dyn FnMut(&str),
) -> Result<(), (&'static str, String)> {
    let Some(p) = file_path.to_str() else {
        return Err(("LAUNCH_FAILED", "Non-UTF8 update file path".to_string()));
    };
    let Some(session_id) = crate::platform::get_current_process_session_id() else {
        return Err((
            "LAUNCH_FAILED",
            format!(
                "Failed to resolve session id: {}",
                std::io::Error::last_os_error()
            ),
        ));
    };
    let update_file =
        crate::platform::copy_and_verify_update_file_sha256(p, expected_sha256).map_err(|e| {
            (
                "TOCTOU_VERIFY_FAILED",
                format!("Failed copying verified update artifact: {}", e),
            )
        })?;
    let update_path = match update_file.path_str() {
        Ok(path) => path.to_owned(),
        Err(e) => {
            update_file.cleanup();
            return Err(("LAUNCH_FAILED", e.to_string()));
        }
    };

    let cmd = match expected_format {
        "exe" => {
            // Compile-time embedded custom clients carry their own signed config inside the EXE;
            // intentionally skip ProgramData\RustDesk\RustDeskCustomClientStaging to prevent TOCTOU
            // and white-label path leakage.
            format!("\"{}\" --update --silent", update_path)
        }
        "msi" => match crate::platform::build_silent_msi_exec_command(&update_path) {
            Ok(c) => c,
            Err(e) => {
                update_file.cleanup();
                return Err((
                    "LAUNCH_FAILED",
                    format!("Failed building silent msiexec command: {}", e),
                ));
            }
        },
        other => {
            update_file.cleanup();
            return Err((
                "UNSUPPORTED_FORMAT",
                format!("Unsupported private update format '{}'", other),
            ));
        }
    };

    // Persist staged temp path (needed especially for MSI cleanup on next startup) BEFORE spawning.
    on_staged(&update_path);

    match crate::platform::launch_privileged_process(session_id, &cmd) {
        Ok(h) if !h.is_null() => {
            unsafe {
                winapi::um::handleapi::CloseHandle(h);
            }
            Ok(())
        }
        Ok(_) => {
            update_file.cleanup();
            Err((
                "LAUNCH_FAILED",
                "launch_privileged_process returned null handle".to_string(),
            ))
        }
        Err(e) => {
            update_file.cleanup();
            Err((
                "LAUNCH_FAILED",
                format!("Failed to launch silent updater: {}", e),
            ))
        }
    }
}

#[cfg(not(target_os = "windows"))]
fn launch_silent_windows_update(
    _file_path: &Path,
    _expected_format: &str,
    _expected_sha256: &str,
    _on_staged: &mut dyn FnMut(&str),
) -> Result<(), (&'static str, String)> {
    Err((
        "UNSUPPORTED_PLATFORM",
        "Private silent update execution is only enabled on Windows".to_string(),
    ))
}

pub(crate) fn check_private_update(manually: bool) -> ResultType<PrivateCheckOutcome> {
    if !crate::is_custom_client() {
        return Ok(PrivateCheckOutcome::Idle {
            next_poll_secs: DEFAULT_POLL_INTERVAL_SECS,
        });
    }
    if config::is_disable_installation() {
        return Ok(PrivateCheckOutcome::Idle {
            next_poll_secs: DEFAULT_POLL_INTERVAL_SECS,
        });
    }
    if !(manually || crate::common::is_private_auto_update_enabled()) {
        log::debug!("[private-update] auto-update disabled by configuration");
        return Ok(PrivateCheckOutcome::Idle {
            next_poll_secs: DEFAULT_POLL_INTERVAL_SECS,
        });
    }

    let cc_guid = crate::common::get_custom_client_guid();
    let local_seq = crate::common::get_custom_client_build_seq();
    if cc_guid.is_empty() || local_seq <= 0 {
        log::debug!("[private-update] skipping: missing embedded custom-client-guid or build-seq");
        return Ok(PrivateCheckOutcome::Idle {
            next_poll_secs: DEFAULT_POLL_INTERVAL_SECS,
        });
    }

    let Some(api_base) = resolve_api_base_url() else {
        log::debug!("[private-update] skipping: no private api-server configured");
        return Ok(PrivateCheckOutcome::Idle {
            next_poll_secs: DEFAULT_POLL_INTERVAL_SECS,
        });
    };

    let local_format = current_private_update_format();
    let check_url = format!("{}/api/client-update/check", api_base);
    let req_body = serde_json::json!({
        "id": Config::get_id(),
        "uuid": crate::encode64(hbb_common::get_uuid()),
        "custom_client_guid": cc_guid,
        "version": crate::VERSION,
        "build_seq": local_seq,
        "platform": super::current_update_platform(),
        "arch": std::env::consts::ARCH,
        "variant": crate::common::current_client_variant(),
        "format": local_format,
    });

    let client = create_http_client_with_url_no_redirect(&check_url, Duration::from_secs(30));
    let resp = client.post(&check_url).json(&req_body).send()?;
    if !resp.status().is_success() {
        bail!(
            "[private-update] check endpoint returned HTTP {}",
            resp.status()
        );
    }
    let check: CheckUpdateResponse = resp.json()?;
    let next_poll_secs = clamp_poll_interval(check.poll_interval_secs);
    let max_failures = check.max_failures.unwrap_or(DEFAULT_MAX_FAILURES).clamp(1, 10);

    if !check.has_update {
        return Ok(PrivateCheckOutcome::Idle { next_poll_secs });
    }

    let (Some(manifest_json), Some(signature_b64), Some(download_auth)) =
        (check.manifest_json, check.signature_b64, check.download_auth)
    else {
        bail!("[private-update] incomplete update payload from server");
    };

    let app_name = crate::get_app_name();
    let manifest = match verify_and_validate_manifest(
        &manifest_json,
        &signature_b64,
        crate::common::CUSTOM_CLIENT_SIGNING_PUBKEY,
        &cc_guid,
        &app_name,
        super::current_update_platform(),
        std::env::consts::ARCH,
        crate::common::current_client_variant(),
        local_format,
        local_seq,
    ) {
        Ok(m) => m,
        Err((code, detail)) => {
            log::error!("[private-update] manifest rejected [{}]: {}", code, detail);
            // Best-effort extract release_guid for security audit visibility
            let raw_rel = serde_json::from_str::<serde_json::Value>(&manifest_json)
                .ok()
                .and_then(|v| v.get("release_guid").and_then(|s| s.as_str()).map(String::from))
                .unwrap_or_default();
            if !raw_rel.is_empty() {
                post_report(
                    &api_base,
                    &raw_rel,
                    crate::VERSION,
                    local_seq,
                    "",
                    0,
                    "failed",
                    1,
                    code,
                    &detail,
                );
            }
            return Ok(PrivateCheckOutcome::Idle { next_poll_secs });
        }
    };

    let state_path = state_file_path();
    let mut state = load_state_from_path(&state_path);
    if !manually && is_release_circuit_broken(&state, &manifest.release_guid) {
        log::warn!(
            "[private-update] release {} (#{}) is circuit-broken after {} failures; skipping",
            manifest.release_guid,
            manifest.build_seq,
            state.fail_count
        );
        return Ok(PrivateCheckOutcome::Idle { next_poll_secs });
    }

    // Idle guard #1: defer before downloading if a remote session is active
    if !super::has_no_active_conns() {
        post_report(
            &api_base,
            &manifest.release_guid,
            crate::VERSION,
            local_seq,
            &manifest.version,
            manifest.build_seq,
            "pending_idle",
            state.fail_count,
            "",
            "",
        );
        return Ok(PrivateCheckOutcome::DeferredBusy);
    }

    post_report(
        &api_base,
        &manifest.release_guid,
        crate::VERSION,
        local_seq,
        &manifest.version,
        manifest.build_seq,
        "downloading",
        state.fail_count,
        "",
        "",
    );

    let verified_binary = match download_verified_private_binary(&api_base, &manifest, &download_auth)
    {
        Ok(p) => p,
        Err(DownloadFailure::RateLimited(retry_secs)) => {
            let jitter: u64 = hbb_common::rand::thread_rng().gen_range(5..=60);
            log::info!(
                "[private-update] server busy (429), retrying in {}s",
                retry_secs + jitter
            );
            return Ok(PrivateCheckOutcome::RateLimited {
                retry_after_secs: retry_secs + jitter,
            });
        }
        Err(DownloadFailure::Gone) => {
            log::info!(
                "[private-update] release {} is paused or revoked (410 Gone)",
                manifest.release_guid
            );
            return Ok(PrivateCheckOutcome::Idle { next_poll_secs });
        }
        Err(DownloadFailure::Error { code, detail }) => {
            let (fails, tripped) =
                record_release_failure(&mut state, &manifest.release_guid, max_failures);
            let _ = save_state_to_path(&state_path, &state);
            let report_state = if tripped { "circuit_broken" } else { "failed" };
            log::error!(
                "[private-update] download failed [{}] (fails={}, broken={}): {}",
                code,
                fails,
                tripped,
                detail
            );
            post_report(
                &api_base,
                &manifest.release_guid,
                crate::VERSION,
                local_seq,
                &manifest.version,
                manifest.build_seq,
                report_state,
                fails,
                code,
                &detail,
            );
            return Ok(PrivateCheckOutcome::Idle { next_poll_secs });
        }
    };

    // Idle guard #2: re-check right before launching silent overwrite
    if !super::has_no_active_conns() {
        post_report(
            &api_base,
            &manifest.release_guid,
            crate::VERSION,
            local_seq,
            &manifest.version,
            manifest.build_seq,
            "pending_idle",
            state.fail_count,
            "",
            "",
        );
        return Ok(PrivateCheckOutcome::DeferredBusy);
    }

    // Persist pending_verify BEFORE launching updater so restart verifies upgrade outcome
    let expected_channel_guid = manifest
        .migrate_to_channel_guid
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&manifest.channel_guid)
        .to_string();
    state.pending_verify = Some(PendingVerify {
        release_guid: manifest.release_guid.clone(),
        expected_channel_guid,
        expected_build_seq: manifest.build_seq,
        from_version: crate::VERSION.to_string(),
        from_build_seq: local_seq,
        to_version: manifest.version.clone(),
        started_at: now_unix_secs(),
        format: manifest.format.clone(),
        staged_file_path: String::new(),
    });
    let _ = save_state_to_path(&state_path, &state);

    post_report(
        &api_base,
        &manifest.release_guid,
        crate::VERSION,
        local_seq,
        &manifest.version,
        manifest.build_seq,
        "installing",
        state.fail_count,
        "",
        "",
    );

    let mut on_staged = |staged_path: &str| {
        if let Some(ref mut pending) = state.pending_verify {
            pending.staged_file_path = staged_path.to_string();
        }
        let _ = save_state_to_path(&state_path, &state);
    };

    if let Err((code, detail)) = launch_silent_windows_update(
        &verified_binary,
        &manifest.format,
        &manifest.sha256,
        &mut on_staged,
    ) {
        state.pending_verify = None;
        let (fails, tripped) =
            record_release_failure(&mut state, &manifest.release_guid, max_failures);
        let _ = save_state_to_path(&state_path, &state);
        let report_state = if tripped { "circuit_broken" } else { "failed" };
        log::error!(
            "[private-update] launch failed [{}] (fails={}, broken={}): {}",
            code,
            fails,
            tripped,
            detail
        );
        post_report(
            &api_base,
            &manifest.release_guid,
            crate::VERSION,
            local_seq,
            &manifest.version,
            manifest.build_seq,
            report_state,
            fails,
            code,
            &detail,
        );
        return Ok(PrivateCheckOutcome::Idle { next_poll_secs });
    }

    log::info!(
        "[private-update] launched silent updater for {} ({} #{})",
        manifest.release_guid,
        manifest.version,
        manifest.build_seq
    );
    Ok(PrivateCheckOutcome::Launched)
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::sodiumoxide::crypto::sign;

    fn sign_test_manifest(manifest: &UpdateManifest, sk: &sign::SecretKey) -> (String, String) {
        let json = serde_json::to_string(manifest).unwrap();
        let mut msg = Vec::new();
        msg.extend_from_slice(MANIFEST_SIGN_DOMAIN);
        msg.extend_from_slice(json.as_bytes());
        let sig = sign::sign_detached(&msg, sk);
        (json, crate::encode64(sig.to_bytes()))
    }

    fn sample_manifest() -> UpdateManifest {
        UpdateManifest {
            schema_version: 1,
            release_guid: "11111111-1111-1111-1111-111111111111".to_string(),
            channel_guid: "22222222-2222-2222-2222-222222222222".to_string(),
            app_name: "JLRemote".to_string(),
            platform: "windows".to_string(),
            arch: "x86_64".to_string(),
            variant: "flutter".to_string(),
            format: "exe".to_string(),
            version: "1.5.5".to_string(),
            build_seq: 3,
            download_path: "/api/client-update/download/11111111-1111-1111-1111-111111111111"
                .to_string(),
            file_name: "JLRemote.exe".to_string(),
            size: 123456,
            sha256: "a".repeat(64),
            published_at: "2026-12-27T09:00:00Z".to_string(),
            migrate_to_channel_guid: None,
        }
    }

    #[test]
    fn manifest_verification_enforces_signature_channel_variant_and_monotonic_seq() {
        let (pk, sk) = sign::gen_keypair();
        let pk_b64 = crate::encode64(&pk.0);
        let manifest = sample_manifest();
        let (json, sig) = sign_test_manifest(&manifest, &sk);

        // Happy path
        let ok = verify_and_validate_manifest(
            &json,
            &sig,
            &pk_b64,
            "22222222-2222-2222-2222-222222222222",
            "JLRemote",
            "windows",
            "x86_64",
            "flutter",
            "exe",
            2,
        )
        .unwrap();
        assert_eq!(ok.build_seq, 3);

        // Tampered manifest fails signature check
        let tampered = json.replace("\"build_seq\":3", "\"build_seq\":4");
        assert_eq!(
            verify_and_validate_manifest(
                &tampered,
                &sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "exe",
                2
            )
            .unwrap_err()
            .0,
            "SIG_INVALID"
        );

        // Wrong channel_guid blocked (winout vs win10 isolation)
        assert_eq!(
            verify_and_validate_manifest(
                &json,
                &sig,
                &pk_b64,
                "99999999-9999-9999-9999-999999999999",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "exe",
                2
            )
            .unwrap_err()
            .0,
            "CHANNEL_MISMATCH"
        );

        // Win7 Sciter x64 MUST reject Flutter x64 manifest
        assert_eq!(
            verify_and_validate_manifest(
                &json,
                &sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "sciter",
                "exe",
                2
            )
            .unwrap_err()
            .0,
            "ARCH_MISMATCH"
        );

        // MSI client MUST reject EXE manifest, and EXE client MUST reject MSI manifest
        assert_eq!(
            verify_and_validate_manifest(
                &json,
                &sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "msi",
                2
            )
            .unwrap_err()
            .0,
            "ARCH_MISMATCH"
        );
        let mut msi_manifest = sample_manifest();
        msi_manifest.format = "msi".to_string();
        msi_manifest.file_name = "JLRemote.msi".to_string();
        let (msi_json, msi_sig) = sign_test_manifest(&msi_manifest, &sk);
        assert_eq!(
            verify_and_validate_manifest(
                &msi_json,
                &msi_sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "msi",
                2
            )
            .unwrap()
            .format,
            "msi"
        );
        assert_eq!(
            verify_and_validate_manifest(
                &msi_json,
                &msi_sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "exe",
                2
            )
            .unwrap_err()
            .0,
            "ARCH_MISMATCH"
        );

        // Win7 Sciter x64 MSI accepts matching sciter/x86_64/msi and rejects flutter/x86_64/msi
        let mut sciter_msi = sample_manifest();
        sciter_msi.variant = "sciter".to_string();
        sciter_msi.format = "msi".to_string();
        sciter_msi.file_name = "JLRemote-win7-legacy-x64.msi".to_string();
        let (sciter_msi_json, sciter_msi_sig) = sign_test_manifest(&sciter_msi, &sk);
        let sciter_msi_ok = verify_and_validate_manifest(
            &sciter_msi_json,
            &sciter_msi_sig,
            &pk_b64,
            "22222222-2222-2222-2222-222222222222",
            "JLRemote",
            "windows",
            "x86_64",
            "sciter",
            "msi",
            2,
        )
        .unwrap();
        assert_eq!(sciter_msi_ok.variant, "sciter");
        assert_eq!(sciter_msi_ok.format, "msi");
        assert_eq!(
            verify_and_validate_manifest(
                &sciter_msi_json,
                &sciter_msi_sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "msi",
                2
            )
            .unwrap_err()
            .0,
            "ARCH_MISMATCH"
        );

        // Same or older build_seq blocked (anti-downgrade / anti-loop)
        assert_eq!(
            verify_and_validate_manifest(
                &json,
                &sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "exe",
                3
            )
            .unwrap_err()
            .0,
            "DOWNGRADE_BLOCKED"
        );

        // External URL in download_path rejected even if signed
        let mut bad_url = sample_manifest();
        bad_url.download_path = "https://evil.example.com/a.exe".to_string();
        let (bad_json, bad_sig) = sign_test_manifest(&bad_url, &sk);
        assert_eq!(
            verify_and_validate_manifest(
                &bad_json,
                &bad_sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "exe",
                2
            )
            .unwrap_err()
            .0,
            "URL_INVALID"
        );

        // Signed cross-channel migration (A #5 -> B #1) is accepted despite target build_seq < local
        let mut mig = sample_manifest();
        mig.build_seq = 1;
        mig.migrate_to_channel_guid = Some("33333333-3333-3333-3333-333333333333".to_string());
        let (mig_json, mig_sig) = sign_test_manifest(&mig, &sk);
        let mig_ok = verify_and_validate_manifest(
            &mig_json,
            &mig_sig,
            &pk_b64,
            "22222222-2222-2222-2222-222222222222",
            "JLRemote",
            "windows",
            "x86_64",
            "flutter",
            "exe",
            5,
        )
        .unwrap();
        assert_eq!(
            mig_ok.migrate_to_channel_guid.as_deref(),
            Some("33333333-3333-3333-3333-333333333333")
        );

        // Tampering migrate_to_channel_guid breaks Ed25519 signature
        let mig_tampered = mig_json.replace(
            "33333333-3333-3333-3333-333333333333",
            "44444444-4444-4444-4444-444444444444",
        );
        assert_eq!(
            verify_and_validate_manifest(
                &mig_tampered,
                &mig_sig,
                &pk_b64,
                "22222222-2222-2222-2222-222222222222",
                "JLRemote",
                "windows",
                "x86_64",
                "flutter",
                "exe",
                5,
            )
            .unwrap_err()
            .0,
            "SIG_INVALID"
        );
    }

    #[test]
    fn artifact_magic_validation_distinguishes_pe_exe_and_ole_msi() {
        use sha2::{Digest, Sha256};

        let dir = std::env::temp_dir().join(format!(
            "private-update-magic-test-{}",
            hbb_common::rand::random::<u64>()
        ));
        fs::create_dir_all(&dir).unwrap();

        let exe_bytes = b"MZ\x90\x00\x03\x00\x00\x00fake-pe";
        let exe_sha = hex::encode(Sha256::digest(exe_bytes));
        let exe_path = dir.join("test.exe");
        fs::write(&exe_path, exe_bytes).unwrap();

        let mut msi_bytes = MSI_OLE_MAGIC.to_vec();
        msi_bytes.extend_from_slice(b"fake-msi-payload");
        let msi_sha = hex::encode(Sha256::digest(&msi_bytes));
        let msi_path = dir.join("test.msi");
        fs::write(&msi_path, &msi_bytes).unwrap();

        assert!(verify_artifact_and_sha256(&exe_path, "exe", exe_bytes.len() as u64, &exe_sha).is_ok());
        assert!(verify_artifact_and_sha256(&exe_path, "msi", exe_bytes.len() as u64, &exe_sha).is_err());
        assert!(verify_artifact_and_sha256(&msi_path, "msi", msi_bytes.len() as u64, &msi_sha).is_ok());
        assert!(verify_artifact_and_sha256(&msi_path, "exe", msi_bytes.len() as u64, &msi_sha).is_err());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn circuit_breaker_trips_at_threshold_and_resets_on_new_release() {
        let mut st = PrivateUpdateState::default();
        assert_eq!(record_release_failure(&mut st, "rel-1", 3), (1, false));
        assert!(!is_release_circuit_broken(&st, "rel-1"));
        assert_eq!(record_release_failure(&mut st, "rel-1", 3), (2, false));
        assert_eq!(record_release_failure(&mut st, "rel-1", 3), (3, true));
        assert!(is_release_circuit_broken(&st, "rel-1"));
        // New release unlocks circuit breaker
        assert!(!is_release_circuit_broken(&st, "rel-2"));
        assert_eq!(record_release_failure(&mut st, "rel-2", 3), (1, false));
        assert!(!st.circuit_broken);
    }

    #[test]
    fn startup_reconciliation_detects_success_and_silent_rollback_loop() {
        let ch_a = "22222222-2222-2222-2222-222222222222";
        let ch_b = "33333333-3333-3333-3333-333333333333";
        let mut st = PrivateUpdateState {
            last_release_guid: "rel-2".to_string(),
            fail_count: 1,
            circuit_broken: false,
            pending_verify: Some(PendingVerify {
                release_guid: "rel-2".to_string(),
                expected_channel_guid: ch_a.to_string(),
                expected_build_seq: 5,
                from_version: "1.5.5".to_string(),
                from_build_seq: 4,
                to_version: "1.5.5".to_string(),
                started_at: 1000,
                ..Default::default()
            }),
        };
        // Still on build_seq 4 -> counts as failure #2
        let (_, report_st, fails, code, _) =
            reconcile_pending_verify_in_state(&mut st, ch_a, 4, 3).unwrap();
        assert_eq!(report_st, "failed");
        assert_eq!(fails, 2);
        assert_eq!(code, "POST_UPDATE_SEQ_MISMATCH");
        assert!(st.pending_verify.is_none());

        // Succeeding on build_seq 5 clears fail_count
        st.pending_verify = Some(PendingVerify {
            release_guid: "rel-2".to_string(),
            expected_channel_guid: ch_a.to_string(),
            expected_build_seq: 5,
            from_version: "1.5.5".to_string(),
            from_build_seq: 4,
            to_version: "1.5.5".to_string(),
            started_at: 2000,
            ..Default::default()
        });
        let (_, report_st2, fails2, _, _) =
            reconcile_pending_verify_in_state(&mut st, ch_a, 5, 3).unwrap();
        assert_eq!(report_st2, "succeeded");
        assert_eq!(fails2, 0);
        assert!(!st.circuit_broken);

        // Cross-channel migration A (#5) -> B (#1): still on A fails with POST_UPDATE_CHANNEL_MISMATCH
        st.pending_verify = Some(PendingVerify {
            release_guid: "rel-mig".to_string(),
            expected_channel_guid: ch_b.to_string(),
            expected_build_seq: 1,
            from_version: "1.5.5".to_string(),
            from_build_seq: 5,
            to_version: "1.5.5".to_string(),
            started_at: 3000,
            ..Default::default()
        });
        let (_, mig_fail_st, mig_fails, mig_code, _) =
            reconcile_pending_verify_in_state(&mut st, ch_a, 5, 3).unwrap();
        assert_eq!(mig_fail_st, "failed");
        assert_eq!(mig_fails, 1);
        assert_eq!(mig_code, "POST_UPDATE_CHANNEL_MISMATCH");

        // Restarted on B (#1) -> succeeds!
        st.pending_verify = Some(PendingVerify {
            release_guid: "rel-mig".to_string(),
            expected_channel_guid: ch_b.to_string(),
            expected_build_seq: 1,
            from_version: "1.5.5".to_string(),
            from_build_seq: 5,
            to_version: "1.5.5".to_string(),
            started_at: 4000,
            ..Default::default()
        });
        let (_, mig_ok_st, mig_ok_fails, _, _) =
            reconcile_pending_verify_in_state(&mut st, ch_b, 1, 3).unwrap();
        assert_eq!(mig_ok_st, "succeeded");
        assert_eq!(mig_ok_fails, 0);
    }
}

