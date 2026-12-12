import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/hashvpn_core.dart';
import '../providers/node_catalog_controller.dart';
import '../providers/theme_controller.dart';
import '../providers/vpn_controller.dart';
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

  Future<void> _checkForUpdates() async {
    if (_checkingUpdate) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _checkingUpdate = true);
    messenger.showSnackBar(
        const SnackBar(content: Text('正在检查更新…')));
    final info = await UpdateService().check();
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
                '${info.notes ?? ''}'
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
                final url = Platform.isAndroid
                    ? info.androidUrl ?? info.windowsUrl
                    : info.windowsUrl ?? info.androidUrl;
                if (url != null) {
                  launchUrl(Uri.parse(url),
                      mode: LaunchMode.externalApplication);
                }
                Navigator.of(ctx).pop();
              },
              child: const Text('下载'),
            ),
        ],
      ),
    );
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
            leading: _checkingUpdate
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.system_update_alt_rounded, size: 20),
            title: const Text('检查更新'),
            subtitle: const Text('通过 GitHub Pages / Releases'),
            enabled: !_checkingUpdate,
            onTap: _checkForUpdates,
          ),
        ],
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
