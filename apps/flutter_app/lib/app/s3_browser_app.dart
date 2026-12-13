import '../settings/encryption_settings.dart';
import '../widgets/controller_content_frame.dart';
import '../widgets/navigation_item.dart';
import '../widgets/banner_activity/banner_activity_indicator.dart';
import '../widgets/banner_activity/banner_activity_spec.dart';
import '../widgets/banner_activity/vault_wheel_indicator.dart';
import '../widgets/transfer_status/transfer_status_indicator.dart';
import '../widgets/transfer_status/transfer_status_spec.dart';
import 'app_shortcuts.dart';
import 'dart:async';

import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../benchmark/benchmark_workspace.dart';
import '../browser/browser_workspace_frame.dart';
import '../controllers/app_controller.dart';
import '../event_log/event_log_workspace.dart';
import '../models/domain_models.dart';
import '../settings/settings_workspace.dart';
import '../tasks/tasks_workspace.dart';
import '../theme/app_theme.dart';
import '../theme/app_motion.dart';
import '../theme/breakpoints.dart';
import '../widgets/app_select_field.dart';
import '../widgets/compact_selector.dart';
import '../widgets/workspace_content_frame.dart';

class S3BrowserApp extends StatefulWidget {
  const S3BrowserApp({
    super.key,
    required this.controller,
  });

  final AppController controller;

  @override
  State<S3BrowserApp> createState() => _S3BrowserAppState();
}

class _S3BrowserAppState extends State<S3BrowserApp> {
  Timer? _benchmarkTimer;
  Object? _railMetrics;
  double _railWidth = 152;

  double _expandedWidth(BuildContext context, List<WorkspaceTab> tabs) {
    final scaler = MediaQuery.textScalerOf(context);
    final style = Theme.of(context)
        .textTheme
        .labelLarge
        ?.copyWith(fontSize: 12, fontWeight: FontWeight.w800);
    final signature = (style, scaler, Directionality.of(context), tabs.length);
    if (_railMetrics != signature) {
      _railMetrics = signature;
      _railWidth = 152;
      for (final tab in tabs) {
        final painter = TextPainter(
            text: TextSpan(text: _tabLabel(tab), style: style),
            textDirection: Directionality.of(context),
            textScaler: scaler)
          ..layout();
        final required = painter.width.ceilToDouble() + 70;
        if (required > _railWidth) _railWidth = required;
        painter.dispose();
      }
    }
    return _railWidth;
  }

  Object? _themeKey;
  AppSettings? _appSettings;
  ThemeData? _cachedTheme;
  AppLifecycleListener? _lifecycleListener;
  static const List<WorkspaceTab> _allNavTabs = [
    WorkspaceTab.browser,
    WorkspaceTab.tasks,
    WorkspaceTab.benchmark,
    WorkspaceTab.eventLog,
    WorkspaceTab.settings,
  ];

