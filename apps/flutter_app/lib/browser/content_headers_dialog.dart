import 'dart:io';

import 'package:flutter/material.dart';

import '../widgets/app_form_dialog.dart';
import '../widgets/app_select_field.dart';

class ContentHeadersDialog extends StatefulWidget {
  const ContentHeadersDialog({
    super.key,
    required this.headers,
    required this.onSave,
    required this.azure,
    this.objectCount = 1,
  });

  final Map<String, String> headers;
  final Future<void> Function(Map<String, String>) onSave;
  final bool azure;
  final int objectCount;

  @override
  State<ContentHeadersDialog> createState() => _ContentHeadersDialogState();
}

enum _HeaderChange { keep, set, remove }

class _ContentHeadersDialogState extends State<ContentHeadersDialog> {
  late final _fields = {
    for (final name in [
      'Content-Type',
      'Cache-Control',
      'Content-Disposition',
      'Content-Encoding',
      'Content-Language',
      if (!widget.azure) 'Expires',
    ])
      name: TextEditingController(text: _initialValue(name)),
  };
  final _changes = <String, _HeaderChange>{};

  String _initialValue(String name) {
    final value = widget.headers.entries
            .where((entry) => entry.key.toLowerCase() == name.toLowerCase())
            .firstOrNull
            ?.value ??
        '';
    final date = name == 'Expires' ? DateTime.tryParse(value) : null;
    return date == null ? value : HttpDate.format(date.toUtc());
  }

  @override
  void dispose() {
    for (final field in _fields.values) {
      field.dispose();
    }
    super.dispose();
  }

  String? _error(String name, String value) {
    if (value.trim().isEmpty) return 'Enter a value or choose Remove.';
    if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
      return 'Use a single line without control characters.';
    }
    if (name == 'Expires') {
      try {
        HttpDate.parse(value.trim());
      } on HttpException {
        return 'Enter an HTTP date, for example Wed, 21 Oct 2026 07:28:00 GMT.';
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => AppFormDialog<Map<String, String>>(
        title: widget.objectCount == 1
            ? 'Edit content headers'
            : 'Edit headers on ${widget.objectCount} objects',
        valid: _changes.values.any((change) => change != _HeaderChange.keep) &&
            _changes.entries.every((entry) =>
                entry.value != _HeaderChange.set ||
                _error(entry.key, _fields[entry.key]!.text) == null),
        dirty: _changes.values.any((change) => change != _HeaderChange.keep),
        value: () => {
          for (final entry in _changes.entries)
            if (entry.value != _HeaderChange.keep)
              entry.key: entry.value == _HeaderChange.remove
                  ? ''
                  : _fields[entry.key]!.text.trim(),
        },
        onSave: widget.onSave,
        submitLabel: 'Apply changes',
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text(
              'Choose which headers to set or remove. Keep preserves each object’s current value.'),
          if (!widget.azure)
            const Text(
                'S3 applies header edits by copying to the same key. This may create a version.'),
          const SizedBox(height: 12),
          for (final entry in _fields.entries) ...[
            AppSelectField<_HeaderChange>(
              decoration: InputDecoration(labelText: entry.key),
              value: _changes[entry.key] ?? _HeaderChange.keep,
              items: const [
                AppSelectItem(value: _HeaderChange.keep, label: 'Keep'),
                AppSelectItem(value: _HeaderChange.set, label: 'Set value'),
                AppSelectItem(value: _HeaderChange.remove, label: 'Remove'),
              ],
              onChanged: (value) =>
                  setState(() => _changes[entry.key] = value!),
            ),
            if (_changes[entry.key] == _HeaderChange.set ||
                (_changes[entry.key] != _HeaderChange.remove &&
                    entry.value.text.isNotEmpty))
              TextField(
                controller: entry.value,
                readOnly: _changes[entry.key] != _HeaderChange.set,
                onChanged: (_) => setState(() {}),
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: '${entry.key} value',
                  errorText: _changes[entry.key] == _HeaderChange.set
                      ? _error(entry.key, entry.value.text)
                      : null,
                ),
              ),
            const SizedBox(height: 12),
          ],
        ]),
      );
}
