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
    #[cfg(windows)]
    heal_system_proxy();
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
    // Engine is always the mixed local-proxy inbound. "system" /
    // "system_rule" additionally drive the WinINET system proxy;
    // "mixed" is local-proxy-only (dev mode).
    let mode = ProxyMode::Mixed;
    // A connect that is NOT a system-proxy mode must not leave our
    // proxy override behind (e.g. user switched modes).
    if sys_rule.is_none() && SYS_PROXY_ON.swap(false, std::sync::atomic::Ordering::SeqCst) {
        let _ = clear_system_proxy();
    }
    let start_result = with_manager(|m| {
        // Node switch / reconnect = force-stop the old session, then
        // a clean connect. No separate restart path.
        if m.status().running {
            let _ = m.stop();
        }
        m.start(&node, mode)?;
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

/// Disconnect: stop the sing-box session and restore the system
/// proxy if we set it.
#[no_mangle]
pub extern "C" fn hashvpn_disconnect() -> *mut c_char {
    if SYS_PROXY_ON.swap(false, std::sync::atomic::Ordering::SeqCst) {
        let _ = clear_system_proxy();
    }
    match with_manager(|m| m.stop()) {
        Ok(()) => ok_json(&serde_json::json!({ "ok": true })),
        Err(e) => e,
    }
}

/// Point-in-time status (does NOT hit the network).
#[no_mangle]
pub extern "C" fn hashvpn_status() -> *mut c_char {
    match with_manager(|m| Ok(m.status())) {
        Ok(st) => ok_json(&st),
        Err(e) => e,
    }
}

/// Poll Clash API traffic + rates. Call ~1/second while connected.
#[no_mangle]
pub extern "C" fn hashvpn_stats() -> *mut c_char {
    match with_manager(|m| Ok(m.poll_stats())) {
        Ok(st) => ok_json(&st),
        Err(e) => e,
    }
}

/// Recent sing-box log lines (already redacted), newest last.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_logs(n: c_int) -> *mut c_char {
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

// NB: InternetSetOptionW(SETTINGS_CHANGED/REFRESH) is deliberately
// NOT called — it broadcasts to all top-level windows synchronously
// and can block indefinitely, which froze connect/disconnect in the
// UI. The registry values alone are picked up by Firefox/Chrome/Edge
// on their next connection attempt.

// Marker file next to the exe recording the exact ProxyServer value we
// set. If the app is killed before disconnect, the next launch sees the
// marker + matching registry value and restores the proxy — but ONLY
// when the value still matches, so other apps' proxies are untouched.
#[cfg(windows)]
fn proxy_marker_path() -> Option<std::path::PathBuf> {
    std::env::current_exe()
        .ok()?
        .parent()
        .map(|d| d.join(".hashvpn_proxy"))
}

#[cfg(windows)]
fn heal_system_proxy() {
    use std::sync::atomic::Ordering::SeqCst;
    if SYS_PROXY_ON.load(SeqCst) {
        return; // this process owns a live session
    }
    let Some(path) = proxy_marker_path() else { return };
    let Ok(expected) = std::fs::read_to_string(&path) else { return };
    let expected = expected.trim().to_string();
    if expected.is_empty() {
        let _ = std::fs::remove_file(&path);
        return;
    }
    use winreg::enums::HKEY_CURRENT_USER;
    use winreg::RegKey;
    let key = match RegKey::predef(HKEY_CURRENT_USER).open_subkey(
        r"Software\Microsoft\Windows\CurrentVersion\Internet Settings",
    ) {
        Ok(k) => k,
        Err(_) => return,
    };
    let enabled: u32 = key.get_value("ProxyEnable").unwrap_or(0);
    let server: String = key.get_value("ProxyServer").unwrap_or_default();
    if enabled != 0 && server == expected {
        let _ = clear_system_proxy();
    }
    let _ = std::fs::remove_file(&path);
}

#[cfg(not(windows))]
fn heal_system_proxy() {}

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
    if let Some(p) = proxy_marker_path() {
        let _ = std::fs::write(&p, server);
    }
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
    if let Some(p) = proxy_marker_path() {
        let _ = std::fs::remove_file(&p);
    }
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
