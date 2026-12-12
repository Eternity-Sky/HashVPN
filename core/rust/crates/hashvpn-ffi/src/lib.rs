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

fn error_json(code: &str, msg: &str) -> *mut c_char {
    to_cstring(&serde_json::json!({
        "error": { "code": code, "message": msg }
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
    let mode = if options_json.is_null() {
        ProxyMode::Mixed
    } else {
        match cstr_to_str(options_json)
            .ok()
            .and_then(|raw| serde_json::from_str::<serde_json::Value>(raw).ok())
            .and_then(|v| v.get("mode").and_then(|m| m.as_str()).map(|s| s.to_string()))
            .as_deref()
        {
            Some("tun") => ProxyMode::Tun,
            _ => ProxyMode::Mixed,
        }
    };
    match with_manager(|m| {
        m.start(&node, mode)?;
        Ok(m.status())
    }) {
        Ok(st) => {
            let mut v = serde_json::to_value(&st).unwrap_or_else(|_| serde_json::json!({}));
            v["ok"] = serde_json::json!(true);
            to_cstring(&v)
        }
        Err(ptr) => ptr,
    }
}

/// Disconnect: kill sing-box, release ports, remove config.
#[no_mangle]
pub extern "C" fn hashvpn_disconnect() -> *mut c_char {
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
