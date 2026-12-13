import 'dart:collection';

/// Append in constant time. Readers share one stable newest-first snapshot
/// until the next event arrives.
class BoundedLog<T> {
  BoundedLog(this.limit) : assert(limit > 0);
  final int limit;
  final _entries = ListQueue<T>();
  List<T>? _snapshot;

  List<T> get entries => _snapshot ??= List.unmodifiable(_entries);

  void add(T entry) {
    if (_entries.length == limit) _entries.removeLast();
    _entries.addFirst(entry);
    _snapshot = null;
  }

  void replace(List<T> entries) {
    _entries
      ..clear()
      ..addAll(entries.take(limit));
    _snapshot = null;
  }
}
