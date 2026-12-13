import '../widgets/empty_state.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../controllers/app_controller.dart';
import '../models/domain_models.dart';
import '../theme/app_motion.dart';
import 'object_table.dart';
import 'empty_bucket_state.dart';
import '../utils/format.dart';
import '../widgets/app_menu.dart';
import '../widgets/copyable_value.dart';
import '../widgets/touch_targets.dart';

/// Friendly labels paired with untouched navigation prefixes.
List<({String label, String prefix})> objectPrefixBreadcrumbs(String prefix) {
  final crumbs = <({String label, String prefix})>[];
  final segments = RegExp(r'[^/]+').allMatches(prefix);
  for (final segment in segments) {
    final end = segment.end < prefix.length ? segment.end + 1 : segment.end;
    crumbs.add((label: segment.group(0)!, prefix: prefix.substring(0, end)));
  }
  return crumbs;
}

class ObjectPanel extends StatefulWidget {
  const ObjectPanel(
      {super.key,
      required this.controller,
      required this.onUpload,
      required this.onDelete,
      required this.onCreatePrefix,
      required this.onInspector,
      this.onManage,
      this.onRename,
      this.onShare,
      required this.onContextMenu});
  final AppController controller;
  final ValueChanged<BuildContext> onUpload;
  final VoidCallback onDelete, onCreatePrefix, onInspector;
  final VoidCallback? onManage, onShare;
  final ValueChanged<ObjectEntry>? onRename;
  final Future<void> Function(ObjectEntry, Rect) onContextMenu;

  @override
  State<ObjectPanel> createState() => _ObjectPanelState();
}

