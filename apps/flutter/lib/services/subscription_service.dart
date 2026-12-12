import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/hashvpn_core.dart';
import 'node_repository.dart';

/// Result of a subscription refresh attempt.
class RefreshResult {
  const RefreshResult.success(this.nodeCount)
      : ok = true,
        error = null;
  const RefreshResult.failure(this.error)
      : ok = false,
        nodeCount = 0;

  final bool ok;
  final int nodeCount;
  final String? error;
}

/// Subscription channel: fetch -> decode -> Rust parse -> persist.
///
/// Layering (per spec): networking lives here in Dart, NEVER in
/// hashvpn-core. Parsing/validation/id-dedup lives in Rust via
/// `hashvpn_catalog_from_uris`. The override file is only written
/// after the core returns a fully valid non-empty catalog, so a bad
/// subscription can never destroy the working node list.
class SubscriptionService {
  SubscriptionService._();

  /// Hardcoded developer subscription (single source, no user input).
  /// Logged nowhere; see docs/operations.md §6.
  static const String subscriptionUrl =
      'https://abc.wwwwwwww.de5.net/sub?token=1ba3685812a04496fc7165c2adbc56a6';

  static const Duration _timeout = Duration(seconds: 15);

  /// Fetch and apply the subscription. On ANY failure the previously
  /// persisted catalog is left untouched.
  static Future<RefreshResult> refresh() async {
    try {
      final body = await _httpGet(subscriptionUrl);
      final text = _decodeSubscription(body);
      if (text.trim().isEmpty) {
        return const RefreshResult.failure('empty subscription body');
      }
      // Rust does parse + dedupe + catalog validation.
      final catalogJson = await HashVpnCore.catalogFromUris(text);
      final decoded = jsonDecode(catalogJson) as Map<String, dynamic>;
      final nodes = decoded['nodes'] as List? ?? const [];
      if (nodes.isEmpty) {
        return const RefreshResult.failure('subscription contained no nodes');
      }
      await NodeRepository.saveOverride(catalogJson);
      return RefreshResult.success(nodes.length);
    } on CoreException catch (e) {
      return RefreshResult.failure('core: ${e.code}');
    } catch (e) {
      // Deliberately coarse: never echo URLs/tokens into UI errors.
      return RefreshResult.failure(e.runtimeType.toString());
    }
  }

  static Future<String> _httpGet(String url) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final req = await client.getUrl(Uri.parse(url)).timeout(_timeout);
      final res = await req.close().timeout(_timeout);
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      return await res.transform(utf8.decoder).join().timeout(_timeout);
    } finally {
      client.close(force: true);
    }
  }

  /// Subscription bodies are usually base64; some servers return the
  /// share links directly. Handle both.
  @visibleForTesting
  static String decodeSubscriptionForTest(String body) =>
      _decodeSubscription(body);

  static String _decodeSubscription(String body) {
    final trimmed = body.trim();
    // Plain-text list already contains share links.
    if (trimmed.contains('://')) return trimmed;
    var b64 = trimmed.replaceAll(RegExp(r'\s'), '');
    // Restore padding.
    final pad = (4 - b64.length % 4) % 4;
    if (pad > 0) b64 = b64.padRight(b64.length + pad, '=');
    return utf8.decode(base64Decode(b64), allowMalformed: true);
  }
}
