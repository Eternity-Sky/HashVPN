import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'background_download_service.dart';

/// Installs a downloaded update package.
/// Android: hands the APK to the system package installer via
/// FileProvider (requires REQUEST_INSTALL_PACKAGES + user consent).
/// Windows: in-place update — extracts the zip over the app's own
/// directory, relaunches and exits.
class InstallService {
  static const _method = MethodChannel('hashvpn/vpn');

  static Future<void> installApk(String path) =>
      _method.invokeMethod<void>('installApk', {'path': path});

  /// In-place update for Windows. Windows locks running images (the
  /// exe and every loaded DLL) against overwrite AND delete, but
  /// allows RENAME — so every top-level file is first moved aside as
  /// `*.old`, the new payload extracts cleanly next to it, the fresh
  /// exe is launched detached and this process exits. The next launch
  /// removes the `.old` leftovers via [cleanupUpdateLeftovers].
  /// Never returns on success.
  static Future<void> installWindowsZip(String zipPath) async {
    final exePath = Platform.resolvedExecutable;
    final dir = File(exePath).parent;
    for (final f in dir.listSync().whereType<File>()) {
      try {
        await f.rename('${f.path}.old');
      } catch (_) {}
    }
    final result =
        await Process.run('tar', ['-xf', zipPath, '-C', dir.path]);
    if (result.exitCode != 0) {
      throw Exception('解压失败：${result.stderr}');
    }
    unawaited(Process.start(exePath, const [],
        mode: ProcessStartMode.detached));
    exit(0);
  }

  /// Deletes update leftovers: `*.old` files from [installWindowsZip],
  /// staged `hashvpn-update*` temp dirs from in-app downloads, and
  /// (Android) staged APKs in the DownloadManager dir older than 24h.
  /// Safe to call on every startup. No-op where unsupported.
  static Future<void> cleanupUpdateLeftovers() async {
    // Stale staged downloads in the system temp dir (legacy in-app
    // downloader path).
    try {
      final tmp = Directory.systemTemp;
      await for (final e in tmp.list()) {
        if (e is Directory &&
            e.path.split(Platform.pathSeparator).last
                .startsWith('hashvpn-update')) {
          try {
            await e.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
    // Native-side sweep of DownloadManager-staged APKs (Android).
    await BackgroundDownloadService.cleanup();
    if (!Platform.isWindows) return;
    try {
      final dir = File(Platform.resolvedExecutable).parent;
      await for (final f in dir.list()) {
        if (f is File && f.path.endsWith('.old')) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }
}
