import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:s3_browser_crossplat/services/mock_engine_service.dart';
import 'package:s3_browser_crossplat/controllers/bounded_log.dart';
import 'package:s3_browser_crossplat/controllers/app_controller.dart';
import 'package:s3_browser_crossplat/models/domain_models.dart';
import 'package:s3_browser_crossplat/browser/browser_content_signature.dart';
import 'listing_cancellation_test.dart' hide main;
import 'upload_batch_test.dart' show FileEngine;

const other = EndpointProfile(
    id: 'B',
    name: 'Second',
    endpointUrl: 'http://localhost:9001',
    region: 'us-east-1',
    accessKey: 'fixture',
    secretKey: 'fixture',
    pathStyle: true,
    verifyTls: false);
const b = BucketSummary(
    name: 'other',
    region: 'us-east-1',
    objectCountHint: 0,
    versioningEnabled: false);
const failure =
    EngineException(code: ErrorCode.timeout, message: 'fixture failed');

class _Engine extends StalledListingEngine {
  final requestedProfiles = <String>[];
  Completer<List<CapabilityDescriptor>>? delayed;
  @override
  Future<List<CapabilityDescriptor>> getCapabilities(
      {required String engineId, required EndpointProfile profile}) async {
    final hold = delayed;
    delayed = null;
    return hold?.future ?? Future.value(<CapabilityDescriptor>[]);
  }

  @override
  Future<List<BucketSummary>> listBuckets(
      {required String engineId, required EndpointProfile profile}) async {
    requestedProfiles.add(profile.id);
    if (profile.id == 'B') return [b];
    return bucketRequest.future;
  }

  @override
  Future<BucketAdminState> getBucketAdminState(
          {required String engineId,
          required EndpointProfile profile,
          required String bucketName}) =>
      MockEngineService().getBucketAdminState(
          engineId: engineId, profile: profile, bucketName: bucketName);
  @override
  Future<void> testProfile(
          {required String engineId, required EndpointProfile profile}) async =>
      throw failure;
  @override
  Future<TransferJob> pauseTransfer(
          {required String engineId, required String jobId}) async =>
      throw failure;
  @override
  Future<TransferJob> resumeTransfer(
          {required String engineId, required String jobId}) async =>
      throw failure;
}

class _Rows extends ListBase<ObjectEntry> {
  int reads = 0;
  final entry = object('test.txt');
  @override
  int get length => 100000;
  @override
  set length(int n) => throw UnimplementedError();
  @override
  ObjectEntry operator [](int i) {
    reads++;
    return entry;
  }

  @override
  void operator []=(int i, ObjectEntry v) => throw UnimplementedError();
}

