//! C ABI for HashVPN core.
//!
//! Conventions:
//! - Functions returning `*mut c_char` hand ownership to the caller,
//!   which MUST release it with [`hashvpn_free_string`].
//! - Errors are returned as JSON `{"error": "..."}` rather than aborting,
//!   so Dart/Kotlin/Swift layers get uniform handling.
//! - No function logs or returns secrets (UUIDs, private keys).

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};

use hashvpn_core::{singbox, vless_uri, NodeCatalog, NodeConfig};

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

fn error_json(msg: &str) -> *mut c_char {
    to_cstring(&serde_json::json!({ "error": msg }))
}

fn ok_json<T: serde::Serialize>(v: &T) -> *mut c_char {
    match serde_json::to_value(v) {
        Ok(val) => to_cstring(&val),
        Err(e) => error_json(&e.to_string()),
    }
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
        Err(e) => error_json(&e.to_string()),
    }
}

/// Parse a vless:// share link. Returns node JSON or {"error": ...}.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_parse_vless(uri: *const c_char) -> *mut c_char {
    match cstr_to_str(uri).and_then(|s| vless_uri::parse_vless_uri(s).map_err(|e| e.to_string())) {
        Ok(node) => ok_json(&node),
        Err(e) => error_json(&e),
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
        Err(e) => error_json(&e),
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
        Err(e) => error_json(&e),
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

/// Free a string returned by any `hashvpn_*` function.
/// Safe to call with null.
#[no_mangle]
pub unsafe extern "C" fn hashvpn_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}
