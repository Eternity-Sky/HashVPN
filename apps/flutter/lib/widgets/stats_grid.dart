import 'package:flutter/material.dart';
import 'dart:ui' show FontFeature;

/// One labeled number. Used for speed, totals, ping and duration.
class StatItem extends StatelessWidget {
  const StatItem({
    super.key,
    required this.label,
    required this.value,
    this.highlight = false,
  });

  final String label;
  final String value;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: highlight ? theme.colorScheme.primary : theme.colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// Grid of the six network readouts shown under the connect button.
class StatsGrid extends StatelessWidget {
  const StatsGrid({
    super.key,
    required this.downRate,
    required this.upRate,
    required this.totalDown,
    required this.totalUp,
    required this.ping,
    required this.duration,
  });

  final String downRate;
  final String upRate;
  final String totalDown;
  final String totalUp;
  final String ping;
  final String duration;

  @override
  Widget build(BuildContext context) {
    final stats = [
      StatItem(label: 'Download', value: downRate, highlight: true),
      StatItem(label: 'Upload', value: upRate, highlight: true),
      StatItem(label: 'Total Download', value: totalDown),
      StatItem(label: 'Total Upload', value: totalUp),
      StatItem(label: 'Ping', value: ping),
      StatItem(label: 'Duration', value: duration),
    ];
    return GridView.count(
      crossAxisCount: 3,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      childAspectRatio: 2.1,
      children: stats,
    );
  }
}
