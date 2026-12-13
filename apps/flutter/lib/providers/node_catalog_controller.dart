import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/node.dart';
import '../services/node_check_service.dart';
import '../services/node_repository.dart';
import '../services/subscription_service.dart';

/// Holds the active node catalog for the whole app.
/// Loaded once from [NodeRepository] (Rust core -> override -> asset).
class NodeCatalogController extends ChangeNotifier {
  NodeCatalog? _catalog;
  String? _error;
  bool _loading = true;
  bool _refreshing = false;
  Map<String, NodeCheckResult> _checkResults = {};
  bool _checking = false;
  String? _checkError;
  int _checkDone = 0;
  int _checkTotal = 0;

  NodeCatalog? get catalog => _catalog;
  String? get error => _error;
  bool get loading => _loading;
  bool get refreshing => _refreshing;
  Map<String, NodeCheckResult> get checkResults => _checkResults;
  bool get checking => _checking;
  String? get checkError => _checkError;
  int get checkDone => _checkDone;
  int get checkTotal => _checkTotal;

  Future<void> load() async {
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final hadOverride = await NodeRepository.hasOverride();
      _catalog = await NodeRepository.load();
      _checkResults = await NodeCheckService.loadResults();
      // Fully-automatic mode: refresh measurements in the background
      // when we have none or they're stale (>24h). Never blocks UI.
      final stale = _checkResults.values.every(
          (r) => DateTime.now().millisecondsSinceEpoch - r.checkedAt >
              const Duration(hours: 24).inMilliseconds);
      if (_checkResults.isEmpty || stale) {
        unawaited(runNodeCheck());
      }
      // First launch (no persisted subscription catalog): pull fresh
      // nodes in the background — the bundled catalog stays visible
      // until the refresh lands.
      if (!hadOverride) {
        unawaited(refreshNodes());
      }
    } catch (e) {
      _error = e.toString();
      _catalog = null;
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  /// Batch-probe every node through the Rust check core. Results are
  /// REAL proxy measurements; failures are recorded, never faked.
  Future<void> runNodeCheck() async {
    final cat = _catalog;
    if (cat == null || _checking) return;
    _checking = true;
    _checkError = null;
    _checkDone = 0;
    _checkTotal = cat.nodes.length;
    notifyListeners();
    try {
      final catalogJson = await NodeRepository.catalogJson();
      final results = await NodeCheckService.runAll(
        catalogJson,
        onProgress: (d, t) {
          _checkDone = d;
          notifyListeners();
        },
      );
      _checkResults = results;
    } catch (e) {
      _checkError = e.toString();
    } finally {
      _checking = false;
      notifyListeners();
    }
  }

  /// Refresh nodes from the hardcoded subscription. On failure the
  /// previous catalog stays active (enforced inside the service).
  Future<RefreshResult> refreshNodes() async {
    if (_refreshing) {
      return const RefreshResult.failure('already refreshing');
    }
    _refreshing = true;
    notifyListeners();
    try {
      final result = await SubscriptionService.refresh();
      if (result.ok) await load();
      return result;
    } finally {
      _refreshing = false;
      notifyListeners();
    }
  }
}
