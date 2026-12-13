import 'sparse_file_fixture.dart';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:s3_browser_crossplat/controllers/app_controller.dart';
import 'package:s3_browser_crossplat/models/domain_models.dart';
import 'package:s3_browser_crossplat/services/app_state_repository.dart';
import 'package:s3_browser_crossplat/services/engine_service.dart';
import 'package:s3_browser_crossplat/services/mock_engine_service.dart';
import 'package:s3_browser_crossplat/widgets/transfer_status/transfer_status_spec.dart';

class MemoryAppStateRepository implements AppStateRepository {
  StoredAppState? storedState;
  bool lastAllowCredentialStoreRecovery = false;

  @override
  Future<StoredAppState?> loadState() async => storedState;

  @override
  Future<void> saveState({
    required AppSettings settings,
    required List<EndpointProfile> profiles,
    required String? selectedProfileId,
    bool allowCredentialStoreRecovery = false,
  }) async {
    lastAllowCredentialStoreRecovery = allowCredentialStoreRecovery;
    storedState = StoredAppState(
      settings: settings,
      profiles: profiles,
      selectedProfileId: selectedProfileId,
    );
  }

  @override
  Future<File> exportProfiles({
    required List<EndpointProfile> profiles,
    required String path,
  }) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsString('[]');
    return file;
  }

  @override
  Future<List<EndpointProfile>> importProfiles(String path) async {
    return const [
      EndpointProfile(
        id: 'imported',
        name: 'Imported',
        endpointUrl: 'http://localhost:9001',
        region: 'eu-west-1',
        accessKey: 'import-key',
        secretKey: 'import-secret',
        pathStyle: true,
        verifyTls: false,
      ),
    ];
  }
}

class DeniedDeleteEngine extends MockEngineService {
  @override
  Future<BatchOperationResult> deleteObjects(
          {required String engineId,
          required EndpointProfile profile,
          required String bucketName,
          required List<String> keys}) async =>
      BatchOperationResult(
          successCount: 0,
          failureCount: keys.length,
          failures: keys
              .map((key) => BatchOperationFailure(
                  target: key,
                  code: 'AccessDenied',
                  message: 'Permission denied'))
              .toList());
}

class RecordingMockEngineService extends MockEngineService {
  DiagnosticsOptions? lastDiagnostics;
  int? lastUploadChunkMiB;
  final uploadCalls = <List<String>>[];

  @override
  void configureDiagnostics(DiagnosticsOptions options) {
    lastDiagnostics = options;
    super.configureDiagnostics(options);
  }

  @override
  Future<TransferJob> startUpload({
    required String engineId,
    required EndpointProfile profile,
    required String bucketName,
    required String prefix,
    required List<String> filePaths,
    required Map<String, String> objectKeyByPath,
    required int multipartThresholdMiB,
    required int multipartChunkMiB,
    Map<String, Object?>? clientEncryption,
    ObjectEncryption? encryption,
  }) {
    lastUploadChunkMiB = multipartChunkMiB;
    uploadCalls.add(List.of(filePaths));
    return super.startUpload(
      engineId: engineId,
      profile: profile,
      bucketName: bucketName,
      prefix: prefix,
      filePaths: filePaths,
      objectKeyByPath: objectKeyByPath,
      multipartThresholdMiB: multipartThresholdMiB,
      multipartChunkMiB: multipartChunkMiB,
    );
  }
}

class MobileEngineService extends MockEngineService {
  @override
  Future<List<EngineDescriptor>> listEngines() async => const [
        EngineDescriptor(
          id: 'go',
          label: 'Go (iOS)',
          language: 'go',
          version: '2.2.5',
          available: true,
          desktopSupported: false,
          mobileSupported: true,
        ),
        EngineDescriptor(
          id: 'rust',
          label: 'Rust (iOS)',
          language: 'rust',
          version: '2.2.5',
          available: true,
          desktopSupported: false,
          mobileSupported: true,
        ),
      ];
}

