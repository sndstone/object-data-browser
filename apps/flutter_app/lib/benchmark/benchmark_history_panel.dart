import 'package:flutter/material.dart';

import '../controllers/app_controller.dart';
import '../models/domain_models.dart';
import 'benchmark_metrics.dart';

/// Benchmark history table with a two-run comparison.
///
/// Every value comes from the recorded run: a metric the run did not record
/// is shown as unavailable, never as zero, and the comparison names every
/// setting that differs between the two runs.
class BenchmarkHistoryPanel extends StatefulWidget {
  const BenchmarkHistoryPanel({
    super.key,
    required this.controller,
    required this.onOpen,
  });

  final AppController controller;

  /// Called after [AppController.selectBenchmarkRun] when a run is opened.
  final VoidCallback onOpen;

  @override
  State<BenchmarkHistoryPanel> createState() => _BenchmarkHistoryPanelState();
}

enum _HistoryFilter { all, completed, currentEndpoint }

/// Below this width the table becomes a list of run cards.
const double _tableMinWidth = 900;

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

String _two(int value) => value.toString().padLeft(2, '0');

String _dateLabel(DateTime time, {required bool withYear}) {
  final local = time.toLocal();
  final date = '${local.day} ${_months[local.month - 1]}';
  return withYear ? '$date ${local.year}' : date;
}

String _timeLabel(DateTime time, {bool seconds = false}) {
  final local = time.toLocal();
  final base = '${_two(local.hour)}:${_two(local.minute)}';
  return seconds ? '$base:${_two(local.second)}' : base;
}

String _statusLabel(String status) => switch (status) {
      'completed' => 'Completed',
      'stopped' => 'Stopped',
      'running' => 'Running',
      'paused' => 'Paused',
      'starting' => 'Starting',
      'failed' => 'Failed',
      '' => 'Unknown',
      _ => status[0].toUpperCase() + status.substring(1),
    };

bool _inProgress(String status) =>
    status == 'running' || status == 'starting' || status == 'paused';

String _workloadLabel(BenchmarkConfig config) => switch (config.workloadType) {
      'mixed' => 'Mixed',
      'write-heavy' => 'Write-heavy',
      'read-heavy' => 'Read-heavy',
      'custom' => 'Custom',
      '' => 'Unknown',
      final other => other,
    };

String _mixLabel(BenchmarkConfig config) => config.workloadType == 'custom'
    ? 'Custom ${config.readPercent}/${config.writePercent}/${config.deletePercent}'
        ' GET/PUT/DELETE'
    : _workloadLabel(config);

String _sizesLabel(BenchmarkConfig config) {
  if (config.objectSizes.isEmpty) return 'None';
  final sizes = [...config.objectSizes]..sort();
  return sizes.map(formatBenchmarkSize).join(', ');
}

String _lengthLabel(BenchmarkConfig config) =>
    config.testMode == 'operation-count'
        ? '${config.operationCount} ops'
        : '${config.durationSeconds} s';

/// Engine-reported average throughput. A run that has not produced a summary
/// and reports no throughput has no measurement yet.
double? _throughput(BenchmarkRun run) {
  final value = run.throughputOpsPerSecond;
  if (!value.isFinite || value < 0) return null;
  if (value == 0 && run.resultSummary == null) return null;
  return value;
}

double? _p95(BenchmarkRun run) {
  final value = run.resultSummary?.latencyPercentilesMs['p95'];
  return value != null && value.isFinite && value >= 0 ? value : null;
}

String _opsLabel(double? value) => value == null
    ? '—'
    : value >= 100
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(1);

String _msLabel(double? value) =>
    value == null ? '—' : '${value.toStringAsFixed(1)} ms';

/// One setting compared between two runs.
class _Setting {
  const _Setting(this.label, this.older, this.newer);
  final String label;
  final String older;
  final String newer;
  bool get differs => older != newer;
}

class _BenchmarkHistoryPanelState extends State<BenchmarkHistoryPanel> {
  /// Selected run ids in selection order; at most two.
  final List<String> _selected = [];
  _HistoryFilter _filter = _HistoryFilter.all;
  final GlobalKey _comparisonKey = GlobalKey();

