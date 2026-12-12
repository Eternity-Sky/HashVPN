//! C ABI for HashVPN core.
//!
//! ## ABI version
//!
//! [`hashvpn_abi_version`] returns the ABI contract version. Callers
//! MUST check it before using any other function; a mismatch means the
//! library and the caller were built against different contracts.
//!
//! ## Memory ownership
//!
//! - Functions returning `*mut c_char` hand ownership to the caller,
//!   which MUST release it with [`hashvpn_free_string`] exactly once.
//! - [`hashvpn_core_version`] returns a borrowed static string — do
//!   NOT free it.
//! - All other pointers are invalid after their owning call returns.
//!
//! ## Errors
//!
//! Failures return JSON `{"error": {"code": "...", "message": "..."}}`
//! rather than aborting. Codes: `invalid_argument`, `catalog`,
//! `parse`, `generation`, `internal`. Error messages never contain
//! secrets (UUIDs, keys, full URIs).

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::sync::Mutex;

use hashvpn_core::engine::SingBoxManager;
use hashvpn_core::singbox::ProxyMode;
use hashvpn_core::{nodes, singbox, vless_uri, NodeCatalog, NodeConfig};

/// ABI contract version. Bump on any breaking signature/semantics change.
pub const ABI_VERSION: u32 = 1;

unsafe fn cstr_to_str<'a>(ptr: *const c_char) -> Result<&'a str, String> {
    if ptr.is_null() {
        return Err("null pointer argument".into());
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map_err(|_| "argument is not valid UTF-8".to_string())
}

fn to_cstring(value: &serde_json::Value) -> *mut c_char {
    let s = serde_json::to_string(value).unwrap_or_else(|_| "{}".into());
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{}").unwrap())
        .into_raw()
}

fn error_json(code: &str, msg: impl AsRef<str>) -> *mut c_char {
    to_cstring(&serde_json::json!({
        "error": { "code": code, "message": msg.as_ref() }
    }))
}

fn err_from_core(e: hashvpn_core::CoreError) -> *mut c_char {
    let code = match &e {
        hashvpn_core::CoreError::InvalidNode(_) => "invalid_argument",
        hashvpn_core::CoreError::VlessParse(_) => "parse",
        hashvpn_core::CoreError::Catalog(_) => "catalog",
        hashvpn_core::CoreError::ConfigGeneration(_) => "generation",
        hashvpn_core::CoreError::Engine(_) => "engine",
        hashvpn_core::CoreError::SingBoxMissing => "singbox_missing",
        hashvpn_core::CoreError::Serialization(_) => "internal",
    };
    error_json(code, &e.to_string())
}

fn ok_json<T: serde::Serialize>(v: &T) -> *mut c_char {
    match serde_json::to_value(v) {
        Ok(val) => to_cstring(&val),
        Err(e) => error_json("internal", &e.to_string()),
    }
}

/// ABI contract version (see module docs). Always available.
#[no_mangle]
pub extern "C" fn hashvpn_abi_version() -> u32 {
    ABI_VERSION
}

/// Core library version string (borrowed static, do NOT free).
#[no_mangle]
pub extern "C" fn hashvpn_core_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr() as *const c_char
}

/// Embedded node catalog as JSON (`configs/nodes.json` schema).
#[no_mangle]
pub extern "C" fn hashvpn_nodes_json() -> *mut c_char {
    match NodeCatalog::embedded() {
        Ok(cat) => ok_json(&cat),
        Err(e) => err_from_core(e),
    }
}

/// Build a node catalog from share-link text (one URI per line, e.g. a
/// base64-decoded subscription body). Returns catalog JSON or
/// {"error": ...}. Fails only when zero nodes parse.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_catalog_from_uris(text: *const c_char) -> *mut c_char {
    let result = cstr_to_str(text).and_then(|s| {
        nodes::catalog_from_uri_lines(s)
            .map_err(|e| e.to_string())
    });
    match result {
        Ok(cat) => ok_json(&cat),
        Err(e) => error_json("catalog", &e),
    }
}

/// Parse a vless:// share link. Returns node JSON or {"error": ...}.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_parse_vless(uri: *const c_char) -> *mut c_char {
    match cstr_to_str(uri).and_then(|s| vless_uri::parse_vless_uri(s).map_err(|e| e.to_string())) {
        Ok(node) => ok_json(&node),
        Err(e) => error_json("parse", &e),
    }
}

