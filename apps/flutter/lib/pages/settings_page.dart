import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/vpn_controller.dart';
import '../providers/theme_controller.dart';

/// Settings: only options that are actually useful right now.
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final themeMode = context.watch<ThemeController>().mode;
    final isMock = context.watch<VpnController>().isMock;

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
          _SectionHeader('About'),
          ListTile(
            title: const Text('HashVPN'),
            subtitle: Text(
              isMock
                  ? 'Debug build — mock backend active'
                  : 'Core: sing-box (via hashvpn-core)',
              style: theme.textTheme.bodySmall,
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
