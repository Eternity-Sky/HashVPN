//! sing-box child-process lifecycle manager.
//!
//! Owns at most ONE sing-box process. All state transitions are
//! serialized through `start`/`stop`/`restart`; callers must not
//! spawn sing-box themselves.

use std::collections::VecDeque;
use std::io::Read;
use std::net::{TcpListener, TcpStream, ToSocketAddrs};
use std::path::PathBuf;
use std::process::Child;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::engine::binary::{self, SingBox, PORT_WAIT};
use crate::engine::http;
use crate::error::{CoreError, Result};
use crate::nodes::NodeConfig;
use crate::singbox::{config_to_json, generate_config_with, ConfigOverrides, ProxyMode};

/// Rolling sing-box log buffer (redacted).
const LOG_CAP: usize = 400;

#[derive(Debug, serde::Serialize)]
pub struct SessionStats {
    pub running: bool,
    pub connected: bool,
    /// "127.0.0.1:port" of the mixed inbound (mixed mode).
    pub proxy_addr: Option<String>,
    /// Clash API base "http://127.0.0.1:port".
    pub api_base: Option<String>,
    pub pid: Option<u32>,
    pub uptime_ms: Option<u128>,
    /// Cumulative session counters from Clash API /traffic.
    pub session_down: u64,
    pub session_up: u64,
    /// Process-lifetime totals (survive reconnects within a session).
    pub total_down: u64,
    pub total_up: u64,
    /// Instantaneous rates from the last two samples.
    pub down_bps: u64,
    pub up_bps: u64,
    pub last_error: Option<String>,
}

impl Default for SessionStats {
    fn default() -> Self {
        Self {
            running: false,
            connected: false,
            proxy_addr: None,
            api_base: None,
            pid: None,
            uptime_ms: None,
            session_down: 0,
            session_up: 0,
            total_down: 0,
            total_up: 0,
            down_bps: 0,
            up_bps: 0,
            last_error: None,
        }
    }
}

struct Inner {
    child: Option<Child>,
    started_at: Option<Instant>,
    config_path: Option<PathBuf>,
    work_dir: Option<PathBuf>,
    proxy_addr: Option<String>,
    api_base: Option<String>,
    api_secret: String,
    node_uuid: String,
    /// Last Clash /traffic cumulative sample for rate computation.
    last_traffic: Option<(u64, u64, Instant)>, // (up, down, ts)
    /// Previous cumulative counters — used to accumulate `total_*`
    /// without double counting.
    prev_cumulative: Option<(u64, u64)>,       // (up, down)
    session_down: u64,
    session_up: u64,
    total_down: u64,
    total_up: u64,
    logs: VecDeque<String>,
    last_error: Option<String>,
    mode: ProxyMode,
}

pub struct SingBoxManager {
    exe: SingBox,
    inner: Mutex<Inner>,
}

impl SingBoxManager {
    pub fn new() -> Result<Self> {
        Ok(Self {
            exe: SingBox::locate()?,
            inner: Mutex::new(Inner {
                child: None,
                started_at: None,
                config_path: None,
                work_dir: None,
                proxy_addr: None,
                api_base: None,
                api_secret: String::new(),
                node_uuid: String::new(),
                last_traffic: None,
                prev_cumulative: None,
                session_down: 0,
                session_up: 0,
                total_down: 0,
                total_up: 0,
                logs: VecDeque::new(),
                last_error: None,
                mode: ProxyMode::Mixed,
            }),
        })
    }

    pub fn exe_version(&self) -> &str {
        self.exe.version()
    }

