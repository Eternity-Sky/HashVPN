import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/hashvpn_core.dart';
import '../models/node.dart';

/// Loads the node catalog.
///
/// Source priority:
/// 1. Subscription-refresh override persisted by [SubscriptionService]
///    (survives restarts, only written after a fully valid refresh).
/// 2. `hashvpn_nodes_json()` from the Rust core (embedded catalog).
/// 3. Bundled `assets/nodes.json` as a last resort (e.g. library
///    missing during early development).
class NodeRepository {
  NodeRepository._();

  static const _overrideKey = 'catalog_override_v1';

  static Future<NodeCatalog> load() async {
    final prefs = await SharedPreferences.getInstance();
    final override = prefs.getString(_overrideKey);
    if (override != null && override.isNotEmpty) {
      try {
        return NodeCatalog.fromJson(
            jsonDecode(override) as Map<String, dynamic>);
      } catch (_) {
        // Corrupt override — fall through to embedded catalog.
      }
    }
    try {
      final raw = await HashVpnCore.nodesJson();
      return NodeCatalog.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      // Fall through to bundled asset.
    }
    final asset = await rootBundle.loadString('assets/nodes.json');
    return NodeCatalog.fromJson(
        jsonDecode(asset) as Map<String, dynamic>);
  }

  /// Persist a refreshed catalog (raw JSON from hashvpn-core). Only
  /// call after the catalog has been fully validated.
  static Future<void> saveOverride(String catalogJson) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_overrideKey, catalogJson);
  }

  static Future<void> clearOverride() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_overrideKey);
  }
}
