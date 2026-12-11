import 'dart:convert';

import 'package:flutter/material.dart';

import '../widgets/app_form_dialog.dart';
import '../widgets/app_select_field.dart';

List<Map<String, Object?>> corsRules(String text) {
  final json = jsonDecode(text.trim().isEmpty ? '[]' : text);
  if (json is Map && (json.length != 1 || !json.containsKey('CORSRules'))) {
    throw const FormatException(
        'The CORS document must contain only CORSRules.');
  }
  final rules = json is Map ? json['CORSRules'] : json;
  if (rules is! List || rules.any((rule) => rule is! Map)) {
    throw const FormatException('Use a list of rules or a CORSRules object.');
  }
  return rules.map((rule) => Map<String, Object?>.from(rule as Map)).toList();
}

class BucketCorsDialog extends StatefulWidget {
  const BucketCorsDialog(
      {super.key, required this.rules, required this.onSave});

  final List<Map<String, Object?>> rules;
  final Future<void> Function(String) onSave;

  @override
  State<BucketCorsDialog> createState() => _BucketCorsDialogState();
}

class _BucketCorsDialogState extends State<BucketCorsDialog> {
  late final _rules = List.of(widget.rules);

  Future<void> _edit([int? index]) async {
    final rule = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (_) =>
          _CorsRuleDialog(initial: index == null ? null : _rules[index]),
    );
    if (!mounted || rule == null) return;
    setState(() {
      if (index == null) {
        _rules.add(rule);
      } else {
        _rules[index] = rule;
      }
    });
  }

  void _move(int current, int offset) =>
      setState(() => _rules.insert(current + offset, _rules.removeAt(current)));

  @override
  Widget build(BuildContext context) => AppFormDialog<String>(
        title: 'Bucket CORS rules',
        width: 640,
        dirty: jsonEncode(_rules) != jsonEncode(widget.rules),
        valid: jsonEncode(_rules) != jsonEncode(widget.rules),
        value: () => jsonEncode(_rules),
        submitLabel: _rules.isEmpty ? 'Remove configuration' : 'Save rules',
        onSave: widget.onSave,
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text(
              'Rules are checked in order. CORS controls browser requests. Object permissions still apply.'),
          if (_rules.isEmpty)
            const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('No CORS rules configured.')),
          for (var i = 0; i < _rules.length; i++) ...[
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_rules[i]['ID']?.toString() ?? 'Rule ${i + 1}'),
              subtitle: Text([
                for (final name in ['AllowedMethods', 'AllowedOrigins'])
                  if (_rules[i][name] case final List values) values.join(', '),
              ].join(' · ')),
              onTap: () => _edit(i),
              trailing: PopupMenuButton<String>(
                tooltip: 'Rule actions',
                onSelected: (action) {
                  switch (action) {
                    case 'edit':
                      _edit(i);
                      break;
                    case 'up':
                      _move(i, -1);
                      break;
                    case 'down':
                      _move(i, 1);
                      break;
                    case 'remove':
                      setState(() => _rules.removeAt(i));
                      break;
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'edit', child: Text('Edit rule')),
                  if (i > 0)
                    const PopupMenuItem(value: 'up', child: Text('Move up')),
                  if (i + 1 < _rules.length)
                    const PopupMenuItem(
                        value: 'down', child: Text('Move down')),
                  const PopupMenuItem(
                      value: 'remove', child: Text('Remove rule')),
                ],
              ),
            ),
            const Divider(height: 1),
          ],
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _rules.length >= 100 ? null : () => _edit(),
              icon: const Icon(Icons.add),
              label: const Text('Add rule'),
            ),
          ),
        ]),
      );
}

class _CorsRuleDialog extends StatefulWidget {
  const _CorsRuleDialog({this.initial});
  final Map<String, Object?>? initial;

  @override
  State<_CorsRuleDialog> createState() => _CorsRuleDialogState();
}

class _CorsRuleDialogState extends State<_CorsRuleDialog> {
  static const _methods = ['GET', 'HEAD', 'PUT', 'POST', 'DELETE'];
  late final _methodsSelected = _items('AllowedMethods').toSet();
  late final _id =
      TextEditingController(text: widget.initial?['ID']?.toString());
  late final _origins =
      TextEditingController(text: _items('AllowedOrigins').join('\n'));
  late final _headers =
      TextEditingController(text: _items('AllowedHeaders').join('\n'));
  late final _exposed =
      TextEditingController(text: _items('ExposeHeaders').join('\n'));
  late final _age =
      TextEditingController(text: widget.initial?['MaxAgeSeconds']?.toString());
  String _preset = 'custom';