/// Generate a sing-box config JSON from a NodeConfig JSON.
/// The caller MUST run `sing-box check` on the platform side before use.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_generate_config(node_json: *const c_char) -> *mut c_char {
    let result = cstr_to_str(node_json).and_then(|s| {
        let node: NodeConfig = serde_json::from_str(s).map_err(|e| e.to_string())?;
        singbox::generate_config(&node)
            .map_err(|e| e.to_string())
            .and_then(|cfg| singbox::config_to_json(&cfg).map_err(|e| e.to_string()))
    });
    match result {
        Ok(json) => CString::new(json)
            .unwrap_or_else(|_| CString::new("{}").unwrap())
            .into_raw(),
        Err(e) => error_json("generation", &e),
    }
}

/// Generate sing-box config with platform overrides encoded as JSON:
/// {"tun_interface_name": "...", "dns_servers": [...], "log_level": "...",
///  "clash_api_address": "..."}
#[no_mangle]
pub unsafe extern "C" fn hashvpn_generate_config_ex(
    node_json: *const c_char,
    overrides_json: *const c_char,
) -> *mut c_char {
    let result = cstr_to_str(node_json).and_then(|s| {
        let node: NodeConfig = serde_json::from_str(s).map_err(|e| e.to_string())?;
        let ov = if overrides_json.is_null() {
            singbox::ConfigOverrides::default()
        } else {
            let raw = cstr_to_str(overrides_json)?;
            serde_json::from_str::<singbox::ConfigOverrides>(raw)
                .unwrap_or_else(|_| singbox::ConfigOverrides::default())
        };
        singbox::generate_config_with(&node, &ov)
            .map_err(|e| e.to_string())
            .and_then(|cfg| singbox::config_to_json(&cfg).map_err(|e| e.to_string()))
    });
    match result {
        Ok(json) => CString::new(json)
            .unwrap_or_else(|_| CString::new("{}").unwrap())
            .into_raw(),
        Err(e) => error_json("generation", &e),
    }
}

/// Test whether a sing-box config JSON is structurally valid per our
/// generator's invariants. Returns 1 valid / 0 invalid.
/// NOTE: this is NOT a substitute for `sing-box check`.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_config_sanity_check(config_json: *const c_char) -> c_int {
    let Ok(s) = cstr_to_str(config_json) else {
        return 0;
    };
    let Ok(v) = serde_json::from_str::<serde_json::Value>(s) else {
        return 0;
    };
    let ok = v.get("inbounds").and_then(|x| x.as_array()).is_some()
        && v.get("outbounds").and_then(|x| x.as_array()).is_some()
        && v["outbounds"]
            .as_array()
            .map(|a| a.iter().any(|o| o["tag"] == "proxy"))
            .unwrap_or(false);
    if ok { 1 } else { 0 }
}

// ---- sing-box engine session (Phase 4) ----
//
// One global manager guards the single sing-box child process.
// `hashvpn_connect` BLOCKS until the proxy is verified (or fails);
// callers on latency-sensitive threads must offload it.

static MANAGER: Mutex<Option<SingBoxManager>> = Mutex::new(None);

fn with_manager<F, T>(f: F) -> std::result::Result<T, *mut c_char>
where
    F: FnOnce(&SingBoxManager) -> hashvpn_core::Result<T>,
{
    let mut slot = MANAGER.lock().unwrap();
    if slot.is_none() {
        match SingBoxManager::new() {
            Ok(m) => *slot = Some(m),
            Err(e) => return Err(err_from_core(e)),
        }
    }
    let m = slot.as_ref().unwrap();
    f(m).map_err(err_from_core)
}

/// sing-box binary info: {found, version, path?}.
#[no_mangle]
pub extern "C" fn hashvpn_singbox_info() -> *mut c_char {
    match SingBoxManager::new() {
        Ok(m) => ok_json(&serde_json::json!({
            "found": true,
            "version": m.exe_version(),
        })),
        Err(_) => ok_json(&serde_json::json!({
            "found": false,
            "version": null,
        })),
    }
}

