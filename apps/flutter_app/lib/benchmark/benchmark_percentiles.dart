import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/domain_models.dart';
import '../theme/app_theme.dart';

/// Compare reported latency distributions on one scale. Percentiles from
/// separate populations cannot be averaged to obtain the overall distribution.
class BenchmarkPercentiles extends StatelessWidget {
  const BenchmarkPercentiles(
      {super.key, required this.summary, required this.operations});

  final BenchmarkResultSummary summary;
  final List<String> operations;

  static String _label(String key) =>
      key == 'p999' ? 'P99.9' : key.toUpperCase();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = AppOperationColors.of(context);
    final byOperation = summary.latencyPercentilesByOperationMs;
    final rows = [
      if (summary.latencyPercentilesMs.isNotEmpty)
        (
          name: 'Overall',
          count: summary.totalOperations,
          stats: summary.latencyPercentilesMs,
          color: theme.colorScheme.primary
        ),
      for (final op in operations)
        if (byOperation[op]?.isNotEmpty == true &&
            summary.operationsByType[op] != 0)
          (
            name: op,
            count: summary.operationsByType[op],
            stats: byOperation[op]!,
            color: colors.forOperation(op)
          ),
    ];
    const order = ['p50', 'p75', 'p90', 'p95', 'p99', 'p999'];
    final keys = rows.expand((r) => r.stats.keys).toSet().toList()
      ..sort((a, b) => order.indexOf(a).compareTo(order.indexOf(b)));
    if (keys.isEmpty) {
      return const Text('No latency percentiles were reported for this run.');
    }
    final maximum = rows
        .expand((r) => r.stats.values)
        .where((v) => v.isFinite)
        .fold<double>(0, math.max);
    final ranked = rows
        .where((r) => r.name != 'Overall' && r.stats['p95']?.isFinite == true)
        .toList()
      ..sort((a, b) => b.stats['p95']!.compareTo(a.stats['p95']!));
    bool low(int? count, String key) =>
        count != null &&
        (key == 'p999' && count < 1000 || key == 'p99' && count < 100);
    final sparse =
        rows.any((r) => r.stats.keys.any((key) => low(r.count, key)));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text('Latency percentiles', style: theme.textTheme.titleLarge),
      const SizedBox(height: 6),
      Text(
          'Milliseconds per operation · Lower is faster. Overall covers the entire run.',
          style: theme.textTheme.bodyMedium),
      const SizedBox(height: 18),
      LayoutBuilder(builder: (context, c) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final compact = c.maxWidth < (156 + keys.length * 106) * scale;
        final cols = compact
            ? (c.maxWidth / (122 * scale)).floor().clamp(1, keys.length)
            : keys.length;
        final width =
            compact ? c.maxWidth / cols : (c.maxWidth - 148 * scale) / cols;
        Widget cell(Widget child) => SizedBox(
            width: width,
            child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: child));
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!compact)
                Row(children: [
                  Expanded(
                      child:
                          Text('Operation', style: theme.textTheme.labelLarge)),
                  for (final k in keys)
                    cell(Text(_label(k),
                        textAlign: TextAlign.right,
                        style: theme.textTheme.labelLarge))
                ]),
              for (final row in rows) ...[
                const Divider(height: 24),
                Wrap(
                    runSpacing: 10,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      SizedBox(
                          width: compact ? c.maxWidth : 148 * scale,
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(row.name,
                                    style: theme.textTheme.titleMedium),
                                if (row.count != null)
                                  Text('${row.count} ops',
                                      style: theme.textTheme.bodySmall),
                                if ((row.stats['p50'] ?? 0) > 0 &&
                                    row.stats['p99'] != null)
                                  Text(
                                      'P99 / P50   ${(row.stats["p99"]! / row.stats["p50"]!).toStringAsFixed(1)}×',
                                      style: theme.textTheme.bodySmall)
                              ])),
                      for (final key in keys)
                        cell(_LatencyCell(
                            value: row.stats[key],
                            maximum: maximum,
                            color: row.color,
                            label: compact ? _label(key) : null,
                            lowCount: low(row.count, key))),
                    ]),
              ]
            ]);
      }),
      const Divider(height: 28),
      if (ranked.length >= 2 &&
          ranked[0].stats['p95']! > ranked[1].stats['p95']!)
        Text(
            '${ranked.first.name} has the highest displayed P95 at ${ranked.first.stats["p95"]!.toStringAsFixed(1)} ms.',
            style: theme.textTheme.titleMedium),
      const SizedBox(height: 6),
      Text(
          'P95 is the time within which 95% of operations finished. All bars share a scale from 0 to ${maximum.toStringAsFixed(2)} ms. A dash means no value was reported.'),
      if (sparse)
        const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text(
                '* Fewer than 100 operations for P99 or 1,000 for P99.9. These tail estimates can be unstable.')),
    ]);
  }
}

class _LatencyCell extends StatelessWidget {
  const _LatencyCell(
      {required this.value,
      required this.maximum,
      required this.color,
      required this.label,
      required this.lowCount});
  final double? value;
  final double maximum;
  final Color color;
  final String? label;
  final bool lowCount;
  @override
  Widget build(BuildContext context) {
    final metric = value;
    final valid = metric != null && metric.isFinite && metric >= 0;
    final theme = Theme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
      if (label != null) Text(label!, style: theme.textTheme.labelMedium),
      Text(valid ? '${metric.toStringAsFixed(2)}${lowCount ? "*" : ""}' : '—',
          style: theme.textTheme.titleMedium
              ?.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
      const SizedBox(height: 7),
      Container(
          height: 6,
          alignment: Alignment.centerLeft,
          color: theme.colorScheme.surfaceContainerHighest,
          child: FractionallySizedBox(
              widthFactor: valid && maximum > 0 ? metric / maximum : 0,
              child: ColoredBox(color: color, child: const SizedBox.expand()))),
    ]);
  }
}
