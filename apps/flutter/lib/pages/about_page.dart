import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/hashvpn_core.dart';
import '../pages/developer_page.dart';
import '../services/app_log.dart';
import '../services/install_service.dart';
import '../services/log_export.dart';
import '../services/update_service.dart';

/// About page: brand, version, and the maintenance actions
/// (update check, log export, notes, developer info).
class AboutPage extends StatefulWidget {
  const AboutPage({super.key});

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  Future<PackageInfo>? _pkgInfo;
  Future<String>? _coreInfo;

  @override
  void initState() {
    super.initState();
    _pkgInfo = PackageInfo.fromPlatform();
    _coreInfo = _loadCoreInfo();
  }

  Future<String> _loadCoreInfo() async {
    try {
      final abi = await HashVpnCore.abiVersion();
      final ver = await HashVpnCore.coreVersion();
      // Android runs sing-box in-process via libbox — there is no
      // sing-box binary to probe.
      if (Platform.isAndroid) {
        return '核心 $ver (ABI $abi)\nsing-box libbox 内置内核';
      }
      final sb = await HashVpnCore.singboxInfo();
      final sbVer = sb['found'] == true
          ? sb['version'].toString().split('\n').first
          : 'sing-box 未找到';
      return '核心 $ver (ABI $abi)\nsing-box $sbVer';
    } catch (e) {
      return '核心不可用：${e is CoreException ? e.code : e}';
    }
  }

  bool _checkingUpdate = false;
  bool _downloading = false;

  // Easter egg: tapping the version number repeatedly unlocks the
  // developer entry with an animation.
  static const _unlockTaps = 5;
  static const _unlockWindow = Duration(seconds: 2);
  int _versionTaps = 0;
  DateTime _lastVersionTap = DateTime.fromMillisecondsSinceEpoch(0);
  bool _devUnlocked = false;

  void _onVersionTap() {
    if (_devUnlocked) return;
    final now = DateTime.now();
    if (now.difference(_lastVersionTap) > _unlockWindow) {
      _versionTaps = 0;
    }
    _lastVersionTap = now;
    _versionTaps++;
    if (_versionTaps >= _unlockTaps) {
      _devUnlocked = true;
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已解锁开发者入口')));
    }
    setState(() {});
  }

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

  Future<void> _checkForUpdates() async {
    if (_checkingUpdate || _downloading) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _checkingUpdate = true);
    messenger.showSnackBar(
        const SnackBar(content: Text('正在检查更新…')));
    final info = await UpdateService().check();
    AppLog.i('update', 'check -> available=${info.updateAvailable} '
        'latest=${info.latestVersion} error=${info.error}');
    if (!mounted) return;
    setState(() => _checkingUpdate = false);
    messenger.hideCurrentSnackBar();

