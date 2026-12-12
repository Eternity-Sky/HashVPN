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
          : 'not found';
      return 'core $ver (ABI $abi)\nsing-box $sbVer';
    } catch (e) {
      return 'core unavailable: ${e is CoreException ? e.code : e}';
    }
  }

  bool _checkingUpdate = false;

  Future<void> _checkForUpdates() async {
    if (_checkingUpdate) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _checkingUpdate = true);
    messenger.showSnackBar(
        const SnackBar(content: Text('Checking for updates…')));
    final info = await UpdateService().check();
    if (!mounted) return;
    setState(() => _checkingUpdate = false);
    messenger.hideCurrentSnackBar();

    if (info.hasError) {
      messenger.showSnackBar(
          SnackBar(content: Text('Update check failed: ${info.error}')));
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(info.updateAvailable
            ? 'Update available'
            : 'You are up to date'),
        content: Text(info.updateAvailable
            ? 'Current: ${info.currentVersion}\n'
                'Latest:  ${info.latestVersion}\n\n'
                '${info.notes ?? ''}'
            : 'Current: ${info.currentVersion}\n'
                'Latest:  ${info.latestVersion}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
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
              child: const Text('Download'),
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
          ? 'Nodes updated: ${result.nodeCount}'
          : 'Refresh failed: ${result.error}'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final themeMode = context.watch<ThemeController>().mode;
    final isMock = context.watch<VpnController>().isMock;
    final nodes = context.watch<NodeCatalogController>();

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          _SectionHeader('Appearance'),
          RadioGroup<ThemeMode>(
            groupValue: themeMode,
            onChanged: (m) {
              if (m != null) context.read<ThemeController>().setMode(m);
            },
            child: Column(
              children: [
                for (final (m, label) in [
                  (ThemeMode.system, 'System'),
                  (ThemeMode.light, 'Light'),
                  (ThemeMode.dark, 'Dark'),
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
          _SectionHeader('Nodes'),
          ListTile(
            title: const Text('Node source'),
            subtitle: Text(
              nodes.catalog == null
                  ? 'not loaded'
                  : '${nodes.catalog!.nodes.length} nodes '
                      '(default: ${nodes.catalog!.defaultNode?.name ?? '-'})',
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
            title: const Text('Update nodes'),
            subtitle: const Text('Refresh from subscription'),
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
              title: const Text('Test all nodes'),
              subtitle: Text(nodes.checking
                  ? 'checking ${nodes.checkDone}/${nodes.checkTotal}…'
                  : nodes.checkError != null
                      ? 'last run failed: ${nodes.checkError}'
                      : 'measure real proxy latency per node'),
              enabled: !nodes.checking && !nodes.refreshing,
              onTap: nodes.checking ? null : () => nodes.runNodeCheck(),
            ),
          ],
          const Divider(),
          _SectionHeader('About'),
          ListTile(
            title: const Text('HashVPN'),
            subtitle: FutureBuilder<String>(
              future: _coreInfo,
              builder: (_, snap) => Text(
                snap.data ?? 'loading...',
                style: theme.textTheme.bodySmall,
              ),
            ),
          ),
          if (isMock)
            ListTile(
              leading: Icon(Icons.science_outlined,
                  color: theme.colorScheme.error, size: 20),
              title: Text('Mock backend',
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: theme.colorScheme.error)),
              subtitle: const Text(
                  'No real VPN tunnel is running. Debug builds only.'),
            ),
          ListTile(
            leading: _checkingUpdate
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.system_update_alt_rounded, size: 20),
            title: const Text('Check for updates'),
            subtitle: const Text('via GitHub Pages / Releases'),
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
