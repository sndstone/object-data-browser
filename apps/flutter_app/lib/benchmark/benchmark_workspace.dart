import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'benchmark_history_panel.dart';
import 'benchmark_percentiles.dart';
import '../widgets/controller_content_frame.dart';
import 'benchmark_metrics.dart';
import 'operation_mix_bar.dart';
import 'conformance_view.dart';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../controllers/app_controller.dart';
import '../models/domain_models.dart';
import '../theme/app_theme.dart';
import '../theme/app_motion.dart';
import '../widgets/app_select_field.dart';
import '../widgets/app_switch.dart';
import '../widgets/compact_selector.dart';
import '../widgets/edge_fade_scroll.dart';

enum _BenchmarkSection { configure, run, results, history }

/// Desktop only: the S3 API conformance view sits beside the performance
/// benchmark and never appears on mobile.
enum _BenchmarkMode { performance, conformance }

enum _BenchmarkPreviewSection {
  latency,
  operations,
  throughput,
  latencyOverTime,
  normalizedLatency,
  sizes,
  checksums,
  metrics,
  files,
}

enum _BenchmarkLineStyle {
  line,
  area,
}

enum _LatencyMetric {
  average,
  p50,
  p95,
  p99,
}

enum _NormalizationTarget {
  mib1,
  mb100,
  gb1,
}

enum _SizeChartStyle {
  bars,
  line,
}

class _ChartPoint {
  const _ChartPoint({
    required this.label,
    required this.value,
    this.x,
  });

  final String label;
  final double value;
  final double? x;
}

class _ChartSeries {
  const _ChartSeries({
    required this.id,
    required this.color,
    required this.points,
  });

  final String id;
  final Color color;
  final List<_ChartPoint> points;
}

class _BenchmarkPreset {
  const _BenchmarkPreset({
    required this.id,
    required this.label,
    required this.description,
    required this.workloadType,
    required this.objectSizes,
    required this.concurrentThreads,
    required this.objectCount,
    required this.durationSeconds,
    required this.maxPoolConnections,
    this.validateChecksum,
    this.reducedLogging,
  });

  final String id;
  final String label;
  final String description;
  final String workloadType;
  final List<int> objectSizes;
  final int concurrentThreads;
  final int objectCount;
  final int durationSeconds;
  final int maxPoolConnections;

  int workersFor(String engineId) =>
      math.min(concurrentThreads, BenchmarkConfig.workerLimit(engineId));

  String tooltipFor(String engineId) =>
      description.replaceFirst('{workers}', workersFor(engineId).toString());

  /// Only applied (and matched) when non-null; presets that do not care about
  /// these switches leave the user's current setting untouched.
  final bool? validateChecksum;
  final bool? reducedLogging;
}

const List<_BenchmarkPreset> _benchmarkPresets = <_BenchmarkPreset>[
  _BenchmarkPreset(
    id: 'quick-check',
    label: 'Quick check',
    description:
        '1 MiB objects · {workers} threads · 512 object pool · 30 s · read-heavy · 128 pool connections',
    workloadType: 'read-heavy',
    objectSizes: <int>[1048576],
    concurrentThreads: 16,
    objectCount: 512,
    durationSeconds: 30,
    maxPoolConnections: 128,
  ),
  _BenchmarkPreset(
    id: 'standard',
    label: 'Standard',
    description:
        '64 KiB + 1 MiB + 8 MiB objects · {workers} threads · 4096 object pool · 60 s · mixed · 512 pool connections',
    workloadType: 'mixed',
    objectSizes: <int>[65536, 1048576, 8388608],
    concurrentThreads: 64,
    objectCount: 4096,
    durationSeconds: 60,
    maxPoolConnections: 512,
  ),
  _BenchmarkPreset(
    id: 'throughput-stress',
    label: 'Throughput stress',
    description:
        '16 MiB + 64 MiB objects · {workers} threads · 2048 object pool · 300 s · write-heavy · 1024 pool connections · checksums off · reduced logging',
    workloadType: 'write-heavy',
    objectSizes: <int>[16777216, 67108864],
    concurrentThreads: 64,
    objectCount: 2048,
    durationSeconds: 300,
    maxPoolConnections: 1024,
    validateChecksum: false,
    reducedLogging: true,
  ),
  _BenchmarkPreset(
    id: 'iops-stress',
    label: 'IOPS stress',
    description:
        '4 KiB + 16 KiB objects · {workers} threads · 8192 object pool · 300 s · mixed · 1024 pool connections · checksums off · reduced logging',
    workloadType: 'mixed',
    objectSizes: <int>[4096, 16384],
    concurrentThreads: 64,
    objectCount: 8192,
    durationSeconds: 300,
    maxPoolConnections: 1024,
    validateChecksum: false,
    reducedLogging: true,
  ),
];

class BenchmarkWorkspace extends StatefulWidget {
  const BenchmarkWorkspace({
    super.key,
    required this.controller,
  });

  final AppController controller;

  @override
  State<BenchmarkWorkspace> createState() => _BenchmarkWorkspaceState();
}

class _BenchmarkWorkspaceState extends State<BenchmarkWorkspace> {
  final GlobalKey _resultsDialogChartExportKey = GlobalKey();
  final Map<String, TextEditingController> _fieldControllers =
      <String, TextEditingController>{};
  final Map<String, FocusNode> _fieldFocusNodes = <String, FocusNode>{};
  _BenchmarkPreviewSection _previewSection = _BenchmarkPreviewSection.latency;
  _BenchmarkLineStyle _throughputStyle = _BenchmarkLineStyle.line;
  _BenchmarkLineStyle _latencyTimeStyle = _BenchmarkLineStyle.line;
  _BenchmarkLineStyle _normalizedLatencyStyle = _BenchmarkLineStyle.line;
  _SizeChartStyle _sizeChartStyle = _SizeChartStyle.bars;
  _LatencyMetric _latencyMetric = _LatencyMetric.average;
  _NormalizationTarget _normalizationTarget = _NormalizationTarget.mib1;
  bool _byOperation = false;
  bool _overlapOperationMix = true;
  final Set<String> _enabledOperations = <String>{};

  late _BenchmarkSection _section;
  _BenchmarkMode _mode = _BenchmarkMode.performance;

  @override
  void initState() {
    super.initState();
    final run = controller.benchmarkRun;
    _section = run == null
        ? _BenchmarkSection.configure
        : const ['completed', 'stopped', 'failed'].contains(run.status)
            ? _BenchmarkSection.results
            : _BenchmarkSection.run;
  }

  AppController get controller => widget.controller;

  @override
  void dispose() {
    for (final controller in _fieldControllers.values) {
      controller.dispose();
    }
    for (final focusNode in _fieldFocusNodes.values) {
      focusNode.dispose();
    }
    super.dispose();
  }

  bool get _showConformance => controller.conformance.available;

  Widget _modeSelector() => CompactSelector<_BenchmarkMode>(
        key: const ValueKey('benchmark-mode-selector'),
        selected: _mode,
        onChanged: (value) {
          _flushBenchmarkEditors();
          setState(() => _mode = value);
        },
        options: const [
          CompactSelectorOption(
              value: _BenchmarkMode.performance,
              label: 'Performance',
              icon: Icons.speed),
          CompactSelectorOption(
              value: _BenchmarkMode.conformance,
              label: 'S3 API conformance',
              icon: Icons.fact_check_outlined),
        ],
      );

