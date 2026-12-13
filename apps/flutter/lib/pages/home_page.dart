import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/connection_state.dart';
import '../models/node.dart';
import '../providers/node_catalog_controller.dart';
import '../providers/vpn_controller.dart';
import '../utils/format.dart';
import '../widgets/connect_button.dart';
import '../widgets/node_picker_sheet.dart';
import '../widgets/stats_grid.dart';
import 'settings_page.dart';

/// Home screen: brand, one big connect button, a few numbers. Nothing else.
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  NodeCatalogController? _nodesCtl;

  /// Once the user picks a node manually, auto-selection stops
  /// overriding their choice for the rest of the session.
  bool _userPicked = false;

  /// Automatic node selection: pick the node with the best measured
  /// proxy latency; fall back to the catalog default. Skipped after a
  /// manual pick and while a session is up.
  void _autoSelect() {
    if (_userPicked) return;
    final c = context.read<VpnController>();
    final ctl = context.read<NodeCatalogController>();
    final catalog = ctl.catalog;
    if (catalog == null) return;
    // Never switch nodes while a session is up.
    if (c.state != VpnState.disconnected && c.state != VpnState.error) {
      return;
    }
    NodeConfig? best;
    int? bestMs;
    for (final n in catalog.nodes) {
      final ms = ctl.checkResults[n.id]?.proxyDelayMs;
      if (ms != null && (bestMs == null || ms < bestMs)) {
        best = n;
        bestMs = ms;
      }
    }
    final pick = best ?? catalog.defaultNode;
    if (pick == null) return;
    if (c.selectedNode?.id != pick.id) {
      c.selectNode(pick);
    } else if (c.selectedNode != null && c.latencyMs == null) {
      // Same node but no latency yet — refresh the probe.
      c.selectNode(pick);
    }
  }

  /// "新加坡 · 32 ms" — country label plus best-known latency
  /// (batch proxy-delay first, live probe as fallback).
  String _nodeLabel(NodeConfig? node, VpnController c,
      NodeCatalogController nodes) {
    if (node == null) return '无节点';
    final ms = nodes.checkResults[node.id]?.proxyDelayMs ?? c.latencyMs;
    final where = node.country ?? node.displayName;
    return ms != null ? '$where · $ms ms' : where;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoSelect();
      // Re-evaluate when the background node check finishes.
      _nodesCtl = context.read<NodeCatalogController>();
      _nodesCtl!.addListener(_onCatalogChanged);
    });
  }

  void _onCatalogChanged() {
    final ctl = _nodesCtl;
    if (ctl == null || ctl.checking) return;
    _autoSelect();
  }

  /// Manual node picker — country + latency per row. Selecting while
  /// connected hot-swaps the tunnel (VpnController handles reconnect).
  void _pickNode() {
    final c = context.read<VpnController>();
    final ctl = context.read<NodeCatalogController>();
    final catalog = ctl.catalog;
    if (catalog == null || catalog.nodes.isEmpty) return;
    showNodePicker(
      context,
      nodes: catalog.nodes,
      selectedId: c.selectedNode?.id,
      latencyMs: c.latencyMs,
      checkResults: ctl.checkResults,
      onSelect: (n) {
        _userPicked = true;
        c.selectNode(n);
      },
    );
  }

  @override
  void dispose() {
    _nodesCtl?.removeListener(_onCatalogChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<VpnController>();
    final nodes = context.watch<NodeCatalogController>();
    final theme = Theme.of(context);
    final node = c.selectedNode;
    final connected = c.state == VpnState.connected;

    final downRate = connected ? formatRate(c.speed.downBps) : '0 B/s';
    final upRate = connected ? formatRate(c.speed.upBps) : '0 B/s';
    final ping = c.latencyMs != null ? '${c.latencyMs} ms' : '--';
    final duration = c.duration != null ? formatDuration(c.duration!) : '--';
    final totalDown = formatBytes(c.stats.totalDown);
    final totalUp = formatBytes(c.stats.totalUp);

    return Scaffold(
      appBar: AppBar(
        title: const Text('HashVPN',
            style: TextStyle(fontWeight: FontWeight.w700, letterSpacing: 0.5)),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined, size: 20),
            tooltip: '设置',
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
                    color: c.state == VpnState.error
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
                // Country + measured latency; tap to pick manually.
                InkWell(
                  onTap: _pickNode,
                  borderRadius: BorderRadius.circular(8),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 6),
                    child: Text(
                      _nodeLabel(node, c, nodes),
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                if (!c.isMock)
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(
                          value: false,
                          label: Text('全局', style: TextStyle(fontSize: 12)),
                          icon: Icon(Icons.public, size: 14)),
                      ButtonSegment(
                          value: true,
                          label: Text('规则', style: TextStyle(fontSize: 12)),
                          icon: Icon(Icons.alt_route, size: 14)),
                    ],
                    selected: {c.ruleMode},
                    onSelectionChanged: (s) =>
                        c.setRuleMode(s.first),
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                const SizedBox(height: 20),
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
                      '调试：模拟后端，未建立真实隧道',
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
