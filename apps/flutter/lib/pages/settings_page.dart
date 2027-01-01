import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/license_controller.dart';
import '../providers/node_catalog_controller.dart';
import '../providers/theme_controller.dart';
import '../providers/vpn_controller.dart';
import 'about_page.dart';

/// Settings: only options that are actually useful right now.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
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
          const Divider(),
          const _SectionHeader('授权'),
          _LicenseTile(),
          const Divider(),
          const _SectionHeader('关于'),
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
            leading: const Icon(Icons.info_outline_rounded, size: 20),
            title: const Text('关于'),
            subtitle: const Text('版本、更新、日志与开发者信息'),
            trailing: const Icon(Icons.chevron_right_rounded, size: 20),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const AboutPage()),
            ),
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
          ? TextButton(
              onPressed: () => _confirmChangeCode(context, lic),
              child: const Text('更换'),
            )
          : TextButton(
              onPressed: () => lic.refresh(force: true),
              child: const Text('重试'),
            ),
    );
  }

  /// Clears the stored license and returns to the activation page —
  /// the root widget swaps automatically when the phase flips.
  static Future<void> _confirmChangeCode(
      BuildContext context, LicenseController lic) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('更换兑换码'),
        content: const Text('将清除当前授权并返回激活页面，输入新兑换码后重新激活。确定继续？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('更换'),
          ),
        ],
      ),
    );
    if (ok == true) await lic.deactivate();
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
