//! Import a subscription node list (one `vless://` URI per line,
//! typically base64-decoded share-link output) into a `NodeCatalog`
//! JSON file matching `configs/nodes.json` schema v1.
//!
//! Usage:
//!   cargo run -p hashvpn-core --bin hashvpn-import -- <uris.txt> [out.json]
//!
//! Unparseable lines are skipped; the command fails only when zero
//! nodes parse or the generated catalog is invalid.

use std::fs;
use std::path::Path;

use hashvpn_core::nodes::catalog_from_uri_lines;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 2 {
        eprintln!("usage: hashvpn-import <uris.txt> [out.json]");
        std::process::exit(2);
    }
    let input = Path::new(&args[1]);
    let output = args.get(2).cloned().unwrap_or_else(|| "nodes.json".into());

    let raw = fs::read_to_string(input).expect("failed to read input file");
    let catalog = match catalog_from_uri_lines(&raw) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("import failed: {}", e);
            std::process::exit(1);
        }
    };

    let json = serde_json::to_string_pretty(&catalog).expect("serialize");
    fs::write(&output, format!("{}\n", json)).expect("failed to write output");
    println!("wrote {} node(s) to {}", catalog.nodes.len(), output);
}