  AppController get controller => widget.controller;

  void _toggle(String id, bool select) {
    setState(() {
      _selected.remove(id);
      if (select) {
        _selected.add(id);
        // Two runs are compared: a third choice replaces the earliest one.
        while (_selected.length > 2) {
          _selected.removeAt(0);
        }
      }
    });
  }

  void _open(BenchmarkRun run) {
    controller.selectBenchmarkRun(run.id);
    widget.onOpen();
  }

  void _showComparison() {
    final target = _comparisonKey.currentContext;
    if (target != null) {
      Scrollable.ensureVisible(target, alignment: 0.1);
    }
  }

  String _engineLabel(String engineId) {
    for (final engine in controller.engines) {
      if (engine.id == engineId) return engine.label;
    }
    if (engineId.isEmpty) return 'Unknown';
    return engineId[0].toUpperCase() + engineId.substring(1);
  }

  String _profileLabel(String profileId) {
    for (final profile in controller.profiles) {
      if (profile.id == profileId) {
        return profile.name.isEmpty ? profileId : profile.name;
      }
    }
    return profileId.isEmpty ? 'Unknown endpoint' : 'Removed endpoint';
  }

  List<BenchmarkRun> _filtered(List<BenchmarkRun> history) {
    final currentProfileId = controller.selectedProfile?.id;
    return switch (_filter) {
      _HistoryFilter.all => history,
      _HistoryFilter.completed =>
        history.where((run) => run.status == 'completed').toList(),
      _HistoryFilter.currentEndpoint => history
          .where((run) => run.config.profileId == currentProfileId)
          .toList(),
    };
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final history = controller.benchmarkHistory;
        final known = {for (final run in history) run.id};
        // Runs removed from history drop out of the comparison.
        _selected.removeWhere((id) => !known.contains(id));
        final visible = _filtered(history);
        final selectedRuns = [
          for (final id in _selected)
            for (final run in history)
              if (run.id == id) run,
        ]..sort((a, b) => a.startedAt.compareTo(b.startedAt));
        final withYear = history
                    .map((run) => run.startedAt.toLocal().year)
                    .toSet()
                    .length >
                1 ||
            history.any(
                (run) => run.startedAt.toLocal().year != DateTime.now().year);

        return Card(
          clipBehavior: Clip.antiAlias,
          child: LayoutBuilder(builder: (context, constraints) {
            final compact = constraints.maxWidth < 600;
            final padding = compact ? 14.0 : 20.0;
            final content = Padding(
              padding: EdgeInsets.all(padding),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _header(context, history, visible, selectedRuns),
                  const SizedBox(height: 16),
                  if (history.isEmpty)
                    _empty(context, 'No benchmark runs recorded yet.')
                  else if (visible.isEmpty)
                    _empty(context, 'No runs match this filter.')
                  else if (constraints.maxWidth - padding * 2 >=
                      MediaQuery.textScalerOf(context).scale(_tableMinWidth))
                    _table(context, visible, withYear)
                  else
                    _cards(context, visible, withYear),
                  if (history.isNotEmpty) ...[
                    const SizedBox(height: 20),
                    KeyedSubtree(
                      key: _comparisonKey,
                      child: _comparison(context, selectedRuns, withYear),
                    ),
                  ],
                ],
              ),
            );
            if (!constraints.hasBoundedHeight) return content;
            return SingleChildScrollView(
              key: const PageStorageKey('benchmark-history-scroll'),
              child: content,
            );
          }),
        );
      },
    );
  }

  Widget _header(
    BuildContext context,
    List<BenchmarkRun> history,
    List<BenchmarkRun> visible,
    List<BenchmarkRun> selectedRuns,
  ) {
    final theme = Theme.of(context);
    final profiles = {for (final run in history) run.config.profileId};
    final count = visible.length == history.length
        ? '${history.length} ${history.length == 1 ? 'run' : 'runs'}'
        : '${visible.length} of ${history.length} runs';
    final scope = profiles.isEmpty
        ? null
        : profiles.length == 1
            ? _profileLabel(profiles.first)
            : '${profiles.length} endpoints';
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('Benchmark history', style: theme.textTheme.titleLarge),
        const SizedBox(height: 4),
        Text(
          scope == null ? count : '$count  ·  $scope',
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ],
    );
    final canCompare = selectedRuns.length == 2;
    final actions = Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        PopupMenuButton<_HistoryFilter>(
          tooltip: 'Filter runs',
          initialValue: _filter,
          onSelected: (value) => setState(() => _filter = value),
          itemBuilder: (context) => [
            const PopupMenuItem(
                value: _HistoryFilter.all, child: Text('All runs')),
            const PopupMenuItem(
                value: _HistoryFilter.completed, child: Text('Completed runs')),
            PopupMenuItem(
              value: _HistoryFilter.currentEndpoint,
              enabled: controller.selectedProfile != null,
              child: const Text('Current endpoint'),
            ),
          ],
          child: ExcludeFocus(
            child: IgnorePointer(
              child: OutlinedButton.icon(
                onPressed: () {},
                icon: const Icon(Icons.filter_list, size: 18),
                label: Text(_filter == _HistoryFilter.all
                    ? 'Filter runs'
                    : _filter == _HistoryFilter.completed
                        ? 'Completed'
                        : 'Current endpoint'),
              ),
            ),
          ),
        ),
        FilledButton.icon(
          onPressed: canCompare ? _showComparison : null,
          icon: const Icon(Icons.compare_arrows, size: 18),
          label: Text(canCompare
              ? 'Compare 2 runs'
              : 'Select ${2 - selectedRuns.length} to compare'),
        ),
      ],
    );
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 16,
      runSpacing: 12,
      children: [title, actions],
    );
  }

  Widget _empty(BuildContext context, String message) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 40),
      child: Column(
        children: [
          Icon(Icons.hourglass_empty,
              size: 32,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6)),
          const SizedBox(height: 10),
          Text(message, textAlign: TextAlign.center),
        ],
      ),
    );
  }

  // Column flex weights: started, bucket, engine, workload, workers, status,
  // ops/s, p95. The open column has a fixed width.
  static const _flex = [15, 18, 11, 13, 10, 17, 10, 11];

  Widget _cell(int index, Widget child) => Expanded(
        flex: _flex[index],
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Align(
            alignment: Alignment.centerLeft,
            child: child,
          ),
        ),
      );

  /// User data may be shortened; the full value stays in a tooltip.
  Widget _userText(String text, TextStyle? style) => Tooltip(
        message: text,
        child: Text(text,
            style: style, maxLines: 1, overflow: TextOverflow.ellipsis),
      );

  Widget _table(BuildContext context, List<BenchmarkRun> runs, bool withYear) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final headStyle =
        theme.textTheme.labelLarge?.copyWith(color: scheme.onSurfaceVariant);
    final body = theme.textTheme.bodyMedium;
    // The open column grows with the text scale so its button never clips.
    final openWidth = MediaQuery.textScalerOf(context).scale(64) + 48;
    const heads = [
      'Started', 'Bucket', 'Engine', 'Workload', 'Workers', //
      'Status', 'Ops/s', 'P95',
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(children: [
              const SizedBox(width: 48),
              for (var i = 0; i < heads.length; i++)
                _cell(i, Text(heads[i], style: headStyle)),
              SizedBox(width: openWidth),
            ]),
          ),
          for (final run in runs) ...[
            Divider(height: 1, color: scheme.outlineVariant),
            Material(
              color: _selected.contains(run.id)
                  ? scheme.primaryContainer.withValues(alpha: 0.25)
                  : Colors.transparent,
              child: InkWell(
                onTap: () => _open(run),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 56),
                  child: Row(children: [
                    SizedBox(width: 48, child: _checkbox(run, withYear)),
                    _cell(
                        0,
                        Text(
                          '${_dateLabel(run.startedAt, withYear: withYear)}'
                          '  ${_timeLabel(run.startedAt)}',
                          style: body,
                        )),
                    _cell(
                        1,
                        _userText(
                            run.config.bucketName.isEmpty
                                ? '—'
                                : run.config.bucketName,
                            body)),
                    _cell(2,
                        Text(_engineLabel(run.config.engineId), style: body)),
                    _cell(3, Text(_workloadLabel(run.config), style: body)),
                    _cell(4,
                        Text('${run.config.concurrentThreads}', style: body)),
                    _cell(5, _StatusChip(status: run.status)),
                    _cell(6, Text(_opsLabel(_throughput(run)), style: body)),
                    _cell(7, Text(_msLabel(_p95(run)), style: body)),
                    SizedBox(
                      width: openWidth,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: _openButton(run, withYear),
                      ),
                    ),
                  ]),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _checkbox(BenchmarkRun run, bool withYear) {
    final when = '${_dateLabel(run.startedAt, withYear: withYear)} '
        '${_timeLabel(run.startedAt)}';
    return Semantics(
      label: 'Compare run started $when',
      child: Checkbox(
        value: _selected.contains(run.id),
        onChanged: (value) => _toggle(run.id, value ?? false),
      ),
    );
  }

  Widget _openButton(BenchmarkRun run, bool withYear) => Semantics(
        label: 'Open run started '
            '${_dateLabel(run.startedAt, withYear: withYear)} '
            '${_timeLabel(run.startedAt)}',
        excludeSemantics: true,
        button: true,
        child: TextButton(
          onPressed: () => _open(run),
          child: const Row(mainAxisSize: MainAxisSize.min, children: [
            Text('Open'),
            SizedBox(width: 2),
            Icon(Icons.chevron_right, size: 18),
          ]),
        ),
      );

  Widget _cards(BuildContext context, List<BenchmarkRun> runs, bool withYear) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted =
        theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final run in runs) ...[
          Material(
            color: _selected.contains(run.id)
                ? scheme.primaryContainer.withValues(alpha: 0.25)
                : Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: scheme.outlineVariant),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => _open(run),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 8, 8, 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _checkbox(run, withYear),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '${_dateLabel(run.startedAt, withYear: withYear)}'
                                '  ${_timeLabel(run.startedAt)}',
                                style: theme.textTheme.titleSmall,
                              ),
                              _StatusChip(status: run.status),
                            ],
                          ),
                          const SizedBox(height: 6),
                          _userText(
                            run.config.bucketName.isEmpty
                                ? '—'
                                : run.config.bucketName,
                            theme.textTheme.bodyMedium,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${_engineLabel(run.config.engineId)}  ·  '
                            '${_workloadLabel(run.config)}  ·  '
                            '${run.config.concurrentThreads} workers',
                            style: muted,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${_opsLabel(_throughput(run))} ops/s  ·  '
                            'P95 ${_msLabel(_p95(run))}',
                            style: muted,
                          ),
                        ],
                      ),
                    ),
                    _openButton(run, withYear),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
        ],
      ],
    );
  }

  List<_Setting> _settings(BenchmarkRun older, BenchmarkRun newer) {
    String checksum(BenchmarkConfig c) =>
        c.validateChecksum ? 'On (${c.checksumAlgorithm})' : 'Off';
    String data(BenchmarkConfig c) =>
        '${c.randomData ? 'Random' : 'Repeated'}, '
        '${c.inMemoryData ? 'in memory' : 'streamed'}';
    final a = older.config;
    final b = newer.config;
    var endpointA = _profileLabel(a.profileId);
    var endpointB = _profileLabel(b.profileId);
    if (a.profileId != b.profileId && endpointA == endpointB) {
      // Two profiles with the same name are still different endpoints.
      endpointA = '$endpointA (${a.profileId})';
      endpointB = '$endpointB (${b.profileId})';
    }
    return [
      _Setting('Endpoint', endpointA, endpointB),
      _Setting('Bucket', a.bucketName, b.bucketName),
      _Setting('Engine', _engineLabel(a.engineId), _engineLabel(b.engineId)),
      _Setting('Workers', '${a.concurrentThreads}', '${b.concurrentThreads}'),
      _Setting('Operation mix', _mixLabel(a), _mixLabel(b)),
      _Setting('Object sizes', _sizesLabel(a), _sizesLabel(b)),
      _Setting('Run length', _lengthLabel(a), _lengthLabel(b)),
      _Setting('Object count', '${a.objectCount}', '${b.objectCount}'),
      _Setting('Delete mode', a.deleteMode, b.deleteMode),
      _Setting('Pool connections', '${a.maxPoolConnections}',
          '${b.maxPoolConnections}'),
      _Setting('Checksum', checksum(a), checksum(b)),
      _Setting('Test data', data(a), data(b)),
      _Setting('Data cache', '${a.dataCacheMb} MB', '${b.dataCacheMb} MB'),
      _Setting('Connect timeout', '${a.connectTimeoutSeconds} s',
          '${b.connectTimeoutSeconds} s'),
      _Setting('Read timeout', '${a.readTimeoutSeconds} s',
          '${b.readTimeoutSeconds} s'),
      _Setting('Debug logging', a.debugMode ? 'On' : 'Off',
          b.debugMode ? 'On' : 'Off'),
      _Setting('Max attempts', '${a.maxAttempts}', '${b.maxAttempts}'),
      _Setting('Reduced logging', a.reducedLogging ? 'On' : 'Off',
          b.reducedLogging ? 'On' : 'Off'),
    ];
  }

  Widget _comparison(
      BuildContext context, List<BenchmarkRun> runs, bool withYear) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final heading = Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.compare_arrows, size: 20, color: scheme.primary),
      const SizedBox(width: 8),
      Flexible(
          child: Text('Selected runs', style: theme.textTheme.titleMedium)),
    ]);
    final muted =
        theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant);
    if (runs.length < 2) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          heading,
          const SizedBox(height: 8),
          Text(
            runs.isEmpty
                ? 'Select two runs to compare their throughput and latency.'
                : 'Select one more run to compare.',
            style: muted,
          ),
        ],
      );
    }
    final older = runs[0];
    final newer = runs[1];
    final sameDay = _dateLabel(older.startedAt, withYear: true) ==
        _dateLabel(newer.startedAt, withYear: true);
    final sameMinute =
        sameDay && _timeLabel(older.startedAt) == _timeLabel(newer.startedAt);
    String when(BenchmarkRun run) {
      final time = _timeLabel(run.startedAt, seconds: sameMinute);
      return sameDay
          ? time
          : '${_dateLabel(run.startedAt, withYear: withYear)} $time';
    }

    final settings = _settings(older, newer);
    final differing = settings.where((s) => s.differs).toList();
    final warnings = <String>[
      for (final run in runs)
        if (_inProgress(run.status))
          '${when(run)} is still ${_statusLabel(run.status).toLowerCase()}; '
              'its numbers will change.'
        else if (run.status != 'completed')
          '${when(run)} ${run.status == 'stopped' ? 'was stopped early' : 'did not complete'}; '
              'its numbers cover a partial run.',
    ];

    final metrics = Wrap(
      spacing: 32,
      runSpacing: 16,
      children: [
        _MetricDelta(
          label: 'Average throughput',
          older: _throughput(older),
          newer: _throughput(newer),
          format: _opsLabel,
          unit: 'ops/s',
          higherIsBetter: true,
        ),
        _MetricDelta(
          label: 'P95 latency',
          older: _p95(older),
          newer: _p95(newer),
          format: (v) => v == null ? '—' : v.toStringAsFixed(1),
          unit: 'ms',
          higherIsBetter: false,
        ),
        _settingsSummary(context, settings, differing),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 16,
          runSpacing: 4,
          children: [
            heading,
            Text('${when(newer)} compared with ${when(older)}', style: muted),
          ],
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: metrics,
        ),
        const SizedBox(height: 10),
        if (differing.isEmpty)
          Text(
            'Both runs used the same endpoint profile, operation mix, object sizes '
            'and performance settings.',
            style: muted,
          )
        else ...[
          _Notice(
            text: differing.length == 1
                ? '1 setting differs, so the change may not come from the '
                    'endpoint alone.'
                : '${differing.length} settings differ, so the change may '
                    'not come from the endpoint alone.',
          ),
          const SizedBox(height: 8),
          for (final setting in differing)
            Padding(
              padding: const EdgeInsets.only(left: 28, bottom: 4),
              child: Text(
                '${setting.label}: ${setting.older} → ${setting.newer}',
                style: theme.textTheme.bodyMedium,
              ),
            ),
        ],
        for (final warning in warnings) ...[
          const SizedBox(height: 8),
          _Notice(text: warning),
        ],
      ],
    );
  }

  Widget _settingsSummary(
      BuildContext context, List<_Setting> settings, List<_Setting> differing) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final byLabel = {for (final s in settings) s.label: s};
    final key = ['Engine', 'Workers', 'Run length']
        .map((l) => byLabel[l]!)
        .where((s) => !s.differs)
        .map((s) => s.label == 'Workers' ? '${s.newer} workers' : s.newer)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(differing.isEmpty ? 'Matching settings' : 'Settings',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant)),
        const SizedBox(height: 6),
        Text(
          differing.isEmpty
              ? key.join('  ·  ')
              : '${differing.length} differ'
                  '${key.isEmpty ? '' : '  ·  same ${key.join(', ')}'}',
          style: theme.textTheme.titleMedium,
        ),
      ],
    );
  }
}