    /// Full connect flow: config -> check -> spawn -> wait port ->
    /// verify real proxy request. Blocks until verified or failed.
    ///
    /// `mode` is Mixed for Phase 4 local-proxy verification; Tun is
    /// wired but requires privileges (Phase 4.4).
    pub fn start(&self, node: &NodeConfig, mode: ProxyMode) -> Result<()> {
        // Single-instance guard.
        {
            let mut g = self.inner.lock().unwrap();
            if let Some(c) = &mut g.child {
                if matches!(c.try_wait(), Ok(None)) {
                    return Err(CoreError::Engine(
                        "sing-box already running".into(),
                    ));
                }
            }
        }

        // Allocate loopback-only ports.
        let proxy_port = alloc_port()?;
        let api_port = alloc_port()?;
        let api_secret = random_token();

        let ov = ConfigOverrides {
            mode,
            mixed_listen_port: proxy_port,
            clash_api_listen: format!("127.0.0.1:{}", api_port),
            clash_api_secret: api_secret.clone(),
            ..Default::default()
        };
        let config = generate_config_with(node, &ov)
            .map_err(|e| CoreError::Engine(format!("config: {}", e)))?;
        let config_json = config_to_json(&config)
            .map_err(|e| CoreError::Engine(format!("config json: {}", e)))?;

        // Custom sanity + REAL `sing-box check`.
        crate::singbox::validate_config_pub(&config)?;
        let work_dir = std::env::temp_dir().join(format!("hashvpn-{}", std::process::id()));
        std::fs::create_dir_all(&work_dir)
            .map_err(|e| CoreError::Engine(format!("workdir: {}", e)))?;
        let config_path = work_dir.join(format!(
            "config-{}.json",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis())
                .unwrap_or(0)
        ));
        std::fs::write(&config_path, &config_json)
            .map_err(|e| CoreError::Engine(format!("write config: {}", e)))?;

        let (ok, out) = self.exe.check(&config_path);
        if !ok {
            let _ = std::fs::remove_file(&config_path);
            let _ = std::fs::remove_dir(&work_dir);
            return Err(CoreError::Engine(format!(
                "sing-box check failed: {}",
                tail(&out, 800)
            )));
        }

        let mut child = binary::spawn(&self.exe, &config_path)
            .map_err(|e| CoreError::Engine(format!("spawn: {}", e)))?;
        // Job-object guard: if the owner process dies, sing-box dies
        // with it and the TUN interface/routes are torn down by the
        // driver — no orphaned VPN state.
        let _job_guarded = crate::engine::job::guard_child(&mut child);

        // Log pump threads.
        let logs = Arc::new(Mutex::new(VecDeque::<String>::new()));
        pump_logs(child.stdout.take(), logs.clone(), node.uuid.clone());
        pump_logs(child.stderr.take(), logs.clone(), node.uuid.clone());

        let proxy_addr = format!("127.0.0.1:{}", proxy_port);
        let api_base = format!("http://127.0.0.1:{}", api_port);

        // Wait for readiness, then verify a REAL request through the
        // tunnel — process liveness alone is NOT success.
        let verify = (|| -> Result<()> {
            match mode {
                ProxyMode::Mixed => {
                    wait_port(&proxy_addr, PORT_WAIT)?;
                    // Real proxied HTTP request. cp.cloudflare.com
                    // returns 200/204 (some exits 400 — still proves
                    // the tunnel works, so only >=500 is fatal).
                    let (code, _ms) = http::http_get_via_proxy(
                        &proxy_addr,
                        "http://cp.cloudflare.com/",
                        Duration::from_secs(20),
                    )
                    .map_err(|e| {
                        CoreError::Engine(format!("proxy verify: {}", e))
                    })?;
                    if code == 0 || code >= 500 {
                        return Err(CoreError::Engine(format!(
                            "proxy verify bad status {}",
                            code
                        )));
                    }
                }
                ProxyMode::Tun => {
                    // TUN has no local proxy port — verify by making a
                    // real request that MUST traverse the tunnel
                    // (default route was captured). Retry while the
                    // interface/routes/DNS settle.
                    let deadline = Instant::now() + Duration::from_secs(25);
                    loop {
                        match http::http_get(
                            "http://cp.cloudflare.com/",
                            None,
                            Duration::from_secs(8),
                        ) {
                            Ok(_) => break,
                            Err(e) => {
                                // An HTTP 4xx still proves the tunnel
                                // delivered a response end-to-end.
                                if e.starts_with("HTTP 4") {
                                    break;
                                }
                                if Instant::now() >= deadline {
                                    return Err(CoreError::Engine(format!(
                                        "tun verify: {}",
                                        e
                                    )));
                                }
                                std::thread::sleep(Duration::from_millis(700));
                            }
                        }
                    }
                }
            }
            Ok(())
        })();

        if let Err(e) = verify {
            let _ = child.kill();
            let _ = child.wait();
            let _ = std::fs::remove_file(&config_path);
            let _ = std::fs::remove_dir(&work_dir);
            return Err(e);
        }

