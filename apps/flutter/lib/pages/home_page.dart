import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/connection_state.dart';
import '../models/node.dart';
import '../providers/vpn_controller.dart';
import '../utils/format.dart';
import '../widgets/connect_button.dart';
import '../widgets/node_picker_sheet.dart';
import '../widgets/stats_grid.dart';
import 'settings_page.dart';

/// Home screen: brand, one big connect button, a few numbers. Nothing else.
class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.catalog});

  final NodeCatalog catalog;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  @override
  void initState() {
    super.initState();
    // Select the default/first node once nodes are known.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c = context.read<VpnController>();
      if (c.selectedNode == null) {
        final nodes = widget.catalog.nodes;
        final defId = widget.catalog.defaultNodeId;
        NodeConfig? pick;
        for (final n in nodes) {
          if (n.id == defId) pick = n;
        }
        pick ??= nodes.isEmpty ? null : nodes.first;
        if (pick != null) c.selectNode(pick);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<VpnController>();
    final theme = Theme.of(context);
    final node = c.selectedNode;
    final connected = c.state == ConnectionState.connected;

    final downRate = connected ? formatRate(c.speed.downBps) : '0 B/s';
    final upRate = connected ? formatRate(c.speed.upBps) : '0 B/s';
    final ping = c.latencyMs != null ? '${c.latencyMs} ms' : '--';
    final duration = c.duration != null ? formatDuration(c.duration!) : '--';
    // Totals persist across sessions per spec; show stored totals.
    final totalDown = formatBytes(c.stats.totalDown);
    final totalUp = formatBytes(c.stats.totalUp);

    return Scaffold(
      appBar: AppBar(
        title: const Text('HashVPN',
            style: TextStyle(fontWeight: FontWeight.w700, letterSpacing: 0.5)),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined, size: 20),
            tooltip: 'Settings',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const SettingsPage()),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Spacer(flex: 2),
                ConnectButton(state: c.state, onTap: c.toggle),
                const SizedBox(height: 28),
                Text(
                  c.state.label,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: c.state == ConnectionState.error
                        ? const Color(0xFFDC2626)
                        : theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (c.error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      c.error!,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: const Color(0xFFDC2626)),
                    ),
                  ),
                const SizedBox(height: 10),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: widget.catalog.nodes.isEmpty
                      ? null
                      : () => showNodePicker(
                            context,
                            nodes: widget.catalog.nodes,
                            selectedId: node?.id,
                            latencyMs: c.latencyMs,
                            onSelect: c.selectNode,
                          ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            node?.name ?? 'No node',
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        if (widget.catalog.nodes.isNotEmpty)
                          Icon(Icons.expand_more_rounded,
                              size: 18,
                              color: theme.colorScheme.onSurfaceVariant),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 36),
                StatsGrid(
                  downRate: downRate,
                  upRate: upRate,
                  totalDown: totalDown,
                  totalUp: totalUp,
                  ping: ping,
                  duration: duration,
                ),
                if (c.isMock)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Text(
                      'DEBUG: mock backend - no real tunnel',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                const Spacer(flex: 3),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
