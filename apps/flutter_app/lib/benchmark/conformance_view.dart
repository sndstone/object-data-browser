import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../conformance/conformance_controller.dart';
import '../conformance/conformance_export.dart';
import '../conformance/conformance_models.dart';
import '../conformance/conformance_suite.dart';
import '../controllers/app_controller.dart';
import '../models/domain_models.dart';
import '../widgets/app_switch.dart';
import '../widgets/compact_selector.dart';

enum _ConformanceTab { setup, results, matrix }

enum _ResultFilter { all, problems, deviations, unsupported, skipped }

enum _MatrixFilter { all, differences, problems }

class _StatusPalette {
  const _StatusPalette({
    required this.background,
    required this.foreground,
    required this.icon,
    required this.badgeLabel,
  });

  final Color background;
  final Color foreground;
  final IconData icon;
  final String badgeLabel;
}

/// Desktop-only S3 API conformance view inside the Benchmark workspace.
class ConformanceView extends StatefulWidget {
  const ConformanceView({super.key, required this.controller});

  final AppController controller;

  @override
  State<ConformanceView> createState() => _ConformanceViewState();
}

class _ConformanceViewState extends State<ConformanceView> {
  static const String _allPhasesSentinel = '__all__';

  _ConformanceTab _tab = _ConformanceTab.setup;
  _ResultFilter _filter = _ResultFilter.all;
  _MatrixFilter _matrixFilter = _MatrixFilter.all;
  ConformancePhase? _matrixPhase;
  String? _engine;
  String? _expandedCheckId;
  Timer? _elapsedTimer;
  final _elapsedTick = ValueNotifier<int>(0);
  late final TextEditingController _baseName;
  late final TextEditingController _kmsKey;
  late final TextEditingController _listLimits;

  ConformanceController get conformance => widget.controller.conformance;

  @override
  void initState() {
    super.initState();
    _baseName = TextEditingController(text: conformance.config.baseBucketName);
    _kmsKey = TextEditingController(text: conformance.config.kmsKeyId);
    _listLimits = TextEditingController(
        text: conformance.config.additionalListLimits.join(', '));
    final installed = widget.controller.engines
        .where((e) => e.available && ConformanceController.supportsEngine(e))
        .map((e) => e.id)
        .toList();
    final selected =
        conformance.config.engineIds.where(installed.contains).toList();
    if (selected.isEmpty && installed.isNotEmpty) {
      final active = installed.contains(widget.controller.activeEngineId)
          ? widget.controller.activeEngineId
          : installed.first;
      conformance.config = conformance.config.copyWith(engineIds: [active]);
    } else if (selected.length != conformance.config.engineIds.length) {
      conformance.config = conformance.config.copyWith(engineIds: selected);
    }
    conformance.addListener(_syncElapsedTimer);
    _syncElapsedTimer();
  }

