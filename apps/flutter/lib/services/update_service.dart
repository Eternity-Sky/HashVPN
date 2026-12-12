import 'dart:convert';
import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';

/// Update check against the static `version.json` published on GitHub
/// Pages by the build workflow. No backend involved.
class UpdateService {
  UpdateService({List<String>? endpoints})
      : endpoints = endpoints ?? _defaultEndpoints;

  /// GitHub Pages is fastest where reachable, but github.io DNS is
  /// polluted in some regions — fall back to the release asset behind
  /// gh-proxy, then github.com directly.
  static const _defaultEndpoints = [
    'https://eternity-sky.github.io/HashVPN/version.json',
    'https://gh-proxy.com/https://github.com/Eternity-Sky/HashVPN'
        '/releases/latest/download/version.json',
    'https://github.com/Eternity-Sky/HashVPN/releases/latest/download'
        '/version.json',
  ];

  final List<String> endpoints;

  Future<UpdateInfo> check() async {
    final pkg = await PackageInfo.fromPlatform();
    final current = pkg.version;
    Object? lastError;
    for (final endpoint in endpoints) {
      try {
        return await _checkOnce(endpoint, current);
      } catch (e) {
        lastError = e;
      }
    }
    return UpdateInfo.error('$lastError', current);
  }

  Future<UpdateInfo> _checkOnce(String endpoint, String current) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client.getUrl(Uri.parse(endpoint));
      final response = await request.close().timeout(
            const Duration(seconds: 15),
            onTimeout: () => throw const SocketException('timeout'),
          );
      final body = await utf8.decodeStream(response);
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}', uri: Uri.parse(endpoint));
      }
      final json = jsonDecode(body) as Map<String, dynamic>;
      final latest = json['version']?.toString() ?? '';
      return UpdateInfo(
        currentVersion: current,
        latestVersion: latest,
        updateAvailable: _compareSemver(latest, current) > 0,
        windowsUrl: json['windows_url']?.toString(),
        androidUrl: json['android_url']?.toString(),
        notes: json['notes']?.toString(),
      );
    } finally {
      client.close();
    }
  }

  /// Downloads [url] to [destPath], reporting progress via [onProgress]
  /// (received bytes, total bytes or null when unknown).
  Future<File> download(
    String url,
    String destPath,
    void Function(int received, int? total) onProgress,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw HttpException('HTTP ${response.statusCode}',
            uri: Uri.parse(url));
      }
      final total =
          response.contentLength > 0 ? response.contentLength : null;
      final out = File(destPath).openWrite();
      var received = 0;
      try {
        await for (final chunk in response) {
          out.add(chunk);
          received += chunk.length;
          onProgress(received, total);
        }
        await out.flush();
      } finally {
        await out.close();
      }
      return File(destPath);
    } finally {
      client.close();
    }
  }

  /// Returns >0 if [a] is a newer semver than [b].
  static int _compareSemver(String a, String b) {
    List<int> parse(String v) => v
        .split('.')
        .map((p) => int.tryParse(p.replaceAll(RegExp(r'\D'), '')) ?? 0)
        .toList();
    final pa = parse(a), pb = parse(b);
    for (var i = 0; i < 3; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x - y;
    }
    return 0;
  }
}

class UpdateInfo {
  const UpdateInfo({
    required this.currentVersion,
    required this.latestVersion,
    required this.updateAvailable,
    this.windowsUrl,
    this.androidUrl,
    this.notes,
    this.error,
  });

  const UpdateInfo.error(this.error, this.currentVersion)
      : latestVersion = '',
        updateAvailable = false,
        windowsUrl = null,
        androidUrl = null,
        notes = null;

  final String currentVersion;
  final String latestVersion;
  final bool updateAvailable;
  final String? windowsUrl;
  final String? androidUrl;
  final String? notes;
  final String? error;

  bool get hasError => error != null;
}