/// Connect through a node. `options_json` may contain
/// {"mode":"mixed"|"tun"} (default "mixed").
/// Blocks until the local proxy is verified — can take seconds.
/// Returns the SessionStats JSON plus "ok":true, or {"error": ...}.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_connect(
    node_json: *const c_char,
    options_json: *const c_char,
) -> *mut c_char {
    let s = match cstr_to_str(node_json) {
        Ok(s) => s,
        Err(e) => return error_json("connect", &e),
    };
    let node: NodeConfig = match serde_json::from_str(s) {
        Ok(n) => n,
        Err(e) => return error_json("connect", &e.to_string()),
    };
    let mode_raw = if options_json.is_null() {
        None
    } else {
        cstr_to_str(options_json)
            .ok()
            .and_then(|raw| serde_json::from_str::<serde_json::Value>(raw).ok())
            .and_then(|v| v.get("mode").and_then(|m| m.as_str()).map(|s| s.to_string()))
    };
    // "system" = mixed proxy + WinINET system proxy (global);
    // "system_rule" = same but with intranet/CN bypass list.
    // Both run the proven mixed inbound — no TUN, no admin needed.
    let sys_rule = match mode_raw.as_deref() {
        Some("system_rule") => Some(true),
        Some("system") => Some(false),
        _ => None,
    };
    let mode = if mode_raw.as_deref() == Some("tun") {
        ProxyMode::Tun
    } else {
        ProxyMode::Mixed
    };
    if mode == ProxyMode::Tun {
        #[cfg(windows)]
        {
            if hashvpn_is_elevated() == 0 {
                // Non-elevated app: UAC helper path.
                return connect_tun(&node);
            }
            // Elevated app (requireAdministrator manifest): run
            // sing-box in-process — no helper, no extra process.
        }
        #[cfg(not(windows))]
        {
            return error_json("connect", "tun mode unsupported on this platform");
        }
    }
    // A connect that is NOT a system-proxy mode must not leave our
    // proxy override behind (e.g. user switched modes).
    if sys_rule.is_none() && SYS_PROXY_ON.swap(false, std::sync::atomic::Ordering::SeqCst) {
        let _ = clear_system_proxy();
    }
    let start_result = with_manager(|m| {
        // Restart semantics: a second connect (node switch,
        // reconnect) replaces the running session instead of
        // failing with "already running".
        if m.status().running {
            m.restart(&node, mode)?;
        } else {
            m.start(&node, mode)?;
        }
        Ok(m.status())
    });
    match start_result {
        Ok(st) => {
            if let Some(rule) = sys_rule {
                // Point the system proxy at the fresh mixed port —
                // restart may have allocated a new one.
                let addr = st.proxy_addr.clone().unwrap_or_default();
                let bypass = if rule { BYPASS_RULE } else { BYPASS_GLOBAL };
                match set_system_proxy(&addr, bypass) {
                    Ok(()) => {
                        SYS_PROXY_ON.store(true, std::sync::atomic::Ordering::SeqCst);
                        let mut v = serde_json::to_value(&st)
                            .unwrap_or_else(|_| serde_json::json!({}));
                        v["ok"] = serde_json::json!(true);
                        return to_cstring(&v);
                    }
                    Err(e) => {
                        // Roll back: don't leave a half-configured
                        // session running with a dead proxy setting.
                        let _ = with_manager(|m| m.stop());
                        return error_json("connect", format!("system proxy: {}", e));
                    }
                }
            }
            let mut v = serde_json::to_value(&st).unwrap_or_else(|_| serde_json::json!({}));
            v["ok"] = serde_json::json!(true);
            to_cstring(&v)
        }
        Err(ptr) => {
            // Session failed — make sure we didn't leave a stale
            // system proxy pointing at a dead port.
            if sys_rule.is_some()
                && SYS_PROXY_ON.swap(false, std::sync::atomic::Ordering::SeqCst)
            {
                let _ = clear_system_proxy();
            }
            ptr
        }
    }
}

/// Disconnect: if a TUN helper session exists, ask it to shut down
/// (helper stops sing-box, exits, Job object reaps everything);
/// otherwise stop the in-process mixed session.
#[no_mangle]
pub extern "C" fn hashvpn_disconnect() -> *mut c_char {
    if SYS_PROXY_ON.swap(false, std::sync::atomic::Ordering::SeqCst) {
        let _ = clear_system_proxy();
    }
    let has_helper = HELPER.lock().unwrap().is_some();
    if has_helper {
        let r = helper_cmd("shutdown", serde_json::json!({}));
        *HELPER.lock().unwrap() = None;
        return r;
    }
    match with_manager(|m| m.stop()) {
        Ok(()) => ok_json(&serde_json::json!({ "ok": true })),
        Err(e) => e,
    }
}

/// Point-in-time status (does NOT hit the network).
#[no_mangle]
pub extern "C" fn hashvpn_status() -> *mut c_char {
    let has_helper = HELPER.lock().unwrap().is_some();
    if has_helper {
        return helper_cmd("status", serde_json::json!({}));
    }
    match with_manager(|m| Ok(m.status())) {
        Ok(st) => ok_json(&st),
        Err(e) => e,
    }
}

