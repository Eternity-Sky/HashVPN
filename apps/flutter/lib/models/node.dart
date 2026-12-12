/// Mirrors `hashvpn_core::nodes::NodeConfig` / `NodeCatalog`
/// (snake_case JSON). The full raw JSON is retained so it can be
/// passed back to Rust for config generation without data loss.
class NodeConfig {
  NodeConfig._(this.raw);

  /// Raw snake_case JSON exactly as produced by hashvpn-core.
  final Map<String, dynamic> raw;

  factory NodeConfig.fromJson(Map<String, dynamic> j) =>
      NodeConfig._(Map<String, dynamic>.of(j));

  String get id => raw['id'] as String;
  String get name => raw['name'] as String? ?? id;
  String get protocol => raw['protocol'] as String? ?? 'vless';
  String get server => raw['server'] as String? ?? '';
  int get serverPort => raw['server_port'] as int? ?? 0;
  String get uuid => raw['uuid'] as String? ?? '';

  /// JSON suitable for `hashvpn_generate_config` (full fidelity).
  Map<String, dynamic> toJson() => Map<String, dynamic>.of(raw);
}

/// Mirrors `NodeCatalog` (`configs/nodes.json`).
class NodeCatalog {
  NodeCatalog._(this.raw);

  final Map<String, dynamic> raw;

  factory NodeCatalog.fromJson(Map<String, dynamic> j) =>
      NodeCatalog._(Map<String, dynamic>.of(j));

  int get version => raw['version'] as int? ?? 1;
  String? get defaultNodeId => raw['default_node'] as String?;
  List<NodeConfig> get nodes => (raw['nodes'] as List? ?? [])
      .map((e) => NodeConfig.fromJson(e as Map<String, dynamic>))
      .toList();

  NodeConfig? nodeById(String? id) {
    if (id == null) return null;
    for (final n in nodes) {
      if (n.id == id) return n;
    }
    return null;
  }

  /// Default node per catalog, else first.
  NodeConfig? get defaultNode =>
      nodeById(defaultNodeId) ?? (nodes.isEmpty ? null : nodes.first);
}
