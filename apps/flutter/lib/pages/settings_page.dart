import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/hashvpn_core.dart';
import '../providers/license_controller.dart';
import '../providers/node_catalog_controller.dart';
import '../providers/theme_controller.dart';
import '../providers/vpn_controller.dart';
import '../services/app_log.dart';
import '../services/install_service.dart';
import '../services/update_service.dart';

/// Settings: only options that are actually useful right now.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  Future<String>? _coreInfo;

  @override
  void initState() {
    super.initState();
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

  /// Download mirrors for github.com release assets — first reachable
  /// wins. Our Worker /dl/* is intentionally NOT used: its KV write
  /// quota can't keep the files fresh, and a stale APK labeled as the
  /// new version is worse than a slow mirror.
  static const _mirrors = [
    'https://777.z321.cc.cd/',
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
  /// (Android) into one file and opens the system share sheet.
  Future<void> _exportLogs() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final sb = StringBuffer()
        ..writeln('# HashVPN diagnostic log')
        ..writeln('# version: ${AppLog.length} dart lines buffered')
        ..writeln();
      if (Platform.isAndroid || Platform.isIOS) {
        try {
          final native = await const MethodChannel('hashvpn/vpn')
              .invokeMethod<String>('readLogs');
          if (native != null && native.isNotEmpty) {
            sb.writeln('===== sing-box engine log =====');
            sb.writeln(native);
            sb.writeln('===== dart log =====');
          }
        } catch (_) {}
      }
      sb.writeln(AppLog.dump());
      final dir = await Directory.systemTemp.createTemp('hashvpn-logs');
      final f = File('${dir.path}${Platform.pathSeparator}hashvpn-log.txt');
      await f.writeAsString(sb.toString());
      await SharePlus.instance.share(ShareParams(
          files: [XFile(f.path)],
          subject: 'HashVPN 日志',
          text: 'HashVPN 诊断日志'));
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

  Future<void> _refreshNodes() async {
    final messenger = ScaffoldMessenger.of(context);
    final result = await context.read<NodeCatalogController>().refreshNodes();
    if (!mounted) return;
    messenger.showSnackBar(SnackBar(
      content: Text(result.ok
          ? '节点已更新：${result.nodeCount} 个'
          : '刷新失败：${result.error}'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final themeMode = context.watch<ThemeController>().mode;
    final isMock = context.watch<VpnController>().isMock;
    final nodes = context.watch<NodeCatalogController>();

    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        children: [
          const _SectionHeader('外观'),
          RadioGroup<ThemeMode>(
            groupValue: themeMode,
            onChanged: (m) {
              if (m != null) context.read<ThemeController>().setMode(m);
            },
            child: Column(
              children: [
                for (final (m, label) in [
                  (ThemeMode.system, '跟随系统'),
                  (ThemeMode.light, '浅色'),
                  (ThemeMode.dark, '深色'),
                ])
                  RadioListTile<ThemeMode>(
                    value: m,
                    title: Text(label),
                    dense: true,
                  ),
              ],
            ),
          ),
          const Divider(),
          const _SectionHeader('节点'),
          ListTile(
            title: const Text('节点来源'),
            subtitle: Text(
              nodes.catalog == null
                  ? '未加载'
                  : '${nodes.catalog!.nodes.length} 个节点 '
                      '（默认：${nodes.catalog!.defaultNode?.name ?? '-'}）',
              style: theme.textTheme.bodySmall,
            ),
          ),
          ListTile(
            leading: nodes.refreshing
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.sync_rounded, size: 20),
            title: const Text('更新节点'),
            subtitle: const Text('从订阅刷新'),
            enabled: !nodes.refreshing,
            onTap: _refreshNodes,
          ),
          if (Platform.isWindows) ...[
            ListTile(
              leading: nodes.checking
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.network_check_rounded, size: 20),
              title: const Text('测试全部节点'),
              subtitle: Text(nodes.checking
                  ? '正在测试 ${nodes.checkDone}/${nodes.checkTotal}…'
                  : nodes.checkError != null
                      ? '上次失败：${nodes.checkError}'
                      : '测量每个节点的真实代理延迟'),
              enabled: !nodes.checking && !nodes.refreshing,
              onTap: nodes.checking ? null : () => nodes.runNodeCheck(),
            ),
          ],
          const Divider(),
          const _SectionHeader('授权'),
          _LicenseTile(),
          const Divider(),
          const _SectionHeader('关于'),
          ListTile(
            title: const Text('HashVPN'),
            subtitle: FutureBuilder<String>(
              future: _coreInfo,
              builder: (_, snap) => Text(
                snap.data ?? '加载中…',
                style: theme.textTheme.bodySmall,
              ),
            ),
          ),
          ListTile(
            title: const Text('开发者'),
            subtitle: const Text('Bilibili/小红书：Ha哈希sh（UID：3706935941532115）'),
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
                    '· 节点来自内置订阅，可在本页手动更新节点。\n'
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
          if (isMock)
            ListTile(
              leading: Icon(Icons.science_outlined,
                  color: theme.colorScheme.error, size: 20),
              title: Text('模拟后端',
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: theme.colorScheme.error)),
              subtitle: const Text(
                  '未建立真实 VPN 隧道，仅用于调试。'),
            ),
          ListTile(
            leading: const Icon(Icons.bug_report_outlined, size: 20),
            title: const Text('导出日志'),
            subtitle: const Text('VPN/更新/内核日志，排查问题用'),
            onTap: _exportLogs,
          ),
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
        ],
      ),
    );
  }
}

class _LicenseTile extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final lic = context.watch<LicenseController>();
    final theme = Theme.of(context);
    final String subtitle;
    switch (lic.phase) {
      case LicensePhase.loading:
        subtitle = '加载中…';
      case LicensePhase.needCode:
        subtitle = '未激活';
      case LicensePhase.locked:
        subtitle = lic.lockReason ?? '已锁定';
      case LicensePhase.active:
        if (lic.unlimited) {
          subtitle = '永久授权${lic.code != null ? ' · ${lic.code}' : ''}';
        } else {
          final exp = lic.expiresAt;
          subtitle = exp == null
              ? '已激活'
              : '到期：${DateTime.fromMillisecondsSinceEpoch(exp).toLocal().toString().substring(0, 16)}'
                  '${lic.code != null ? ' · ${lic.code}' : ''}';
        }
    }
    return ListTile(
      leading: Icon(
        lic.isActive ? Icons.verified_user_outlined : Icons.lock_outline,
        size: 20,
        color: lic.isActive ? null : theme.colorScheme.error,
      ),
      title: const Text('兑换码授权'),
      subtitle: Text(subtitle, style: theme.textTheme.bodySmall),
      trailing: lic.isActive
          ? null
          : TextButton(
              onPressed: () => lic.refresh(),
              child: const Text('重试'),
            ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
      child: Text(
        text.toUpperCase(),
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              letterSpacing: 1.2,
            ),
      ),
    );
  }
}