/// Poll Clash API traffic + rates. Call ~1/second while connected.
#[no_mangle]
pub extern "C" fn hashvpn_stats() -> *mut c_char {
    let has_helper = HELPER.lock().unwrap().is_some();
    if has_helper {
        return helper_cmd("stats", serde_json::json!({}));
    }
    match with_manager(|m| Ok(m.poll_stats())) {
        Ok(st) => ok_json(&st),
        Err(e) => e,
    }
}

/// Recent sing-box log lines (already redacted), newest last.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_logs(n: c_int) -> *mut c_char {
    let has_helper = HELPER.lock().unwrap().is_some();
    if has_helper {
        return helper_cmd(
            "logs",
            serde_json::json!({"n": if n <= 0 { 100 } else { n } }),
        );
    }
    let count = if n <= 0 { 100 } else { n as usize };
    match with_manager(|m| Ok(m.logs(count))) {
        Ok(lines) => ok_json(&serde_json::json!({ "lines": lines })),
        Err(e) => e,
    }
}

/// Latency probe: {"tcp_rtt_ms":..,"proxy_rtt_ms":..}. proxy_rtt_ms is
/// null unless a session is running (measured via real CONNECT).
#[no_mangle]
pub unsafe extern "C" fn hashvpn_latency(node_json: *const c_char) -> *mut c_char {
    let s = match cstr_to_str(node_json) {
        Ok(s) => s,
        Err(e) => return error_json("latency", &e),
    };
    let node: NodeConfig = match serde_json::from_str(s) {
        Ok(n) => n,
        Err(e) => return error_json("latency", &e.to_string()),
    };
    match with_manager(|m| m.latency(&node)) {
        Ok(v) => to_cstring(&v),
        Err(ptr) => ptr,
    }
}

// ---- elevated TUN helper (Phase 5) ----
//
// TUN needs admin. Instead of elevating the whole app we spawn
// `hashvpn-tun.exe` via ShellExecute "runas" (one UAC prompt) and
// drive it over loopback JSON-lines IPC. The helper owns the
// sing-box child inside a Job Object and watches our PID — UI crash
// or helper crash can never orphan a TUN interface.

struct HelperSession {
    port: u16,
    secret: String,
}

static HELPER: Mutex<Option<HelperSession>> = Mutex::new(None);

fn helper_exe_path() -> Option<std::path::PathBuf> {
    if let Ok(p) = std::env::var("HASHVPN_TUN_HELPER") {
        let p = std::path::PathBuf::from(p);
        if p.exists() {
            return Some(p);
        }
    }
    let name = if cfg!(windows) {
        "hashvpn-tun.exe"
    } else {
        "hashvpn-tun"
    };
    let mut dirs: Vec<std::path::PathBuf> = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        let mut d = exe;
        for _ in 0..10 {
            if !d.pop() {
                break;
            }
            dirs.push(d.clone());
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        let mut d = cwd;
        for _ in 0..8 {
            dirs.push(d.clone());
            if !d.pop() {
                break;
            }
        }
    }
    for d in dirs {
        // 1) sibling of the host exe/dll (cargo target dir, runner dir)
        let p = d.join(name);
        if p.exists() {
            return Some(p);
        }
        // 2) cargo workspace target dirs relative to a source tree
        for profile in ["debug", "release"] {
            let p = d
                .join("core")
                .join("rust")
                .join("target")
                .join(profile)
                .join(name);
            if p.exists() {
                return Some(p);
            }
        }
    }
    None
}

