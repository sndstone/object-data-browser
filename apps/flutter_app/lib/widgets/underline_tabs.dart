import 'package:flutter/material.dart';
import 'app_menu.dart';
import 'edge_fade_scroll.dart';
import 'navigation_item.dart';

class UnderlineTab<T> {
  const UnderlineTab({required this.value, required this.label});
  final T value;
  final String label;
}

/// A single row of text tabs with an underline indicator. Tabs that do not
/// belong in the row are offered through a trailing overflow menu; an active
/// overflow tab is shown in the row so the current view is always visible.
class UnderlineTabs<T> extends StatefulWidget {
  const UnderlineTabs({
    super.key,
    required this.tabs,
    required this.selected,
    required this.onChanged,
    this.overflow = const [],
    this.overflowTooltip = 'More views',
    this.fitOverflow = false,
  });

  final List<UnderlineTab<T>> tabs;
  final List<UnderlineTab<T>> overflow;
  final T selected;
  final ValueChanged<T> onChanged;
  final String overflowTooltip;
  final bool fitOverflow;

  @override
  State<UnderlineTabs<T>> createState() => _UnderlineTabsState<T>();
}

class _UnderlineTabsState<T> extends State<UnderlineTabs<T>> {
  bool? _showSecondPage;

  @override
  void didUpdateWidget(covariant UnderlineTabs<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected != oldWidget.selected) _showSecondPage = null;
  }

  @override
  Widget build(BuildContext context) {
    // Reserve the bolder label width in both states so emphasis never shifts
    // adjacent tabs when the original, immediate selection highlight changes.
    final widths = {
      for (final tab in [...widget.tabs, ...widget.overflow])
        tab.value: _tabWidth(context, tab),
    };
    return LayoutBuilder(builder: (context, constraints) {
      final visible = [...widget.tabs];
      final hidden = [...widget.overflow];
      var inRow = visible.fold(0.0, (sum, tab) => sum + widths[tab.value]!);
      const controlWidth = 48.0;
      if (widget.fitOverflow) {
        final total =
            hidden.fold(inRow, (sum, tab) => sum + widths[tab.value]!);
        if (total <= constraints.maxWidth) {
          visible.addAll(hidden);
          hidden.clear();
        } else {
          while (hidden.length > 2 &&
              inRow + widths[hidden.first.value]! + controlWidth <=
                  constraints.maxWidth) {
            final added = hidden.removeAt(0);
            visible.add(added);
            inRow += widths[added.value]!;
          }
        }
      }
      final page = widget.fitOverflow &&
          hidden.length == 2 &&
          inRow + controlWidth <= constraints.maxWidth &&
          hidden.fold(0.0, (sum, tab) => sum + widths[tab.value]!) +
                  controlWidth <=
              constraints.maxWidth;
      final activeHidden = hidden.any((tab) => tab.value == widget.selected);
      final second = page && (_showSecondPage ?? activeHidden);
      if (!page && activeHidden) {
        final index = hidden.indexWhere((tab) => tab.value == widget.selected);
        visible.add(hidden.removeAt(index));
      }
      return _row(context, widths, second ? hidden : visible, hidden,
          page: page, second: second);
    });
  }

  Widget _row(
    BuildContext context,
    Map<T, double> widths,
    List<UnderlineTab<T>> visible,
    List<UnderlineTab<T>> hidden, {
    required bool page,
    required bool second,
  }) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
      child: Row(children: [
        Expanded(
          child: EdgeFadeScroll(
            child: Row(children: [
              for (var i = 0; i < visible.length; i++)
                SizedBox(
                    width: widths[visible[i].value],
                    child: _tab(context, visible[i], i, visible.length)),
            ]),
          ),
        ),
        if (page)
          IconButton(
            tooltip:
                second ? 'Previous inspector views' : 'Next inspector views',
            icon: Icon(second ? Icons.chevron_left : Icons.chevron_right),
            onPressed: () => setState(() => _showSecondPage = !second),
          )
        else if (hidden.isNotEmpty)
          PopupMenuButton<T>(
            tooltip: widget.overflowTooltip,
            icon: const Icon(Icons.more_horiz),
            position: PopupMenuPosition.under,
            offset: const Offset(0, AppMenuStyle.anchorGap),
            popUpAnimationStyle: AppMenuStyle.animationFor(context),
            onSelected: widget.onChanged,
            itemBuilder: (_) => [
              for (final tab in hidden)
                appMenuItem(
                    value: tab.value,
                    label: tab.label,
                    selected: tab.value == widget.selected),
            ],
          ),
      ]),
    );
  }

  double _tabWidth(BuildContext context, UnderlineTab<T> tab) {
    final painter = TextPainter(
      text: TextSpan(
          text: tab.label,
          style: Theme.of(context)
              .textTheme
              .labelLarge
              ?.copyWith(fontWeight: FontWeight.w800)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width.ceilToDouble() + 20;
    painter.dispose();
    return width;
  }

  Widget _tab(BuildContext context, UnderlineTab<T> tab, int index, int count) {
    final theme = Theme.of(context);
    final active = tab.value == widget.selected;
    final color =
        active ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant;
    return NavigationItem(
      label: '${tab.label}, tab ${index + 1} of $count',
      selected: active,
      onActivate: () => widget.onChanged(tab.value),
      child: InkWell(
        onTap: () => widget.onChanged(tab.value),
        child: Container(
          constraints: const BoxConstraints(minHeight: 40),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          key: active ? const ValueKey('tab-underline') : null,
          decoration: BoxDecoration(
              border: Border(
                  bottom: BorderSide(
            width: 2,
            color: active ? theme.colorScheme.primary : Colors.transparent,
          ))),
          child: Text(
            tab.label,
            maxLines: 1,
            style: theme.textTheme.labelLarge?.copyWith(
              color: color,
              fontWeight: active ? FontWeight.w800 : FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