  List<String> _items(String name) => switch (widget.initial?[name]) {
        final List value => value.map((item) => '$item').toList(),
        _ => const [],
      };

  List<String> _lines(TextEditingController field) => field.text
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toSet()
      .toList();

  Map<String, Object?> _value() {
    final rule = {...?widget.initial};
    final fields = <String, Object?>{
      'ID': _id.text.trim(),
      'AllowedOrigins': _lines(_origins),
      'AllowedMethods': _methodsSelected.toList(),
      'AllowedHeaders': _lines(_headers),
      'ExposeHeaders': _lines(_exposed),
      'MaxAgeSeconds': int.tryParse(_age.text.trim()),
    };
    for (final MapEntry(:key, :value) in fields.entries) {
      if (value == null || value == '' || (value is List && value.isEmpty)) {
        rule.remove(key);
      } else {
        rule[key] = value;
      }
    }
    return rule;
  }

  void _applyPreset(String preset) {
    setState(() {
      _preset = preset;
      if (preset == 'custom') return;
      _methodsSelected
        ..clear()
        ..addAll(switch (preset) {
          'upload' => ['PUT', 'POST'],
          'signed' => _methods,
          _ => ['GET', 'HEAD'],
        });
      _headers.text = preset == 'read' ? '' : '*';
      _exposed.text = 'ETag';
      _age.text = '300';
    });
  }

  @override
  void dispose() {
    for (final field in [_id, _origins, _headers, _exposed, _age]) {
      field.dispose();
    }
    super.dispose();
  }

  Widget _field(String label, TextEditingController field,
          {int lines = 1, String? hint}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: field,
          minLines: lines,
          maxLines: lines == 1 ? 1 : 5,
          decoration: InputDecoration(labelText: label, helperText: hint),
          onChanged: (_) => setState(() {}),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final origins = _lines(_origins);
    final seconds = int.tryParse(_age.text.trim());
    final valid = origins.isNotEmpty &&
        origins.every((origin) =>
            origin == '*' ||
            RegExp(r'^https?://[^/\s?#]+$').hasMatch(origin)) &&
        _methodsSelected.isNotEmpty &&
        _methodsSelected.every(_methods.contains) &&
        _id.text.length <= 255 &&
        (_age.text.trim().isEmpty ||
            (seconds != null && seconds >= 0 && seconds <= 2147483647));
    return AppFormDialog<Map<String, Object?>>(
      title: widget.initial == null ? 'Add CORS rule' : 'Edit CORS rule',
      valid: valid,
      dirty: true,
      value: _value,
      submitLabel: 'Use rule',
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        AppSelectField<String>(
          value: _preset,
          items: const [
            AppSelectItem(value: 'custom', label: 'Custom rule'),
            AppSelectItem(value: 'read', label: 'Browser downloads'),
            AppSelectItem(value: 'upload', label: 'Browser uploads'),
            AppSelectItem(value: 'signed', label: 'Signed browser requests'),
          ],
          decoration: const InputDecoration(labelText: 'Template'),
          onChanged: (value) => _applyPreset(value!),
        ),
        const SizedBox(height: 12),
        _field('Rule name (optional)', _id),
        _field('Allowed origins', _origins,
            lines: 2,
            hint: 'One origin per line, such as https://app.example.com or *'),
        Text('Allowed methods', style: Theme.of(context).textTheme.labelLarge),
        Wrap(spacing: 8, runSpacing: 4, children: [
          for (final method in _methods)
            FilterChip(
              label: Text(method),
              selected: _methodsSelected.contains(method),
              onSelected: (enabled) => setState(() {
                _preset = 'custom';
                if (enabled) {
                  _methodsSelected.add(method);
                } else {
                  _methodsSelected.remove(method);
                }
              }),
            ),
        ]),
        const SizedBox(height: 12),
        _field('Allowed request headers', _headers,
            lines: 2, hint: 'One header name or wildcard per line'),
        _field('Exposed response headers', _exposed,
            lines: 2, hint: 'One header name per line'),
        _field('Preflight cache time in seconds', _age),
      ]),
    );
  }
}