  @override
  Widget build(BuildContext context) {
    if (_showConformance && _mode == _BenchmarkMode.conformance) {
      return Padding(
        padding: const EdgeInsets.all(10),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _modeSelector(),
          const SizedBox(height: 8),
          Expanded(child: ConformanceView(controller: controller)),
        ]),
      );
    }
    if (!controller.profileCapability('benchmark')) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (_showConformance) ...[
            _modeSelector(),
            const SizedBox(height: 12),
          ],
          Text(controller.profileCapabilityReason('benchmark')),
        ]),
      );
    }
    return LayoutBuilder(builder: (context, constraints) {
      final duration = AppMotion.duration(context,
          enabled: controller.settings.enableAnimations, milliseconds: 200);
      final wide = constraints.maxWidth >= 1100 &&
          MediaQuery.textScalerOf(context).scale(14) < 22;
      final run = controller.benchmarkRun;
      final preview = controller.selectedBenchmarkRun;
      final panel = switch (_section) {
        _BenchmarkSection.configure =>
          _configPanel(context, controller.benchmarkDraft, wide),
        _BenchmarkSection.run => _dashboard(context, run, live: true),
        _BenchmarkSection.results => _dashboard(context, preview, live: false),
        _BenchmarkSection.history => BenchmarkHistoryPanel(
            controller: controller,
            onOpen: () => setState(() => _section = _BenchmarkSection.results)),
      };
      return Padding(
          padding: const EdgeInsets.all(10),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (_showConformance) ...[
              _modeSelector(),
              const SizedBox(height: 8),
            ],
            CompactSelector<_BenchmarkSection>(
                selected: _section,
                onChanged: (value) {
                  _flushBenchmarkEditors();
                  setState(() => _section = value);
                },
                options: const [
                  CompactSelectorOption(
                      value: _BenchmarkSection.configure,
                      label: 'Configure',
                      icon: Icons.tune),
                  CompactSelectorOption(
                      value: _BenchmarkSection.run,
                      label: 'Run',
                      icon: Icons.play_circle_outline),
                  CompactSelectorOption(
                      value: _BenchmarkSection.results,
                      label: 'Results',
                      icon: Icons.query_stats),
                  CompactSelectorOption(
                      value: _BenchmarkSection.history,
                      label: 'History',
                      icon: Icons.history),
                ]),
            const SizedBox(height: 8),
            if (_section == _BenchmarkSection.history &&
                controller.benchmarkHistory.isEmpty)
              _runControls(context),
            Expanded(
                child: DirectionalSwitcher(
                    replaceContent: true,
                    position: _section.index,
                    duration: duration,
                    layoutBuilder: (current, previous) =>
                        current ?? const SizedBox.shrink(),
                    child: KeyedSubtree(
                        key: ValueKey('benchmark-section-${_section.name}'),
                        child: panel))),
          ]));
    });
  }

  Widget _runControls(BuildContext context, {bool stretch = false}) {
    final run = controller.benchmarkRun;
    final starting = controller.isBusy('benchmark-start');
    final active = run != null &&
        const [
          'starting',
          'running',
          'paused',
          'pausing',
          'resuming',
          'stopping'
        ].contains(run.status);
    if (active && _section != _BenchmarkSection.run) {
      return FilledButton.icon(
          onPressed: () => setState(() => _section = _BenchmarkSection.run),
          icon: const Icon(Icons.monitor_heart_outlined),
          label: const Text('View active run'));
    }
    return Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (!active || starting)
            FilledButton.icon(
                style: stretch
                    ? FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(42))
                    : null,
                onPressed: controller.selectedProfile == null ||
                        starting ||
                        active
                    ? null
                    : () async {
                        final sizes = _fieldControllers['objectSizes'];
                        if (sizes != null && _hasInvalidObjectSizes(sizes)) {
                          return;
                        }
                        _flushBenchmarkEditors();
                        await controller.startBenchmark();
                        if (mounted &&
                            controller.benchmarkRun != null &&
                            controller.benchmarkRun != run) {
                          setState(() => _section = _BenchmarkSection.run);
                        }
                      },
                icon: starting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.play_arrow),
                label: Text(starting ? 'Starting…' : 'Start benchmark')),
          if (run?.status == 'running')
            OutlinedButton.icon(
                onPressed: controller.pauseBenchmark,
                icon: const Icon(Icons.pause),
                label: const Text('Pause')),
          if (run?.status == 'paused')
            OutlinedButton.icon(
                onPressed: controller.resumeBenchmark,
                icon: const Icon(Icons.play_circle_outline),
                label: const Text('Resume')),
          if (run != null && const ['running', 'paused'].contains(run.status))
            OutlinedButton.icon(
                onPressed: controller.stopBenchmark,
                icon: const Icon(Icons.stop),
                label: const Text('Stop')),
          if (active)
            OutlinedButton.icon(
                onPressed: starting ? null : controller.pollBenchmark,
                icon: const Icon(Icons.sync),
                label: const Text('Refresh status')),
        ]);
  }

  Widget _adaptiveFieldPair(
          {required BuildContext context,
          required Widget leading,
          required Widget trailing}) =>
      LayoutBuilder(
          builder: (context, constraints) => constraints.maxWidth < 520
              ? Column(
                  children: [leading, const SizedBox(height: 12), trailing])
              : Row(children: [
                  Expanded(child: leading),
                  const SizedBox(width: 12),
                  Expanded(child: trailing)
                ]));

  Widget _configPanel(BuildContext context, BenchmarkConfig config, bool wide) {
    final bucketOptions =
        controller.buckets.map((bucket) => bucket.name).toList();
    final isDurationMode = config.testMode == 'duration';
    const gap = SizedBox(height: 14);
    Widget group(IconData icon, String name, List<Widget> children) =>
        ExpansionTile(
            key: PageStorageKey(name),
            leading: Icon(icon),
            title: Text(name),
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(top: 6, bottom: 12),
            children: children);
    final editor = Card(
        child: VerticalEdgeFade(
            child: ListView(
                key: const PageStorageKey('benchmark-setup'),
                padding: const EdgeInsets.all(16),
                children: [
          _sectionHeader(context, Icons.storage, 'Target'),
          gap,
          _adaptiveFieldPair(
            context: context,
            leading: AppSelectField<String>(
              value: bucketOptions.contains(config.bucketName)
                  ? config.bucketName
                  : null,
              decoration: _fieldDecoration(label: 'Bucket'),
              items: bucketOptions
                  .map(
                    (bucketName) => AppSelectItem(
                      value: bucketName,
                      label: bucketName,
                    ),
                  )
                  .toList(),
              onChanged: bucketOptions.isEmpty
                  ? null
                  : (value) {
                      if (value != null) {
                        controller.updateBenchmarkDraft(
                          config.copyWith(bucketName: value),
                        );
                      }
                    },
            ),
            trailing: _textField(
              fieldKey: 'prefix',
              label: 'Prefix (optional)',
              initialValue: config.prefix,
              onChanged: (value) {
                controller.updateBenchmarkDraft(config.copyWith(prefix: value));
              },
            ),
          ),
          if (bucketOptions.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Refresh buckets in Browser first if you need a target bucket here.',
              ),
            ),
          gap,
          _sectionHeader(context, Icons.tune, 'Workload'),
          const SizedBox(height: 8),
          _presetSelector(context, config),
          gap,
          _adaptiveFieldPair(
            context: context,
            leading: AppSelectField<String>(
              key: ValueKey('benchmark-workload-${config.workloadType}'),
              value: config.workloadType,
              decoration: _fieldDecoration(label: 'Operation mix'),
              items: const [
                AppSelectItem(value: 'mixed', label: 'Mixed (PUT/GET/DELETE)'),
                AppSelectItem(value: 'write-heavy', label: 'Write-heavy'),
                AppSelectItem(value: 'read-heavy', label: 'Read-heavy'),
                AppSelectItem(value: 'delete', label: 'Delete'),
                AppSelectItem(
                    value: 'write-only', label: 'Write-only (PUT only)'),
                AppSelectItem(
                    value: 'read-only', label: 'Read-only (GET only)'),
                AppSelectItem(value: 'custom', label: 'Custom mix (%)'),
              ],
              onChanged: (value) {
                if (value != null) {
                  controller.updateBenchmarkDraft(
                      config.copyWith(workloadType: value));
                }
              },
            ),
            trailing: AppSelectField<String>(
              value: config.deleteMode,
              decoration: _fieldDecoration(label: 'Delete mode'),
              items: const [
                AppSelectItem(
                  value: 'single',
                  label: 'Single-object DELETE',
                ),
                AppSelectItem(
                  value: 'multi-object-post',
                  label: 'Multi-object delete (POST)',
                ),
              ],
              onChanged: (value) {
                if (value != null) {
                  controller.updateBenchmarkDraft(
                    config.copyWith(deleteMode: value),
                  );
                }
              },
            ),
          ),
          if (config.workloadType == 'custom') ...[
            const SizedBox(height: 8),
            _customMixCard(context, config),
          ],
          gap,
          _adaptiveFieldPair(
              context: context,
              leading: AppSelectField<String>(
                key: ValueKey('benchmark-test-mode-${config.testMode}'),
                value: config.testMode,
                decoration: _fieldDecoration(label: 'Run mode'),
                items: const [
                  AppSelectItem(value: 'duration', label: 'Duration'),
                  AppSelectItem(
                    value: 'operation-count',
                    label: 'Operation count',
                  ),
                ],
                onChanged: (value) {
                  if (value != null) {
                    controller
                        .updateBenchmarkDraft(config.copyWith(testMode: value));
                  }
                },
              ),
              trailing: isDurationMode
                  ? _numberField(
                      fieldKey: 'durationSeconds',
                      label: 'Duration (s)',
                      initialValue: config.durationSeconds,
                      onChanged: (value) => controller.updateBenchmarkDraft(
                          config.copyWith(durationSeconds: value)))
                  : _numberField(
                      fieldKey: 'operationCount',
                      label: 'Operation count',
                      initialValue: config.operationCount,
                      onChanged: (value) => controller.updateBenchmarkDraft(
                          config.copyWith(operationCount: value)))),
          gap,
          _adaptiveFieldPair(
            context: context,
            leading: _numberField(
              fieldKey: 'threads',
              label: 'Threads',
              initialValue: config.concurrentThreads,
              onChanged: (value) {
                controller.updateBenchmarkDraft(
                  config.copyWith(concurrentThreads: value),
                );
              },
            ),
            trailing: _numberField(
              fieldKey: 'datasetObjectCount',
              label: 'Object pool',
              initialValue: config.objectCount,
              onChanged: (value) {
                controller.updateBenchmarkDraft(
                  config.copyWith(objectCount: value),
                );
              },
            ),
          ),
          gap,
          TextFormField(
              key: const ValueKey('benchmark-field-objectSizes'),
              controller: _controllerFor('objectSizes',
                  config.objectSizes.map(formatBenchmarkSize).join(', ')),
              focusNode: _focusNodeFor('objectSizes'),
              decoration: const InputDecoration(
                  labelText: 'Object sizes',
                  helperText:
                      'Separate sizes with commas. Use bytes, KiB, MiB or GiB.'),
              autovalidateMode: AutovalidateMode.onUserInteraction,
              validator: (text) => _parseSizes(text ?? '') == null
                  ? 'Enter positive whole sizes, for example 64 KiB, 1 MiB.'
                  : null,
              onChanged: (text) {
                final sizes = _parseSizes(text);
                if (sizes != null) {
                  controller.updateBenchmarkDraft(
                      config.copyWith(objectSizes: sizes));
                }
              }),
          gap,
          group(Icons.speed, 'Connections, timeouts and retries', [
            _adaptiveFieldPair(
              context: context,
              leading: _numberField(
                fieldKey: 'connectTimeoutSeconds',
                label: 'Connect timeout (s)',
                initialValue: config.connectTimeoutSeconds,
                onChanged: (value) {
                  controller.updateBenchmarkDraft(
                    config.copyWith(connectTimeoutSeconds: value),
                  );
                },
              ),
              trailing: _numberField(
                fieldKey: 'readTimeoutSeconds',
                label: 'Read timeout (s)',
                initialValue: config.readTimeoutSeconds,
                onChanged: (value) {
                  controller.updateBenchmarkDraft(
                    config.copyWith(readTimeoutSeconds: value),
                  );
                },
              ),
            ),
            const SizedBox(height: 8),
            _adaptiveFieldPair(
              context: context,
              leading: _numberField(
                fieldKey: 'maxAttempts',
                label: 'Max attempts',
                initialValue: config.maxAttempts,
                onChanged: (value) {
                  controller.updateBenchmarkDraft(
                      config.copyWith(maxAttempts: value));
                },
              ),
              trailing: _numberField(
                fieldKey: 'maxPoolConnections',
                label: 'Pool',
                initialValue: config.maxPoolConnections,
                onChanged: (value) {
                  controller.updateBenchmarkDraft(
                    config.copyWith(maxPoolConnections: value),
                  );
                },
              ),
            ),
          ]),
          group(Icons.memory, 'Data generation and checksums', [
            _numberField(
              fieldKey: 'dataCacheMb',
              label: 'Data cache (MB)',
              initialValue: config.dataCacheMb,
              onChanged: (value) {
                controller
                    .updateBenchmarkDraft(config.copyWith(dataCacheMb: value));
              },
            ),
            _compactSwitchTile(
              value: config.validateChecksum,
              onChanged: (value) {
                controller.updateBenchmarkDraft(
                  config.copyWith(validateChecksum: value),
                );
              },
              title: const Text('Validate checksums'),
            ),
            _compactSwitchTile(
              value: config.randomData,
              onChanged: (value) {
                controller
                    .updateBenchmarkDraft(config.copyWith(randomData: value));
              },
              title: const Text('Use random data'),
            ),
            _compactSwitchTile(
              value: config.inMemoryData,
              onChanged: (value) {
                controller
                    .updateBenchmarkDraft(config.copyWith(inMemoryData: value));
              },
              title: const Text('Generate in-memory test data'),
            ),
          ]),
          group(Icons.description_outlined, 'Logging and output files', [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Benchmark debug mode'),
              subtitle: Text(
                controller.settings.benchmarkDebugMode
                    ? 'Enabled in Settings. Benchmark tracing will be written to the Event Log.'
                    : 'Disabled in Settings. Enable it there when you need benchmark tracing.',
              ),
            ),
            _compactSwitchTile(
              value: config.reducedLogging,
              onChanged: (value) {
                controller.updateBenchmarkDraft(
                  config.copyWith(reducedLogging: value),
                );
              },
              title: const Text('Reduce per-object logging'),
              subtitle: const Text(
                'Skips per-object success log lines. Timings and summaries still come from completed requests.',
              ),
            ),
            gap,
            _textField(
              fieldKey: 'csvOutputPath',
              label: 'CSV output',
              initialValue: config.csvOutputPath,
              onChanged: (value) {
                controller.updateBenchmarkDraft(
                    config.copyWith(csvOutputPath: value));
              },
            ),
            const SizedBox(height: 8),
            _textField(
              fieldKey: 'jsonOutputPath',
              label: 'JSON output',
              initialValue: config.jsonOutputPath,
              onChanged: (value) {
                controller.updateBenchmarkDraft(
                    config.copyWith(jsonOutputPath: value));
              },
            ),
            const SizedBox(height: 8),
            _textField(
              fieldKey: 'logFilePath',
              label: 'Log output',
              initialValue: config.logFilePath,
              onChanged: (value) {
                controller
                    .updateBenchmarkDraft(config.copyWith(logFilePath: value));
              },
            ),
          ]),
          if (!wide) ...[gap, _configSummary(context, config)]
        ])));
    if (!wide) return editor;
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Expanded(flex: 7, child: editor),
      const SizedBox(width: 10),
      Expanded(
          flex: 4,
          child: Card(
              child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [_configSummary(context, config)])))
    ]);
  }

  bool _hasInvalidObjectSizes(TextEditingController sizes) {
    if (_parseSizes(sizes.text) != null) return false;
    _focusNodeFor('objectSizes').requestFocus();
    return true;
  }

  List<int>? _parseSizes(String text) {
    final sizes = <int>[];
    for (final token in text.split(',')) {
      final match = RegExp(r'^(\d+)\s*(b|kib|mib|gib)?$')
          .firstMatch(token.trim().toLowerCase());
      if (match == null) return null;
      final n = int.tryParse(match[1]!);
      final multiplier = switch (match[2]) {
        'kib' => 1 << 10,
        'mib' => 1 << 20,
        'gib' => 1 << 30,
        _ => 1
      };
      if (n == null || n <= 0 || n > 0x7fffffffffffffff ~/ multiplier) {
        return null;
      }
      sizes.add(n * multiplier);
    }
    return sizes;
  }

  Widget _pair(BuildContext context, String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
            child: Text(label,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant))),
        const SizedBox(width: 8),
        Flexible(
            child: Text(value,
                textAlign: TextAlign.end,
                style: Theme.of(context).textTheme.labelLarge))
      ]));

  Widget _configSummary(BuildContext context, BenchmarkConfig config) {
    final theme = Theme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _sectionHeader(context, Icons.fact_check_outlined, 'Run summary'),
      const SizedBox(height: 14),
      Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12)),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
                config.bucketName.isEmpty
                    ? 'Select a bucket'
                    : config.bucketName,
                style: theme.textTheme.titleLarge),
            const SizedBox(height: 6),
            Text(
                '${controller.selectedProfile?.name ?? "No profile selected"}  ·  ${config.engineId}'),
            const SizedBox(height: 10),
            Text(config.prefix.isEmpty
                ? 'New folder for each run'
                : 'Prefix  ${config.prefix}')
          ])),
      const SizedBox(height: 10),
      _pair(
          context,
          'Stop after',
          config.testMode == 'duration'
              ? '${config.durationSeconds} seconds'
              : '${config.operationCount} operations'),
      _pair(context, 'Workers', '${config.concurrentThreads} threads'),
      _pair(context, 'Object pool', '${config.objectCount}'),
      _pair(context, 'Object sizes',
          config.objectSizes.map(formatBenchmarkSize).join(', ')),
      _pair(context, 'Data', config.randomData ? 'Random' : 'Fixed'),
      _pair(
          context,
          'Checksum validation',
          config.validateChecksum
              ? config.checksumAlgorithm.toUpperCase()
              : 'Off'),
      const Divider(height: 24),
      _sectionHeader(context, Icons.info_outline, 'Before you start'),
      const SizedBox(height: 8),
      const Text(
          'A run can write, read and delete test objects. Some objects may remain in the bucket.'),
      const SizedBox(height: 8),
      const Text(
          'Requests and storage may incur charges. Use an operation count to limit the workload.'),
      const SizedBox(height: 16),
      _runControls(context, stretch: true)
    ]);
  }

  String _unit(Object? value, String unit) =>
      value is num && value.isFinite ? '${value.toStringAsFixed(1)}$unit' : '—';

  Widget _exports(BenchmarkRun run) =>
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (final (format, icon) in [
          ('csv', Icons.table_chart_outlined),
          ('json', Icons.data_object)
        ])
          OutlinedButton.icon(
              onPressed: () =>
                  controller.exportBenchmarkResults(format, run: run),
              icon: Icon(icon, size: 17),
              label: Text('Export ${format.toUpperCase()}')),
      ]);

  Widget _identity(BuildContext context, BenchmarkRun run, Widget actions) {
    final config = run.config;
    final theme = Theme.of(context);
    final target =
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 10,
          runSpacing: 4,
          children: [
            Text(config.bucketName.isEmpty ? run.id : config.bucketName,
                style: theme.textTheme.titleLarge),
            _statusChip(context, run.status)
          ]),
      const SizedBox(height: 4),
      Text(
          [
            controller.profiles
                    .where((p) => p.id == config.profileId)
                    .firstOrNull
                    ?.name ??
                config.profileId,
            config.engineId,
            config.workloadType,
            '${config.concurrentThreads} workers',
            if (config.bucketName.isNotEmpty) run.id
          ].join('  ·  '),
          style: theme.textTheme.bodySmall),
    ]);
    return LayoutBuilder(
        builder: (context, c) => c.maxWidth < 900 ||
                MediaQuery.textScalerOf(context).scale(14) > 17
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [target, const SizedBox(height: 8), actions])
            : Row(children: [
                Expanded(child: target),
                const SizedBox(width: 8),
                Flexible(
                    child:
                        Align(alignment: Alignment.centerRight, child: actions))
              ]));
  }

  Widget _surface(Widget child) =>
      Card(child: Padding(padding: const EdgeInsets.all(14), child: child));

  Widget _dashboard(BuildContext context, BenchmarkRun? run,
      {required bool live}) {
    if (run == null) {
      return Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(live ? Icons.speed : Icons.query_stats, size: 36),
        const SizedBox(height: 12),
        Text(live ? 'No benchmark is running.' : 'No benchmark results yet.'),
        TextButton(
            onPressed: () =>
                setState(() => _section = _BenchmarkSection.configure),
            child: const Text('Configure a benchmark'))
      ]));
    }
    final summary = run.resultSummary;
    final finished =
        const {'completed', 'stopped', 'failed'}.contains(run.status);
    final details = summary?.detailMetrics;
    final measured = details?['averageBytesPerSecond'];
    final elapsed = _activeBenchmarkSeconds(run).round();
    final actions = live && !finished
        ? _runControls(context)
        : Wrap(spacing: 8, runSpacing: 8, children: [
            _exports(run),
            if (live)
              FilledButton.icon(
                  onPressed: () {
                    controller.selectBenchmarkRun(run.id);
                    setState(() => _section = _BenchmarkSection.results);
                  },
                  icon: const Icon(Icons.query_stats),
                  label: const Text('View results'))
            else
              FilledButton.icon(
                  onPressed:
                      summary == null ? null : () => _openResultsWorkspace(run),
                  icon: const Icon(Icons.open_in_full, size: 16),
                  label: const Text('Open detailed view'))
          ]);
    final metrics = [
      (live ? 'Processed' : 'Operations', '${run.processedCount}'),
      (
        'Avg throughput',
        run.processedCount == 0
            ? '—'
            : _unit(run.throughputOpsPerSecond, ' ops/s')
      ),
      if (measured == null && live)
        (
          'Estimated bandwidth',
          _unit(controller.estimatedMibsForRun(run), ' MiB/s')
        )
      else
        ('Average bandwidth · measured', _formatBytesPerSecond(measured)),
      if (live) ...[
        (
          'Avg latency',
          run.processedCount == 0 ? '—' : _unit(run.averageLatencyMs, ' ms')
        ),
        ('Retries', formatMeasuredCount(details?['retryCount']))
      ] else
        for (final p in ['p95', 'p99'])
          (
            '${p.toUpperCase()} latency',
            _unit(summary?.latencyPercentilesMs[p], ' ms')
          )
    ];
    return ListView(key: PageStorageKey((run.id, live)), children: [
      _surface(
          Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _identity(context, run, actions),
        if (live) ...[
          const SizedBox(height: 12),
          LinearProgressIndicator(
              value: (run.config.testMode == 'duration'
                      ? elapsed / math.max(1, run.config.durationSeconds)
                      : run.processedCount /
                          math.max(1, run.config.operationCount))
                  .clamp(0, 1)
                  .toDouble(),
              minHeight: 7,
              borderRadius: BorderRadius.circular(8)),
          const SizedBox(height: 6),
          Wrap(alignment: WrapAlignment.spaceBetween, spacing: 10, children: [
            Text(run.config.testMode == 'operation-count'
                ? '${run.processedCount} of ${run.config.operationCount} operations'
                : '${elapsed}s of ${run.config.durationSeconds}s'),
            if (!finished && run.config.testMode == 'duration')
              Text('${run.config.durationSeconds - elapsed}s remaining')
          ])
        ],
      ])),
      const SizedBox(height: 8),
      _surface(LayoutBuilder(builder: (context, c) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final n = (c.maxWidth / (200 * scale)).floor().clamp(1, metrics.length);
        return Wrap(runSpacing: 12, children: [
          for (final (key, value) in metrics)
            SizedBox(
                width: c.maxWidth / n,
                child: Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(key,
                              style: Theme.of(context).textTheme.bodySmall),
                          const SizedBox(height: 4),
                          Text(value,
                              style: Theme.of(context).textTheme.titleLarge)
                        ])))
        ]);
      })),
      const SizedBox(height: 8),
      if (summary != null) ...[
        LayoutBuilder(builder: (context, c) {
          final chart = _surface(_overviewChart(context, summary));
          final info = _surface(live
              ? _activity(context, summary)
              : Column(children: [
                  _sectionHeader(
                      context, Icons.fact_check_outlined, 'Run summary'),
                  _pair(context, 'Peak throughput',
                      _unit(details?['peakOpsPerSecond'], ' ops/s')),
                  _pair(context, 'Median latency',
                      _unit(summary.latencyPercentilesMs['p50'], ' ms')),
                  _pair(
                      context,
                      'Checksums passed',
                      formatMeasuredCount(
                          summary.checksumStats['validated_success'] ??
                              details?['checksumValidated'])),
                  if ((summary.checksumStats['validated_failure'] ?? 0) > 0)
                    _pair(context, 'Checksum failures',
                        '${summary.checksumStats['validated_failure']}'),
                  _pair(context, 'Retries',
                      formatMeasuredCount(details?['retryCount'])),
                  _pair(context, 'Errors',
                      formatMeasuredCount(details?['errorCount'])),
                ]));
          return c.maxWidth >= 940 &&
                  MediaQuery.textScalerOf(context).scale(14) < 18
              ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(flex: 7, child: chart),
                  const SizedBox(width: 8),
                  Expanded(flex: 3, child: info)
                ])
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [chart, const SizedBox(height: 8), info]);
        }),
        const SizedBox(height: 8),
        if (!live)
          _surface(summary.operationDetails.isEmpty
              ? _activity(context, summary)
              : _operationDetailSection(context, summary)),
      ] else
        _surface(Text(finished
            ? 'This run did not return a summary.'
            : 'Waiting for the first sample…')),
      const SizedBox(height: 8),
      if (live)
        _surface(Column(children: [
          _sectionHeader(context, Icons.terminal, 'Live log'),
          const SizedBox(height: 8),
          SizedBox(height: 138, child: _liveLogView(context, run))
        ]))
      else
        ExpansionTile(title: const Text('Run log'), children: [
          SizedBox(height: 200, child: _liveLogView(context, run))
        ]),
      if (live || summary == null)
        ExpansionTile(title: const Text('Output files'), children: [
          for (final entry in _outputFileEntries(run))
            _outputFileTile(context, entry.key, entry.value),
          if (!finished && live) _exports(run)
        ]),
    ]);
  }

  Widget _activity(BuildContext context, BenchmarkResultSummary summary) {
    final counts = summary.operationsByType;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _sectionHeader(context, Icons.pie_chart_outline, 'Operation mix'),
      const SizedBox(height: 14),
      if (counts.isEmpty)
        const Text('No operation counts yet.')
      else ...[
        ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Row(children: [
              for (final e in counts.entries)
                if (e.value > 0)
                  Expanded(
                      flex: e.value,
                      child: Container(height: 10, color: _seriesColor(e.key)))
            ])),
        const SizedBox(height: 8),
        for (final e in counts.entries)
          _pair(context, e.key,
              '${e.value}${summary.totalOperations > 0 ? "   ${(100 * e.value / summary.totalOperations).toStringAsFixed(1)}%" : ""}'),
      ],
      if (summary.checksumStats['validated_success'] != null)
        _pair(context, 'Checksums passed',
            '${summary.checksumStats['validated_success']}'),
      if ((summary.checksumStats['validated_failure'] ?? 0) > 0)
        _pair(context, 'Checksum failures',
            '${summary.checksumStats['validated_failure']}'),
    ]);
  }

  Widget _overviewChart(BuildContext context, BenchmarkResultSummary summary) {
    final theme = Theme.of(context);
    final split = _hasBreakdown(summary);
    final hasTotal =
        summary.throughputSeries.any((p) => p['opsPerSecond'] is num);
    final byOp = split && (_byOperation || !hasTotal);
    final series =
        byOp ? _operationSeries(summary, all: true) : _combinedSeries(summary);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Wrap(
          spacing: 12,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('Throughput · ops/s', style: theme.textTheme.titleMedium),
            if (split && hasTotal)
              Wrap(spacing: 6, children: [
                for (final op in [false, true])
                  ChoiceChip(
                      label: Text(op ? 'By operation' : 'Combined'),
                      selected: op == byOp,
                      onSelected: (_) => setState(() => _byOperation = op))
              ])
          ]),
      if (byOp)
        Wrap(spacing: 14, children: [
          for (final s in series)
            Text(s.id,
                style: theme.textTheme.labelLarge?.copyWith(color: s.color))
        ]),
      const SizedBox(height: 8),
      SizedBox(
          height: 164,
          child: series.every((s) => s.points.isEmpty)
              ? const Center(child: Text('No throughput samples yet.'))
              : RepaintBoundary(
                  child: CustomPaint(
                      painter: _LineChartPainter(
                          series: series,
                          textColor: theme.colorScheme.onSurface,
                          gridColor: theme.colorScheme.outlineVariant,
                          area: !byOp,
                          suffix: ' ops/s',
                          smooth:
                              controller.settings.benchmarkChartSmoothing)))),
    ]);
  }

  /// Terminal-styled live log that sticks to the newest entries.
  Widget _liveLogView(BuildContext context, BenchmarkRun run) {
    final terminal = AppTerminalColors.of(context);
    final background = terminal.background;
    final foreground = terminal.foreground;
    final logStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
          color: foreground,
          fontFamily: 'Menlo',
          fontFamilyFallback: const <String>[
            'Consolas',
            'Roboto Mono',
            'monospace',
          ],
          fontWeight: FontWeight.w500,
          fontSize: 12,
          height: 1.5,
        );
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: background,
        border: Border.all(color: terminal.border),
      ),
      child: run.liveLog.isEmpty
          ? Center(
              child: Text(
                'Waiting for benchmark log output...',
                style: logStyle?.copyWith(
                  color: terminal.muted,
                ),
              ),
            )
          : ListView.builder(
              reverse: true,
              primary: false,
              itemCount: run.liveLog.length,
              itemBuilder: (_, i) => Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(run.liveLog[run.liveLog.length - 1 - i],
                      style: logStyle))),
    );
  }

  /// Parent directory of [path] using whichever separator the path uses.
  String _parentDirectory(String path) {
    final splitIndex = path.lastIndexOf(RegExp(r'[/\\]'));
    if (splitIndex <= 0) {
      return path;
    }
    return path.substring(0, splitIndex);
  }

  Widget _sectionHeader(BuildContext context, IconData icon, String title) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: theme.colorScheme.primaryContainer.withValues(alpha: 0.55),
          ),
          child: Icon(icon, size: 16, color: theme.colorScheme.primary),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            style: theme.textTheme.titleMedium,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  Widget _statusChip(BuildContext context, String status) {
    final scheme = Theme.of(context).colorScheme;
    // Light shades keep the label readable on dark surfaces; darker shades
    // keep AA contrast on the light tinted chip background.
    final dark = scheme.brightness == Brightness.dark;
    Color tone(MaterialColor c) => dark ? c.shade300 : c.shade800;
    final (color, icon) = switch (status) {
      'starting' => (scheme.primary, Icons.hourglass_top),
      'running' => (tone(Colors.green), Icons.play_circle_filled),
      'paused' => (tone(Colors.orange), Icons.pause_circle_filled),
      'stopped' => (scheme.error, Icons.stop_circle),
      'completed' => (tone(Colors.green), Icons.check_circle),
      'failed' => (scheme.error, Icons.error_outline),
      _ => (scheme.onSurfaceVariant, Icons.circle_outlined),
    };
    final labelStyle = Theme.of(context).textTheme.labelSmall?.copyWith(
          color: color,
          fontWeight: FontWeight.w600,
        );
    return Chip(
      avatar: Icon(icon, color: color, size: 14),
      label: Text(status, style: labelStyle),
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      side: BorderSide.none,
      backgroundColor: color.withValues(alpha: 0.1),
    );
  }

  Widget _metricCard(
    BuildContext context,
    String title,
    String value, {
    IconData icon = Icons.insights_outlined,
  }) {
    final theme = Theme.of(context);
    return Container(
      width: 180,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: theme.colorScheme.surface,
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.8),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              color: theme.colorScheme.primaryContainer.withValues(alpha: 0.55),
            ),
            child: Icon(icon, size: 16, color: theme.colorScheme.primary),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.labelMedium),
                const SizedBox(height: 1),
                Text(
                  value,
                  style: theme.textTheme.titleMedium,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _previewSectionContent(
    BuildContext context,
    BenchmarkResultSummary summary,
    BoxConstraints constraints,
  ) {
    return switch (_previewSection) {
      _BenchmarkPreviewSection.metrics ||
      _BenchmarkPreviewSection.files =>
        throw StateError('Expected chart'),
      _BenchmarkPreviewSection.latency =>
        _latencyPreview(context, summary, constraints.maxWidth),
      _BenchmarkPreviewSection.operations =>
        _operationsPreview(context, summary, constraints.maxWidth),
      _BenchmarkPreviewSection.throughput =>
        _throughputPreview(context, summary, constraints),
      _BenchmarkPreviewSection.latencyOverTime =>
        _latencyOverTimePreview(context, summary, constraints),
      _BenchmarkPreviewSection.normalizedLatency =>
        _normalizedLatencyPreview(context, summary, constraints),
      _BenchmarkPreviewSection.sizes =>
        _sizePreview(context, summary, constraints.maxWidth),
      _BenchmarkPreviewSection.checksums =>
        _checksumPreview(context, summary, constraints),
    };
  }

  Future<void> _openResultsWorkspace(BenchmarkRun run) async {
    if (!mounted || run.resultSummary == null) return;
    _enabledOperations.clear();
    _previewSection = _BenchmarkPreviewSection.latency;
    await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
            builder: (context, updateUi) => Dialog(
                insetPadding: const EdgeInsets.all(12),
                clipBehavior: Clip.antiAlias,
                constraints: const BoxConstraints(maxWidth: 1500),
                child: ControllerContentFrame(
                    controller: controller,
                    signature: () =>
                        (controller.settings, _liveBenchmarkRun(run)),
                    builder: (context) {
                      final selected = _liveBenchmarkRun(run) ?? run;
                      final summary = selected.resultSummary;
                      if (summary == null) {
                        return const Center(
                            child: Text('Waiting for summary data…'));
                      }
                      _syncOperationFilter(_availableOperations(summary));
                      return _detailLayout(
                          context, selected, summary, updateUi);
                    }))));
  }

  Widget _detailLayout(BuildContext context, BenchmarkRun run,
      BenchmarkResultSummary summary, StateSetter updateUi) {
    final theme = Theme.of(context);
    final config = run.config;
    final start = run.startedAt.toLocal();
    final locale = MaterialLocalizations.of(context);
    final profile =
        controller.profiles.where((p) => p.id == config.profileId).firstOrNull;
    final elapsed = run.activeElapsedSeconds?.toStringAsFixed(1);
    final partial = const {'stopped', 'failed'}.contains(run.status);
    void select(_BenchmarkPreviewSection value) =>
        updateUi(() => _previewSection = value);
    final info = [
      profile?.name ?? config.profileId,
      config.engineId,
      '${config.concurrentThreads} workers',
      locale.formatMediumDate(start),
      locale.formatTimeOfDay(TimeOfDay.fromDateTime(start)),
      if (elapsed != null) '$elapsed s active',
    ].join('  ·  ');
    return LayoutBuilder(builder: (context, bounds) {
      final wide = bounds.maxWidth >= 980 &&
          MediaQuery.textScalerOf(context).scale(14) < 19 &&
          bounds.maxHeight > 520;
      final navigation = wide
          ? SizedBox(
              width: 218,
              child: ListView(
                  primary: false,
                  padding: const EdgeInsets.all(10),
                  children: [
                    for (final section in _BenchmarkPreviewSection.values) ...[
                      if (section == _BenchmarkPreviewSection.metrics)
                        const Divider(height: 24),
                      ListTile(
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(9)),
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 10),
                          horizontalTitleGap: 8,
                          minLeadingWidth: 20,
                          selected: section == _previewSection,
                          selectedTileColor: theme.colorScheme.primaryContainer,
                          selectedColor: theme.colorScheme.onPrimaryContainer,
                          leading: Icon(_previewIcon(section), size: 18),
                          title: Text(_previewLabel(section),
                              style: theme.textTheme.labelLarge),
                          onTap: () => select(section)),
                    ]
                  ]))
          : CompactSelector<_BenchmarkPreviewSection>(
              dense: true,
              selected: _previewSection,
              onChanged: select,
              options: [
                  for (final s in _BenchmarkPreviewSection.values)
                    CompactSelectorOption(
                        value: s,
                        label: _previewLabel(s),
                        icon: _previewIcon(s))
                ]);
      final body = switch (_previewSection) {
        _BenchmarkPreviewSection.metrics =>
          _resultsMetricsTab(context, run, summary),
        _BenchmarkPreviewSection.files => _resultsFilesTab(context, run, wide),
        _ => LayoutBuilder(
            builder: (context, c) => SingleChildScrollView(
                key: ValueKey(_previewSection),
                padding: const EdgeInsets.all(16),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!wide) ...[
                        Text(info),
                        const SizedBox(height: 8),
                        _exports(run),
                        const SizedBox(height: 12)
                      ],
                      if (partial)
                        Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Text('Partial run · ${run.status}',
                                style: theme.textTheme.titleMedium?.copyWith(
                                    color: theme.colorScheme.error))),
                      Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          spacing: 10,
                          runSpacing: 8,
                          children: [
                            _previewControls(context, summary,
                                updateUi: updateUi),
                            OutlinedButton.icon(
                                onPressed: () => _exportPreviewImage(run,
                                    exportKey: _resultsDialogChartExportKey),
                                icon:
                                    const Icon(Icons.image_outlined, size: 16),
                                label: const Text('Export PNG'))
                          ]),
                      const SizedBox(height: 10),
                      RepaintBoundary(
                          key: _resultsDialogChartExportKey,
                          child: ColoredBox(
                              color: theme.colorScheme.surface,
                              child: Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        Text(
                                            '${config.bucketName}  ·  ${config.engineId}  ·  ${locale.formatShortDate(start)}  ·  ${config.workloadType}  ·  ${config.objectSizes.map(formatBenchmarkSize).join(", ")}',
                                            style: theme.textTheme.bodySmall),
                                        const SizedBox(height: 10),
                                        _previewSectionContent(
                                            context,
                                            summary,
                                            BoxConstraints(
                                                maxWidth: math.max(
                                                    0, c.maxWidth - 56),
                                                maxHeight: math.max(
                                                    300, c.maxHeight - 170)))
                                      ])))),
                    ])))
      };
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 10, 12),
            child: Row(children: [
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    Text(
                        config.bucketName.isEmpty
                            ? 'Benchmark results'
                            : config.bucketName,
                        style: theme.textTheme.titleLarge,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    if (wide) Text(info, style: theme.textTheme.bodySmall)
                  ])),
              if (wide) ...[
                _statusChip(context, run.status),
                const SizedBox(width: 12),
                _exports(run)
              ],
              IconButton(
                  tooltip: 'Close',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close))
            ])),
        const Divider(height: 1),
        if (!wide) navigation,
        Expanded(
            child:
                Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (wide) ...[navigation, const VerticalDivider(width: 1)],
          Expanded(
              child: KeyedSubtree(key: ValueKey(_previewSection), child: body))
        ]))
      ]);
    });
  }

  BenchmarkRun? _liveBenchmarkRun(BenchmarkRun? run) {
    if (run == null) {
      return controller.selectedBenchmarkRun;
    }
    if (controller.benchmarkRun?.id == run.id) {
      return controller.benchmarkRun;
    }
    for (final entry in controller.benchmarkHistory) {
      if (entry.id == run.id) {
        return entry;
      }
    }
    return run;
  }

  Widget _resultsMetricsTab(
    BuildContext context,
    BenchmarkRun? run,
    BenchmarkResultSummary summary,
  ) {
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        _detailedMetricsSection(context, run, summary),
        const SizedBox(height: 16),
        _operationDetailSection(context, summary),
        const SizedBox(height: 16),
        _sizeDetailSection(context, summary),
        const SizedBox(height: 16),
        _sampleWindowSection(context, summary),
      ],
    );
  }

  Widget _resultsFilesTab(BuildContext context, BenchmarkRun run, bool wide) {
    final entries = _outputFileEntries(run)
        .where((entry) => entry.value.trim().isNotEmpty)
        .toList();
    return ListView(padding: const EdgeInsets.all(18), children: [
      _sectionHeader(context, Icons.folder_outlined, 'Output files'),
      const SizedBox(height: 10),
      SelectableText(run.id),
      const SizedBox(height: 12),
      Wrap(spacing: 8, runSpacing: 8, children: [
        if (entries.isNotEmpty)
          OutlinedButton.icon(
              onPressed: () =>
                  controller.openPath(_parentDirectory(entries.first.value)),
              icon: const Icon(Icons.folder_open),
              label: const Text('Open results folder')),
        if (!wide) _exports(run)
      ]),
      const SizedBox(height: 16),
      if (entries.isEmpty) const Text('No output files available yet.'),
      for (final entry in entries)
        _outputFileTile(context, entry.key, entry.value),
    ]);
  }

  Widget _outputFileTile(BuildContext context, String label, String path) {
    if (path.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: _surface(
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 4),
          SelectableText(path),
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: [
            OutlinedButton.icon(
                onPressed: () => controller.openPath(path),
                icon: const Icon(Icons.open_in_new, size: 16),
                label: const Text('Open file')),
            OutlinedButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: path));
                  if (context.mounted) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                        const SnackBar(content: Text('Path copied.')));
                  }
                },
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('Copy path')),
            OutlinedButton.icon(
                onPressed: () =>
                    controller.openPath(path, revealInFolder: true),
                icon: const Icon(Icons.folder_open, size: 16),
                label: const Text('Show in folder')),
          ]),
        ])));
  }

  Widget _detailedMetricsSection(
    BuildContext context,
    BenchmarkRun? run,
    BenchmarkResultSummary summary,
  ) {
    final detailMetrics = summary.detailMetrics;
    final cards = <MapEntry<String, String>>[
      MapEntry(
        'Sample windows',
        detailMetrics['sampleCount'] is num &&
                detailMetrics['sampleWindowSeconds'] is num
            ? '${detailMetrics['sampleCount']} × ${detailMetrics['sampleWindowSeconds']} s'
            : '—',
      ),
      MapEntry(
        'Average bandwidth',
        _formatBytesPerSecond(detailMetrics['averageBytesPerSecond']),
      ),
      MapEntry(
        'Peak bandwidth',
        _formatBytesPerSecond(detailMetrics['peakBytesPerSecond']),
      ),
      MapEntry(
        'Retries',
        formatMeasuredCount(detailMetrics['retryCount']),
      ),
      MapEntry(
        'Checksum validated',
        formatMeasuredCount(detailMetrics['checksumValidated']),
      ),
      MapEntry(
        'Object sizes',
        run == null
            ? '${summary.sizeLatencyBuckets.length} tracked'
            : run.config.objectSizes.map(formatBenchmarkSize).join(', '),
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Detailed metrics',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'A dash indicates a measurement this run did not report.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: cards
              .map(
                (entry) => _metricCard(
                  context,
                  entry.key,
                  entry.value,
                  icon: switch (entry.key) {
                    'Sample windows' => Icons.grid_view_outlined,
                    'Average bandwidth' => Icons.swap_vert,
                    'Peak bandwidth' => Icons.trending_up,
                    'Retries' => Icons.refresh,
                    'Checksum validated' => Icons.verified_outlined,
                    'Object sizes' => Icons.straighten_outlined,
                    _ => Icons.insights_outlined,
                  },
                ),
              )
              .toList(),
        ),
      ],
    );
  }

  Widget _operationDetailSection(
    BuildContext context,
    BenchmarkResultSummary summary,
  ) {
    final operationDetails = summary.operationDetails;
    if (operationDetails.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Operations', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Per-operation counts, throughput, and latency percentiles.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        LayoutBuilder(
            builder: (context, bounds) => SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: ConstrainedBox(
                      constraints: BoxConstraints(minWidth: bounds.maxWidth),
                      child: DataTable(
                        columnSpacing: 28,
                        horizontalMargin: 12,
                        columns: const [
                          DataColumn(label: Text('Op')),
                          DataColumn(label: Text('Count')),
                          DataColumn(label: Text('Share')),
                          DataColumn(label: Text('Avg ops/s')),
                          DataColumn(label: Text('Peak ops/s')),
                          DataColumn(label: Text('Avg latency')),
                          DataColumn(label: Text('P50')),
                          DataColumn(label: Text('P95')),
                          DataColumn(label: Text('P99')),
                        ],
                        rows: operationDetails
                            .map(
                              (detail) => DataRow(
                                cells: [
                                  DataCell(
                                      Text('${detail['operation'] ?? '-'}')),
                                  DataCell(Text(
                                      formatMeasuredCount(detail['count']))),
                                  DataCell(
                                    Text(_unit(detail['sharePct'], '%')),
                                  ),
                                  DataCell(
                                    Text(formatMeasuredMetric(
                                        detail['avgOpsPerSecond'],
                                        decimals: 1)),
                                  ),
                                  DataCell(
                                    Text(_unit(detail['peakOpsPerSecond'], '')),
                                  ),
                                  DataCell(Text(
                                      _unit(detail['avgLatencyMs'], ' ms'))),
                                  DataCell(Text(
                                      _unit(detail['p50LatencyMs'], ' ms'))),
                                  DataCell(Text(
                                      _unit(detail['p95LatencyMs'], ' ms'))),
                                  DataCell(Text(
                                      _unit(detail['p99LatencyMs'], ' ms'))),
                                ],
                              ),
                            )
                            .toList(),
                      )),
                )),
      ],
    );
  }

  Widget _sizeDetailSection(
    BuildContext context,
    BenchmarkResultSummary summary,
  ) {
    if (summary.sizeLatencyBuckets.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Size bucket detail',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Latency spread by object size with counts and percentile bands.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            columns: const [
              DataColumn(label: Text('Size')),
              DataColumn(label: Text('Count')),
              DataColumn(label: Text('Avg')),
              DataColumn(label: Text('P50')),
              DataColumn(label: Text('P95')),
              DataColumn(label: Text('P99')),
            ],
            rows: summary.sizeLatencyBuckets
                .map(
                  (bucket) => DataRow(
                    cells: [
                      DataCell(Text(formatBenchmarkSize(
                          (bucket['sizeBytes'] as num?)?.toInt() ?? 0))),
                      DataCell(Text(formatMeasuredCount(bucket['count']))),
                      DataCell(Text(_unit(bucket['avgLatencyMs'], ' ms'))),
                      DataCell(Text(_unit(bucket['p50LatencyMs'], ' ms'))),
                      DataCell(Text(_unit(bucket['p95LatencyMs'], ' ms'))),
                      DataCell(Text(_unit(bucket['p99LatencyMs'], ' ms'))),
                    ],
                  ),
                )
                .toList(),
          ),
        ),
      ],
    );
  }

  Widget _sampleWindowSection(
    BuildContext context,
    BenchmarkResultSummary summary,
  ) {
    if (summary.throughputSeries.isEmpty) {
      return const SizedBox.shrink();
    }
    final windows = summary.throughputSeries.length > 10
        ? summary.throughputSeries.sublist(summary.throughputSeries.length - 10)
        : summary.throughputSeries;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Recent sample windows',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Latest benchmark windows with throughput, bandwidth, and latency.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            columns: const [
              DataColumn(label: Text('Window')),
              DataColumn(label: Text('Ops/s')),
              DataColumn(label: Text('Bandwidth')),
              DataColumn(label: Text('Avg latency')),
              DataColumn(label: Text('P95 latency')),
              DataColumn(label: Text('Ops mix')),
            ],
            rows: windows
                .map(
                  (window) => DataRow(
                    cells: [
                      DataCell(Text(_pointLabel(window))),
                      DataCell(
                          Text(formatMeasuredCount(window['opsPerSecond']))),
                      DataCell(
                        Text(_formatBytesPerSecond(window['bytesPerSecond'])),
                      ),
                      DataCell(Text(_unit(window['averageLatencyMs'], ' ms'))),
                      DataCell(Text(_unit(window['p95LatencyMs'], ' ms'))),
                      DataCell(Text(_formatOperationMix(window['operations']))),
                    ],
                  ),
                )
                .toList(),
          ),
        ),
      ],
    );
  }

  Widget _previewControls(
    BuildContext context,
    BenchmarkResultSummary summary, {
    required StateSetter updateUi,
  }) {
    final operations = _availableOperations(summary);
    final enabledOperations = _enabledOperationsFor(summary);
    final showOperations = operations.isNotEmpty &&
        !const {
          _BenchmarkPreviewSection.checksums,
          _BenchmarkPreviewSection.sizes
        }.contains(_previewSection) &&
        (_previewSection != _BenchmarkPreviewSection.throughput ||
            _hasBreakdown(summary));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showOperations)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilterChip(
                selected: enabledOperations.length == operations.length,
                label: const Text('All ops'),
                onSelected: (_) {
                  updateUi(() {
                    _enabledOperations.clear();
                  });
                },
              ),
              ...operations.map(
                (operation) => FilterChip(
                  selected: enabledOperations.contains(operation),
                  label: Text(operation),
                  onSelected: (selected) {
                    updateUi(() {
                      if (_enabledOperations.isEmpty) {
                        _enabledOperations.addAll(operations);
                      }
                      if (selected) {
                        _enabledOperations.add(operation);
                      } else {
                        _enabledOperations.remove(operation);
                      }
                      if (_enabledOperations.length == operations.length) {
                        _enabledOperations.clear();
                      }
                    });
                  },
                ),
              ),
            ],
          ),
        if (showOperations) const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            switch (_previewSection) {
              _BenchmarkPreviewSection.operations => _choiceMenu<String>(
                  context,
                  label: 'Display',
                  currentLabel: _overlapOperationMix ? 'Overlap' : 'Split',
                  values: const <String>['Overlap', 'Split'],
                  onSelected: (value) {
                    updateUi(() {
                      _overlapOperationMix = value == 'Overlap';
                    });
                  },
                ),
              _BenchmarkPreviewSection.throughput =>
                _choiceMenu<_BenchmarkLineStyle>(
                  context,
                  label: 'Style',
                  currentLabel: _lineStyleLabel(_throughputStyle),
                  values: _BenchmarkLineStyle.values,
                  itemLabel: _lineStyleLabel,
                  onSelected: (value) {
                    updateUi(() {
                      _throughputStyle = value;
                    });
                  },
                ),
              _BenchmarkPreviewSection.latencyOverTime =>
                _choiceMenu<_BenchmarkLineStyle>(
                  context,
                  label: 'Style',
                  currentLabel: _lineStyleLabel(_latencyTimeStyle),
                  values: _BenchmarkLineStyle.values,
                  itemLabel: _lineStyleLabel,
                  onSelected: (value) {
                    updateUi(() {
                      _latencyTimeStyle = value;
                    });
                  },
                ),
              _BenchmarkPreviewSection.normalizedLatency =>
                _choiceMenu<_NormalizationTarget>(
                  context,
                  label: 'Normalize',
                  currentLabel: _normalizationLabel(_normalizationTarget),
                  values: _NormalizationTarget.values,
                  itemLabel: _normalizationLabel,
                  onSelected: (value) {
                    updateUi(() {
                      _normalizationTarget = value;
                    });
                  },
                ),
              _BenchmarkPreviewSection.sizes => _choiceMenu<_LatencyMetric>(
                  context,
                  label: 'Metric',
                  currentLabel: _latencyMetricLabel(_latencyMetric),
                  values: _LatencyMetric.values,
                  itemLabel: _latencyMetricLabel,
                  onSelected: (value) {
                    updateUi(() {
                      _latencyMetric = value;
                    });
                  },
                ),
              _ => const SizedBox.shrink(),
            },
            if (_previewSection == _BenchmarkPreviewSection.normalizedLatency)
              _choiceMenu<_BenchmarkLineStyle>(
                context,
                label: 'Style',
                currentLabel: _lineStyleLabel(_normalizedLatencyStyle),
                values: _BenchmarkLineStyle.values,
                itemLabel: _lineStyleLabel,
                onSelected: (value) {
                  updateUi(() {
                    _normalizedLatencyStyle = value;
                  });
                },
              ),
            if (_previewSection == _BenchmarkPreviewSection.sizes)
              _choiceMenu<_SizeChartStyle>(
                context,
                label: 'Chart',
                currentLabel: _sizeChartStyleLabel(_sizeChartStyle),
                values: _SizeChartStyle.values,
                itemLabel: _sizeChartStyleLabel,
                onSelected: (value) {
                  updateUi(() {
                    _sizeChartStyle = value;
                  });
                },
              ),
          ],
        ),
      ],
    );
  }

  Widget _latencyPreview(BuildContext context, BenchmarkResultSummary summary,
          double maxWidth) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        BenchmarkPercentiles(
            summary: summary, operations: _enabledOperationsFor(summary)),
        _WindowTrends(samples: summary.throughputSeries),
      ]);

  Widget _operationsPreview(
    BuildContext context,
    BenchmarkResultSummary summary,
    double maxWidth,
  ) {
    final series = _operationSeries(summary);
    if (_overlapOperationMix) {
      return _timeSeriesSection(
        context,
        title: 'Operation mix over time',
        subtitle:
            'Line chart view of the operation blend for each sample window.',
        series: series,
        chartHeight: 300,
        style: _BenchmarkLineStyle.line,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Operation mix over time',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Split view keeps each operation in its own chart for easier comparisons.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        ...series.map(
          (entry) => Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: _timeSeriesSection(
              context,
              title: entry.id,
              subtitle: 'Operations per second',
              series: <_ChartSeries>[entry],
              chartHeight: 180,
              style: _BenchmarkLineStyle.line,
            ),
          ),
        ),
      ],
    );
  }

  Widget _throughputPreview(
    BuildContext context,
    BenchmarkResultSummary summary,
    BoxConstraints constraints,
  ) {
    return _timeSeriesSection(
      context,
      title: 'Throughput over time',
      subtitle: _hasBreakdown(summary)
          ? 'Completed operations per second by operation.'
          : 'Total completed operations per second.',
      series: _hasBreakdown(summary)
          ? _operationSeries(summary)
          : _combinedSeries(summary),
      chartHeight: math.max(260, constraints.maxHeight - 80),
      style: _throughputStyle,
    );
  }

  Widget _latencyOverTimePreview(
    BuildContext context,
    BenchmarkResultSummary summary,
    BoxConstraints constraints,
  ) {
    return _timeSeriesSection(
      context,
      title: 'Latency over time',
      subtitle: 'Latency of every recorded request over benchmark time.',
      series: _latencyTimeSeries(summary),
      chartHeight: math.max(260, constraints.maxHeight - 80),
      style: _latencyTimeStyle,
      suffix: ' ms',
      pointSpacing: 14,
    );
  }

  Widget _normalizedLatencyPreview(
    BuildContext context,
    BenchmarkResultSummary summary,
    BoxConstraints constraints,
  ) {
    return _timeSeriesSection(
      context,
      title: 'Normalized latency over time',
      subtitle:
          'Estimated latency at ${_normalizationLabel(_normalizationTarget)} assuming linear scaling with ${summary.latencyTimeline.isNotEmpty ? "each request’s object size" : "the mean size of the reported buckets"}.',
      series: _normalizedLatencySeries(summary),
      chartHeight: math.max(260, constraints.maxHeight - 80),
      style: _normalizedLatencyStyle,
      suffix: ' ms',
      pointSpacing: 14,
    );
  }

  Widget _sizePreview(
    BuildContext context,
    BenchmarkResultSummary summary,
    double maxWidth,
  ) {
    final field = sizeLatencyField(_latencyMetric.name);
    final entries = summary.sizeLatencyBuckets
        .where((item) => item[field] is num)
        .map((item) => MapEntry(
            formatBenchmarkSize((item['sizeBytes'] as num?)?.toInt() ?? 0),
            (item[field] as num).toDouble()))
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Latency by object size',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Switch between average, p50, p95, and p99 and choose bars or a line chart.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        if (entries.isEmpty)
          const Text('No samples for this measurement.')
        else if (_sizeChartStyle == _SizeChartStyle.bars)
          SizedBox(
            height: 320,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: math.max(maxWidth, entries.length * 120),
                child: _barsForEntries(
                  context,
                  title: _latencyMetricLabel(_latencyMetric),
                  entries: entries,
                  suffix: ' ms',
                ),
              ),
            ),
          )
        else
          _timeSeriesSection(
            context,
            title: 'Latency by size',
            subtitle: _latencyMetricLabel(_latencyMetric),
            series: <_ChartSeries>[
              _ChartSeries(
                id: _latencyMetricLabel(_latencyMetric),
                color: Theme.of(context).colorScheme.primary,
                points: entries
                    .map((entry) =>
                        _ChartPoint(label: entry.key, value: entry.value))
                    .toList(),
              ),
            ],
            chartHeight: 300,
            style: _BenchmarkLineStyle.line,
            suffix: ' ms',
          ),
      ],
    );
  }

  Widget _checksumPreview(
    BuildContext context,
    BenchmarkResultSummary summary,
    BoxConstraints constraints,
  ) {
    final stats = summary.checksumStats.entries
        .where((entry) => entry.value > 0)
        .toList();
    if (stats.isEmpty) {
      return const Center(child: Text('No checksum statistics available.'));
    }
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final colors = [
      for (final stat in stats)
        switch (stat.key) {
          'validated_success' => scheme.primary,
          'validated_failure' => scheme.error,
          'not_used' => scheme.outline,
          _ => scheme.tertiary
        }
    ];
    final total = stats.fold<int>(0, (current, entry) => current + entry.value);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Checksum outcomes',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Share of checksum validation results across the run.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 28,
          runSpacing: 24,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: math.min(constraints.maxWidth * 0.45, 240),
              height: 240,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CustomPaint(
                    painter: _PieChartPainter(
                      sections: List<_PieSection>.generate(
                        stats.length,
                        (index) => _PieSection(
                          value: stats[index].value.toDouble(),
                          color: colors[index % colors.length],
                        ),
                      ),
                    ),
                  ),
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '$total',
                          style: textTheme.headlineSmall,
                        ),
                        Text(
                          'operations',
                          style: textTheme.labelMedium,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 240, maxWidth: 380),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: List<Widget>.generate(
                  stats.length,
                  (index) {
                    final share =
                        total == 0 ? 0.0 : stats[index].value / total * 100;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          color: colors[index % colors.length]
                              .withValues(alpha: 0.08),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 12,
                              height: 12,
                              decoration: BoxDecoration(
                                color: colors[index % colors.length],
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                stats[index].key.replaceAll('_', ' '),
                                style: textTheme.bodyMedium,
                              ),
                            ),
                            Text(
                              '${stats[index].value}',
                              style: textTheme.labelLarge,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '${share.toStringAsFixed(1)}%',
                              style: textTheme.labelMedium,
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _timeSeriesSection(
    BuildContext context, {
    required String title,
    required String subtitle,
    required List<_ChartSeries> series,
    required double chartHeight,
    required _BenchmarkLineStyle style,
    String suffix = ' ops/s',
    double pointSpacing = 64,
  }) {
    if (series.isEmpty || series.every((entry) => entry.points.isEmpty)) {
      return Center(child: Text('No data available for $title.'));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: series
              .map(
                (entry) => Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    color: entry.color.withValues(alpha: 0.10),
                    border: Border.all(
                      color: entry.color.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 9,
                        height: 9,
                        decoration: BoxDecoration(
                          color: entry.color,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        entry.id,
                        style: Theme.of(context)
                            .textTheme
                            .labelMedium
                            ?.copyWith(
                              color: Theme.of(context).colorScheme.onSurface,
                            ),
                      ),
                    ],
                  ),
                ),
              )
              .toList(),
        ),
        const SizedBox(height: 8),
        Text(
          _timeAxisSummary(series),
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final maxPoints = series.fold<int>(
              0,
              (current, entry) =>
                  entry.points.length > current ? entry.points.length : current,
            );
            final chartWidth = math
                .max(constraints.maxWidth, maxPoints * pointSpacing)
                .toDouble();
            return SizedBox(
              height: chartHeight,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: chartWidth,
                  height: chartHeight,
                  child: CustomPaint(
                    painter: _LineChartPainter(
                      series: series,
                      textColor: Theme.of(context).colorScheme.onSurface,
                      gridColor: Theme.of(context).colorScheme.outlineVariant,
                      area: style == _BenchmarkLineStyle.area,
                      suffix: suffix,
                      smooth: controller.settings.benchmarkChartSmoothing,
                    ),
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _barsForEntries(
    BuildContext context, {
    required String title,
    required List<MapEntry<String, double>> entries,
    required String suffix,
  }) {
    final maxValue = entries.fold<double>(
      1,
      (current, entry) => entry.value > current ? entry.value : current,
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: entries
          .map(
            (entry) => Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: _bar(
                  context,
                  entry.key,
                  entry.value,
                  maxValue,
                  suffix: suffix,
                ),
              ),
            ),
          )
          .toList(),
    );
  }

  Widget _bar(
    BuildContext context,
    String label,
    double value,
    double maxValue, {
    required String suffix,
  }) {
    const trackHeight = 190.0;
    final barHeight = maxValue <= 0
        ? 3.0
        : ((value / maxValue) * trackHeight).clamp(3.0, trackHeight);
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Text(
          '${value.toStringAsFixed(1)}$suffix',
          style: textTheme.labelMedium?.copyWith(color: scheme.onSurface),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: trackHeight,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 64),
              child: Stack(
                alignment: Alignment.bottomCenter,
                children: [
                  Container(
                    width: double.infinity,
                    decoration: BoxDecoration(
                      borderRadius:
                          const BorderRadius.vertical(top: Radius.circular(8)),
                      color: scheme.onSurface.withValues(alpha: 0.045),
                    ),
                  ),
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 250),
                    curve: Curves.easeOutCubic,
                    height: barHeight,
                    width: double.infinity,
                    decoration: BoxDecoration(
                      borderRadius:
                          const BorderRadius.vertical(top: Radius.circular(8)),
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [
                          scheme.primary,
                          scheme.primary.withValues(alpha: 0.72),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          label,
          textAlign: TextAlign.center,
          style: textTheme.labelMedium,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }

  Widget _presetSelector(BuildContext context, BenchmarkConfig config) {
    final activeId = _activePresetId(config);
    return Wrap(spacing: 8, runSpacing: 6, children: [
      for (final preset in _presets)
        ChoiceChip(
            key: ValueKey('benchmark-preset-${preset.id}'),
            label: Text(preset.label),
            tooltip: preset.tooltipFor(config.engineId),
            selected: activeId == preset.id,
            onSelected: (_) => _applyBenchmarkPreset(preset)),
      if (activeId == null) const Chip(label: Text('Custom')),
    ]);
  }

  Iterable<_BenchmarkPreset> get _presets sync* {
    final settings = controller.settings;
    yield _BenchmarkPreset(
        id: 'defaults',
        label: 'Defaults',
        description:
            'Mixed workload · {workers} threads · 60 s · default pool settings',
        workloadType: 'mixed',
        objectSizes: const [65536, 1048576, 8388608],
        concurrentThreads: settings.transferConcurrency.clamp(1, 64),
        objectCount: 4096,
        durationSeconds: 60,
        maxPoolConnections: settings.maxPoolConnections,
        validateChecksum: false,
        reducedLogging: true);
    yield* _benchmarkPresets;
  }

  String? _activePresetId(BenchmarkConfig config) {
    for (final preset in _presets) {
      if (_presetMatchesConfig(preset, config)) {
        return preset.id;
      }
    }
    return null;
  }

  bool _presetMatchesConfig(_BenchmarkPreset preset, BenchmarkConfig config) {
    if (preset.id == 'defaults' &&
        (config.deleteMode != 'multi-object-post' ||
            !config.randomData ||
            !config.inMemoryData)) {
      return false;
    }
    if (config.workloadType != preset.workloadType ||
        config.testMode != 'duration' ||
        config.concurrentThreads != preset.workersFor(config.engineId) ||
        config.objectCount != preset.objectCount ||
        config.durationSeconds != preset.durationSeconds ||
        config.maxPoolConnections != preset.maxPoolConnections) {
      return false;
    }
    if (preset.validateChecksum != null &&
        config.validateChecksum != preset.validateChecksum) {
      return false;
    }
    if (preset.reducedLogging != null &&
        config.reducedLogging != preset.reducedLogging) {
      return false;
    }
    return _intListsEqual(config.objectSizes, preset.objectSizes);
  }

  bool _intListsEqual(List<int> a, List<int> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  void _applyBenchmarkPreset(_BenchmarkPreset preset) {
    FocusScope.of(context).unfocus();
    final config = controller.benchmarkDraft;
    final workers = preset.workersFor(config.engineId);
    controller.updateBenchmarkDraft(
      config.copyWith(
        workloadType: preset.workloadType,
        randomData: preset.id == 'defaults' ? true : null,
        inMemoryData: preset.id == 'defaults' ? true : null,
        deleteMode: preset.id == 'defaults' ? 'multi-object-post' : null,
        testMode: 'duration',
        objectSizes: preset.objectSizes,
        concurrentThreads: workers,
        objectCount: preset.objectCount,
        durationSeconds: preset.durationSeconds,
        maxPoolConnections: preset.maxPoolConnections,
        validateChecksum: preset.validateChecksum ?? config.validateChecksum,
        reducedLogging: preset.reducedLogging ?? config.reducedLogging,
      ),
    );
    _setFieldText(
        'objectSizes', preset.objectSizes.map(formatBenchmarkSize).join(', '));
    _setFieldText('threads', '$workers');
    _setFieldText('datasetObjectCount', '${preset.objectCount}');
    _setFieldText('durationSeconds', '${preset.durationSeconds}');
    _setFieldText('maxPoolConnections', '${preset.maxPoolConnections}');
  }

  void _setFieldText(String fieldKey, String value) {
    final fieldController = _fieldControllers[fieldKey];
    if (fieldController == null || fieldController.text == value) {
      return;
    }
    fieldController.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
  }

  Widget _textField({
    required String fieldKey,
    required String label,
    required String initialValue,
    required ValueChanged<String> onChanged,
  }) {
    final controller = _controllerFor(fieldKey, initialValue);
    final focusNode = _focusNodeFor(fieldKey);
    return TextFormField(
      key: ValueKey('benchmark-field-$fieldKey'),
      controller: controller,
      focusNode: focusNode,
      decoration: _fieldDecoration(label: label),
      onChanged: onChanged,
      onTapOutside: (_) => onChanged(controller.text),
      onFieldSubmitted: (_) => onChanged(controller.text),
    );
  }

  Widget _numberField({
    required String fieldKey,
    required String label,
    required int initialValue,
    required ValueChanged<int> onChanged,
    bool enabled = true,
    String? helperText,
  }) {
    final controller = _controllerFor(fieldKey, '$initialValue');
    final focusNode = _focusNodeFor(fieldKey);
    return TextFormField(
      key: ValueKey('benchmark-field-$fieldKey'),
      controller: controller,
      focusNode: focusNode,
      enabled: enabled,
      keyboardType: TextInputType.number,
      decoration: _fieldDecoration(label: label, helperText: helperText),
      onChanged: (value) {
        final parsed = int.tryParse(value.trim());
        if (parsed != null) {
          onChanged(parsed);
        }
      },
      onTapOutside: (_) => _commitNumberController(controller, onChanged),
      onFieldSubmitted: (_) => _commitNumberController(controller, onChanged),
    );
  }

  InputDecoration _fieldDecoration({
    required String label,
    String? helperText,
  }) {
    return InputDecoration(
      labelText: label,
      helperText: helperText,
      helperMaxLines: 3,
    );
  }

  Widget _compactSwitchTile({
    required bool value,
    required ValueChanged<bool> onChanged,
    required Widget title,
    Widget? subtitle,
  }) {
    return AppSwitchTile(
      value: value,
      onChanged: onChanged,
      title: title,
      subtitle: subtitle,
      dense: true,
      visualDensity: VisualDensity.compact,
    );
  }

  TextEditingController _controllerFor(String fieldKey, String value) {
    final controller = _fieldControllers.putIfAbsent(
      fieldKey,
      () => TextEditingController(text: value),
    );
    final focusNode = _focusNodeFor(fieldKey);
    if (!focusNode.hasFocus && controller.text != value) {
      controller.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    }
    return controller;
  }

  FocusNode _focusNodeFor(String fieldKey) {
    return _fieldFocusNodes.putIfAbsent(fieldKey, FocusNode.new);
  }

  void _commitNumberController(
    TextEditingController controller,
    ValueChanged<int> onChanged,
  ) {
    final parsed = int.tryParse(controller.text.trim());
    if (parsed != null) {
      onChanged(parsed);
    }
  }

  // Every valid edit updates the draft synchronously. An off-screen field can
  // still contain a previous engine's value, so never replay cached editors.
  void _flushBenchmarkEditors() => FocusScope.of(context).unfocus();

  double _activeBenchmarkSeconds(BenchmarkRun run) {
    final activeElapsedSeconds = run.activeElapsedSeconds;
    if (activeElapsedSeconds != null && activeElapsedSeconds >= 0) {
      return activeElapsedSeconds.clamp(
        0,
        run.config.durationSeconds.toDouble(),
      );
    }
    return (run.completedAt ?? DateTime.now())
        .difference(run.startedAt)
        .inSeconds
        .toDouble()
        .clamp(0, run.config.durationSeconds.toDouble());
  }

  /// Card shown when the workload type is 'custom': one split bar for the
  /// write / read / delete shares, which always sum to 100.
  Widget _customMixCard(BuildContext context, BenchmarkConfig config) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: theme.colorScheme.surfaceContainerHighest,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Custom operation mix', style: theme.textTheme.labelLarge),
          const SizedBox(height: 2),
          Text(
            'Drag the dividers or use a preset. The shares always total 100%.',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          OperationMixBar(
            mix: OperationMix(
              config.writePercent,
              config.readPercent,
              config.deletePercent,
            ),
            onChanged: (mix) => controller.updateBenchmarkDraft(
              config.copyWith(
                writePercent: mix.write,
                readPercent: mix.read,
                deletePercent: mix.delete,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _choiceMenu<T>(
    BuildContext context, {
    required String label,
    required String currentLabel,
    required List<T> values,
    required ValueChanged<T> onSelected,
    String Function(T value)? itemLabel,
  }) {
    T? selectedValue;
    for (final value in values) {
      final optionLabel = itemLabel?.call(value) ?? value.toString();
      if (optionLabel == currentLabel) {
        selectedValue = value;
        break;
      }
    }
    return SizedBox(
      width: 184,
      child: AppSelectField<T>(
        value: selectedValue,
        decoration: _fieldDecoration(label: label),
        menuMaxHeight: 240,
        items: values
            .map(
              (value) => AppSelectItem<T>(
                value: value,
                label: itemLabel?.call(value) ?? value.toString(),
                icon: Icons.tune,
              ),
            )
            .toList(),
        onChanged: (value) {
          if (value != null) {
            onSelected(value);
          }
        },
      ),
    );
  }

  List<MapEntry<String, String>> _outputFileEntries(BenchmarkRun run) {
    return <MapEntry<String, String>>[
      MapEntry('CSV', run.config.csvOutputPath),
      MapEntry('JSON', run.config.jsonOutputPath),
      MapEntry('Log', run.config.logFilePath),
    ];
  }

  List<String> _availableOperations(BenchmarkResultSummary summary) {
    final operations = {
      ...summary.operationsByType.keys,
      ...summary.latencyPercentilesByOperationMs.keys,
      if (summary.operationsByType.isEmpty)
        for (final window in summary.throughputSeries)
          if (window['operations'] is Map)
            ...(window['operations'] as Map).keys.whereType<String>(),
    }.toList()
      ..sort();
    return operations;
  }

  List<String> _enabledOperationsFor(BenchmarkResultSummary summary) {
    final operations = _availableOperations(summary);
    if (_enabledOperations.isEmpty) {
      return operations;
    }
    return operations.where(_enabledOperations.contains).toList();
  }

  void _syncOperationFilter(List<String> availableOperations) {
    if (_enabledOperations.isEmpty) {
      return;
    }
    _enabledOperations.removeWhere(
      (entry) => !availableOperations.contains(entry),
    );
  }

  List<_ChartSeries> _operationSeries(BenchmarkResultSummary summary,
          {bool all = false}) =>
      (all ? _availableOperations(summary) : _enabledOperationsFor(summary))
          .map((operation) => _ChartSeries(
                id: operation,
                color: _seriesColor(operation),
                points: summary.throughputSeries
                    .where((point) =>
                        point['operations'] is Map &&
                        (point['operations'] as Map)[operation] is num)
                    .map((point) => _ChartPoint(
                        label: _pointLabel(point),
                        x: _pointX(point),
                        value: ((point['operations'] as Map)[operation] as num)
                            .toDouble()))
                    .toList(),
              ))
          .where((series) => series.points.isNotEmpty)
          .toList();

  bool _hasBreakdown(BenchmarkResultSummary summary) =>
      summary.throughputSeries.any((p) =>
          p['operations'] is Map &&
          (p['operations'] as Map).values.any((n) => n is num));
  List<_ChartSeries> _combinedSeries(BenchmarkResultSummary summary) => [
        _ChartSeries(
            id: 'Combined',
            color: Theme.of(context).colorScheme.primary,
            points: [
              for (final point in summary.throughputSeries)
                if (point['opsPerSecond'] is num)
                  _ChartPoint(
                      label: _pointLabel(point),
                      x: _pointX(point),
                      value: (point['opsPerSecond'] as num).toDouble())
            ])
      ];
  List<_ChartSeries> _latencyTimeSeries(BenchmarkResultSummary summary) {
    final timeline = _latencyTimeline(summary);
    if (timeline.isNotEmpty) return _latencyTimelineSeries(summary, timeline);
    return _enabledOperationsFor(summary)
        .map((operation) => _ChartSeries(
              id: operation,
              color: _seriesColor(operation),
              points: summary.throughputSeries
                  .where((point) =>
                      point['latencyByOperationMs'] is Map &&
                      (point['latencyByOperationMs'] as Map)[operation] is num)
                  .map((point) => _ChartPoint(
                        label: _pointLabel(point,
                            fallbackSecond:
                                (point['second'] as num?)?.toInt() ?? 0),
                        x: _pointX(point,
                            fallbackSecond:
                                (point['second'] as num?)?.toInt() ?? 0),
                        value: ((point['latencyByOperationMs']
                                as Map)[operation] as num)
                            .toDouble(),
                      ))
                  .toList(),
            ))
        .where((series) => series.points.isNotEmpty)
        .toList();
  }

  List<_ChartSeries> _normalizedLatencySeries(BenchmarkResultSummary summary) {
    final requestTimeline = _latencyTimeline(summary);
    if (requestTimeline.isNotEmpty) {
      return _latencyTimelineSeries(
        summary,
        requestTimeline,
        normalized: true,
      );
    }
    if (summary.sizeLatencyBuckets.isEmpty) return const [];
    final selected = _enabledOperationsFor(summary);
    final sizeMiB =
        _averageObjectSizeMiB(summary).clamp(0.001, 1 << 20).toDouble();
    final targetMiB = switch (_normalizationTarget) {
      _NormalizationTarget.mib1 => 1.0,
      _NormalizationTarget.mb100 => 100.0,
      _NormalizationTarget.gb1 => 1024.0,
    };

    return _latencyTimeSeries(summary)
        .where((entry) => selected.contains(entry.id))
        .map(
          (entry) => _ChartSeries(
            id: entry.id,
            color: entry.color,
            points: entry.points
                .map(
                  (point) => _ChartPoint(
                    label: point.label,
                    x: point.x,
                    value: double.parse(
                      ((point.value / sizeMiB) * targetMiB).toStringAsFixed(1),
                    ),
                  ),
                )
                .toList(),
          ),
        )
        .toList();
  }

  List<Map<String, Object?>>? _timelineSource;
  List<Map<String, Object?>> _orderedTimeline = const [];
  List<Map<String, Object?>> _latencyTimeline(BenchmarkResultSummary summary) {
    if (identical(_timelineSource, summary.latencyTimeline)) {
      return _orderedTimeline;
    }
    _timelineSource = summary.latencyTimeline;
    final timeline = summary.latencyTimeline
        .map((entry) => Map<String, Object?>.from(entry))
        .toList();
    timeline.sort((left, right) {
      // Concurrent results can be collected in a different order from their
      // measured completion times. Draw the time axis chronologically.
      final leftElapsed = _doubleMetric(left['elapsedMs']);
      final rightElapsed = _doubleMetric(right['elapsedMs']);
      if (leftElapsed != rightElapsed) {
        return leftElapsed.compareTo(rightElapsed);
      }
      final leftSequence = _intMetric(left['sequence']);
      final rightSequence = _intMetric(right['sequence']);
      if (leftSequence != rightSequence) {
        return leftSequence.compareTo(rightSequence);
      }
      return _intMetric(left['second']).compareTo(_intMetric(right['second']));
    });
    return _orderedTimeline = timeline;
  }

  List<_ChartSeries> _latencyTimelineSeries(
    BenchmarkResultSummary summary,
    List<Map<String, Object?>> timeline, {
    bool normalized = false,
  }) {
    final selected = _enabledOperationsFor(summary);
    final targetMiB = switch (_normalizationTarget) {
      _NormalizationTarget.mib1 => 1.0,
      _NormalizationTarget.mb100 => 100.0,
      _NormalizationTarget.gb1 => 1024.0,
    };
    return selected
        .map(
          (operation) => _ChartSeries(
            id: operation,
            color: _seriesColor(operation),
            points: timeline
                .where(
              (entry) =>
                  entry['operation']?.toString().toUpperCase() == operation &&
                  entry['latencyMs'] is num &&
                  (!normalized || _intMetric(entry['sizeBytes']) > 0),
            )
                .map((entry) {
              final latency = _doubleMetric(entry['latencyMs']);
              final sizeBytes = _intMetric(entry['sizeBytes']);
              final scaledLatency = sizeBytes <= 0
                  ? latency
                  : (latency / (sizeBytes / (1024 * 1024))) * targetMiB;
              return _ChartPoint(
                label: _pointLabel(entry),
                value: double.parse(
                  (normalized ? scaledLatency : latency).toStringAsFixed(1),
                ),
                x: _doubleMetric(entry['elapsedMs']) / 1000,
              );
            }).toList(),
          ),
        )
        .where((entry) => entry.points.isNotEmpty)
        .toList();
  }

  Color _seriesColor(String operation) =>
      AppOperationColors.of(context).forOperation(operation);

  double _averageObjectSizeMiB(BenchmarkResultSummary summary) {
    if (summary.sizeLatencyBuckets.isEmpty) {
      return 1.0;
    }
    final total = summary.sizeLatencyBuckets.fold<double>(
      0,
      (current, item) =>
          current +
          (((item['sizeBytes'] as num?)?.toDouble() ?? 0) / (1024 * 1024)),
    );
    return total / summary.sizeLatencyBuckets.length;
  }

  String _previewLabel(_BenchmarkPreviewSection section) {
    return switch (section) {
      _BenchmarkPreviewSection.latency => 'Percentiles',
      _BenchmarkPreviewSection.operations => 'Operation mix',
      _BenchmarkPreviewSection.throughput => 'Throughput',
      _BenchmarkPreviewSection.latencyOverTime => 'Latency over time',
      _BenchmarkPreviewSection.normalizedLatency => 'Normalized latency',
      _BenchmarkPreviewSection.sizes => 'By size',
      _BenchmarkPreviewSection.checksums => 'Checksums',
      _BenchmarkPreviewSection.metrics => 'Metrics',
      _BenchmarkPreviewSection.files => 'Files',
    };
  }

  IconData _previewIcon(_BenchmarkPreviewSection section) {
    return switch (section) {
      _BenchmarkPreviewSection.latency => Icons.timer_outlined,
      _BenchmarkPreviewSection.operations => Icons.account_tree_outlined,
      _BenchmarkPreviewSection.throughput => Icons.speed_outlined,
      _BenchmarkPreviewSection.latencyOverTime => Icons.show_chart,
      _BenchmarkPreviewSection.normalizedLatency => Icons.scale_outlined,
      _BenchmarkPreviewSection.sizes => Icons.stacked_bar_chart_outlined,
      _BenchmarkPreviewSection.checksums => Icons.verified_outlined,
      _BenchmarkPreviewSection.metrics => Icons.table_rows_outlined,
      _BenchmarkPreviewSection.files => Icons.folder_outlined,
    };
  }

  String _lineStyleLabel(_BenchmarkLineStyle style) {
    return switch (style) {
      _BenchmarkLineStyle.line => 'Line',
      _BenchmarkLineStyle.area => 'Area',
    };
  }

  String _latencyMetricLabel(_LatencyMetric metric) {
    return switch (metric) {
      _LatencyMetric.average => 'Average',
      _LatencyMetric.p50 => 'P50',
      _LatencyMetric.p95 => 'P95',
      _LatencyMetric.p99 => 'P99',
    };
  }

  String _normalizationLabel(_NormalizationTarget target) {
    return switch (target) {
      _NormalizationTarget.mib1 => '1 MiB',
      _NormalizationTarget.mb100 => '100 MiB',
      _NormalizationTarget.gb1 => '1 GiB',
    };
  }

  String _sizeChartStyleLabel(_SizeChartStyle style) {
    return switch (style) {
      _SizeChartStyle.bars => 'Bars',
      _SizeChartStyle.line => 'Line',
    };
  }

  String _pointLabel(
    Map<String, Object?> point, {
    int? fallbackSecond,
  }) {
    final label = point['label']?.toString().trim() ?? '';
    if (label.isNotEmpty) {
      return label;
    }
    final elapsedMs = (point['elapsedMs'] as num?)?.toDouble();
    if (elapsedMs != null && elapsedMs >= 0) {
      final elapsedSeconds = elapsedMs / 1000;
      final fractionDigits = elapsedSeconds >= 100
          ? 0
          : elapsedSeconds >= 10
              ? 1
              : 2;
      return '${elapsedSeconds.toStringAsFixed(fractionDigits)}s';
    }
    final second = (point['second'] as num?)?.toInt() ?? fallbackSecond ?? 0;
    return second > 0 ? '${second}s' : '-';
  }

  double? _pointX(
    Map<String, Object?> point, {
    int? fallbackSecond,
  }) {
    final elapsedMs = (point['elapsedMs'] as num?)?.toDouble();
    if (elapsedMs != null && elapsedMs >= 0) {
      return elapsedMs / 1000;
    }
    final second =
        (point['second'] as num?)?.toDouble() ?? fallbackSecond?.toDouble();
    if (second != null && second > 0) {
      return second;
    }
    final label = point['label']?.toString();
    if (label == null || label.trim().isEmpty) {
      return null;
    }
    return _labelSeconds(label);
  }

  String _timeAxisSummary(List<_ChartSeries> series) {
    final explicitPoints = series
        .expand((entry) => entry.points)
        .where((point) => point.x != null)
        .toList()
      ..sort((left, right) => (left.x ?? 0).compareTo(right.x ?? 0));
    final points = explicitPoints.isNotEmpty
        ? explicitPoints
        : (series.isEmpty ? const <_ChartPoint>[] : series.first.points);
    if (points.isEmpty) {
      return 'Time axis: no samples recorded.';
    }
    final summaryPoints = explicitPoints.isEmpty
        ? points
        : () {
            final unique = <_ChartPoint>[];
            String? lastLabel;
            for (final point in points) {
              if (point.label == lastLabel) {
                continue;
              }
              unique.add(point);
              lastLabel = point.label;
            }
            return unique;
          }();
    final first = summaryPoints.first.label;
    final last = summaryPoints.last.label;
    final count = summaryPoints.length;
    final firstSeconds = _labelSeconds(first);
    final secondSeconds =
        summaryPoints.length > 1 ? _labelSeconds(summaryPoints[1].label) : null;
    final cadence = firstSeconds == null || secondSeconds == null
        ? (count < 2
            ? 'single sample'
            : 'sample spacing follows benchmark windows')
        : _formatSampleCadence((secondSeconds - firstSeconds).abs());
    return 'Time axis: $first to $last - $count samples - $cadence';
  }

  double? _labelSeconds(String label) {
    final match = RegExp(r'^(\d+(?:\.\d+)?)s$').firstMatch(label.trim());
    if (match == null) {
      return null;
    }
    return double.tryParse(match.group(1)!);
  }

  String _formatSampleCadence(double seconds) {
    if (seconds <= 0) {
      return 'variable intervals';
    }
    if (seconds < 1) {
      return '${(seconds * 1000).round()} ms intervals';
    }
    final fractionDigits =
        seconds >= 10 || seconds == seconds.roundToDouble() ? 0 : 1;
    return '${seconds.toStringAsFixed(fractionDigits)}s intervals';
  }

  String _formatOperationMix(Object? operations) {
    if (operations is! Map) {
      return '-';
    }
    return operations.entries
        .map((entry) => '${entry.key} ${entry.value}')
        .join(' - ');
  }

  int _intMetric(Object? value) {
    return (value as num?)?.toInt() ?? 0;
  }

  double _doubleMetric(Object? value) {
    return (value as num?)?.toDouble() ?? 0;
  }

  String _formatBytesPerSecond(Object? value) {
    if (value is! num) return 'Unavailable';
    final bytesPerSecond = (value as num?)?.toDouble() ?? 0;
    if (bytesPerSecond >= 1024 * 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024 * 1024)).toStringAsFixed(2)} GiB/s';
    }
    if (bytesPerSecond >= 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(2)} MiB/s';
    }
    if (bytesPerSecond >= 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(2)} KiB/s';
    }
    return '${bytesPerSecond.toStringAsFixed(0)} B/s';
  }

  Future<void> _exportPreviewImage(
    BenchmarkRun? run, {
    GlobalKey? exportKey,
  }) async {
    final boundary =
        exportKey?.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) {
      controller.showBannerMessage(
        'Preview image export is not ready yet. Try again in a moment.',
        category: 'Benchmark',
        source: 'benchmark',
      );
      return;
    }

    try {
      final image = await boundary.toImage(
        pixelRatio: math.max(2, MediaQuery.of(context).devicePixelRatio),
      );
      final ByteData? bytes;
      try {
        bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
      if (bytes == null) {
        controller.showBannerMessage(
          'Preview image export failed because no image data was returned.',
          category: 'Benchmark',
          source: 'benchmark',
        );
        return;
      }

      if (!mounted) return;
      final safeRunId = (run?.id ?? 'benchmark-preview').replaceAll(
        RegExp(r'[^A-Za-z0-9._-]'),
        '_',
      );
      final file = File(
        '${controller.settings.downloadPath}${Platform.pathSeparator}$safeRunId-preview-${DateTime.now().millisecondsSinceEpoch}.png',
      );
      final buffer = bytes.buffer;
      await file.writeAsBytes(
        Uint8List.view(buffer, bytes.offsetInBytes, bytes.lengthInBytes),
      );
      if (!mounted) return;
      controller.showBannerMessage(
        'Benchmark preview exported to ${file.path}.',
        category: 'Benchmark',
        source: 'benchmark',
      );
    } on Exception {
      if (mounted) {
        controller.showBannerMessage(
            'Could not export the chart. Check the download folder and try again.',
            category: 'Benchmark',
            source: 'benchmark',
            severity: BannerSeverity.error);
      }
    }
  }
}

class _PieSection {
  const _PieSection({
    required this.value,
    required this.color,
  });

  final double value;
  final Color color;
}

class _PieChartPainter extends CustomPainter {
  const _PieChartPainter({
    required this.sections,
  });

  final List<_PieSection> sections;

  @override
  void paint(Canvas canvas, Size size) {
    final total = sections.fold<double>(0, (left, right) => left + right.value);
    if (total <= 0) {
      return;
    }
    final stroke = size.shortestSide * 0.15;
    final rect = Rect.fromCircle(
      center: Offset(size.width / 2, size.height / 2),
      radius: (size.shortestSide - stroke) / 2,
    );
    // A small angular gap between segments keeps adjacent colors readable;
    // with a single segment there is nothing to separate.
    final gap = sections.length > 1 ? 0.035 : 0.0;
    var startAngle = -math.pi / 2;
    for (final section in sections) {
      final sweep = (section.value / total) * math.pi * 2;
      final visibleSweep = math.max(sweep - gap, 0.02);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.butt
        ..strokeWidth = stroke
        ..color = section.color;
      canvas.drawArc(
        rect,
        startAngle + (gap / 2),
        visibleSweep,
        false,
        paint,
      );
      startAngle += sweep;
    }
  }

  @override
  bool shouldRepaint(covariant _PieChartPainter oldDelegate) {
    return oldDelegate.sections != sections;
  }
}

class _LineChartPainter extends CustomPainter {
  const _LineChartPainter({
    required this.series,
    required this.textColor,
    required this.gridColor,
    required this.area,
    required this.suffix,
    this.smooth = true,
  });

  final List<_ChartSeries> series;
  final Color textColor;
  final Color gridColor;
  final bool area;
  final String suffix;
  final bool smooth;

  static const double _leftPadding = 64.0;
  static const double _rightPadding = 14.0;
  static const double _topPadding = 26.0;
  static const double _bottomPadding = 34.0;

  /// Points above this count stop rendering per-point markers so dense series
  /// read as clean lines instead of dot clouds.
  static const int _markerPointLimit = 48;

  @override
  void paint(Canvas canvas, Size size) {
    final chartWidth = size.width - _leftPadding - _rightPadding;
    final chartHeight = size.height - _topPadding - _bottomPadding;
    if (chartWidth <= 0 || chartHeight <= 0) {
      return;
    }

    final maxPoints = series.fold<int>(
      0,
      (current, entry) =>
          entry.points.length > current ? entry.points.length : current,
    );
    if (maxPoints == 0) {
      return;
    }
    final hasExplicitX = _hasExplicitX();
    final minX = hasExplicitX ? _seriesMinX() : 0.0;
    final maxX =
        hasExplicitX ? _seriesMaxX() : math.max(maxPoints - 1, 1).toDouble();
    final maxValue = _niceCeil(
      _resolvedMaxValue(
        hasExplicitX: hasExplicitX,
        maxPoints: maxPoints,
      ),
    );

    final gridPaint = Paint()
      ..color = gridColor.withValues(alpha: 0.55)
      ..strokeWidth = 1;
    final verticalGridPaint = Paint()
      ..color = gridColor.withValues(alpha: 0.28)
      ..strokeWidth = 1;
    final axisPaint = Paint()
      ..color = textColor.withValues(alpha: 0.35)
      ..strokeWidth = 1;
    final textStyle = TextStyle(
      fontFamily: 'Inter',
      color: textColor.withValues(alpha: 0.72),
      fontSize: 11,
      fontWeight: FontWeight.w600,
    );
    final unitPainter = TextPainter(
      text: TextSpan(
        text: suffix.trim(),
        style: textStyle.copyWith(fontSize: 10),
      ),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: _leftPadding + 40);
    unitPainter.paint(canvas, const Offset(4, 2));

    for (var row = 0; row <= 4; row += 1) {
      final y = _topPadding + (chartHeight * row / 4);
      if (row < 4) {
        canvas.drawLine(
          Offset(_leftPadding, y),
          Offset(size.width - _rightPadding, y),
          gridPaint,
        );
      }
      final value = maxValue * (1 - (row / 4));
      final painter = TextPainter(
        text: TextSpan(
          text: _formatAxisValue(value),
          style: textStyle,
        ),
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.right,
      )..layout(maxWidth: _leftPadding - 10);
      painter.paint(
        canvas,
        Offset(_leftPadding - 8 - painter.width, y - painter.height / 2),
      );
    }

    canvas.drawLine(
      Offset(_leftPadding, size.height - _bottomPadding),
      Offset(size.width - _rightPadding, size.height - _bottomPadding),
      axisPaint,
    );

    if (hasExplicitX) {
      final tickStep = _timeTickStep(
        minX: minX,
        maxX: maxX,
        chartWidth: chartWidth,
      );
      for (final tick in _timeTicks(
        minX: minX,
        maxX: maxX,
        step: tickStep,
      )) {
        final dx = _chartDx(
          chartWidth: chartWidth,
          leftPadding: _leftPadding,
          index: 0,
          count: 1,
          x: tick,
          hasExplicitX: true,
          minX: minX,
          maxX: maxX,
        );
        canvas.drawLine(
          Offset(dx, _topPadding),
          Offset(dx, size.height - _bottomPadding),
          verticalGridPaint,
        );
        canvas.drawLine(
          Offset(dx, size.height - _bottomPadding),
          Offset(dx, size.height - _bottomPadding + 4),
          axisPaint,
        );
        final labelPainter = TextPainter(
          text: TextSpan(
            text: _formatTimeTickLabel(tick, tickStep),
            style: textStyle,
          ),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: 64);
        labelPainter.paint(
          canvas,
          Offset(
            dx - (labelPainter.width / 2),
            size.height - _bottomPadding + 8,
          ),
        );
      }
    }

    final labelPoints =
        hasExplicitX ? const <_ChartPoint>[] : _axisLabelPoints();
    if (!hasExplicitX && labelPoints.isEmpty) {
      return;
    }
    if (!hasExplicitX) {
      final labelStep = math.max(1, (labelPoints.length / 8).ceil());
      for (var index = 0; index < labelPoints.length; index += 1) {
        if (index % labelStep != 0 && index != labelPoints.length - 1) {
          continue;
        }
        final dx = _chartDx(
          chartWidth: chartWidth,
          leftPadding: _leftPadding,
          index: index,
          count: labelPoints.length,
          x: labelPoints[index].x,
          hasExplicitX: hasExplicitX,
          minX: minX,
          maxX: maxX,
        );
        canvas.drawLine(
          Offset(dx, size.height - _bottomPadding),
          Offset(dx, size.height - _bottomPadding + 4),
          axisPaint,
        );
        final labelPainter = TextPainter(
          text: TextSpan(text: labelPoints[index].label, style: textStyle),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: 56);
        labelPainter.paint(
          canvas,
          Offset(
            dx - (labelPainter.width / 2),
            size.height - _bottomPadding + 8,
          ),
        );
      }
    }

    if (area && !hasExplicitX) {
      _paintStackedAreas(
        canvas,
        chartWidth: chartWidth,
        chartHeight: chartHeight,
        leftPadding: _leftPadding,
        topPadding: _topPadding,
        bottomPadding: _bottomPadding,
        maxValue: maxValue,
      );
      return;
    }

    final baseline = _topPadding + chartHeight;
    for (final entry in series) {
      if (entry.points.isEmpty) {
        continue;
      }
      final offsets = <Offset>[];
      for (var index = 0; index < entry.points.length; index += 1) {
        final point = entry.points[index];
        final dx = _chartDx(
          chartWidth: chartWidth,
          leftPadding: _leftPadding,
          index: index,
          count: entry.points.length,
          x: point.x,
          hasExplicitX: hasExplicitX,
          minX: minX,
          maxX: maxX,
        );
        final dy = baseline - ((point.value / maxValue) * chartHeight);
        offsets.add(Offset(dx, dy));
      }

      final linePath = _seriesPath(offsets);
      final fillAlpha = area ? 0.20 : 0.08;
      final fillPath = Path.from(linePath)
        ..lineTo(offsets.last.dx, baseline)
        ..lineTo(offsets.first.dx, baseline)
        ..close();
      canvas.drawPath(
        fillPath,
        Paint()
          ..style = PaintingStyle.fill
          ..shader = ui.Gradient.linear(
            const Offset(0, _topPadding),
            Offset(0, baseline),
            <Color>[
              entry.color.withValues(alpha: fillAlpha),
              entry.color.withValues(alpha: 0.0),
            ],
          ),
      );
      canvas.drawPath(
        linePath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..color = entry.color,
      );
      if (offsets.length <= _markerPointLimit) {
        for (final offset in offsets) {
          canvas.drawCircle(
            offset,
            2.6,
            Paint()..color = entry.color,
          );
        }
      } else {
        canvas.drawCircle(
          offsets.last,
          3.2,
          Paint()..color = entry.color,
        );
      }
    }
  }

  /// Builds the series polyline, optionally smoothed with Catmull-Rom style
  /// cubic segments. Control-point y values are clamped to the chart band so
  /// the curve never dips below the baseline.
  Path _seriesPath(List<Offset> points) {
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    if (!smooth || points.length < 3) {
      for (var index = 1; index < points.length; index += 1) {
        path.lineTo(points[index].dx, points[index].dy);
      }
      return path;
    }
    final minY = points.fold<double>(
      double.infinity,
      (current, point) => point.dy < current ? point.dy : current,
    );
    final maxY = points.fold<double>(
      double.negativeInfinity,
      (current, point) => point.dy > current ? point.dy : current,
    );
    for (var index = 0; index < points.length - 1; index += 1) {
      final previous = index == 0 ? points[0] : points[index - 1];
      final current = points[index];
      final next = points[index + 1];
      final afterNext = index + 2 < points.length ? points[index + 2] : next;
      final control1 = Offset(
        current.dx + (next.dx - previous.dx) / 6,
        (current.dy + (next.dy - previous.dy) / 6).clamp(minY, maxY),
      );
      final control2 = Offset(
        next.dx - (afterNext.dx - current.dx) / 6,
        (next.dy - (afterNext.dy - current.dy) / 6).clamp(minY, maxY),
      );
      path.cubicTo(
        control1.dx,
        control1.dy,
        control2.dx,
        control2.dy,
        next.dx,
        next.dy,
      );
    }
    return path;
  }

  /// Rounds up to a value whose quarters land on clean axis labels.
  double _niceCeil(double value) {
    if (value <= 0 || !value.isFinite) {
      return 1;
    }
    final exponent = (math.log(value) / math.ln10).floor();
    final magnitude = math.pow(10.0, exponent).toDouble();
    final normalized = value / magnitude;
    const niceSteps = <double>[1, 2, 4, 5, 10];
    for (final step in niceSteps) {
      if (normalized <= step + 0.0001) {
        return step * magnitude;
      }
    }
    return 10 * magnitude;
  }

  bool _hasExplicitX() {
    return series.any((entry) => entry.points.any((point) => point.x != null));
  }

  double _seriesMinX() {
    return series
        .expand((entry) => entry.points)
        .map((point) => point.x)
        .whereType<double>()
        .fold<double>(double.infinity, (current, value) {
      return value < current ? value : current;
    });
  }

  double _seriesMaxX() {
    return series
        .expand((entry) => entry.points)
        .map((point) => point.x)
        .whereType<double>()
        .fold<double>(double.negativeInfinity, (current, value) {
      return value > current ? value : current;
    });
  }

  List<_ChartPoint> _axisLabelPoints() {
    if (!_hasExplicitX()) {
      final labelSeries = series.firstWhere(
        (entry) => entry.points.isNotEmpty,
        orElse: () => const _ChartSeries(
          id: '-',
          color: Colors.transparent,
          points: <_ChartPoint>[],
        ),
      );
      return labelSeries.points;
    }
    final flattened = series
        .expand((entry) => entry.points)
        .where((point) => point.x != null)
        .toList()
      ..sort((left, right) => (left.x ?? 0).compareTo(right.x ?? 0));
    if (flattened.isEmpty) {
      return const <_ChartPoint>[];
    }
    final labelPoints = <_ChartPoint>[];
    String? lastLabel;
    for (final point in flattened) {
      if (point.label == lastLabel) {
        continue;
      }
      labelPoints.add(point);
      lastLabel = point.label;
    }
    return labelPoints;
  }

  double _chartDx({
    required double chartWidth,
    required double leftPadding,
    required int index,
    required int count,
    required double? x,
    required bool hasExplicitX,
    required double minX,
    required double maxX,
  }) {
    if (hasExplicitX && x != null) {
      final xRange = math.max(maxX - minX, 0.001);
      return leftPadding + (chartWidth * ((x - minX) / xRange));
    }
    return leftPadding +
        (chartWidth * (count == 1 ? 0.5 : index / (count - 1)));
  }

  double _seriesMaxValue() {
    return series.fold<double>(
      1,
      (current, entry) {
        final localMax = entry.points.fold<double>(
          0,
          (best, point) {
            final value = point.value;
            if (!value.isFinite) {
              return best;
            }
            return value > best ? value : best;
          },
        );
        return localMax > current ? localMax : current;
      },
    );
  }

  double _resolvedMaxValue({
    required bool hasExplicitX,
    required int maxPoints,
  }) {
    if (area && !hasExplicitX) {
      return _stackedMaxValue(maxPoints);
    }
    return _seriesMaxValue();
  }

  double _timeTickStep({
    required double minX,
    required double maxX,
    required double chartWidth,
  }) {
    final range = math.max(maxX - minX, 0.001);
    final targetLabels = math.max(4, math.min(24, (chartWidth / 120).floor()));
    final rawStep = range / targetLabels;
    const baseSteps = <double>[0.1, 0.2, 0.5, 1, 1.5, 2, 2.5, 5];
    var scale = 1.0;
    while (scale < 100000) {
      for (final base in baseSteps) {
        final candidate = base * scale;
        if (candidate >= rawStep) {
          return candidate;
        }
      }
      scale *= 10;
    }
    return rawStep;
  }

  List<double> _timeTicks({
    required double minX,
    required double maxX,
    required double step,
  }) {
    if (step <= 0) {
      return const <double>[];
    }
    final start = (minX / step).floor() * step;
    final ticks = <double>[];
    for (var tick = start; tick <= maxX + 0.001; tick += step) {
      if (tick + 0.001 < minX) {
        continue;
      }
      ticks.add(double.parse(tick.toStringAsFixed(3)));
    }
    if (ticks.isEmpty || (ticks.first - minX).abs() > 0.001) {
      ticks.insert(0, double.parse(minX.toStringAsFixed(3)));
    }
    if ((ticks.last - maxX).abs() > 0.001) {
      ticks.add(double.parse(maxX.toStringAsFixed(3)));
    }
    return ticks;
  }

  String _formatTimeTickLabel(double seconds, double step) {
    if (step < 1) {
      return '${seconds.toStringAsFixed(2)}s';
    }
    if (step < 10 && seconds != seconds.roundToDouble()) {
      return '${seconds.toStringAsFixed(1)}s';
    }
    if (seconds == seconds.roundToDouble()) {
      return '${seconds.toStringAsFixed(0)}s';
    }
    return '${seconds.toStringAsFixed(1)}s';
  }

  double _stackedMaxValue(int maxPoints) {
    var maxValue = 1.0;
    for (var index = 0; index < maxPoints; index += 1) {
      var sum = 0.0;
      for (final entry in series) {
        if (index < entry.points.length) {
          sum += entry.points[index].value;
        }
      }
      if (sum > maxValue) {
        maxValue = sum;
      }
    }
    return maxValue;
  }

  void _paintStackedAreas(
    Canvas canvas, {
    required double chartWidth,
    required double chartHeight,
    required double leftPadding,
    required double topPadding,
    required double bottomPadding,
    required double maxValue,
  }) {
    final cumulative = List<double>.filled(
      series.fold<int>(
        0,
        (current, entry) =>
            entry.points.length > current ? entry.points.length : current,
      ),
      0,
    );
    for (final entry in series) {
      if (entry.points.isEmpty) {
        continue;
      }
      final topPoints = <Offset>[];
      final bottomPoints = <Offset>[];
      for (var index = 0; index < entry.points.length; index += 1) {
        final point = entry.points[index];
        final dx = leftPadding +
            (chartWidth *
                (entry.points.length == 1
                    ? 0.5
                    : index / (entry.points.length - 1)));
        final bottomValue = cumulative[index];
        final topValue = bottomValue + point.value;
        final topY =
            topPadding + chartHeight - ((topValue / maxValue) * chartHeight);
        final bottomY =
            topPadding + chartHeight - ((bottomValue / maxValue) * chartHeight);
        topPoints.add(Offset(dx, topY));
        bottomPoints.add(Offset(dx, bottomY));
        cumulative[index] = topValue;
      }

      final linePath = _seriesPath(topPoints);
      final fillPath = Path.from(linePath);
      for (var index = bottomPoints.length - 1; index >= 0; index -= 1) {
        fillPath.lineTo(bottomPoints[index].dx, bottomPoints[index].dy);
      }
      fillPath.close();

      canvas.drawPath(
        fillPath,
        Paint()
          ..style = PaintingStyle.fill
          ..shader = ui.Gradient.linear(
            Offset(0, topPadding),
            Offset(0, topPadding + chartHeight),
            <Color>[
              entry.color.withValues(alpha: 0.26),
              entry.color.withValues(alpha: 0.10),
            ],
          ),
      );
      canvas.drawPath(
        linePath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..color = entry.color,
      );
      if (topPoints.length <= _markerPointLimit) {
        for (final point in topPoints) {
          canvas.drawCircle(
            point,
            2.4,
            Paint()..color = entry.color,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _LineChartPainter oldDelegate) {
    return oldDelegate.series != series ||
        oldDelegate.textColor != textColor ||
        oldDelegate.gridColor != gridColor ||
        oldDelegate.area != area ||
        oldDelegate.suffix != suffix ||
        oldDelegate.smooth != smooth;
  }

  String _formatAxisValue(double value) {
    if (value >= 1000000000) {
      return '${(value / 1000000000).toStringAsFixed(1)}G';
    }
    if (value >= 1000000) {
      return '${(value / 1000000).toStringAsFixed(1)}M';
    }
    if (value >= 1000) {
      return '${(value / 1000).toStringAsFixed(1)}k';
    }
    if (value == value.roundToDouble()) {
      return value.toStringAsFixed(0);
    }
    final decimals = value >= 100 ? 0 : (value >= 10 ? 1 : 2);
    return value.toStringAsFixed(decimals);
  }
}

/// A single sample selection drives both plots. Keep pointer updates inside
/// this subtree so inspecting a sample never rebuilds the results dialog.
class _WindowTrends extends StatefulWidget {
  const _WindowTrends({required this.samples});
  final List<Map<String, Object?>> samples;
  @override
  State<_WindowTrends> createState() => _WindowTrendsState();
}

class _WindowTrendsState extends State<_WindowTrends> {
  int? _selected;
  late bool latency;
  final points = <(double, double, double)>[];
  final series = <List<_ChartSeries>>[];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _prepare();
  }

  @override
  void didUpdateWidget(_WindowTrends oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.samples, oldWidget.samples)) _prepare();
  }

  void _prepare() {
    points.clear();
    series.clear();
    final theme = Theme.of(context);
    final windows = widget.samples;
    latency = windows.any((s) => s['p95LatencyMs'] is num);
    final key = latency ? 'p95LatencyMs' : 'bytesPerSecond';
    final divisor = latency ? 1 : 1048576;

    for (final window in windows) {
      final time = window['second'],
          ops = window['opsPerSecond'],
          value = window[key];
      if (time is! num ||
          ops is! num ||
          value is! num ||
          !time.isFinite ||
          !ops.isFinite ||
          !value.isFinite) {
        continue;
      }
      points.add((time.toDouble(), ops.toDouble(), value / divisor));
    }
    points.sort((a, b) => a.$1.compareTo(b.$1));
    for (final axis in [0, 1]) {
      series.add([
        _ChartSeries(
            id: axis == 0 ? 'Throughput' : 'Sample',
            color: axis == 0
                ? theme.colorScheme.primary
                : theme.colorScheme.tertiary,
            points: [
              for (final p in points)
                _ChartPoint(
                    label: '${p.$1}s', x: p.$1, value: axis == 0 ? p.$2 : p.$3)
            ])
      ]);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (points.length < 2) return const SizedBox.shrink();
    final index = (_selected ?? points.length - 1).clamp(0, points.length - 1);
    final current = points[index];
    Widget track(String label, int axis, String unit) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(
            '$label   ·   ${(axis == 0 ? current.$2 : current.$3).toStringAsFixed(1)} $unit',
            style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        LayoutBuilder(builder: (context, c) {
          const left = _LineChartPainter._leftPadding;
          final width = math.max(
              1.0, c.maxWidth - left - _LineChartPainter._rightPadding);
          final span = math.max(0.001, points.last.$1 - points.first.$1);
          void select(double dx) {
            final time = (dx - left) * span / width + points.first.$1;
            var near = 0, hi = points.length - 1;
            while (near < hi) {
              final mid = (near + hi) ~/ 2;
              if (points[mid].$1 < time) {
                near = mid + 1;
              } else {
                hi = mid;
              }
            }
            if (near > 0 &&
                time - points[near - 1].$1 < points[near].$1 - time) {
              near--;
            }
            if (index != near) setState(() => _selected = near);
          }

          return MouseRegion(
              onHover: (event) => select(event.localPosition.dx),
              child: GestureDetector(
                  onTapDown: (event) => select(event.localPosition.dx),
                  behavior: HitTestBehavior.opaque,
                  child: SizedBox(
                      key: ValueKey('benchmark-window-$axis'),
                      height: 138,
                      child: Stack(fit: StackFit.expand, children: [
                        CustomPaint(
                            painter: _LineChartPainter(
                                series: series[axis],
                                textColor: theme.colorScheme.onSurface,
                                gridColor: theme.colorScheme.outlineVariant,
                                area: true,
                                suffix: ' $unit',
                                smooth: false)),
                        Positioned(
                            left: left +
                                width * (current.$1 - points.first.$1) / span,
                            top: _LineChartPainter._topPadding,
                            bottom: _LineChartPainter._bottomPadding,
                            child: Container(
                                width: 1,
                                color: theme.colorScheme.onSurfaceVariant))
                      ]))));
        })
      ]);
    }

    return Padding(
        padding: const EdgeInsets.only(top: 18),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              children: [
                Text('Run samples  ·  ${current.$1.toStringAsFixed(1)} s',
                    style: theme.textTheme.titleMedium),
                Text('Hover or tap either chart to inspect the same window.',
                    style: theme.textTheme.bodySmall),
              ]),
          const SizedBox(height: 12),
          LayoutBuilder(builder: (context, c) {
            final first = track('Throughput', 0, 'ops/s');
            final second = track(latency ? 'P95 latency' : 'Bandwidth', 1,
                latency ? 'ms' : 'MiB/s');
            return c.maxWidth > 680
                ? Row(children: [
                    Expanded(child: first),
                    const SizedBox(width: 24),
                    Expanded(child: second)
                  ])
                : Column(children: [first, const SizedBox(height: 12), second]);
          })
        ]));
  }
}