class _ObjectPanelState extends State<ObjectPanel> {
  bool _viewExpanded = false;
  // Keep the existing fade when selection moves the strip below the path.
  final _toolbarSwitcherKey = GlobalKey();
  late final TextEditingController _search =
      TextEditingController(text: controller.objectFilterValue);
  final FocusNode _searchFocus = FocusNode();
  Timer? _debounce;
  late String _externalValue;
  late Object _searchContext;
  Object get _contextSignature => (
        controller.selectedProfile?.id,
        controller.selectedBucket?.name,
        controller.currentPrefix,
        controller.objectFilterMode
      );
  @override
  void initState() {
    super.initState();
    _externalValue = controller.objectFilterValue;
    _searchContext = _contextSignature;
    controller.objectSearchFocus.addListener(_focusSearch);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && controller.pendingObjectSearchFocus) _focusSearch();
    });
  }

  void _focusSearch() {
    controller.pendingObjectSearchFocus = false;
    _searchFocus.requestFocus();
  }

  @override
  void didUpdateWidget(covariant ObjectPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_searchContext != _contextSignature) {
      _searchContext = _contextSignature;
      _debounce?.cancel();
      _externalValue = controller.objectFilterValue;
      _search.text = _externalValue;
    } else if (_externalValue != controller.objectFilterValue) {
      _externalValue = controller.objectFilterValue;
      if (_search.text != _externalValue) {
        _debounce?.cancel();
        _search.text = _externalValue;
      }
    }
  }

  void _apply(String value) {
    _debounce?.cancel();
    controller.applyObjectFilter(value);
  }

  /// Clears the field and, when a filter is active, the applied filter too,
  /// keeping focus in the field so typing can continue.
  void _clearSearch() {
    if (_debounce?.isActive == true) {
      setState(() => _debounce!.cancel());
    }
    _search.clear();
    if (controller.objectFilterValue.isNotEmpty ||
        controller.objectFilterError != null) {
      _apply('');
    }
    _searchFocus.requestFocus();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    controller.objectSearchFocus.removeListener(_focusSearch);
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  AppController get controller => widget.controller;
  ValueChanged<BuildContext> get onUpload => widget.onUpload;
  VoidCallback get onDelete => widget.onDelete;
  VoidCallback get onCreatePrefix => widget.onCreatePrefix;
  VoidCallback get onInspector => widget.onInspector;

  Future<void> _listAll(BuildContext context) async {
    final revision = controller.listingRevision;
    final limit =
        formatCount(controller.settings.performance.listingWindowObjects);
    final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
                title: const Text('List all object keys?'),
                scrollable: true,
                content: Text(
                    'Reading more pages may incur request charges. Each window holds up to $limit keys. Long keys can fill it sooner. Text and regex search only the loaded window.'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('List all'))
                ]));
    if (accepted == true && revision == controller.listingRevision) {
      await controller.listAllObjectsForCurrentBucket();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final hasBucket = c.selectedBucket != null;
    final busy = c.isBusy('refresh-objects');
    return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.delete): () {
            if (FocusManager.instance.primaryFocus?.context?.widget
                is! EditableText) {
              onDelete();
            }
          },
          const SingleActivator(LogicalKeyboardKey.escape):
              c.clearObjectSelection,
        },
        child: Card(
            child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _toolbar(context, hasBucket: hasBucket, busy: busy),
                      TweenAnimationBuilder<double>(
                        tween: Tween<double>(
                            begin: _viewExpanded ? 1 : 0,
                            end: _viewExpanded ? 1 : 0),
                        duration: AppMotion.duration(context,
                            enabled: c.settings.enableAnimations),
                        curve: Curves.easeInOutCubic,
                        builder: (context, reveal, child) => reveal == 0
                            ? const SizedBox(width: double.infinity)
                            : ClipRect(
                                child: Align(
                                  alignment: Alignment.topCenter,
                                  heightFactor: reveal,
                                  child: Opacity(
                                    opacity: reveal,
                                    child: IgnorePointer(
                                      ignoring: !_viewExpanded,
                                      child: ExcludeFocus(
                                        excluding: !_viewExpanded,
                                        child: ExcludeSemantics(
                                            excluding: !_viewExpanded,
                                            child: child!),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                                color: Theme.of(context)
                                    .colorScheme
                                    .surfaceContainerLow,
                                borderRadius: BorderRadius.circular(12)),
                            child: Padding(
                                padding: const EdgeInsets.all(6),
                                child:
                                    Wrap(spacing: 4, runSpacing: 4, children: [
                                  _tool(
                                      'Flat view',
                                      Icons.account_tree_outlined,
                                      hasBucket
                                          ? () => c.toggleFlatView(!c.flatView)
                                          : null,
                                      toggled: c.flatView),
                                  _tool(
                                      'Create prefix',
                                      Icons.create_new_folder_outlined,
                                      hasBucket ? onCreatePrefix : null),
                                  _tool(
                                      'Show loaded rows',
                                      Icons.view_agenda_outlined,
                                      () => c
                                          .setShowAllObjects(!c.showAllObjects),
                                      toggled: c.showAllObjects),
                                  _tool(
                                      'List all',
                                      Icons.cloud_download_outlined,
                                      c.objectCursor.hasMore && !busy
                                          ? () => _listAll(context)
                                          : null),
                                ])),
                          ),
                        ),
                      ),
                      if (busy || c.filteringObjects)
                        const LinearProgressIndicator(minHeight: 2),
                      Expanded(child: _listing(hasBucket: hasBucket)),
                      // The listing summary only means something once a
                      // bucket is open.
                      if (hasBucket) ...[
                        const Divider(height: 1),
                        if (c.objects.isNotEmpty &&
                            c.objectListingError != null &&
                            !busy)
                          Row(children: [
                            const Icon(Icons.warning_amber, size: 18),
                            const SizedBox(width: 6),
                            Expanded(
                                child: Tooltip(
                                    message: c.objectListingError!,
                                    child: Text(c.objectListingError!
                                            .startsWith('Partial listing')
                                        ? 'Partial listing'
                                        : 'Refresh failed · Previous results'))),
                            TextButton(
                                onPressed: () =>
                                    c.refreshObjects(listAll: c.listAllKeys),
                                child: const Text('Retry'))
                          ]),
                        _footer(context, busy: busy),
                      ],
                    ]))));
  }

  Widget _listing({required bool hasBucket}) {
    final c = controller;
    final objects = c.pagedVisibleObjects;
    final busy = c.isBusy('refresh-objects');
    final canSelectAll =
        _debounce?.isActive != true && c.canSelectMatchingObjects;

    if (objects.isNotEmpty) {
      return ObjectTable(
          visibleNameFor: c.visibleObjectName,
          visibleKeyFor: c.visibleObjectKey,
          isClientEncrypted: c.isClientEncrypted,
          objects: objects,
          selectedKey: c.selectedObject?.key,
          selectedKeys: c.objectSelection.keys,
          compactRows: c.settings.compactRows,
          sortField: c.objectSortField,
          descending: c.objectSortDescending,
          onSort: (field) {
            if (field == c.objectSortField) {
              c.toggleObjectSortDirection();
            } else {
              if (c.objectSortDescending) {
                c.toggleObjectSortDirection();
              }
              c.setObjectSortField(field);
            }
          },
          onToggle: (o, range) {
            if (!range || canSelectAll) {
              c.toggleObjectSelection(o, range: range);
            }
          },
          matchingFiles: c.matchingFileCount,
          onSelectAll: canSelectAll ? c.selectAllLoadedObjects : null,
          onClearSelection: canSelectAll ? c.clearObjectSelection : null,
          contentTypeFor: c.objectContentType,
          onSelect: c.setSelectedObject,
          onShowContextMenu: widget.onContextMenu);
    }
    if (busy || c.filteringObjects) {
      return Center(
          child: Text(busy ? 'Loading objects…' : 'Filtering objects…'));
    }
    if (hasBucket && c.objects.isEmpty && c.objectListingError != null) {
      return EmptyState(
          key: const ValueKey('object-listing-error'),
          icon: Icons.cloud_off_outlined,
          title: 'Could not list objects',
          message: c.objectListingError!,
          action: TextButton.icon(
              key: const ValueKey('object-listing-retry'),
              onPressed: c.refreshObjects,
              icon: const Icon(Icons.refresh),
              label: const Text('Retry')));
    }
    if (hasBucket && c.objects.isEmpty && c.objectFilterError == null) {
      return EmptyBucketState(
        destination:
            '${c.selectedBucket!.name}/${c.visiblePrefix(c.currentPrefix)}',
        isRoot: c.currentPrefix.isEmpty,
        onUpload: c.isBusy('upload') ? null : onUpload,
      );
    }
    if (c.selectedProfile == null) {
      return EmptyState(
          icon: Icons.folder_open_outlined,
          title: 'No connection configured',
          message: 'Create an endpoint profile to connect to your storage.',
          action: TextButton(
              onPressed: () => c.selectTab(WorkspaceTab.settings),
              child: const Text('Create profile')));
    }
    if (!hasBucket) {
      return EmptyState(
          icon: Icons.folder_open_outlined,
          title: 'No bucket open',
          message: 'Pick a bucket or refresh the list for this endpoint.',
          action: TextButton(
              onPressed: c.refreshBuckets,
              child: const Text('Refresh buckets')));
    }
    return EmptyState(
        icon: Icons.folder_open_outlined,
        title: 'No matching objects',
        message: 'Change the filter or load more keys.',
        action: TextButton(
            onPressed: _clearSearch, child: const Text('Clear filter')));
  }

  // Keep the summary and controls aligned on desktop. At small widths
  // give the next-window warning enough room alongside the pager.
  Widget _footer(BuildContext context, {required bool busy}) {
    final c = controller;
    final summary = _listingSummary(c);
    const compact = VisualDensity.compact;
    return LayoutBuilder(builder: (context, box) {
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final split = c.objectCursor.hasMore &&
          box.maxWidth < (c.listingBudgetReached ? 540 : 360) * scale;
      final caption = Tooltip(
          message: summary,
          child: Text(summary,
              key: const ValueKey('object-listing-summary'),
              maxLines: split ? 2 : 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall));
      final controls = <Widget>[
        if (c.objectPageCount > 1 && !c.showAllObjects) ...[
          IconButton(
              key: const ValueKey('object-page-previous'),
              tooltip: 'Previous page',
              visualDensity: compact,
              onPressed: c.objectPage > 1 ? c.previousObjectPage : null,
              icon: const Icon(Icons.chevron_left)),
          Semantics(
              label: 'Page ${c.objectPage} of ${c.objectPageCount}',
              excludeSemantics: true,
              child: Text('${c.objectPage}/${c.objectPageCount}',
                  style: Theme.of(context).textTheme.labelMedium)),
          IconButton(
              key: const ValueKey('object-page-next'),
              tooltip: 'Next page',
              visualDensity: compact,
              onPressed:
                  c.objectPage < c.objectPageCount ? c.nextObjectPage : null,
              icon: const Icon(Icons.chevron_right)),
        ],
        if (c.objectCursor.hasMore) ...[
          const SizedBox(width: 4),
          TextButton(
              key: const ValueKey('object-load-more'),
              style: TextButton.styleFrom(visualDensity: compact),
              onPressed: busy
                  ? null
                  : () => c.listAllObjectsForCurrentBucket(
                      all: false, nextWindow: c.listingBudgetReached),
              child: Text(c.listingBudgetReached
                  ? 'Next window (clear loaded)'
                  : 'Load more')),
        ],
      ];
      if (split) {
        return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              caption,
              Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: controls),
            ]);
      }
      return SizedBox(
          height: 44,
          child: Row(children: [Expanded(child: caption), ...controls]));
    });
  }

  static String _listingSummary(AppController c) {
    if (c.filteringObjects) return 'Filtering · Previous results';
    if (c.objectFilterError != null) return 'Filter failed · Previous results';
    if (c.isBusy('refresh-objects')) {
      return c.objects.isEmpty ? 'Loading objects…' : 'Refreshing objects…';
    }
    final matching = c.visibleObjects.length;
    // 'Load more' beside the summary already signals that more exist.
    final loaded = '${formatCount(c.objects.length)} loaded';
    if (matching == 0) return 'No matches · $loaded';
    if (matching == c.objects.length &&
        c.currentObjectPageStart == 1 &&
        c.currentObjectPageEnd == matching) {
      // Everything loaded is on screen; the range would only repeat it.
      return loaded;
    }
    return '${formatCount(c.currentObjectPageStart)}–'
        '${formatCount(c.currentObjectPageEnd)} of '
        '${formatCount(matching)} matching · $loaded';
  }

  /// A labelled view tool. Toggles ([toggled] non-null) expose their state
  /// to assistive technology as well as through the selected fill. The
  /// visible label already names the action, so no tooltip repeats it.
  Widget _tool(String label, IconData icon, VoidCallback? action,
          {bool? toggled}) =>
      MergeSemantics(
          child: Semantics(
              toggled: toggled,
              child: TextButton.icon(
                onPressed: action,
                style: toggled == true
                    ? TextButton.styleFrom(
                        backgroundColor:
                            Theme.of(context).colorScheme.secondaryContainer)
                    : null,
                icon: Icon(icon),
                label: Text(label),
              )));

  /// Keep navigation and actions above search at every window width.
  Widget _toolbar(BuildContext context,
      {required bool hasBucket, required bool busy}) {
    final c = controller;
    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final selected =
          c.objectSelection.keys.isNotEmpty || c.selectedObject != null;
      final stack = selected ? width < 560 * scale : width < 192 + 132 * scale;
      final path = Row(children: [
        Expanded(child: _breadcrumbBar(context, hasBucket: hasBucket)),
        if (stack)
          IconButton(
              tooltip: 'Inspector',
              onPressed: onInspector,
              icon: const Icon(Icons.view_sidebar_outlined)),
      ]);
      final actions = ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: AnimatedSwitcher(
            key: _toolbarSwitcherKey,
            duration: AppMotion.duration(context,
                enabled: c.settings.enableAnimations, milliseconds: 180),
            switchInCurve: const Interval(.45, 1, curve: Curves.easeOutCubic),
            switchOutCurve: const Interval(.55, 1, curve: Curves.easeOutCubic),
            layoutBuilder: (current, previous) =>
                Stack(alignment: Alignment.centerRight, children: [
              for (final old in previous)
                IgnorePointer(
                    child: ExcludeFocus(child: ExcludeSemantics(child: old))),
              if (current != null) current,
            ]),
            child: selected
                ? KeyedSubtree(
                    key: const ValueKey('selection-actions'),
                    child: _selectionActions(context))
                : KeyedSubtree(
                    key: const ValueKey('browse-actions'),
                    child: _browseActions(context,
                        hasBucket: hasBucket,
                        busy: busy,
                        labeled: width >= 460 * scale)),
          ));
      return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (stack) ...[path, actions] else
              Row(children: [
                Expanded(child: path),
                ConstrainedBox(
                    constraints: selected
                        ? BoxConstraints.tightFor(width: width * .73)
                        : BoxConstraints(maxWidth: width - 140 * scale),
                    child: actions),
                IconButton(
                    tooltip: 'Inspector',
                    onPressed: onInspector,
                    icon: const Icon(Icons.view_sidebar_outlined))
              ]),
            const SizedBox(height: 6),
            _searchField(context, hasBucket: hasBucket)
          ]));
    });
  }

  Widget _browseActions(BuildContext context,
      {required bool hasBucket, required bool busy, required bool labeled}) {
    final c = controller;
    final uploading = c.isBusy('upload');
    final uploadLabel = uploading ? 'Stop upload' : 'Upload';
    const uploadKey = ValueKey('object-upload-button');
    const viewKey = ValueKey('object-view-tools');
    final uploadIcon =
        Icon(uploading ? Icons.stop_circle_outlined : Icons.upload_file);
    final viewIcon = Icon(_viewExpanded ? Icons.expand_less : Icons.tune);
    void toggleView() => setState(() => _viewExpanded = !_viewExpanded);
    return Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Builder(builder: (buttonContext) {
            final action = uploading
                ? c.canCancelForegroundTransfer('upload')
                    ? () => c.cancelForegroundTransfer('upload')
                    : null
                : hasBucket
                    ? () => onUpload(buttonContext)
                    : null;
            return labeled
                ? FilledButton.icon(
                    key: uploadKey,
                    onPressed: action,
                    icon: uploadIcon,
                    label: Text(uploadLabel))
                : IconButton.filled(
                    key: uploadKey,
                    tooltip: uploadLabel,
                    onPressed: action,
                    icon: uploadIcon);
          }),
          SizedBox(width: labeled ? 8 : 4),
          MergeSemantics(
              child: Semantics(
            expanded: _viewExpanded,
            child: labeled
                ? OutlinedButton.icon(
                    key: viewKey,
                    onPressed: toggleView,
                    icon: viewIcon,
                    label: const Text('View tools'))
                : IconButton.outlined(
                    key: viewKey,
                    onPressed: toggleView,
                    icon: viewIcon,
                    tooltip: 'View tools'),
          )),
          IconButton(
              tooltip: busy ? 'Cancel listing' : 'Refresh object list',
              onPressed: busy
                  ? () => c.cancelAction('refresh-objects')
                  : hasBucket
                      ? c.refreshObjects
                      : null,
              icon: Icon(busy ? Icons.stop_circle_outlined : Icons.refresh)),
        ]);
  }

  // The target stays visible. Move actions onto a second line before
  // sacrificing the filename or hiding a control offscreen.
  Widget _selectionActions(BuildContext context) {
    final c = controller;
    final theme = Theme.of(context);
    final keys = c.objectSelection.keys;
    final object = c.selectedObject;
    final single = keys.isEmpty ? object : null;
    final file = single != null && !single.isFolder;
    final provider = c.selectedProfile?.endpointType;
    final label = keys.isNotEmpty
        ? '${formatCount(keys.length)} selected · ${formatBytes(c.selectedObjectBytes)}'
        : c.visibleObjectName(single!);
    final encrypted = keys.isNotEmpty
        ? keys
            .any((key) => key.endsWith('.age') && c.clientRuleFor(key) != null)
        : file && c.isClientEncrypted(single);
    final stopping = c.canCancelForegroundTransfer('download');
    final share = file &&
        c.profileCapability('object.presign') &&
        provider != EndpointProfileType.azureBlob;
    final slot = usesTouchTargets(context) ? 48.0 : 40.0;
    final target = Row(children: [
      SizedBox.square(
          dimension: slot,
          child: IconButton(
              tooltip: keys.isNotEmpty ? 'Clear selection' : 'Deselect',
              onPressed: keys.isNotEmpty
                  ? c.clearObjectSelection
                  : c.clearSelectedObject,
              icon: const Icon(Icons.close, size: 20))),
      Expanded(
          child: Tooltip(
              message: label,
              child: Text(label,
                  maxLines: keys.isEmpty ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.onPrimaryContainer,
                      fontWeight: FontWeight.w700)))),
    ]);
    return DecoratedBox(
        decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer.withValues(alpha: .55),
            borderRadius: BorderRadius.circular(10)),
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: LayoutBuilder(builder: (context, box) {
              final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
              final controls =
                  <({String label, IconData icon, VoidCallback? run})>[
                if (file || keys.isNotEmpty)
                  (
                    label: stopping ? 'Stop download' : 'Download',
                    icon:
                        stopping ? Icons.stop_circle_outlined : Icons.download,
                    run: stopping
                        ? () => c.cancelForegroundTransfer('download')
                        : c.isBusy('download')
                            ? null
                            : c.startSampleDownload
                  ),
                if (encrypted)
                  (
                    label: 'Download encrypted copy',
                    icon: Icons.lock_outline,
                    run: c.isBusy('download')
                        ? null
                        : () => c.startSampleDownload(encryptedCopy: true)
                  ),
                if (share)
                  (
                    label: 'Share link',
                    run: c.isBusy('presign')
                        ? null
                        : widget.onShare ?? c.generateSelectedPresignedUrl,
                    icon: Icons.link
                  ),
                if (single != null)
                  (
                    label: 'Copy key',
                    run: () => copyValue(c, 'Key', single.key),
                    icon: Icons.content_copy_outlined
                  ),
                if (file &&
                    widget.onRename != null &&
                    (provider == EndpointProfileType.awsS3 ||
                        provider?.isGoogleCloudStorage == true))
                  (
                    label: 'Rename object',
                    run: () => widget.onRename!(single),
                    icon: Icons.drive_file_rename_outline
                  ),
                if ((keys.isNotEmpty || file) &&
                    c.profileCapability('storage.admin') &&
                    widget.onManage != null)
                  (
                    label: keys.isEmpty
                        ? 'Manage object'
                        : 'Manage selected objects',
                    run: widget.onManage,
                    icon: Icons.tune
                  ),
                (
                  label: 'Delete',
                  run: c.isBusy('delete-object') ? null : onDelete,
                  icon: Icons.delete_outline
                ),
              ];
              final roomForLabel = box.maxWidth - controls.length * slot;
              // Reserve the clear target plus the filename or batch summary.
              final targetWidth = slot + (keys.isEmpty ? 120 : 156) * scale;
              final inline = roomForLabel >= targetWidth;
              final allowance =
                  inline ? roomForLabel - targetWidth : roomForLabel;
              final buttons = Wrap(
                  alignment: WrapAlignment.spaceEvenly,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: controls.map((control) {
                    final primary = control.icon == Icons.download ||
                        control.icon == Icons.stop_circle_outlined;
                    final delete = control.icon == Icons.delete_outline;
                    final icon = Icon(control.icon, size: 20);
                    if (control.icon == Icons.download &&
                        allowance >= 110 * scale) {
                      return FilledButton.icon(
                          onPressed: control.run,
                          icon: icon,
                          label: Text(control.label));
                    }
                    if ((delete || control.icon == Icons.link) &&
                        allowance >= 350 * scale) {
                      return TextButton.icon(
                          style: TextButton.styleFrom(
                              foregroundColor:
                                  delete ? theme.colorScheme.error : null),
                          onPressed: control.run,
                          icon: icon,
                          label: Text(control.label));
                    }
                    return SizedBox.square(
                        dimension: slot,
                        child: primary
                            ? IconButton.filled(
                                tooltip: control.label,
                                onPressed: control.run,
                                icon: icon)
                            : IconButton(
                                tooltip: control.label,
                                color: delete ? theme.colorScheme.error : null,
                                onPressed: control.run,
                                icon: icon));
                  }).toList());
              return inline
                  ? Row(children: [
                      Expanded(child: target),
                      ConstrainedBox(
                          constraints: BoxConstraints(
                              maxWidth: box.maxWidth - targetWidth),
                          child: buttons)
                    ])
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [target, buttons]);
            })));
  }

  /// Bucket name is the breadcrumb root, so the panel needs no separate
  /// title row.
  Widget _breadcrumbBar(BuildContext context, {required bool hasBucket}) {
    final c = controller;
    final theme = Theme.of(context);
    final parts = objectPrefixBreadcrumbs(c.currentPrefix);
    final separator = Text('/',
        style: theme.textTheme.titleSmall
            ?.copyWith(color: theme.colorScheme.onSurfaceVariant));
    // Loose alignment keeps short paths left-aligned; long paths scroll
    // with the current folder in view.
    return Align(
        alignment: Alignment.centerLeft,
        child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            reverse: true,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Tooltip(
                  message: 'Go to bucket root',
                  child: TextButton(
                      style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6)),
                      onPressed: hasBucket && parts.isNotEmpty
                          ? () => c.refreshObjects(prefix: '')
                          : null,
                      child: Text(c.selectedBucket?.name ?? 'Objects',
                          style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: parts.isEmpty
                                  ? theme.colorScheme.onSurface
                                  : null)))),
              for (var i = 0; i < parts.length; i++) ...[
                separator,
                TextButton(
                    style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 6)),
                    onPressed: i == parts.length - 1
                        ? null
                        : () => c.refreshObjects(prefix: parts[i].prefix),
                    child: Text(
                        c
                            .visiblePrefix(parts[i].prefix)
                            .replaceFirst(RegExp(r'/$'), '')
                            .split('/')
                            .last,
                        style: i == parts.length - 1
                            ? theme.textTheme.titleSmall?.copyWith(
                                color: theme.colorScheme.onSurface,
                                fontWeight: FontWeight.w700)
                            : null)),
              ],
              if (parts.isNotEmpty) separator,
            ])));
  }

  Widget _searchField(BuildContext context, {required bool hasBucket}) {
    final c = controller;
    return TextFormField(
        key: const ValueKey('object-search'),
        controller: _search,
        focusNode: _searchFocus,
        onChanged: (value) {
          if (c.objectFilterMode == BrowserFilterMode.prefix) return;
          final pending = _debounce?.isActive == true;
          _debounce?.cancel();
          _debounce = Timer(const Duration(milliseconds: 250), () {
            _apply(value);
            if (mounted) setState(() {});
          });
          if (!pending) setState(() {});
        },
        enabled: hasBucket,
        decoration: InputDecoration(
            hintText: switch (c.objectFilterMode) {
              BrowserFilterMode.prefix => 'Go to path',
              BrowserFilterMode.text => 'Search loaded objects',
              BrowserFilterMode.regex => 'Regular expression',
            },
            errorText: c.objectFilterError,
            // The shortcut hint gives way to a clear button once there is
            // something to clear.
            suffixIcon: ValueListenableBuilder<TextEditingValue>(
              valueListenable: _search,
              builder: (context, value, _) => value.text.isNotEmpty && hasBucket
                  ? IconButton(
                      key: const ValueKey('object-search-clear'),
                      tooltip: 'Clear filter',
                      onPressed: _clearSearch,
                      icon: const Icon(Icons.close, size: 18))
                  : Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Center(
                        widthFactor: 1,
                        heightFactor: 1,
                        child: ExcludeSemantics(
                          child: Text(
                            {TargetPlatform.macOS, TargetPlatform.iOS}
                                    .contains(Theme.of(context).platform)
                                ? '⌘K'
                                : 'Ctrl K',
                            style: Theme.of(context).textTheme.labelSmall,
                          ),
                        ),
                      ),
                    ),
            ),
            prefixIconConstraints: const BoxConstraints(minHeight: 48),
            prefixIcon: Padding(
              padding: const EdgeInsets.only(left: 4, right: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PopupMenuButton<BrowserFilterMode>(
                    key: const ValueKey('object-search-mode'),
                    tooltip: 'Search mode',
                    enabled: hasBucket,
                    position: PopupMenuPosition.under,
                    offset: const Offset(0, AppMenuStyle.anchorGap),
                    popUpAnimationStyle: AppMenuStyle.animationFor(context),
                    onSelected: (mode) {
                      _debounce?.cancel();
                      c.setObjectFilterMode(mode);
                    },
                    itemBuilder: (_) => [
                      for (final (mode, label) in const [
                        (BrowserFilterMode.prefix, 'Prefix'),
                        (BrowserFilterMode.text, 'Text'),
                        (BrowserFilterMode.regex, 'Regex'),
                      ])
                        appMenuItem(
                            value: mode,
                            label: label,
                            selected: mode == c.objectFilterMode),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 12),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Text(
                            switch (c.objectFilterMode) {
                              BrowserFilterMode.prefix => 'Prefix',
                              BrowserFilterMode.text => 'Text',
                              BrowserFilterMode.regex => 'Regex',
                            },
                            style: Theme.of(context).textTheme.labelLarge),
                        const SizedBox(width: 4),
                        const Icon(Icons.expand_more, size: 16),
                      ]),
                    ),
                  ),
                  Container(
                      width: 1,
                      height: 22,
                      color: Theme.of(context).colorScheme.outlineVariant),
                ],
              ),
            )),
        onFieldSubmitted: _apply);
  }
}
