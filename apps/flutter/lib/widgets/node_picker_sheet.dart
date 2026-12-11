import 'package:flutter/material.dart';

import '../models/node.dart';

/// Lightweight node picker: name + latency + selected state only.
Future<void> showNodePicker(
  BuildContext context, {
  required List<NodeConfig> nodes,
  required String? selectedId,
  required int? latencyMs,
  required ValueChanged<NodeConfig> onSelect,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: nodes.isEmpty
          ? const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: Text('No nodes configured')),
            )
          : ListView.separated(
              shrinkWrap: true,
              itemCount: nodes.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (ctx, i) {
                final n = nodes[i];
                final selected = n.id == selectedId;
                return ListTile(
                  title: Text(n.name),
                  subtitle: Text('${n.server}:${n.serverPort}'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        latencyMs != null ? '${latencyMs}ms' : '--',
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
