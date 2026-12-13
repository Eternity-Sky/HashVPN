import 'dart:convert';
import 'dart:io';

/// Talks to the HashVPN license worker (Cloudflare Worker + KV).
///
/// Endpoints:
///   POST /api/redeem  {code, device} -> {ok, license_id, expires_at}
///   POST /api/check   {license_id}   -> {ok, active, expires_at}
class LicenseService {
  // Custom domain bound to the worker — workers.dev is unreachable
  // on some networks. Update after `wrangler deploy` + route setup.
  static const endpoint = 'https://123.s5a.cc.cd';

  static const _timeout = Duration(seconds: 12);

  Future<LicenseResult> _post(String path, Map<String, Object?> body) async {
    final client = HttpClient()
      ..connectionTimeout = _timeout
      ..idleTimeout = _timeout;
    try {
      final req = await client
          .postUrl(Uri.parse('$endpoint$path'))
          .timeout(_timeout);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final res = await req.close().timeout(_timeout);
      final text = await utf8.decodeStream(res).timeout(_timeout);
      if (res.statusCode != 200) {
        // Keep the status code — it distinguishes a blocked domain
        // (timeout -> 'network') from a worker-side failure (5xx).
        throw LicenseException('http_${res.statusCode}');
      }
      final json = jsonDecode(text) as Map<String, dynamic>;
      return LicenseResult.fromJson(json);
    } on LicenseException {
      rethrow;
    } catch (_) {
      throw const LicenseException('network');
    } finally {
      client.close();
    }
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