  List<WorkspaceTab> _visibleNavTabs() {
    final hideBenchmark = defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        !widget.controller.profileCapability('benchmark');
    if (!hideBenchmark) {
      return _allNavTabs;
    }
    return _allNavTabs
        .where((tab) => tab != WorkspaceTab.benchmark)
        .toList(growable: false);
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_handleControllerChange);
    widget.controller.confirmLeavingSettings = _confirmLeavingSettings;
    // Shut down long-lived engine sidecar processes before the desktop app
    // exits so they do not outlive the UI process.
    _lifecycleListener = AppLifecycleListener(
      onStateChange: (state) {
        if (defaultTargetPlatform == TargetPlatform.iOS &&
            state == AppLifecycleState.paused) {
          widget.controller.stopForegroundTransfers();
        }
      },
      onExitRequested: () async {
        widget.controller.shutdownEngines();
        return AppExitResponse.exit;
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.initialize();
    });
  }

  @override
  void dispose() {
    _benchmarkTimer?.cancel();
    _lifecycleListener?.dispose();
    widget.controller.removeListener(_handleControllerChange);
    widget.controller.confirmLeavingSettings = null;
    super.dispose();
  }

  BuildContext? _shellContext;

  Future<bool> _confirmLeavingSettings() async {
    final context = _shellContext;
    if (context == null || !context.mounted) return false;
    FocusManager.instance.primaryFocus?.unfocus();
    FocusManager.instance.applyFocusChangesIfNeeded();
    if (widget.controller.profileDrafts.isEmpty) return true;
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Unsaved profile changes'),
        content:
            const Text('Save your profile changes before leaving Settings?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, 'discard'),
              child: const Text('Discard')),
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Keep editing')),
          FilledButton(
              onPressed: () => Navigator.pop(context, 'save'),
              child: const Text('Save')),
        ],
      ),
    );
    if (!mounted || choice == null) return false;
    final controller = widget.controller;
    if (choice == 'discard') {
      // A failed explicit Save can have updated the session's active profile.
      // Discard restores the editor's original baseline in that case too.
      for (final base in controller.profileDraftBases.values) {
        if (controller.profiles
            .any((profile) => profile.id == base.id && profile != base)) {
          controller.updateProfile(base);
        }
      }
      controller.profileDrafts.clear();
      controller.profileDraftBases.clear();
      controller.invalidProfileDrafts.clear();
      return true;
    }
    for (final draft
        in List<EndpointProfile>.of(controller.profileDrafts.values)) {
      if (controller.invalidProfileDrafts.contains(draft.id)) {
        controller.showBannerMessage(
            'Fix the highlighted timeouts before saving.',
            category: 'Profiles',
            source: 'profiles');
        return false;
      }
      if (!await controller.saveProfile(draft)) {
        return false;
      }
      controller.profileDrafts.remove(draft.id);
      controller.profileDraftBases.remove(draft.id);
    }
    return true;
  }

  void _handleControllerChange() {
    final run = widget.controller.benchmarkRun;
    if (run != null && run.status == 'running') {
      _benchmarkTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        widget.controller.pollBenchmark();
      });
    } else {
      _benchmarkTimer?.cancel();
      _benchmarkTimer = null;
    }

    if (mounted && _appSettings != widget.controller.settings) {
      _appSettings = widget.controller.settings;
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final desktopCompact = AppTheme.isDesktopPlatform(defaultTargetPlatform);
    final themeKey = (
      controller.settings.darkMode,
      controller.settings.uiScalePercent,
      controller.settings.compactRows,
      desktopCompact,
    );
    if (_themeKey != themeKey) {
      _themeKey = themeKey;
      _cachedTheme = controller.settings.darkMode
          ? AppTheme.dark(
              scalePercent: controller.settings.uiScalePercent,
              compactRows: controller.settings.compactRows,
              desktopCompact: desktopCompact,
            )
          : AppTheme.light(
              scalePercent: controller.settings.uiScalePercent,
              compactRows: controller.settings.compactRows,
              desktopCompact: desktopCompact,
            );
    }
    final theme = _cachedTheme!;

    return MaterialApp(
      title: 'Object Data Browser',
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: MediaQuery.disableAnimationsOf(context) ||
              !controller.settings.enableAnimations,
          textScaler: PreferenceTextScaler(MediaQuery.textScalerOf(context),
              controller.settings.uiScalePercent / 100),
        ),
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle.light,
          child: child!,
        ),
      ),
      home: ListenableBuilder(
        listenable: controller,
        builder: (context, _) => LayoutBuilder(
          builder: (context, constraints) {
            _shellContext = context;
            final sizeClass = Breakpoints.sizeClass(constraints.maxWidth);
            final phone = sizeClass == WindowSizeClass.phone;
            final tablet = sizeClass == WindowSizeClass.tablet;
            final compact = phone || tablet;
            final navTabs = _visibleNavTabs();
            final expandedWidth = _expandedWidth(context, navTabs);
            final compactRail = sizeClass == WindowSizeClass.smallDesktop ||
                expandedWidth > 185 ||
                MediaQuery.textScalerOf(context).scale(14) > 18;
            final activeTab = navTabs.contains(controller.activeTab)
                ? controller.activeTab
                : WorkspaceTab.browser;
            if (activeTab != controller.activeTab) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) {
                  controller.selectTab(activeTab);
                }
              });
            }
            final body = DirectionalSwitcher(
              replaceContent: true,
              position: navTabs.indexOf(activeTab),
              // Rails stack destinations vertically; compact layouts use
              // a horizontal tab strip or bottom navigation instead.
              axis: compact ? Axis.horizontal : Axis.vertical,
              duration: AppMotion.duration(context,
                  enabled: controller.settings.enableAnimations,
                  milliseconds: 300),
              child: switch (activeTab) {
                WorkspaceTab.browser => BrowserWorkspaceFrame(
                    key: const ValueKey('browser'),
                    controller: controller,
                    compact: compact,
                  ),
                WorkspaceTab.benchmark => WorkspaceContentFrame(
                    key: const ValueKey('benchmark'),
                    signature: (
                      controller,
                      controller.settings,
                      controller.selectedProfile,
                      controller.activeEngineId,
                      controller.buckets,
                      controller.benchmarkDraft,
                      controller.benchmarkRun,
                      controller.benchmarkHistory,
                      controller.selectedBenchmarkRun,
                      controller.busyVersion,
                    ),
                    builder: () => BenchmarkWorkspace(controller: controller),
                  ),
                WorkspaceTab.settings => WorkspaceContentFrame(
                    key: const ValueKey('settings'),
                    signature: (
                      controller,
                      controller.settings,
                      controller.profiles,
                      controller.engines,
                      controller.activeEngineId,
                      controller.selectedProfile,
                      controller.settingsSectionName,
                      controller.busyVersion,
                      controller.persistenceState.warning,
                      Object.hashAll(controller.profiles.map(
                          (p) => controller.profilePersistenceStatusFor(p.id))),
                    ),
                    builder: () => SettingsWorkspace(controller: controller),
                  ),
                WorkspaceTab.tasks => TasksWorkspace(
                    key: const ValueKey('tasks'),
                    controller: controller,
                  ),
                WorkspaceTab.eventLog => WorkspaceContentFrame(
                    key: const ValueKey('event-log'),
                    signature: (
                      controller,
                      controller.eventLog,
                      controller.settings,
                      controller.profiles,
                      controller.pendingEventLogFilter,
                      controller.busyVersion,
                    ),
                    builder: () => EventLogWorkspace(controller: controller),
                  ),
              },
            );

            return AppShortcuts(
                controller: controller,
                child: Scaffold(
                  bottomNavigationBar: AnimatedSwitcher(
                    duration: AppMotion.duration(context,
                        enabled: controller.settings.enableAnimations,
                        milliseconds: 220),
                    switchInCurve: Curves.easeOutCubic,
                    switchOutCurve: Curves.easeOutCubic,
                    transitionBuilder: (child, animation) => SizeTransition(
                      sizeFactor: animation,
                      alignment: Alignment.bottomCenter,
                      child: FadeTransition(opacity: animation, child: child),
                    ),
                    child: phone
                        ? KeyedSubtree(
                            key: const ValueKey('phone-navigation'),
                            child:
                                _buildBottomNav(context, controller, navTabs),
                          )
                        : const SizedBox.shrink(
                            key: ValueKey('no-phone-navigation'),
                          ),
                  ),
                  body: ColoredBox(
                    color: controller.settings.darkMode
                        ? AppTheme.darkRail
                        : Theme.of(context).colorScheme.inverseSurface,
                    child: SafeArea(
                      child: Stack(
                        children: [
                          Row(
                            children: [
                              AnimatedContainer(
                                key:
                                    const ValueKey('workspace-navigation-rail'),
                                duration: AppMotion.duration(context,
                                    enabled:
                                        controller.settings.enableAnimations,
                                    milliseconds: 220),
                                curve: Curves.easeOutCubic,
                                width: compact
                                    ? 0
                                    : (compactRail ? 72 : expandedWidth),
                                child: ClipRect(
                                  child: compact
                                      ? const SizedBox.shrink()
                                      : _buildRail(
                                          context,
                                          controller,
                                          navTabs,
                                          collapsed: compactRail,
                                        ),
                                ),
                              ),
                              Expanded(
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: Theme.of(context)
                                        .scaffoldBackgroundColor,
                                    borderRadius: !compact
                                        ? const BorderRadius.horizontal(
                                            left: Radius.circular(8),
                                          )
                                        : BorderRadius.zero,
                                  ),
                                  child: Column(
                                    children: [
                                      _AppHeader(
                                        controller: controller,
                                        compact: compact || compactRail,
                                        phone: phone,
                                      ),
                                      MotionSize(
                                        duration: AppMotion.duration(context,
                                            enabled: controller
                                                .settings.enableAnimations,
                                            milliseconds: 220),
                                        curve: Curves.easeOutCubic,
                                        child: AnimatedSwitcher(
                                          duration: AppMotion.duration(context,
                                              enabled: controller
                                                  .settings.enableAnimations,
                                              milliseconds: 220),
                                          switchInCurve: Curves.easeOutCubic,
                                          switchOutCurve: Curves.easeInCubic,
                                          transitionBuilder:
                                              (child, animation) =>
                                                  FadeTransition(
                                                      opacity: animation,
                                                      child: child),
                                          child: tablet
                                              ? KeyedSubtree(
                                                  key: const ValueKey(
                                                    'tablet-navigation',
                                                  ),
                                                  child: _buildTopTabs(
                                                    controller,
                                                    navTabs,
                                                  ),
                                                )
                                              : const SizedBox.shrink(
                                                  key: ValueKey(
                                                    'no-tablet-navigation',
                                                  ),
                                                ),
                                        ),
                                      ),
                                      Expanded(child: body),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                          // Bottom-right on desktop keeps messages clear of
                          // the endpoint and engine switchers in the header.
                          Positioned(
                            bottom: phone ? 12 : 16,
                            right: phone ? 12 : 16,
                            left: phone ? 12 : null,
                            child: _BannerOverlay(controller: controller),
                          ),
                        ],
                      ),
                    ),
                  ),
                ));
          },
        ),
      ),
    );
  }

  Widget _buildRail(
    BuildContext context,
    AppController controller,
    List<WorkspaceTab> navTabs, {
    required bool collapsed,
  }) {
    final theme = Theme.of(context);
    return Container(
      padding:
          EdgeInsets.fromLTRB(collapsed ? 8 : 10, 18, collapsed ? 8 : 10, 12),
      color: theme.extension<AppRailTheme>()!.background,
      child: Column(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: theme.extension<AppRailTheme>()!.logoBackground,
              borderRadius: BorderRadius.circular(10),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.18),
                  blurRadius: 18,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Icon(
              Icons.inventory_2_rounded,
              color: theme.extension<AppRailTheme>()!.foreground,
              size: 28,
            ),
          ),
          const SizedBox(height: 42),
          ...navTabs.map(
            (tab) => _RailDestination(
              jobs: tab == WorkspaceTab.tasks ? controller : null,
              index: navTabs.indexOf(tab),
              count: navTabs.length,
              selected: controller.activeTab == tab,
              icon: _tabIcon(tab, selected: false),
              selectedIcon: _tabIcon(tab, selected: true),
              label: _tabLabel(tab),
              collapsed: collapsed,
              onTap: () => controller.selectTab(tab),
            ),
          ),
          const Spacer(),
        ],
      ),
    );
  }

  Widget _buildTopTabs(
    AppController controller,
    List<WorkspaceTab> navTabs,
  ) {
    return Padding(
      key: const ValueKey('workspace-top-tabs'),
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: CompactSelector<WorkspaceTab>(
        selected: controller.activeTab,
        onChanged: controller.selectTab,
        expand: true,
        options: navTabs
            .map(
              (tab) => CompactSelectorOption(
                value: tab,
                badge: tab == WorkspaceTab.tasks
                    ? _jobBadgeText(controller)
                    : null,
                badgeDescription: tab == WorkspaceTab.tasks
                    ? _jobDescription(controller)
                    : null,
                hasError:
                    tab == WorkspaceTab.tasks && controller.failedJobs > 0,
                icon: _tabIcon(tab, selected: false),
                label: _tabLabel(tab),
              ),
            )
            .toList(),
      ),
    );
  }

  Widget _buildBottomNav(
    BuildContext context,
    AppController controller,
    List<WorkspaceTab> navTabs,
  ) {
    final iconsOnly = MediaQuery.textScalerOf(context).scale(14) > 19;
    return NavigationBar(
      labelBehavior: iconsOnly
          ? NavigationDestinationLabelBehavior.alwaysHide
          : NavigationDestinationLabelBehavior.alwaysShow,
      height: iconsOnly ? 56 : 72,
      selectedIndex: navTabs.contains(controller.activeTab)
          ? navTabs.indexOf(controller.activeTab)
          : 0,
      onDestinationSelected: (index) => controller.selectTab(navTabs[index]),
      // Labels stay on one line and ellipsize at large text scales or
      // narrow widths; the destination tooltip keeps the full name. The
      // style is applied per destination because the bar's own Material
      // resets DefaultTextStyle above them.
      destinations: navTabs
          .map(
            (tab) => DefaultTextStyle.merge(
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              child: NavigationDestination(
                icon: _jobIcon(
                    controller, tab, Icon(_tabIcon(tab, selected: false))),
                selectedIcon: _jobIcon(
                    controller, tab, Icon(_tabIcon(tab, selected: true))),
                label: _tabLabel(tab),
              ),
            ),
          )
          .toList(),
    );
  }

  static IconData _tabIcon(WorkspaceTab tab, {required bool selected}) {
    return switch (tab) {
      WorkspaceTab.tasks =>
        selected ? Icons.dashboard_customize : Icons.dashboard_outlined,
      WorkspaceTab.browser =>
        selected ? Icons.inventory_2 : Icons.inventory_2_outlined,
      WorkspaceTab.benchmark => selected ? Icons.tune : Icons.tune_outlined,
      WorkspaceTab.eventLog =>
        selected ? Icons.receipt_long : Icons.receipt_long_outlined,
      WorkspaceTab.settings =>
        selected ? Icons.settings : Icons.settings_outlined,
    };
  }

  static String _tabLabel(WorkspaceTab tab) {
    return switch (tab) {
      WorkspaceTab.tasks => 'Jobs',
      WorkspaceTab.browser => 'Buckets',
      WorkspaceTab.benchmark => 'Benchmark',
      WorkspaceTab.eventLog => 'Event Log',
      WorkspaceTab.settings => 'Settings',
    };
  }
}