/// Launch the helper elevated via `ShellExecuteExW` with the "runas"
/// verb — one UAC prompt, no console window, no shell-out. Returns
/// Err("cancelled") when the user declines UAC (error 1223).
#[cfg(windows)]
fn spawn_helper(port: u16, secret: &str) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::{CloseHandle, GetLastError};
    use windows_sys::Win32::UI::Shell::{
        ShellExecuteExW, SHELLEXECUTEINFOW, SEE_MASK_FLAG_NO_UI,
        SEE_MASK_NOCLOSEPROCESS,
    };

    let exe = helper_exe_path()
        .ok_or_else(|| "hashvpn-tun helper not found".to_string())?;
    let parent = std::process::id();
    let params = format!(
        "--port {} --secret {} --parent {}",
        port, secret, parent
    );
    let wide = |s: &str| -> Vec<u16> {
        std::ffi::OsStr::new(s)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect()
    };
    let file = wide(&exe.to_string_lossy());
    let params_w = wide(&params);
    let verb = wide("runas");

    unsafe {
        let mut sei: SHELLEXECUTEINFOW = std::mem::zeroed();
        sei.cbSize = std::mem::size_of::<SHELLEXECUTEINFOW>() as u32;
        sei.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_FLAG_NO_UI;
        sei.lpVerb = verb.as_ptr();
        sei.lpFile = file.as_ptr();
        sei.lpParameters = params_w.as_ptr();
        sei.nShow = 0; // SW_HIDE
        if ShellExecuteExW(&mut sei) == 0 {
            let err = GetLastError();
            if !sei.hProcess.is_null() {
                CloseHandle(sei.hProcess);
            }
            return Err(if err == 1223 {
                "elevation cancelled by user".to_string()
            } else {
                format!("ShellExecuteEx failed (error {})", err)
            });
        }
        if !sei.hProcess.is_null() {
            CloseHandle(sei.hProcess);
        }
    }
    Ok(())
}

#[cfg(not(windows))]
fn spawn_helper(_port: u16, _secret: &str) -> Result<(), String> {
    Err("tun helper unsupported on this platform".into())
}

fn helper_rpc(cmd: serde_json::Value) -> Result<serde_json::Value, String> {
    let sess = HELPER
        .lock()
        .unwrap()
        .as_ref()
        .map(|s| (s.port, s.secret.clone()))
        .ok_or_else(|| "no helper session".to_string())?;
    let addr = format!("127.0.0.1:{}", sess.0);
    let sock = addr
        .to_socket_addrs()
        .map_err(|e| e.to_string())?
        .next()
        .ok_or("bad addr")?;
    let mut stream = std::net::TcpStream::connect_timeout(
        &sock,
        std::time::Duration::from_secs(5),
    )
    .map_err(|e| format!("helper unreachable: {}", e))?;
    stream
        .set_read_timeout(Some(std::time::Duration::from_secs(60)))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(std::time::Duration::from_secs(10)))
        .map_err(|e| e.to_string())?;
    use std::io::{BufRead, BufReader, Write};
    use std::net::ToSocketAddrs;
    let mut line = serde_json::to_string(&cmd).map_err(|e| e.to_string())?;
    line.push('\n');
    stream.write_all(line.as_bytes()).map_err(|e| e.to_string())?;
    let mut resp = String::new();
    BufReader::new(stream)
        .read_line(&mut resp)
        .map_err(|e| format!("helper read: {}", e))?;
    serde_json::from_str(resp.trim()).map_err(|e| format!("helper resp: {}", e))
}

/// Full TUN connect: spawn elevated helper -> wait for IPC -> send
/// start (helper does config+check+spawn+verify internally).
fn connect_tun(node: &NodeConfig) -> *mut c_char {
    // Reuse a live helper if one exists (reconnect path must NOT
    // re-prompt UAC). A dead helper is replaced.
    let mut have_helper = false;
    let sess_secret = HELPER
        .lock()
        .unwrap()
        .as_ref()
        .map(|s| s.secret.clone());
    if let Some(secret) = sess_secret {
        have_helper = matches!(
            helper_rpc(serde_json::json!({"cmd": "ping", "secret": secret})),
            Ok(v) if v["ok"] == true
        );
    }
    if !have_helper {
        *HELPER.lock().unwrap() = None;
    }

    if !have_helper {
        *HELPER.lock().unwrap() = None;
        let port = match hashvpn_core::engine::alloc_port() {
            Ok(p) => p,
            Err(e) => return error_json("connect", e.to_string()),
        };
        let secret = hashvpn_core::engine::random_token();

        if let Err(e) = spawn_helper(port, &secret) {
            return error_json("permission", e);
        }

        // Wait for the helper to bind (UAC prompt + process start).
        let deadline =
            std::time::Instant::now() + std::time::Duration::from_secs(30);
        let mut up = false;
        while std::time::Instant::now() < deadline {
            if std::net::TcpStream::connect_timeout(
                &std::net::SocketAddr::from(([127, 0, 0, 1], port)),
                std::time::Duration::from_millis(400),
            )
            .is_ok()
            {
                up = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(200));
        }
        if !up {
            return error_json(
                "permission",
                "helper did not start — UAC cancelled or launch failed",
            );
        }

        *HELPER.lock().unwrap() = Some(HelperSession {
            port,
            secret: secret.clone(),
        });

        // ping handshake (auth check)
        match helper_rpc(serde_json::json!({"cmd": "ping", "secret": secret})) {
            Ok(v) if v["ok"] == true => {}
            Ok(v) => return error_json("connect", format!("helper ping: {}", v)),
            Err(e) => {
                *HELPER.lock().unwrap() = None;
                return error_json("connect", e);
            }
        }
    }

    let secret = HELPER.lock().unwrap().as_ref().unwrap().secret.clone();

    // The start/restart command blocks inside the helper until the
    // TUN session is verified (config check + spawn + real request).
    // "restart" is used when reusing a live helper — it stops any
    // running sing-box first (node switch / reconnect).
    let cmd = if have_helper { "restart" } else { "start" };
    let node_v = match serde_json::to_value(node) {
        Ok(v) => v,
        Err(e) => return error_json("connect", e.to_string()),
    };
    match helper_rpc(serde_json::json!({
        "cmd": cmd,
        "secret": secret,
        "node": node_v,
    })) {
        Ok(v) => {
            if v["ok"] == true {
                let mut out = v;
                if let Some(o) = out.as_object_mut() {
                    o.insert("ok".into(), serde_json::json!(true));
                }
                to_cstring(&out)
            } else {
                let msg = v["error"]["message"].as_str().unwrap_or("start failed");
                let code = v["error"]["code"].as_str().unwrap_or("engine");
                // Helper may still be alive; keep session for retry.
                error_json(code, msg)
            }
        }
        Err(e) => {
            *HELPER.lock().unwrap() = None;
            error_json("connect", e)
        }
    }
}