        {
            let mut g = self.inner.lock().unwrap();
            g.child = Some(child);
            g.started_at = Some(Instant::now());
            g.config_path = Some(config_path);
            g.work_dir = Some(work_dir);
            g.proxy_addr = Some(proxy_addr);
            g.api_base = Some(api_base);
            g.api_secret = api_secret;
            g.node_uuid = node.uuid.clone();
            g.mode = mode;
            g.last_traffic = None;
            g.prev_cumulative = None;
            g.session_down = 0;
            g.session_up = 0;
            g.total_down = 0;
            g.total_up = 0;
            g.last_error = None;
            // Merge pump buffer into inner logs.
            let mut pump = logs.lock().unwrap();
            for line in pump.drain(..) {
                push_log(&mut g.logs, line);
            }
        }
        Ok(())
    }

    /// Node-check mode: one sing-box process holding ALL nodes as
    /// named outbounds + Clash API. Per-node real proxy latency is
    /// then measured via `/proxies/{tag}/delay` — no process per
    /// node, no TUN, no system impact, and it can run alongside an
    /// active VPN session only if ports don't collide (they won't —
    /// this uses its own manager instance only when no session runs;
    /// callers must stop any active session first).
    pub fn start_check(&self, nodes: &[NodeConfig]) -> Result<()> {
        {
            let mut g = self.inner.lock().unwrap();
            if let Some(c) = &mut g.child {
                if matches!(c.try_wait(), Ok(None)) {
                    return Err(CoreError::Engine(
                        "sing-box already running".into(),
                    ));
                }
            }
        }
        let proxy_port = alloc_port()?;
        let api_port = alloc_port()?;
        let api_secret = random_token();

        let config = crate::singbox::generate_check_config(
            nodes,
            proxy_port,
            &format!("127.0.0.1:{}", api_port),
            &api_secret,
        )
        .map_err(|e| CoreError::Engine(format!("check config: {}", e)))?;
        let config_json = config_to_json(&config)
            .map_err(|e| CoreError::Engine(format!("config json: {}", e)))?;

        let work_dir = std::env::temp_dir().join(format!("hashvpn-{}", std::process::id()));
        std::fs::create_dir_all(&work_dir)
            .map_err(|e| CoreError::Engine(format!("workdir: {}", e)))?;
        let config_path = work_dir.join(format!(
            "check-{}.json",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis())
                .unwrap_or(0)
        ));
        std::fs::write(&config_path, &config_json)
            .map_err(|e| CoreError::Engine(format!("write config: {}", e)))?;

        let (ok, out) = self.exe.check(&config_path);
        if !ok {
            let _ = std::fs::remove_file(&config_path);
            let _ = std::fs::remove_dir(&work_dir);
            return Err(CoreError::Engine(format!(
                "sing-box check failed: {}",
                tail(&out, 800)
            )));
        }

        let mut child = binary::spawn(&self.exe, &config_path)
            .map_err(|e| CoreError::Engine(format!("spawn: {}", e)))?;
        let _job_guarded = crate::engine::job::guard_child(&mut child);

        let logs = Arc::new(Mutex::new(VecDeque::<String>::new()));
        // No node uuid to redact in check mode.
        pump_logs(child.stdout.take(), logs.clone(), String::new());
        pump_logs(child.stderr.take(), logs.clone(), String::new());

        // Wait for the clash API port, then verify it answers.
        let api_base = format!("http://127.0.0.1:{}", api_port);
        let api_ready = (|| -> Result<()> {
            wait_port(&format!("127.0.0.1:{}", api_port), PORT_WAIT)?;
            http::http_get(
                &format!("{}/version", api_base),
                Some(&api_secret),
                Duration::from_secs(5),
            )
            .map_err(|e| CoreError::Engine(format!("clash api: {}", e)))?;
            Ok(())
        })();
        if let Err(e) = api_ready {
            let _ = child.kill();
            let _ = child.wait();
            let _ = std::fs::remove_file(&config_path);
            let _ = std::fs::remove_dir(&work_dir);
            return Err(e);
        }

        {
            let mut g = self.inner.lock().unwrap();
            g.child = Some(child);
            g.started_at = Some(Instant::now());
            g.config_path = Some(config_path);
            g.work_dir = Some(work_dir);
            g.proxy_addr = Some(format!("127.0.0.1:{}", proxy_port));
            g.api_base = Some(api_base);
            g.api_secret = api_secret;
            g.node_uuid = String::new();
            g.last_traffic = None;
            g.prev_cumulative = None;
            g.session_down = 0;
            g.session_up = 0;
            g.total_down = 0;
            g.total_up = 0;
            g.last_error = None;
            let mut pump = logs.lock().unwrap();
            for line in pump.drain(..) {
                push_log(&mut g.logs, line);
            }
        }
        Ok(())
    }

    /// Real proxy latency for one outbound tag via Clash API
    /// `/proxies/{tag}/delay`. Returns milliseconds.
    pub fn node_delay(&self, tag: &str, timeout_ms: u64) -> Result<u64> {
        let g = self.inner.lock().unwrap();
        let (base, secret) = match (&g.api_base, g.api_secret.is_empty()) {
            (Some(b), false) => (b.clone(), g.api_secret.clone()),
            _ => return Err(CoreError::Engine("nodecheck not running".into())),
        };
        let url = format!(
            "{}/proxies/{}/delay?timeout={}&url=http%3A%2F%2Fwww.gstatic.com%2Fgenerate_204",
            base, tag, timeout_ms
        );
        let body = http::http_get(&url, Some(&secret), Duration::from_secs(timeout_ms / 1000 + 5))
            .map_err(|e| CoreError::Engine(format!("delay {}: {}", tag, e)))?;
        let v: Value = serde_json::from_str(&body)
            .map_err(|e| CoreError::Engine(format!("delay parse: {}", e)))?;
        v["delay"]
            .as_u64()
            .ok_or_else(|| CoreError::Engine(format!("no delay for {}", tag)))
    }

    /// TCP connect RTT to host:port (no proxy involved).
    pub fn tcp_rtt(host: &str, port: u16) -> Option<u64> {
        tcp_rtt(host, port, Duration::from_secs(4))
    }

    /// Graceful-ish stop: sing-box has no stdin protocol, so we kill
    /// the child (it cleans up its TUN/routes on exit) and remove the
    /// private config file.
    pub fn stop(&self) -> Result<()> {
        let mut g = self.inner.lock().unwrap();
        let mut had = false;
        if let Some(mut c) = g.child.take() {
            had = true;
            let _ = c.kill();
            let _ = c.wait();
        }
        if let Some(p) = g.config_path.take() {
            let _ = std::fs::remove_file(p);
        }
        if let Some(d) = g.work_dir.take() {
            let _ = std::fs::remove_dir(d);
        }
        g.started_at = None;
        g.proxy_addr = None;
        g.api_base = None;
        g.api_secret.clear();
        g.node_uuid.clear();
        g.last_traffic = None;
        g.prev_cumulative = None;
        g.last_error = None;
        drop(g);
        if !had {
            return Err(CoreError::Engine("not running".into()));
        }
        Ok(())
    }

    /// Restart with the same node (reconnect path).
    pub fn restart(&self, node: &NodeConfig, mode: ProxyMode) -> Result<()> {
        let _ = self.stop();
        self.start(node, mode)
    }

    /// Live status snapshot.
    pub fn status(&self) -> SessionStats {
        let mut g = self.inner.lock().unwrap();
        // Reap child if it exited on its own.
        if let Some(c) = &mut g.child {
            match c.try_wait() {
                Ok(Some(_)) => {
                    g.child = None;
                    g.started_at = None;
                    if g.last_error.is_none() {
                        g.last_error = Some("process exited".into());
                    }
                }
                Ok(None) => {}
                Err(_) => {}
            }
        }
        SessionStats {
            running: g.child.is_some(),
            connected: g.child.is_some() && g.last_error.is_none(),
            proxy_addr: g.proxy_addr.clone(),
            api_base: g.api_base.clone(),
            pid: g.child.as_ref().map(|c| c.id()),
            uptime_ms: g.started_at.map(|t| t.elapsed().as_millis()),
            session_down: g.session_down,
            session_up: g.session_up,
            total_down: g.total_down,
            total_up: g.total_up,
            down_bps: 0,
            up_bps: 0,
            last_error: g.last_error.clone(),
        }
    }

    /// Fetch real traffic counters from Clash API /traffic and derive
    /// rates. Safe to call on a timer; failures degrade gracefully.
    pub fn poll_stats(&self) -> SessionStats {
        let mut g = self.inner.lock().unwrap();
        let api = match (&g.api_base, g.api_secret.is_empty()) {
            (Some(b), false) => (b.clone(), g.api_secret.clone()),
            _ => {
                return SessionStats {
                    running: g.child.is_some(),
                    connected: g.child.is_some(),
                    proxy_addr: g.proxy_addr.clone(),
                    api_base: g.api_base.clone(),
                    pid: g.child.as_ref().map(|c| c.id()),
                    uptime_ms: g.started_at.map(|t| t.elapsed().as_millis()),
                    session_down: g.session_down,
                    session_up: g.session_up,
                    total_down: g.total_down,
                    total_up: g.total_up,
                    down_bps: 0,
                    up_bps: 0,
                    last_error: g.last_error.clone(),
                }
            }
        };

        let url = format!("{}/traffic", api.0);
        match http::http_get(&url, Some(&api.1), Duration::from_secs(3)) {
            Ok(body) => {
                if let Ok(v) = serde_json::from_str::<Value>(&body) {
                    let up = v["up"].as_u64().unwrap_or(0);
                    let down = v["down"].as_u64().unwrap_or(0);
                    let now = Instant::now();
                    let mut down_bps = 0u64;
                    let mut up_bps = 0u64;
                    if let Some((pu, pd, pt)) = g.last_traffic {
                        let dt = now.duration_since(pt).as_secs_f64().max(0.001);
                        down_bps = ((down.saturating_sub(pd)) as f64 / dt) as u64;
                        up_bps = ((up.saturating_sub(pu)) as f64 / dt) as u64;
                    }
                    g.last_traffic = Some((up, down, now));
                    // session_* mirror the cumulative Clash counters;
                    // total_* accumulate positive deltas so reconnects
                    // never double count.
                    if let Some((pu, pd)) = g.prev_cumulative {
                        g.total_up = g
                            .total_up
                            .saturating_add(up.saturating_sub(pu));
                        g.total_down = g
                            .total_down
                            .saturating_add(down.saturating_sub(pd));
                    }
                    g.prev_cumulative = Some((up, down));
                    g.session_down = down;
                    g.session_up = up;
                    SessionStats {
                        running: true,
                        connected: true,
                        proxy_addr: g.proxy_addr.clone(),
                        api_base: g.api_base.clone(),
                        pid: g.child.as_ref().map(|c| c.id()),
                        uptime_ms: g.started_at.map(|t| t.elapsed().as_millis()),
                        session_down: down,
                        session_up: up,
                        total_down: g.total_down,
                        total_up: g.total_up,
                        down_bps,
                        up_bps,
                        last_error: None,
                    }
                } else {
                    self.snapshot(g)
                }
            }
            Err(e) => {
                g.last_error = Some(format!("stats: {}", e));
                self.snapshot(g)
            }
        }
    }

    fn snapshot(&self, g: std::sync::MutexGuard<Inner>) -> SessionStats {
        SessionStats {
            running: g.child.is_some(),
            connected: g.child.is_some() && g.last_error.is_none(),
            proxy_addr: g.proxy_addr.clone(),
            api_base: g.api_base.clone(),
            pid: g.child.as_ref().map(|c| c.id()),
            uptime_ms: g.started_at.map(|t| t.elapsed().as_millis()),
            session_down: g.session_down,
            session_up: g.session_up,
            total_down: g.total_down,
            total_up: g.total_up,
            down_bps: 0,
            up_bps: 0,
            last_error: g.last_error.clone(),
        }
    }

    /// Recent redacted log lines.
    pub fn logs(&self, n: usize) -> Vec<String> {
        let g = self.inner.lock().unwrap();
        g.logs.iter().rev().take(n).rev().cloned().collect()
    }

    /// Measure latency: TCP RTT to the node server, and (when running)
    /// real proxy latency — CONNECT through mixed inbound, or a real
    /// HTTP request through the TUN tunnel.
    pub fn latency(&self, node: &NodeConfig) -> Result<Value> {
        let tcp_rtt = tcp_rtt(node.server.as_str(), node.server_port, Duration::from_secs(4));
        let (mode, proxy_addr) = {
            let g = self.inner.lock().unwrap();
            (g.mode, g.proxy_addr.clone())
        };
        let proxy_ms = match mode {
            ProxyMode::Mixed => proxy_addr.and_then(|pa| {
                http::proxy_connect_ok(&pa, "www.gstatic.com", 443, Duration::from_secs(10))
                    .ok()
                    .map(|ms| ms as u64)
            }),
            ProxyMode::Tun => {
                // Real request through the tunnel; any HTTP response
                // (even 4xx from the exit) proves the path works.
                let t0 = Instant::now();
                match http::http_get(
                    "http://cp.cloudflare.com/",
                    None,
                    Duration::from_secs(10),
                ) {
                    Ok(_) => Some(t0.elapsed().as_millis() as u64),
                    Err(e) if e.starts_with("HTTP 4") => {
                        Some(t0.elapsed().as_millis() as u64)
                    }
                    _ => None,
                }
            }
        };
        Ok(json!({
            "tcp_rtt_ms": tcp_rtt,
            "proxy_rtt_ms": proxy_ms,
        }))
    }
}

