import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../core/hashvpn_core.dart';
import '../pages/developer_page.dart';
import '../services/app_log.dart';
import '../services/background_download_service.dart';
import '../services/install_service.dart';
import '../services/log_export.dart';
import '../services/update_flow.dart';
import '../widgets/confetti.dart';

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
  final _update = UpdateFlow();

  @override
  void initState() {
    super.initState();
    _pkgInfo = PackageInfo.fromPlatform();
    _coreInfo = _loadCoreInfo();
    unawaited(_resumePendingUpdate());
  }

  /// Picks up an update download that outlived the previous process
  /// (DownloadManager keeps running after the app is killed). If it
  /// finished while we were away, offer to install immediately.
  Future<void> _resumePendingUpdate() async {
    if (!Platform.isAndroid) return;
    try {
      final p = await BackgroundDownloadService.pending();
      if (p == null || !p.fileName.endsWith('.apk') || !mounted) {
        if (p != null && !p.fileName.endsWith('.apk')) {
          await BackgroundDownloadService.clearPending();
        }
        return;
      }
      final s = await BackgroundDownloadService.status(p.id);
      if (!mounted) return;
      if (s.status == BackgroundDownloadService.statusSuccessful &&
          s.path != null &&
          File(s.path!).existsSync()) {
        final go = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('更新已下载完成'),
            content: const Text('上次的版本更新已在后台下载完成，是否现在安装？'),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('稍后'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('立即安装'),
              ),
            ],
          ),
        );
        if (go == true && mounted) {
          await InstallService.installApk(s.path!);
          await BackgroundDownloadService.clearPending();
        }
      } else if (s.status == BackgroundDownloadService.statusFailed ||
          s.status == -1) {
        await BackgroundDownloadService.clearPending();
      }
    } catch (_) {}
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
                return Text(
                  pkg == null
                      ? '版本加载中…'
                      : '版本 ${pkg.version} (${pkg.buildNumber})',
                  style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant),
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
          Card(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                ValueListenableBuilder<bool>(
                  valueListenable: _update.checking,
                  builder: (_, checking, __) => ListTile(
                    leading: checking
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(
                                strokeWidth: 2),
                          )
                        : const Icon(Icons.system_update_alt_rounded,
                            size: 20),
                    title: const Text('检查更新'),
                    subtitle: const Text('通过官方服务器'),
                    enabled: !checking && !_update.downloading.value,
                    onTap: () => _update.run(context),
                  ),
                ),
                const Divider(height: 1, indent: 56),
                ListTile(
                  leading:
                      const Icon(Icons.bug_report_outlined, size: 20),
                  title: const Text('导出日志'),
                  subtitle: const Text('VPN/更新/内核日志，排查问题用'),
                  onTap: _exportLogs,
                ),
                const Divider(height: 1, indent: 56),
                ListTile(
                  leading:
                      const Icon(Icons.info_outline_rounded, size: 20),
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
              ],
            ),
          ),
          // Developer entry — always visible; confetti + page push.
          Card(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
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
              trailing: const Icon(Icons.chevron_right_rounded, size: 20),
              onTap: () {
                showConfetti(context);
                Future<void>.delayed(const Duration(milliseconds: 350), () {
                  if (!context.mounted) return;
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const DeveloperPage(),
                    ),
                  );
                });
              },
            ),
          ),
        ],
      ),
    );
  }
}
