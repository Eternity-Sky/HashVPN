import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// Android update download backed by the system DownloadManager
/// (native channel `hashvpn/download`). The download survives the app
/// being swiped away or killed; a pending record lets a restarted app
/// pick the flow back up. No-op on non-Android platforms.
class BackgroundDownloadService {
  static const _channel = MethodChannel('hashvpn/download');

  /// DownloadManager status constants.
  static const statusPending = 1;
  static const statusRunning = 2;
  static const statusPaused = 4;
  static const statusSuccessful = 8;
  static const statusFailed = 16;

  /// Enqueues [url] as [fileName] in the app's external files dir.
  /// Returns the DownloadManager id.
  static Future<String> enqueue(String url, String fileName) async {
    final id = await _channel.invokeMethod<String>(
        'enqueue', {'url': url, 'fileName': fileName});
    if (id == null) throw StateError('enqueue returned no id');
    return id;
  }

  /// Live status of download [id]. [path] is only set when the
  /// download completed successfully.
  static Future<({int status, int received, int total, String? path})>
      status(String id) async {
    final m = await _channel.invokeMapMethod<String, Object?>(
        'status', {'id': id});
    return (
      status: (m?['status'] as num?)?.toInt() ?? -1,
      received: (m?['received'] as num?)?.toInt() ?? 0,
      total: (m?['total'] as num?)?.toInt() ?? -1,
      path: m?['path'] as String?,
    );
  }

  /// The pending download record persisted natively, if any — used
  /// after a process restart to resume/complete an in-flight update.
  static Future<({String id, String fileName})?> pending() async {
    final raw = await _channel.invokeMethod<String>('pending');
    if (raw == null || raw.isEmpty) return null;
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final id = m['id']?.toString();
      final fileName = m['fileName']?.toString();
      if (id == null || fileName == null) return null;
      return (id: id, fileName: fileName);
    } catch (_) {
      return null;
    }
  }

  /// Absolute path of the installed base APK — the "old" file for
  /// bsdiff patch updates.
  static Future<String?> apkPath() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('apkPath');
    } catch (_) {
      return null;
    }
  }

  static Future<void> clearPending() =>
      _channel.invokeMethod<void>('clearPending');

  static Future<void> cancel(String id) =>
      _channel.invokeMethod<void>('cancel', {'id': id});

  /// Sweeps staged APKs older than 24h (native side).
  static Future<void> cleanup() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('cleanup');
    } catch (_) {}
  }
}
