//! Import a subscription node list (one `vless://` URI per line,
//! typically base64-decoded share-link output) into a `NodeCatalog`
//! JSON file matching `configs/nodes.json` schema v1.
//!
//! Usage:
//!   cargo run -p hashvpn-core --bin hashvpn-import -- <uris.txt> [out.json]
//!
//! Exit code is non-zero if ANY line fails to parse — a partially
//! imported catalog is never written silently.

use std::fs;
use std::path::Path;

use hashvpn_core::nodes::NodeCatalog;
use hashvpn_core::vless_uri::parse_vless_uri;
use hashvpn_core::NodeConfig;

fn slug(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '.' {
                c.to_ascii_lowercase()
            } else {
                '-'
            }
        })
        .collect::<String>()
        .trim_matches('-')
        .to_string()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 2 {
        eprintln!("usage: hashvpn-import <uris.txt> [out.json]");
        std::process::exit(2);
    }
    let input = Path::new(&args[1]);
    let output = args.get(2).cloned().unwrap_or_else(|| "nodes.json".into());

    let raw = fs::read_to_string(input).expect("failed to read input file");
    let mut nodes: Vec<NodeConfig> = Vec::new();
    let mut errors: Vec<(usize, String)> = Vec::new();
    let mut used_ids = std::collections::HashSet::new();

    for (idx, line) in raw.lines().enumerate() {
        let line = line.trim().trim_start_matches('\u{feff}');
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        match parse_vless_uri(line) {
            Ok(mut node) => {
                // Stable, unique id derived from authority; suffix on clash.
                let base = format!("{}-{}", slug(&node.server), node.server_port);
                let mut id = base.clone();
                let mut n = 2;
                while !used_ids.insert(id.clone()) {
                    id = format!("{}-{}", base, n);
                    n += 1;
                }
                node.id = id;
                if node.name.is_empty() {
                    node.name = format!("{}:{}", node.server, node.server_port);
                }
                nodes.push(node);
            }
            Err(e) => errors.push((idx + 1, e.to_string())),
        }
    }

    if !errors.is_empty() {
        for (line, e) in &errors {
            eprintln!("line {}: {}", line, e);
        }
        eprintln!("{} line(s) failed; catalog NOT written", errors.len());
        std::process::exit(1);
    }
    if nodes.is_empty() {
        eprintln!("no nodes parsed");
        std::process::exit(1);
    }

    let first_id = nodes.first().map(|n| n.id.clone());
    let catalog = NodeCatalog {
        version: 1,
        nodes,
        default_node: first_id,
    };
    catalog.validate().expect("generated catalog failed validation");

    let json = serde_json::to_string_pretty(&catalog).expect("serialize");
    fs::write(&output, format!("{}\n", json)).expect("failed to write output");
    println!("wrote {} node(s) to {}", catalog.nodes.len(), output);
}