fn helper_cmd(cmd: &str, extra: serde_json::Value) -> *mut c_char {
    if HELPER.lock().unwrap().is_none() {
        return error_json("engine", "no active tun session");
    }
    let mut v = serde_json::json!({"cmd": cmd});
    if let (Some(o), Some(e)) = (v.as_object_mut(), extra.as_object()) {
        for (k, val) in e {
            o.insert(k.clone(), val.clone());
        }
    }
    if let Some(s) = HELPER.lock().unwrap().as_ref() {
        v["secret"] = serde_json::json!(s.secret);
    }
    match helper_rpc(v) {
        Ok(resp) => to_cstring(&resp),
        Err(e) => {
            // Helper gone — session is dead.
            *HELPER.lock().unwrap() = None;
            error_json("engine", e)
        }
    }
}

// ---- node check (Phase 5.5) ----
//
// A SECOND manager instance runs the all-nodes check config so node
// detection can run while a VPN session is active (separate process,
// separate ports, loopback-only Clash API).

static CHECK_MANAGER: Mutex<Option<SingBoxManager>> = Mutex::new(None);

fn with_check_manager<F, T>(f: F) -> std::result::Result<T, *mut c_char>
where
    F: FnOnce(&SingBoxManager) -> hashvpn_core::Result<T>,
{
    let mut slot = CHECK_MANAGER.lock().unwrap();
    if slot.is_none() {
        match SingBoxManager::new() {
            Ok(m) => *slot = Some(m),
            Err(e) => return Err(err_from_core(e)),
        }
    }
    f(slot.as_ref().unwrap()).map_err(err_from_core)
}

/// Start node-check mode with the full catalog JSON
/// ({"nodes":[...NodeConfig...]}). Blocks until the check core's
/// Clash API is verified.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_nodecheck_start(catalog_json: *const c_char) -> *mut c_char {
    let s = match cstr_to_str(catalog_json) {
        Ok(s) => s,
        Err(e) => return error_json("nodecheck", e),
    };
    let nodes: Vec<NodeConfig> = match serde_json::from_str::<serde_json::Value>(s)
        .ok()
        .and_then(|v| serde_json::from_value(v["nodes"].clone()).ok())
    {
        Some(n) => n,
        None => return error_json("nodecheck", "catalog.nodes missing"),
    };
    match with_check_manager(|m| m.start_check(&nodes)) {
        Ok(()) => ok_json(&serde_json::json!({"ok": true, "count": nodes.len()})),
        Err(ptr) => ptr,
    }
}

