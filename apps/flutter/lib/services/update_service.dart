import 'dart:convert';
import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';

/// Update check against the static `version.json` published on GitHub
/// Pages by the build workflow. No backend involved.
class UpdateService {
  UpdateService({List<String>? endpoints})
      : endpoints = endpoints ?? _defaultEndpoints;

  /// Update check probes ALL sources and keeps the NEWEST version —
  /// a stale mirror must never shadow a fresher GitHub release.
  static const _defaultEndpoints = [
    'https://gh-proxy.org/https://github.com/Eternity-Sky/HashVPN'
        '/releases/latest/download/version.json',
    'https://gh-proxy.org/https://eternity-sky.github.io/HashVPN'
        '/version.json',
  ];

  final List<String> endpoints;

  Future<UpdateInfo> check() async {
    final pkg = await PackageInfo.fromPlatform();
    final current = pkg.version;
    UpdateInfo? best;
    Object? lastError;
    for (final endpoint in endpoints) {
      try {
        final info = await _checkOnce(endpoint, current);
        if (best == null ||
            _compareSemver(info.latestVersion, best.latestVersion) > 0) {
          best = info;
        }
      } catch (e) {
        lastError = e;
      }
    }
    return best ?? UpdateInfo.error('$lastError', current);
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
        androidArm64Url: json['android_arm64_url']?.toString(),
        androidArmeabiV7aUrl: json['android_armeabi_v7a_url']?.toString(),
        androidX86_64Url: json['android_x86_64_url']?.toString(),
        windowsSize: (json['windows_size'] as num?)?.toInt(),
        androidSize: (json['android_size'] as num?)?.toInt(),
        androidArm64Size: (json['android_arm64_size'] as num?)?.toInt(),
        androidArmeabiV7aSize:
            (json['android_armeabi_v7a_size'] as num?)?.toInt(),
        androidX86_64Size: (json['android_x86_64_size'] as num?)?.toInt(),
        androidPatches: _parsePatches(json['android_patches']),
        notes: json['notes']?.toString(),
      );
    } finally {
      client.close();
    }
  }

  /// Downloads [url] to [destPath]. When [startAt] > 0 a Range request
  /// resumes at that offset and the file is appended — progress reported
  /// through [onProgress] is absolute (startAt + bytes read), so retries
  /// never make the UI progress bar jump backwards.
  /// Returns the file and total bytes read across all attempts is the
  /// caller's concern; [onProgress] gets (absoluteReceived, totalSize).
  Future<File> download(
    String url,
    String destPath,
    void Function(int received, int? total) onProgress, {
    int startAt = 0,
    int? expectedTotal,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 20);
    try {
      final request = await client.getUrl(Uri.parse(url));
      if (startAt > 0) {
        request.headers.set('Range', 'bytes=$startAt-');
      }
      final response = await request.close();
      final ok = startAt > 0
          ? (response.statusCode == 206 || response.statusCode == 200)
          : (response.statusCode == 200 || response.statusCode == 206);
      if (!ok) {
        throw HttpException('HTTP ${response.statusCode}',
            uri: Uri.parse(url));
      }
      // A 200 reply to a Range request means the server ignored Range —
      // restart from scratch to avoid a corrupt file.
      final resume = startAt > 0 && response.statusCode == 206;
      final base = resume ? startAt : 0;
      final total = response.contentLength > 0
          ? base + response.contentLength
          : expectedTotal;
      final out = File(destPath).openWrite(
          mode: resume ? FileMode.append : FileMode.write);
      var received = base;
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
      // A dropped connection can end the stream early — a truncated APK
      // fails to install with a misleading "no certificates" error.
      if (total != null && received != total) {
        throw HttpException(
            'truncated download: $received/$total bytes',
            uri: Uri.parse(url));
      }
      return File(destPath);
    } finally {
      client.close();
    }
  }

  /// Quick probe: does [url] respond to a 1-byte Range request?
  /// Used to pick a working mirror before starting the real download.
  Future<bool> probe(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..idleTimeout = const Duration(seconds: 8);
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set('Range', 'bytes=0-0');
      final response = await request.close()
          .timeout(const Duration(seconds: 10));
      await response.drain<void>();
      return response.statusCode == 200 || response.statusCode == 206;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  /// Per-ABI bsdiff patch info published by CI when the previous
  /// release's APK is available: key is the ABI ('arm64-v8a',
  /// 'armeabi-v7a', 'x86_64', 'universal'). [AndroidPatch.base] is the
  /// version the patch was generated against — only usable when it
  /// equals the installed version.
  static Map<String, AndroidPatch>? _parsePatches(Object? raw) {
    if (raw is! Map) return null;
    final out = <String, AndroidPatch>{};
    raw.forEach((k, v) {
      if (v is Map) {
        final url = v['url']?.toString();
        final base = v['base']?.toString();
        if (url != null && base != null) {
          out[k.toString()] = AndroidPatch(
            url: url,
            base: base,
            size: (v['size'] as num?)?.toInt(),
          );
        }
      }
    });
    return out.isEmpty ? null : out;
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
    this.androidArm64Url,
    this.androidArmeabiV7aUrl,
    this.androidX86_64Url,
    this.windowsSize,
    this.androidSize,
    this.androidArm64Size,
    this.androidArmeabiV7aSize,
    this.androidX86_64Size,
    this.androidPatches,
    this.notes,
    this.error,
  });

  const UpdateInfo.error(this.error, this.currentVersion)
      : latestVersion = '',
        updateAvailable = false,
        windowsUrl = null,
        androidUrl = null,
        androidArm64Url = null,
        androidArmeabiV7aUrl = null,
        androidX86_64Url = null,
        windowsSize = null,
        androidSize = null,
        androidArm64Size = null,
        androidArmeabiV7aSize = null,
        androidX86_64Size = null,
        androidPatches = null,
        notes = null;

  final String currentVersion;
  final String latestVersion;
  final bool updateAvailable;
  final String? windowsUrl;
  final String? androidUrl;

  /// Per-ABI APK URLs published by the worker — preferred over
  /// [androidUrl] (the universal fallback) because each is ~3x smaller.
  final String? androidArm64Url;
  final String? androidArmeabiV7aUrl;
  final String? androidX86_64Url;

  /// Expected file sizes from version.json — used as the progress
  /// total when the server response lacks Content-Length (Cloudflare
  /// strips it on streamed /dl/* responses).
  final int? windowsSize;
  final int? androidSize;
  final int? androidArm64Size;
  final int? androidArmeabiV7aSize;
  final int? androidX86_64Size;

  /// bsdiff patch candidates keyed by ABI / 'universal' — see
  /// [_parsePatches].
  final Map<String, AndroidPatch>? androidPatches;
  final String? notes;
  final String? error;

  bool get hasError => error != null;
}

/// A bsdiff patch for one Android APK variant.
class AndroidPatch {
  const AndroidPatch({required this.url, required this.base, this.size});

  /// Canonical (release) URL of the .patch file — prepend a mirror
  /// prefix for downloads, same as APK URLs.
  final String url;

  /// Version string of the APK the patch was diffed against.
  final String base;

  /// Expected patch size in bytes (progress total).
  final int? size;
}