// ---- helpers ----

pub fn alloc_port() -> Result<u16> {
    let l = TcpListener::bind("127.0.0.1:0")
        .map_err(|e| CoreError::Engine(format!("alloc port: {}", e)))?;
    Ok(l
        .local_addr()
        .map_err(|e| CoreError::Engine(e.to_string()))?
        .port())
}

fn wait_port(addr: &str, timeout: Duration) -> Result<()> {
    let deadline = Instant::now() + timeout;
    let sock = addr
        .to_socket_addrs()
        .map_err(|e| CoreError::Engine(e.to_string()))?
        .next()
        .ok_or_else(|| CoreError::Engine("bad addr".into()))?;
    loop {
        if TcpStream::connect_timeout(&sock, Duration::from_millis(500)).is_ok() {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(CoreError::Engine(format!(
                "port {} not ready in {:?}",
                addr,
                timeout
            )));
        }
        std::thread::sleep(Duration::from_millis(150));
    }
}

fn tcp_rtt(host: &str, port: u16, timeout: Duration) -> Option<u64> {
    let addr = format!("{}:{}", host, port);
    let sock = addr.to_socket_addrs().ok()?.next()?;
    let t = Instant::now();
    TcpStream::connect_timeout(&sock, timeout).ok()?;
    Some(t.elapsed().as_millis() as u64)
}