/// Probe one node: TCP RTT to server:port + REAL proxy latency via
/// Clash API delay test through that node's VLESS outbound.
/// `node_json` is a single NodeConfig. Returns
/// {"tcp_rtt_ms":..,"proxy_delay_ms":..} — nulls on failure, never fake.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_nodecheck_probe(node_json: *const c_char) -> *mut c_char {
    let s = match cstr_to_str(node_json) {
        Ok(s) => s,
        Err(e) => return error_json("nodecheck", e),
    };
    let node: NodeConfig = match serde_json::from_str(s) {
        Ok(n) => n,
        Err(e) => return error_json("nodecheck", e.to_string()),
    };
    let tcp = SingBoxManager::tcp_rtt(&node.server, node.server_port);
    let proxy_ms = match with_check_manager(|m| m.node_delay(&node.id, 8000)) {
        Ok(ms) => Some(ms),
        Err(ptr) => {
            // probe failures are data, not fatal — free the error
            // string and report null.
            unsafe { hashvpn_free_string(ptr) };
            None
        }
    };
    to_cstring(&serde_json::json!({
        "tcp_rtt_ms": tcp,
        "proxy_delay_ms": proxy_ms,
    }))
}

/// Stop node-check mode.
#[no_mangle]
pub extern "C" fn hashvpn_nodecheck_stop() -> *mut c_char {
    match with_check_manager(|m| m.stop()) {
        Ok(()) => ok_json(&serde_json::json!({"ok": true})),
        Err(ptr) => ptr,
    }
}

/// 1 if the current process is elevated (Windows), else 0.
/// Non-Windows always returns 1 (no elevation concept needed yet).
#[no_mangle]
pub extern "C" fn hashvpn_is_elevated() -> c_int {
    #[cfg(windows)]
    {
        use windows_sys::Win32::Foundation::CloseHandle;
        use windows_sys::Win32::Security::{
            GetTokenInformation, TokenElevation, TOKEN_ELEVATION,
        };
        use windows_sys::Win32::System::Threading::{
            GetCurrentProcess, OpenProcessToken,
        };
        unsafe {
            let mut token = std::ptr::null_mut();
            if OpenProcessToken(GetCurrentProcess(), 0x0008, &mut token) == 0 {
                return 0;
            }
            let mut elev: TOKEN_ELEVATION = std::mem::zeroed();
            let mut ret_len = 0u32;
            let ok = GetTokenInformation(
                token,
                TokenElevation,
                &mut elev as *mut _ as *mut _,
                std::mem::size_of::<TOKEN_ELEVATION>() as u32,
                &mut ret_len,
            );
            CloseHandle(token);
            if ok != 0 && elev.TokenIsElevated != 0 {
                1
            } else {
                0
            }
        }
    }
    #[cfg(not(windows))]
    {
        1
    }
}

// ---- Windows system proxy (product path: mixed + WinINET proxy) ----
//
// "system"/"system_rule" modes run the proven local mixed inbound
// and point the per-user WinINET proxy (HKCU registry — no admin)
// at it. "rule" adds a bypass list for LAN/intranet/CN domains.

static SYS_PROXY_ON: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

const BYPASS_GLOBAL: &str = "<local>";
const BYPASS_RULE: &str = "localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;172.19.*;172.20.*;172.21.*;172.22.*;172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;172.28.*;172.29.*;172.30.*;172.31.*;192.168.*;<local>;*.local;*.lan;*.home.arpa;*.cn;*.com.cn;*.net.cn;*.org.cn;*.edu.cn;*.gov.cn;*.ac.cn;*.mil.cn";

#[cfg(windows)]
fn internet_settings_notify() {
    use windows_sys::Win32::Networking::WinInet::{
        InternetSetOptionW, INTERNET_OPTION_REFRESH, INTERNET_OPTION_SETTINGS_CHANGED,
    };
    unsafe {
        // Tell WinINET to reload proxy settings so apps pick them up
        // without restart.
        InternetSetOptionW(
            std::ptr::null_mut(),
            INTERNET_OPTION_SETTINGS_CHANGED,
            std::ptr::null(),
            0,
        );
        InternetSetOptionW(
            std::ptr::null_mut(),
            INTERNET_OPTION_REFRESH,
            std::ptr::null(),
            0,
        );
    }
}

#[cfg(windows)]
fn set_system_proxy(server: &str, bypass: &str) -> Result<(), String> {
    use winreg::enums::HKEY_CURRENT_USER;
    use winreg::RegKey;
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let (key, _) = hkcu
        .create_subkey(
            r"Software\Microsoft\Windows\CurrentVersion\Internet Settings",
        )
        .map_err(|e| format!("registry open: {}", e))?;
    key.set_value("ProxyEnable", &1u32)
        .map_err(|e| format!("ProxyEnable: {}", e))?;
    key.set_value("ProxyServer", &server)
        .map_err(|e| format!("ProxyServer: {}", e))?;
    key.set_value("ProxyOverride", &bypass)
        .map_err(|e| format!("ProxyOverride: {}", e))?;
    internet_settings_notify();
    Ok(())
}