  void _syncElapsedTimer() {
    if (conformance.running) {
      _elapsedTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted && conformance.running) _elapsedTick.value++;
      });
    } else {
      _elapsedTimer?.cancel();
      _elapsedTimer = null;
    }
  }

  @override
  void dispose() {
    conformance.removeListener(_syncElapsedTimer);
    _elapsedTimer?.cancel();
    _elapsedTick.dispose();
    _baseName.dispose();
    _kmsKey.dispose();
    _listLimits.dispose();
    super.dispose();
  }

  double _textScale(BuildContext context) =>
      (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(1.0, 2.5);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: conformance,
      builder: (context, _) => LayoutBuilder(builder: (context, constraints) {
        final textScale = _textScale(context);
        final wide = constraints.maxWidth >= 1180 &&
            MediaQuery.textScalerOf(context).scale(14) < 22;
        final wrapTabs = constraints.maxWidth < 480 * textScale;
        final displayEngines = conformance.displayEngines;
        final running = conformance.running;
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              CompactSelector<_ConformanceTab>(
                selected: _tab,
                onChanged: (value) => setState(() => _tab = value),
                wrap: wrapTabs,
                options: [
                  const CompactSelectorOption(
                    value: _ConformanceTab.setup,
                    label: 'Setup & run',
                    icon: Icons.fact_check_outlined,
                  ),
                  CompactSelectorOption(
                    value: _ConformanceTab.results,
                    label: displayEngines.isEmpty
                        ? 'Results'
                        : running
                            ? 'Results (${displayEngines.length} · live)'
                            : 'Results (${displayEngines.length})',
                    icon: Icons.rule,
                  ),
                  CompactSelectorOption(
                    value: _ConformanceTab.matrix,
                    label: running
                        ? 'Compatibility matrix (live)'
                        : 'Compatibility matrix',
                    icon: Icons.grid_on,
                  ),
                ],
              ),
              if (running) ...[
                const SizedBox(height: 8),
                _liveStatusBanner(context),
              ],
              const SizedBox(height: 10),
              Expanded(
                child: switch (_tab) {
                  _ConformanceTab.setup => wide
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                              Expanded(flex: 7, child: _setupCard(context)),
                              const SizedBox(width: 10),
                              Expanded(flex: 4, child: _progressCard(context)),
                            ])
                      : ListView(
                          key: const ValueKey('conformance-setup-list'),
                          children: [
                            _setupCard(context, scroll: false),
                            const SizedBox(height: 10),
                            _progressCard(context, scroll: false),
                          ],
                        ),
                  _ConformanceTab.results => _resultsCard(context),
                  _ConformanceTab.matrix => _matrixCard(context),
                },
              ),
            ]);
      }),
    );
  }

  // --------------------------------------------------------- live status bar

  Widget _liveStatusBanner(BuildContext context) {
    final theme = Theme.of(context);
    final report = conformance.current;
    final progress = conformance.progress;
    final live = conformance.liveChecks;
    final engineIds = report?.config.engineIds ?? const <String>[];
    final engineCount = engineIds.length;
    final engineIndex = ((report?.engines.length ?? 0) + 1)
        .clamp(1, engineCount == 0 ? 1 : engineCount);
    final overall = conformance.overallProgress;
    final percent = overall == null ? null : (overall * 100).round();
    return Card(
      key: const ValueKey('conformance-live-banner'),
      color: theme.colorScheme.primaryContainer.withValues(alpha: 0.28),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Wrap(
            spacing: 12,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  Text(
                    'Running ${_engineShortName(conformance.liveEngine ?? '')} ($engineIndex of $engineCount)',
                    style: theme.textTheme.titleSmall,
                  ),
                  Text(
                    '${progress?.phase.label ?? 'Starting'}'
                    '${progress?.currentCheck == null ? '' : ' · ${progress!.currentCheck}'}',
                    style: theme.textTheme.bodySmall,
                  ),
                  ValueListenableBuilder<int>(
                    valueListenable: _elapsedTick,
                    builder: (context, _, __) => Text(
                      '${live.length} checks'
                      '${percent == null ? '' : ' · $percent%'}'
                      ' · ${report == null ? '0s' : _elapsed(report.startedAt)}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
              OutlinedButton.icon(
                key: const ValueKey('conformance-banner-stop'),
                onPressed: conformance.stopping ? null : conformance.stop,
                icon: const Icon(Icons.stop, size: 16),
                label: Text(conformance.stopping ? 'Stopping…' : 'Stop'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: overall),
          if (engineIds.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final id in engineIds) _engineQueueChip(context, id),
            ]),
          ],
        ]),
      ),
    );
  }

  Widget _engineQueueChip(BuildContext context, String engineId) {
    final theme = Theme.of(context);
    final state = conformance.engineQueueState(engineId);
    final finished = conformance.current?.engines
        .where((e) => e.engineId == engineId)
        .firstOrNull;
    final name = _engineShortName(engineId);
    final (icon, color, detail) = switch (state) {
      ConformanceEngineQueueState.completed => (
          Icons.check_circle,
          theme.colorScheme.primary,
          '$name: ${finished?.count(ConformanceStatus.pass) ?? 0} pass',
        ),
      ConformanceEngineQueueState.running => (
          Icons.play_circle_fill,
          theme.colorScheme.tertiary,
          '$name: running (${conformance.liveChecks.length})',
        ),
      ConformanceEngineQueueState.queued => (
          Icons.schedule,
          theme.colorScheme.onSurfaceVariant,
          '$name: queued',
        ),
      ConformanceEngineQueueState.cancelled => (
          Icons.stop_circle_outlined,
          theme.colorScheme.onSurfaceVariant,
          '$name: cancelled',
        ),
      ConformanceEngineQueueState.failed => (
          Icons.error,
          theme.colorScheme.error,
          '$name: failed',
        ),
    };
    return Chip(
      avatar: Icon(icon, size: 16, color: color),
      label: Text(detail),
      visualDensity: VisualDensity.compact,
    );
  }

  // ---------------------------------------------------------------- setup

  Widget _setupCard(BuildContext context, {bool scroll = true}) {
    final theme = Theme.of(context);
    final profile = widget.controller.selectedProfile;
    final engines =
        widget.controller.engines.where((e) => e.desktopSupported).toList();
    final supportedEngines =
        engines.where(ConformanceController.supportsEngine).toList();
    final unsupportedEngines =
        engines.where((e) => !ConformanceController.supportsEngine(e)).toList();
    final config = conformance.config;
    final running = conformance.running;
    final listLimits = ConformanceConfig.parseListLimits(_listLimits.text);
    final textScale = _textScale(context);

    final baseField = TextField(
      key: const ValueKey('conformance-base-name'),
      controller: _baseName,
      enabled: !running,
      decoration: InputDecoration(
        labelText: 'Base bucket name',
        helperMaxLines: 5,
        helperText: 'A unique suffix is added for each run.',
        errorText: ConformanceConfig.validateBaseName(_baseName.text.trim()),
      ),
      onChanged: (value) => conformance
          .updateConfig(config.copyWith(baseBucketName: value.trim())),
    );

    final listLimitsField = TextField(
      controller: _listLimits,
      enabled: !running,
      decoration: InputDecoration(
        labelText: 'Extra max-keys',
        hintText: '8, 25',
        helperMaxLines: 5,
        helperText: 'Optional. Up to five values from 0 to 1,000.',
        errorText: listLimits == null
            ? 'Enter up to five integers from 0 to 1,000.'
            : null,
        errorMaxLines: 3,
      ),
      onChanged: (value) {
        final parsed = ConformanceConfig.parseListLimits(value);
        if (parsed == null) {
          setState(() {});
        } else {
          conformance
              .updateConfig(config.copyWith(additionalListLimits: parsed));
        }
      },
    );

    final children = <Widget>[
      Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 4,
        children: [
          _inlineHeader(
              context, Icons.fact_check_outlined, 'S3 API conformance'),
          Text(
            profile == null
                ? 'No profile selected'
                : '${profile.name} · ${_endpointLabel(profile)}',
            style: theme.textTheme.bodySmall,
          ),
        ],
      ),
      const SizedBox(height: 6),
      Text(
        'Compare SDK behavior against the S3 specification on this endpoint.',
        style: theme.textTheme.bodySmall,
      ),
      const SizedBox(height: 16),
      LayoutBuilder(
        builder: (context, fieldConstraints) {
          if (fieldConstraints.maxWidth >= 560 * textScale) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: baseField),
                const SizedBox(width: 12),
                Expanded(child: listLimitsField),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              baseField,
              const SizedBox(height: 12),
              listLimitsField,
            ],
          );
        },
      ),
      const SizedBox(height: 18),
      Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          Text('Engines', style: theme.textTheme.titleMedium),
          TextButton(
            key: const ValueKey('conformance-select-all'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: running
                ? null
                : () => conformance.updateConfig(config.copyWith(engineIds: [
                      for (final e in supportedEngines)
                        if (e.available) e.id,
                    ])),
            child: const Text('Select all supported'),
          ),
        ],
      ),
      const SizedBox(height: 10),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final engine in supportedEngines)
            Tooltip(
              message: engine.available
                  ? '${engine.label} ${engine.version}'
                  : '${engine.label} is not installed',
              child: FilterChip(
                key: ValueKey('conformance-engine-${engine.id}'),
                label: Text(_engineSdkLabel(engine.id, fallback: engine.label)),
                selected: config.engineIds.contains(engine.id),
                onSelected: running || !engine.available
                    ? null
                    : (selected) {
                        final ids = [
                          ...config.engineIds.where((id) => id != engine.id),
                          if (selected) engine.id,
                        ];
                        ids.sort((a, b) => engines
                            .indexWhere((e) => e.id == a)
                            .compareTo(engines.indexWhere((e) => e.id == b)));
                        conformance
                            .updateConfig(config.copyWith(engineIds: ids));
                      },
              ),
            ),
          for (final engine in unsupportedEngines)
            Tooltip(
              message:
                  '${engine.label} is a raw HTTP performance engine and does not run the SDK conformance harness',
              child: Padding(
                key: ValueKey('conformance-engine-${engine.id}'),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                child: Text(
                  '${_engineShortName(engine.id)} unavailable',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            ),
        ],
      ),
      const SizedBox(height: 18),
      const Divider(height: 1),
      const SizedBox(height: 16),
      Text('Stages and options', style: theme.textTheme.titleMedium),
      const SizedBox(height: 8),
      AppSwitchTile(
        key: const ValueKey('conformance-object-lock'),
        value: config.includeObjectLock,
        onChanged: running
            ? null
            : (v) =>
                conformance.updateConfig(config.copyWith(includeObjectLock: v)),
        title: const Text('Object Lock bucket'),
        subtitle: const Text(
          'Test governance retention and legal holds.',
        ),
      ),
      AppSwitchTile(
        value: config.includeShortCompliance,
        onChanged: running || !config.includeObjectLock
            ? null
            : (v) => conformance
                .updateConfig(config.copyWith(includeShortCompliance: v)),
        title: const Text('Short COMPLIANCE check'),
        subtitle: const Text(
          'Lock one object for 5 seconds and wait for expiry.',
        ),
      ),
      AppSwitchTile(
        value: config.includeSseC,
        onChanged: running
            ? null
            : (v) => conformance.updateConfig(config.copyWith(includeSseC: v)),
        title: const Text('SSE-C checks'),
        subtitle: Text(profile != null && !_allowsCustomerKeys(profile)
            ? 'Skipped for this endpoint: customer keys are sent only over HTTPS or to a loopback address.'
            : 'Use temporary customer keys for this run.'),
      ),
      AppSwitchTile(
        value: config.includeSseKms,
        onChanged: running
            ? null
            : (v) =>
                conformance.updateConfig(config.copyWith(includeSseKms: v)),
        title: const Text('SSE-KMS check'),
        subtitle: const Text(
          'Use the endpoint default or specify a key below.',
        ),
      ),
      if (config.includeSseKms)
        Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 4),
          child: TextField(
            controller: _kmsKey,
            enabled: !running,
            decoration: const InputDecoration(
              labelText: 'KMS key ID',
              helperMaxLines: 5,
              helperText:
                  'Key ID, ARN or alias. Leave empty to use the endpoint default.',
            ),
            onChanged: (value) => conformance
                .updateConfig(config.copyWith(kmsKeyId: value.trim())),
          ),
        ),
    ];

    return Card(
      clipBehavior: Clip.antiAlias,
      child: scroll
          ? ListView(
              key: const ValueKey('conformance-setup-list'),
              padding: const EdgeInsets.all(16),
              children: children)
          : Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: children)),
    );
  }

  Future<void> _confirmForceStop(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Stop without cleanup?'),
        content: const Text(
          'The test buckets and their objects stay on the endpoint. Locked objects can only be deleted after their retention ends.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Stop')),
        ],
      ),
    );
    if (confirmed == true) conformance.forceStop();
  }

  Widget _progressCard(BuildContext context, {bool scroll = true}) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final profile = widget.controller.selectedProfile;
    final config = conformance.config;
    final blocked =
        conformance.blockedReason(profile, widget.controller.engines);
    final listLimits = ConformanceConfig.parseListLimits(_listLimits.text);
    final progress = conformance.progress;
    final running = conformance.running;
    final report = conformance.current;
    final live = conformance.liveChecks;
    final counts = {
      for (final status in ConformanceStatus.values)
        status: live.where((c) => c.status == status).length,
    };
    final engineCount = report?.config.engineIds.length ?? 0;
    final engineIndex = ((report?.engines.length ?? 0) + 1)
        .clamp(1, engineCount == 0 ? 1 : engineCount);
    final engineFraction = progress == null
        ? null
        : (progress.completed / conformanceEstimatedChecks).clamp(0.0, 1.0);
    final enginePercent =
        engineFraction == null ? null : (engineFraction * 100).round();

    final selectedEngineSummary = config.engineIds.isEmpty
        ? 'No engines selected'
        : config.engineIds.map((id) => _engineSdkLabel(id)).join(', ');
    final warningColor = _warningForeground(theme);

    final bodyChildren = <Widget>[
      _inlineHeader(
        context,
        running ? Icons.timeline : Icons.rule,
        running ? 'Live progress' : 'Before you run',
      ),
      const SizedBox(height: 12),
      if (!running) ...[
        Text(
          profile?.name ?? 'No profile selected',
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 2),
        Text(
          profile == null
              ? selectedEngineSummary
              : profile.region.trim().isEmpty
                  ? selectedEngineSummary
                  : '$selectedEngineSummary · ${profile.region}',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.65),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.85),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Temporary resources', style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              Text(
                'Each engine creates test buckets and objects, then attempts to delete them during cleanup.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              Text(
                'Requests and storage may incur charges.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: warningColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        AppSwitchTile(
          key: const ValueKey('conformance-retain'),
          value: config.retainBucketsOnFailure,
          onChanged: running
              ? null
              : (v) => conformance
                  .updateConfig(config.copyWith(retainBucketsOnFailure: v)),
          title: const Text('Keep buckets when checks fail'),
          subtitle: Text(
            config.retainBucketsOnFailure
                ? 'Locks and uploads are released, but failed buckets stay on the endpoint for inspection.'
                : 'Cleanup will run even if a check fails. Verify the cleanup report when the run finishes.',
          ),
        ),
        if (report != null) ...[
          const SizedBox(height: 10),
          const Divider(height: 1),
          const SizedBox(height: 10),
          Text(
            'Last run finished ${_time(report.finishedAt ?? report.startedAt)} '
            '(${_duration(report.startedAt, report.finishedAt)}).',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 6),
          for (final engine in report.engines)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                '${_engineShortName(engine.engineId)}: '
                '${engine.count(ConformanceStatus.pass)} pass, '
                '${engine.count(ConformanceStatus.fail)} fail, '
                '${engine.count(ConformanceStatus.warn)} with variance, '
                '${engine.count(ConformanceStatus.rejected)} rejected, '
                '${engine.count(ConformanceStatus.unsupported)} unsupported',
                style: theme.textTheme.bodySmall,
              ),
            ),
          if (report.engines.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: [
              OutlinedButton.icon(
                onPressed: () => setState(() => _tab = _ConformanceTab.matrix),
                icon: const Icon(Icons.grid_on, size: 18),
                label: const Text('Compatibility matrix'),
              ),
              TextButton.icon(
                onPressed: () => setState(() => _tab = _ConformanceTab.results),
                icon: const Icon(Icons.rule, size: 18),
                label: const Text('Results'),
              ),
            ]),
          ],
        ],
      ] else ...[
        ValueListenableBuilder<int>(
          valueListenable: _elapsedTick,
          builder: (context, _, __) => Text(
            'Engine ${_engineShortName(conformance.liveEngine ?? '')} ($engineIndex of $engineCount)'
            '${conformance.liveEngineStartedAt == null ? '' : ' · ${_elapsed(conformance.liveEngineStartedAt!)}'}',
            style: theme.textTheme.bodyMedium,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          progress == null
              ? 'Starting…'
              : '${progress.phase.label}: ${progress.phase.description}',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        LinearProgressIndicator(value: engineFraction),
        const SizedBox(height: 6),
        Text(
          '${live.length} checks complete'
          '${enginePercent == null ? '' : ' ($enginePercent%)'}'
          '${progress?.currentCheck == null ? '' : ' · now ${progress!.currentCheck}'}',
          style: theme.textTheme.bodySmall,
        ),
        if (conformance.stopping)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Stopping after the current call, then cleaning up.',
                style: theme.textTheme.bodySmall),
          ),
        const SizedBox(height: 10),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final status in ConformanceStatus.values)
            if (counts[status]! > 0)
              _statusCountPill(context, status, counts[status]!),
        ]),
        const SizedBox(height: 12),
        Text('Latest checks', style: theme.textTheme.titleSmall),
        const SizedBox(height: 6),
        for (final check in live.reversed.take(12))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _statusIcon(context, check.status),
              const SizedBox(width: 6),
              Expanded(
                child: Text('${check.id} · ${check.phase.label}',
                    style: theme.textTheme.bodySmall),
              ),
              const SizedBox(width: 6),
              Text(
                '${check.callLatencyMs.toStringAsFixed(1)} ms',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ]),
          ),
      ],
    ];

    final footer = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (blocked != null && !running)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              blocked,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
        if (conformance.lastError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              conformance.lastError!,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
        if (!running) ...[
          if (report == null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                'Progress and recent checks will appear here during the run.',
                style: theme.textTheme.bodySmall,
              ),
            ),
          FilledButton.icon(
            key: const ValueKey('conformance-run'),
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(42),
            ),
            onPressed: blocked != null || profile == null || listLimits == null
                ? null
                : () async {
                    final finished = await conformance.start(
                        profile: profile, engines: widget.controller.engines);
                    if (mounted &&
                        finished != null &&
                        finished.engines.isNotEmpty) {
                      setState(() {
                        _tab = _ConformanceTab.results;
                        _engine = finished.engines.first.engineId;
                      });
                    }
                  },
            icon: const Icon(Icons.play_arrow),
            label: const Text('Run conformance'),
          ),
        ] else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('conformance-stop'),
                onPressed: !conformance.stopping ? conformance.stop : null,
                icon: const Icon(Icons.stop),
                label: const Text('Stop and clean up'),
              ),
              TextButton(
                onPressed: () => _confirmForceStop(context),
                child: const Text('Stop without cleanup'),
              ),
            ],
          ),
      ],
    );

    return Card(
      clipBehavior: Clip.antiAlias,
      child: scroll
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: bodyChildren,
                  ),
                ),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: footer,
                ),
              ],
            )
          : Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ...bodyChildren,
                  const SizedBox(height: 12),
                  const Divider(height: 1),
                  const SizedBox(height: 12),
                  footer,
                ],
              ),
            ),
    );
  }

  // -------------------------------------------------------------- results

  Widget _resultsCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final report = conformance.displayReport;
    if (report == null || report.engines.isEmpty) {
      return Card(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              conformance.running
                  ? 'Waiting for the first check to finish…'
                  : 'Run conformance to see results.',
              style: theme.textTheme.bodyMedium,
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }
    final engineId = report.engines.any((e) => e.engineId == _engine)
        ? _engine!
        : report.engines.first.engineId;
    final run = report.engines.firstWhere((e) => e.engineId == engineId);
    final isLiveRun = run.status == ConformanceRunStatus.running;
    final focused =
        _expandedCheckId == null ? null : run.check(_expandedCheckId!);
    final checks =
        run.checks.where((c) => c != focused && _matchesFilter(c)).toList();
    final byPhase = <ConformancePhase, List<ConformanceCheckResult>>{};
    for (final check in checks) {
      byPhase.putIfAbsent(check.phase, () => []).add(check);
    }
    final mean = run.meanCallLatencyMs;
    final textScale = _textScale(context);

    return Card(
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final cardWidth = math.max(0.0, constraints.maxWidth - 32);
          final wideRow = cardWidth >= 680 * textScale;
          return ListView(
            key: const ValueKey('conformance-results-list'),
            padding: const EdgeInsets.all(16),
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 10,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${_engineSdkLabel(run.engineId)} checks${isLiveRun ? ' · live' : ''}',
                        style: theme.textTheme.titleLarge,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          report.profileName,
                          run.endpoint,
                          run.pathStyle ? 'path-style' : 'virtual-hosted',
                        ].where((part) => part.trim().isNotEmpty).join(' · '),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (conformance.history.length > 1 &&
                          !conformance.running)
                        PopupMenuButton<ConformanceReport>(
                          tooltip: 'Earlier runs',
                          onSelected: conformance.select,
                          itemBuilder: (context) => [
                            for (final item in conformance.history)
                              PopupMenuItem(
                                value: item,
                                child: Text(
                                    '${item.profileName} · ${_time(item.startedAt)}'),
                              ),
                          ],
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 7),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: scheme.outlineVariant),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.history, size: 17),
                                const SizedBox(width: 6),
                                Text('Earlier runs',
                                    style: theme.textTheme.labelLarge),
                              ],
                            ),
                          ),
                        ),
                      OutlinedButton.icon(
                        onPressed: () =>
                            _exportReport(context, report, markdown: true),
                        icon: const Icon(Icons.description_outlined, size: 17),
                        label: const Text('Save Markdown'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(
                              text: ConformanceExport.markdown(report)));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                    content: Text('Markdown report copied.')));
                          }
                        },
                        icon: const Icon(Icons.copy, size: 17),
                        label: const Text('Copy Markdown'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () =>
                            _exportReport(context, report, markdown: false),
                        icon: const Icon(Icons.data_object, size: 17),
                        label: const Text('Save JSON'),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 8,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (final engine in report.engines)
                        _pillChoiceChip(
                          context,
                          label: engine.status == ConformanceRunStatus.running
                              ? '${_engineShortName(engine.engineId)} (live)'
                              : _engineShortName(engine.engineId),
                          selected: engine.engineId == engineId,
                          onSelected: () => setState(() {
                            _engine = engine.engineId;
                            _expandedCheckId = null;
                          }),
                        ),
                      Text(
                        [
                          '${run.callCount} call${run.callCount == 1 ? '' : 's'}',
                          '${mean.toStringAsFixed(1)} ms average',
                          run.sdk,
                        ].where((part) => part.trim().isNotEmpty).join(' · '),
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                  if (run.teardown != null)
                    _cleanupStatusPill(context, run.teardown!),
                ],
              ),
              if (focused != null) ...[
                const SizedBox(height: 12),
                _checkTile(context, focused, wideRow: wideRow),
              ],
              const SizedBox(height: 12),
              _phaseGateCallout(context, run, isLiveRun: isLiveRun),
              const SizedBox(height: 12),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final status in ConformanceStatus.values)
                  _statusCountPill(context, status, run.count(status)),
              ]),
              const SizedBox(height: 10),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final (filter, label) in const [
                  (_ResultFilter.all, 'All checks'),
                  (_ResultFilter.problems, 'Failures and errors'),
                  (_ResultFilter.deviations, 'Deviations'),
                  (_ResultFilter.unsupported, 'Unsupported'),
                  (_ResultFilter.skipped, 'Skipped'),
                ])
                  _pillChoiceChip(
                    context,
                    label: label,
                    selected: _filter == filter,
                    onSelected: () => setState(() {
                      _filter = filter;
                      _expandedCheckId = null;
                    }),
                  ),
              ]),
              const SizedBox(height: 12),
              if (checks.isEmpty && focused == null)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    isLiveRun
                        ? 'Checks will appear here as they complete.'
                        : 'No checks match this filter.',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              for (final entry in byPhase.entries) ...[
                const SizedBox(height: 10),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _phaseIcon(entry.key),
                          size: 16,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 6),
                        Text(entry.key.label,
                            style: theme.textTheme.titleMedium),
                      ],
                    ),
                    Text(entry.key.description,
                        style: theme.textTheme.bodySmall),
                  ],
                ),
                const SizedBox(height: 4),
                for (final check in entry.value)
                  _checkTile(context, check, wideRow: wideRow),
              ],
              if (run.teardown != null) ...[
                const SizedBox(height: 12),
                Text(
                  _teardownText(run.teardown!),
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _cleanupStatusPill(
      BuildContext context, ConformanceTeardownReport teardown) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final clean = teardown.clean;
    final hasErrors = teardown.errors.isNotEmpty || teardown.leftovers > 0;
    final (bg, fg, border, icon, label) = clean
        ? (
            scheme.primaryContainer.withValues(alpha: 0.72),
            scheme.onPrimaryContainer,
            scheme.primary.withValues(alpha: 0.28),
            Icons.check_circle_outline,
            'Cleanup complete',
          )
        : hasErrors
            ? (
                scheme.errorContainer.withValues(alpha: 0.72),
                scheme.brightness == Brightness.dark
                    ? scheme.onErrorContainer
                    : scheme.error,
                scheme.error.withValues(alpha: 0.3),
                Icons.error_outline,
                'Cleanup needs review',
              )
            : (
                _warningBackground(theme),
                _warningForeground(theme),
                _warningBorder(theme),
                Icons.inventory_2_outlined,
                'Buckets retained',
              );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: fg),
          const SizedBox(width: 5),
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(color: fg),
          ),
        ],
      ),
    );
  }

  Widget _phaseGateCallout(
    BuildContext context,
    ConformanceEngineRun run, {
    required bool isLiveRun,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final gatePassed = run.gatePassed;
    final note = run.note;

    if (gatePassed == false || note != null) {
      final isIncomplete = gatePassed == false;
      final fg = _warningForeground(theme);
      final title = isIncomplete
          ? 'Phase 1 incomplete'
          : gatePassed == true
              ? 'Phase 1 complete'
              : 'Phase 1 gate ${isLiveRun ? 'in progress' : 'not reached'}';
      final details = <String>[
        if (isIncomplete)
          'Required checks did not pass before versioning was enabled.',
        if (note != null) note,
      ].join(' ');
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: _warningBackground(theme),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: _warningBorder(theme)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(Icons.warning_amber_rounded, size: 20, color: fg),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: fg,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (details.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      details,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      );
    }

    if (gatePassed == true) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.primaryContainer.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: scheme.primary.withValues(alpha: 0.25)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.check_circle_outline,
                size: 18, color: scheme.onPrimaryContainer),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Phase 1 complete — required coverage met before versioning was enabled.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onPrimaryContainer,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Text(
      'Phase 1 gate: ${isLiveRun ? 'in progress' : 'not reached'}.',
      style: theme.textTheme.bodySmall,
    );
  }

  bool _matchesFilter(ConformanceCheckResult check) => switch (_filter) {
        _ResultFilter.all => true,
        _ResultFilter.problems => check.status.isLoss,
        _ResultFilter.deviations => check.status == ConformanceStatus.warn,
        _ResultFilter.unsupported =>
          check.status == ConformanceStatus.unsupported ||
              check.status == ConformanceStatus.rejected,
        _ResultFilter.skipped => check.status == ConformanceStatus.skipped,
      };

  Widget _checkTile(
    BuildContext context,
    ConformanceCheckResult check, {
    required bool wideRow,
  }) {
    final theme = Theme.of(context);
    final severityLabel = check.severity == ConformanceSeverity.required
        ? 'Required'
        : 'Informational';
    final callSummary =
        '${check.calls.length} call${check.calls.length == 1 ? '' : 's'} · '
        '${check.callLatencyMs.toStringAsFixed(1)} ms';
    final rowDivider = Border(
      bottom: BorderSide(color: theme.dividerColor.withValues(alpha: 0.65)),
    );

    return ExpansionTile(
      key: ValueKey('conformance-check-${check.id}'),
      initiallyExpanded: _expandedCheckId == check.id,
      shape: rowDivider,
      collapsedShape: rowDivider,
      tilePadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      childrenPadding: EdgeInsets.fromLTRB(wideRow ? 104 : 12, 0, 12, 12),
      leading: wideRow
          ? ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 92),
              child: Align(
                alignment: Alignment.centerLeft,
                widthFactor: 1,
                child: _statusBadge(context, check.status),
              ),
            )
          : null,
      title: wideRow
          ? Row(
              children: [
                Expanded(
                  child: Text(
                    check.title,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Text(severityLabel, style: theme.textTheme.bodySmall),
                const SizedBox(width: 20),
                Text(
                  callSummary,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _statusBadge(context, check.status),
                    Text(
                      '$severityLabel · $callSummary',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  check.title,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '${check.id} · ${check.category}',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 4),
        Text('AWS specification: ${check.specRef}',
            style: theme.textTheme.bodySmall),
        if (check.note != null) ...[
          const SizedBox(height: 6),
          Text(check.note!, style: theme.textTheme.bodySmall),
        ],
        if (check.expectations.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('Expected and actual', style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          for (final item in [
            ...check.mismatches,
            ...check.expectations.where((e) => e.ok),
          ])
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child:
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(
                  item.ok
                      ? Icons.check
                      : (item.informational ? Icons.info_outline : Icons.close),
                  size: 16,
                  color: item.ok
                      ? theme.colorScheme.primary
                      : item.informational
                          ? theme.colorScheme.tertiary
                          : theme.colorScheme.error,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: SelectableText(
                    '${item.field}\n  expected: ${item.expected}\n  actual:   ${item.actual}'
                    '${item.explanation == null ? '' : '\n  ${item.explanation}'}',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ]),
            ),
        ],
        if (check.calls.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('Calls', style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          for (final call in check.calls)
            Text(
              '${call.op}  ${call.outcome == 'service' ? call.httpStatus : call.outcome}'
              '${call.errorCode == null ? '' : ' ${call.errorCode}'}  ${call.latencyMs.toStringAsFixed(1)} ms'
              '${call.attempts == 1 ? '' : '  (${call.attempts} attempts)'}',
              style: theme.textTheme.bodySmall?.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
        ],
      ],
    );
  }

  // --------------------------------------------------- compatibility matrix

  Widget _matrixCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final report = conformance.displayReport;
    if (report == null || report.engines.isEmpty) {
      return Card(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              conformance.running
                  ? 'Waiting for the first check to populate the compatibility matrix…'
                  : 'Run conformance with one or more SDK engines to build an exportable compatibility matrix.',
              style: theme.textTheme.bodyMedium,
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }
    final allIds = report.checkIds();
    final discrepancies = report.discrepancies().toSet();
    final hasMultiEngine = report.engines.length > 1;
    final problemIds = {
      for (final id in allIds)
        if (report.engines.any((e) {
          final status = e.check(id)?.status;
          return status?.isLoss == true || status == ConformanceStatus.warn;
        }))
          id,
    };
    final activeFilter =
        (!hasMultiEngine && _matrixFilter == _MatrixFilter.differences)
            ? _MatrixFilter.all
            : _matrixFilter;
    final onlyDiffs = activeFilter == _MatrixFilter.differences;
    final phasesPresent = <ConformancePhase>{
      for (final id in allIds)
        if (report.sampleCheck(id) != null) report.sampleCheck(id)!.phase,
    };
    final rows = allIds.where((id) {
      if (activeFilter == _MatrixFilter.differences &&
          !discrepancies.contains(id)) {
        return false;
      }
      if (activeFilter == _MatrixFilter.problems && !problemIds.contains(id)) {
        return false;
      }
      if (_matrixPhase != null &&
          report.sampleCheck(id)?.phase != _matrixPhase) {
        return false;
      }
      return true;
    }).toList();

    final byCategory = <String, List<String>>{};
    for (final id in rows) {
      final category = report.sampleCheck(id)?.category ?? 'Checks';
      byCategory.putIfAbsent(category, () => []).add(id);
    }

    final textScale = _textScale(context);
    final tabularBodySmall = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurface,
      fontWeight: FontWeight.w500,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final tableHeaderBg =
        scheme.surfaceContainerHighest.withValues(alpha: 0.72);
    final tableHeaderStyle = theme.textTheme.labelMedium?.copyWith(
      color: scheme.onSurfaceVariant,
      fontWeight: FontWeight.w700,
    );

    return Card(
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final cardWidth = math.max(0.0, constraints.maxWidth - 32);
          final summaryWidth = math.max(cardWidth, 940 * textScale);
          final minMatrixWidth =
              (340 + 110 + report.engines.length * 192 + 116) * textScale;
          final matrixWidth = math.max(cardWidth, minMatrixWidth);
          final footerNote = _matrixFootnote(
            report,
            rows: rows,
            hasMultiEngine: hasMultiEngine,
            onlyDiffs: onlyDiffs,
          );

          return ListView(
            key: const ValueKey('conformance-matrix-list'),
            padding: const EdgeInsets.all(16),
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 10,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        conformance.running
                            ? 'Compatibility matrix (live)'
                            : 'Compatibility matrix',
                        style: theme.textTheme.titleLarge,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          report.profileName,
                          report.engines.first.endpoint,
                        ].where((part) => part.trim().isNotEmpty).join(' · '),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('conformance-export-matrix-csv'),
                        onPressed: () => _exportMatrix(context, report,
                            csv: true,
                            onlyDifferences: onlyDiffs,
                            visibleIds: rows),
                        icon: const Icon(Icons.table_view_outlined, size: 17),
                        label: const Text('Rows as CSV'),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('conformance-export-matrix-md'),
                        onPressed: () => _exportMatrix(context, report,
                            csv: false,
                            onlyDifferences: onlyDiffs,
                            visibleIds: rows),
                        icon: const Icon(Icons.description_outlined, size: 17),
                        label: const Text('Rows as Markdown'),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('conformance-copy-matrix-md'),
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(
                            text: ConformanceExport.matrixMarkdown(report,
                                onlyDifferences: onlyDiffs, visibleIds: rows),
                          ));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                  content: Text(
                                      'Compatibility matrix copied as Markdown.')),
                            );
                          }
                        },
                        icon: const Icon(Icons.copy, size: 17),
                        label: const Text('Copy rows'),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('conformance-export-matrix-json'),
                        onPressed: () =>
                            _exportReport(context, report, markdown: false),
                        icon: const Icon(Icons.data_object, size: 17),
                        label: const Text('Full report JSON'),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Scrollbar(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: summaryWidth,
                    child: Table(
                      defaultVerticalAlignment:
                          TableCellVerticalAlignment.middle,
                      columnWidths: const {
                        0: FlexColumnWidth(1.45),
                        1: FlexColumnWidth(1.25),
                        2: FlexColumnWidth(0.85),
                        3: FlexColumnWidth(0.80),
                        4: FlexColumnWidth(1.0),
                        5: FlexColumnWidth(1.0),
                        6: FlexColumnWidth(1.35),
                        7: FlexColumnWidth(0.95),
                        8: FlexColumnWidth(0.80),
                        9: FlexColumnWidth(1.10),
                      },
                      border: TableBorder(
                        horizontalInside: BorderSide(
                          color: theme.dividerColor.withValues(alpha: 0.7),
                        ),
                        bottom: BorderSide(
                          color: theme.dividerColor.withValues(alpha: 0.7),
                        ),
                      ),
                      children: [
                        TableRow(
                          decoration: BoxDecoration(color: tableHeaderBg),
                          children: [
                            _headerCell('Engine', tableHeaderStyle),
                            _headerCell('Phase 1', tableHeaderStyle),
                            _headerCell('Passed', tableHeaderStyle),
                            _headerCell('Failed', tableHeaderStyle),
                            _headerCell('Variance', tableHeaderStyle),
                            _headerCell('Rejected', tableHeaderStyle),
                            _headerCell('Unsupported', tableHeaderStyle),
                            _headerCell('Skipped', tableHeaderStyle),
                            _headerCell('Errors', tableHeaderStyle),
                            _headerCell('Cleanup', tableHeaderStyle),
                          ],
                        ),
                        for (final engine in report.engines)
                          () {
                            final p95 = engine.percentileCallLatencyMs(95);
                            final engineTooltip =
                                '${engine.sdk} · mean ${engine.meanCallLatencyMs.toStringAsFixed(1)} ms · '
                                'p95 ${p95 == null ? '—' : '${p95.toStringAsFixed(1)} ms'}';
                            return TableRow(children: [
                              _cell(
                                Tooltip(
                                  message: engineTooltip,
                                  child: Text(
                                    engine.status ==
                                            ConformanceRunStatus.running
                                        ? '${_engineShortName(engine.engineId)} (live)'
                                        : _engineShortName(engine.engineId),
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ),
                              _cell(Text(
                                engine.gatePassed == null
                                    ? (engine.status ==
                                            ConformanceRunStatus.running
                                        ? 'In progress'
                                        : 'Not reached')
                                    : engine.gatePassed!
                                        ? 'Complete'
                                        : 'Incomplete',
                                style: tabularBodySmall,
                              )),
                              _cell(Text(
                                  '${engine.count(ConformanceStatus.pass)}',
                                  style: tabularBodySmall)),
                              _cell(Text(
                                  '${engine.count(ConformanceStatus.fail)}',
                                  style: tabularBodySmall)),
                              _cell(Text(
                                  '${engine.count(ConformanceStatus.warn)}',
                                  style: tabularBodySmall)),
                              _cell(Text(
                                  '${engine.count(ConformanceStatus.rejected)}',
                                  style: tabularBodySmall)),
                              _cell(Text(
                                  '${engine.count(ConformanceStatus.unsupported)}',
                                  style: tabularBodySmall)),
                              _cell(Text(
                                  '${engine.count(ConformanceStatus.skipped)}',
                                  style: tabularBodySmall)),
                              _cell(Text(
                                  '${engine.count(ConformanceStatus.error)}',
                                  style: tabularBodySmall)),
                              _cell(Text(
                                engine.teardown == null
                                    ? (engine.status ==
                                            ConformanceRunStatus.running
                                        ? 'Running'
                                        : 'Not run')
                                    : engine.teardown!.clean
                                        ? 'Clean'
                                        : 'See notes',
                                style: tabularBodySmall,
                              )),
                            ]);
                          }(),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 10,
                runSpacing: 8,
                children: [
                  Wrap(spacing: 6, runSpacing: 6, children: [
                    _pillChoiceChip(
                      context,
                      key: const ValueKey('conformance-matrix-filter-all'),
                      label: 'All ${allIds.length} checks',
                      selected: activeFilter == _MatrixFilter.all,
                      onSelected: () =>
                          setState(() => _matrixFilter = _MatrixFilter.all),
                    ),
                    if (hasMultiEngine)
                      _pillChoiceChip(
                        context,
                        key: const ValueKey('conformance-matrix-filter-diff'),
                        label:
                            '${discrepancies.length} difference${discrepancies.length == 1 ? '' : 's'}',
                        selected: activeFilter == _MatrixFilter.differences,
                        onSelected: () => setState(
                            () => _matrixFilter = _MatrixFilter.differences),
                      ),
                    _pillChoiceChip(
                      context,
                      key: const ValueKey('conformance-matrix-filter-problems'),
                      label: '${problemIds.length} problems or deviations',
                      selected: activeFilter == _MatrixFilter.problems,
                      onSelected: () => setState(
                          () => _matrixFilter = _MatrixFilter.problems),
                    ),
                  ]),
                  if (phasesPresent.length > 1)
                    PopupMenuButton<String>(
                      key: const ValueKey('conformance-matrix-phase-filter'),
                      tooltip: 'Filter by phase',
                      onSelected: (value) => setState(() {
                        _matrixPhase = value == _allPhasesSentinel
                            ? null
                            : ConformancePhase.values
                                .firstWhere((p) => p.name == value);
                      }),
                      itemBuilder: (context) => [
                        PopupMenuItem<String>(
                          value: _allPhasesSentinel,
                          child: Row(children: [
                            Icon(
                              Icons.check,
                              size: 16,
                              color: _matrixPhase == null
                                  ? scheme.primary
                                  : Colors.transparent,
                            ),
                            const SizedBox(width: 8),
                            const Text('All phases'),
                          ]),
                        ),
                        for (final phase in ConformancePhase.values)
                          if (phasesPresent.contains(phase))
                            PopupMenuItem<String>(
                              value: phase.name,
                              child: Row(children: [
                                Icon(
                                  Icons.check,
                                  size: 16,
                                  color: _matrixPhase == phase
                                      ? scheme.primary
                                      : Colors.transparent,
                                ),
                                const SizedBox(width: 8),
                                Text(phase.label),
                              ]),
                            ),
                      ],
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 7),
                        decoration: BoxDecoration(
                          color: scheme.surface,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.keyboard_arrow_down,
                              size: 18, color: scheme.primary),
                          const SizedBox(width: 4),
                          Text(
                            _matrixPhase?.label ?? 'All phases',
                            style: theme.textTheme.labelLarge,
                          ),
                        ]),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              if (rows.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    activeFilter == _MatrixFilter.differences
                        ? 'Every engine produced the same status for every check.'
                        : 'No checks match the selected filters.',
                    style: theme.textTheme.bodyMedium,
                  ),
                )
              else
                for (final entry in byCategory.entries) ...[
                  Padding(
                    padding: const EdgeInsets.only(top: 6, bottom: 8),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 12,
                      runSpacing: 4,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _categoryIcon(entry.key),
                              size: 16,
                              color: scheme.primary,
                            ),
                            const SizedBox(width: 6),
                            Text(entry.key, style: theme.textTheme.titleMedium),
                          ],
                        ),
                        Text(
                          byCategory.length == 1
                              ? '${rows.length} of ${allIds.length} checks'
                              : '${entry.value.length} of ${allIds.length} checks',
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  Scrollbar(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: matrixWidth,
                        child: Table(
                          defaultVerticalAlignment:
                              TableCellVerticalAlignment.middle,
                          columnWidths: {
                            0: const FlexColumnWidth(3.4),
                            1: FixedColumnWidth(110 * textScale),
                            for (var i = 0; i < report.engines.length; i++)
                              i + 2: FixedColumnWidth(192 * textScale),
                            report.engines.length + 2:
                                FixedColumnWidth(116 * textScale),
                          },
                          border: TableBorder(
                            horizontalInside: BorderSide(
                              color: theme.dividerColor.withValues(alpha: 0.7),
                            ),
                            bottom: BorderSide(
                              color: theme.dividerColor.withValues(alpha: 0.7),
                            ),
                          ),
                          children: [
                            TableRow(
                              decoration: BoxDecoration(color: tableHeaderBg),
                              children: [
                                _headerCell('Check', tableHeaderStyle),
                                _headerCell('Phase', tableHeaderStyle),
                                for (final engine in report.engines)
                                  _headerCell(
                                    engine.status ==
                                            ConformanceRunStatus.running
                                        ? '${_engineShortName(engine.engineId)} (live)'
                                        : _engineShortName(engine.engineId),
                                    tableHeaderStyle,
                                  ),
                                _headerCell('', tableHeaderStyle),
                              ],
                            ),
                            for (final id in entry.value)
                              () {
                                final sample = report.sampleCheck(id);
                                final isDiff = hasMultiEngine &&
                                    discrepancies.contains(id);
                                return TableRow(
                                  decoration: isDiff && !onlyDiffs
                                      ? BoxDecoration(
                                          color: scheme.tertiaryContainer
                                              .withValues(alpha: 0.2),
                                        )
                                      : null,
                                  children: [
                                    _cell(Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          sample?.title ?? id,
                                          style: theme.textTheme.bodyMedium
                                              ?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(id,
                                            style: theme.textTheme.bodySmall),
                                      ],
                                    )),
                                    _cell(Text(
                                      sample?.phase.label ?? '—',
                                      style: theme.textTheme.bodySmall,
                                    )),
                                    for (final engine in report.engines)
                                      _matrixCell(context, engine.check(id)),
                                    _cell(
                                      Align(
                                        alignment: Alignment.centerRight,
                                        child: InkWell(
                                          borderRadius:
                                              BorderRadius.circular(6),
                                          onTap: () =>
                                              _openCheckInResults(report, id),
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 6, vertical: 6),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  'Open',
                                                  style: theme
                                                      .textTheme.labelLarge
                                                      ?.copyWith(
                                                    color: scheme.primary,
                                                  ),
                                                ),
                                                const SizedBox(width: 2),
                                                Icon(
                                                  Icons.chevron_right,
                                                  size: 16,
                                                  color: scheme.primary,
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                              }(),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              if (footerNote != null)
                Container(
                  margin: const EdgeInsets.only(top: 4),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color:
                        scheme.surfaceContainerHighest.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.8),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.info_outline, size: 18, color: scheme.primary),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          footerNote,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurface,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  void _openCheckInResults(ConformanceReport report, String checkId) {
    final preferred = report.engines.firstWhere(
      (e) {
        final s = e.check(checkId)?.status;
        return s != null && (s.isLoss || s == ConformanceStatus.warn);
      },
      orElse: () => report.engines.firstWhere(
        (e) => e.check(checkId) != null,
        orElse: () => report.engines.first,
      ),
    );
    setState(() {
      _engine = preferred.engineId;
      _filter = _ResultFilter.all;
      _expandedCheckId = checkId;
      _tab = _ConformanceTab.results;
    });
  }

  String? _matrixFootnote(
    ConformanceReport report, {
    required List<String> rows,
    required bool hasMultiEngine,
    required bool onlyDiffs,
  }) {
    if (!hasMultiEngine) {
      return 'Select two or more SDK engines on Setup & run to compare cross-engine behaviour side by side. Export CSV, Markdown or JSON at any time.';
    }
    if (rows.isEmpty) return null;
    if (onlyDiffs) {
      final unsupportedEngines = <String>[];
      final ranEngines = <String>[];
      var allRanUnexpected = true;
      for (final engine in report.engines) {
        final statuses = [
          for (final id in rows) engine.check(id)?.status,
        ].whereType<ConformanceStatus>().toList();
        if (statuses.isEmpty) continue;
        if (statuses.every((s) => s == ConformanceStatus.unsupported)) {
          unsupportedEngines.add(_engineShortName(engine.engineId));
        } else {
          ranEngines.add(_engineShortName(engine.engineId));
          if (statuses.any((s) => s == ConformanceStatus.pass)) {
            allRanUnexpected = false;
          }
        }
      }
      if (unsupportedEngines.isNotEmpty && ranEngines.isNotEmpty) {
        final ranText = _joinList(ranEngines);
        final unsupText = _joinList(unsupportedEngines);
        final outcome = allRanUnexpected
            ? 'received unexpected results'
            : 'produced different results';
        return '$ranText ran these checks and $outcome. '
            'The $unsupText test adapter did not support this operation.';
      }
      return 'Highlighted differences show checks where SDK engines observed different statuses. Select Open to inspect the exact calls and expectations.';
    }
    return 'Highlighted rows indicate SDKs observed different behaviour. Hover a status for call latency or select Open to inspect the check.';
  }

  Widget _matrixCell(BuildContext context, ConformanceCheckResult? check) {
    final theme = Theme.of(context);
    if (check == null) {
      return _cell(Text('Not run', style: theme.textTheme.bodySmall));
    }
    return _cell(
      Align(
        alignment: Alignment.centerLeft,
        child: Tooltip(
          message:
              '${check.headline} · ${check.callLatencyMs.toStringAsFixed(1)} ms',
          child: _statusBadge(context, check.status, showIcon: true),
        ),
      ),
    );
  }

  Widget _headerCell(String label, TextStyle? style) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        child: Text(label, style: style),
      );

  Widget _cell(Widget child) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 11),
      child: child);

  // -------------------------------------------------------------- helpers

  Future<void> _exportReport(
    BuildContext context,
    ConformanceReport report, {
    required bool markdown,
  }) async {
    final name = 's3-conformance-${report.id}.${markdown ? 'md' : 'json'}';
    final path = await FilePicker.platform
        .saveFile(dialogTitle: 'Save conformance report', fileName: name);
    if (path == null) return;
    String message;
    try {
      await File(path).writeAsString(markdown
          ? ConformanceExport.markdown(report)
          : ConformanceExport.json(report));
      message = 'Report saved to $path';
    } on FileSystemException catch (error) {
      message =
          'The report could not be saved: ${error.osError?.message ?? error.message}';
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _exportMatrix(
    BuildContext context,
    ConformanceReport report, {
    required bool csv,
    required bool onlyDifferences,
    required List<String> visibleIds,
  }) async {
    final name = 's3-compatibility-matrix-${report.id}.${csv ? 'csv' : 'md'}';
    final path = await FilePicker.platform
        .saveFile(dialogTitle: 'Export compatibility matrix', fileName: name);
    if (path == null) return;
    String message;
    try {
      await File(path).writeAsString(csv
          ? ConformanceExport.matrixCsv(report,
              onlyDifferences: onlyDifferences, visibleIds: visibleIds)
          : ConformanceExport.matrixMarkdown(report,
              onlyDifferences: onlyDifferences, visibleIds: visibleIds));
      message = 'Compatibility matrix saved to $path';
    } on FileSystemException catch (error) {
      message =
          'The compatibility matrix could not be saved: ${error.osError?.message ?? error.message}';
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Widget _inlineHeader(BuildContext context, IconData icon, String title) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Flexible(
          child: Text(title, style: theme.textTheme.titleMedium),
        ),
      ],
    );
  }

  Widget _pillChoiceChip(
    BuildContext context, {
    Key? key,
    required String label,
    required bool selected,
    required VoidCallback onSelected,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ChoiceChip(
      key: key,
      showCheckmark: false,
      label: Text(label),
      selected: selected,
      onSelected: (_) => onSelected(),
      labelStyle: theme.textTheme.labelLarge?.copyWith(
        color: selected ? scheme.onPrimaryContainer : scheme.onSurface,
        fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
      ),
      side: BorderSide(
        color: selected
            ? scheme.primary.withValues(alpha: 0.32)
            : Colors.transparent,
      ),
    );
  }

  _StatusPalette _statusPalette(
      BuildContext context, ConformanceStatus status) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return switch (status) {
      ConformanceStatus.pass => _StatusPalette(
          background: scheme.primaryContainer.withValues(alpha: 0.78),
          foreground: scheme.onPrimaryContainer,
          icon: Icons.check_circle_outline,
          badgeLabel: 'Pass',
        ),
      ConformanceStatus.fail => _StatusPalette(
          background: dark
              ? scheme.errorContainer.withValues(alpha: 0.55)
              : const Color(0xFFFDECEC),
          foreground: dark ? scheme.onErrorContainer : scheme.error,
          icon: Icons.cancel_outlined,
          badgeLabel: 'Fail',
        ),
      ConformanceStatus.warn => _StatusPalette(
          background: dark ? const Color(0xFF3E2D10) : const Color(0xFFFEF3E2),
          foreground: dark ? const Color(0xFFF6C97E) : const Color(0xFF9A4D00),
          icon: Icons.info_outline,
          badgeLabel: 'Variance',
        ),
      ConformanceStatus.rejected => _StatusPalette(
          background: dark ? const Color(0xFF422714) : const Color(0xFFFEF0E6),
          foreground: dark ? const Color(0xFFF7B98A) : const Color(0xFFA84300),
          icon: Icons.not_interested,
          badgeLabel: 'Rejected',
        ),
      ConformanceStatus.unsupported => _StatusPalette(
          background: dark ? const Color(0xFF3A2D14) : const Color(0xFFFEF5E6),
          foreground: dark ? const Color(0xFFEEC578) : const Color(0xFF9A5B00),
          icon: Icons.info_outline,
          badgeLabel: 'Unsupported',
        ),
      ConformanceStatus.skipped => _StatusPalette(
          background: scheme.surfaceContainerHighest,
          foreground: scheme.onSurfaceVariant,
          icon: Icons.remove_circle_outline,
          badgeLabel: 'Skipped',
        ),
      ConformanceStatus.error => _StatusPalette(
          background: dark
              ? scheme.errorContainer.withValues(alpha: 0.55)
              : const Color(0xFFFDECEC),
          foreground: dark ? scheme.onErrorContainer : scheme.error,
          icon: Icons.error_outline,
          badgeLabel: 'Error',
        ),
    };
  }

  Widget _statusIcon(BuildContext context, ConformanceStatus status) {
    final palette = _statusPalette(context, status);
    return Semantics(
      label: status.label,
      child: Icon(palette.icon, size: 18, color: palette.foreground),
    );
  }

  Widget _statusBadge(
    BuildContext context,
    ConformanceStatus status, {
    bool showIcon = false,
  }) {
    final theme = Theme.of(context);
    final palette = _statusPalette(context, status);
    return Semantics(
      label: status.label,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: showIcon ? 9 : 10,
          vertical: 4,
        ),
        decoration: BoxDecoration(
          color: palette.background,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showIcon) ...[
              Icon(palette.icon, size: 14, color: palette.foreground),
              const SizedBox(width: 5),
            ],
            Flexible(
                child: Text(
              palette.badgeLabel,
              style: theme.textTheme.labelMedium?.copyWith(
                color: palette.foreground,
                fontWeight: FontWeight.w700,
              ),
            )),
          ],
        ),
      ),
    );
  }

  Widget _statusCountPill(
    BuildContext context,
    ConformanceStatus status,
    int count,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final palette = _statusPalette(context, status);
    final muted = count == 0;
    final label = switch (status) {
      ConformanceStatus.pass => '$count passed',
      ConformanceStatus.fail => '$count failed',
      ConformanceStatus.warn => '$count with variance',
      ConformanceStatus.rejected => '$count rejected',
      ConformanceStatus.unsupported => '$count unsupported',
      ConformanceStatus.skipped => '$count skipped',
      ConformanceStatus.error => '$count error${count == 1 ? '' : 's'}',
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: muted ? scheme.surfaceContainerHighest : palette.background,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelMedium?.copyWith(
          color: muted ? scheme.onSurfaceVariant : palette.foreground,
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  Color _warningBackground(ThemeData theme) =>
      theme.brightness == Brightness.dark
          ? const Color(0xFF312612)
          : const Color(0xFFFDF6EA);

  Color _warningBorder(ThemeData theme) => theme.brightness == Brightness.dark
      ? const Color(0xFF644B1E)
      : const Color(0xFFE8CFA3);

  Color _warningForeground(ThemeData theme) =>
      theme.brightness == Brightness.dark
          ? const Color(0xFFF5C87A)
          : const Color(0xFF9A4D00);

  IconData _phaseIcon(ConformancePhase phase) => switch (phase) {
        ConformancePhase.setup => Icons.list_alt_outlined,
        ConformancePhase.standard => Icons.layers_outlined,
        ConformancePhase.versioning => Icons.history,
        ConformancePhase.objectLock => Icons.lock_outline,
        ConformancePhase.teardown => Icons.cleaning_services_outlined,
      };

  IconData _categoryIcon(String category) {
    final lower = category.toLowerCase();
    if (lower.contains('list')) return Icons.account_tree_outlined;
    if (lower.contains('bucket')) return Icons.inventory_2_outlined;
    if (lower.contains('lock') || lower.contains('retention')) {
      return Icons.lock_outline;
    }
    if (lower.contains('version')) return Icons.history;
    if (lower.contains('encrypt') ||
        lower.contains('sse') ||
        lower.contains('kms')) {
      return Icons.enhanced_encryption_outlined;
    }
    if (lower.contains('error')) return Icons.report_outlined;
    if (lower.contains('teardown')) return Icons.cleaning_services_outlined;
    if (lower.contains('object') || lower.contains('multipart')) {
      return Icons.description_outlined;
    }
    return Icons.grid_view_outlined;
  }

  String _teardownText(ConformanceTeardownReport teardown) {
    final bucketCount = teardown.bucketsDeleted.length;
    final objectCount = teardown.objectsDeleted;
    final parts = [
      'Cleanup deleted $bucketCount bucket${bucketCount == 1 ? '' : 's'} and '
          '$objectCount object version${objectCount == 1 ? '' : 's'}',
      if (teardown.uploadsAborted > 0)
        'aborted ${teardown.uploadsAborted} upload${teardown.uploadsAborted == 1 ? '' : 's'}',
      if (teardown.legalHoldsCleared > 0)
        'cleared ${teardown.legalHoldsCleared} legal hold${teardown.legalHoldsCleared == 1 ? '' : 's'}',
      if (teardown.bucketsRetained.isNotEmpty)
        'retained ${teardown.bucketsRetained.join(', ')}',
      if (teardown.errors.isNotEmpty)
        '${teardown.errors.length} cleanup error${teardown.errors.length == 1 ? '' : 's'}: ${teardown.errors.first}',
    ];
    return '${parts.join(', ')}.';
  }

  static String _engineShortName(String engineId) => switch (engineId) {
        'python' => 'Python',
        'go' => 'Go',
        'rust' => 'Rust',
        'java' => 'Java',
        'rust-raw' => 'Raw HTTP',
        _ => engineId.isEmpty
            ? engineId
            : '${engineId[0].toUpperCase()}${engineId.substring(1)}',
      };

  static String _engineSdkLabel(String engineId, {String? fallback}) =>
      switch (engineId) {
        'python' => 'Python SDK',
        'go' => 'Go SDK',
        'rust' => 'Rust SDK',
        'java' => 'Java SDK',
        'rust-raw' => 'Raw HTTP',
        _ => fallback ?? _engineShortName(engineId),
      };

  static String _joinList(List<String> items) {
    if (items.length <= 1) return items.join();
    if (items.length == 2) return '${items.first} and ${items.last}';
    return '${items.sublist(0, items.length - 1).join(', ')} and ${items.last}';
  }

  static String _endpointLabel(EndpointProfile profile) {
    final endpoint = ConformanceEndpoint(
      endpointUrl: profile.endpointUrl,
      region: profile.region,
      pathStyle: profile.pathStyle,
      endpointType: profile.endpointType == EndpointProfileType.awsS3
          ? 'awsS3'
          : 's3Compatible',
    );
    return endpoint.displayHost;
  }

  static bool _allowsCustomerKeys(EndpointProfile profile) =>
      ConformanceEndpoint(
        endpointUrl: profile.endpointUrl,
        region: profile.region,
        pathStyle: profile.pathStyle,
        endpointType: profile.endpointType == EndpointProfileType.awsS3
            ? 'awsS3'
            : 's3Compatible',
      ).allowsCustomerKeys;

  static String _elapsed(DateTime start) => _duration(start, DateTime.now());

  static String _duration(DateTime start, DateTime? end) {
    final totalSeconds =
        (end ?? DateTime.now()).difference(start).inSeconds.clamp(0, 86400);
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return minutes == 0
        ? '${seconds}s'
        : '${minutes}m ${seconds.toString().padLeft(2, '0')}s';
  }

  static String _time(DateTime value) {
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }
}
