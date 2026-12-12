import 'dart:convert';
import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';

/// Update check against the static `version.json` published on GitHub
/// Pages by the build workflow. No backend involved.
class UpdateService {
  UpdateService({this.endpoint = _defaultEndpoint});

  static const _defaultEndpoint =
      'https://eternity-sky.github.io/HashVPN/version.json';

  final String endpoint;

  Future<UpdateInfo> check() async {
    final pkg = await PackageInfo.fromPlatform();
    final current = pkg.version;
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10);
      final request = await client.getUrl(Uri.parse(endpoint));
      final response = await request.close().timeout(
            const Duration(seconds: 15),
            onTimeout: () => throw const SocketException('timeout'),
          );
      final body = await utf8.decodeStream(response);
      client.close();
      if (response.statusCode != 200) {
        return UpdateInfo.error('HTTP ${response.statusCode}', current);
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
    } catch (e) {
      return UpdateInfo.error(e.toString(), current);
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
