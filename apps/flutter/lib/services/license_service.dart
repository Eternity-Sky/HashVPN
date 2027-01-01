import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'app_log.dart';

/// Talks to the HashVPN license worker (Cloudflare Worker + KV).
///
/// Endpoints:
///   GET  /api/health  -> {ok, ts}
///   POST /api/redeem  {code, device} -> {ok, license_id, expires_at}
///   POST /api/check   {license_id}   -> {ok, active, expires_at}
///
/// Every failure is classified into a stable [LicenseException] code
/// (dns_failed / connection_timeout / tls_handshake_failed / ...)
/// instead of a blanket 'network', and each request phase is logged so
/// diagnostics show WHERE it broke. No activation codes, device ids or
/// license ids are written to the log.
class LicenseService {
  // Custom domain bound to the worker — workers.dev is unreachable
  // on some networks. Update after `wrangler deploy` + route setup.
  static const endpoint = 'https://123.s5a.cc.cd';

  static const _timeout = Duration(seconds: 12);

  Future<LicenseResult> _post(String path, Map<String, Object?> body) async {
    final client = HttpClient()
      ..connectionTimeout = _timeout
      ..idleTimeout = _timeout;
    var stage = 'connect';
    AppLog.i('lic', 'request_start endpoint=$path');
    try {
      final req = await client
          .postUrl(Uri.parse('$endpoint$path'))
          .timeout(_timeout);
      stage = 'send';
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final res = await req.close().timeout(_timeout);
      stage = 'response';
      AppLog.i('lic',
          'response_received endpoint=$path status=${res.statusCode}');
      final text = await utf8.decodeStream(res).timeout(_timeout);
      stage = 'parse';
      if (res.statusCode != 200) {
        // Keep the status code — it distinguishes a blocked domain
        // from a worker-side failure (5xx).
        throw LicenseException('http_${res.statusCode}');
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw const LicenseException('invalid_response');
      }
      return LicenseResult.fromJson(decoded);
    } on LicenseException {
      rethrow;
    } catch (e) {
      final code = _classify(e);
      AppLog.w('lic',
          'request_failed endpoint=$path stage=$stage type=$code');
      throw LicenseException(code);
    } finally {
      client.close();
    }
  }

  /// Liveness probe: GET /api/health with a 5s connect timeout and a
  /// 10s overall budget. Returns null when the server answers
  /// `{ok: true}`; otherwise a classified error code.
  Future<String?> healthError() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..idleTimeout = const Duration(seconds: 10);
    var stage = 'connect';
    AppLog.i('lic', 'health_start');
    try {
      final req = await client
          .getUrl(Uri.parse('$endpoint/api/health'))
          .timeout(const Duration(seconds: 10));
      stage = 'response';
      final res = await req.close()
          .timeout(const Duration(seconds: 10));
      final text = await utf8.decodeStream(res)
          .timeout(const Duration(seconds: 10));
      stage = 'parse';
      if (res.statusCode != 200) {
        AppLog.w('lic', 'health failed: http_${res.statusCode}');
        return 'http_${res.statusCode}';
      }
      final decoded = jsonDecode(text);
      if (decoded is Map && decoded['ok'] == true) {
        AppLog.i('lic', 'health ok');
        return null;
      }
      AppLog.w('lic', 'health failed: invalid_response');
      return 'invalid_response';
    } catch (e) {
      final code = _classify(e);
      AppLog.w('lic', 'health failed: stage=$stage type=$code');
      return code;
    } finally {
      client.close();
    }
  }

  /// Maps any thrown error to a stable classification code.
  static String _classify(Object e) {
    if (e is TimeoutException) return 'request_timeout';
    if (e is HandshakeException) return 'tls_handshake_failed';
    if (e is SocketException) return _classifySocket(e);
    if (e is HttpException) return _classifyHttp(e);
    if (e is FormatException) return 'json_decode_failed';
    return 'unknown_error';
  }

  static String _classifySocket(SocketException e) {
    final msg = e.message.toLowerCase();
    final code = e.osError?.errorCode ?? 0;
    // TLS failures sometimes surface as SocketException instead of
    // HandshakeException ("Connection terminated during handshake").
    if (msg.contains('handshake') ||
        msg.contains('certificate') ||
        msg.contains('ssl') ||
        msg.contains('tls')) {
      return 'tls_handshake_failed';
    }
    if (msg.contains('host lookup') ||
        msg.contains('name or service') ||
        msg.contains('no address') ||
        msg.contains('dns')) {
      return 'dns_failed';
    }
    if (msg.contains('timed out') || msg.contains('timeout') ||
        code == 110 || code == 10060) {
      return 'connection_timeout';
    }
    if (msg.contains('refused') || code == 111 || code == 10061) {
      return 'connection_refused';
    }
    return 'socket_error';
  }

  static String _classifyHttp(HttpException e) {
    final msg = e.message.toLowerCase();
    if (msg.contains('closed') ||
        msg.contains('reset') ||
        msg.contains('timed out') ||
        msg.contains('timeout')) {
      return 'socket_error';
    }
    return 'http_error';
  }

  /// Redeem a code. Idempotent: re-redeeming returns the same license.
  Future<LicenseResult> redeem(String code, {String device = ''}) =>
      _post('/api/redeem', {'code': code, 'device': device});

  /// Revalidate a license. [active] is the server's verdict.
  Future<LicenseResult> check(String licenseId) =>
      _post('/api/check', {'license_id': licenseId});
}

class LicenseResult {
  const LicenseResult({
    required this.ok,
    this.error,
    this.licenseId,
    this.expiresAt,
    this.active,
    this.revoked,
  });

  final bool ok;
  final String? error;
  final String? licenseId;

  /// ms since epoch; null = unlimited.
  final int? expiresAt;
  final bool? active;
  final bool? revoked;

  factory LicenseResult.fromJson(Map<String, dynamic> j) => LicenseResult(
        ok: j['ok'] == true,
        error: j['error']?.toString(),
        licenseId: j['license_id']?.toString(),
        expiresAt: (j['expires_at'] as num?)?.toInt(),
        active: j['active'] as bool?,
        revoked: j['revoked'] as bool?,
      );
}

class LicenseException implements Exception {
  const LicenseException(this.code);
  final String code;
  @override
  String toString() => 'LicenseException($code)';
}
