import '../models/domain_models.dart';

/// Location identity excludes presentation-only edits such as renaming a profile.
bool sameStorageTarget(EndpointProfile? a, EndpointProfile? b) =>
    identical(a, b) ||
    (a != null &&
        b != null &&
        a.id == b.id &&
        a.endpointType == b.endpointType &&
        a.endpointUrl == b.endpointUrl &&
        a.region == b.region &&
        a.pathStyle == b.pathStyle &&
        a.connection == b.connection &&
        a.accessKey == b.accessKey &&
        a.secretKey == b.secretKey &&
        a.sessionToken == b.sessionToken &&
        a.signerOverride == b.signerOverride &&
        a.verifyTls == b.verifyTls);

/// A window ends at a local budget, which may fall inside a provider page.
/// Keep the remainder together with its real continuation token.
class ListingState {
  int revision = 0;
  List<ObjectEntry>? _published;
  Map<(String, bool), ObjectEntry> _rows = {};
  bool containsRow(List<ObjectEntry> items, ObjectEntry row) =>
      identical(_published, items)
          ? identical(_rows[(row.key, row.isFolder)], row)
          : revision == 0 || items.contains(row);
  List<ObjectEntry> remainder = const [];
  ListCursor? providerCursor;
  Set<String> visited = {};
  void reset() {
    revision++;
    _published = null;
    _rows = {};
    remainder = const [];
    providerCursor = null;
    visited = {};
  }
}

class ListingWindow {
  ListingWindow(this.limit, this.items, this.cursor, this.pageNumber,
      {required this.visited, this.remainder = const []}) {
    for (final item in items) {
      _seen[(item.key, item.isFolder)] = item;
      _characters += item.key.length;
    }
  }
  final int limit;
  final List<ObjectEntry> items;
  final Set<String> visited;
  final _seen = <(String, bool), ObjectEntry>{};
  int _characters = 0;
  int pageNumber;
  ListCursor cursor;
  List<ObjectEntry> remainder;
  String? warning;
  bool get full => items.length >= limit || _characters >= 16 * 1024 * 1024;
  bool get hasMore => remainder.isNotEmpty || cursor.hasMore;

  void append(List<ObjectEntry> rows) {
    remainder = const [];
    for (var i = 0; i < rows.length; i++) {
      final item = rows[i];
      final id = (item.key, item.isFolder);
      if (_seen.containsKey(id)) continue;
      if (full) {
        remainder = rows.sublist(i);
        break;
      }
      _seen[id] = item;
      items.add(item);
      _characters += item.key.length;
    }
  }

  void commit(ListingState state) {
    state._published = items;
    state._rows = _seen;
    state.visited = visited;
    state.remainder = remainder;
    state.providerCursor = cursor;
  }
}
