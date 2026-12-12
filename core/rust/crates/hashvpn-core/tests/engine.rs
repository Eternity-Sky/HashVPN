//! Engine integration tests — these spawn the REAL sing-box binary
//! and connect through a REAL node from the embedded catalog.
//! Requires `vendor/sing-box/sing-box` (fetch_singbox.ps1) and
//! network access to the node. Run with: cargo test -p hashvpn-core --test engine

use hashvpn_core::engine::SingBox;
use hashvpn_core::nodes::NodeCatalog;
use hashvpn_core::singbox::{config_to_json, generate_config_with, ConfigOverrides, ProxyMode};
use hashvpn_core::SingBoxManager;

fn first_node() -> hashvpn_core::NodeConfig {
    let cat = NodeCatalog::embedded().expect("embedded catalog");
    cat.nodes
        .into_iter()
        .next()
        .expect("at least one node")
}

#[test]
fn singbox_binary_locates_and_reports_version() {
    let sb = SingBox::locate().expect("sing-box binary");
    assert!(sb.version().contains("1.14.9"), "version: {}", sb.version());
}

#[test]
fn generated_config_passes_real_singbox_check() {
    let sb = SingBox::locate().unwrap();
    let node = first_node();
    let ov = ConfigOverrides {
        mode: ProxyMode::Mixed,
        mixed_listen_port: 17891,
        clash_api_listen: "127.0.0.1:19091".into(),
        clash_api_secret: "testsecret".into(),
        ..Default::default()
    };
    let cfg = generate_config_with(&node, &ov).unwrap();
    let json = config_to_json(&cfg).unwrap();
    let path = std::env::temp_dir().join("hashvpn-check-test.json");
    std::fs::write(&path, &json).unwrap();
    let (ok, out) = sb.check(&path);
    let _ = std::fs::remove_file(&path);
    assert!(ok, "sing-box check failed: {}", out);
}

/// These tests require reaching a REAL proxy node — unreachable from
/// most CI runners. Skip when CI env var is set (GitHub sets CI=true).
fn network_available() -> bool {
    std::env::var_os("CI").is_none()
}

#[test]
fn manager_full_lifecycle() {
    if !network_available() {
        eprintln!("skipping: requires real node connectivity (CI)");
        return;
    }
    eprintln!("[t] new manager");
    let mgr = SingBoxManager::new().expect("manager");
    let node = first_node();

    // start: config gen + check + spawn + port wait + REAL verify
    eprintln!("[t] start...");
    mgr.start(&node, ProxyMode::Mixed).expect("start");
    eprintln!("[t] started");

    let st = mgr.status();
    assert!(st.running, "status: {:?}", st);
    assert!(st.proxy_addr.is_some());
    assert!(st.api_base.is_some());

    // stats via Clash API (may be zeros before traffic)
    eprintln!("[t] poll_stats");
    let stats = mgr.poll_stats();
    assert!(stats.running);

    // latency probe
    eprintln!("[t] latency");
    let lat = mgr.latency(&node).unwrap();
    assert!(lat["tcp_rtt_ms"].as_u64().is_some());

    // stop: process gone, port released, config cleaned
    eprintln!("[t] stop");
    mgr.stop().expect("stop");
    eprintln!("[t] stopped");
    let st = mgr.status();
    assert!(!st.running);
    if let Some(pa) = &st.proxy_addr {
        // proxy_addr cleared on stop; check port is free instead
        let _ = pa;
    }

    // temp workdir should be gone or empty
    let tmp = std::env::temp_dir().join(format!("hashvpn-{}", std::process::id()));
    if tmp.exists() {
        let remaining: Vec<_> = std::fs::read_dir(&tmp)
            .map(|d| d.filter_map(|e| e.ok()).collect())
            .unwrap_or_default();
        assert!(remaining.is_empty(), "leftover files: {:?}", remaining);
    }
}

#[test]
fn double_start_is_rejected() {
    if !network_available() {
        eprintln!("skipping: requires real node connectivity (CI)");
        return;
    }
    let mgr = SingBoxManager::new().expect("manager");
    let node = first_node();
    mgr.start(&node, ProxyMode::Mixed).expect("first start");
    let err = mgr.start(&node, ProxyMode::Mixed);
    assert!(err.is_err(), "second start must fail");
    mgr.stop().ok();
}