String? _jobBadgeText(AppController c) => c.runningJobs > 0
    ? (c.runningJobs > 99 ? '99+' : '${c.runningJobs}')
    : c.failedJobs > 0
        ? '!'
        : null;

String _jobDescription(AppController c) =>
    '${c.runningJobs} running, ${c.failedJobs} failed';

Widget _jobIcon(AppController controller, WorkspaceTab tab, Widget icon) {
  if (tab != WorkspaceTab.tasks) return icon;
  final text = _jobBadgeText(controller);
  if (text == null) return icon;
  return Builder(
      builder: (context) => Badge(
          backgroundColor: controller.failedJobs > 0
              ? Theme.of(context).colorScheme.error
              : Theme.of(context).colorScheme.primary,
          textColor: controller.failedJobs > 0
              ? Theme.of(context).colorScheme.onError
              : Theme.of(context).colorScheme.onPrimary,
          label: Text(text, semanticsLabel: _jobDescription(controller)),
          child: icon));
}

class _RailDestination extends StatelessWidget {
  const _RailDestination({
    required this.jobs,
    required this.selected,
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.onTap,
    required this.collapsed,
    required this.index,
    required this.count,
  });

  final AppController? jobs;
  final int index, count;
  final bool selected;
  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final VoidCallback onTap;
  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    final rail = Theme.of(context).extension<AppRailTheme>()!;
    final textColor = rail.foreground;
    final glyph =
        Icon(selected ? selectedIcon : icon, color: textColor, size: 20);
    final status = jobs != null && _jobBadgeText(jobs!) != null
        ? ', ${_jobDescription(jobs!)}'
        : '';
    return NavigationItem(
        label: '$label, tab ${index + 1} of $count$status',
        selected: selected,
        onActivate: onTap,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Tooltip(
            message: label,
            child: Material(
                color: selected ? rail.selectedBackground : Colors.transparent,
                borderRadius: BorderRadius.circular(8),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: onTap,
                  child: SizedBox(
                    height: 48,
                    child: Row(
                      mainAxisAlignment: collapsed
                          ? MainAxisAlignment.center
                          : MainAxisAlignment.start,
                      children: [
                        SizedBox(width: collapsed ? 0 : 12),
                        jobs == null
                            ? glyph
                            : _jobIcon(jobs!, WorkspaceTab.tasks, glyph),
                        if (!collapsed) ...[
                          const SizedBox(width: 10),
                          Expanded(
                              child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .labelLarge
                                ?.copyWith(
                                  color: textColor,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                ),
                          )),
                        ],
                      ],
                    ),
                  ),
                )),
          ),
        ));
  }
}

