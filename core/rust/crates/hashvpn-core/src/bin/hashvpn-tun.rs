//! hashvpn-tun: elevated tunnel helper for HashVPN on Windows.
//!
//! Runs as a separate process launched via UAC (`runas`). The
//! unelevated Flutter app talks to it over a loopback TCP socket
//! using newline-delimited JSON commands authenticated by a random
//! per-session secret passed on the command line.
//!
//! Commands (one JSON object per line, must include "secret"):
//!   {"cmd":"ping"}
//!   {"cmd":"start","node":{...NodeConfig json...}}
//!   {"cmd":"stop"}
//!   {"cmd":"status"|"stats"|"logs"}
//!   {"cmd":"shutdown"}
//!
//! Safety properties:
//! - listens on 127.0.0.1 only, random port+secret per launch
//! - only understands the fixed command set — no arbitrary execution
//! - sing-box child is Job-object guarded AND killed when this
//!   helper exits for any reason
//! - exits when the parent PID (the Flutter app) dies, cleaning up
//!   the tunnel even if the UI crashes
//!
//! Usage: hashvpn-tun --port <u16> --secret <hex> --parent <pid>

// No console window when launched elevated via ShellExecute runas.
#![cfg_attr(windows, windows_subsystem = "windows")]

use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::process::exit;
use std::sync::Arc;
use std::time::Duration;

use hashvpn_core::engine::SingBoxManager;
use hashvpn_core::nodes::NodeConfig;
use hashvpn_core::singbox::ProxyMode;
use serde_json::{json, Value};

fn arg_value(args: &[String], name: &str) -> Option<String> {
    args.iter()
        .position(|a| a == name)
        .and_then(|i| args.get(i + 1))
        .cloned()
}

fn respond(stream: &mut TcpStream, v: Value) {
    let mut s = serde_json::to_string(&v).unwrap_or_else(|_| "{}".into());
    s.push('\n');
    let _ = stream.write_all(s.as_bytes());
    let _ = stream.flush();
}

fn err(code: &str, msg: impl std::fmt::Display) -> Value {
    json!({"error": {"code": code, "message": msg.to_string()}})
}

fn handle_line(
    mgr: &SingBoxManager,
    secret: &str,
    line: &str,
) -> Option<Value> {
    let v: Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(e) => return Some(err("bad_request", e)),
    };
    if v.get("secret").and_then(|s| s.as_str()) != Some(secret) {
        return Some(err("unauthorized", "bad secret"));
    }
    match v.get("cmd").and_then(|c| c.as_str()).unwrap_or("") {
        "ping" => Some(json!({"ok": true, "pid": std::process::id()})),
        "start" => {
            let node_v = match v.get("node") {
                Some(n) => n.clone(),
                None => return Some(err("bad_request", "missing node")),
            };
            let node: NodeConfig = match serde_json::from_value(node_v) {
                Ok(n) => n,
                Err(e) => return Some(err("bad_request", e)),
            };
            match mgr.start(&node, ProxyMode::Tun) {
                Ok(()) => Some(json!({"ok": true, "session": mgr.status()})),
                Err(e) => Some(err("engine", e)),
            }
        }
        "restart" => {
            // Node switch while connected: stop the old session,
            // then start the new node in the same helper (no new
            // UAC, no second sing-box process).
            let node_v = match v.get("node") {
                Some(n) => n.clone(),
                None => return Some(err("bad_request", "missing node")),
            };
            let node: NodeConfig = match serde_json::from_value(node_v) {
                Ok(n) => n,
                Err(e) => return Some(err("bad_request", e)),
            };
            let _ = mgr.stop();
            match mgr.start(&node, ProxyMode::Tun) {
                Ok(()) => Some(json!({"ok": true, "session": mgr.status()})),
                Err(e) => Some(err("engine", e)),
            }
        }
        "stop" => match mgr.stop() {
            Ok(()) => Some(json!({"ok": true})),
            Err(e) => Some(err("engine", e)),
        },
        "status" => Some(serde_json::to_value(mgr.status()).unwrap_or(json!({}))),
        "stats" => Some(serde_json::to_value(mgr.poll_stats()).unwrap_or(json!({}))),
        "logs" => {
            let n = v.get("n").and_then(|n| n.as_u64()).unwrap_or(100) as usize;
            Some(json!({"lines": mgr.logs(n)}))
        }
        "shutdown" => {
            let _ = mgr.stop();
            None // caller exits after responding
        }
        other => Some(err("bad_request", format!("unknown cmd {}", other))),
    }
}

#[cfg(windows)]
fn spawn_parent_watchdog(parent_pid: u32, mgr: Arc<SingBoxManager>) {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::Threading::{
        OpenProcess, WaitForSingleObject, PROCESS_SYNCHRONIZE,
    };
    std::thread::spawn(move || unsafe {
        let h = OpenProcess(PROCESS_SYNCHRONIZE, 0, parent_pid);
        if h.is_null() {
            // Parent already gone (or access denied) — don't kill a
            // possibly-live session; just exit watchdog duty.
            return;
        }
        WaitForSingleObject(h, u32::MAX);
        CloseHandle(h);
        let _ = mgr.stop();
        exit(0);
    });
}

#[cfg(not(windows))]
fn spawn_parent_watchdog(_parent_pid: u32, _mgr: Arc<SingBoxManager>) {}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let port: u16 = arg_value(&args, "--port")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let secret = arg_value(&args, "--secret").unwrap_or_default();
    let parent_pid: u32 = arg_value(&args, "--parent")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    if port == 0 || secret.is_empty() {
        eprintln!("hashvpn-tun: missing --port/--secret");
        exit(2);
    }

    let mgr = match SingBoxManager::new() {
        Ok(m) => Arc::new(m),
        Err(e) => {
            eprintln!("hashvpn-tun: {}", e);
            exit(3);
        }
    };
    spawn_parent_watchdog(parent_pid, mgr.clone());

    let listener = match TcpListener::bind(("127.0.0.1", port)) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("hashvpn-tun: bind {}: {}", port, e);
            exit(4);
        }
    };
    let _ = listener.set_nonblocking(false);

    for stream in listener.incoming() {
        let Ok(mut s) = stream else { continue };
        let _ = s.set_read_timeout(Some(Duration::from_secs(30)));
        let _ = s.set_write_timeout(Some(Duration::from_secs(30)));
        let mut reader = BufReader::new(match s.try_clone() {
            Ok(c) => c,
            Err(_) => continue,
        });
        let mut shutdown = false;
        loop {
            let mut line = String::new();
            match reader.read_line(&mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    let resp = handle_line(&mgr, &secret, line.trim());
                    match resp {
                        Some(v) => respond(&mut s, v),
                        None => {
                            respond(&mut s, json!({"ok": true, "bye": true}));
                            shutdown = true;
                            break;
                        }
                    }
                }
            }
        }
        if shutdown {
            exit(0);
        }
    }
}