#[cfg(windows)]
fn clear_system_proxy() -> Result<(), String> {
    use winreg::enums::HKEY_CURRENT_USER;
    use winreg::RegKey;
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let key = hkcu
        .open_subkey_with_flags(
            r"Software\Microsoft\Windows\CurrentVersion\Internet Settings",
            winreg::enums::KEY_SET_VALUE,
        )
        .map_err(|e| format!("registry open: {}", e))?;
    key.set_value("ProxyEnable", &0u32)
        .map_err(|e| format!("ProxyEnable: {}", e))?;
    let _ = key.delete_value("ProxyServer");
    let _ = key.delete_value("ProxyOverride");
    internet_settings_notify();
    Ok(())
}

#[cfg(not(windows))]
fn set_system_proxy(_s: &str, _b: &str) -> Result<(), String> {
    Err("system proxy unsupported on this platform".into())
}
#[cfg(not(windows))]
fn clear_system_proxy() -> Result<(), String> {
    Ok(())
}

/// Free a string returned by any `hashvpn_*` function that returns
/// `*mut c_char`. Safe to call with null. Do NOT pass the result of
/// `hashvpn_core_version` (borrowed static).
#[no_mangle]
pub unsafe extern "C" fn hashvpn_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    unsafe fn call_ret(ptr: *mut c_char) -> String {
        let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
        hashvpn_free_string(ptr);
        s
    }

    #[test]
    fn abi_and_core_version() {
        assert_eq!(hashvpn_abi_version(), 1);
        let v = unsafe { CStr::from_ptr(hashvpn_core_version()) };
        assert!(!v.to_str().unwrap().is_empty());
    }

    #[test]
    fn nodes_json_is_valid_catalog() {
        let raw = unsafe { call_ret(hashvpn_nodes_json()) };
        let cat: NodeCatalog = serde_json::from_str(&raw).unwrap();
        assert!(cat.version >= 1);
        assert!(!cat.nodes.is_empty());
    }

    #[test]
    fn parse_vless_roundtrip() {
        let uri = CString::new(
            "vless://b831381d-6324-4d53-ad4f-8cda48b30811@example.com:443?security=tls&sni=example.com&type=tcp#N",
        )
        .unwrap();
        let raw = unsafe { call_ret(hashvpn_parse_vless(uri.as_ptr())) };
        let node: NodeConfig = serde_json::from_str(&raw).unwrap();
        assert_eq!(node.server, "example.com");
    }

    #[test]
    fn parse_vless_error_is_json() {
        let bad = CString::new("not a uri").unwrap();
        let raw = unsafe { call_ret(hashvpn_parse_vless(bad.as_ptr())) };
        let v: serde_json::Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(v["error"]["code"], "parse");
    }

    #[test]
    fn generate_and_check_config() {
        let node_json = r#"{"id":"t","name":"T","protocol":"vless","server":"example.com","server_port":443,"uuid":"u","encryption":"none"}"#;
        let node = CString::new(node_json).unwrap();
        let cfg = unsafe { call_ret(hashvpn_generate_config(node.as_ptr())) };
        let v: serde_json::Value = serde_json::from_str(&cfg).unwrap();
        assert!(v.get("inbounds").is_some());
        let cfg2 = CString::new(cfg.as_str()).unwrap();
        assert_eq!(unsafe { hashvpn_config_sanity_check(cfg2.as_ptr()) }, 1);
    }

    #[test]
    fn catalog_from_uris_ffi() {
        let text = CString::new(
            "vless://b831381d-6324-4d53-ad4f-8cda48b30811@a.com:443?security=tls&type=tcp#A",
        )
        .unwrap();
        let raw = unsafe { call_ret(hashvpn_catalog_from_uris(text.as_ptr())) };
        let cat: NodeCatalog = serde_json::from_str(&raw).unwrap();
        assert_eq!(cat.nodes.len(), 1);
    }

    #[test]
    fn null_args_are_safe() {
        let raw = unsafe { call_ret(hashvpn_parse_vless(std::ptr::null())) };
        let v: serde_json::Value = serde_json::from_str(&raw).unwrap();
        assert!(v.get("error").is_some());
    }
}
