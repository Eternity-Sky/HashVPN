import 'dart:io';

import 'package:flutter/services.dart';

/// Installs a downloaded update package.
/// Android: hands the APK to the system package installer via
/// FileProvider (requires REQUEST_INSTALL_PACKAGES + user consent).
/// Windows: extracts the zip with bsdtar and launches hashvpn.exe.
class InstallService {
  static const _method = MethodChannel('hashvpn/vpn');

  static Future<void> installApk(String path) =>
      _method.invokeMethod<void>('installApk', {'path': path});

  /// Extracts [zipPath] into a fresh temp dir and starts hashvpn.exe.
  /// Returns the directory the new version was launched from.
  static Future<Directory> installWindowsZip(String zipPath) async {
    final dir = await Directory.systemTemp.createTemp('hashvpn-update');
    final result = await Process.run('tar', ['-xf', zipPath, '-C', dir.path]);
    if (result.exitCode != 0) {
      throw Exception('解压失败：${result.stderr}');
    }
    final exe = File('${dir.path}${Platform.pathSeparator}hashvpn.exe');
    if (!exe.existsSync()) {
      throw Exception('安装包内未找到 hashvpn.exe');
    }
    await Process.start(exe.path, const [],
        mode: ProcessStartMode.detached);
    return dir;
  }
}
