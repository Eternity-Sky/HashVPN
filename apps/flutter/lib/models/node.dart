/// Mirrors `hashvpn_core::nodes::NodeConfig` (snake_case JSON).
/// Only fields the UI needs are typed; full fidelity lives in Rust.
class NodeConfig {
  const NodeConfig({
    required this.id,
    required this.name,
    required this.protocol,
    required this.server,
    required this.serverPort,
    required this.uuid,
  });

  final String id;
  final String name;
  final String protocol;
  final String server;
  final int serverPort;
  final String uuid;

  factory NodeConfig.fromJson(Map<String, dynamic> j) => NodeConfig(
        id: j['id'] as String,
        name: j['name'] as String,
        protocol: j['protocol'] as String? ?? 'vless',
        server: j['server'] as String,
        serverPort: j['server_port'] as int,
        uuid: j['uuid'] as String,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'protocol': protocol,
        'server': server,
        'server_port': serverPort,
        'uuid': uuid,
      };
}

/// Mirrors `NodeCatalog` (`configs/nodes.json`).
class NodeCatalog {
  const NodeCatalog({required this.version, required this.nodes, this.defaultNodeId});

  final int version;
  final List<NodeConfig> nodes;
  final String? defaultNodeId;

  factory NodeCatalog.fromJson(Map<String, dynamic> j) => NodeCatalog(
        version: j['version'] as int? ?? 1,
        defaultNodeId: j['default_node'] as String?,
        nodes: (j['nodes'] as List? ?? [])
            .map((e) => NodeConfig.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}