void main() {
  late _Engine e;
  late AppController c;
  setUp(() {
    e = _Engine();
    c = AppController(
        engineService: e,
        initialSettings: AppSettings.fromJson({}),
        initialProfiles: [profile, other])
      ..selectedProfile = profile
      ..selectedBucket = bucket
      ..buckets = [bucket]
      ..objects = [object('original.txt')];
  });
  tearDown(() => c.dispose());

  test('benchmark engine switch keeps only a verified target', () async {
    c.engines = await e.listEngines();
    c.activeTab = WorkspaceTab.benchmark;
    c.benchmarkDraft = c.benchmarkDraft.copyWith(bucketName: bucket.name);
    e.bucketRequest.complete([b, bucket]);
    await c.setEngine('go');
    expect(c.benchmarkDraft.bucketName, bucket.name);
    expect(c.buckets, [b, bucket]);
    expect(c.objects, isEmpty);
    expect(c.selectedBucket, isNull);
    expect(e.requests, isEmpty);
  });

  test('benchmark does not silently switch to another bucket', () async {
    c.engines = await e.listEngines();
    c.activeTab = WorkspaceTab.settings;
    c.benchmarkDraft = c.benchmarkDraft.copyWith(bucketName: bucket.name);
    await c.setEngine('go');
    expect(e.requestedProfiles, isEmpty);
    e.bucketRequest.complete([b]);
    await c.selectTab(WorkspaceTab.benchmark);
    expect(c.buckets, [b]);
    expect(c.benchmarkDraft.bucketName, isEmpty);
    await c.startBenchmark();
    expect(c.benchmarkRun, isNull);
    expect(c.bannerMessage, contains('Select a benchmark bucket'));
  });

  test('a stale row cannot select the same key in a different bucket',
      () async {
    e.firstPage = page('same.txt');
    await c.refreshObjects();
    final old = c.objects.single;
    final change = c.setSelectedBucket(b);
    e.requests.last.complete(page('same.txt'));
    await change;
    await c.setSelectedObject(old, loadArtifacts: false);
    c.toggleObjectSelection(old);
    expect(c.selectedObject, isNull);
    expect(c.objectSelection.isEmpty, isTrue);
    c.toggleObjectSelection(c.objects.single);
    expect(c.objectSelection.keys, {'same.txt'});
  });

  test('failed switch never publishes previous rows or cursor', () async {
    c.objectCursor = const ListCursor(value: 'old', hasMore: true);
    c.selectAllLoadedObjects();
    final open = c.setSelectedBucket(b);
    expect(c.visibleObjects, isEmpty);
    e.requests.first.completeError(failure);
    await open;
    expect(c.objectListingError, contains('fixture failed'));
    expect(c.visibleObjects, isEmpty);
    expect(c.objectSelection.isEmpty, isTrue);
    expect(c.objectCursor.hasMore, isFalse);
  });

  test('switch supersedes stalled profile enumeration', () async {
    final load = c.refreshBuckets();
    e.firstPage = page('new');
    await c.setSelectedProfileById('B').timeout(const Duration(seconds: 2));
    e.bucketRequest.complete([bucket]);
    await load;
    expect(e.requestedProfiles, ['test', 'B']);
    expect(c.selectedBucket, b);
    expect(c.benchmarkDraft.profileId, 'B');
    expect(c.deleteAllConfig.bucketName, b.name);
    expect(c.objects.single.key, 'new');
  });

  test('last pick wins even if old capabilities are delayed', () async {
    final held = e.delayed = Completer();
    final first = c.setSelectedProfileById('B');
    e.bucketRequest.complete([bucket]);
    e.firstPage = page('final');
    final last = c.setSelectedProfileById(profile.id);
    held.completeError(failure);
    await Future.wait([first, last]);
    expect(c.selectedProfile?.id, profile.id);
    expect(e.requestedProfiles, [profile.id]);
    expect(c.objects.single.key, 'final');
    expect(c.bannerSeverity, isNot(BannerSeverity.error));
  });

  test('editing endpoint under same ID invalidates in-flight rows', () async {
    final request = c.refreshObjects();
    c.updateProfile(
        profile.copyWith(endpointUrl: 'https://replacement.example'));
    e.requests.single.complete(page('old'));
    await request;
    expect(c.objects, isEmpty);
    expect(c.selectedBucket, isNull);
  });

  test('an unrelated connection error cannot fail a successful listing',
      () async {
    final load = c.refreshObjects();
    await c.testSelectedProfile();
    e.requests.single.complete(page('ready.txt'));
    await load;
    final task =
        c.browserTasks.firstWhere((t) => t.actionKey == 'refresh-objects');
    expect(task.status, 'completed');
    expect(c.bannerSeverity, BannerSeverity.error);
    expect(c.bannerMessage, contains('fixture failed'));
  });

  test('pause and resume failures are reported once per request', () async {
    for (var fn in [c.pauseTransfer, c.resumeTransfer]) {
      await fn('job');
      expect(c.bannerSeverity, BannerSeverity.error);
      expect(c.bannerMessage, contains('fixture failed'));
    }
    expect(c.eventLog.where((e) => e.level == 'ERROR'), hasLength(2));
  });

  test('repeated token keeps distinct rows and reports an incomplete listing',
      () async {
    e.firstPage = page('t', more: true);
    final load = c.refreshObjects(listAll: true);
    await settle();
    e.requests.last.complete(page('t', more: true));
    await load;
    expect(c.objects, hasLength(1));
    expect(c.objectListingError, isNotNull);
    expect(c.bannerMessage, contains('Partial'));
    expect(c.browserTasks.first.status, isNot('completed'));
  });

  for (final limit in [1000, 1234]) {
    test('a $limit-row window keeps the tail of a final provider page',
        () async {
      c.settings = c.settings.copyWith(
          performance:
              c.settings.performance.copyWith(listingWindowObjects: limit));
      e.firstPage = ObjectListResult(
          items: List.generate(limit + 11, (i) => object('item-$i')),
          cursor: const ListCursor(value: null, hasMore: false));
      await c.refreshObjects(listAll: true);
      expect(c.objects.length, limit);
      expect(c.listingBudgetReached, isTrue);
      expect(c.objectCursor.hasMore, isTrue);
      await c.listAllObjectsForCurrentBucket(nextWindow: true);
      expect(c.objects.map((o) => o.key),
          List.generate(11, (i) => 'item-${limit + i}'));
      expect(c.objectCursor.hasMore, isFalse);
      expect(e.requests, hasLength(1));
    });
  }

  test('an absent continuation token stops with a partial result', () async {
    e.firstPage = ObjectListResult(
        items: [object('first')],
        cursor: const ListCursor(value: null, hasMore: true));
    await c.refreshObjects(listAll: true);
    expect(c.objects.single.key, 'first');
    expect(c.objectCursor.hasMore, isFalse);
    expect(c.browserTasks.first.status, 'failed');
  });

  test('event history is newest first, bounded and stable between appends', () {
    final log = BoundedLog<int>(5000);
    for (var i = 0; i < 10000; i++) {
      log.add(i);
    }
    final snapshot = log.entries;
    expect(log.entries, same(snapshot));
    expect(snapshot.length, 5000);
    expect(snapshot.first, 9999);
    expect(snapshot.last, 5000);
    log.add(10000);
    expect(log.entries.first, 10000);
    expect(snapshot.first, 9999);
    expect(() => snapshot.clear(), throwsUnsupportedError);
  });

  test('pending regex excludes previous matches from bulk selection', () async {
    c.setObjectFilterMode(BrowserFilterMode.text);
    c.objects = [object('one'), object('two')];
    expect(c.visibleObjects.length, 2);
    c.setObjectFilterMode(BrowserFilterMode.regex);
    await c.applyObjectFilter('one');
    c.selectAllLoadedObjects();
    expect(c.objectSelection.isEmpty, isTrue);
    while (c.filteringObjects) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    c.selectAllLoadedObjects();
    expect(c.objectSelection.keys, {'one'});
    c.clearObjectSelection();
    await c.applyObjectFilter('[');
    c.selectAllLoadedObjects();
    expect(c.objectSelection.isEmpty, isTrue);
  });

  test('unchanged listing incurs zero scans on status updates', () {
    final rows = _Rows();
    c.objects = rows;
    browserContentSignature(c, compact: false);
    rows.reads = 0;
    for (var i = 0; i < 100; i++) {
      expect(c.clientKeyUnlockRequired, isFalse);
      browserContentSignature(c, compact: false);
    }
    expect(rows.reads, 0);
  });

  Future<List<String>> files(int count) async {
    final dir = await Directory.systemTemp.createTemp('odb-retry-');
    addTearDown(() => dir.delete(recursive: true));
    return [
      for (var i = 0; i < count; i++)
        (File('${dir.path}/$i')..writeAsStringSync('x')).path
    ];
  }

  AppController transfers(FileEngine engine) {
    final app = AppController(
        engineService: engine,
        initialSettings:
            AppSettings.fromJson({'relistObjectsAfterMutation': false}),
        initialProfiles: [profile])
      ..selectedProfile = profile
      ..selectedBucket = bucket;
    addTearDown(app.dispose);
    return app;
  }

  test('retry sends only the failed child exactly once', () async {
    final engine = FileEngine()..failIndex = 1;
    final app = transfers(engine);
    final paths = await files(3);
    await app.startSampleUpload(paths);
    final task = app.browserTasks.firstWhere(app.canRetryTask);
    await app.retryTask(task);
    expect(engine.requests.map((r) => r.path), [...paths, paths[1]]);
    expect(app.canRetryTask(task), isFalse);
  });

  test('retry is retired when the same profile changes endpoint', () async {
    final engine = FileEngine()..failIndex = 0;
    final app = transfers(engine);
    await app.startSampleUpload(await files(2));
    final task = app.browserTasks.firstWhere(app.canRetryTask);
    app.updateProfile(
        profile.copyWith(endpointUrl: 'https://replacement.example'));
    app.selectedBucket = bucket;
    await app.retryTask(task);
    expect(app.canRetryTask(task), isFalse);
    expect(engine.requests, hasLength(2));
  });

  test('unconfirmed write has no replay and stops the entire queue', () async {
    final engine = FileEngine()
      ..failIndex = 0
      ..throwFailure = true;
    final app = transfers(engine);
    await app.startSampleUpload(await files(3));
    final task =
        app.browserTasks.firstWhere((t) => t.id.startsWith('upload-batch-'));
    expect(task.status, 'unknown');
    expect(app.retryCount(task), 0);
    expect(app.retryCount(task, unstarted: true), 0);
    await app.retryTask(task);
    expect(engine.requests, hasLength(1));
  });

  for (final count in [1000, 10000]) {
    test('cancelling $count files keeps bounded history and notifications',
        () async {
      final engine = FileEngine()..hold = Completer();
      final app = transfers(engine);
      final paths = count == 1000
          ? await files(count)
          : List.filled(count, (await files(1)).single);
      var notifications = 0;
      app.addListener(() => notifications++);
      final upload = app.startSampleUpload(paths);
      await engine.started.future;
      notifications = 0;
      app.cancelForegroundTransfer('upload');
      engine.hold!.complete();
      await upload;
      expect(engine.requests, hasLength(1));
      if (count == 1000) {
        expect(app.eventLog.where((e) => e.responseStatus == 'not started'),
            hasLength(count - 1));
      } else {
        expect(app.eventLog, hasLength(AppController.eventLogLimit));
      }
      expect(notifications, lessThanOrEqualTo(10));
      final task =
          app.browserTasks.firstWhere((t) => t.id.startsWith('upload-batch-'));
      expect(app.retryCount(task), 0);
      expect(app.retryCount(task, unstarted: true), count - 1);
      app.clearFinishedTasks();
      expect(app.retryCount(task, unstarted: true), 0);
    });
  }
}