class MetadataOnlyImportRepository extends MemoryAppStateRepository {
  @override
  Future<List<EndpointProfile>> importProfiles(String path) async {
    return const [
      EndpointProfile(
        id: 'test',
        name: 'Updated metadata',
        endpointUrl: 'http://localhost:9000',
        region: 'us-east-1',
        accessKey: '',
        secretKey: '',
        pathStyle: true,
        verifyTls: false,
      ),
    ];
  }
}

class CredentialFailingAppStateRepository extends MemoryAppStateRepository {
  @override
  Future<void> saveState({
    required AppSettings settings,
    required List<EndpointProfile> profiles,
    required String? selectedProfileId,
    bool allowCredentialStoreRecovery = false,
  }) async {
    throw const CredentialStoreException(
      'iOS Keychain access failed (-34018). Launch the simulator app from Xcode.',
    );
  }
}

const _settings = AppSettings(
  darkMode: false,
  defaultEngineId: 'rust',
  downloadPath: '/tmp/downloads',
  tempPath: '/tmp',
  transferConcurrency: 8,
  multipartThresholdMiB: 32,
  multipartChunkMiB: 8,
  dynamicMultipartSizing: true,
  enableAnimations: true,
  enableDiagnostics: true,
  enableApiLogging: false,
  enableDebugLogging: false,
  safeRetries: 3,
  benchmarkChartSmoothing: true,
  retryBaseDelayMs: 250,
  retryMaxDelayMs: 4000,
  requestDelayMs: 0,
  connectTimeoutSeconds: 5,
  readTimeoutSeconds: 60,
  maxPoolConnections: 200,
  maxRequestsPerSecond: 0,
  enableCrashRecovery: true,
  defaultPresignMinutes: 60,
  benchmarkDataCacheMb: 0,
  benchmarkDebugMode: false,
  benchmarkLogPath: '/tmp/benchmark.log',
  browserInspectorLayout: BrowserInspectorLayout.bottom,
  browserInspectorSize: 360,
  relistObjectsAfterMutation: true,
  uiScalePercent: 70,
  logTextScalePercent: 80,
);

const _profile = EndpointProfile(
  id: 'test',
  name: 'Test',
  endpointUrl: 'http://localhost:9000',
  region: 'us-east-1',
  accessKey: 'key',
  secretKey: 'secret',
  pathStyle: true,
  verifyTls: false,
);

const _secondProfile = EndpointProfile(
  id: 'second',
  name: 'Second endpoint',
  endpointUrl: 'http://localhost:9001',
  region: 'us-east-1',
  accessKey: 'second-key',
  secretKey: 'second-secret',
  pathStyle: true,
  verifyTls: false,
);