class _MetricDelta extends StatelessWidget {
  const _MetricDelta({
    required this.label,
    required this.older,
    required this.newer,
    required this.format,
    required this.unit,
    required this.higherIsBetter,
  });

  final String label;
  final double? older;
  final double? newer;
  final String Function(double?) format;
  final String unit;
  final bool higherIsBetter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final value = theme.textTheme.titleLarge;
    final a = older;
    final b = newer;
    Widget? delta;
    if (a == null || b == null) {
      delta = Text('Not measured in both runs',
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: scheme.onSurfaceVariant));
    } else if (a > 0) {
      final change = (b - a) / a * 100;
      final flat = change.abs() < 0.05;
      final better = higherIsBetter ? change > 0 : change < 0;
      final dark = scheme.brightness == Brightness.dark;
      final color = flat
          ? scheme.onSurfaceVariant
          : better
              ? (dark ? Colors.green.shade300 : Colors.green.shade800)
              : scheme.error;
      final text = flat
          ? 'No change'
          : '${change > 0 ? '+' : '−'}${change.abs().toStringAsFixed(1)}%';
      delta = Semantics(
        label: flat ? 'No change' : '$text, ${better ? 'better' : 'worse'}',
        excludeSemantics: true,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (!flat) ...[
              Icon(change > 0 ? Icons.trending_up : Icons.trending_down,
                  size: 16, color: color),
              const SizedBox(width: 4),
            ],
            Text(text,
                style: theme.textTheme.labelLarge?.copyWith(color: color)),
          ]),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label,
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant)),
        const SizedBox(height: 6),
        Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(format(a), style: value),
                const Icon(Icons.arrow_forward, size: 20),
                Text('${format(b)} $unit', style: value),
              ],
            ),
            if (delta != null) delta,
          ],
        ),
      ],
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.colorScheme.brightness == Brightness.dark;
    final color = dark ? Colors.orange.shade300 : Colors.orange.shade900;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.info_outline, size: 18, color: color),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: theme.textTheme.bodyMedium)),
      ],
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.status});
  final String status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    Color tone(MaterialColor c) => dark ? c.shade300 : c.shade800;
    final (color, icon) = switch (status) {
      'completed' => (tone(Colors.green), Icons.check_circle_outline),
      'running' => (tone(Colors.blue), Icons.play_circle_outline),
      'starting' => (tone(Colors.blue), Icons.hourglass_top),
      'paused' => (tone(Colors.orange), Icons.pause_circle_outline),
      'stopped' => (tone(Colors.orange), Icons.error_outline),
      'failed' => (scheme.error, Icons.cancel_outlined),
      _ => (scheme.onSurfaceVariant, Icons.circle_outlined),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            _statusLabel(status),
            style: Theme.of(context)
                .textTheme
                .labelLarge
                ?.copyWith(color: color, fontWeight: FontWeight.w600),
          ),
        ),
      ]),
    );
  }
}
