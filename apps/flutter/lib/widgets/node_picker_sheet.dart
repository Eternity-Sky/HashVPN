import 'package:flutter/material.dart';

import '../models/node.dart';
import '../models/node_check.dart';

/// Lightweight node picker: name + latency + selected state only.
Future<void> showNodePicker(
  BuildContext context, {
  required List<NodeConfig> nodes,
  required String? selectedId,
  required int? latencyMs,
  Map<String, NodeCheckResult>? checkResults,
  required ValueChanged<NodeConfig> onSelect,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: nodes.isEmpty
          ? const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: Text('未配置节点')),
            )
          : ListView.separated(
              shrinkWrap: true,
              itemCount: nodes.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (ctx, i) {
                final n = nodes[i];
                final selected = n.id == selectedId;
                // Per-node latency: prefer REAL proxy delay from the
                // batch check; fall back to live probe for the
                // selected node; TCP-only results are labeled.
                String latencyLabel;
                final r = checkResults?[n.id];
                if (r?.proxyDelayMs != null) {
                  latencyLabel = '${r!.proxyDelayMs}ms';
                } else if (r?.tcpRttMs != null) {
                  latencyLabel = 'tcp ${r!.tcpRttMs}ms';
                } else if (selected && latencyMs != null) {
                  latencyLabel = '${latencyMs}ms';
                } else {
                  latencyLabel = '--';
                }
                // Country-first display: title is the region label
                // (falling back to the node name), subtitle keeps the
                // detail line, trailing shows measured latency.
                final country = n.country;
                return ListTile(
                  title: Text(country ?? n.displayName),
                  subtitle: Text(
                      country != null ? n.displayName : '${n.server}:${n.serverPort}'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        latencyLabel,
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                      const SizedBox(width: 12),
                      if (selected)
                        Icon(Icons.check_rounded,
                            color: Theme.of(ctx).colorScheme.primary),
                    ],
                  ),
                  onTap: () {
                    onSelect(n);
                    Navigator.of(ctx).pop();
                  },
                );
              },
            ),
    ),
  );
}
