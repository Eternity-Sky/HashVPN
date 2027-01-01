import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';

import 'app_log.dart';
import 'background_download_service.dart';
import 'bspatch.dart';
import 'install_service.dart';
import 'update_service.dart';

/// Android build choice: APK URL plus the matching bsdiff patch
/// (when CI published one for the installed version's ABI).
typedef _AndroidBuild = ({
  String url,
  AndroidPatch? patch,
  int? apkSize,
});

/// Reusable update flow: check → dialog → download (bsdiff patch when
/// available, else full package) → platform installer.
///
/// Usable from any page (About, Activation, …) via [run]; busy state is
/// exposed through [checking]/[downloading] so callers can render
/// spinners without owning the logic.
class UpdateFlow {
  /// True while a version check request is in flight.
  final checking = ValueNotifier<bool>(false);

  /// True while a download/install pipeline is running.
  final downloading = ValueNotifier<bool>(false);

  /// Download mirrors for github.com release assets — first reachable
  /// wins. Our Worker /dl/* is intentionally NOT used: its KV write
  /// quota can't keep the files fresh, and a stale APK labeled as the
  /// new version is worse than a slow mirror.
  static const _mirrors = [
    'https://gh-proxy.org/',
    'https://ghfast.top/',
    'https://ghproxy.net/',
    '',
  ];