class _AppHeader extends StatelessWidget {
  const _AppHeader({
    required this.controller,
    required this.compact,
    required this.phone,
  });

  final AppController controller;
  final bool compact;
  final bool phone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final desktopCompact = AppTheme.isDesktopPlatform(theme.platform);
    final desktopWide = !phone && !compact;
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
    final details = controller.selectedBucket?.name;
    final margin = EdgeInsets.fromLTRB(
      phone ? 8 : (desktopCompact ? 10 : 12),
      phone ? 6 : (desktopCompact ? 10 : 12),
      phone ? 8 : (desktopCompact ? 10 : 12),
      phone ? 4 : (desktopCompact ? 8 : 10),
    );
    final padding = EdgeInsets.fromLTRB(
      desktopCompact && !phone ? 12 : (phone ? 14 : 12),
      phone ? 6 : (desktopCompact ? 8 : (compact ? 10 : 12)),
      desktopCompact && !phone ? 12 : (phone ? 6 : 12),
      desktopCompact && !phone ? 8 : (phone ? 6 : 10),
    );
    return Container(
      width: double.infinity,
      margin: margin,
      padding: padding,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(
          phone ? 12 : (desktopCompact ? 8 : 10),
        ),
        color: theme.colorScheme.surface,
        border: Border.all(
          color: theme.colorScheme.outlineVariant,
        ),
      ),
      child: Row(children: [
        Expanded(
          child: phone
              ? Text(
                  _S3BrowserAppState._tabLabel(controller.activeTab),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                )
              : AnimatedSwitcher(
                  duration: AppMotion.duration(context,
                      enabled: controller.settings.enableAnimations),
                  layoutBuilder: (current, previous) => Stack(
                    alignment: Alignment.centerLeft,
                    children: [...previous, if (current != null) current],
                  ),
                  child: (desktopWide &&
                              controller.activeTab != WorkspaceTab.browser) ||
                          controller.engines.isEmpty
                      ? _DesktopHeaderMark(controller: controller)
                      : LayoutBuilder(
                          builder: (context, box) => Row(children: [
                                Flexible(
                                    child: Text(
                                        _S3BrowserAppState._tabLabel(
                                            controller.activeTab),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.titleMedium)),
                                if (controller.activeTab ==
                                        WorkspaceTab.browser &&
                                    details != null &&
                                    box.maxWidth > (largeText ? 340 : 240)) ...[
                                  const Padding(
                                      padding:
                                          EdgeInsets.symmetric(horizontal: 8),
                                      child:
                                          Icon(Icons.chevron_right, size: 18)),
                                  Flexible(
                                      flex: 2,
                                      child: Tooltip(
                                          message: details,
                                          child: TextButton.icon(
                                              onPressed: () => controller
                                                  .refreshObjects(prefix: ''),
                                              icon: const Icon(
                                                  Icons.inventory_2_outlined,
                                                  size: 18),
                                              label: Text(details,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis))))
                                ]
                              ])),
                ),
        ),
        const SizedBox(width: 8),
        if (phone)
          Flexible(
            flex: 2,
            child: _HeaderControlStrip(controller: controller, embedded: true),
          )
        else ...[
          SizedBox(
            width: largeText
                ? (MediaQuery.sizeOf(context).width - 264).clamp(430.0, 580.0)
                : (desktopCompact ? 430 : 500),
            child: _HeaderControlStrip(controller: controller, embedded: true),
          ),
          const SizedBox(width: 12),
          _HeaderThemeToggle(controller: controller),
        ],
      ]),
    );
  }
}

