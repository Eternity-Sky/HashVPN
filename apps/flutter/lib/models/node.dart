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

  /// Region code parsed from the node name. Subscription names are
  /// conventionally prefixed with a 2-letter code ("SG ...") or a
  /// regional-indicator flag emoji ("🇭🇰 ..."). Null when absent.
  String? get countryCode {
    final trimmed = name.trim();
    final runes = trimmed.runes.toList();
    if (runes.length >= 2 &&
        runes[0] >= 0x1F1E6 && runes[0] <= 0x1F1FF &&
        runes[1] >= 0x1F1E6 && runes[1] <= 0x1F1FF) {
      return String.fromCharCodes(
          [0x41 + runes[0] - 0x1F1E6, 0x41 + runes[1] - 0x1F1E6]);
    }
    final m = RegExp(r'^([A-Za-z]{2})\b').firstMatch(trimmed);
    return m?.group(1)?.toUpperCase();
  }

  /// Chinese display name for common regions; falls back to the code.
  static const _countryNames = {
    'SG': '新加坡', 'US': '美国', 'JP': '日本', 'HK': '香港',
    'TW': '台湾', 'KR': '韩国', 'GB': '英国', 'UK': '英国',
    'DE': '德国', 'FR': '法国', 'NL': '荷兰', 'CA': '加拿大',
    'AU': '澳大利亚', 'RU': '俄罗斯', 'IN': '印度', 'TR': '土耳其',
    'BR': '巴西', 'AE': '阿联酋', 'IT': '意大利', 'ES': '西班牙',
  };

  /// Country label for display ("新加坡", or the raw code if unknown).
  String? get country {
    final code = countryCode;
    if (code == null) return null;
    return _countryNames[code] ?? code;
  }

  /// Node name minus trailing "[...]" annotations (subscription
  /// servers append server/latency info there).
  String get displayName =>
      name.replaceAll(RegExp(r'\s*\[.*\]\s*$'), '').trim();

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
