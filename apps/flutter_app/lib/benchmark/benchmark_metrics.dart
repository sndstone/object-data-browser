/// Formatting measured metrics never turns a missing sample into zero.
String formatMeasuredMetric(Object? value, {int decimals = 1}) =>
    value is num ? value.toStringAsFixed(decimals) : 'Unavailable';

String formatMeasuredCount(Object? value) =>
    value is num ? value.toInt().toString() : 'Unavailable';

String sizeLatencyField(String metric) => switch (metric) {
      'p50' => 'p50LatencyMs',
      'p95' => 'p95LatencyMs',
      'p99' => 'p99LatencyMs',
      _ => 'avgLatencyMs',
    };

/// Preserve exact byte counts when a size is not a whole binary unit.
String formatBenchmarkSize(int bytes) {
  for (final (factor, unit) in [
    (1 << 30, 'GiB'),
    (1 << 20, 'MiB'),
    (1 << 10, 'KiB')
  ]) {
    if (bytes >= factor && bytes % factor == 0) {
      return '${bytes ~/ factor} $unit';
    }
  }
  return '$bytes B';
}
