import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:s3_browser_crossplat/benchmark/benchmark_workspace.dart';
import 'package:s3_browser_crossplat/models/domain_models.dart';

import 'improvements_test.dart' as fixture;

class _ExportEngine extends fixture.TestingEngine {
  final exports = <(String, String)>[];
  @override
  Future<BenchmarkExportBundle> exportBenchmarkResults(
      {required String runId, required String format}) async {
    exports.add((runId, format));
    return BenchmarkExportBundle(format: format, path: 'report.$format');
  }
}

const _summary = BenchmarkResultSummary(
  totalOperations: 210,
  operationsByType: {'GET': 200, 'PUT': 10},
  latencyPercentilesMs: {'p50': 4, 'p95': 19, 'p99': 24, 'p999': 31},
  latencyPercentilesByOperationMs: {
    'GET': {'p50': 2, 'p95': 10, 'p99': 12},
    'PUT': {'p50': 9, 'p95': 22, 'p99': 28},
  },
  throughputSeries: [
    {'second': 1, 'opsPerSecond': 90, 'p95LatencyMs': 12},
    {'second': 2, 'opsPerSecond': 120, 'p95LatencyMs': 24}
  ],
  sizeLatencyBuckets: [
    {'sizeBytes': 1024, 'count': 210, 'avgLatencyMs': 5.4}
  ],
  checksumStats: {
    'validated_success': 200,
    'validated_failure': 1,
    'not_used': 9
  },
);

void main() {
  for (final (width, scale) in [(1440.0, 1.0), (1000.0, 1.5), (390.0, 1.5)]) {
    testWidgets('Benchmark detail views at $width and $scale text scale',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final engine = _ExportEngine();
      final controller = fixture.controller(engine, fixture.Repository());
      addTearDown(controller.dispose);
      await controller.initialize();
      final run = BenchmarkRun(
          id: 'report',
          config: controller.benchmarkDraft.copyWith(
              bucketName: 'test-bucket', csvOutputPath: '/tmp/run/results.csv'),
          status: 'stopped',
          processedCount: 210,
          startedAt: DateTime(2026),
          activeElapsedSeconds: 2,
          averageLatencyMs: 5.4,
          throughputOpsPerSecond: 105,
          liveLog: const [],
          resultSummary: _summary);
      controller.benchmarkRun = run;
      controller.benchmarkHistory = [run];
      controller.selectedBenchmarkRunId = run.id;
      await tester.pumpWidget(MaterialApp(
          builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!),
          home: Scaffold(body: BenchmarkWorkspace(controller: controller))));
      await tester.pumpAndSettle();
      expect(find.text('No throughput samples yet.'), findsNothing);
      final open = find.text('Open detailed view');
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pumpAndSettle();
      Finder inside(String text) =>
          find.descendant(of: find.byType(Dialog), matching: find.text(text));
      expect(inside('19.00'), findsOneWidget);
      expect(inside('28.00*'), findsOneWidget);
      expect(inside('—'), findsWidgets);
      expect(inside('Partial run · stopped'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(inside('P95 latency   ·   24.0 ms'), findsOneWidget);
      if (width == 1440) {
        for (final format in ['CSV', 'JSON']) {
          await tester.tap(inside('Export $format'));
          await tester.pumpAndSettle();
        }
        expect(engine.exports, [('report', 'csv'), ('report', 'json')]);
        final plot = find.byKey(const ValueKey('benchmark-window-0'));
        await tester.ensureVisible(plot);
        await tester.tapAt(tester.getTopLeft(plot) + const Offset(68, 80));
        await tester.pumpAndSettle();
        expect(inside('P95 latency   ·   12.0 ms'), findsOneWidget);
        expect(inside('Throughput   ·   90.0 ops/s'), findsOneWidget);
      }
      for (final name in [
        'Operation mix',
        'Throughput',
        'Latency over time',
        'Normalized latency',
        'By size',
        'Checksums',
        'Metrics',
        'Files'
      ]) {
        final tab = inside(name).first;
        await tester.ensureVisible(tab);
        await tester.pumpAndSettle();
        await tester.tap(tab);
        await tester.pumpAndSettle();
        if (name == 'Throughput') {
          expect(inside('Throughput over time'), findsOneWidget);
        }
        if (name == 'Files') {
          expect(inside('/tmp/run/results.csv'), findsOneWidget);
        }
        expect(tester.takeException(), isNull, reason: name);
      }
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Setup accepts exact binary sizes and rejects invalid input',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final c = fixture.controller(fixture.TestingEngine(), fixture.Repository());
    addTearDown(c.dispose);
    await c.initialize();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: ListenableBuilder(
                listenable: c,
                builder: (_, __) => BenchmarkWorkspace(controller: c)))));
    await tester.pumpAndSettle();
    final sizes = find.byKey(const ValueKey('benchmark-field-objectSizes'));
    await tester.enterText(sizes, '1537, 64 KiB, 2 MiB');
    await tester.pumpAndSettle();
    expect(c.benchmarkDraft.objectSizes, [1537, 65536, 2097152]);
    await tester.enterText(sizes, '2 GiB, 0, typo');
    await tester.pumpAndSettle();
    expect(find.textContaining('Enter positive'), findsOneWidget);
    await tester.tap(find.text('Start benchmark'));
    await tester.pumpAndSettle();
    expect(c.benchmarkRun, isNull);
    await tester.tap(find.byKey(const ValueKey('benchmark-preset-defaults')));
    await tester.pumpAndSettle();
    expect(c.benchmarkDraft.objectSizes, [65536, 1048576, 8388608]);
    expect(c.benchmarkDraft.concurrentThreads, c.settings.transferConcurrency);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
