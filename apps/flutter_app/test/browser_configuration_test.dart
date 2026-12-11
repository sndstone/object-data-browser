import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:s3_browser_crossplat/browser/bucket_cors_dialog.dart';
import 'package:s3_browser_crossplat/browser/content_headers_dialog.dart';
import 'package:s3_browser_crossplat/widgets/underline_tabs.dart';

Widget _dialog(Widget dialog) => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () =>
                showDialog<void>(context: context, builder: (_) => dialog),
            child: const Text('Open editor'),
          ),
        ),
      ),
    );

void main() {
  testWidgets(
      'a CORS template adds a configured rule without replacing existing rules',
      (tester) async {
    const existing = {
      'ID': 'original',
      'AllowedMethods': ['GET'],
      'AllowedOrigins': ['https://old.example'],
    };
    List<Map<String, Object?>>? saved;
    await tester.pumpWidget(_dialog(BucketCorsDialog(
      rules: const [existing],
      onSave: (value) async => saved = corsRules(value),
    )));
    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add rule'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom rule'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Browser uploads'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Allowed origins'),
        'https://upload.example');
    await tester.pumpAndSettle();
    final useRule = find.widgetWithText(FilledButton, 'Use rule');
    expect(tester.widget<FilledButton>(useRule).onPressed, isNotNull);
    await tester.tap(useRule);
    await tester.pumpAndSettle();
    expect(find.textContaining('https://upload.example'), findsOneWidget);
    final saveRules = find.widgetWithText(FilledButton, 'Save rules');
    expect(tester.widget<FilledButton>(saveRules).onPressed, isNotNull);
    await tester.tap(saveRules);
    await tester.pumpAndSettle();
    expect(saved, [
      existing,
      {
        'AllowedOrigins': ['https://upload.example'],
        'AllowedMethods': ['PUT', 'POST'],
        'AllowedHeaders': ['*'],
        'ExposeHeaders': ['ETag'],
        'MaxAgeSeconds': 300,
      },
    ]);
    expect(corsRules(jsonEncode({'CORSRules': saved})), saved);
  });

  testWidgets('batch header edits send only explicit sets and removals',
      (tester) async {
    Map<String, String>? saved;
    await tester.pumpWidget(_dialog(ContentHeadersDialog(
      headers: const {},
      azure: false,
      objectCount: 2,
      onSave: (value) async => saved = value,
    )));
    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Apply changes'))
            .onPressed,
        isNull);
    await tester.tap(find.text('Keep').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set value'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Content-Type value'),
        'application/json');
    await tester.tap(find.text('Keep').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Apply changes'));
    await tester.pumpAndSettle();
    expect(saved, {'Content-Type': 'application/json', 'Cache-Control': ''});
  });

  testWidgets('invalid Expires input blocks saving until corrected',
      (tester) async {
    Map<String, String>? saved;
    await tester.pumpWidget(_dialog(ContentHeadersDialog(
      headers: const {},
      azure: false,
      onSave: (value) async => saved = value,
    )));
    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();
    final expiresMode = find.text('Keep').last;
    await tester.ensureVisible(expiresMode);
    await tester.tap(expiresMode);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set value'));
    await tester.pumpAndSettle();

    final expires = find.widgetWithText(TextField, 'Expires value');
    final apply = find.widgetWithText(FilledButton, 'Apply changes');
    await tester.ensureVisible(expires);
    await tester.enterText(expires, 'Wed, 21 Oct');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('Enter an HTTP date'), findsOneWidget);
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);

    const date = 'Wed, 21 Oct 2026 07:28:00 GMT';
    await tester.enterText(expires, ' $date ');
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(saved, {'Expires': date});
  });

  testWidgets('inspector pages two hidden tabs and shows all when they fit',
      (tester) async {
    Widget tabs(double width) => MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: UnderlineTabs<String>(
                  tabs: const [
                    UnderlineTab(value: 'detail', label: 'Details'),
                    UnderlineTab(value: 'preview', label: 'Preview'),
                  ],
                  overflow: const [
                    UnderlineTab(value: 'tools', label: 'Tools'),
                    UnderlineTab(value: 'events', label: 'Events'),
                  ],
                  selected: 'detail',
                  onChanged: (_) {},
                  fitOverflow: true,
                ),
              ),
            ),
          ),
        );
    await tester.pumpWidget(tabs(320));
    await tester.tap(find.byTooltip('Next inspector views'));
    await tester.pumpAndSettle();
    expect(find.text('Events'), findsOneWidget);
    await tester.tap(find.byTooltip('Previous inspector views'));
    await tester.pumpAndSettle();
    expect(find.text('Details'), findsOneWidget);
    await tester.pumpWidget(tabs(600));
    await tester.pumpAndSettle();
    expect(find.text('Details'), findsOneWidget);
    expect(find.text('Events'), findsOneWidget);
    expect(find.byTooltip('Next inspector views'), findsNothing);
  });
}