String _shortEngineLabel(AppController controller) {
  final engine = controller.engines
      .where((engine) => engine.id == controller.activeEngineId)
      .firstOrNull;
  return (engine?.label ?? controller.activeEngineId)
      .replaceFirst(RegExp(r'\s+Engine$'), '');
}

class _DesktopHeaderMark extends StatelessWidget {
  const _DesktopHeaderMark({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Object Data Browser',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        if (controller.activeTab == WorkspaceTab.browser)
          LayoutBuilder(builder: (context, constraints) {
            return Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (controller.selectedBucket != null)
                  _HeaderContextChip(
                    label: 'Bucket',
                    value: controller.selectedBucket!.name,
                    maxWidth: constraints.maxWidth,
                    onTap: () => controller.refreshObjects(prefix: ''),
                    highlighted: true,
                  ),
              ],
            );
          })
        else
          Text(
            controller.activeTab == WorkspaceTab.tasks
                ? 'Jobs · ${controller.runningJobs} running, ${controller.failedJobs} failed'
                : controller.activeTab == WorkspaceTab.settings
                    ? 'Settings · ${controller.settingsSectionName}'
                    : controller.activeTab == WorkspaceTab.eventLog
                        ? 'Event Log · ${controller.eventLog.length} events'
                        : 'Benchmark',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall,
          ),
      ],
    );
  }
}

class _HeaderContextChip extends StatelessWidget {
  const _HeaderContextChip({
    required this.label,
    required this.value,
    required this.maxWidth,
    this.highlighted = false,
    this.onTap,
  });