void main() {
  test('benchmark settings survive restart without changing the draft',
      () async {
    final controller = AppController(
        engineService: MockEngineService(),
        initialSettings: _settings,
        initialProfiles: const [_profile]);
    addTearDown(controller.dispose);
    final initial = controller.benchmarkDraft;
    expect(initial.maxAttempts, 3);
    expect(initial.maxPoolConnections, 200);
    expect(initial.concurrentThreads, 8);
    expect(initial.objectSizes, [65536, 1048576, 8388608]);
    expect(initial.testMode, 'duration');
    expect(initial.durationSeconds, 60);
    expect(initial.workloadType, 'mixed');
    final saved = _settings.copyWith(
        safeRetries: 7,
        maxPoolConnections: 145,
        benchmarkDataCacheMb: 128,
        transferConcurrency: 18,
        tempPath: '/scratch');
    await controller.updateSettings(saved);
    final restarted = AppController(
        engineService: MockEngineService(),
        initialSettings: saved,
        initialProfiles: const [_profile]);
    addTearDown(restarted.dispose);
    final a = controller.benchmarkDraft;
    final b = restarted.benchmarkDraft;
    expect(b.maxAttempts, a.maxAttempts);
    expect(b.maxPoolConnections, a.maxPoolConnections);
    expect(b.concurrentThreads, a.concurrentThreads);
    expect(b.dataCacheMb, a.dataCacheMb);
    expect(b.csvOutputPath, a.csvOutputPath);
    expect(b.jsonOutputPath, a.jsonOutputPath);
  });

  test('unrelated settings preserve all benchmark draft overrides', () async {
    final controller = AppController(
        engineService: MockEngineService(),
        initialSettings: _settings,
        initialProfiles: const [_profile]);
    addTearDown(controller.dispose);
    final draft = controller.benchmarkDraft.copyWith(
        concurrentThreads: 17,
        connectTimeoutSeconds: 41,
        readTimeoutSeconds: 83,
        maxAttempts: 11,
        maxPoolConnections: 987,
        dataCacheMb: 345,
        csvOutputPath: '/custom/results.csv',
        jsonOutputPath: '/custom/results.json',
        debugMode: !controller.settings.benchmarkDebugMode,
        logFilePath: '/custom/benchmark.log');
    controller.benchmarkDraft = draft;
    await controller.updateSettings(controller.settings.copyWith(
        darkMode: !controller.settings.darkMode,
        browserInspectorVisible: !controller.settings.browserInspectorVisible));
    final actual = controller.benchmarkDraft;
    expect(actual.concurrentThreads, draft.concurrentThreads);
    expect(actual.connectTimeoutSeconds, draft.connectTimeoutSeconds);
    expect(actual.readTimeoutSeconds, draft.readTimeoutSeconds);
    expect(actual.maxAttempts, draft.maxAttempts);
    expect(actual.maxPoolConnections, draft.maxPoolConnections);
    expect(actual.dataCacheMb, draft.dataCacheMb);
    expect(actual.csvOutputPath, draft.csvOutputPath);
    expect(actual.jsonOutputPath, draft.jsonOutputPath);
    expect(actual.debugMode, draft.debugMode);
    expect(actual.logFilePath, draft.logFilePath);

    // A changed default updates only the matching field.
    await controller.updateSettings(controller.settings.copyWith(
        transferConcurrency: controller.settings.transferConcurrency + 1));
    expect(controller.benchmarkDraft.concurrentThreads,
        controller.settings.transferConcurrency);
    expect(controller.benchmarkDraft.connectTimeoutSeconds,
        draft.connectTimeoutSeconds);
    expect(
        controller.benchmarkDraft.maxPoolConnections, draft.maxPoolConnections);
    expect(controller.benchmarkDraft.csvOutputPath, draft.csvOutputPath);
    expect(controller.benchmarkDraft.debugMode, draft.debugMode);
  });

  test('changed benchmark defaults update the corresponding draft fields',
      () async {
    final controller = AppController(
        engineService: MockEngineService(),
        initialSettings: _settings,
        initialProfiles: const [_profile]);
    addTearDown(controller.dispose);
    final settings = controller.settings;
    final changed = settings.copyWith(
        connectTimeoutSeconds: settings.connectTimeoutSeconds + 1,
        readTimeoutSeconds: settings.readTimeoutSeconds + 1,
        safeRetries: settings.safeRetries + 1,
        maxPoolConnections: settings.maxPoolConnections + 1,
        benchmarkDataCacheMb: settings.benchmarkDataCacheMb + 1,
        tempPath: '/changed',
        benchmarkDebugMode: !settings.benchmarkDebugMode,
        benchmarkLogPath: '/changed/benchmark.log');
    await controller.updateSettings(changed);
    final draft = controller.benchmarkDraft;
    expect(draft.connectTimeoutSeconds, changed.connectTimeoutSeconds);
    expect(draft.readTimeoutSeconds, changed.readTimeoutSeconds);
    expect(draft.maxAttempts, changed.safeRetries);
    expect(draft.maxPoolConnections, changed.maxPoolConnections);
    expect(draft.dataCacheMb, changed.benchmarkDataCacheMb);
    expect(draft.csvOutputPath,
        '/changed${Platform.pathSeparator}benchmark-results.csv');
    expect(draft.jsonOutputPath,
        '/changed${Platform.pathSeparator}benchmark-results.json');
    expect(draft.debugMode, changed.benchmarkDebugMode);
    expect(draft.logFilePath, changed.benchmarkLogPath);
  });

  test('multi-file controller upload exposes one job and nested file events',
      () async {
    final dir = await Directory.systemTemp.createTemp('batch-controller-');
    addTearDown(() => dir.delete(recursive: true));
    final paths = [
      for (final name in ['a.txt', 'b.txt']) '${dir.path}/$name'
    ];
    for (final path in paths) {
      await File(path).writeAsString('fixture');
    }
    final engine = RecordingMockEngineService();
    final controller = AppController(
        engineService: engine,
        initialSettings: _settings.copyWith(relistObjectsAfterMutation: false),
        initialProfiles: const [_profile]);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.startSampleUpload(paths);
    expect(engine.uploadCalls, [
      [paths[0]],
      [paths[1]]
    ]);
    final jobs = controller.transferJobs
        .where((j) => j.id.startsWith('upload-batch-'))
        .toList();
    expect(jobs, hasLength(1));
    expect(controller.transferJobs.where((j) => j.direction == 'upload'),
        hasLength(1));
    expect(jobs.single.status, 'completed');
    expect(jobs.single.itemsCompleted, 2);
    final files = controller.eventLog
        .where((e) => e.parentRequestId == jobs.single.id)
        .toList();
    expect(files.map((e) => e.requestId).toSet(), hasLength(2));
    expect(files.where((e) => e.responseStatus == 'completed'), hasLength(2));
    expect(controller.bannerTaskId, jobs.single.id);
  });
  test('denied delete keeps the row and selected key visible', () async {
    final controller = AppController(
        engineService: DeniedDeleteEngine(),
        initialSettings: _settings,
        initialProfiles: const [_profile]);
    addTearDown(controller.dispose);
    await controller.initialize();
    final object = controller.objects.firstWhere((o) => !o.isFolder);
    await controller.setSelectedObject(object);
    controller.toggleObjectSelection(object);
    await controller.deleteSelectedObject();
    expect(controller.objects.any((o) => o.key == object.key), true);
    expect(controller.objectSelection.keys, contains(object.key));
    expect(controller.bannerMessage, contains('Permission denied'));
  });
  test('controller selects the first available mobile engine when needed',
      () async {
    final controller = AppController(
      engineService: MobileEngineService(),
      initialSettings: _settings.copyWith(defaultEngineId: 'python'),
      initialProfiles: const [],
    );

    await controller.initialize();

    expect(controller.activeEngineId, 'go');
    expect(controller.benchmarkDraft.engineId, 'go');
  });

  test('controller uses dynamic upload sizing or the manual override',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('multipart-sizing');
    addTearDown(() => tempDir.delete(recursive: true));
    final uploadFile = File('${tempDir.path}/ten-gib.bin');
    await createSparseFixture(uploadFile, 10 * 1024 * 1024 * 1024);
    final engine = RecordingMockEngineService();
    final controller = AppController(
      engineService: engine,
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );
    await controller.initialize();

    await controller.startSampleUpload([uploadFile.path]);
    expect(engine.lastUploadChunkMiB, 128);

    await controller.updateSettings(
      controller.settings.copyWith(
        dynamicMultipartSizing: false,
        multipartChunkMiB: 64,
      ),
    );
    await controller.startSampleUpload([uploadFile.path]);
    expect(engine.lastUploadChunkMiB, 64);
  });

  test('metadata-only profile imports preserve existing credentials', () async {
    final repository = MetadataOnlyImportRepository();
    final controller = AppController(
      engineService: MockEngineService(),
      appStateRepository: repository,
      initialSettings: _settings,
      initialProfiles: const [_profile],
      initialSelectedProfileId: _profile.id,
    );

    await controller.importProfilesFromPath('/tmp/profiles.json');

    expect(controller.profiles.single.name, 'Updated metadata');
    expect(controller.profiles.single.accessKey, _profile.accessKey);
    expect(controller.profiles.single.secretKey, _profile.secretKey);
    expect(
        repository.storedState?.profiles.single.accessKey, _profile.accessKey);
    expect(
        repository.storedState?.profiles.single.secretKey, _profile.secretKey);
    expect(repository.lastAllowCredentialStoreRecovery, isFalse);
  });

  test('credential-bearing profile imports recover secure persistence',
      () async {
    final repository = MemoryAppStateRepository();
    final controller = AppController(
      engineService: MockEngineService(),
      appStateRepository: repository,
      initialSettings: _settings,
      initialProfiles: const [],
      initialCredentialStoreError: 'Credential recovery required.',
    );

    await controller.importProfilesFromPath('/tmp/credential-bundle.json');

    expect(repository.lastAllowCredentialStoreRecovery, isTrue);
    expect(repository.storedState?.profiles.single.accessKey, 'import-key');
    expect(repository.storedState?.profiles.single.secretKey, 'import-secret');
    expect(
      controller.bannerMessage,
      contains('securely stored credentials for 1 profile'),
    );
  });

  test('profile save surfaces the actionable Keychain failure', () async {
    final controller = AppController(
      engineService: MockEngineService(),
      appStateRepository: CredentialFailingAppStateRepository(),
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );

    await controller.saveProfile(_profile);

    expect(controller.bannerMessage, contains('iOS Keychain access failed'));
    expect(controller.bannerMessage, contains('Launch the simulator app'));
  });

  test('configured default endpoint wins over the previous runtime selection',
      () async {
    final repository = MemoryAppStateRepository();
    final controller = AppController(
      engineService: MockEngineService(),
      appStateRepository: repository,
      initialSettings: _settings.copyWith(defaultProfileId: _secondProfile.id),
      initialProfiles: const [_profile, _secondProfile],
      initialSelectedProfileId: _profile.id,
    );

    await controller.initialize();
    expect(controller.selectedProfile?.id, _secondProfile.id);

    await controller.setDefaultProfile(_profile.id);
    expect(controller.settings.defaultProfileId, _profile.id);
    expect(controller.selectedProfile?.id, _secondProfile.id);
    expect(repository.storedState?.settings.defaultProfileId, _profile.id);
  });

  test(
      'controller initializes with parity-shaped mock data and exports benchmark results',
      () async {
    final controller = AppController(
      engineService: MockEngineService(),
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );

    await controller.initialize();

    expect(controller.engines, isNotEmpty);
    expect(controller.buckets, isNotEmpty);
    expect(controller.objects.length, 1000);
    expect(controller.objectCursor.hasMore, isTrue);
    expect(controller.adminState, isNotNull);
    expect(controller.eventLog, isNotEmpty);

    await controller.startBenchmark();
    expect(controller.benchmarkRun, isNotNull);

    await controller.exportBenchmarkResults('json');
    expect(controller.bannerMessage, contains('benchmark-results.json'));
  });

  test('controller lists all object pages only when requested', () async {
    final controller = AppController(
      engineService: MockEngineService(),
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );

    await controller.initialize();

    expect(controller.objects.length, 1000);
    expect(controller.objectCursor.hasMore, isTrue);
    expect(controller.listAllKeys, isFalse);

    await controller.listAllObjectsForCurrentBucket();

    expect(controller.objects.length, 2354);
    expect(controller.objectCursor.hasMore, isFalse);
    expect(controller.listAllKeys, isTrue);

    await controller.setSelectedBucket(controller.buckets.last);

    expect(controller.objects.length, 1000);
    expect(controller.objectCursor.hasMore, isTrue);
    expect(controller.listAllKeys, isFalse);
  });

  test(
      'controller persists settings and profiles and restores bucket-wide versions without selected object',
      () async {
    final repository = MemoryAppStateRepository();
    final controller = AppController(
      engineService: MockEngineService(),
      initialSettings: _settings,
      initialProfiles: const [_profile],
      appStateRepository: repository,
    );

    await controller.initialize();
    await controller.updateSettings(
      controller.settings.copyWith(defaultPresignMinutes: 15),
    );
    await controller.saveProfile(_profile.copyWith(name: 'Updated profile'));

    expect(repository.storedState, isNotNull);
    expect(repository.storedState!.settings.defaultPresignMinutes, 15);
    expect(repository.storedState!.profiles.first.name, 'Updated profile');
    expect(repository.lastAllowCredentialStoreRecovery, isTrue);
    expect(controller.selectedObject, isNull);
    expect(controller.visibleVersions, isNotEmpty);

    final restored = AppController(
      engineService: MockEngineService(),
      initialSettings: repository.storedState!.settings,
      initialProfiles: repository.storedState!.profiles,
      initialSelectedProfileId: repository.storedState!.selectedProfileId,
      appStateRepository: repository,
    );
    await restored.initialize();

    expect(restored.settings.defaultPresignMinutes, 15);
    expect(restored.profiles.first.name, 'Updated profile');
    expect(restored.visibleVersions, isNotEmpty);
  });

  test(
      'controller applies object and version filter modes and scopes bucket events',
      () async {
    final controller = AppController(
      engineService: MockEngineService(),
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );
    await controller.initialize();

    controller.setObjectFilterMode(BrowserFilterMode.text);
    await controller.applyObjectFilter('report');
    expect(controller.visibleObjects.length, 1);
    expect(controller.visibleObjects.first.key, contains('report'));

    controller.updateVersionBrowserOptions(
      controller.versionBrowserOptions.copyWith(
        filterMode: BrowserFilterMode.text,
        filterValue: 'docs/',
      ),
    );
    expect(
      controller.visibleVersions.every((item) => item.key.contains('docs/')),
      isTrue,
    );

    final firstBucket = controller.selectedBucket!;
    await controller.setSelectedBucket(controller.buckets.last);
    expect(
      controller.bucketScopedEvents.every(
        (entry) => entry.bucketName == controller.selectedBucket!.name,
      ),
      isTrue,
    );
    expect(
      controller.bucketScopedEvents.any(
        (entry) => entry.bucketName == firstBucket.name,
      ),
      isFalse,
    );
  });

  test(
      'controller normalizes endpoint profiles for scheme, TLS, port, and AWS endpoints',
      () async {
    final controller = AppController(
      engineService: MockEngineService(),
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );

    await controller.saveProfile(
      const EndpointProfile(
        id: 'minio',
        name: 'MinIO',
        endpointUrl: '192.168.9.240:10444',
        region: 'us-east-1',
        accessKey: 'key',
        secretKey: 'secret',
        pathStyle: true,
        verifyTls: false,
      ),
    );
    await controller.saveProfile(
      const EndpointProfile(
        id: 'aws',
        name: 'AWS',
        endpointUrl: '',
        region: 'eu-west-1',
        accessKey: 'aws-key',
        secretKey: 'aws-secret',
        pathStyle: true,
        verifyTls: false,
        endpointType: EndpointProfileType.awsS3,
      ),
    );

    final minio =
        controller.profiles.firstWhere((profile) => profile.id == 'minio');
    final aws =
        controller.profiles.firstWhere((profile) => profile.id == 'aws');

    expect(minio.endpointUrl, 'http://192.168.9.240:10444');
    expect(minio.verifyTls, isFalse);
    expect(aws.endpointUrl, 'https://s3.eu-west-1.amazonaws.com');
    expect(aws.verifyTls, isTrue);
    expect(aws.pathStyle, isFalse);
  });

  test('controller syncs settings-driven diagnostics and benchmark debug mode',
      () async {
    final engineService = RecordingMockEngineService();
    final controller = AppController(
      engineService: engineService,
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );

    expect(engineService.lastDiagnostics, isNotNull);
    expect(engineService.lastDiagnostics!.enableApiLogging, isFalse);
    expect(engineService.lastDiagnostics!.enableDebugLogging, isFalse);

    await controller.initialize();
    await controller.updateSettings(
      controller.settings.copyWith(
        enableApiLogging: true,
        enableDebugLogging: true,
        benchmarkDebugMode: true,
      ),
    );

    expect(engineService.lastDiagnostics!.enableApiLogging, isTrue);
    expect(engineService.lastDiagnostics!.enableDebugLogging, isTrue);
    expect(controller.benchmarkDraft.debugMode, isTrue);

    await controller.startBenchmark();

    expect(controller.benchmarkRun, isNotNull);
    expect(controller.benchmarkRun!.config.debugMode, isTrue);
  });

  test('controller receives streamed transfer updates before upload completion',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('upload-test');
    addTearDown(() => tempDir.delete(recursive: true));
    final uploadFile = File('${tempDir.path}/large-file.bin');
    await uploadFile.writeAsBytes(List<int>.filled(64, 0));
    final controller = AppController(
      engineService: MockEngineService(),
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );
    await controller.initialize();

    final uploadFuture = controller.startSampleUpload([uploadFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 25));

    final runningTransfer = controller.browserTasks.firstWhere(
      (task) => task.kind == BrowserTaskKind.transfer,
    );
    expect(runningTransfer.status, anyOf('queued', 'running'));
    expect(runningTransfer.strategyLabel, isNotNull);
    expect(runningTransfer.outputLines, isNotEmpty);
    expect(controller.bannerTaskId, runningTransfer.id);
    // The banner indicator carries the percent; the message no longer does.
    expect(controller.bannerMessage, isNot(contains('%')));
    expect(controller.bannerTransferStatus?.direction,
        TransferStatusDirection.upload);
    expect(controller.bannerTransferStatus?.itemCount, 1);
    expect(controller.bannerTransferStatus?.phase,
        anyOf(TransferStatusPhase.preparing, TransferStatusPhase.transferring));

    await uploadFuture;

    final completedTransfer = controller.browserTasks.firstWhere(
      (task) => task.kind == BrowserTaskKind.transfer,
    );
    expect(completedTransfer.status, 'completed');
    expect(completedTransfer.progress, 1);
    expect(controller.bannerTaskId, completedTransfer.id);
    expect(controller.bannerMessage, 'Upload complete');
    expect(
        controller.bannerTransferStatus?.phase, TransferStatusPhase.completed);
  });

  test('controller cancels running listing action tasks', () async {
    final controller = AppController(
      engineService: MockEngineService(),
      initialSettings: _settings,
      initialProfiles: const [_profile],
    );
    controller.browserTasks = [
      BrowserTaskRecord(
        id: 'refresh-buckets-1',
        kind: BrowserTaskKind.action,
        label: 'Listing buckets for Test...',
        status: 'running',
        startedAt: DateTime(2026, 4, 27, 10),
        progress: 0,
        actionKey: 'refresh-buckets',
        canCancel: true,
      ),
    ];

    await controller.cancelTask(controller.browserTasks.single);

    expect(controller.browserTasks.single.status, 'cancelling');
    expect(controller.browserTasks.single.canCancel, isFalse);
    expect(
      controller.browserTasks.single.outputLines.last,
      contains('Cancellation requested'),
    );
  });
}
