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

  /// Raw JSON of the EFFECTIVE catalog (override > embedded > asset).
  /// Used by node-check which needs the full node objects.
  static Future<String> catalogJson() async {
    final prefs = await SharedPreferences.getInstance();
    final override = prefs.getString(_overrideKey);
    if (override != null && override.isNotEmpty) {
      try {
        jsonDecode(override);
        return override;
      } catch (_) {
        // Corrupt override — fall through.
      }
    }
    try {
      return await HashVpnCore.nodesJson();
    } catch (_) {
      return await rootBundle.loadString('assets/nodes.json');
    }
  }

  static Future<NodeCatalog> load() async {
    final raw = await catalogJson();
    return NodeCatalog.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  /// True when a subscription-refreshed catalog is persisted — i.e.
  /// the app is NOT on first launch with only the bundled catalog.
  static Future<bool> hasOverride() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getString(_overrideKey);
    return v != null && v.isNotEmpty;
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