  final String label;
  final String value;
  final double maxWidth;
  final bool highlighted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final borderRadius = BorderRadius.circular(6);
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Tooltip(
        message: onTap == null ? '$label: $value' : 'Open bucket root: $value',
        child: Material(
          color: highlighted ? colors.primaryContainer : colors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: borderRadius,
            side: BorderSide(
              color: highlighted ? Colors.transparent : colors.outlineVariant,
            ),
          ),
          child: InkWell(
            onTap: onTap,
            borderRadius: borderRadius,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: highlighted
                          ? colors.onPrimaryContainer
                          : colors.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: highlighted
                            ? colors.onPrimaryContainer
                            : colors.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HeaderThemeToggle extends StatelessWidget {
  const _HeaderThemeToggle({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final darkMode = controller.settings.darkMode;
    return IconButton.filledTonal(
      tooltip: darkMode ? 'Switch to light mode' : 'Switch to dark mode',
      onPressed: () {
        unawaited(
          controller.updateSettings(
            controller.settings.copyWith(darkMode: !darkMode),
          ),
        );
      },
      icon: Icon(darkMode ? Icons.light_mode : Icons.dark_mode),
    );
  }
}

class _HeaderControlStrip extends StatelessWidget {
  const _HeaderControlStrip({
    required this.controller,
    this.embedded = false,
  });

  final AppController controller;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    final profiles = controller.profiles;
    final engines = controller.engines;
    final phone = Breakpoints.isPhone(MediaQuery.sizeOf(context).width);
    final desktopCompact =
        AppTheme.isDesktopPlatform(Theme.of(context).platform);
    return Container(
      margin: embedded
          ? EdgeInsets.zero
          : phone
              ? const EdgeInsets.only(top: 2)
              : EdgeInsets.fromLTRB(
                  desktopCompact ? 14 : 18,
                  0,
                  desktopCompact ? 14 : 18,
                  desktopCompact ? 10 : 14,
                ),
      padding: embedded
          ? EdgeInsets.zero
          : phone
              ? const EdgeInsets.only(top: 4)
              : EdgeInsets.fromLTRB(
                  desktopCompact ? 14 : 18,
                  desktopCompact ? 8 : 10,
                  desktopCompact ? 14 : 18,
                  0,
                ),
      child: phone
          ? Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                  style: TextButton.styleFrom(
                    backgroundColor:
                        Theme.of(context).colorScheme.primaryContainer,
                    foregroundColor:
                        Theme.of(context).colorScheme.onPrimaryContainer,
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    visualDensity: VisualDensity.compact,
                  ),
                  icon: const Icon(Icons.cloud_outlined, size: 18),
                  label: Tooltip(
                      message:
                          '${controller.selectedProfile?.name ?? 'Choose connection'} · ${_shortEngineLabel(controller)}',
                      child: Text(
                          controller.selectedProfile?.name ??
                              'Choose connection',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis)),
                  onPressed: () => showModalBottomSheet<void>(
                      context: context,
                      isScrollControlled: true,
                      builder: (context) => SafeArea(
                          child: ControllerContentFrame(
                              controller: controller,
                              signature: () => (
                                    controller.profiles,
                                    controller.engines,
                                    controller.selectedProfile,
                                    controller.activeEngineId,
                                  ),
                              builder: (context) => Padding(
                                  padding: EdgeInsets.fromLTRB(
                                      20,
                                      20,
                                      20,
                                      20 +
                                          MediaQuery.viewInsetsOf(context)
                                              .bottom),
                                  child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        _labeledPhoneField(context,
                                            label: 'Endpoint profile',
                                            child: _profileDropdown(
                                                context, controller.profiles,
                                                phone: true)),
                                        const SizedBox(height: 16),
                                        _labeledPhoneField(context,
                                            label: 'Backend engine',
                                            child: _engineDropdown(
                                                context, controller.engines,
                                                phone: true)),
                                        const SizedBox(height: 12),
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.pop(context),
                                            child: const Text('Done')),
                                      ])))))))
          : Container(
              constraints: const BoxConstraints(maxWidth: 460),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant),
              ),
              child: Row(
                children: [
                  Expanded(
                    flex: 11,
                    child: _connectionControl(
                      context,
                      label: 'Endpoint profile',
                      icon: Icons.cloud_outlined,
                      child: _profileDropdown(context, profiles,
                          phone: false, inline: true),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 10,
                    child: _connectionControl(
                      context,
                      label: 'Backend engine',
                      icon: Icons.memory_outlined,
                      child: _engineDropdown(context, engines,
                          phone: false, inline: true),
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  Widget _connectionControl(
    BuildContext context, {
    required String label,
    required IconData icon,
    required Widget child,
  }) {
    final theme = Theme.of(context);
    final tight = MediaQuery.textScalerOf(context).scale(14) > 18 &&
        MediaQuery.sizeOf(context).width < 820;
    return Row(children: [
      if (!tight) ...[
        Container(
          width: 38,
          height: 44,
          decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child:
              Icon(icon, size: 18, color: theme.colorScheme.onPrimaryContainer),
        ),
        const SizedBox(width: 8),
      ],
      Expanded(
          child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // One line: while the header is still being measured this slot can
          // be a few pixels wide, and a wrapping caption would grow the
          // header to hundreds of pixels for that frame.
          Text(label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          child,
        ],
      )),
    ]);
  }

  InputDecoration _inlineDecoration({String? hintText}) => InputDecoration(
        hintText: hintText,
        isDense: true,
        filled: false,
        constraints: const BoxConstraints(minHeight: 28),
        contentPadding: EdgeInsets.zero,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        disabledBorder: InputBorder.none,
        suffixIconConstraints:
            const BoxConstraints(minWidth: 20, minHeight: 28),
      );

  Widget _labeledPhoneField(
    BuildContext context, {
    required String label,
    required Widget child,
  }) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 4),
          child: Text(
            label,
            style: theme.textTheme.labelLarge?.copyWith(
              fontWeight: FontWeight.w700,
              color: theme.colorScheme.onSurfaceVariant,
              letterSpacing: 0,
            ),
          ),
        ),
        child,
      ],
    );
  }

  Widget _profileDropdown(
    BuildContext context,
    List<EndpointProfile> profiles, {
    required bool phone,
    bool inline = false,
  }) {
    final onSurface = phone ? Theme.of(context).colorScheme.onSurface : null;
    final selectedId = controller.selectedProfile?.id;
    final validProfileValue =
        profiles.any((p) => p.id == selectedId) ? selectedId : null;
    return AppSelectField<String>(
      value: validProfileValue,
      isExpanded: true,
      wrapSelectedText: false,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
            color: onSurface,
          ),
      decoration: inline
          ? _inlineDecoration(hintText: profiles.isEmpty ? 'No profile' : null)
          : InputDecoration(
              labelText: phone ? null : 'Endpoint profile',
              hintText: profiles.isEmpty ? 'No profile' : null,
              isDense: phone,
              constraints: phone ? const BoxConstraints(minHeight: 48) : null,
              contentPadding:
                  phone ? const EdgeInsets.fromLTRB(12, 12, 12, 10) : null,
            ),
      items: profiles
          .map(
            (profile) => AppSelectItem(
              value: profile.id,
              label: profile.name,
            ),
          )
          .toList(),
      onChanged: profiles.isEmpty
          ? null
          : (value) {
              if (value != null) {
                controller.setSelectedProfileById(value);
              }
            },
    );
  }

  Widget _engineDropdown(
    BuildContext context,
    List<EngineDescriptor> engines, {
    required bool phone,
    bool inline = false,
  }) {
    final activeId = controller.activeEngineId;
    final validEngineValue =
        engines.any((e) => e.id == activeId) ? activeId : null;
    return AppSelectField<String>(
      value: validEngineValue,
      isExpanded: true,
      decoration: inline
          ? _inlineDecoration()
          : InputDecoration(
              labelText: phone ? null : 'Backend engine',
              isDense: phone,
              constraints: phone ? const BoxConstraints(minHeight: 48) : null,
              contentPadding:
                  phone ? const EdgeInsets.fromLTRB(12, 12, 12, 10) : null,
            ),
      items: engines
          .map(
            (engine) => AppSelectItem(
              value: engine.id,
              label: controller.selectedProfile != null &&
                      !controller.supportsProfile(
                        controller.selectedProfile!,
                        engineId: engine.id,
                      )
                  ? '${engine.label} — ${controller.profileSupportReason(controller.selectedProfile!)}'
                  : engine.label,
              enabled: engine.available &&
                  (controller.selectedProfile == null ||
                      controller.supportsProfile(
                        controller.selectedProfile!,
                        engineId: engine.id,
                      )),
            ),
          )
          .toList(),
      onChanged: engines.isEmpty
          ? null
          : (value) {
              if (value != null) {
                controller.setEngine(value);
              }
            },
    );
  }
}

