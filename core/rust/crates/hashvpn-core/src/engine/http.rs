//! Minimal blocking HTTP client for localhost APIs (Clash API traffic
//! stats) and proxy verification requests. No external deps.

use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::{Duration, Instant};

/// GET `url` through an HTTP proxy at `proxy` ("127.0.0.1:port").
/// Returns (status_code, elapsed_ms). `url` must be absolute http://.
/// For https:// targets this only measures CONNECT tunnel setup +
/// TLS-less handshake is NOT performed — use `proxy_https_ok` below.
pub fn http_get_via_proxy(
    proxy: &str,
    url: &str,
    timeout: Duration,
) -> Result<(u16, u128), String> {
    let start = Instant::now();
    let mut stream = TcpStream::connect_timeout(
        &proxy
            .to_socket_addrs()
            .map_err(|e| e.to_string())?
            .next()
            .ok_or("bad proxy addr")?,
        timeout,
    )
    .map_err(|e| format!("connect proxy: {}", e))?;
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;

    let req = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\nUser-Agent: hashvpn-check\r\nAccept: */*\r\nConnection: close\r\n\r\n",
        url,
        host_of(url)
    );
    stream.write_all(req.as_bytes()).map_err(|e| e.to_string())?;

    let mut buf = [0u8; 512];
    let n = stream.read(&mut buf).map_err(|e| e.to_string())?;
    let head = String::from_utf8_lossy(&buf[..n]);
    let code: u16 = head
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    Ok((code, start.elapsed().as_millis()))
}

/// Verify the proxy can establish a tunnel to an https host: send
/// CONNECT, expect "200". Measures full proxy RTT incl. upstream.
pub fn proxy_connect_ok(
    proxy: &str,
    host: &str,
    port: u16,
    timeout: Duration,
) -> Result<u128, String> {
    let start = Instant::now();
    let addr = format!("{}:{}", proxy, "");
    let _ = addr;
    let sock = proxy
        .to_socket_addrs()
        .map_err(|e| e.to_string())?
        .next()
        .ok_or("bad proxy addr")?;
    let mut stream = TcpStream::connect_timeout(&sock, timeout)
        .map_err(|e| format!("connect proxy: {}", e))?;
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;

    let req = format!(
        "CONNECT {}:{} HTTP/1.1\r\nHost: {}:{}\r\nUser-Agent: hashvpn-check\r\n\r\n",
        host, port, host, port
    );
    stream.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
    let mut buf = [0u8; 512];
    let n = stream.read(&mut buf).map_err(|e| e.to_string())?;
    let head = String::from_utf8_lossy(&buf[..n]);
    let code: u16 = head
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    if code == 200 {
        Ok(start.elapsed().as_millis())
    } else {
        Err(format!("CONNECT {} -> HTTP {}", host, code))
    }
}

/// GET `url` and return the FIRST complete JSON object `{...}` found
/// in the response body. Needed for sing-box's Clash-compatible
/// `/traffic`, which streams chunked `{"up":..,"down":..}` updates
/// forever — a normal Content-Length read would never finish.
pub fn http_get_first_json(
    url: &str,
    auth_bearer: Option<&str>,
    timeout: Duration,
) -> Result<String, String> {
    let host_port = url
        .trim_start_matches("http://")
        .split('/')
        .next()
        .ok_or("bad url")?;
    let (host, port) = match host_port.split_once(':') {
        Some((h, p)) => (h.to_string(), p.parse::<u16>().unwrap_or(80)),
        None => (host_port.to_string(), 80),
    };
    let path = {
        let rest = url.trim_start_matches("http://");
        match rest.find('/') {
            Some(i) => rest[i..].to_string(),
            None => "/".to_string(),
        }
    };
    let addr = format!("{}:{}", host, port);
    let sock = addr
        .to_socket_addrs()
        .map_err(|e| e.to_string())?
        .next()
        .ok_or("resolve failed")?;
    let mut stream = TcpStream::connect_timeout(&sock, timeout)
        .map_err(|e| format!("connect {}: {}", addr, e))?;
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;
    let auth = auth_bearer
        .map(|s| format!("Authorization: Bearer {}\r\n", s))
        .unwrap_or_default();
    let req = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\n{}Connection: close\r\n\r\n",
        path, host_port, auth
    );
    stream.write_all(req.as_bytes()).map_err(|e| e.to_string())?;

    let deadline = Instant::now() + timeout;
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    // Read until we can extract one balanced {...} object.
    loop {
        if Instant::now() >= deadline {
            return Err("first-json deadline exceeded".into());
        }
        match stream.read(&mut tmp) {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(&tmp[..n]);
                if let Some(obj) = extract_first_json(&buf) {
                    return Ok(obj);
                }
                if buf.len() > 65536 {
                    return Err("first-json too large".into());
                }
            }
            Err(e)
                if e.kind() == std::io::ErrorKind::TimedOut
                    || e.kind() == std::io::ErrorKind::WouldBlock =>
            {
                return Err(format!("first-json read timeout: {}", e));
            }
            Err(e) => return Err(format!("first-json read: {}", e)),
        }
    }
    extract_first_json(&buf).ok_or_else(|| "no json object in response".into())
}

/// Find the first `{` and return the balanced-brace JSON object.
/// Tolerates chunked-transfer framing around it.
fn extract_first_json(buf: &[u8]) -> Option<String> {
    let start = buf.iter().position(|&b| b == b'{')?;
    let mut depth = 0i32;
    let mut in_str = false;
    let mut esc = false;
    for (i, &b) in buf[start..].iter().enumerate() {
        if in_str {
            if esc {
                esc = false;
            } else if b == b'\\' {
                esc = true;
            } else if b == b'"' {
                in_str = false;
            }
            continue;
        }
        match b {
            b'"' => in_str = true,
            b'{' => depth += 1,
            b'}' => {
                depth -= 1;
                if depth == 0 {
                    return Some(
                        String::from_utf8_lossy(&buf[start..start + i + 1])
                            .to_string(),
                    );
                }
            }
            _ => {}
        }
    }
    None
}

fn find_subslice(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

fn host_of(url: &str) -> String {
    url.trim_start_matches("http://")
        .trim_start_matches("https://")
        .split('/')
        .next()
        .unwrap_or("")
        .split(':')
        .next()
        .unwrap_or("")
        .to_string()
}

/// Plain GET to `url` (no proxy). Used for clash API on localhost.
/// Returns body on 2xx.
pub fn http_get(url: &str, auth_bearer: Option<&str>, timeout: Duration) -> Result<String, String> {
    let start = Instant::now();
    let _ = start;
    let host_port = url
        .trim_start_matches("http://")
        .split('/')
        .next()
        .ok_or("bad url")?;
    let (host, port) = match host_port.split_once(':') {
        Some((h, p)) => (h.to_string(), p.parse::<u16>().unwrap_or(80)),
        None => (host_port.to_string(), 80),
    };
    let path = {
        let rest = url.trim_start_matches("http://");
        match rest.find('/') {
            Some(i) => rest[i..].to_string(),
            None => "/".to_string(),
        }
    };
    let addr = format!("{}:{}", host, port);
    let sock = addr
        .to_socket_addrs()
        .map_err(|e| e.to_string())?
        .next()
        .ok_or("resolve failed")?;
    let mut stream = TcpStream::connect_timeout(&sock, timeout)
        .map_err(|e| format!("connect {}: {}", addr, e))?;
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|e| e.to_string())?;

    let auth = auth_bearer
        .map(|s| format!("Authorization: Bearer {}\r\n", s))
        .unwrap_or_default();
    let req = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\n{}Connection: close\r\n\r\n",
        path, host_port, auth
    );
    stream.write_all(req.as_bytes()).map_err(|e| e.to_string())?;

    let mut body = Vec::new();
    // Read until EOF or the declared Content-Length is satisfied —
    // some servers keep the socket open (keep-alive) after responding,
    // so read_to_end would block until the read timeout fires.
    let mut buf = [0u8; 8192];
    let deadline = Instant::now() + timeout;
    let mut headers_done = false;
    let mut content_length: Option<usize> = None;
    loop {
        if Instant::now() >= deadline {
            return Err("http_get deadline exceeded".into());
        }
        match stream.read(&mut buf) {
            Ok(0) => break, // EOF
            Ok(n) => {
                body.extend_from_slice(&buf[..n]);
                if !headers_done {
                    if let Some(idx) = find_subslice(&body, b"\r\n\r\n") {
                        headers_done = true;
                        let head = String::from_utf8_lossy(&body[..idx]);
                        for line in head.lines() {
                            if let Some(v) =
                                line.to_ascii_lowercase().strip_prefix("content-length:")
                            {
                                content_length = v.trim().parse().ok();
                            }
                        }
                    }
                }
                if headers_done {
                    if let Some(cl) = content_length {
                        let body_start = find_subslice(&body, b"\r\n\r\n")
                            .map(|i| i + 4)
                            .unwrap_or(0);
                        if body.len() - body_start >= cl {
                            break;
                        }
                    } else if body.windows(2).any(|w| w == b"0\r") {
                        // chunked/unknown — rely on EOF or deadline
                    }
                }
            }
            Err(e)
                if e.kind() == std::io::ErrorKind::TimedOut
                    || e.kind() == std::io::ErrorKind::WouldBlock =>
            {
                return Err(format!("http_get read timeout: {}", e));
            }
            Err(e) => return Err(format!("http_get read: {}", e)),
        }
    }
    let text = String::from_utf8_lossy(&body).to_string();
    // Split headers/body
    if let Some(idx) = text.find("\r\n\r\n") {
        let head = &text[..idx];
        let status: u16 = head
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        if !(200..300).contains(&status) {
            return Err(format!("HTTP {}", status));
        }
        Ok(text[idx + 4..].to_string())
    } else {
        Err("malformed response".into())
    }
}
