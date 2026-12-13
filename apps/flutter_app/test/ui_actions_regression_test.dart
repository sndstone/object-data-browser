import 'dart:async';

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:s3_browser_crossplat/app/s3_browser_app.dart';
import 'package:s3_browser_crossplat/browser/object_table.dart';
import 'package:s3_browser_crossplat/widgets/app_form_dialog.dart';

import 'gui_226_test.dart' as gui;
import 'improvements_test.dart' as fixture;

void main() {
  for (final width in [390.0, 1440.0]) {
    testWidgets('selection keeps the toolbar transition at $width px',
        (tester) async {
      final c = await gui.frame(tester, width: width);
      // Mount with motion enabled so the initial outgoing child also
      // receives the regular transition duration.
      await gui.closeFrame(tester);
      c.settings = c.settings.copyWith(enableAnimations: true);
      c.clearBanner();
      await tester.pumpWidget(S3BrowserApp(controller: c));
      await tester.pumpAndSettle();
      if (width < 700) {
        await tester.tap(find.text('Objects').first);
        await tester.pumpAndSettle();
      }
      final before = find.byKey(const ValueKey('browse-actions'));
      final after = find.byKey(const ValueKey('selection-actions'));
      expect(before, findsOneWidget);
      await c.setSelectedObject(
          c.pagedVisibleObjects.firstWhere((entry) => !entry.isFolder));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      expect(before, findsOneWidget);
      expect(after, findsOneWidget);
      expect(
          find
              .descendant(of: before, matching: find.byTooltip('View tools'))
              .hitTestable(),
          findsNothing);
      await tester.pumpAndSettle();
      expect(before, findsNothing);
      expect(after, findsOneWidget);
      await gui.closeFrame(tester);
    });
  }

  for (final scale in [100, 150]) {
    testWidgets('phone file actions stay directly reachable at $scale%',
        (tester) async {
      final c = await gui.frame(tester, width: 390);
      c.settings = c.settings.copyWith(uiScalePercent: scale);
      c.clearBanner();
      c.changed();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Objects').first);
      await tester.pumpAndSettle();
      final file = c.pagedVisibleObjects.firstWhere((entry) => !entry.isFolder);
      await c.setSelectedObject(file);
      await tester.pumpAndSettle();
      final bar = find.byKey(const ValueKey('selection-actions'));
      Finder action(String label) => find
          .descendant(of: bar, matching: find.byTooltip(label))
          .hitTestable();
      for (final label in [
        'Deselect',
        'Download',
        'Share link',
        'Copy key',
        'Manage object',
        'Delete'
      ]) {
        expect(action(label), findsOneWidget, reason: label);
      }
      expect(find.descendant(of: bar, matching: find.byIcon(Icons.more_horiz)),
          findsNothing);
      await tester.tap(action('Delete'));
      await tester.pumpAndSettle();
      expect(find.text('Delete 1 object(s)?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(c.deletes, 0);
      await tester.tap(action('Deselect'));
      await tester.pumpAndSettle();
      expect(c.selectedObject, isNull);
      await c.setSelectedObject(file);
      await tester.pumpAndSettle();
      await tester.tap(action('Share link'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('presign')), findsOneWidget);
      expect(c.selectedObjectDetails?.presignedUrl, isNotNull);
      await gui.closeFrame(tester);
    });
  }

  testWidgets(
      'large-text phone can reach both the pager and next listing window',
      (tester) async {
    final c = fixture.controller(fixture.TestingEngine(), fixture.Repository());
    addTearDown(c.dispose);
    await c.initialize();
    await c.listAllObjectsForCurrentBucket(all: false);
    c.settings = c.settings.copyWith(uiScalePercent: 150);
    c.listingBudgetReached = true;
    c.clearBanner();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(S3BrowserApp(controller: c));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Objects').first);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('object-load-more')).hitTestable(),
        findsOneWidget);
    expect(find.byKey(const ValueKey('object-page-next')).hitTestable(),
        findsOneWidget);
    expect(tester.takeException(), isNull);
    await gui.closeFrame(tester);
  });

  testWidgets('row menu dismissal preserves inspection and checked files',
      (tester) async {
    final c = await gui.frame(tester);
    final files =
        c.pagedVisibleObjects.where((entry) => !entry.isFolder).toList();
    await c.setSelectedObject(files.first);
    c.toggleObjectSelection(files.first);
    await tester.pumpAndSettle();
    final details = c.selectedObjectDetails;
    expect(details, isNotNull);
    final other = find.descendant(
        of: find.byType(ObjectTable), matching: find.text(files[1].name));
    await tester.tap(other, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Inspect object'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(c.selectedObjectDetails, same(details));
    expect(c.selectedObject, same(files.first));
    expect(c.objectSelection.keys, unorderedEquals([files.first.key]));
    final select = find.byTooltip('Select all matching loaded objects');
    expect(
        tester
            .widget<Checkbox>(
                find.descendant(of: select, matching: find.byType(Checkbox)))
            .value,
        isNull);
    await tester.tap(select);
    await tester.pumpAndSettle();
    expect(
        c.objectSelection.keys,
        unorderedEquals(
            c.visibleObjects.where((o) => !o.isFolder).map((o) => o.key)));
    await tester.tap(find.byTooltip('Clear checked objects'));
    await tester.pumpAndSettle();
    expect(c.objectSelection.keys, isEmpty);
    await gui.closeFrame(tester);
  });

  testWidgets('save blocks editing and dismissal, then restores focus on error',
      (tester) async {
    final field = TextEditingController(text: 'first');
    final focus = FocusNode();
    addTearDown(field.dispose);
    addTearDown(focus.dispose);
    final pending = Completer<void>();
    final saved = <String>[];
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => showDialog<String>(
                        context: context,
                        builder: (_) => AppFormDialog<String>(
                              title: 'Edit',
                              value: () => field.text,
                              onSave: (value) async {
                                saved.add(value);
                                if (saved.length == 1) await pending.future;
                              },
                              extraActions: [
                                TextButton(
                                    onPressed: () => field.clear(),
                                    child: const Text('Reset'))
                              ],
                              child: TextField(
                                  controller: field,
                                  focusNode: focus,
                                  autofocus: true),
                            )),
                    child: const Text('Start'))))));
    await tester.tap(find.text('Start'));
    await tester.pumpAndSettle();
    expect(focus.hasFocus, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(focus.canRequestFocus, isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    await tester.tapAt(tester.getCenter(find.text('Reset')));
    await tester.tapAt(tester.getCenter(find.byType(TextField)));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(field.text, 'first');
    expect(saved, ['first']);
    expect(find.byType(TextField), findsOneWidget);
    pending.completeError(StateError('Save failed'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Save failed'), findsOneWidget);
    expect(focus.hasFocus, isTrue);
    await tester.enterText(find.byType(TextField), 'second');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(saved, ['first', 'second']);
    expect(find.byType(TextField), findsNothing);
  });
}