class _BannerOverlay extends StatefulWidget {
  const _BannerOverlay({required this.controller});

  final AppController controller;

  @override
  State<_BannerOverlay> createState() => _BannerOverlayState();
}

class _BannerOverlayState extends State<_BannerOverlay> {
  Timer? _timer;
  Object? _lastState;
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    _changed();
  }

  @override
  void dispose() {
    _timer?.cancel();
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final c = widget.controller;
    final state = (
      c.bannerMessage,
      c.clientKeyUnlockRequired,
      c.unlockingEncryptionKeyFile,
      c.bannerSeverity,
      c.hasBusyActions,
      c.bannerTask?.status,
    );
    if (state == _lastState) return;
    _lastState = state;
    _timer?.cancel();
    if (c.bannerMessage == null ||
        c.unlockingEncryptionKeyFile ||
        c.hasBusyActions ||
        (c.bannerTask?.isRunningLike ?? false)) {
      return;
    }
    final duration = switch (c.bannerSeverity) {
      BannerSeverity.error => null,
      BannerSeverity.warning => const Duration(seconds: 8),
      BannerSeverity.success => const Duration(seconds: 2),
      BannerSeverity.info => const Duration(milliseconds: 3500),
    };
    if (duration != null) {
      _timer = Timer(duration, () {
        if (mounted) c.clearBanner();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final colors = Theme.of(context).colorScheme;
    final vaultPhase = c.unlockingEncryptionKeyFile
        ? VaultWheelPhase.unlocking
        : c.showVaultUnlockResult
            ? VaultWheelPhase.unlocked
            : c.clientKeyUnlockRequired &&
                    (c.bannerMessage == null ||
                        c.bannerMessage!
                            .contains('Unlock your encryption key file'))
                ? VaultWheelPhase.locked
                : null;
    final severity = vaultPhase == VaultWheelPhase.unlocking
        ? BannerSeverity.info
        : c.bannerSeverity;
    final background = switch (severity) {
      BannerSeverity.error => colors.errorContainer,
      BannerSeverity.warning => colors.tertiaryContainer,
      BannerSeverity.success => colors.primaryContainer,
      BannerSeverity.info => colors.inverseSurface,
    };
    final transfer = c.bannerTransferStatus;
    final activity = c.bannerActivity;
    final animate =
        AppMotion.duration(context, enabled: c.settings.enableAnimations) >
            Duration.zero;
    final foreground = switch (severity) {
      BannerSeverity.error => colors.onErrorContainer,
      BannerSeverity.warning => colors.onTertiaryContainer,
      BannerSeverity.success => colors.onPrimaryContainer,
      BannerSeverity.info => colors.onInverseSurface,
    };
    return AnimatedSwitcher(
      duration: AppMotion.duration(context,
          enabled: c.settings.enableAnimations, milliseconds: 220),
      reverseDuration: AppMotion.duration(context,
          enabled: c.settings.enableAnimations, milliseconds: 160),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      layoutBuilder: (current, previous) => Stack(
          alignment: Alignment.bottomRight,
          children: [...previous, if (current != null) current]),
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: AnimatedBuilder(
          animation: animation,
          builder: (context, content) => Transform.translate(
              offset: Offset(0, 8 * (1 - animation.value)), child: content),
          child: child,
        ),
      ),
      child: c.bannerMessage == null &&
              !c.clientKeyUnlockRequired &&
              vaultPhase == null
          ? const SizedBox.shrink(key: ValueKey('banner-empty'))
          : Align(
              key: ValueKey(vaultPhase != null
                  ? 'banner-vault'
                  : transfer != null
                      ? 'banner-transfer'
                      : 'banner-${c.bannerTaskId ?? 'message'}'),
              alignment: Alignment.bottomRight,
              child: Semantics(
                  liveRegion: true,
                  child: MotionSize(
                      alignment: Alignment.centerRight,
                      duration: AppMotion.duration(context,
                          enabled: c.settings.enableAnimations,
                          milliseconds: 220),
                      curve: Curves.easeInOutCubic,
                      child: Material(
                        animationDuration: AppMotion.duration(context,
                            enabled: c.settings.enableAnimations,
                            milliseconds: 220),
                        color: background,
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                            constraints: const BoxConstraints(maxWidth: 480),
                            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
                            child:
                                Row(mainAxisSize: MainAxisSize.min, children: [
                              if (vaultPhase != null)
                                VaultWheelIndicator(
                                  phase: vaultPhase,
                                  animate: animate,
                                  foreground: foreground,
                                  accent: vaultPhase == VaultWheelPhase.locked
                                      ? foreground
                                      : vaultPhase == VaultWheelPhase.unlocked
                                          ? colors.primary
                                          : colors.inversePrimary,
                                  background: background,
                                )
                              else if (transfer != null)
                                TransferStatusIndicator(
                                    spec: TransferStatusSpec(
                                        phase: transfer.phase,
                                        direction: transfer.direction,
                                        progress: transfer.progress,
                                        itemCount: transfer.itemCount,
                                        copy: transfer.copy,
                                        animate: animate,
                                        foreground: foreground,
                                        background: background))
                              else if (activity != null)
                                BannerActivityIndicator(
                                    bucketAnimation: activity.bucketAnimation,
                                    spec: BannerActivitySpec(
                                        kind: activity.kind,
                                        phase: activity.phase,
                                        progress: activity.progress,
                                        count: activity.count,
                                        animate: animate,
                                        foreground: foreground,
                                        background: background)),
                              const SizedBox(width: 12),
                              Flexible(
                                  child: InkWell(
                                      onTap: vaultPhase == null &&
                                              c.bannerTaskId != null
                                          ? c.openBannerTask
                                          : null,
                                      child: Text(
                                          vaultPhase ==
                                                  VaultWheelPhase.unlocking
                                              ? 'Unlocking your encryption key file…'
                                              : c.visibleTransferText(c
                                                      .bannerMessage ??
                                                  'Unlock your encryption key file to access this vault.'),
                                          style:
                                              TextStyle(color: foreground)))),
                              if (c.clientKeyUnlockRequired &&
                                  vaultPhase != VaultWheelPhase.unlocking)
                                TextButton(
                                  onPressed: () =>
                                      showEncryptionKeyFileDialog(context, c),
                                  style: TextButton.styleFrom(
                                    foregroundColor: foreground,
                                  ),
                                  child: const Text('Unlock'),
                                ),
                              if (vaultPhase == null &&
                                  c.bannerSeverity == BannerSeverity.error)
                                TextButton(
                                    onPressed: c.openErrorDetails,
                                    style: TextButton.styleFrom(
                                        foregroundColor: foreground),
                                    child: const Text('Details'))
                              else if (vaultPhase == null &&
                                  c.bannerTaskId != null)
                                TextButton(
                                    onPressed: c.openBannerTask,
                                    style: TextButton.styleFrom(
                                        foregroundColor: foreground),
                                    child: const Text('Details')),
                              if (vaultPhase != VaultWheelPhase.unlocking)
                                IconButton(
                                    tooltip: 'Dismiss message',
                                    onPressed: c.clearBanner,
                                    icon: Icon(Icons.close, color: foreground)),
                            ])),
                      ))),
            ),
    );
  }
}