  /// Entry point: check for updates, show the result dialog, and on
  /// confirm run the download+install pipeline.
  Future<void> run(BuildContext context) async {
    if (checking.value || downloading.value) return;
    final messenger = ScaffoldMessenger.of(context);
    checking.value = true;
    messenger.showSnackBar(const SnackBar(content: Text('正在检查更新…')));
    final info = await UpdateService().check();
    AppLog.i('update', 'check -> available=${info.updateAvailable} '
        'latest=${info.latestVersion} error=${info.error}');
    if (!context.mounted) {
      checking.value = false;
      return;
    }
    checking.value = false;
    messenger.hideCurrentSnackBar();

    if (info.hasError) {
      messenger.showSnackBar(
          SnackBar(content: Text('检查更新失败：${info.error}')));
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(info.updateAvailable ? '发现新版本' : '已是最新版本'),
        content: Text(info.updateAvailable
            ? '当前版本：${info.currentVersion}\n'
                '最新版本：${info.latestVersion}\n\n'
                '更新日志：\n${info.notes ?? '无'}'
            : '当前版本：${info.currentVersion}\n'
                '最新版本：${info.latestVersion}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
          if (info.updateAvailable)
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                _downloadAndInstall(context, info);
              },
              child: const Text('立即更新'),
            ),
        ],
      ),
    );
  }

  /// Expected byte size for [canonical], from version.json — keeps
  /// the progress bar determinate when the CDN strips Content-Length.
  static int? _expectedSize(String canonical, UpdateInfo info) {
    final seg = Uri.tryParse(canonical)?.pathSegments.lastOrNull ?? '';
    return switch (seg) {
      'hashvpn-windows-x64.zip' => info.windowsSize,
      'hashvpn-android.apk' => info.androidSize,
      'hashvpn-android-arm64-v8a.apk' => info.androidArm64Size,
      'hashvpn-android-armeabi-v7a.apk' => info.androidArmeabiV7aSize,
      'hashvpn-android-x86_64.apk' => info.androidX86_64Size,
      _ => null,
    };
  }

  List<String> _downloadCandidates(String canonical) {
    return [
      for (final m in _mirrors)
        m.isEmpty ? canonical : '$m$canonical',
    ];
  }

  /// Picks the APK matching the device ABI — per-ABI builds are ~65MB
  /// vs ~200MB universal. Falls back to androidUrl when the server
  /// doesn't provide per-ABI links.
  static Future<_AndroidBuild> _pickAndroidBuild(UpdateInfo info) async {
    try {
      final android = await DeviceInfoPlugin().androidInfo;
      final abi = android.supportedAbis.firstOrNull;
      final (url, size) = switch (abi) {
        'arm64-v8a' => (info.androidArm64Url, info.androidArm64Size),
        'armeabi-v7a' =>
          (info.androidArmeabiV7aUrl, info.androidArmeabiV7aSize),
        'x86_64' => (info.androidX86_64Url, info.androidX86_64Size),
        _ => (info.androidUrl, info.androidSize),
      };
      // Patch lookup: exact ABI key first, then 'universal' (the
      // universal APK's patch applies to any install).
      final patches = info.androidPatches;
      final patch = abi != null
          ? (patches?[abi] ?? patches?['universal'])
          : patches?['universal'];
      return (url: url ?? info.androidUrl ?? '', patch: patch, apkSize: size);
    } catch (_) {
      return (
        url: info.androidUrl ?? '',
        patch: null,
        apkSize: info.androidSize
      );
    }
  }

  /// Downloads the update package inside the app (mirror fallback),
  /// then hands it to the platform installer — no browser involved.
  Future<void> _downloadAndInstall(
      BuildContext context, UpdateInfo info) async {
    final messenger = ScaffoldMessenger.of(context);
    final androidBuild =
        Platform.isAndroid ? await _pickAndroidBuild(info) : null;
    final canonical = Platform.isAndroid
        ? ((androidBuild?.url.isNotEmpty == true
                ? androidBuild!.url
                : null) ??
            info.androidUrl ??
            info.windowsUrl)
        : (info.windowsUrl ?? info.androidUrl);
    if (!context.mounted) return;
    if (canonical == null || canonical.isEmpty) {
      messenger.showSnackBar(
          const SnackBar(content: Text('服务器未提供下载地址')));
      return;
    }
    AppLog.i('update', 'download start: $canonical');
    downloading.value = true;

    // The download future is created ONCE here — never inside a
    // dialog builder. (Previously it was kicked off via
    // addPostFrameCallback inside StatefulBuilder.builder, so every
    // progress tick spawned ANOTHER download → jittering bar, disk
    // thrash, eventual process kill/black screen.)
    final progress = ValueNotifier<(int, int?)>((0, null));
    BuildContext? dialogCtx;
    var dialogClosed = false;
    final task = _runUpdateDownload(context, info, canonical, progress,
        androidBuild: androidBuild);
    unawaited(task.whenComplete(() {
      final c = dialogCtx;
      if (!dialogClosed && c != null && c.mounted) {
        dialogClosed = true;
        Navigator.of(c).pop();
      }
    }));

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        dialogCtx = ctx;
        return AlertDialog(
          title: const Text('正在下载更新'),
          content: ValueListenableBuilder<(int, int?)>(
            valueListenable: progress,
            builder: (_, p, __) {
              final received = p.$1;
              final total = p.$2;
              String mb(num b) =>
                  (b / 1048576).toStringAsFixed(1);
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  LinearProgressIndicator(
                    value: total != null && total > 0
                        ? received / total
                        : null,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    total != null
                        ? '${mb(received)} / ${mb(total)} MB'
                        : '${mb(received)} MB',
                    style: Theme.of(ctx).textTheme.bodySmall,
                  ),
                  if (Platform.isAndroid)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text('后台下载中，通知栏可查看进度；\n安装时需允许"安装未知应用"',
                          style: Theme.of(ctx)
                              .textTheme
                              .labelSmall
                              ?.copyWith(
                                  color: Theme.of(ctx)
                                      .colorScheme
                                      .onSurfaceVariant)),
                    ),
                ],
              );
            },
          ),
          actions: const [
            TextButton(
              onPressed: null,
              child: Text('下载中，请稍候'),
            ),
          ],
        );
      },
    ).whenComplete(() => dialogClosed = true);
    await task;
    downloading.value = false;
  }

  /// The actual download+install pipeline. Runs exactly once; reports
  /// throttled progress through [progress]. All errors are logged and
  /// surfaced as a snackbar — never rethrown past this point.
  Future<void> _runUpdateDownload(
    BuildContext context,
    UpdateInfo info,
    String canonical,
    ValueNotifier<(int, int?)> progress, {
    _AndroidBuild? androidBuild,
  }) async {
    if (Platform.isAndroid) {
      // System DownloadManager: survives process death, shows its own
      // notification, resumes on its own.
      await _downloadAndroidUpdate(context, info, canonical, progress,
          androidBuild);
      return;
    }
    ScaffoldMessengerState? messenger;
    try {
      messenger = ScaffoldMessenger.of(context);
      final dir = await Directory.systemTemp.createTemp('hashvpn-update');
      final isApk = Platform.isAndroid;
      final dest = '${dir.path}${Platform.pathSeparator}hashvpn'
          '${isApk ? '.apk' : '.zip'}';
      final svc = UpdateService();
      final candidates = _downloadCandidates(canonical);
      File? file;
      Object? lastError;
      var received = 0;
      // Throttle UI progress to ~10fps — per-chunk callbacks can fire
      // thousands of times per second on fast links.
      var lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
      void onProgress(int r, int? t) {
        received = r;
        final now = DateTime.now();
        if (now.difference(lastNotify) < const Duration(milliseconds: 100)) {
          return;
        }
        lastNotify = now;
        progress.value = (r, t);
      }

      // Probe mirrors in parallel — dead ones go last so we don't
      // burn resume attempts on them. (The old jitter bug was
      // duplicate downloads, not mirror order.)
      final probeResults =
          await Future.wait(candidates.map((u) => svc.probe(u)));
      final ordered = [
        for (var i = 0; i < candidates.length; i++)
          if (probeResults[i]) candidates[i],
        for (var i = 0; i < candidates.length; i++)
          if (!probeResults[i]) candidates[i],
      ];

      // Up to 3 resume attempts per mirror — Range continues from the
      // breakpoint so progress never rewinds on the same source.
      outer:
      for (final url in ordered) {
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            file = await svc.download(url, dest, onProgress,
                startAt: received,
                expectedTotal: _expectedSize(canonical, info));
            break outer;
          } catch (e) {
            lastError = e;
            AppLog.w('update', 'download attempt failed: $e');
            // keep `received` — retry resumes via Range
          }
        }
      }
      if (file == null) throw lastError ?? 'download failed';
      progress.value = (received, _expectedSize(canonical, info));
      AppLog.i('update', 'download done: ${file.lengthSync()} bytes');
      if (Platform.isAndroid) {
        await InstallService.installApk(file.path);
        messenger.showSnackBar(const SnackBar(
            content: Text('正在调起安装器，请在系统弹窗中确认')));
      } else {
        // In-place update: extracts over this directory, relaunches
        // and exits — never returns on success.
        await InstallService.installWindowsZip(file.path);
      }
    } catch (e) {
      AppLog.e('update', e);
      messenger?.showSnackBar(SnackBar(content: Text('更新失败：$e')));
    } finally {
      downloading.value = false;
    }
  }

  /// Android path: hand the download to the system DownloadManager and
  /// poll its status for UI progress. The download continues in the
  /// background (notification shown by the system) even if the app is
  /// swiped away; a restarted app picks it up via the pending record.
  Future<void> _downloadAndroidUpdate(
    BuildContext context,
    UpdateInfo info,
    String canonical,
    ValueNotifier<(int, int?)> progress,
    _AndroidBuild? androidBuild,
  ) async {
    ScaffoldMessengerState? messenger;
    try {
      messenger = ScaffoldMessenger.of(context);

      // Delta update: when CI published a bsdiff patch whose base
      // version matches the installed APK, download the small patch
      // and reconstruct the new APK locally — saves most of the
      // ~65MB download. Any failure falls back to the full APK.
      final patch = androidBuild?.patch;
      if (patch != null && patch.base == info.currentVersion) {
        final done = await _tryPatchUpdate(
            context, info, canonical, patch, progress, messenger);
        if (done) return;
        AppLog.w('update', 'patch update failed — falling back to full APK');
      }

      final svc = UpdateService();
      final candidates = _downloadCandidates(canonical);
      // Probe mirrors in parallel and enqueue on the first reachable
      // one — same ordering policy as the Dart downloader.
      final probeResults =
          await Future.wait(candidates.map((u) => svc.probe(u)));
      var url = candidates.first;
      for (var i = 0; i < candidates.length; i++) {
        if (probeResults[i]) {
          url = candidates[i];
          break;
        }
      }
      final safeVersion =
          info.latestVersion.replaceAll(RegExp(r'[^\w.-]'), '-');
      final fileName = 'hashvpn-update-$safeVersion.apk';
      AppLog.i('update', 'bg download enqueue: $url -> $fileName');
      final id = await BackgroundDownloadService.enqueue(url, fileName);

      // Poll until terminal state. DownloadManager reports progress
      // even while our process is backgrounded; when the app is
      // killed this loop dies but the download itself continues.
      var unknownCount = 0;
      while (true) {
        if (!context.mounted) {
          // Page gone — keep the pending record so the next launch
          // resumes the flow. The download itself continues anyway.
          return;
        }
        final s = await BackgroundDownloadService.status(id);
        if (s.status == BackgroundDownloadService.statusSuccessful) {
          final path = s.path;
          if (path == null || !File(path).existsSync()) {
            throw StateError('download completed but file missing');
          }
          progress.value = (s.received, s.total > 0 ? s.total : null);
          await BackgroundDownloadService.clearPending();
          await InstallService.installApk(path);
          messenger.showSnackBar(const SnackBar(
              content: Text('正在调起安装器，请在系统弹窗中确认')));
          return;
        }
        if (s.status == BackgroundDownloadService.statusFailed ||
            s.status == -1) {
          unknownCount++;
          if (s.status == -1 && unknownCount < 10) continue;
          await BackgroundDownloadService.clearPending();
          throw StateError('download failed (status ${s.status})');
        }
        unknownCount = 0;
        progress.value = (s.received, s.total > 0 ? s.total : null);
        await Future<void>.delayed(const Duration(milliseconds: 800));
      }
    } catch (e) {
      AppLog.e('update', e);
      try {
        await BackgroundDownloadService.clearPending();
      } catch (_) {}
      messenger?.showSnackBar(SnackBar(content: Text('更新失败：$e')));
    } finally {
      downloading.value = false;
    }
  }

  /// Delta-update path: download the bsdiff patch for the installed
  /// version, reconstruct the new APK against the on-device base APK,
  /// sanity-check it, then hand to the installer. Returns false on any
  /// failure so the caller can fall back to the full download.
  Future<bool> _tryPatchUpdate(
    BuildContext context,
    UpdateInfo info,
    String canonical,
    AndroidPatch patch,
    ValueNotifier<(int, int?)> progress,
    ScaffoldMessengerState? messenger,
  ) async {
    Directory? dir;
    try {
      final oldPath = await BackgroundDownloadService.apkPath();
      if (oldPath == null) return false;
      final oldFile = File(oldPath);
      if (!await oldFile.exists() || await oldFile.length() < 1024) {
        return false;
      }

      // Same mirror-probe policy as the full download.
      final svc = UpdateService();
      final candidates = _downloadCandidates(patch.url);
      final probeResults =
          await Future.wait(candidates.map((u) => svc.probe(u)));
      var patchUrl = candidates.first;
      for (var i = 0; i < candidates.length; i++) {
        if (probeResults[i]) {
          patchUrl = candidates[i];
          break;
        }
      }

      dir = await Directory.systemTemp.createTemp('hashvpn-patch');
      final patchPath = '${dir.path}${Platform.pathSeparator}update.patch';
      AppLog.i('update', 'patch download: $patchUrl');
      var lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
      await svc.download(patchUrl, patchPath, (received, total) {
        final now = DateTime.now();
        if (now.difference(lastNotify) >
            const Duration(milliseconds: 100)) {
          lastNotify = now;
          progress.value = (received, total);
        }
      }, expectedTotal: patch.size);

      final outPath =
          '${dir.path}${Platform.pathSeparator}hashvpn-patched.apk';
      // bspatch is CPU-bound over ~65MB — keep it off the UI isolate.
      await Isolate.run(() => Bspatch.apply(oldPath, patchPath, outPath));

      final out = File(outPath);
      if (!await out.exists()) return false;
      // Sanity: size must match the published APK size (when known)
      // and the result must be a valid zip, otherwise the base APK
      // didn't match the patch — fall back to a full download.
      final expected = _expectedSize(canonical, info);
      if (expected != null && await out.length() != expected) {
        AppLog.w('update',
            'patch output size ${await out.length()} != $expected');
        return false;
      }
      if (!await _looksLikeZip(out)) {
        AppLog.w('update', 'patch output is not a valid zip/apk');
        return false;
      }

      AppLog.i('update', 'patch applied: ${await out.length()} bytes');
      await BackgroundDownloadService.clearPending();
      await InstallService.installApk(outPath);
      messenger?.showSnackBar(const SnackBar(
          content: Text('正在调起安装器，请在系统弹窗中确认')));
      return true;
    } catch (e) {
      AppLog.w('update', 'patch update error: $e');
      return false;
    } finally {
      try {
        await dir?.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Cheap APK validity probe: a real zip has an EOCD record
  /// (signature 0x06054b50) within the last 64KiB.
  static Future<bool> _looksLikeZip(File f) async {
    try {
      final len = await f.length();
      if (len < 22) return false;
      final raf = await f.open();
      try {
        final tailSize = len < 65557 ? len : 65557;
        await raf.setPosition(len - tailSize);
        final tail = await raf.read(tailSize);
        for (var i = tail.length - 22; i >= 0; i--) {
          if (tail[i] == 0x50 &&
              tail[i + 1] == 0x4b &&
              tail[i + 2] == 0x05 &&
              tail[i + 3] == 0x06) {
            return true;
          }
        }
        return false;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }
}
