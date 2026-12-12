//! Locate and interrogate the pinned sing-box binary.

use std::path::PathBuf;
use std::process::Command;
use std::time::Duration;

use crate::error::{CoreError, Result};

/// Resolved sing-box executable.
pub struct SingBox {
    pub path: PathBuf,
    /// `sing-box version` output, first line, e.g. "sing-box version 1.14.9".
    pub version_line: String,
}

impl SingBox {
    /// Locate the sing-box binary.
    ///
    /// Search order:
    /// 1. `HASHVPN_SINGBOX` env var (explicit override / tests)
    /// 2. `vendor/sing-box/sing-box.exe` (Windows) / `sing-box`
    ///    (unix) inside the repo, found by walking up from the crate
    ///    manifest dir — used when running via cargo.
    /// 3. `sing-box` on PATH.
    pub fn locate() -> Result<Self> {
        let candidates: Vec<PathBuf> = {
            let mut v = Vec::new();
            if let Ok(p) = std::env::var("HASHVPN_SINGBOX") {
                if !p.is_empty() {
                    v.push(PathBuf::from(p));
                }
            }
            // Walk up from CARGO_MANIFEST_DIR (core/rust/crates/hashvpn-core)
            // to the repo root and look in vendor/sing-box.
            let mut dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
            for _ in 0..6 {
                dir.pop();
                push_vendor_candidate(&mut v, &dir);
            }
            // Also walk up from the running executable — covers the
            // Flutter runner output dir and installed layouts where
            // CARGO_MANIFEST_DIR does not exist.
            if let Ok(exe) = std::env::current_exe() {
                let mut dir = exe;
                for _ in 0..8 {
                    if !dir.pop() {
                        break;
                    }
                    push_vendor_candidate(&mut v, &dir);
                }
            }
            v
        };

        for c in candidates {
            if c.exists() {
                return Self::probe(c);
            }
        }

        // PATH lookup
        if let Ok(out) = singbox_command("sing-box").arg("version").output() {
            if out.status.success() {
                let line = String::from_utf8_lossy(&out.stdout)
                    .lines()
                    .next()
                    .unwrap_or("")
                    .to_string();
                let path = which_singbox().unwrap_or_else(|| PathBuf::from("sing-box"));
                return Ok(SingBox {
                    path,
                    version_line: line,
                });
            }
        }

        Err(CoreError::SingBoxMissing)
    }

    fn probe(path: PathBuf) -> Result<Self> {
        let out = singbox_command(&path)
            .arg("version")
            .output()
            .map_err(|_| CoreError::SingBoxMissing)?;
        if !out.status.success() {
            return Err(CoreError::SingBoxMissing);
        }
        let line = String::from_utf8_lossy(&out.stdout)
            .lines()
            .next()
            .unwrap_or("")
            .to_string();
        Ok(SingBox {
            path,
            version_line: line,
        })
    }

    /// `sing-box version` first line.
    pub fn version(&self) -> &str {
        &self.version_line
    }

    /// `sing-box check -c <config>`; returns (success, combined output).
    pub fn check(&self, config_path: &std::path::Path) -> (bool, String) {
        match singbox_command(&self.path)
            .args(["check", "-c"])
            .arg(config_path)
            .output()
        {
            Ok(out) => {
                let mut s = String::from_utf8_lossy(&out.stdout).to_string();
                s.push_str(&String::from_utf8_lossy(&out.stderr));
                (out.status.success(), s)
            }
            Err(e) => (false, e.to_string()),
        }
    }
}

fn push_vendor_candidate(v: &mut Vec<PathBuf>, dir: &std::path::Path) {
    let exe = if cfg!(windows) {
        dir.join("vendor/sing-box/sing-box.exe")
    } else {
        dir.join("vendor/sing-box/sing-box")
    };
    if exe.exists() {
        v.push(exe);
    }
}

fn which_singbox() -> Option<PathBuf> {
    let name = if cfg!(windows) {
        "sing-box.exe"
    } else {
        "sing-box"
    };
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let p = dir.join(name);
        if p.exists() {
            return Some(p);
        }
    }
    None
}

/// Command builder for sing-box invocations. On Windows,
/// CREATE_NO_WINDOW stops the console-subsystem exe from popping a
/// window when the host app is GUI-subsystem.
fn singbox_command<S: AsRef<std::ffi::OsStr>>(prog: S) -> Command {
    let mut cmd = Command::new(prog);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd
}

/// Run `sing-box run -c <config>` as a child process with piped
/// stdout/stderr. Caller owns the Child.
pub fn spawn(sb: &SingBox, config_path: &std::path::Path) -> Result<std::process::Child> {
    singbox_command(&sb.path)
        .args(["run", "-c"])
        .arg(config_path)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(|e| CoreError::Engine(format!("spawn sing-box: {}", e)))
}

/// How long to wait for the mixed proxy port to accept connections.
pub const PORT_WAIT: Duration = Duration::from_secs(15);
