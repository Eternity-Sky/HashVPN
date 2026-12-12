import 'package:flutter/foundation.dart';

import '../models/node.dart';
import '../services/node_repository.dart';
import '../services/subscription_service.dart';

/// Holds the active node catalog for the whole app.
/// Loaded once from [NodeRepository] (Rust core -> override -> asset).
class NodeCatalogController extends ChangeNotifier {
  NodeCatalog? _catalog;
  String? _error;
  bool _loading = true;
  bool _refreshing = false;

  NodeCatalog? get catalog => _catalog;
  String? get error => _error;
  bool get loading => _loading;
  bool get refreshing => _refreshing;

  Future<void> load() async {
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      _catalog = await NodeRepository.load();
    } catch (e) {
      _error = e.toString();
      _catalog = null;
    } finally {
      _loading = false;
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
