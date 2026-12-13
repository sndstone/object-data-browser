import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:s3_browser_crossplat/benchmark/benchmark_history_panel.dart';
import 'package:s3_browser_crossplat/controllers/app_controller.dart';
import 'package:s3_browser_crossplat/models/domain_models.dart';
import 'package:s3_browser_crossplat/services/mock_engine_service.dart';

const _profile = EndpointProfile(
    id: 'studio',
    name: 'Studio storage',
    endpointUrl: 'http://localhost:9000',
    region: 'us-east-1',
    accessKey: 'fixture',
    secretKey: 'fixture',
    pathStyle: true,
    verifyTls: false);

final _now = DateTime.now();
DateTime _at(int hour, int minute) =>
    DateTime(_now.year, _now.month, _now.day, hour, minute);

BenchmarkRun _run(
  AppController controller, {
  required String id,
  required DateTime startedAt,
  String status = 'completed',
  int workers = 16,
  double throughput = 120,
  double? p95 = 24.6,
  bool summary = true,
  String bucket = 'studio-assets',
}) {
  return BenchmarkRun(
    id: id,
    config: controller.benchmarkDraft.copyWith(
      profileId: _profile.id,
      engineId: 'python',
      bucketName: bucket,
      workloadType: 'custom',
      concurrentThreads: workers,
      testMode: 'duration',
      durationSeconds: 60,
    ),
    status: status,
    processedCount: 7200,
    startedAt: startedAt,
    averageLatencyMs: 11.7,
    throughputOpsPerSecond: throughput,
    liveLog: const [],
    resultSummary: summary
        ? BenchmarkResultSummary(
            totalOperations: 7200,
            operationsByType: const {'GET': 3600},
            latencyPercentilesMs: {if (p95 != null) 'p95': p95},
            throughputSeries: const [],
            sizeLatencyBuckets: const [],
            checksumStats: const {},
          )
        : null,
  );
}

void main() {
  late AppController controller;
  setUp(() {
    controller = AppController(
        engineService: MockEngineService(),
        initialSettings: AppSettings.fromJson({}),
        initialProfiles: const [_profile]);
  });
  tearDown(() => controller.dispose());

  Future<void> pumpPanel(WidgetTester tester,
      {Size size = const Size(1280, 900),
      double scale = 1,
      VoidCallback? onOpen}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(size: size, textScaler: TextScaler.linear(scale)),
        child: Scaffold(
          body: BenchmarkHistoryPanel(
              controller: controller, onOpen: onOpen ?? () {}),
        ),
      ),
    ));
    await tester.pump();
  }

  testWidgets('empty history shows a message', (tester) async {
    await pumpPanel(tester);
    expect(find.text('No benchmark runs recorded yet.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('open selects the run before calling onOpen', (tester) async {
    controller.benchmarkHistory = [
      _run(controller, id: 'a', startedAt: _at(14, 31)),
      _run(controller, id: 'b', startedAt: _at(14, 19)),
    ];
    String? selectedAtOpen;
    await pumpPanel(tester,
        onOpen: () => selectedAtOpen = controller.selectedBenchmarkRunId);
    await tester.tap(find.text('Open').last);
    await tester.pump();
    expect(selectedAtOpen, 'b');
  });

  testWidgets('missing metrics are unavailable, never zero', (tester) async {
    controller.benchmarkHistory = [
      _run(controller,
          id: 'live',
          startedAt: _at(14, 31),
          status: 'running',
          throughput: 0,
          summary: false),
    ];
    await pumpPanel(tester);
    expect(find.text('Running'), findsOneWidget);
    expect(find.text('—'), findsNWidgets(2));
    expect(find.text('0'), findsNothing);
  });

  testWidgets('comparison reports deltas and matching settings',
      (tester) async {
    controller.benchmarkHistory = [
      _run(controller, id: 'new', startedAt: _at(14, 31)),
      _run(controller,
          id: 'old', startedAt: _at(14, 19), throughput: 108, p95: 27.8),
    ];
    await pumpPanel(tester);
    final boxes = find.byType(Checkbox);
    await tester.tap(boxes.at(0));
    await tester.tap(boxes.at(1));
    await tester.pump();
    expect(find.text('14:31 compared with 14:19'), findsOneWidget);
    expect(find.text('+11.1%'), findsOneWidget);
    expect(find.text('−11.5%'), findsOneWidget);
    expect(find.textContaining('Both runs used the same endpoint'),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('differing settings and partial runs are called out',
      (tester) async {
    controller.benchmarkHistory = [
      _run(controller, id: 'new', startedAt: _at(14, 31), workers: 32),
      _run(controller, id: 'old', startedAt: _at(14, 19), status: 'stopped'),
    ];
    await pumpPanel(tester);
    final boxes = find.byType(Checkbox);
    await tester.tap(boxes.at(0));
    await tester.tap(boxes.at(1));
    await tester.pump();
    expect(find.textContaining('1 setting differs'), findsOneWidget);
    expect(find.text('Workers: 16 → 32'), findsOneWidget);
    expect(find.textContaining('was stopped early'), findsOneWidget);
    expect(find.textContaining('Both runs used'), findsNothing);
  });

  testWidgets('a third selection replaces the earliest one', (tester) async {
    controller.benchmarkHistory = [
      _run(controller, id: 'c', startedAt: _at(14, 31)),
      _run(controller, id: 'b', startedAt: _at(14, 19)),
      _run(controller, id: 'a', startedAt: _at(14, 6)),
    ];
    await pumpPanel(tester);
    final boxes = find.byType(Checkbox);
    await tester.tap(boxes.at(0));
    await tester.tap(boxes.at(1));
    await tester.tap(boxes.at(2));
    await tester.pump();
    final values =
        tester.widgetList<Checkbox>(boxes).map((box) => box.value).toList();
    expect(values, [false, true, true]);
  });

  for (final size in const [Size(1280, 900), Size(1000, 800), Size(390, 844)]) {
    for (final scale in const [1.0, 1.5]) {
      testWidgets('no overflow at ${size.width} px, ${scale * 100}%',
          (tester) async {
        controller.benchmarkHistory = [
          _run(controller,
              id: 'new',
              startedAt: _at(14, 31),
              bucket: 'a-very-long-bucket-name-used-for-overflow-checks'),
          _run(controller,
              id: 'old', startedAt: _at(13, 46), status: 'stopped', workers: 8),
        ];
        await pumpPanel(tester, size: size, scale: scale);
        final boxes = find.byType(Checkbox);
        await tester.tap(boxes.at(0));
        await tester.tap(boxes.at(1));
        await tester.pump();
        expect(tester.takeException(), isNull);
      });
    }
  }
}