fn pump_logs(
    stream: Option<impl Read + Send + 'static>,
    logs: Arc<Mutex<VecDeque<String>>>,
    uuid: String,
) {
    let Some(mut s) = stream else { return };
    std::thread::spawn(move || {
        let mut buf = [0u8; 8192];
        let mut pending = String::new();
        loop {
            match s.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    pending.push_str(&String::from_utf8_lossy(&buf[..n]));
                    while let Some(i) = pending.find('\n') {
                        let line = pending[..i].trim_end().to_string();
                        pending.drain(..=i);
                        let line = redact(&line, &uuid);
                        if !line.is_empty() {
                            let mut g = logs.lock().unwrap();
                            if g.len() >= LOG_CAP {
                                g.pop_front();
                            }
                            g.push_back(line);
                        }
                    }
                }
            }
        }
    });
}

fn push_log(logs: &mut VecDeque<String>, line: String) {
    if logs.len() >= LOG_CAP {
        logs.pop_front();
    }
    logs.push_back(line);
}

/// Strip node credentials from log lines before they leave Rust.
fn redact(line: &str, uuid: &str) -> String {
    if uuid.is_empty() {
        return line.to_string();
    }
    line.replace(uuid, "<redacted>")
}

/// Cryptographically-weak-but-unique hex token for localhost IPC
/// secrets (Clash API, helper auth). 128 bits of xorshift output.
pub fn random_token() -> String {
    use std::time::{SystemTime, UNIX_EPOCH};
    // 128-bit secret from system time + pid + an atomic counter,
    // hex-encoded. Sufficient for a localhost-only Clash API.
    static CTR: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let c = CTR.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut x = nanos ^ (std::process::id() as u64) << 32 ^ c.wrapping_mul(0x9E3779B97F4A7C15);
    // xorshift to decorrelate
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    format!("{:016x}{:016x}", x, x.rotate_left(32))
}

fn tail(s: &str, n: usize) -> String {
    if s.len() <= n {
        s.to_string()
    } else {
        s[s.len() - n..].to_string()
    }
}
