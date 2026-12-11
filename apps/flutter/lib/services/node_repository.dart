import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import '../models/node.dart';

/// Loads the embedded node catalog.
///
/// Phase 1: reads the bundled `assets/nodes.json`, kept in sync with
/// `configs/nodes.json` (single source of truth for node data).
/// Phase 3+: switches to `hashvpn_nodes_json()` from hashvpn-core so
/// the catalog is compiled into the Rust core instead.
class NodeRepository {
  NodeRepository._();

  static Future<NodeCatalog> load() async {
    final raw = await rootBundle.loadString('assets/nodes.json');
    final json = jsonDecode(raw) as Map<String, dynamic>;
    return NodeCatalog.fromJson(json);
  }
}