    if (info.hasError) {
      messenger.showSnackBar(
          SnackBar(content: Text('检查更新失败：${info.error}')));
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(info.updateAvailable
            ? '发现新版本'
            : '已是最新版本'),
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
                _downloadAndInstall(info);
              },
              child: const Text('立即更新'),
            ),
        ],
      ),
    );
  }

  /// Bundles the in-app log buffer + the native sing-box engine log
  /// into one file and opens the system share sheet.
  Future<void> _exportLogs() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await exportDiagnosticsLog();
    } catch (e) {
      AppLog.e('export', e);
      messenger.showSnackBar(SnackBar(content: Text('导出失败：$e')));
    }
  }

  /// Picks the APK matching the device ABI — per-ABI builds are ~65MB
  /// vs ~200MB universal. Falls back to androidUrl when the server
  /// doesn't provide per-ABI links.
  static Future<String?> _pickAndroidUrl(UpdateInfo info) async {
    try {
      final android = await DeviceInfoPlugin().androidInfo;
      final perAbi = switch (android.supportedAbis.firstOrNull) {
        'arm64-v8a' => info.androidArm64Url,
        'armeabi-v7a' => info.androidArmeabiV7aUrl,
        'x86_64' => info.androidX86_64Url,
        _ => null,
      };
      return perAbi ?? info.androidUrl;
    } catch (_) {
      return info.androidUrl;
    }
  }

  /// Downloads the update package inside the app (mirror fallback),
  /// then hands it to the platform installer — no browser involved.
  Future<void> _downloadAndInstall(UpdateInfo info) async {
    final messenger = ScaffoldMessenger.of(context);
    final canonical = Platform.isAndroid
        ? (await _pickAndroidUrl(info) ?? info.windowsUrl)
        : (info.windowsUrl ?? info.androidUrl);
    if (!mounted) return;
    if (canonical == null) {
      messenger.showSnackBar(
          const SnackBar(content: Text('服务器未提供下载地址')));
      return;
    }
    AppLog.i('update', 'download start: $canonical');
    setState(() => _downloading = true);

    // The download future is created ONCE here — never inside a
    // dialog builder. (Previously it was kicked off via
    // addPostFrameCallback inside StatefulBuilder.builder, so every
    // progress tick spawned ANOTHER download → jittering bar, disk
    // thrash, eventual process kill/black screen.)
    final progress = ValueNotifier<(int received, int? total)>((0, null));
    BuildContext? dialogCtx;
    var dialogClosed = false;
    final task = _runUpdateDownload(info, canonical, progress);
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
                      child: Text('安装时需允许"安装未知应用"',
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
  }

  /// The actual download+install pipeline. Runs exactly once; reports
  /// throttled progress through [progress]. All errors are logged and
  /// surfaced as a snackbar — never rethrown past this point.
  Future<void> _runUpdateDownload(
    UpdateInfo info,
    String canonical,
    ValueNotifier<(int, int?)> progress,
  ) async {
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
      if (mounted) setState(() => _downloading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('关于')),
      body: ListView(
        children: [
          const SizedBox(height: 24),
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(20),
              child: Image.asset(
                'assets/logo.png',
                width: 88,
                height: 88,
                errorBuilder: (_, __, ___) => Icon(
                  Icons.shield_outlined,
                  size: 88,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Center(
            child: Text('HashVPN',
                style: theme.textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700)),
          ),
          Center(
            child: FutureBuilder<PackageInfo>(
              future: _pkgInfo,
              builder: (_, snap) {
                final pkg = snap.data;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _onVersionTap, // easter egg: unlock developer entry
                  child: Text(
                    pkg == null
                        ? '版本加载中…'
                        : '版本 ${pkg.version} (${pkg.buildNumber})',
                    style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant),
                  ),
                );
              },
            ),
          ),
          Center(
            child: FutureBuilder<String>(
              future: _coreInfo,
              builder: (_, snap) => Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  snap.data ?? '加载中…',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant),
                ),
              ),
            ),
          ),
          const Divider(height: 32),
          ListTile(
            leading: _checkingUpdate
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.system_update_alt_rounded, size: 20),
            title: const Text('检查更新'),
            subtitle: const Text('通过官方服务器'),
            enabled: !_checkingUpdate,
            onTap: _checkForUpdates,
          ),
          ListTile(
            leading: const Icon(Icons.bug_report_outlined, size: 20),
            title: const Text('导出日志'),
            subtitle: const Text('VPN/更新/内核日志，排查问题用'),
            onTap: _exportLogs,
          ),
          ListTile(
            leading: const Icon(Icons.info_outline_rounded, size: 20),
            title: const Text('使用说明'),
            subtitle: const Text('收费说明与必要提示'),
            onTap: () => showDialog<void>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('使用说明'),
                content: const SingleChildScrollView(
                  child: Text(
                    'HashVPN 是一款付费 VPN 客户端，基于 sing-box 内核。\n\n'
                    '· 本项目为付费软件，请通过开发者渠道获取授权。\n'
                    '· 连接时会请求 VPN 权限用于接管设备流量，可随时断开。\n'
                    '· 更新通过官方服务器检测并在应用内下载安装。\n'
                    '· 节点来自内置订阅，可在设置页手动更新节点。\n'
                    '· 请遵守所在地法律法规，仅限个人合法用途。\n\n'
                    '开发者：Bilibili/小红书 Ha哈希sh\n'
                    'UID：3706935941532115',
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ),
          ),
          // Easter egg: developer entry — unlocked by tapping the version
          // number several times; animates in when unlocked.
          AnimatedSize(
            duration: const Duration(milliseconds: 350),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: _devUnlocked
                ? Card(
                    margin: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 8),
                    clipBehavior: Clip.antiAlias,
                    child: ListTile(
                      leading: CircleAvatar(
                        backgroundColor: theme.colorScheme.primaryContainer,
                        child: Icon(Icons.person_rounded,
                            size: 20,
                            color: theme.colorScheme.onPrimaryContainer),
                      ),
                      title: const Text('开发者'),
                      subtitle: const Text('Ha哈希sh'),
                      trailing: const Icon(Icons.chevron_right_rounded,
                          size: 20),
                      onTap: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const DeveloperPage(),
                          ),
                        );
                      },
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}
