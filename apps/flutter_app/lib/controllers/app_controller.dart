import '../services/crypto/age_primitives.dart' show ageWipe;
import 'ordered_records.dart';
import '../services/bucket_copy_journal.dart';
import 'transfer_presentation.dart';
import '../widgets/banner_activity/banner_activity_spec.dart';
import '../widgets/transfer_status/transfer_status_spec.dart';
import 'action_scope.dart';
import 'persistence_state.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../services/client_encryption.dart';
import '../services/crypto/age.dart';
import '../services/crypto/vault_names.dart';
import '../services/vault_name_codec.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/domain_models.dart';
import '../services/app_state_repository.dart';
import '../services/app_platform.dart';
import '../conformance/conformance_controller.dart';
import '../conformance/sidecar_s3_op_executor.dart';
import '../services/engine_service.dart';
import '../services/object_encryption.dart';
import '../services/encryption_key_store.dart';
import '../services/key_file_sync.dart';
import '../services/key_file_sync_transport.dart';

import '../services/multipart_sizing.dart';
import '../services/source_preview.dart';
import '../services/listing_cancellation.dart';
import 'listing_state.dart';
import 'bounded_log.dart';
import 'transfer_retries.dart';
import 'object_selection.dart';
import 'object_query.dart';
import 'upload_batch.dart';
import 'download_batch.dart';
import '../services/diagnostic_safety.dart';

part 'encryption_controller.dart';
part 'client_encryption_controller.dart';

const List<String> kAwsRegions = <String>[
  'us-east-1',
  'us-east-2',
  'us-west-1',
  'us-west-2',
  'ca-central-1',
  'sa-east-1',
  'eu-west-1',
  'eu-west-2',
  'eu-west-3',
  'eu-central-1',
  'eu-central-2',
  'eu-north-1',
  'eu-south-1',
  'eu-south-2',
  'me-south-1',
  'me-central-1',
  'af-south-1',
  'ap-south-1',
  'ap-south-2',
  'ap-southeast-1',
  'ap-southeast-2',
  'ap-southeast-3',
  'ap-southeast-4',
  'ap-northeast-1',
  'ap-northeast-2',
  'ap-northeast-3',
];

String normalizeEndpointUrl(
  String rawValue, {
  required bool preferHttps,
}) {
  final trimmed = rawValue.trim();
  if (trimmed.isEmpty) {
    return '';
  }

  final hasScheme =
      trimmed.startsWith('http://') || trimmed.startsWith('https://');
  final candidate =
      hasScheme ? trimmed : '${preferHttps ? 'https' : 'http'}://$trimmed';
  final uri = Uri.tryParse(candidate);
  if (uri == null) {
    return candidate;
  }

  final normalized = uri.toString();
  if ((uri.path.isEmpty || uri.path == '/') &&
      normalized.endsWith('/') &&
      uri.query.isEmpty &&
      uri.fragment.isEmpty) {
    return normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

bool endpointUsesHttps(
  String rawValue, {
  required bool fallback,
}) {
  final trimmed = rawValue.trim();
  if (trimmed.startsWith('https://')) {
    return true;
  }
  if (trimmed.startsWith('http://')) {
    return false;
  }
  return fallback;
}

String awsEndpointForRegion(String region) {
  final normalizedRegion = region.trim().isEmpty ? 'us-east-1' : region.trim();
  if (normalizedRegion == 'us-east-1') {
    return 'https://s3.amazonaws.com';
  }
  return 'https://s3.$normalizedRegion.amazonaws.com${normalizedRegion.startsWith('cn-') ? '.cn' : ''}';
}

String azureEndpointForAccount(String accountName) {
  final trimmed = accountName.trim();
  if (trimmed.isEmpty) {
    return '';
  }
  return 'https://$trimmed.blob.core.windows.net';
}

EndpointProfile normalizeEndpointProfile(EndpointProfile profile) {
  if (profile.endpointType.isGoogleCloudStorage) {
    final endpoint = profile.endpointUrl.trim();
    profile = EndpointProfile.fromJson({
      ...profile.toJson(),
      'sessionToken': null,
      'signerOverride': null,
    });
    return profile.copyWith(
      endpointUrl: endpoint.isEmpty
          ? ''
          : normalizeEndpointUrl(endpoint, preferHttps: true),
      region: profile.region.trim(),
      pathStyle: false,
      verifyTls: endpoint.isEmpty || endpointUsesHttps(endpoint, fallback: true)
          ? profile.verifyTls
          : false,
      signerOverride: null,
      sessionToken: null,
      connection: ConnectionOptions(
        knownBucket: profile.connection.knownBucket,
        caBundlePath: profile.connection.caBundlePath,
      ),
      uploadEncryption: null,
    );
  }
  if (profile.endpointType == EndpointProfileType.azureBlob) {
    // accessKey carries the storage account name; an empty endpoint URL means
    // the engine derives https://<account>.blob.core.windows.net. A custom
    // endpoint (Azurite, sovereign clouds) is normalized like any other URL.
    final parsed = Uri.tryParse(profile.endpointUrl.trim());
    if (parsed != null && parsed.queryParameters.containsKey('sig')) {
      profile = profile.copyWith(
          endpointUrl: parsed
              .replace(query: '', fragment: '')
              .toString()
              .split('?')
              .first,
          sessionToken: parsed.query,
          connection: profile.connection.update('authMode', 'azureSas'));
    }
    final customEndpoint = profile.endpointUrl.trim();
    final usesHttps = customEndpoint.isEmpty ||
        endpointUsesHttps(customEndpoint, fallback: true);
    return profile.copyWith(
      endpointUrl: customEndpoint.isEmpty
          ? ''
          : normalizeEndpointUrl(customEndpoint, preferHttps: true),
      region: profile.region.trim(),
      pathStyle: false,
      verifyTls: usesHttps ? profile.verifyTls : false,
    );
  }
  final normalizedRegion = profile.endpointType == EndpointProfileType.awsS3
      ? (profile.region.trim().isEmpty ? 'us-east-1' : profile.region.trim())
      : profile.region.trim();
  final usesHttps = profile.endpointType == EndpointProfileType.awsS3
      ? true
      : endpointUsesHttps(
          profile.endpointUrl,
          fallback: profile.verifyTls,
        );
  // Preserve region-derived endpoints for existing profiles. Template editors
  // explicitly opt in to retaining an editable AWS URL.
  final normalizedEndpoint = profile.endpointType ==
              EndpointProfileType.awsS3 &&
          (!profile.useCustomAwsEndpoint || profile.endpointUrl.trim().isEmpty)
      ? awsEndpointForRegion(normalizedRegion)
      : normalizeEndpointUrl(
          profile.endpointUrl,
          preferHttps: usesHttps,
        );

  return profile.copyWith(
    endpointUrl: normalizedEndpoint,
    region: normalizedRegion,
    endpointType: profile.endpointType,
    pathStyle: profile.endpointType == EndpointProfileType.awsS3
        ? false
        : profile.pathStyle,
    verifyTls: profile.endpointType == EndpointProfileType.awsS3
        ? true
        : (usesHttps ? profile.verifyTls : false),
  );
}

class _PendingObjectRelist {
  const _PendingObjectRelist({
    required this.profileId,
    required this.bucketName,
    required this.prefix,
    required this.listAll,
  });

  final String profileId;
  final String bucketName;
  final String prefix;
  final bool listAll;
}

class _TextPreviewResult {
  const _TextPreviewResult({
    required this.text,
    required this.truncated,
    required this.loadedBytes,
  });

  final String text;
  final bool truncated;
  final int loadedBytes;
}

/// Destination captured before upload pickers, traversal or file sizing begin.
@immutable
class UploadTarget {
  const UploadTarget({
    required this.engineId,
    required this.profile,
    required this.bucketName,
    required this.prefix,
    required this.listAll,
  });

  final String engineId;
  final EndpointProfile profile;
  final String bucketName;
  final String prefix;
  final bool listAll;
}

class AppController extends ChangeNotifier {
  AppController({
    required EngineService engineService,
    required AppSettings initialSettings,
    required List<EndpointProfile> initialProfiles,
    String? initialSelectedProfileId,
    String? initialCredentialStoreError,
    AppStateRepository? appStateRepository,
    EncryptionKeyStore? encryptionKeyStore,
    KeyFileSyncTransport Function(EndpointProfile)? keyFileSyncTransportFactory,
    PreviewRangeFetcher? previewRangeFetcher,
    Future<BucketCopyJournal> Function()? bucketCopyJournalProvider,
  })  : _bucketCopyJournalProvider =
            bucketCopyJournalProvider ?? BucketCopyJournal.open,
        _engineService = engineService,
        _initialSelectedProfileId = initialSelectedProfileId,
        _credentialStoreError = initialCredentialStoreError,
        _appStateRepository = appStateRepository,
        settings = initialSettings,
        profiles = initialProfiles.map(normalizeEndpointProfile).toList() {
    _encryptionKeyStore = encryptionKeyStore;
    encryptionKeyStore?.addListener(_nameKeysChanged);
    _keyFileSyncTransportFactory =
        keyFileSyncTransportFactory ?? S3KeyFileSyncTransport.new;
    _previewRangeFetcher = previewRangeFetcher;
    _nameKeysChanged();
    if (engineService is EngineEncryptionResolver) {
      (engineService as EngineEncryptionResolver).customerKeyResolver =
          (id) async => (await ensureEncryptionKeyStore()).customerKey(id);
    }
    _persistedProfiles
        .addEntries(profiles.map((profile) => MapEntry(profile.id, profile)));
    final bootstrapProfileId = profiles.isEmpty ? '' : profiles.first.id;
    testDataConfig = TestDataToolConfig(
      bucketName: '',
      endpointUrl: profiles.isEmpty ? '' : profiles.first.endpointUrl,
      accessKey: '',
      secretKey: '',
      objectSizeBytes: 1024 * 1024,
      versions: 3,
      objectCount: 100,
      prefix: 'seed/',
      threads: 8,
      checksumAlgorithm: 'crc32c',
    );
    deleteAllConfig = DeleteAllToolConfig(
      bucketName: '',
      endpointUrl: profiles.isEmpty ? '' : profiles.first.endpointUrl,
      accessKey: '',
      secretKey: '',
      checksumAlgorithm: 'crc32c',
      batchSize: 1000,
      maxWorkers: 32,
      maxRetries: 5,
      retryMode: 'adaptive',
      maxRequestsPerSecond: 0,
      maxConnections: 200,
      pipelineSize: 16,
      listMaxKeys: 1000,
      deletionDelayMs: 0,
      immediateDeletion: true,
    );
    benchmarkDraft = BenchmarkConfig(
      profileId: bootstrapProfileId,
      engineId: initialSettings.defaultEngineId,
      bucketName: '',
      prefix: '',
      workloadType: 'mixed',
      deleteMode: 'multi-object-post',
      objectSizes: const [65536, 1048576, 8388608],
      concurrentThreads: initialSettings.transferConcurrency.clamp(
          1, BenchmarkConfig.workerLimit(initialSettings.defaultEngineId)),
      testMode: 'duration',
      operationCount: 50000,
      durationSeconds: 60,
      validateChecksum: false,
      checksumAlgorithm: 'crc32c',
      randomData: true,
      inMemoryData: true,
      objectCount: 4096,
      connectTimeoutSeconds: initialSettings.connectTimeoutSeconds,
      readTimeoutSeconds: initialSettings.readTimeoutSeconds,
      maxAttempts: initialSettings.safeRetries,
      maxPoolConnections: initialSettings.maxPoolConnections,
      dataCacheMb: initialSettings.benchmarkDataCacheMb
          .clamp(0, BenchmarkConfig.maxCacheMiB),
      csvOutputPath:
          '${initialSettings.tempPath}${Platform.pathSeparator}benchmark-results.csv',
      jsonOutputPath:
          '${initialSettings.tempPath}${Platform.pathSeparator}benchmark-results.json',
      logFilePath: initialSettings.benchmarkLogPath,
      debugMode: initialSettings.benchmarkDebugMode,
      reducedLogging: true,
    );
    if (engineService is TransferJobSinkRegistrant) {
      (engineService as TransferJobSinkRegistrant)
          .setTransferSink(_handleTransferJobUpdate);
    }
    bannerMessage = _credentialStoreError;
    bannerSeverity = BannerSeverity.error;
    _syncDiagnosticsOptions();
  }

  PreviewRangeFetcher? _previewRangeFetcher;
  final Map<String, ({int storedSize, String? etag, int plaintextSize})>
      _clientPlaintextSizes = {};
  final Set<ObjectPreview> _retainedClientPreviews = {};
  late final KeyFileSyncTransport Function(EndpointProfile)
      _keyFileSyncTransportFactory;
  KeyFileSync? _keyFileSync;
  EncryptionKeyStore? _encryptionKeyStore;
  Future<EncryptionKeyStore>? _encryptionKeyStoreFuture;
  bool _unlockingEncryptionKeyFile = false;
  bool encryptionKeyFileExists = false;
  final Map<String, VaultNameKeys> _vaultNameKeys = {};
  final Map<String, String> _activeDownloadNames = {};
  int _nameKeyGeneration = 0;
  Object? _unlockEvidenceInput;
  bool _hasLockedNames = false;
  Future<void>? _nameKeysLoading;
  List<ObjectEntry>? _nameQueryObjects;
  List<String>? _nameQueryKeys;
  int _nameQueryGeneration = -1;
  Object? _nameQueryContext;
  final Map<String, ObjectEncryptionInfo> _objectEncryption = {};
  final Set<String> _customerKeyRequiredObjects = {};

  void _notifyEncryptionChanged() {
    if (!_disposed) notifyListeners();
  }

  final EngineService _engineService;
  final String? _initialSelectedProfileId;
  final AppStateRepository? _appStateRepository;
  String? _credentialStoreError;
  bool _lastProfileSaveSucceeded = true;
  final persistenceState = PersistenceState();
  final Map<String, EndpointProfile> _persistedProfiles = {};
  final Map<String, ActionScope> _actionScopes = {};
  final Map<String, String> _jobEngineOwners = {};
  final Map<String, String> _foregroundTransferIds = {};
  String profilePersistenceStatusFor(String id) =>
      _credentialStoreError != null ||
              persistenceState.profileSaved(id) == false
          ? 'Session only'
          : 'Saved';
  Future<void> retrySaveSettings() async {
    await _persistState();
    notifyListeners();
  }

  String get profilePersistenceStatus =>
      _credentialStoreError == null && _lastProfileSaveSucceeded
          ? 'Saved'
          : 'Session only';
  int _taskSequence = 0;
  Object? _bannerOwner;
  bool get _mayUpdateBanner {
    final scope = ActionScope.current;
    return scope == null || (!scope.superseded && scope.owner == _bannerOwner);
  }

  final Map<String, String> _busyTaskIds = <String, String>{};
  bool _benchmarkPollInFlight = false;
  bool _benchmarkLifecycleActionInFlight = false;
  bool _initializeStarted = false;
  bool _engineLogSinkAttached = false;
  // Monotonic token controlling listing-loop cancellation. Each listing loop
  // captures the current value at start; a mismatch means the loop was
  // superseded or cancelled and must stop. Using a generation (rather than a
  // shared bool) ensures a cancellation of run A can never be undone by run B.
  int _listingGeneration = 0;
  final _listing = ListingState();
  bool _deferredBrowserRefresh = false;
  String? _pendingBenchmarkBucket;
  // Keep the requested count when switching temporarily to a smaller pool.
  int? _requestedBenchmarkWorkers;
  int _connectionRevision = 0;
  int _capabilityRequest = 0;
  int _filterRequest = 0;
  bool _pendingPrefix = false;
  bool _invalidFilterDraft = false;
  int get listingRevision => _listing.revision;
  bool isCurrentRow(ObjectEntry row) => _listing.containsRow(objects, row);

  void _supersedeReads(Iterable<String> keys) {
    for (final key in keys) {
      _actionScopes[_busyTaskIds[key]]?.supersede();
    }
  }

  void _clearRows() {
    _supersedeReads(const ['refresh-objects', 'select-object']);
    _listing.reset();
    _listingGeneration++;
    _filterRequest++;
    _pendingPrefix = false;
    _invalidFilterDraft = false;
    _selectionArtifactsSequence++;
    _versionPageRequestSequence++;
    _cancelTextPreview();
    objectSelection.clear();
    objects = const [];
    versions = const [];
    objectCursor =
        versionCursor = const ListCursor(value: null, hasMore: false);
    selectedObject = null;
    selectedObjectDetails = null;
    selectedObjectPreview = null;
    objectListingError = null;
    objectFilterError = null;
    listingBudgetReached = false;
    listAllKeys = false;
    objectPage = 1;
    _objectQuery.invalidate();
    _unlockEvidenceInput = null;
    _countedRows = null;
    _selectionSizeInput = null;
    _selectionSizeIndex = {};
    _selectionSizeSignature = null;
    _nameQueryKeys = null;
    _nameQueryObjects = null;
  }

  void _clearBucket() {
    _supersedeReads(const ['refresh-bucket-admin']);
    _bucketAdminRequestSequence++;
    adminState = null;
    currentPrefix = '';
    _syncObjectFilterWithPrefix();
    _clearRows();
  }

  void _changeConnection(EndpointProfile? profile) {
    _deferredBrowserRefresh = false;
    _pendingBenchmarkBucket = null;
    _connectionRevision++;
    _capabilityRequest++;
    _supersedeReads(const [
      'select-profile',
      'set-engine',
      'refresh-buckets',
      'select-bucket'
    ]);
    selectedProfile = profile;
    capabilities = const [];
    buckets = const [];
    selectedBucket = null;
    _clearBucket();
    benchmarkDraft = benchmarkDraft.copyWith(
        profileId: profile?.id ?? '', bucketName: '', engineId: activeEngineId);
    testDataConfig = testDataConfig.copyWith(
        bucketName: '',
        endpointUrl: profile?.endpointUrl ?? '',
        accessKey: profile?.accessKey ?? '',
        secretKey: profile?.secretKey ?? '');
    deleteAllConfig = deleteAllConfig.copyWith(
        bucketName: '',
        endpointUrl: profile?.endpointUrl ?? '',
        accessKey: profile?.accessKey ?? '',
        secretKey: profile?.secretKey ?? '');
  }

  // Cosmetic flag reflecting whether the most recent listing run stopped due to
  // cancellation; drives the task summary only, not loop control.
  bool _listingCancelledState = false;
  bool get _listingCancelled =>
      ActionScope.current?.listingCancelled ?? _listingCancelledState;
  set _listingCancelled(bool value) {
    final scope = ActionScope.current;
    if (scope == null) {
      _listingCancelledState = value;
    } else {
      scope.listingCancelled = value;
    }
  }

  bool _benchmarkPollErrorReported = false;
  int _selectionArtifactsSequence = 0;
  int _presignRequestSequence = 0;
  int _previewRequestSequence = 0;
  HttpClient? _textPreviewClient;
  void _cancelTextPreview() {
    _previewRequestSequence++;
    final decrypted = selectedObjectPreview?.bytes;
    if (decrypted != null &&
        !_retainedClientPreviews.contains(selectedObjectPreview)) {
      ageWipe(decrypted);
    }
    _textPreviewClient?.close(force: true);
    _textPreviewClient = null;
  }

  int _bucketAdminRequestSequence = 0;
  int _versionPageRequestSequence = 0;
  final Map<String, _PendingObjectRelist> _pendingUploadRelists =
      <String, _PendingObjectRelist>{};

  WorkspaceTab activeTab = WorkspaceTab.browser;
  BrowserInspectorTab inspectorTab = BrowserInspectorTab.bucketInfo;
  AppSettings settings;
  List<EndpointProfile> profiles;
  List<EngineDescriptor> engines = const [];

  /// S3 API conformance (Benchmark workspace). Available only in the desktop
  /// app, whose sidecar engine service implements [S3ConformanceTransport].
  late final ConformanceController conformance = ConformanceController(
    transport: AppPlatform.isDesktop && _engineService is S3ConformanceTransport
        ? _engineService as S3ConformanceTransport
        : null,
    isDesktop: AppPlatform.isDesktop,
  );
  List<BucketSummary> buckets = const [];
  List<ObjectEntry> objects = const [];
  List<ObjectVersionEntry> _versions = const [];
  int versionRevision = 0;
  final Set<String> _visitedVersionCursors = {};
  List<ObjectVersionEntry> get versions => _versions;
  set versions(List<ObjectVersionEntry> values) {
    _visitedVersionCursors.clear();
    _versions = values;
    versionRevision++;
  }

  void _appendVersions(Iterable<ObjectVersionEntry> values) {
    final before = _versions.length;
    if (_versions is! VersionPages) {
      _versions = VersionPages()..append(_versions);
    }
    (_versions as VersionPages).append(values);
    if (before != _versions.length) versionRevision++;
  }

  ListCursor objectCursor = const ListCursor(value: null, hasMore: false);
  ListCursor versionCursor = const ListCursor(value: null, hasMore: false);
  List<CapabilityDescriptor> capabilities = const [];
  final _transfers = OrderedRecords<TransferJob>((job) => job.id);
  final _tasks = OrderedRecords<BrowserTaskRecord>((task) => task.id);
  List<TransferJob> get transferJobs => _transfers.snapshot;
  set transferJobs(List<TransferJob> values) => _transfers.replace(values);
  List<BrowserTaskRecord> get browserTasks => _tasks.snapshot;
  int _runningJobs = 0, _failedJobs = 0;
  int get runningJobs => _runningJobs;
  int get failedJobs => _failedJobs;

  void _countJob(BrowserTaskRecord? task, int delta) {
    if (task == null) return;
    if (task.isRunningLike) _runningJobs += delta;
    if (const {'failed', 'error', 'unknown'}.contains(task.status)) {
      _failedJobs += delta;
    }
  }

  set browserTasks(List<BrowserTaskRecord> values) {
    _tasks.replace(values);
    _runningJobs = _failedJobs = 0;
    for (final task in _tasks.snapshot) {
      _countJob(task, 1);
    }
  }

  List<BenchmarkRun> benchmarkHistory = const [];
  final _events = BoundedLog<EventLogEntry>(eventLogLimit);
  List<EventLogEntry> get eventLog => _events.entries;
  set eventLog(List<EventLogEntry> entries) => _events.replace(entries);
  final Set<String> _busyActions = <String>{};
  int _busyVersion = 0;

  /// Changes whenever any action enters or leaves the busy set.
  int get busyVersion => _busyVersion;

  /// Session-only editor state. Never included in persisted application state.
  final Map<String, EndpointProfile> profileDrafts = {};
  final Map<String, EndpointProfile> profileDraftBases = {};
  final Set<String> invalidProfileDrafts = {};
  Future<bool> Function()? confirmLeavingSettings;
  bool _checkingSettingsExit = false;
  BucketAdminState? adminState;
  ObjectDetails? selectedObjectDetails;
  ObjectPreview? selectedObjectPreview;
  BenchmarkRun? benchmarkRun;
  EndpointProfile? selectedProfile;
  BucketSummary? selectedBucket;
  ObjectEntry? selectedObject;
  final ObjectSelection objectSelection = ObjectSelection();
  String? objectFilterError;
  List<ObjectEntry>? _selectionSizeInput;
  Map<String, int> _selectionSizeIndex = {};
  Object? _selectionSizeSignature;
  int _selectedBytes = 0;
  int get selectedObjectBytes {
    if (objectSelection.isEmpty) return 0;
    if (!identical(_selectionSizeInput, objects)) {
      _selectionSizeInput = objects;
      _selectionSizeIndex = {for (final item in objects) item.key: item.size};
    }
    final signature = (objects, objectSelection.revision);
    if (_selectionSizeSignature != signature) {
      _selectionSizeSignature = signature;
      _selectedBytes = objectSelection.keys
          .fold(0, (sum, key) => sum + (_selectionSizeIndex[key] ?? 0));
    }
    return _selectedBytes;
  }

  /// Set when the latest object listing failed; cleared when one succeeds.
  String? objectListingError;
  static const int objectListingBudget = 100000;
  bool listingBudgetReached = false;
  void toggleObjectSelection(ObjectEntry object, {bool range = false}) {
    if (!_listing.containsRow(objects, object)) return;
    final rows = visibleObjects;
    if (range && !canSelectMatchingObjects) return;
    objectSelection.toggle(object, rows, range: range);
    notifyListeners();
  }

  List<ObjectEntry>? _countedRows;
  int _matchingFileCount = 0;
  int get matchingFileCount {
    final rows = visibleObjects;
    if (!identical(rows, _countedRows)) {
      _countedRows = rows;
      _matchingFileCount = rows.where((row) => !row.isFolder).length;
    }
    return _matchingFileCount;
  }

  bool get canSelectMatchingObjects =>
      !filteringObjects &&
      _objectQuery.resolved &&
      objectFilterError == null &&
      !isBusy('refresh-objects');

  void selectAllLoadedObjects() {
    final rows = visibleObjects;
    if (!canSelectMatchingObjects) return;
    objectSelection.selectAll(rows);
    notifyListeners();
  }

  void clearObjectSelection() {
    objectSelection.clear();
    notifyListeners();
  }

  String activeEngineId = 'rust';
  String currentPrefix = '';
  String objectFilterValue = '';
  BrowserFilterMode objectFilterMode = BrowserFilterMode.prefix;
  BrowserObjectSortField objectSortField = BrowserObjectSortField.lastModified;
  bool objectSortDescending = true;
  bool flatView = false;
  static const int objectPageSize = 1000;
  static const int eventLogLimit = 5000;
  static const int _taskOutputLineLimit = 500;
  static const int objectPreviewTextByteLimit = 64 * 1024;
  static const int objectPreviewImageMaxBytes = 20 * 1024 * 1024;

  Timer? _busyLineNotifyTimer;
  int objectPage = 1;
  bool showAllObjects = false;
  bool listAllKeys = false;
  bool loading = false;
  String? _bannerMessage;
  String? get bannerMessage => _bannerMessage;
  set bannerMessage(String? value) {
    if (!_mayUpdateBanner) return;
    _bannerMessage = value;
    bannerSeverity = BannerSeverity.info;
    if (value == null) _bannerActivity = null;
  }

  BannerSeverity _bannerSeverity = BannerSeverity.info;
  BannerSeverity get bannerSeverity => _bannerSeverity;
  set bannerSeverity(BannerSeverity value) {
    if (_mayUpdateBanner) _bannerSeverity = value;
  }

  String? pendingEventLogFilter;
  String settingsSectionName = 'Connections';
  void openConnectionSettings() {
    settingsSectionName = 'Connections';
    selectTab(WorkspaceTab.settings);
  }

  void setSettingsSection(String section) {
    settingsSectionName = section;
    notifyListeners();
  }

  final objectSearchFocus = ValueNotifier<int>(0);
  final inspectorToggleRequest = ValueNotifier<int>(0);
  final deleteSelectionRequest = ValueNotifier<int>(0);
  bool pendingInspectorToggle = false;
  Future<void> requestInspectorToggle() async {
    // Only arm the request once the Browser is actually shown; a declined
    // unsaved-changes prompt must not leave it pending for a later visit.
    if (!await selectTab(WorkspaceTab.browser)) return;
    pendingInspectorToggle = true;
    inspectorToggleRequest.value++;
  }

  void requestDeleteSelection() {
    if (activeTab == WorkspaceTab.browser) deleteSelectionRequest.value++;
  }

  bool pendingObjectSearchFocus = false;
  Future<void> requestObjectSearchFocus() async {
    if (!await selectTab(WorkspaceTab.browser)) return;
    pendingObjectSearchFocus = true;
    objectSearchFocus.value++;
  }

  Future<void> openErrorDetails() async {
    pendingEventLogFilter = 'ERROR';
    if (!await selectTab(WorkspaceTab.eventLog)) pendingEventLogFilter = null;
  }

  String? _bannerTaskId;
  String? get bannerTaskId => _bannerTaskId;
  set bannerTaskId(String? value) {
    if (_mayUpdateBanner) _bannerTaskId = value;
  }

  VersionBrowserOptions versionBrowserOptions = const VersionBrowserOptions();
  late TestDataToolConfig testDataConfig;
  late DeleteAllToolConfig deleteAllConfig;
  late BenchmarkConfig benchmarkDraft;
  ToolExecutionState putTestDataState = const ToolExecutionState(
    label: 'put-testdata',
    running: false,
    lastStatus: 'Idle',
  );
  ToolExecutionState deleteAllState = const ToolExecutionState(
    label: 'delete-all',
    running: false,
    lastStatus: 'Idle',
  );
  String? selectedBenchmarkRunId;
  String? selectedTaskId;
  BrowserTaskView taskView = BrowserTaskView.running;

  bool isBusy(String actionKey) => _busyActions.contains(actionKey);

  bool get hasBusyActions => _busyActions.isNotEmpty;

  final Set<ListingCancellation> _listingRequests = {};

  /// Stop waiting for stalled reads immediately; late responses cannot update
  /// the browser. Desktop additionally terminates only listing-owned workers.
  void cancelListing() {
    _listingGeneration++;
    _listingCancelled = true;
    for (final cancellation in _listingRequests.toList()) {
      cancellation.cancel();
    }
    if (_engineService is ListingCancellationRegistrant) {
      (_engineService as ListingCancellationRegistrant).cancelListings();
    }
    _markListingTasksCancelling();
    notifyListeners();
  }

  Future<T> _awaitListing<T>(Future<T> Function() request) async {
    final cancellation = ActionScope.current ?? ListingCancellation();
    _listingRequests.add(cancellation);
    try {
      return await cancellation.wait(request());
    } finally {
      _listingRequests.remove(cancellation);
    }
  }

  void _showListingCancelled() {
    bannerMessage = 'Listing cancelled. Keeping the results already loaded.';
    bannerSeverity = BannerSeverity.info;
  }

  Future<void> initialize() async {
    if (_initializeStarted) {
      return;
    }
    _initializeStarted = true;
    loading = true;
    notifyListeners();
    try {
      _syncPerformanceOptions();
      _attachEngineLogSink();
      _syncDiagnosticsOptions();
      _addEvent(
        level: 'INFO',
        category: 'App',
        message: 'Initializing application controller.',
        source: 'app',
      );
      engines = await _engineService.listEngines();
      if (AppPlatform.isMobile) {
        engines = engines.where((engine) => engine.mobileSupported).toList();
      }
      selectedProfile = _selectBootstrapProfile();
      final preferredEngineId = settings.defaultEngineId;
      final preferredEngineAvailable = engines.any(
        (engine) => engine.id == preferredEngineId && engine.available,
      );
      final availableEngines = engines.where((engine) => engine.available);
      activeEngineId = preferredEngineAvailable
          ? preferredEngineId
          : availableEngines.isNotEmpty
              ? availableEngines.first.id
              : preferredEngineId;
      benchmarkDraft = benchmarkDraft.copyWith(
        engineId: activeEngineId,
        concurrentThreads: settings.transferConcurrency
            .clamp(1, BenchmarkConfig.workerLimit(activeEngineId)),
      );
      _addEvent(
        level: 'INFO',
        category: 'Engine',
        message:
            'Loaded ${engines.length} engine descriptor(s). Active engine is $activeEngineId.',
        source: 'engine',
      );
      if (_engineService.isMock) {
        _addEvent(
          level: 'WARN',
          category: 'Engine',
          message:
              'The app is currently using the mock engine service. Real S3 bucket and object operations are not wired yet, so button actions only trace local app behavior.',
          source: 'engine',
        );
      }
      if (_credentialStoreError != null) {
        bannerMessage = _credentialStoreError;
        bannerSeverity = BannerSeverity.error;
        _addEvent(
          level: 'ERROR',
          category: 'Persistence',
          message: _credentialStoreError!,
          source: 'keychain',
        );
      } else if (selectedProfile != null) {
        await refreshBuckets();
        await refreshCapabilities();
      } else {
        _addEvent(
          level: 'INFO',
          category: 'Profiles',
          message: 'No endpoint profiles configured at startup.',
          source: 'profiles',
        );
      }
    } catch (error) {
      bannerMessage = 'Initialization failed: $error';
      bannerSeverity = BannerSeverity.error;
      _addEvent(
        level: 'ERROR',
        category: 'App',
        message: 'Initialization failed: $error',
        source: 'app',
      );
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  void _syncDiagnosticsOptions() {
    _engineService.configureDiagnostics(
      DiagnosticsOptions(
        enableApiLogging: settings.enableApiLogging,
        enableDebugLogging: settings.enableDebugLogging,
      ),
    );
  }

  /// Switches workspace. Returns false when leaving Settings was declined.
  Future<bool> selectTab(WorkspaceTab tab) async {
    if (activeTab == WorkspaceTab.settings &&
        tab != activeTab &&
        confirmLeavingSettings != null) {
      if (_checkingSettingsExit) return false;
      _checkingSettingsExit = true;
      try {
        if (!await confirmLeavingSettings!()) return false;
      } finally {
        _checkingSettingsExit = false;
      }
    }
    activeTab = tab;
    if (tab == WorkspaceTab.benchmark && _pendingBenchmarkBucket != null) {
      await _refreshBenchmarkTargets();
    }
    if (tab == WorkspaceTab.browser && _deferredBrowserRefresh) {
      _deferredBrowserRefresh = false;
      _pendingBenchmarkBucket = null;
      final revision = _connectionRevision;
      await _guard('Capabilities', refreshCapabilities);
      if (revision == _connectionRevision && activeTab == tab) {
        await refreshBuckets();
      }
    }
    // Opening Jobs on an empty filter hides existing history; fall back to
    // the most useful non-empty view. A chosen view that has jobs is kept.
    if (tab == WorkspaceTab.tasks && tasksForView(taskView).isEmpty) {
      taskView = tasksForView(BrowserTaskView.running).isNotEmpty
          ? BrowserTaskView.running
          : tasksForView(BrowserTaskView.failed).isNotEmpty
              ? BrowserTaskView.failed
              : BrowserTaskView.all;
    }
    _addEvent(
      level: 'DEBUG',
      category: 'Navigation',
      message: 'Switched workspace to ${tab.name}.',
      source: 'navigation',
    );
    notifyListeners();
    return true;
  }

  final Map<InspectorGroup, BrowserInspectorTab> inspectorGroupTabs = {};
  void clearSelectedObject() {
    selectedObject = null;
    selectedObjectDetails = null;
    selectedObjectPreview = null;
    objectSelection.clear();
    setInspectorTab(BrowserInspectorTab.bucketInfo);
  }

  void setInspectorTab(BrowserInspectorTab tab) {
    inspectorGroupTabs[tab.group] = tab;
    inspectorTab = tab;
    notifyListeners();
  }

  // Changing engines outside the browser clears its listing. Verify the
  // benchmark target without starting object listings or bucket admin reads.
  Future<void> _refreshBenchmarkTargets() async {
    final profile = selectedProfile;
    final previous = _pendingBenchmarkBucket;
    if (profile == null || previous == null || !supportsProfile(profile)) {
      return;
    }
    final revision = _connectionRevision;
    bool current() =>
        revision == _connectionRevision &&
        _pendingBenchmarkBucket == previous &&
        activeTab == WorkspaceTab.benchmark;
    await _guard('Capabilities', refreshCapabilities);
    if (!current() || !profileCapability('benchmark')) return;
    await _guard('Benchmark', () async {
      final targets = await _awaitListing(() => _engineService.listBuckets(
          engineId: activeEngineId, profile: profile));
      if (!current()) return;
      _pendingBenchmarkBucket = null;
      buckets = targets;
      benchmarkDraft = benchmarkDraft.copyWith(
        bucketName:
            targets.any((bucket) => bucket.name == previous) ? previous : '',
      );
      notifyListeners();
    });
  }

  Future<void> setEngine(String engineId) async {
    _cancelTextPreview();
    final shouldRefreshBrowserData = activeTab == WorkspaceTab.browser;
    if (engineId != activeEngineId || isBusy('set-engine')) {
      final previous = _pendingBenchmarkBucket ?? benchmarkDraft.bucketName;
      final workers =
          _requestedBenchmarkWorkers ?? settings.transferConcurrency;
      activeEngineId = engineId;
      _changeConnection(selectedProfile);
      benchmarkDraft = benchmarkDraft.copyWith(
          concurrentThreads:
              workers.clamp(1, BenchmarkConfig.workerLimit(engineId)));
      _deferredBrowserRefresh =
          !shouldRefreshBrowserData && selectedProfile != null;
      if (_deferredBrowserRefresh) _pendingBenchmarkBucket = previous;
    }
    final revision = _connectionRevision;
    await _runBusy(
      'set-engine',
      'Switching backend engine to ${_engineLabel(engineId)}...',
      () async {
        activeEngineId = engineId;
        benchmarkDraft = benchmarkDraft.copyWith(engineId: engineId);
        bannerMessage = 'Using ${_engineLabel(engineId)}.';
        _addEvent(
          level: 'INFO',
          category: 'Engine',
          message: 'Selected engine $engineId.',
          source: 'engine',
        );
        if (shouldRefreshBrowserData) {
          await _guard('Capabilities', refreshCapabilities);
          if (revision != _connectionRevision) return;
        }
        if (shouldRefreshBrowserData && selectedProfile != null) {
          await refreshBuckets();
        } else if (activeTab == WorkspaceTab.benchmark) {
          await _refreshBenchmarkTargets();
        }
        await _persistState();
        notifyListeners();
      },
    );
  }

  Future<void> setSelectedProfileById(String profileId) async {
    _cancelTextPreview();
    final profile = profiles.firstWhere((item) => item.id == profileId);
    _changeConnection(profile);
    final revision = _connectionRevision;
    await _runBusy(
      'select-profile',
      'Switching to endpoint profile ${profile.name}...',
      () async {
        selectedProfile = profile;
        if (profile.endpointType.isGoogleCloudStorage &&
            !supportsProfile(profile)) {
          capabilities = const [];
          buckets = const [];
          selectedBucket = null;
          objects = const [];
          adminState = null;
          versions = const [];
          selectedObject = null;
          selectedObjectDetails = null;
          selectedObjectPreview = null;
          _blockUnsupportedProfile(profile);
          return;
        }
        currentPrefix = '';
        _syncObjectFilterWithPrefix();
        _addEvent(
          level: 'INFO',
          category: 'Profiles',
          message: 'Selected endpoint profile ${profile.name}.',
          source: 'profiles',
        );
        await _guard('Capabilities', refreshCapabilities);
        if (revision == _connectionRevision) await refreshBuckets();
      },
    );
  }

  Future<void> testSelectedProfile() async {
    final profile = selectedProfile;
    if (profile == null) {
      _addEvent(
        level: 'WARN',
        category: 'Profiles',
        message: 'Profile test requested without a selected profile.',
        source: 'profiles',
      );
      return;
    }
    await testProfileById(profile.id);
  }

  Future<void> refreshCapabilities() async {
    final profile = selectedProfile;
    if (profile == null) {
      return;
    }
    if (_blockUnsupportedProfile(profile)) {
      capabilities = const [];
      return;
    }
    final id = ++_capabilityRequest;
    final engine = activeEngineId;
    bool current() =>
        id == _capabilityRequest &&
        activeEngineId == engine &&
        sameStorageTarget(profile, selectedProfile);
    try {
      final request =
          _engineService.getCapabilities(engineId: engine, profile: profile);
      final result = await (ActionScope.current?.wait(request) ?? request);
      if (!current()) return;
      capabilities = result;
    } catch (_) {
      if (!current()) return;
      rethrow;
    }
    _addEvent(
      level: 'INFO',
      category: 'Capabilities',
      message:
          'Loaded ${capabilities.length} capability descriptor(s) for ${profile.name} via $activeEngineId.',
      source: 'bucket-capabilities',
    );
    notifyListeners();
  }

  Future<void> refreshBuckets() async {
    final profile = selectedProfile;
    if (profile == null) {
      return;
    }
    if (_blockUnsupportedProfile(profile)) return;
    final engine = activeEngineId;
    final revision = _connectionRevision;
    bool current() =>
        revision == _connectionRevision &&
        activeEngineId == engine &&
        sameStorageTarget(profile, selectedProfile);
    await _runBusy('refresh-buckets', 'Listing buckets for ${profile.name}...',
        () async {
      await _guard('Buckets', () async {
        _listingCancelled = false;
        final listingGeneration = ++_listingGeneration;
        final previousBucketName = selectedBucket?.name;
        _addEvent(
          level: 'INFO',
          category: 'Buckets',
          message:
              'Listing buckets for profile ${profile.name} on ${profile.endpointUrl} with engine $activeEngineId.',
          profileId: profile.id,
          source: 'bucket-browser',
        );
        if (!current() || listingGeneration != _listingGeneration) {
          _listingCancelled = true;
          return;
        }
        final listedBuckets =
            await _awaitListing(() => _engineService.listBuckets(
                  engineId: activeEngineId,
                  profile: profile,
                ));
        if (!current() || listingGeneration != _listingGeneration) {
          _listingCancelled = true;
          _appendBusyTaskLine(
            'refresh-buckets',
            'Bucket listing cancelled. Late results were ignored.',
          );
          return;
        }
        buckets = listedBuckets;
        selectedBucket = previousBucketName == null
            ? (buckets.isEmpty ? null : buckets.first)
            : (_bucketByName(previousBucketName) ??
                (buckets.isEmpty ? null : buckets.first));
        if (previousBucketName != selectedBucket?.name) _clearBucket();
        adminState = null;
        benchmarkDraft = benchmarkDraft.copyWith(
          profileId: profile.id,
          engineId: activeEngineId,
          bucketName: selectedBucket?.name ?? '',
        );
        testDataConfig = testDataConfig.copyWith(
          endpointUrl: profile.endpointUrl,
          accessKey: profile.accessKey,
          secretKey: profile.secretKey,
          bucketName: selectedBucket?.name ?? '',
        );
        deleteAllConfig = deleteAllConfig.copyWith(
          endpointUrl: profile.endpointUrl,
          accessKey: profile.accessKey,
          secretKey: profile.secretKey,
          bucketName: selectedBucket?.name ?? '',
        );
        if (buckets.isEmpty) {
          _addEvent(
            level: 'WARN',
            category: 'Buckets',
            message:
                'Bucket list returned 0 entries. Verify the endpoint, credentials, and backend engine if you expected buckets.',
            profileId: profile.id,
            source: 'bucket-browser',
          );
        } else {
          _addEvent(
            level: 'INFO',
            category: 'Buckets',
            message: 'Bucket list returned ${buckets.length} bucket(s).',
            profileId: profile.id,
            source: 'bucket-browser',
          );
        }
        await refreshObjects(prefix: currentPrefix);
        if (current() &&
            !_listingCancelled &&
            ActionScope.current?.isCancelled != true) {
          await refreshBucketAdminState(cancellableListing: true);
        }
      });
    });
  }

  Future<void> refreshObjects({String? prefix, bool listAll = false}) async {
    _cancelTextPreview();
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (profile == null || bucket == null) {
      _clearRows();
      notifyListeners();
      return;
    }
    final previousPrefix = currentPrefix;
    final nextPrefix = prefix ?? currentPrefix;
    if (nextPrefix != currentPrefix) _clearRows();
    final revision = _listing.revision;
    final engine = activeEngineId;
    final flat = flatView;
    bool current() =>
        _listing.revision == revision &&
        activeEngineId == engine &&
        flatView == flat &&
        sameStorageTarget(profile, selectedProfile) &&
        selectedBucket?.name == bucket.name &&
        currentPrefix == nextPrefix;
    final previousSelectionKey = selectedObject?.key;
    await _runBusy(
        'refresh-objects',
        listAll
            ? 'Listing all objects for ${bucket.name}${nextPrefix.isEmpty ? '' : ' at $nextPrefix'}...'
            : 'Listing up to $objectPageSize objects for ${bucket.name}${nextPrefix.isEmpty ? '' : ' at $nextPrefix'}...',
        () async {
      await _guard('Objects', () async {
        currentPrefix = nextPrefix;
        listAllKeys = listAll;
        objectListingError = null;
        _syncObjectFilterWithPrefix();
        _addEvent(
          level: 'INFO',
          category: 'Objects',
          message:
              '${listAll ? 'Listing all objects' : 'Listing the first $objectPageSize objects'} for bucket ${bucket.name} with prefix "$currentPrefix" using $activeEngineId.',
          includeSelectionContext: true,
          objectKey: previousSelectionKey,
          source: 'object-browser',
        );
        final page = await _pageThroughObjects(
          profile: profile,
          bucket: bucket,
          initialItems: <ObjectEntry>[],
          initialCursor: const ListCursor(value: null, hasMore: false),
          initialPageNumber: 0,
          listAll: listAll,
          fetchFirstPageWithoutCursor: true,
        ).onError<EngineException>((error, stackTrace) {
          // Ignore late failures from a bucket or prefix the user has left.
          if (!current()) throw const ListingCancelled();
          objectListingError = '${error.code.displayLabel}: ${error.message}';
          Error.throwWithStackTrace(error, stackTrace);
        });
        if (!current()) return;
        if (_listingCancelled &&
            page.pageNumber == 0 &&
            previousPrefix == nextPrefix) {
          _showListingCancelled();
          return;
        }
        _commitListing(page);
        objectSelection.retain(objects.map((o) => o.key));
        final pageNumber = page.pageNumber;
        _resetObjectPagination();
        selectedObject = previousSelectionKey == null
            ? null
            : _objectByKey(previousSelectionKey);
        if (_listingCancelled) {
          _showListingCancelled();
          return;
        }
        if (page.warning != null) return;
        if (objects.isEmpty) {
          bannerMessage = 'No objects found in ${bucket.name}.';
          _addEvent(
            level: 'INFO',
            category: 'Objects',
            message: 'Object listing returned 0 entries for ${bucket.name}.',
            includeSelectionContext: true,
            source: 'object-browser',
          );
        } else {
          bannerMessage = objectCursor.hasMore
              ? 'Listed first ${objects.length} objects in ${bucket.name}.'
              : 'Listed ${objects.length} objects in ${bucket.name}.';
          _addEvent(
            level: 'INFO',
            category: 'Objects',
            message: objectCursor.hasMore
                ? 'Object listing returned the first ${objects.length} items across $pageNumber page(s); more pages are available.'
                : 'Object listing returned ${objects.length} items across $pageNumber page(s).',
            includeSelectionContext: true,
            source: 'object-browser',
          );
        }
        await _loadSelectionArtifacts(cancellableListing: true);
      });
    });
  }

  Future<void> listAllObjectsForCurrentBucket(
      {bool all = true, bool nextWindow = false}) async {
    final operationPrefix = currentPrefix;
    final revision = _listing.revision;
    final engine = activeEngineId;
    final flat = flatView;
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (profile == null || bucket == null) {
      return;
    }
    if (!objectCursor.hasMore) {
      listAllKeys = true;
      notifyListeners();
      return;
    }
    final previousSelectionKey = selectedObject?.key;
    await _runBusy(
      'refresh-objects',
      'Listing all objects for ${bucket.name}${currentPrefix.isEmpty ? '' : ' at $currentPrefix'}...',
      () async {
        await _guard('Objects', () async {
          listAllKeys = true;
          final page = await _pageThroughObjects(
            profile: profile,
            bucket: bucket,
            initialItems: nextWindow ? <ObjectEntry>[] : objects.toList(),
            initialCursor: objectCursor,
            initialPageNumber: (objects.length / objectPageSize).ceil(),
            listAll: all,
            fetchFirstPageWithoutCursor: false,
          );
          if (revision != _listing.revision ||
              engine != activeEngineId ||
              flat != flatView ||
              !sameStorageTarget(profile, selectedProfile) ||
              selectedBucket?.name != bucket.name ||
              currentPrefix != operationPrefix) {
            return;
          }
          if (_listingCancelled && nextWindow && page.items.isEmpty) {
            _showListingCancelled();
            return;
          }
          _commitListing(page);
          objectSelection.retain(objects.map((o) => o.key));
          final cursor = objectCursor;
          final pageNumber = page.pageNumber;
          _resetObjectPagination();
          selectedObject = previousSelectionKey == null
              ? null
              : _objectByKey(previousSelectionKey);
          if (_listingCancelled) {
            _showListingCancelled();
            return;
          }
          if (page.warning != null) return;
          bannerMessage = cursor.hasMore
              ? 'Listed ${objects.length} objects in ${bucket.name}. More are available.'
              : 'Listed all ${objects.length} objects in ${bucket.name}.';
          _addEvent(
            level: 'INFO',
            category: 'Objects',
            message: cursor.hasMore
                ? 'Object listing stopped with ${objects.length} items loaded and more pages available.'
                : 'Object listing loaded all ${objects.length} items across $pageNumber page(s).',
            includeSelectionContext: true,
            source: 'object-browser',
          );
          await _loadSelectionArtifacts(cancellableListing: true);
        });
      },
    );
  }

  /// Shared object-listing page loop used by [refreshObjects] and
  /// [listAllObjectsForCurrentBucket]. Captures a cancellation generation at
  /// start so a cancel of this run cannot be undone by a later run, appends
  /// per-page progress lines to the active 'refresh-objects' task, and returns
  /// the accumulated items with the final cursor.
  Future<ListingWindow> _pageThroughObjects({
    required EndpointProfile profile,
    required BucketSummary bucket,
    required List<ObjectEntry> initialItems,
    required ListCursor initialCursor,
    required int initialPageNumber,
    required bool listAll,
    required bool fetchFirstPageWithoutCursor,
  }) async {
    _listingCancelled = false;
    final listingGeneration = ++_listingGeneration;
    final prefix = currentPrefix;
    final engineId = activeEngineId;
    final isFlat = flatView;
    final window = ListingWindow(
        settings.performance.listingWindowObjects,
        initialItems,
        fetchFirstPageWithoutCursor || _listing.remainder.isEmpty
            ? initialCursor
            : _listing.providerCursor ?? initialCursor,
        initialPageNumber,
        visited: fetchFirstPageWithoutCursor
            ? {}
            : {
                ..._listing.visited,
                if (initialCursor.value != null) initialCursor.value!
              });
    final allItems = window.items;
    var pageNumber = initialPageNumber;
    var first = fetchFirstPageWithoutCursor;
    if (!first && _listing.remainder.isNotEmpty) {
      window.append(_listing.remainder);
      if (!listAll) return window;
    }
    while (first || window.cursor.hasMore) {
      if (window.full) {
        _appendBusyTaskLine('refresh-objects',
            'Listing memory budget reached. Continue with the next window to release loaded rows.');
        break;
      }
      if (listingGeneration != _listingGeneration) {
        _listingCancelled = true;
        _appendBusyTaskLine(
          'refresh-objects',
          'Listing cancelled by user after $pageNumber page(s). Showing ${allItems.length} partial results.',
        );
        break;
      }
      final useCursor = first ? null : window.cursor;
      late final ObjectListResult objectResult;
      try {
        objectResult = await _awaitListing(() => _engineService.listObjects(
              engineId: engineId,
              profile: profile,
              bucketName: bucket.name,
              prefix: prefix,
              flat: isFlat,
              cursor: useCursor,
            ));
      } on ListingCancelled {
        _listingCancelled = true;
        _appendBusyTaskLine('refresh-objects',
            'Listing cancelled after $pageNumber page(s). Keeping ${allItems.length} loaded objects.');
        break;
      }
      if (listingGeneration != _listingGeneration) {
        _listingCancelled = true;
        break;
      }
      first = false;
      window.pageNumber = ++pageNumber;
      window.append(objectResult.items);
      _listingLoadedCount = allItems.length;
      final cursor = window.cursor = objectResult.cursor;
      if (cursor.hasMore &&
          (cursor.value == null ||
              cursor.value!.isEmpty ||
              !window.visited.add(cursor.value!))) {
        window.warning =
            'Partial listing. The endpoint returned a missing or repeated continuation token.';
        window.cursor = const ListCursor(value: null, hasMore: false);
        break;
      }
      _appendBusyTaskLine(
        'refresh-objects',
        'Fetched page $pageNumber with ${objectResult.items.length} objects.',
      );
      if (!cursor.hasMore) {
        break;
      }
      if (!listAll) {
        _appendBusyTaskLine(
          'refresh-objects',
          'More objects are available. Use List all to continue listing this bucket.',
        );
        break;
      }
    }
    return window;
  }

  void _commitListing(ListingWindow window) {
    window.commit(_listing);
    objects = window.items;
    objectCursor = window.remainder.isEmpty
        ? window.cursor
        : ListCursor(value: window.cursor.value, hasMore: true);
    listingBudgetReached = window.full && window.hasMore;
    objectListingError = window.warning;
    if (window.warning != null) {
      final message = window.warning!;
      _appendBusyTaskLine('refresh-objects', message);
      ActionScope.current?.failure = message;
      bannerMessage = message;
      bannerSeverity = BannerSeverity.warning;
      _addEvent(
          level: 'WARN',
          category: 'Objects',
          message: message,
          source: 'object-browser');
    }
  }

  Future<void> setSelectedBucket(BucketSummary bucket) async {
    _cancelTextPreview();
    _supersedeReads(const ['select-bucket', 'refresh-buckets']);
    if (selectedBucket?.name != bucket.name || currentPrefix.isNotEmpty) {
      _clearBucket();
    }
    objectSelection.clear();
    final revision = _listing.revision;
    await _runBusy('select-bucket', 'Loading bucket ${bucket.name}...',
        () async {
      selectedBucket = bucket;
      currentPrefix = '';
      _syncObjectFilterWithPrefix();
      selectedObject = null;
      selectedObjectDetails = null;
      selectedObjectPreview = null;
      adminState = null;
      benchmarkDraft = benchmarkDraft.copyWith(bucketName: bucket.name);
      testDataConfig = testDataConfig.copyWith(bucketName: bucket.name);
      deleteAllConfig = deleteAllConfig.copyWith(bucketName: bucket.name);
      _addEvent(
        level: 'INFO',
        category: 'Buckets',
        message: 'Selected bucket ${bucket.name}.',
        includeSelectionContext: true,
        source: 'bucket-browser',
      );
      await refreshObjects();
      if (revision == _listing.revision &&
          !_listingCancelled &&
          ActionScope.current?.isCancelled != true) {
        await refreshBucketAdminState(cancellableListing: true);
      }
    });
  }

  Future<void> createBucket({
    required String bucketName,
    required bool enableVersioning,
    required bool enableObjectLock,
  }) async {
    final profile = selectedProfile;
    if (profile == null) {
      return;
    }

    final revision = _listing.revision;
    await _runBusy('create-bucket', 'Creating bucket $bucketName...', () async {
      await _guard('Buckets', () async {
        final created = await _engineService.createBucket(
          engineId: activeEngineId,
          profile: profile,
          bucketName: bucketName,
          enableVersioning: enableVersioning,
          enableObjectLock: enableObjectLock,
        );
        if (revision != _listing.revision ||
            !sameStorageTarget(profile, selectedProfile)) {
          return;
        }
        buckets = [
          created,
          ...buckets.where((bucket) => bucket.name != created.name),
        ]..sort((left, right) =>
            left.name.toLowerCase().compareTo(right.name.toLowerCase()));
        bannerMessage = 'Created bucket ${created.name}.';
        _addEvent(
          level: 'INFO',
          category: 'Buckets',
          message:
              'Created bucket ${created.name} with versioning=$enableVersioning and objectLock=$enableObjectLock.',
          profileId: profile.id,
          bucketName: created.name,
          source: 'bucket-admin',
        );
        await setSelectedBucket(created);
      });
    });
  }

  Future<void> setSelectedObject(
    ObjectEntry object, {
    bool openFolderOnSelect = true,
    bool loadArtifacts = true,
  }) async {
    if (!_listing.containsRow(objects, object)) return;
    if (openFolderOnSelect && object.isFolder && !flatView) {
      await openFolder(object);
      return;
    }
    // Local intent always wins immediately, even while previous reads wait.
    if (selectedObject?.key != object.key) {
      versions = const [];
      versionCursor = const ListCursor(value: null, hasMore: false);
    }
    selectedObject = object;
    _selectionArtifactsSequence++;
    _versionPageRequestSequence++;
    _cancelTextPreview();
    selectedObjectDetails = null;
    selectedObjectPreview = object.isFolder
        ? ObjectPreview.unsupported(
            key: object.key, message: 'Folder preview is not supported.')
        : null;
    inspectorTab = BrowserInspectorTab.objectDetails;
    _addEvent(
        level: 'INFO',
        category: 'Objects',
        message: 'Selected object ${object.key}.',
        includeSelectionContext: true,
        objectKey: object.key,
        source: 'object-browser');
    notifyListeners();
    if (!loadArtifacts || object.isFolder) return;
    if (isBusy('select-object')) {
      await _guard('Objects', () => _loadSelectionArtifacts());
    } else {
      await _runBusy(
          'select-object',
          'Loading object details for ${object.name}...',
          () => _guard('Objects', () => _loadSelectionArtifacts()));
    }
  }

  Future<void> toggleFlatView(bool value) async {
    if (flatView != value) _clearRows();
    flatView = value;
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message: 'Flat view set to $value.',
      includeSelectionContext: true,
      source: 'object-browser',
    );
    await refreshObjects();
  }

  Future<void> openFolder(ObjectEntry folder) async {
    if (!folder.isFolder || !_listing.containsRow(objects, folder)) {
      return;
    }
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message: 'Navigating into folder ${folder.key}.',
      includeSelectionContext: true,
      objectKey: folder.key,
      source: 'object-browser',
    );
    await refreshObjects(prefix: folder.key);
  }

  Future<void> navigateUp() async {
    if (currentPrefix.isEmpty) {
      return;
    }
    final trimmed = currentPrefix.endsWith('/')
        ? currentPrefix.substring(0, currentPrefix.length - 1)
        : currentPrefix;
    final lastSlash = trimmed.lastIndexOf('/');
    final destinationPrefix =
        lastSlash == -1 ? '' : trimmed.substring(0, lastSlash + 1);
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message: 'Navigated up to prefix "$destinationPrefix".',
      includeSelectionContext: true,
      source: 'object-browser',
    );
    await refreshObjects(prefix: destinationPrefix);
  }

  Future<void> applyObjectFilter(String value, {bool log = true}) async {
    final request = ++_filterRequest;
    _invalidFilterDraft = false;
    if (objectFilterMode == BrowserFilterMode.regex) {
      try {
        RegExp(value);
      } on FormatException catch (error) {
        _invalidFilterDraft = true;
        objectFilterError = 'Invalid regular expression: ${error.message}';
        notifyListeners();
        return;
      }
      // Backtracking regexes run synchronously in Dart. Limit the accepted
      // expression size until the isolated filter worker validates execution.
      if (value.length > 256) {
        _invalidFilterDraft = true;
        objectFilterError =
            'Use a regular expression of at most 256 characters.';
        notifyListeners();
        return;
      }
    }
    objectFilterError = null;
    objectSelection.clear();
    objectFilterValue = value;
    objectPage = 1;
    if (log) {
      _addEvent(
        level: 'INFO',
        category: 'Objects',
        message: 'Updated object filter in ${objectFilterMode.name} mode.',
        includeSelectionContext: true,
        source: 'object-browser',
      );
    }
    if (objectFilterMode == BrowserFilterMode.prefix) {
      try {
        _pendingPrefix = true;
        final prefix = await _storedListingPrefix(value);
        if (request != _filterRequest ||
            objectFilterMode != BrowserFilterMode.prefix) {
          return;
        }
        await refreshObjects(prefix: prefix);
        if (currentPrefix == prefix &&
            objectFilterMode == BrowserFilterMode.prefix) {
          objectFilterValue = value;
        }
      } catch (error) {
        if (request != _filterRequest) return;
        _invalidFilterDraft = true;
        objectFilterError = error is FormatException
            ? error.message
            : 'Cannot translate this prefix.';
      } finally {
        if (request == _filterRequest) _pendingPrefix = false;
      }
      notifyListeners();
      return;
    }
    notifyListeners();
  }

  void setObjectFilterMode(BrowserFilterMode mode) {
    _pendingPrefix = false;
    _invalidFilterDraft = false;
    objectFilterError = null;
    objectSelection.clear();
    _filterRequest++;
    objectFilterMode = mode;
    objectPage = 1;
    if (mode == BrowserFilterMode.prefix) {
      _syncObjectFilterWithPrefix();
    }
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message: 'Switched object filter mode to ${mode.name}.',
      includeSelectionContext: true,
      source: 'object-browser',
    );
    notifyListeners();
  }

  void setObjectSortField(BrowserObjectSortField field) {
    if (objectSortField == field) {
      return;
    }
    objectSortField = field;
    objectPage = 1;
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message: 'Sorted objects by ${field.name}.',
      includeSelectionContext: true,
      source: 'object-browser',
    );
    notifyListeners();
  }

  void toggleObjectSortDirection() {
    objectSortDescending = !objectSortDescending;
    objectPage = 1;
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message:
          'Object sort order set to ${objectSortDescending ? 'descending' : 'ascending'}.',
      includeSelectionContext: true,
      source: 'object-browser',
    );
    notifyListeners();
  }

  void setObjectPage(int value) {
    final clamped = value.clamp(1, objectPageCount).toInt();
    if (objectPage == clamped) {
      return;
    }
    objectPage = clamped;
    notifyListeners();
  }

  void nextObjectPage() {
    if (objectPage >= objectPageCount) {
      return;
    }
    objectPage += 1;
    notifyListeners();
  }

  void previousObjectPage() {
    if (objectPage <= 1) {
      return;
    }
    objectPage -= 1;
    notifyListeners();
  }

  void setShowAllObjects(bool value) {
    if (showAllObjects == value) {
      return;
    }
    showAllObjects = value;
    if (!showAllObjects) {
      objectPage = objectPage.clamp(1, objectPageCount).toInt();
    }
    notifyListeners();
  }

  void updateVersionBrowserOptions(VersionBrowserOptions value) {
    versionBrowserOptions = value;
    _addEvent(
      level: 'INFO',
      category: 'Versions',
      message: 'Updated version filter options.',
      includeSelectionContext: true,
      source: 'version-browser',
    );
    notifyListeners();
  }

  void showAllObjectsNow() {
    showAllObjects = true;
    bannerMessage = 'Showing all ${visibleObjects.length} loaded objects.';
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message: 'Switched object browser to show-all mode.',
      includeSelectionContext: true,
      source: 'object-browser',
    );
    notifyListeners();
  }

  Future<void> renameObject(String sourceKey, String destinationKey) async {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (profile == null || bucket == null) {
      throw StateError('Select a bucket first.');
    }
    final sourceRule = clientRuleFor(sourceKey);
    final destinationRule = clientRuleFor(destinationKey) ?? sourceRule;
    if (!sourceKey.endsWith('.age') && destinationRule?.encryptsNames == true) {
      throw const EngineException(
          code: ErrorCode.unsupportedFeature,
          message:
              'This object is not vault-encrypted, so it cannot be renamed inside a location that encrypts names. Download it and upload it again.');
    }
    if (destinationRule != null) {
      await _uploadNameKeys(destinationRule);
      destinationKey = translateVaultKey(
          visible: destinationKey,
          reference: sourceKey,
          rule: destinationRule,
          keys: _vaultNameKeys,
          encryptedFile: sourceKey.endsWith('.age'));
    } else {
      validateStoredKey(destinationKey);
    }
    await runFormAction(() => _runBusy(
        'rename-object',
        'Renaming $sourceKey...',
        () => _guard('Objects', () async {
              final result = await storageAction('copyObject',
                  profile: profile,
                  arguments: {
                    'sourceBucketName': bucket.name,
                    'sourceKey': sourceKey,
                    'destinationBucketName': bucket.name,
                    'destinationKey': destinationKey,
                    'conflictPolicy': 'fail',
                    'move': true,
                    'options': {'preserveObjectProtection': true}
                  });
              if (result['requiresVerification'] == true) {
                throw StateError(
                    'Inspect "$destinationKey" and the source before retrying the rename. ${result['failures']}');
              }
              if ((result['failureCount'] as num? ?? 0) > 0) {
                throw StateError(
                    'The copy completed but source removal was not confirmed. Inspect "$destinationKey" before retrying. ${result['failures']}');
              }
              _addEvent(
                  level: 'INFO',
                  category: 'Objects',
                  message: 'Renamed $sourceKey to $destinationKey.',
                  profileId: profile.id,
                  bucketName: bucket.name,
                  objectKey: destinationKey,
                  source: 'object-browser');
              if (selectedProfile?.id == profile.id &&
                  selectedBucket?.name == bucket.name) {
                await refreshObjects();
              }
            })));
  }

  Future<void> createFolderMarker(String prefixName) async {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    final trimmedName = prefixName;
    if (profile == null || bucket == null || trimmedName.isEmpty) {
      return;
    }
    final normalizedName =
        trimmedName.endsWith('/') ? trimmedName : '$trimmedName/';
    var folderKey = currentPrefix.isEmpty
        ? normalizedName
        : '$currentPrefix$normalizedName';
    await _runBusy('create-folder', 'Creating folder marker...', () async {
      await _guard('Objects', () async {
        // On the key as typed, whatever rule it matches: an engine that
        // trims it may put it under another one.
        _guardTrimmedVaultKey(profile, bucket.name, folderKey);
        final rule = clientRuleFor(folderKey);
        // The rule's own prefix is never encrypted: its marker is created as
        // typed, under every policy.
        if (rule != null && !_isVaultRootMarker(rule, folderKey)) {
          if (rule.randomNames) throw const FormatException(vaultStrictFolders);
          final nameKeys = await _uploadNameKeys(rule);
          if (rule.encryptsNames) {
            folderKey = encodeVaultObjectKey(
                rule: rule,
                keys: nameKeys,
                destinationPrefix: currentPrefix,
                relativeName: normalizedName,
                folder: true);
          }
        }
        validateStoredKey(folderKey);
        _appendBusyTaskLine(
          'create-folder',
          'Creating prefix $folderKey in bucket ${bucket.name}.',
        );
        await _engineService.createFolder(
          engineId: activeEngineId,
          profile: profile,
          bucketName: bucket.name,
          key: folderKey,
          encryption: await _effectiveUploadEncryption(profile, activeEngineId),
        );
        bannerMessage = 'Created folder marker $folderKey.';
        _addEvent(
          level: 'INFO',
          category: 'Objects',
          message: 'Created prefix $folderKey.',
          includeSelectionContext: true,
          objectKey: folderKey,
          source: 'object-browser',
        );
        if (settings.relistObjectsAfterMutation) {
          await refreshObjects(prefix: currentPrefix);
        }
      });
    });
  }

  Future<void> deleteSelectedObject() async {
    await deleteObjectKeys(objectSelection.isEmpty
        ? [if (selectedObject != null) selectedObject!.key]
        : objectSelection.keys.toList());
  }

  Future<void> deleteObjectKeys(List<String> keys) async {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    final object = selectedObject;
    final revision = listingRevision;
    if (profile == null || bucket == null || keys.isEmpty) {
      return;
    }
    await _runBusy('delete-object', 'Deleting ${keys.length} object(s)...',
        itemCount: keys.length, () async {
      await _guard('Objects', () async {
        final result = await _engineService.deleteObjects(
          engineId: activeEngineId,
          profile: profile,
          bucketName: bucket.name,
          keys: keys,
        );
        final deleted = ObjectSelection.confirmedDeletes(keys, result);
        bannerMessage = result.failureCount > 0
            ? 'Deleted ${result.successCount}; ${result.failureCount} failed. ${result.failures.map((f) => '${f.target}: ${f.message}').join('; ')}'
            : deleted.length != keys.length
                ? 'Delete outcome could not be confirmed. Refresh before retrying.'
                : 'Deleted ${result.successCount} objects.';
        _addEvent(
          level: 'INFO',
          category: 'Objects',
          message:
              'Delete request completed with ${result.successCount} successes and ${result.failureCount} failures.',
          includeSelectionContext: true,
          objectKey: object?.key,
          source: 'object-browser',
        );
        if (revision != listingRevision ||
            !sameStorageTarget(profile, selectedProfile) ||
            selectedBucket?.name != bucket.name) {
          return;
        }
        objects =
            objects.where((entry) => !deleted.contains(entry.key)).toList();
        objectSelection.removeAll(deleted);
        if (deleted.contains(selectedObject?.key)) {
          selectedObject = null;
          selectedObjectPreview = null;
        }
        await _loadSelectionArtifacts();
      });
    });
  }

  UploadTarget? captureUploadTarget() {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (profile == null || bucket == null) return null;
    return UploadTarget(
      engineId: activeEngineId,
      profile: profile,
      bucketName: bucket.name,
      prefix: currentPrefix,
      listAll: listAllKeys,
    );
  }

  Future<void> startSampleUpload(
    List<String> filePaths, {
    UploadTarget? target,
    Map<String, String> objectKeyByPath = const <String, String>{},
  }) async {
    final uploadTarget = target ?? captureUploadTarget();
    if (uploadTarget == null || filePaths.isEmpty) {
      return;
    }
    final profile = uploadTarget.profile;
    final liveProfile =
        profiles.where((item) => item.id == profile.id).firstOrNull;
    if (target != null &&
        (liveProfile == null ||
            !sameStorageTarget(liveProfile, profile) ||
            liveProfile.uploadEncryption != profile.uploadEncryption ||
            !listEquals(liveProfile.clientEncryptionRules,
                profile.clientEncryptionRules))) {
      showBannerMessage(
          'The upload connection changed. Select the files again.',
          severity: BannerSeverity.warning);
      return;
    }
    final bucket = uploadTarget.bucketName;
    final requestEngine = uploadTarget.engineId;
    final requestPrefix = uploadTarget.prefix;
    final route = _route(profile.id, bucket, requestEngine);
    await _runPreparingTransfer(
        TransferStatusDirection.upload, filePaths.length, () async {
      await _guard('Transfers', () async {
        // Engines may read a name differently from how it is matched here.
        for (final path in filePaths) {
          ActionScope.current?.check();
          final name = objectKeyByPath[path] ?? p.basename(path);
          if (vaultTargetIsAmbiguous(
              profile.clientEncryptionRules, bucket, '$requestPrefix$name',
              uploadPrefix: requestPrefix, uploadName: name)) {
            throw const FormatException(vaultAmbiguousTarget);
          }
        }
        final vaultUpload = filePaths.any(
          (path) =>
              matchingClientEncryptionRule(
                profile.clientEncryptionRules,
                bucket,
                '$requestPrefix${objectKeyByPath[path] ?? p.basename(path)}',
              ) !=
              null,
        );
        if (vaultUpload) {
          for (final path in filePaths) {
            ActionScope.current?.check();
            final rule = matchingClientEncryptionRule(
                profile.clientEncryptionRules,
                bucket,
                '$requestPrefix${objectKeyByPath[path] ?? p.basename(path)}');
            if (rule != null) {
              final nameKeys = await _uploadNameKeys(rule);
              encodeVaultObjectKey(
                  rule: rule,
                  keys: nameKeys,
                  destinationPrefix: requestPrefix,
                  relativeName: objectKeyByPath[path] ?? p.basename(path));
            }
          }
          await _requireClientEncryptionCapability(profile, requestEngine);
        }
        ActionScope.current?.check();
        if (filePaths.length > 1 || vaultUpload) {
          await _startUploadBatch(
              uploadTarget, filePaths, objectKeyByPath, route);
          return;
        }
        final uploadChunkMiB = await _uploadChunkSizeMiB(filePaths);
        final encryption =
            await _effectiveUploadEncryption(profile, requestEngine);
        ActionScope.current?.check();
        final job = await _engineService.startUpload(
          engineId: requestEngine,
          profile: profile,
          encryption: encryption,
          bucketName: bucket,
          prefix: requestPrefix,
          filePaths: filePaths,
          objectKeyByPath: objectKeyByPath,
          multipartThresholdMiB: settings.multipartThresholdMiB,
          multipartChunkMiB: uploadChunkMiB,
        );
        _jobEngineOwners[job.id] = requestEngine;
        _pendingUploadRelists[job.id] = _PendingObjectRelist(
          profileId: profile.id,
          bucketName: bucket,
          prefix: requestPrefix,
          listAll: uploadTarget.listAll,
        );
        _retryTransfers[job.id] = TransferRetry.upload(route, requestPrefix, [
          (
            path: filePaths.single,
            relativePath: objectKeyByPath[filePaths.single]
          )
        ]);
        transferJobs = [job, ...transferJobs];
        _trackTransferJob(job);
        _maybeRelistAfterUpload(job);
        bannerTaskId = job.id;
        bannerMessage = transferBannerMessage(job);
        bannerSeverity =
            const {'failed', 'error', 'unknown'}.contains(job.status)
                ? BannerSeverity.error
                : job.status == 'completed'
                    ? BannerSeverity.success
                    : BannerSeverity.info;
        _addEvent(
          level: 'INFO',
          category: 'Transfers',
          message:
              'Started upload job ${job.id} for ${filePaths.length} file(s) into $bucket with ${settings.dynamicMultipartSizing ? 'dynamic' : 'manual'} $uploadChunkMiB MiB parts.',
          profileId: profile.id,
          bucketName: bucket,
          engineId: requestEngine,
          source: 'task-tray',
        );
      });
    }, engineId: requestEngine);
  }

  Future<int> _uploadChunkSizeMiB(List<String> filePaths) async {
    if (!settings.dynamicMultipartSizing) {
      return MultipartSizing.compliantManualPartSizeMiB(
        settings.multipartChunkMiB,
      );
    }
    var largestFileBytes = 0;
    for (final path in filePaths) {
      final size = await File(path).length();
      largestFileBytes = math.max(largestFileBytes, size);
    }
    return MultipartSizing.recommendedPartSizeMiB(largestFileBytes);
  }

  UploadBatch? _uploadBatch;
  DownloadBatch? _downloadBatch;

  Future<void> _startUploadBatch(UploadTarget target, List<String> paths,
      Map<String, String> keys, RetryRoute route) async {
    final id = 'upload-batch-${DateTime.now().microsecondsSinceEpoch}';
    final profile = target.profile;
    final bucket = target.bucketName;
    final engineId = target.engineId;
    final prefix = target.prefix;
    final failed = <UploadSource>[];
    final unstarted = <UploadSource>[];
    late final UploadBatch batch;
    batch = UploadBatch(
        id: id,
        encryption: await _effectiveUploadEncryption(profile, engineId),
        engine: _engineService,
        engineId: engineId,
        profile: profile,
        bucket: bucket,
        prefix: prefix,
        paths: List.of(paths),
        encodeName: (rule, relative) async => encodeVaultObjectKey(
            rule: rule,
            keys: await _uploadNameKeys(rule),
            destinationPrefix: prefix,
            relativeName: relative),
        objectKeys: Map.of(keys),
        settings: settings,
        onUpdate: (job) {
          if (job.status == 'failed' || job.status == 'cancelled') {
            if (failed.isNotEmpty) {
              _retryTransfers[id] = TransferRetry.upload(route, prefix, failed);
            }
            if (unstarted.isNotEmpty) {
              _unstartedTransfers[id] =
                  TransferRetry.upload(route, prefix, unstarted);
            }
          }
          _jobEngineOwners[job.id] = engineId;
          bannerTaskId = id;
          _replaceTransfer(job);
          _trackTransferJob(job);
        },
        onFile: (index, path, status, message, job) {
          if (status == 'failed' ||
              status == 'error' ||
              status == 'not started') {
            final group = status == 'not started' ? unstarted : failed;
            group.add((path: path, relativePath: batch.objectKeys[path]));
          }
          final targetKey = batch.storedKeyFor(path);
          final nameEncrypted = matchingClientEncryptionRule(
                      profile.clientEncryptionRules, bucket, targetKey)
                  ?.encryptsNames ==
              true;
          _addEvent(
              level: status == 'failed' || status == 'error' ? 'ERROR' : 'INFO',
              category: 'Transfers',
              message: message,
              source: 'upload-file',
              requestId: '$id/file-$index',
              parentRequestId: id,
              profileId: profile.id,
              bucketName: bucket,
              engineId: engineId,
              objectKey: targetKey,
              responseStatus: status,
              traceBody: {
                'file': nameEncrypted ? targetKey : path,
                'status': status,
                if (job != null) 'bytesTransferred': job.bytesTransferred,
                if (job != null) 'partsCompleted': job.partsCompleted,
                if (job != null) 'partsTotal': job.partsTotal
              });
          _notifyBusyLineAppended();
        });
    final scope = ActionScope.current;
    await batch.prepare();
    scope?.check();
    final release = scope?.onCancel(batch.stopQueuedFiles);
    _uploadBatch = batch;
    _pendingUploadRelists[id] = _PendingObjectRelist(
      profileId: profile.id,
      bucketName: bucket,
      prefix: prefix,
      listAll: target.listAll,
    );
    _addEvent(
        level: 'INFO',
        category: 'Transfers',
        source: 'upload-batch',
        requestId: id,
        profileId: profile.id,
        bucketName: bucket,
        engineId: engineId,
        message: 'Upload ${paths.length} files to $bucket',
        responseStatus: 'running');
    try {
      final job = await batch.run();
      _addEvent(
          level: job.status == 'failed' ? 'ERROR' : 'INFO',
          category: 'Transfers',
          source: 'upload-batch',
          requestId: id,
          profileId: profile.id,
          bucketName: bucket,
          engineId: engineId,
          message:
              '${job.label}: ${job.status} · ${job.itemsCompleted}/${job.itemCount} files completed.',
          responseStatus: job.status);
      _maybeRelistAfterUpload(job);
    } finally {
      release?.call();
      _uploadBatch = null;
      notifyListeners();
    }
  }

  Future<void> startSampleDownload({
    String? key,
    bool encryptedCopy = false,
    List<String>? keysOverride,
  }) =>
      _startDownload(
          key: key, encryptedCopy: encryptedCopy, keysOverride: keysOverride);

  Future<void> _startDownload({
    String? key,
    required bool encryptedCopy,
    List<String>? keysOverride,
    DownloadOptions? options,
  }) async {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    final object = selectedObject;
    final keys = keysOverride ??
        (key != null
            ? [key]
            : objectSelection.isEmpty
                ? [if (object != null && !object.isFolder) object.key]
                : objectSelection.keys.toList());
    if (profile == null || bucket == null || keys.isEmpty) {
      return;
    }
    await _runPreparingTransfer(TransferStatusDirection.download, keys.length,
        () async {
      await _guard('Transfers', () async {
        final retryEngine = activeEngineId;
        final route = _route(profile.id, bucket.name, retryEngine);
        final destination = options ??
            (
              path: settings.downloadPath,
              conflict: AppPlatform.isMobile
                  ? 'keepBoth'
                  : settings.downloadConflictPolicy,
              threshold: settings.multipartThresholdMiB,
              chunk: settings.multipartChunkMiB,
            );
        final hasClientObjects = !encryptedCopy &&
            keys.any(
              (downloadKey) =>
                  clientRuleFor(
                        downloadKey,
                        profile: profile,
                        bucket: bucket.name,
                      ) !=
                      null &&
                  downloadKey.endsWith('.age'),
            );
        if (hasClientObjects) {
          if (keys.length == 1) {
            await _startClientDownload(
              profile,
              bucket.name,
              keys.single,
              route,
              destination,
            );
          } else {
            await _startClientDownloadBatch(
              profile,
              bucket.name,
              List.of(keys),
              route,
              destination,
            );
          }
          return;
        }
        final plainKeys = keys;
        final groups = await _downloadEncryptionGroups(
          profile,
          bucket.name,
          plainKeys,
        );
        for (final group in groups) {
          ActionScope.current?.check();
          final retryKeys = List<String>.of(group.keys);
          final downloadEncryption = group.encryption;
          final job = await _engineService.startDownload(
            encryption: downloadEncryption,
            engineId: retryEngine,
            profile: profile,
            bucketName: bucket.name,
            keys: retryKeys,
            destinationPath: destination.path,
            conflictPolicy: destination.conflict,
            multipartThresholdMiB: destination.threshold,
            multipartChunkMiB: destination.chunk,
          );
          _retryTransfers[job.id] = TransferRetry.download(
              route, retryKeys, destination, encryptedCopy);
          transferJobs = [job, ...transferJobs];
          _trackTransferJob(job);
          bannerTaskId = job.id;
          bannerMessage = transferBannerMessage(job);
          bannerSeverity =
              const {'failed', 'error', 'unknown'}.contains(job.status)
                  ? BannerSeverity.error
                  : job.status == 'completed'
                      ? BannerSeverity.success
                      : BannerSeverity.info;
          final destinationLabel =
              AppPlatform.isMobile ? 'Downloads' : destination.path;
          _addEvent(
            level: 'INFO',
            category: 'Transfers',
            message:
                'Started download job ${job.id} for ${retryKeys.length} object(s) into $destinationLabel.',
            includeSelectionContext: true,
            objectKey: object?.key,
            source: 'task-tray',
          );
          if (ActionScope.current?.isCancelled ?? false) break;
        }
      });
    });
  }

  Future<void> pauseTransfer(String jobId) async {
    await _runTransferControl(jobId, 'pause', () async {
      if (_uploadBatch?.id == jobId) {
        await _uploadBatch!.control('pause');
        return;
      }
      final response = await _engineService.pauseTransfer(
        engineId: _jobEngineOwners[jobId] ?? activeEngineId,
        jobId: jobId,
      );
      if (isTerminalTransfer(_transfers.byId(jobId))) return;
      final job = mergeTransferControl(_transfers.byId(jobId), response);
      _replaceTransfer(job);
      _trackTransferJob(job);
      _addEvent(
        level: 'INFO',
        category: 'Transfers',
        message: 'Paused transfer $jobId.',
        includeSelectionContext: true,
        source: 'task-tray',
      );
      notifyListeners();
    }, doneMessage: 'Transfer paused.');
  }

  Future<void> resumeTransfer(String jobId) async {
    await _runTransferControl(jobId, 'resume', () async {
      if (_uploadBatch?.id == jobId) {
        await _uploadBatch!.control('resume');
        return;
      }
      final response = await _engineService.resumeTransfer(
        engineId: _jobEngineOwners[jobId] ?? activeEngineId,
        jobId: jobId,
      );
      if (isTerminalTransfer(_transfers.byId(jobId))) return;
      final job = mergeTransferControl(_transfers.byId(jobId), response);
      _replaceTransfer(job);
      _addEvent(
        level: 'INFO',
        category: 'Transfers',
        message: 'Resumed transfer $jobId.',
        includeSelectionContext: true,
        source: 'task-tray',
      );
      _trackTransferJob(job);
      notifyListeners();
    }, doneMessage: 'Transfer resumed.');
  }

  Future<void> cancelTransfer(String jobId) async {
    final job = _transfers.byId(jobId);
    if (job != null && _foregroundTransferIds[job.direction] == jobId &&
        _actionScopes.containsKey(_busyTaskIds[job.direction])) {
      cancelForegroundTransfer(job.direction);
      return;
    }
    await _runTransferControl(jobId, 'cancel', () async {
      final response = await _engineService.cancelTransfer(
        engineId: _jobEngineOwners[jobId] ?? activeEngineId,
        jobId: jobId,
      );
      if (isTerminalTransfer(_transfers.byId(jobId))) return;
      final job = mergeTransferControl(_transfers.byId(jobId), response);
      _replaceTransfer(job);
      _addEvent(
        level: 'INFO',
        category: 'Transfers',
        message: 'Transfer $jobId: ${job.status}.',
        includeSelectionContext: true,
        source: 'task-tray',
      );
      _trackTransferJob(job);
      notifyListeners();
    });
  }

  bool canCancelForegroundTransfer(String direction) {
    final scope = _actionScopes[_busyTaskIds[direction]];
    return scope != null && !scope.isCancelled;
  }

  void cancelForegroundTransfer(String direction) {
    final id = _busyTaskIds[direction];
    final scope = _actionScopes[id];
    if (scope == null || scope.isCancelled) return;
    final jobId = _foregroundTransferIds[direction];
    final current = jobId == null ? null : _transfers.byId(jobId);
    if (current != null) {
      final stopping = current.copyWith(
        status: 'cancelling',
        canCancel: false,
        canPause: false,
        canResume: false,
      );
      _replaceTransfer(stopping);
      _trackTransferJob(stopping);
    } else {
      final preparing = id == null ? null : _taskById(id);
      if (preparing != null) {
        _upsertTask(preparing.copyWith(status: 'cancelling', canCancel: false));
      }
      if (bannerTaskId == id) bannerMessage = 'Stopping $direction…';
    }
    scope.cancel();
    notifyListeners();
  }

  /// Pause/resume/cancel. When the banner shows this transfer it stays
  /// attached (indicator and all) instead of switching to a generic action
  /// message, and afterwards reflects the job's own state.
  Future<void> _runTransferControl(
      String jobId, String action, Future<void> Function() operation,
      {String? doneMessage}) async {
    final job = _transfers.byId(jobId);
    final follows = bannerTaskId == jobId && job != null;
    final verb = job?.direction == 'download' ? 'download' : 'upload';
    final busyMessage = !follows
        ? switch (action) {
            'pause' => 'Pause transfer',
            'resume' => 'Resume transfer',
            _ => 'Cancel transfer',
          }
        : switch (action) {
            'pause' => 'Pausing $verb…',
            'resume' => 'Resuming $verb…',
            _ => 'Stopping $verb…',
          };
    ActionScope? control;
    await _runBusy('control-$jobId', busyMessage, () async {
      control = ActionScope.current;
      await _guard('Transfers', () async {
        try {
          await operation();
        } catch (_) {
          // A terminal update may have won the race with a control request.
          if (!isTerminalTransfer(_transfers.byId(jobId))) rethrow;
        }
      });
    },
        trackTask: false,
        doneMessage: follows ? (doneMessage ?? busyMessage) : doneMessage,
        keepBannerTaskId: follows ? jobId : null);
    final current = _transfers.byId(jobId);
    if (!follows ||
        current == null ||
        bannerTaskId != jobId ||
        control == null ||
        control!.failure != null ||
        control!.owner != _bannerOwner) {
      return;
    }
    bannerMessage = transferBannerMessage(current);
    bannerSeverity =
        switch (transferStatusPhase(current.status, current.progress, 0)) {
      TransferStatusPhase.failed => BannerSeverity.error,
      TransferStatusPhase.completed => BannerSeverity.success,
      _ => BannerSeverity.info,
    };
    notifyListeners();
  }

  Future<void> cancelToolTask(BrowserTaskRecord task) async {
    if (task.engineJobId == null) {
      return;
    }
    final state = await _engineService.cancelToolExecution(
      engineId: _jobEngineOwners[task.id] ?? activeEngineId,
      jobId: task.engineJobId!,
    );
    final taskLabel = _normalizeToolLabel(task.label);
    if (taskLabel == _normalizeToolLabel(putTestDataState.label)) {
      putTestDataState = state;
    } else if (taskLabel == _normalizeToolLabel(deleteAllState.label)) {
      deleteAllState = state;
    }
    final status = state.running
        ? 'cancelling'
        : state.exitCode == 130
            ? 'cancelled'
            : state.exitCode == 0
                ? 'completed'
                : 'failed';
    _upsertTask(task.copyWith(
        status: status,
        completedAt: state.running ? null : DateTime.now(),
        progress: task.progress,
        outputLines: state.outputLines,
        canCancel: state.cancellable));
    _addEvent(
      level: 'INFO',
      category: 'Tools',
      message: 'Tool ${task.label}: $status.',
      includeSelectionContext: true,
      source: 'task-tray',
    );
    notifyListeners();
  }

  /// iOS may suspend the process after backgrounding. Stop queued files and
  /// cancel in-flight foreground transfers while cleanup can still run.
  void stopForegroundTransfers() {
    var stopped = false;
    for (final action in ['upload', 'download', 'rename-object']) {
      final scope = _actionScopes[_busyTaskIds[action]];
      if (scope != null && !scope.isCancelled) {
        scope.cancel();
        stopped = true;
      }
    }
    if (stopped) {
      bannerMessage =
          'Transfer stopped when the app entered the background. Check Jobs before retrying.';
      notifyListeners();
    }
  }

  Future<void> cancelAction(String actionKey) async {
    final id = _busyTaskIds[actionKey];
    final task = id == null ? null : _taskById(id);
    if (task != null) await cancelTask(task);
  }

  Future<void> cancelTask(BrowserTaskRecord task) async {
    if (const {'upload', 'download'}.contains(task.actionKey) &&
        _busyTaskIds[task.actionKey] == task.id) {
      cancelForegroundTransfer(task.actionKey!);
      return;
    }
    if (task.kind == BrowserTaskKind.transfer) {
      await cancelTransfer(task.id);
      return;
    }
    if (task.kind == BrowserTaskKind.tool &&
        !_actionScopes.containsKey(task.id)) {
      await cancelToolTask(task);
      return;
    }
    if (task.kind == BrowserTaskKind.benchmark) {
      if (benchmarkRun?.id == task.id && task.isRunningLike) {
        await stopBenchmark();
      }
      return;
    }
    final scope = _actionScopes[task.id];
    if (scope != null && !scope.isCancelled) {
      scope.cancel();
      _upsertTask(
          task.copyWith(status: 'cancelling', canCancel: false, outputLines: [
        ...task.outputLines,
        'Cancellation requested. Stopping this action; completed work is retained.'
      ]));
      notifyListeners();
    } else if (scope == null &&
        task.actionKey != null &&
        _isListingActionKey(task.actionKey!)) {
      cancelListing();
    }
  }

  Future<void> generateSelectedPresignedUrl() async {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    final object = selectedObject;
    if (profile == null || bucket == null || object == null) {
      return;
    }
    if (isBusy('presign')) return;
    final engineId = activeEngineId;
    final requestId = ++_presignRequestSequence;
    final selectionId = _selectionArtifactsSequence;
    final expirationMinutes = settings.defaultPresignMinutes;
    bool isCurrent() =>
        requestId == _presignRequestSequence &&
        selectionId == _selectionArtifactsSequence &&
        activeEngineId == engineId &&
        selectedProfile?.id == profile.id &&
        selectedBucket?.name == bucket.name &&
        selectedObject?.key == object.key;
    await _runBusy('presign', 'Generating presigned URL...', () async {
      await _guard('Presign', () async {
        if (_usesCustomerEncryption(profile, bucket.name, object.key)) {
          throw const EngineException(
            code: ErrorCode.unsupportedFeature,
            message:
                'Objects encrypted with a customer key cannot be shared through a presigned URL.',
          );
        }
        final expiration = Duration(minutes: expirationMinutes);
        final String url;
        try {
          url = await _engineService.generatePresignedUrl(
            engineId: engineId,
            profile: profile,
            bucketName: bucket.name,
            key: object.key,
            expiration: expiration,
          );
        } catch (_) {
          if (!isCurrent()) return;
          rethrow;
        }
        if (!isCurrent()) return;
        final bundle = PresignedUrlBundle(
          url: url,
          expirationMinutes: expirationMinutes,
          curlCommand: 'curl -L "$url" -o "${object.name}"',
        );
        selectedObjectDetails = (selectedObjectDetails ??
                ObjectDetails(
                  key: object.key,
                  metadata: const {},
                  headers: const {},
                  tags: const {},
                  debugEvents: const [],
                  apiCalls: const [],
                ))
            .copyWith(presignedUrl: bundle);
        inspectorTab = BrowserInspectorTab.presign;
        bannerMessage = 'Share link ready.';
        _addEvent(
          level: 'INFO',
          category: 'Presign',
          message:
              'Generated presigned URL for ${object.key} with $expirationMinutes minute expiration.',
          includeSelectionContext: true,
          objectKey: object.key,
          source: 'presign',
        );
      });
    });
  }

  Future<void> refreshSelectedObjectPreview() async {
    final object = selectedObject;
    if (object == null) {
      selectedObjectPreview = null;
      notifyListeners();
      return;
    }
    _primeSelectedObjectPreview(object);
  }

  /// Older engine bridges (notably Android) report tool labels with a `.py`
  /// suffix ('put-testdata.py'); normalize so matching tolerates both forms.
  String _normalizeToolLabel(String label) =>
      label.endsWith('.py') ? label.substring(0, label.length - 3) : label;

  ToolExecutionState _failToolState(
    ToolExecutionState state,
    Object error,
  ) {
    final message = error is EngineException
        ? '${error.code.name}: ${error.message}'
        : error.toString();
    return state.copyWith(
      running: false,
      exitCode: 1,
      lastStatus: message,
      cancellable: false,
    );
  }

  void _failToolTask(String taskId, ToolExecutionState state) {
    final task = _taskById(taskId);
    if (task == null) {
      return;
    }
    _upsertTask(
      task.copyWith(
        status: 'failed',
        completedAt: DateTime.now(),
        progress: 1,
        outputLines: state.outputLines,
        canCancel: false,
      ),
    );
  }

  Future<void> runPutTestDataTool() async {
    if (!profileCapability('tools')) {
      bannerMessage = profileCapabilityReason('tools');
      bannerSeverity = BannerSeverity.warning;
      notifyListeners();
      return;
    }
    final profile = selectedProfile;
    if (profile == null) {
      return;
    }
    final refusal = _vaultGeneratedDataRefusal(
        profile, testDataConfig.bucketName.trim(), testDataConfig.prefix,
        benchmark: false);
    if (refusal != null) {
      bannerMessage = refusal;
      bannerSeverity = BannerSeverity.warning;
      notifyListeners();
      return;
    }
    final taskId = _nextTaskId('put-testdata');
    final scope = ActionScope(engineId: activeEngineId);
    if (ActionScope.current == null) _bannerOwner = scope.owner;
    _actionScopes[taskId] = scope;
    _jobEngineOwners[taskId] = activeEngineId;
    await scope.run(() => _guard('Tools', () async {
          putTestDataState = putTestDataState.copyWith(running: true);
          _upsertTask(
            BrowserTaskRecord(
              id: taskId,
              engineJobId: putTestDataState.jobId,
              kind: BrowserTaskKind.tool,
              label: 'put-testdata',
              status: 'running',
              startedAt: DateTime.now(),
              progress: 0,
              profileId: profile.id,
              bucketName: selectedBucket?.name ?? testDataConfig.bucketName,
              canCancel: true,
              outputLines: putTestDataState.outputLines,
            ),
          );
          notifyListeners();
          try {
            putTestDataState = await _engineService.runPutTestData(
              engineId: activeEngineId,
              profile: profile,
              config: testDataConfig,
              encryption: await _effectiveUploadEncryption(
                profile,
                activeEngineId,
              ),
            );
          } on ListingCancelled {
            final current = _taskById(taskId)!;
            putTestDataState = putTestDataState.copyWith(
                running: false,
                cancellable: false,
                lastStatus: scope.outcomeUnknown
                    ? 'Stopped; remote outcome unknown.'
                    : 'Cancelled.');
            _upsertTask(current.copyWith(
                status: scope.outcomeUnknown ? 'unknown' : 'cancelled',
                canCancel: false,
                completedAt: DateTime.now(),
                outputLines: [
                  ...current.outputLines,
                  putTestDataState.lastStatus
                ]));
            notifyListeners();
            rethrow;
          } catch (error) {
            putTestDataState = _failToolState(putTestDataState, error);
            _failToolTask(taskId, putTestDataState);
            notifyListeners();
            // Rethrow so _guard still surfaces the error banner and event.
            rethrow;
          }
          bannerMessage = putTestDataState.lastStatus;
          _upsertTask(
            _taskById(taskId)!.copyWith(
              status: (putTestDataState.exitCode == null ||
                      putTestDataState.exitCode == 0)
                  ? 'completed'
                  : 'failed',
              completedAt: DateTime.now(),
              progress: 1,
              outputLines: putTestDataState.outputLines,
              canCancel: putTestDataState.cancellable,
            ),
          );
          _addEvent(
            level: 'INFO',
            category: 'Tools',
            message: putTestDataState.lastStatus,
            includeSelectionContext: true,
            source: 'task-tray',
          );
          notifyListeners();
        }));
    _actionScopes.remove(taskId);
    scope.dispose();
  }

  Future<void> runDeleteAllTool() async {
    if (!profileCapability('tools')) {
      bannerMessage = profileCapabilityReason('tools');
      bannerSeverity = BannerSeverity.warning;
      notifyListeners();
      return;
    }
    final profile = selectedProfile;
    if (profile == null || deleteAllState.running) {
      return;
    }
    final taskId = _nextTaskId('delete-all');
    final scope = ActionScope(engineId: activeEngineId);
    if (ActionScope.current == null) _bannerOwner = scope.owner;
    _actionScopes[taskId] = scope;
    _jobEngineOwners[taskId] = activeEngineId;
    await scope.run(() => _guard('Tools', () async {
          deleteAllState = deleteAllState.copyWith(running: true);
          _upsertTask(
            BrowserTaskRecord(
              id: taskId,
              engineJobId: deleteAllState.jobId,
              kind: BrowserTaskKind.tool,
              label: 'delete-all',
              status: 'running',
              startedAt: DateTime.now(),
              progress: 0,
              profileId: profile.id,
              bucketName: selectedBucket?.name ?? deleteAllConfig.bucketName,
              canCancel: true,
              outputLines: deleteAllState.outputLines,
            ),
          );
          notifyListeners();
          try {
            deleteAllState = await _engineService.runDeleteAll(
              engineId: activeEngineId,
              profile: profile,
              config: deleteAllConfig,
            );
          } on ListingCancelled {
            final current = _taskById(taskId)!;
            deleteAllState = deleteAllState.copyWith(
                running: false,
                cancellable: false,
                lastStatus: scope.outcomeUnknown
                    ? 'Stopped; remote outcome unknown.'
                    : 'Cancelled.');
            _upsertTask(current.copyWith(
                status: scope.outcomeUnknown ? 'unknown' : 'cancelled',
                canCancel: false,
                completedAt: DateTime.now(),
                outputLines: [
                  ...current.outputLines,
                  deleteAllState.lastStatus
                ]));
            notifyListeners();
            rethrow;
          } catch (error) {
            deleteAllState = _failToolState(deleteAllState, error);
            _failToolTask(taskId, deleteAllState);
            notifyListeners();
            // Rethrow so _guard still surfaces the error banner and event.
            rethrow;
          }
          bannerMessage = deleteAllState.lastStatus;
          _upsertTask(
            _taskById(taskId)!.copyWith(
              status: (deleteAllState.exitCode == null ||
                      deleteAllState.exitCode == 0)
                  ? 'completed'
                  : 'failed',
              completedAt: DateTime.now(),
              progress: 1,
              outputLines: deleteAllState.outputLines,
              canCancel: deleteAllState.cancellable,
            ),
          );
          _addEvent(
            level: 'INFO',
            category: 'Tools',
            message: deleteAllState.lastStatus,
            includeSelectionContext: true,
            source: 'task-tray',
          );
          notifyListeners();
        }));
    _actionScopes.remove(taskId);
    scope.dispose();
  }

  Future<void> startBenchmark() async {
    if (!profileCapability('benchmark')) {
      bannerMessage = profileCapabilityReason('benchmark');
      bannerSeverity = BannerSeverity.warning;
      notifyListeners();
      return;
    }
    if (benchmarkRun != null &&
        {'starting', 'running', 'pausing', 'paused', 'resuming', 'stopping'}
            .contains(benchmarkRun!.status)) {
      bannerMessage =
          'Stop or finish the active benchmark before starting another run.';
      notifyListeners();
      return;
    }
    final profile = selectedProfile;
    if (profile == null) {
      _addEvent(
        level: 'WARN',
        category: 'Benchmark',
        message: 'Benchmark start requested without a selected profile.',
        source: 'benchmark',
      );
      return;
    }
    if (benchmarkDraft.bucketName.trim().isEmpty) {
      bannerMessage = 'Select a benchmark bucket before starting the run.';
      _addEvent(
        level: 'WARN',
        category: 'Benchmark',
        message: 'Benchmark start requested without a bucket selection.',
        profileId: profile.id,
        source: 'benchmark',
      );
      notifyListeners();
      return;
    }
    final refusal = _vaultGeneratedDataRefusal(
        profile, benchmarkDraft.bucketName.trim(), benchmarkDraft.prefix,
        benchmark: true);
    if (refusal != null) {
      bannerMessage = refusal;
      bannerSeverity = BannerSeverity.warning;
      notifyListeners();
      return;
    }
    if (isBusy('benchmark-start')) {
      return;
    }

    final optimisticId = 'pending-${DateTime.now().millisecondsSinceEpoch}';
    final optimisticConfig = benchmarkDraft.copyWith(
      profileId: profile.id,
      engineId: activeEngineId,
    );
    final optimisticRun = BenchmarkRun(
      id: optimisticId,
      config: optimisticConfig,
      status: 'starting',
      processedCount: 0,
      startedAt: DateTime.now(),
      averageLatencyMs: 0,
      throughputOpsPerSecond: 0,
      liveLog: const <String>[],
    );
    benchmarkRun = optimisticRun;
    selectedBenchmarkRunId = optimisticId;
    _upsertBenchmarkHistory(optimisticRun);
    notifyListeners();

    await _runBusy(
      'benchmark-start',
      'Starting benchmark…',
      () async {
        await _guard('Benchmark', () async {
          final run = await _engineService.startBenchmark(
            config: optimisticConfig,
            profile: profile,
          );
          benchmarkRun = run;
          selectedBenchmarkRunId = run.id;
          benchmarkHistory = [
            run,
            ...benchmarkHistory.where(
              (item) => item.id != run.id && item.id != optimisticId,
            )
          ];
          _trackBenchmarkRun(run, profileId: profile.id);
          bannerMessage = 'Started benchmark ${run.id}.';
          _addEvent(
            level: 'INFO',
            category: 'Benchmark',
            message:
                'Started benchmark ${run.id} with engine $activeEngineId against profile ${profile.name}.',
            includeSelectionContext: true,
            source: 'task-tray',
          );
          notifyListeners();
        });
        if (benchmarkRun?.id == optimisticId) {
          benchmarkRun = null;
          benchmarkHistory = benchmarkHistory
              .where((item) => item.id != optimisticId)
              .toList();
          if (selectedBenchmarkRunId == optimisticId) {
            selectedBenchmarkRunId = null;
          }
          notifyListeners();
        }
      },
      trackTask: false,
    );
  }

  /// Inserts or replaces [run] at the head of [benchmarkHistory], keyed by id.
  void _upsertBenchmarkHistory(BenchmarkRun run) {
    benchmarkHistory = [
      run,
      ...benchmarkHistory.where((item) => item.id != run.id),
    ];
  }

  Future<void> pollBenchmark() async {
    final run = benchmarkRun;
    if (run == null ||
        _benchmarkPollInFlight ||
        _benchmarkLifecycleActionInFlight) {
      return;
    }
    _benchmarkPollInFlight = true;
    try {
      benchmarkRun = await _engineService.getBenchmarkStatus(run.id);
      _benchmarkPollErrorReported = false;
      _upsertBenchmarkHistory(benchmarkRun!);
      _trackBenchmarkRun(
        benchmarkRun!,
        profileId: benchmarkRun!.config.profileId,
      );
      _addEvent(
        level: 'INFO',
        category: 'Benchmark',
        message:
            'Polled benchmark ${run.id}: status=${benchmarkRun!.status}, processed=${benchmarkRun!.processedCount}.',
        includeSelectionContext: true,
        source: 'benchmark',
      );
      notifyListeners();
    } catch (error) {
      // Poll runs on a 1s timer; surface the failure once rather than spamming
      // a banner/event every tick. Reset on the next successful poll.
      if (!_benchmarkPollErrorReported) {
        _benchmarkPollErrorReported = true;
        bannerMessage = 'Benchmark status polling failed: $error';
        bannerSeverity = BannerSeverity.error;
        _addEvent(
          level: 'ERROR',
          category: 'Benchmark',
          message: 'Benchmark status polling failed for ${run.id}: $error',
          includeSelectionContext: true,
          source: 'benchmark',
        );
        notifyListeners();
      }
    } finally {
      _benchmarkPollInFlight = false;
    }
  }

  Future<void> pauseBenchmark() async {
    final run = benchmarkRun;
    if (run == null || run.status != 'running') {
      return;
    }
    benchmarkRun = run.copyWith(
      status: 'pausing',
      liveLog: [...run.liveLog, 'Pause requested...'],
    );
    _upsertBenchmarkHistory(benchmarkRun!);
    _showBenchmarkBanner('Pausing benchmark ${run.id}...');
    notifyListeners();
    _benchmarkLifecycleActionInFlight = true;
    try {
      await _guard('Benchmark', () async {
        await _engineService.pauseBenchmark(run.id);
        // Rebuild from the current run rather than the pre-await snapshot so a
        // concurrent poll update is not clobbered.
        benchmarkRun = (benchmarkRun ?? run).copyWith(status: 'paused');
        _upsertBenchmarkHistory(benchmarkRun!);
        _addEvent(
          level: 'INFO',
          category: 'Benchmark',
          message: 'Paused benchmark ${run.id}.',
          includeSelectionContext: true,
          source: 'benchmark',
        );
        notifyListeners();
      });
    } finally {
      _benchmarkLifecycleActionInFlight = false;
    }
    await pollBenchmark();
  }

  Future<void> resumeBenchmark() async {
    final run = benchmarkRun;
    if (run == null || run.status != 'paused') {
      return;
    }
    // A vault rule may have been added while the run was paused.
    final owner =
        profiles.where((p) => p.id == run.config.profileId).firstOrNull ??
            selectedProfile;
    final refusal = owner == null
        ? null
        : _vaultGeneratedDataRefusal(
            owner, run.config.bucketName.trim(), run.config.prefix,
            benchmark: true);
    if (refusal != null) {
      bannerMessage = refusal;
      bannerSeverity = BannerSeverity.warning;
      notifyListeners();
      return;
    }
    benchmarkRun = run.copyWith(
      status: 'resuming',
      liveLog: [...run.liveLog, 'Resume requested...'],
    );
    _upsertBenchmarkHistory(benchmarkRun!);
    _showBenchmarkBanner('Resuming benchmark ${run.id}...');
    notifyListeners();
    _benchmarkLifecycleActionInFlight = true;
    try {
      await _guard('Benchmark', () async {
        await _engineService.resumeBenchmark(run.id);
        benchmarkRun = (benchmarkRun ?? run).copyWith(status: 'running');
        _upsertBenchmarkHistory(benchmarkRun!);
        _addEvent(
          level: 'INFO',
          category: 'Benchmark',
          message: 'Resumed benchmark ${run.id}.',
          includeSelectionContext: true,
          source: 'benchmark',
        );
        notifyListeners();
      });
    } finally {
      _benchmarkLifecycleActionInFlight = false;
    }
    await pollBenchmark();
  }

  Future<void> stopBenchmark() async {
    final run = benchmarkRun;
    if (run == null || !const ['running', 'paused'].contains(run.status)) {
      return;
    }
    benchmarkRun = run.copyWith(
      status: 'stopping',
      liveLog: [...run.liveLog, 'Stop requested...'],
    );
    _upsertBenchmarkHistory(benchmarkRun!);
    _showBenchmarkBanner('Stopping benchmark ${run.id}...');
    notifyListeners();
    _benchmarkLifecycleActionInFlight = true;
    try {
      await _guard('Benchmark', () async {
        await _engineService.stopBenchmark(run.id);
        benchmarkRun = (benchmarkRun ?? run).copyWith(
          status: 'stopped',
          completedAt: DateTime.now(),
        );
        _upsertBenchmarkHistory(benchmarkRun!);
        _addEvent(
          level: 'INFO',
          category: 'Benchmark',
          message: 'Stopped benchmark ${run.id}.',
          includeSelectionContext: true,
          source: 'benchmark',
        );
        notifyListeners();
      });
    } finally {
      _benchmarkLifecycleActionInFlight = false;
    }
    await pollBenchmark();
  }

  void _syncPerformanceOptions() {
    final service = _engineService;
    if (service is PerformanceOptionsRegistrant) {
      (service as PerformanceOptionsRegistrant)
          .configurePerformance(settings.performance);
    }
  }

  Future<bool> updateSettings(AppSettings value) async {
    final previous = settings;
    settings = value;
    if (jsonEncode(previous.keyFileSync?.toJson()) !=
        jsonEncode(value.keyFileSync?.toJson())) {
      _keyFileSync?.dispose();
      _keyFileSync = null;
      _ensureKeyFileSync();
    }
    _syncPerformanceOptions();
    _syncDiagnosticsOptions();
    if (previous.transferConcurrency != value.transferConcurrency) {
      _requestedBenchmarkWorkers = null;
    }
    benchmarkDraft = benchmarkDraft.copyWith(
      concurrentThreads:
          previous.transferConcurrency != value.transferConcurrency
              ? value.transferConcurrency
                  .clamp(1, BenchmarkConfig.workerLimit(activeEngineId))
              : null,
      connectTimeoutSeconds:
          previous.connectTimeoutSeconds != value.connectTimeoutSeconds
              ? value.connectTimeoutSeconds
              : null,
      readTimeoutSeconds:
          previous.readTimeoutSeconds != value.readTimeoutSeconds
              ? value.readTimeoutSeconds
              : null,
      maxAttempts:
          previous.safeRetries != value.safeRetries ? value.safeRetries : null,
      maxPoolConnections:
          previous.maxPoolConnections != value.maxPoolConnections
              ? value.maxPoolConnections
              : null,
      dataCacheMb: previous.benchmarkDataCacheMb != value.benchmarkDataCacheMb
          ? value.benchmarkDataCacheMb.clamp(0, BenchmarkConfig.maxCacheMiB)
          : null,
      csvOutputPath: previous.tempPath != value.tempPath
          ? '${value.tempPath}${Platform.pathSeparator}benchmark-results.csv'
          : null,
      jsonOutputPath: previous.tempPath != value.tempPath
          ? '${value.tempPath}${Platform.pathSeparator}benchmark-results.json'
          : null,
      debugMode: previous.benchmarkDebugMode != value.benchmarkDebugMode
          ? value.benchmarkDebugMode
          : null,
      logFilePath: previous.benchmarkLogPath != value.benchmarkLogPath
          ? value.benchmarkLogPath
          : null,
    );
    _addEvent(
      level: 'INFO',
      category: 'Settings',
      message: 'Updated application settings.',
      source: 'settings',
    );
    final persisted = await _persistState();
    notifyListeners();
    return persisted;
  }

  void updateProfile(EndpointProfile profile) {
    _retireRetries(profile.id);
    profile = normalizeEndpointProfile(profile);
    if (!profiles.contains(profile)) {
      persistenceState.recordProfile(profile.id, false);
    }
    final updatedExisting = profiles.any((item) => item.id == profile.id);
    profiles = updatedExisting
        ? profiles
            .map((item) => item.id == profile.id ? profile : item)
            .toList()
        : [...profiles, profile];
    if (settings.keyFileSync?.profileId == profile.id) {
      _keyFileSync?.dispose();
      _keyFileSync = null;
      _ensureKeyFileSync();
    }
    if (selectedProfile?.id == profile.id) {
      if (!sameStorageTarget(profile, selectedProfile)) {
        _changeConnection(profile);
      }
      selectedProfile = profile;
      testDataConfig = testDataConfig.copyWith(
        endpointUrl: profile.endpointUrl,
        accessKey: profile.accessKey,
        secretKey: profile.secretKey,
      );
      deleteAllConfig = deleteAllConfig.copyWith(
        endpointUrl: profile.endpointUrl,
        accessKey: profile.accessKey,
        secretKey: profile.secretKey,
      );
      benchmarkDraft = benchmarkDraft.copyWith(profileId: profile.id);
    }
    notifyListeners();
  }

  Future<void> testProfileById(String profileId) =>
      testProfileDraft(profiles.firstWhere((item) => item.id == profileId));

  bool supportsProfile(EndpointProfile profile, {String? engineId}) {
    final engine = engineId ?? activeEngineId;
    if (profile.endpointType.isGoogleCloudStorage) {
      if (AppPlatform.isMobile) return false;
      final descriptor = engines.where((item) => item.id == engine).firstOrNull;
      if (descriptor?.desktopSupported == false) return false;
      if (descriptor?.endpointTypes != null) {
        return descriptor!.endpointTypes!.contains(profile.endpointType.name);
      }
      return const {'python', 'go'}.contains(engine);
    }
    if (AppPlatform.isMobile && engine == 'rust-raw') {
      return false;
    }
    if (engine == 'rust-raw' && profile.connection.authMode != 'static') {
      return false;
    }
    if (AppPlatform.isMobile &&
        !const {'static', 'azureSas'}.contains(profile.connection.authMode)) {
      return false;
    }
    if (profile.endpointType != EndpointProfileType.azureBlob) return true;
    return AppPlatform.isMobile || const {'python', 'go'}.contains(engine);
  }

  String profileSupportReason(EndpointProfile profile) {
    if (activeEngineId == 'rust-raw' &&
        !AppPlatform.isMobile &&
        profile.connection.authMode != 'static' &&
        (profile.endpointType == EndpointProfileType.s3Compatible ||
            profile.endpointType == EndpointProfileType.awsS3)) {
      return 'Rust Raw HTTP Engine requires an access key and secret key.';
    }
    final engine =
        engines.where((item) => item.id == activeEngineId).firstOrNull;
    return profile.endpointType.isGoogleCloudStorage &&
            (AppPlatform.isMobile ||
                (engine?.desktopSupported == false &&
                    engine?.mobileSupported == true))
        ? 'Google Cloud Storage profiles are available on desktop in this version'
        : '${profile.endpointType.displayLabel} requires a compatible desktop engine (Python or Go).';
  }

  /// Honor reported capabilities; native GCS defaults conservatively when an
  /// older engine omits a descriptor. Existing S3/Azure behavior is unchanged.
  bool profileCapability(String key) {
    if (selectedProfile?.endpointType.isGoogleCloudStorage != true) return true;
    final capability = capabilities
        .where((item) =>
            item.key == key ||
            (key == 'tools' && item.key == 'tools.bulk-delete'))
        .firstOrNull;
    if (capability != null) {
      return capability.state == CapabilityState.supported;
    }
    if (const {
      'bucket.browse',
      'bucket.versioning',
      'bucket.admin_mutation',
    }.contains(key)) {
      return true;
    }
    return !key.startsWith('bucket.') &&
        !key.startsWith('object.encryption.') &&
        !const {
          'storage.admin',
          'benchmark',
          'tools',
          'object.tags',
        }.contains(key);
  }

  String profileCapabilityReason(String key) =>
      capabilities.where((item) => item.key == key).firstOrNull?.reason ??
      '${selectedProfile?.endpointType.displayLabel ?? 'This profile'} does not support this feature in this version.';

  bool _blockUnsupportedProfile(EndpointProfile profile) {
    if (!profile.endpointType.isGoogleCloudStorage ||
        supportsProfile(profile)) {
      return false;
    }
    bannerMessage = profileSupportReason(profile);
    bannerSeverity = BannerSeverity.warning;
    notifyListeners();
    return true;
  }

  Future<void> testProfileDraft(EndpointProfile draft) async {
    final profile = normalizeEndpointProfile(draft);
    if (_blockUnsupportedProfile(profile)) return;
    final engine = activeEngineId;
    await _runBusy('test-profile-${profile.id}', 'Testing ${profile.name}...',
        () async {
      await _guard('Profiles', () async {
        final scope = ActionScope.current;
        Future<T> read<T>(Future<T> request) =>
            scope == null ? request : scope.wait(request);
        await read(
            _engineService.testProfile(engineId: engine, profile: profile));
        final found = await read(
            _engineService.listBuckets(engineId: engine, profile: profile));
        scope?.check();
        bannerMessage =
            'Connection test succeeded: ${found.length} bucket(s). Draft was not saved or activated.';
        bannerSeverity = BannerSeverity.success;
      });
    }, doneMessage: 'Connection to ${profile.name} succeeded.');
  }

  Future<bool> saveProfile(EndpointProfile profile) async {
    profile = normalizeEndpointProfile(profile);
    final previous = profiles.where((p) => p.id == profile.id).firstOrNull;
    if (listEquals(previous?.clientEncryptionRules ?? const [],
        profile.clientEncryptionRules)) {
      return _saveProfile(profile);
    }
    return _saveVaultRules(profile);
  }

  /// Used by the vault editors even when retrying a session-only save.
  Future<bool> saveVaultRules(EndpointProfile profile) =>
      _saveVaultRules(normalizeEndpointProfile(profile));

  Future<bool> _saveVaultRules(EndpointProfile profile) async {
    final actionKey = 'vault-rules-${profile.id}';
    var persisted = false;
    await _runBusy(actionKey, 'Saving vault rules…', () async {
      persisted = await _saveProfile(profile, showBanner: false);
      if (_bannerActivity?.actionKey != actionKey) return;
      if (persisted) {
        bannerMessage = 'Vault rules saved.';
      } else {
        _showProfileSaveBanner(profile, persisted);
      }
    }, trackTask: false);
    return persisted;
  }

  Future<bool> _saveProfile(EndpointProfile profile,
      {bool showBanner = true}) async {
    final previous = profiles.where((p) => p.id == profile.id).firstOrNull;
    if (previous != null) _rebaseDraftEncryption(previous, profile);
    updateProfile(profile);
    if (selectedProfile == null) {
      selectedProfile = profile;
      benchmarkDraft = benchmarkDraft.copyWith(profileId: profile.id);
      testDataConfig = testDataConfig.copyWith(
        endpointUrl: profile.endpointUrl,
        accessKey: profile.accessKey,
        secretKey: profile.secretKey,
      );
      deleteAllConfig = deleteAllConfig.copyWith(
        endpointUrl: profile.endpointUrl,
        accessKey: profile.accessKey,
        secretKey: profile.secretKey,
      );
    }
    final persisted = await _persistState(
      allowCredentialStoreRecovery: true,
      explicitProfileIds: {profile.id},
    );
    if (persisted) {
      _credentialStoreError = null;
      _ensureKeyFileSync();
    }
    _lastProfileSaveSucceeded = persisted;
    persistenceState.recordProfile(profile.id, persisted);
    _addEvent(
        level: persisted ? 'INFO' : 'ERROR',
        category: 'Profiles',
        message: persisted
            ? 'Saved endpoint profile ${profile.name}.'
            : 'Profile ${profile.name} is session-only: secure persistence failed.',
        profileId: profile.id,
        source: 'profiles');
    if (showBanner) _showProfileSaveBanner(profile, persisted);
    notifyListeners();
    return persisted;
  }

  void _showProfileSaveBanner(EndpointProfile profile, bool persisted) {
    bannerMessage = persisted
        ? 'Saved endpoint profile ${profile.name}.'
        : _credentialStoreError ??
            'Profile is available for this session, but its credentials could not be saved securely.';
    bannerSeverity =
        persisted ? BannerSeverity.success : BannerSeverity.warning;
  }

  /// Encryption can be saved from the bucket dialog and Settings → Encryption
  /// while the Connections editor holds an unsaved draft of the same profile.
  /// Carry the saved encryption into that draft unless the draft edited the
  /// same field, so saving the draft later cannot silently turn it off.
  void _rebaseDraftEncryption(EndpointProfile before, EndpointProfile after) {
    EndpointProfile rebase(EndpointProfile value) => value.copyWith(
          uploadEncryption: value.uploadEncryption == before.uploadEncryption
              ? after.uploadEncryption
              : value.uploadEncryption,
          clientEncryptionRules: listEquals(
                  value.clientEncryptionRules, before.clientEncryptionRules)
              ? after.clientEncryptionRules
              : value.clientEncryptionRules,
        );
    final draft = profileDrafts[after.id];
    if (draft != null) profileDrafts[after.id] = rebase(draft);
    final base = profileDraftBases[after.id];
    if (base != null) profileDraftBases[after.id] = rebase(base);
  }

  Future<void> deleteProfile(String profileId) async {
    _retireRetries(profileId);
    profileDrafts.remove(profileId);
    profileDraftBases.remove(profileId);
    invalidProfileDrafts.remove(profileId);
    profiles = profiles.where((item) => item.id != profileId).toList();
    if (settings.keyFileSync?.profileId == profileId) {
      _keyFileSync?.dispose();
      _keyFileSync = null;
    }
    if (selectedProfile?.id == profileId) {
      _changeConnection(profiles.isEmpty ? null : profiles.first);
      buckets = const [];
      objects = const [];
      versions = const [];
      capabilities = const [];
      selectedBucket = null;
      selectedObject = null;
      selectedObjectDetails = null;
      selectedObjectPreview = null;
      currentPrefix = '';
      _syncObjectFilterWithPrefix();
      if (selectedProfile != null) {
        await refreshCapabilities();
        await refreshBuckets();
      }
    }
    if (settings.defaultProfileId == profileId) {
      settings = settings.copyWith(
        defaultProfileId: profiles.isEmpty ? '' : profiles.first.id,
      );
    }
    bannerMessage = 'Removed endpoint profile from this session.';
    _addEvent(
      level: 'INFO',
      category: 'Profiles',
      message: 'Deleted endpoint profile $profileId.',
      profileId: profileId,
      source: 'profiles',
    );
    final saved = await _persistState();
    bannerMessage = saved
        ? 'Deleted endpoint profile.'
        : 'Profile removed for this session; deletion could not be saved.';
    bannerSeverity = saved ? BannerSeverity.success : BannerSeverity.warning;
    notifyListeners();
  }

  Future<void> setDefaultEngine(String engineId) async {
    settings = settings.copyWith(defaultEngineId: engineId);
    _addEvent(
      level: 'INFO',
      category: 'Engine',
      message: 'Updated default engine to $engineId.',
      source: 'engine',
    );
    await _persistState();
    notifyListeners();
  }

  Future<void> setDefaultProfile(String profileId) async {
    final profile = profiles.firstWhere((item) => item.id == profileId);
    settings = settings.copyWith(defaultProfileId: profile.id);
    _addEvent(
      level: 'INFO',
      category: 'Profiles',
      message: 'Updated default endpoint to ${profile.name}.',
      profileId: profile.id,
      source: 'profiles',
    );
    await _persistState();
    notifyListeners();
  }

  Future<void> addSampleProfile() async {
    final profile = EndpointProfile(
      id: 'profile-${profiles.length + 1}',
      name: 'New Profile ${profiles.length + 1}',
      endpointUrl: '',
      region: '',
      accessKey: '',
      secretKey: '',
      pathStyle: true,
      verifyTls: true,
      endpointType: EndpointProfileType.s3Compatible,
      notes: '',
    );
    profiles = [...profiles, profile];
    if (selectedProfile == null) {
      selectedProfile = profile;
      benchmarkDraft = benchmarkDraft.copyWith(profileId: profile.id);
    }
    bannerMessage =
        'Created a new endpoint profile. Fill in the connection details and save it.';
    _addEvent(
      level: 'INFO',
      category: 'Profiles',
      message: 'Created new endpoint profile ${profile.name}.',
      profileId: profile.id,
      source: 'profiles',
    );
    await _persistState();
    notifyListeners();
  }

  void updateTestDataConfig(TestDataToolConfig value) {
    testDataConfig = value;
    notifyListeners();
  }

  void updateDeleteAllConfig(DeleteAllToolConfig value) {
    deleteAllConfig = value;
    notifyListeners();
  }

  void updateBenchmarkDraft(BenchmarkConfig value) {
    if (benchmarkDraft.concurrentThreads != value.concurrentThreads) {
      _requestedBenchmarkWorkers = value.concurrentThreads;
    }
    benchmarkDraft = value;
    notifyListeners();
  }

  void clearDiagnostics() {
    selectedObjectDetails = selectedObjectDetails?.copyWith(
      debugEvents: const [],
      apiCalls: const [],
    );
    bannerMessage = 'Events & debug details cleared for the current selection.';
    _addEvent(
      level: 'INFO',
      category: 'EventsAndDebug',
      message: 'Cleared selection diagnostics.',
      includeSelectionContext: true,
      source: 'events-and-debug',
    );
    notifyListeners();
  }

  Future<void> exportDiagnostics() async {
    await _runBusy('export-diagnostics', 'Exporting inspector diagnostics...',
        () async {
      final details = selectedObjectDetails;
      if (details == null) {
        bannerMessage = 'No diagnostics available for export.';
        notifyListeners();
        return;
      }

      final file = await _writeJsonExport(
        prefix: 'diagnostics',
        payload: {
          'profileId': selectedProfile?.id,
          'bucketName': selectedBucket?.name,
          'objectKey': details.key,
          'bucketEvents':
              bucketScopedEvents.map((entry) => entry.toJson()).toList(),
          'metadata': details.metadata,
          'headers': details.headers,
          'tags': details.tags,
          'debugEvents': details.debugEvents
              .map(
                (event) => {
                  'timestamp': event.timestamp.toIso8601String(),
                  'level': event.level,
                  'message': event.message,
                },
              )
              .toList(),
          'apiCalls': details.apiCalls
              .map(
                (call) => {
                  'timestamp': call.timestamp.toIso8601String(),
                  'operation': call.operation,
                  'status': call.status,
                  'latencyMs': call.latencyMs,
                },
              )
              .toList(),
        },
      );

      bannerMessage = 'Events & debug exported to ${file.path}.';
      _addEvent(
        level: 'INFO',
        category: 'EventsAndDebug',
        message: 'Exported diagnostics to ${file.path}.',
        includeSelectionContext: true,
        source: 'events-and-debug',
      );
      notifyListeners();
    });
  }

  Future<void> exportEventLog() async {
    await _runBusy('export-event-log', 'Exporting event log...', () async {
      await Directory(settings.downloadPath).create(recursive: true);
      final file = File(
        '${settings.downloadPath}${Platform.pathSeparator}event-log-${DateTime.now().millisecondsSinceEpoch}.log',
      );
      final lines = eventLog
          .map(
            (entry) =>
                '[${entry.level}] ${entry.timestamp.toIso8601String()} ${entry.category}: ${entry.message}'
                '${entry.profileId == null ? '' : ' [profile=${entry.profileId}]'}'
                '${entry.bucketName == null ? '' : ' [bucket=${entry.bucketName}]'}'
                '${entry.objectKey == null ? '' : ' [object=${entry.objectKey}]'}',
          )
          .join('\n');
      await file.writeAsString(lines);
      bannerMessage = 'Event log exported to ${file.path}.';
      _addEvent(
        level: 'INFO',
        category: 'EventLog',
        message: 'Exported event log to ${file.path}.',
        source: 'event-log',
      );
      notifyListeners();
    });
  }

  Future<void> exportBenchmarkResults(
    String format, {
    BenchmarkRun? run,
  }) async {
    final targetRun = run ?? selectedBenchmarkRun;
    if (targetRun == null) {
      return;
    }
    await _guard('Benchmark', () async {
      final export = await _engineService.exportBenchmarkResults(
        runId: targetRun.id,
        format: format,
      );
      bannerMessage =
          'Benchmark ${targetRun.id} export prepared for ${export.path}.';
      _addEvent(
        level: 'INFO',
        category: 'Benchmark',
        message:
            'Prepared $format export for benchmark ${targetRun.id} to ${export.path}.',
        source: 'benchmark',
      );
      notifyListeners();
    });
  }

  Future<File?> exportProfilesToPath(String path) async {
    final repository = _appStateRepository;
    if (repository == null) {
      return null;
    }
    final file =
        await repository.exportProfiles(profiles: profiles, path: path);
    bannerMessage = 'Profiles exported to ${file.path}.';
    _addEvent(
      level: 'INFO',
      category: 'Profiles',
      message: 'Exported ${profiles.length} profiles to ${file.path}.',
      source: 'profiles',
    );
    notifyListeners();
    return file;
  }

  Future<void> importProfilesFromPath(String path) async {
    final repository = _appStateRepository;
    if (repository == null) {
      return;
    }
    final existingById = <String, EndpointProfile>{
      for (final profile in profiles) profile.id: profile,
    };
    final importedFromFile = await repository.importProfiles(path);
    final importedCredentialCount = importedFromFile
        .where(
          (profile) =>
              profile.accessKey.isNotEmpty ||
              profile.secretKey.isNotEmpty ||
              (profile.sessionToken ?? '').isNotEmpty,
        )
        .length;
    final containsImportedCredentials = importedCredentialCount > 0;
    final importedProfiles =
        importedFromFile.map(normalizeEndpointProfile).map((profile) {
      final existing = existingById[profile.id];
      if (existing == null) return profile;
      return profile.copyWith(
        accessKey:
            profile.accessKey.isEmpty ? existing.accessKey : profile.accessKey,
        secretKey:
            profile.secretKey.isEmpty ? existing.secretKey : profile.secretKey,
        sessionToken: (profile.sessionToken ?? '').isEmpty
            ? existing.sessionToken
            : profile.sessionToken,
      );
    }).toList();
    final mergedById = <String, EndpointProfile>{
      for (final profile in profiles) profile.id: profile,
      for (final profile in importedProfiles) profile.id: profile,
    };
    for (final profile in importedProfiles) {
      _retireRetries(profile.id);
    }
    profiles = mergedById.values.toList()
      ..sort((left, right) =>
          left.name.toLowerCase().compareTo(right.name.toLowerCase()));
    final currentSelectionId = selectedProfile?.id;
    final nextSelectedId = currentSelectionId != null &&
            profiles.any((profile) => profile.id == currentSelectionId)
        ? currentSelectionId
        : (importedProfiles.isNotEmpty
            ? importedProfiles.first.id
            : (profiles.isEmpty ? null : profiles.first.id));
    final importedSelection = nextSelectedId == null
        ? null
        : profiles.firstWhere((profile) => profile.id == nextSelectedId);
    if (!sameStorageTarget(importedSelection, selectedProfile)) {
      _changeConnection(importedSelection);
    }
    selectedProfile = importedSelection;
    final persisted = await _persistState(
      explicitProfileIds: importedProfiles.map((profile) => profile.id).toSet(),
      allowCredentialStoreRecovery: containsImportedCredentials,
    );
    if (persisted && containsImportedCredentials) {
      _credentialStoreError = null;
    }
    final String importBannerMessage;
    if (persisted) {
      importBannerMessage = containsImportedCredentials
          ? 'Imported ${importedProfiles.length} profiles and securely stored credentials for $importedCredentialCount ${importedCredentialCount == 1 ? 'profile' : 'profiles'}.'
          : 'Imported ${importedProfiles.length} profile definitions. The file contained no credentials.';
    } else if (!containsImportedCredentials && _credentialStoreError != null) {
      importBannerMessage =
          'Imported ${importedProfiles.length} profile definitions for this session, but the file contained no credentials. Import a credential-bearing file or re-enter the keys and save.';
    } else {
      importBannerMessage =
          'Imported ${importedProfiles.length} profiles for this session, but credentials could not be saved securely.';
    }
    _addEvent(
      level: 'INFO',
      category: 'Profiles',
      message: 'Imported ${importedProfiles.length} profiles from $path.',
      source: 'profiles',
    );
    if (selectedProfile != null && _credentialStoreError == null) {
      await refreshCapabilities();
      await refreshBuckets();
    }
    bannerMessage = importBannerMessage;
    notifyListeners();
  }

  void showBannerMessage(
    String message, {
    String category = 'App',
    String source = 'app',
    BannerSeverity severity = BannerSeverity.info,
  }) {
    if (ActionScope.current == null) _bannerOwner = null;
    bannerMessage = message;
    bannerSeverity = severity;
    bannerTaskId = null;
    _bannerActivity = null;
    _addEvent(
      level: severity == BannerSeverity.error
          ? 'ERROR'
          : severity == BannerSeverity.warning
              ? 'WARN'
              : 'INFO',
      category: category,
      message: message,
      source: source,
    );
    notifyListeners();
  }

  Future<void> openPath(
    String path, {
    bool revealInFolder = false,
  }) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      return;
    }
    final file = File(trimmed);
    final directory = Directory(trimmed);
    final exists = file.existsSync() || directory.existsSync();
    if (!exists) {
      showBannerMessage(
        'Path not found: $trimmed',
        category: 'Files',
        source: 'files',
      );
      return;
    }

    try {
      if (!(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
        showBannerMessage(
          'Opening exported files is not available on this platform yet.',
          category: 'Files',
          source: 'files',
        );
        return;
      }

      if (Platform.isWindows) {
        if (revealInFolder && file.existsSync()) {
          await Process.start('explorer.exe', <String>['/select,$trimmed']);
        } else {
          if (directory.existsSync()) {
            await Process.start('explorer.exe', <String>[trimmed]);
          } else {
            await Process.start('cmd.exe', <String>[
              '/c',
              'start',
              '',
              trimmed,
            ]);
          }
        }
      } else if (Platform.isMacOS) {
        if (revealInFolder && file.existsSync()) {
          await Process.start('open', <String>['-R', trimmed]);
        } else {
          await Process.start('open', <String>[trimmed]);
        }
      } else {
        final target = directory.existsSync()
            ? trimmed
            : (revealInFolder ? file.parent.path : trimmed);
        await Process.start('xdg-open', <String>[target]);
      }

      bannerMessage = revealInFolder
          ? 'Opened file location for $trimmed.'
          : 'Opened $trimmed.';
      _addEvent(
        level: 'INFO',
        category: 'Files',
        message: bannerMessage!,
        source: 'files',
      );
      notifyListeners();
    } catch (error) {
      showBannerMessage(
        'Unable to open $trimmed: $error',
        category: 'Files',
        source: 'files',
      );
    }
  }

  void clearBanner() {
    if (ActionScope.current == null) _bannerOwner = null;
    bannerMessage = null;
    bannerTaskId = null;
    notifyListeners();
  }

  void clearEventLog() {
    eventLog = const [];
    notifyListeners();
  }

  late final ObjectQuery _objectQuery = ObjectQuery((error) {
    if (!_invalidFilterDraft) objectFilterError = error;
    notifyListeners();
  });
  bool get filteringObjects => _pendingPrefix || _objectQuery.loading;
  List<ObjectEntry> get visibleObjects => _objectQuery.resolve(
      objects,
      objectFilterMode,
      objectFilterValue,
      objectSortField,
      objectSortDescending,
      visibleKeys: _visibleQueryKeys);

  List<ObjectEntry> get pagedVisibleObjects {
    final results = visibleObjects;
    if (showAllObjects || results.length <= objectPageSize) {
      return results;
    }
    final safePage = objectPage.clamp(1, objectPageCount).toInt();
    final start = (safePage - 1) * objectPageSize;
    final end = (start + objectPageSize).clamp(0, results.length).toInt();
    return results.sublist(start, end);
  }

  int get objectPageCount {
    final count = visibleObjects.length;
    if (count <= objectPageSize) {
      return 1;
    }
    return (count / objectPageSize).ceil();
  }

  int get currentObjectPageStart {
    final count = visibleObjects.length;
    if (count == 0) {
      return 0;
    }
    if (showAllObjects || count <= objectPageSize) {
      return 1;
    }
    final safePage = objectPage.clamp(1, objectPageCount).toInt();
    return ((safePage - 1) * objectPageSize) + 1;
  }

  int get currentObjectPageEnd {
    final count = visibleObjects.length;
    if (count == 0) {
      return 0;
    }
    if (showAllObjects || count <= objectPageSize) {
      return count;
    }
    return (currentObjectPageStart + objectPageSize - 1)
        .clamp(0, count)
        .toInt();
  }

  late final VersionQuery _versionQuery = VersionQuery((error) {
    if (_disposed) return;
    if (error != null) {
      _addEvent(
          level: 'WARN',
          category: 'Versions',
          message: error,
          source: 'version-browser');
    }
    notifyListeners();
  });
  List<ObjectVersionEntry>? _nameQueryVersions;
  List<String>? _nameVersionKeys;
  int _nameVersionGeneration = -1;
  Object? _nameVersionContext;
  List<ObjectVersionEntry> get visibleVersions {
    final context =
        (selectedProfile?.clientEncryptionRules, selectedBucket?.name);
    if (_nameVersionContext != context ||
        !identical(_nameQueryVersions, versions) ||
        _nameVersionKeys?.length != versions.length ||
        _nameVersionGeneration != _nameKeyGeneration) {
      _nameVersionContext = context;
      _nameQueryVersions = versions;
      _nameVersionGeneration = _nameKeyGeneration;
      _nameVersionKeys = versions.map((v) => visibleStoredKey(v.key)).toList();
    }
    return _versionQuery.resolve(versions, versionBrowserOptions,
        visibleKeys: _nameVersionKeys);
  }

  bool get filteringVersions => _versionQuery.loading;
  int get displayedVersionCount => visibleVersions.length;
  List<ObjectVersionEntry>? _countedVersions;
  int _deleteMarkerCount = 0;
  int get visibleDeleteMarkerCount {
    final visible = visibleVersions;
    if (!identical(_countedVersions, visible)) {
      _countedVersions = visible;
      _deleteMarkerCount = visible.where((item) => item.deleteMarker).length;
    }
    return _deleteMarkerCount;
  }

  List<EventLogEntry>? _bucketScopedEventsCache;
  List<EventLogEntry>? _bucketScopedEventsInputLog;
  int _bucketScopedEventsInputLogLength = -1;
  String? _bucketScopedEventsInputProfileId;
  String? _bucketScopedEventsInputBucketName;

  List<EventLogEntry> get bucketScopedEvents {
    final profileId = selectedProfile?.id;
    final bucketName = selectedBucket?.name;
    if (_bucketScopedEventsCache != null &&
        identical(_bucketScopedEventsInputLog, eventLog) &&
        _bucketScopedEventsInputLogLength == eventLog.length &&
        _bucketScopedEventsInputProfileId == profileId &&
        _bucketScopedEventsInputBucketName == bucketName) {
      return _bucketScopedEventsCache!;
    }
    final results = eventLog.where((entry) {
      if (profileId != null && entry.profileId != profileId) {
        return false;
      }
      if (bucketName != null && entry.bucketName != bucketName) {
        return false;
      }
      return entry.bucketName != null;
    }).toList();
    _bucketScopedEventsCache = results;
    _bucketScopedEventsInputLog = eventLog;
    _bucketScopedEventsInputLogLength = eventLog.length;
    _bucketScopedEventsInputProfileId = profileId;
    _bucketScopedEventsInputBucketName = bucketName;
    return results;
  }

  final _profileRevisions = <String, int>{};
  final _retryTransfers = <String, TransferRetry>{};
  final _unstartedTransfers = <String, TransferRetry>{};

  RetryRoute _route(String profileId, String bucket, String engine) => (
        profileId: profileId,
        bucket: bucket,
        engine: engine,
        revision: _profileRevisions[profileId] ?? 0
      );

  void _retireRetries(String profileId) {
    _profileRevisions[profileId] = (_profileRevisions[profileId] ?? 0) + 1;
    _retryTransfers
        .removeWhere((_, retry) => retry.route.profileId == profileId);
    _unstartedTransfers
        .removeWhere((_, retry) => retry.route.profileId == profileId);
  }

  int retryCount(BrowserTaskRecord task, {bool unstarted = false}) {
    final retry = (unstarted ? _unstartedTransfers : _retryTransfers)[task.id];
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (!task.isFailedLike ||
        task.status == 'unknown' ||
        retry == null ||
        profile == null ||
        bucket == null ||
        retry.route != _route(profile.id, bucket.name, activeEngineId) ||
        (retry.prefix != null && retry.prefix != currentPrefix)) {
      return 0;
    }
    return retry.count;
  }

  bool canRetryTask(BrowserTaskRecord task) => retryCount(task) > 0;
  Future<void> retryTask(BrowserTaskRecord task,
      {bool unstarted = false}) async {
    if (retryCount(task, unstarted: unstarted) == 0 ||
        isBusy('retry-${task.id}')) {
      return;
    }
    final entries = unstarted ? _unstartedTransfers : _retryTransfers;
    final retry = entries[task.id]!;
    await _runBusy('retry-${task.id}', 'Retrying ${task.label}...', () async {
      final owner = ActionScope.current!;
      if (retry.options != null) {
        await _startDownload(
            keysOverride: retry.keys,
            options: retry.options,
            encryptedCopy: retry.encryptedCopy);
      } else {
        await startSampleUpload([
          for (final file in retry.sources) file.path
        ], objectKeyByPath: {
          for (final file in retry.sources)
            if (file.relativePath != null) file.path: file.relativePath!
        });
      }
      final next = owner.transferId;
      if (next != null && _taskById(task.id) != null) {
        if (identical(entries[task.id], retry)) entries.remove(task.id);
        _upsertTask(task
            .copyWith(outputLines: [...task.outputLines, 'Retried as $next']));
      }
    }, trackTask: false);
  }

  void clearFinishedTasks() {
    final removed = browserTasks
        .where((t) => [
              'unknown',
              'completed',
              'failed',
              'cancelled',
              'canceled',
              'error',
              'stopped'
            ].contains(t.status))
        .map((t) => t.id)
        .toSet();
    browserTasks = browserTasks.where((t) => !removed.contains(t.id)).toList();
    transferJobs = transferJobs.where((t) => !removed.contains(t.id)).toList();
    for (final id in removed) {
      _retryTransfers.remove(id);
      _unstartedTransfers.remove(id);
      _jobEngineOwners.remove(id);
    }
    if (removed.contains(selectedTaskId)) selectedTaskId = null;
    notifyListeners();
  }

  List<BrowserTaskRecord> tasksForView(BrowserTaskView view) {
    switch (view) {
      case BrowserTaskView.running:
        return browserTasks.where((task) => task.isRunningLike).toList();
      case BrowserTaskView.failed:
        return browserTasks.where((task) => task.isFailedLike).toList();
      case BrowserTaskView.all:
        return browserTasks;
    }
  }

  void setTaskView(BrowserTaskView view) {
    if (taskView == view) {
      return;
    }
    taskView = view;
    notifyListeners();
  }

  void selectTask(String? taskId) {
    selectedTaskId = taskId;
    notifyListeners();
  }

  void openBannerTask() {
    final taskId = bannerTaskId;
    if (taskId == null) {
      return;
    }
    final task = _taskById(taskId);
    if (task == null) {
      return;
    }
    selectedTaskId = task.id;
    taskView = task.isRunningLike
        ? BrowserTaskView.running
        : task.isFailedLike
            ? BrowserTaskView.failed
            : BrowserTaskView.all;
    activeTab = WorkspaceTab.tasks;
    _addEvent(
      level: 'INFO',
      category: 'Navigation',
      message: 'Opened task ${task.label}.',
      source: 'task-tray',
    );
    notifyListeners();
  }

  BrowserTaskRecord? get bannerTask {
    final taskId = bannerTaskId;
    return taskId == null ? null : _taskById(taskId);
  }

  ({
    TransferStatusDirection direction,
    int itemCount,
    String message
  })? _preparingTransfer;

  /// Indicator state when the banner reports a transfer, including the
  /// preparation before the engine reports the first job update.
  ({
    TransferStatusPhase phase,
    TransferStatusDirection direction,
    double? progress,
    int itemCount,
    bool copy
  })? get bannerTransferStatus {
    final task = bannerTask;
    if (task != null && task.kind == BrowserTaskKind.transfer) {
      final job = transferJobs.where((job) => job.id == task.id).firstOrNull;
      final download = job != null
          ? job.direction == 'download'
          : task.label.startsWith('Download');
      final phase = transferStatusPhase(
          task.status, task.progress, task.bytesTransferred);
      return (
        phase: phase,
        direction: download
            ? TransferStatusDirection.download
            : TransferStatusDirection.upload,
        progress: phase == TransferStatusPhase.preparing ? null : task.progress,
        itemCount: task.itemCount ?? job?.itemCount ?? 1,
        copy: false,
      );
    }
    final preparing = _preparingTransfer;
    if (preparing == null || bannerMessage != preparing.message) return null;
    return (
      phase: TransferStatusPhase.preparing,
      direction: preparing.direction,
      progress: null,
      itemCount: preparing.itemCount,
      copy: false,
    );
  }

  ({
    BannerActivityKind kind,
    String actionKey,
    int? count,
    bool done,
    bool cancelled,
    String? message
  })? _bannerActivity;
  String? _benchmarkBannerMessage;
  int _listingLoadedCount = 0;

  static BannerActivityKind _activityKind(String actionKey) =>
      switch (actionKey) {
        'refresh-objects' ||
        'refresh-buckets' ||
        'select-bucket' ||
        'select-object' ||
        'more-versions' ||
        'refresh-bucket-admin' =>
          BannerActivityKind.listing,
        'delete-object' ||
        'delete-bucket' ||
        'force-delete-bucket' =>
          BannerActivityKind.deleting,
        'benchmark-start' => BannerActivityKind.benchmark,
        'export-event-log' ||
        'export-diagnostics' =>
          BannerActivityKind.exporting,
        _ => BannerActivityKind.action,
      };

  static BucketActivityAnimation? _bucketAnimation(String actionKey) =>
      switch (actionKey) {
        'copy-bucket' => BucketActivityAnimation.levelMatch,
        'bucket-lifecycle' => BucketActivityAnimation.clockSet,
        'bucket-policy' => BucketActivityAnimation.shieldScan,
        'bucket-tags' => BucketActivityAnimation.hangTag,
        _ when actionKey.startsWith('vault-rules-') =>
          BucketActivityAnimation.boltThrow,
        _ => null,
      };

  void _showBenchmarkBanner(String message) {
    bannerMessage = message;
    _benchmarkBannerMessage = message;
  }

  BannerActivityPhase get _severityPhase => switch (bannerSeverity) {
        BannerSeverity.success => BannerActivityPhase.succeeded,
        BannerSeverity.error => BannerActivityPhase.failed,
        BannerSeverity.warning => BannerActivityPhase.warning,
        BannerSeverity.info => BannerActivityPhase.info,
      };

  static BannerActivityPhase _runPhase(String status) =>
      switch (status.toLowerCase()) {
        'paused' => BannerActivityPhase.paused,
        'stopping' ||
        'cancelling' ||
        'canceling' =>
          BannerActivityPhase.stopping,
        'completed' => BannerActivityPhase.succeeded,
        'failed' || 'error' => BannerActivityPhase.failed,
        'cancelled' || 'canceled' || 'stopped' => BannerActivityPhase.cancelled,
        _ => BannerActivityPhase.working,
      };

  /// Indicator state for every banner that is not a file transfer.
  ({
    BannerActivityKind kind,
    BannerActivityPhase phase,
    double? progress,
    int? count,
    BucketActivityAnimation? bucketAnimation
  })? get bannerActivity {
    if (bannerMessage == null || bannerTransferStatus != null) return null;
    final task = bannerTask;
    if (task != null &&
        (task.kind == BrowserTaskKind.benchmark ||
            task.kind == BrowserTaskKind.tool)) {
      return (
        kind: BannerActivityKind.benchmark,
        phase: bannerSeverity == BannerSeverity.error
            ? BannerActivityPhase.failed
            : _runPhase(task.status),
        progress: task.progress > 0 ? task.progress.clamp(0.0, 1.0) : null,
        count: null,
        bucketAnimation: null,
      );
    }
    final run = benchmarkRun;
    if (run != null && bannerMessage == _benchmarkBannerMessage) {
      final progress = _benchmarkProgressForRun(run);
      return (
        kind: BannerActivityKind.benchmark,
        phase: _runPhase(run.status),
        progress: progress > 0 ? progress.clamp(0.0, 1.0) : null,
        count: null,
        bucketAnimation: null,
      );
    }
    final activity = _bannerActivity;
    if (activity != null &&
        (!activity.done || activity.message == bannerMessage)) {
      final animation = _bucketAnimation(activity.actionKey);
      final phase = !activity.done
          ? (bannerSeverity == BannerSeverity.error
              ? BannerActivityPhase.failed
              : animation == BucketActivityAnimation.levelMatch &&
                      task?.status == 'cancelling'
                  ? BannerActivityPhase.stopping
                  : BannerActivityPhase.working)
          : activity.cancelled
              ? BannerActivityPhase.cancelled
              : _severityPhase;
      final count = activity.kind == BannerActivityKind.listing
          ? (_listingLoadedCount > 0 ? _listingLoadedCount : null)
          : activity.count;
      return (
        kind: activity.kind,
        phase: phase,
        progress: null,
        count: count,
        bucketAnimation: animation,
      );
    }
    return (
      kind: BannerActivityKind.message,
      phase: _severityPhase,
      progress: null,
      count: null,
      bucketAnimation: null,
    );
  }

  /// Runs a transfer start as a busy action whose banner already shows the
  /// preparing indicator while local files are sized and the engine starts.
  Future<void> _runPreparingTransfer(TransferStatusDirection direction,
      int itemCount, Future<void> Function() operation,
      {String? engineId}) async {
    final actionKey = direction.name;
    if (_busyActions.contains(actionKey)) return;
    final upload = direction == TransferStatusDirection.upload;
    final message = itemCount > 1
        ? 'Preparing $actionKey of $itemCount ${upload ? 'files' : 'objects'}…'
        : 'Preparing $actionKey…';
    final preparing = (
      direction: direction,
      itemCount: itemCount,
      message: message,
    );
    _preparingTransfer = preparing;
    ActionScope? scope;
    try {
      await _runBusy(actionKey, message, () async {
        scope = ActionScope.current;
        await operation();
      }, engineId: engineId);
    } finally {
      final id = _foregroundTransferIds.remove(actionKey);
      final job = id == null ? null : _transfers.byId(id);
      if (job != null &&
          (scope?.isCancelled == true || scope?.failure != null)) {
        final status = scope?.outcomeUnknown == true
            ? 'unknown'
            : job.status == 'cancelling' && scope?.isCancelled == true
                ? 'cancelled'
                : 'failed';
        final finished = job.copyWith(
          status: status, canCancel: false, canPause: false, canResume: false,
        );
        _replaceTransfer(finished);
        _trackTransferJob(finished);
        _maybeRelistAfterUpload(finished);
      }
      if (identical(_preparingTransfer, preparing)) _preparingTransfer = null;
    }
  }

  String get benchmarkExportSummary {
    final run = selectedBenchmarkRun;
    if (run == null) {
      return 'No benchmark export available.';
    }
    return '${run.config.csvOutputPath}, ${run.config.jsonOutputPath}, ${run.config.logFilePath}';
  }

  double get benchmarkProgress {
    final run = benchmarkRun;
    if (run == null) {
      return 0;
    }
    return _benchmarkProgressForRun(run);
  }

  BenchmarkRun? get selectedBenchmarkRun {
    final selectedId = selectedBenchmarkRunId;
    if (selectedId != null) {
      for (final run in benchmarkHistory) {
        if (run.id == selectedId) {
          return run;
        }
      }
      if (benchmarkRun?.id == selectedId) {
        return benchmarkRun;
      }
    }
    return benchmarkRun ??
        (benchmarkHistory.isEmpty ? null : benchmarkHistory.first);
  }

  BenchmarkResultSummary? benchmarkSummaryForRun(BenchmarkRun? run) {
    if (run == null) {
      return null;
    }
    return run.resultSummary;
  }

  Map<String, int> benchmarkOperationsForRun(BenchmarkRun? run) {
    return benchmarkSummaryForRun(run)?.operationsByType ??
        const <String, int>{};
  }

  String benchmarkActivityForRun(BenchmarkRun? run) {
    if (run == null) {
      return 'No benchmark is running.';
    }
    final operations = benchmarkOperationsForRun(run);
    if (operations.isEmpty) {
      return 'Preparing benchmark workload...';
    }
    final breakdown = ['PUT', 'GET', 'DELETE']
        .where((operation) => operations.containsKey(operation))
        .map((operation) => '$operation ${operations[operation]}')
        .join(' - ');
    return switch (run.status) {
      'completed' => 'Completed workload: $breakdown',
      'stopped' => 'Stopped after: $breakdown',
      'paused' => 'Paused with: $breakdown',
      _ => 'Current workload: $breakdown',
    };
  }

  /// Wall-clock throughput cross-check: processedCount ÷ elapsed seconds.
  /// This is a conservative measurement that may be lower than the engine-
  /// reported value because it includes connection warm-up and queuing time.
  double wallClockThroughputForRun(BenchmarkRun run) {
    final elapsedMs = run.activeElapsedSeconds != null
        ? run.activeElapsedSeconds! * 1000.0
        : DateTime.now().difference(run.startedAt).inMilliseconds.toDouble();
    if (elapsedMs <= 0) return 0;
    return run.processedCount / (elapsedMs / 1000.0);
  }

  /// Estimated data throughput in MiB/s based on engine ops/s and average
  /// configured object size.
  double estimatedMibsForRun(BenchmarkRun run) {
    if (run.config.objectSizes.isEmpty) return 0;
    final avgBytes = run.config.objectSizes.reduce((a, b) => a + b) /
        run.config.objectSizes.length;
    return (run.throughputOpsPerSecond * avgBytes) / (1024 * 1024);
  }

  void selectBenchmarkRun(String runId) {
    selectedBenchmarkRunId = runId;
    notifyListeners();
  }

  String _engineLabel(String engineId) {
    return engines.firstWhere((engine) => engine.id == engineId).label;
  }

  Future<void> _loadSelectionArtifacts(
      {bool cancellableListing = false}) async {
    _cancelTextPreview();
    // Details and versions can finish after navigation or a newer refresh.
    // The key alone is insufficient: different buckets may contain that key.
    final requestId = ++_selectionArtifactsSequence;
    // A fresh first page supersedes pagination, including for the same object.
    _versionPageRequestSequence += 1;
    final engineId = activeEngineId;
    final profile = selectedProfile;
    final bucket = selectedBucket;
    final object = selectedObject;
    final prefix = currentPrefix;
    bool isCurrent() =>
        requestId == _selectionArtifactsSequence &&
        activeEngineId == engineId &&
        selectedProfile?.id == profile?.id &&
        selectedBucket?.name == bucket?.name &&
        selectedObject?.key == object?.key &&
        currentPrefix == prefix;
    if (profile == null || bucket == null) {
      versions = const [];
      versionCursor = const ListCursor(value: null, hasMore: false);
      selectedObjectDetails = null;
      selectedObjectPreview = null;
      notifyListeners();
      return;
    }
    Future<T> read<T>(Future<T> Function() request) =>
        cancellableListing ? _awaitListing(request) : request();
    Future<void> readVersions() async {
      try {
        // No asynchronous gap outside a vault location: the request must be
        // issued in the same turn, as before.
        var options = versionBrowserOptions;
        if (_versionPrefixNeedsTranslation(options)) {
          options = await _versionOptionsForStorage(options);
          if (!isCurrent()) return;
        }
        final versionResult =
            await read(() => _engineService.listObjectVersions(
                  engineId: engineId,
                  profile: profile,
                  bucketName: bucket.name,
                  key: object?.key,
                  options: options,
                ));
        if (!isCurrent()) return;
        versions = versionResult.items;
        versionCursor = versionResult.cursor;
      } on ListingCancelled {
        rethrow;
      } on EngineException catch (error) {
        if (!isCurrent()) return;
        versions = const [];
        versionCursor = const ListCursor(value: null, hasMore: false);
        _addEvent(
            level: 'WARN',
            category: 'Versions',
            message: error.message,
            profileId: profile.id,
            bucketName: bucket.name,
            source: 'version-browser');
      }
      notifyListeners();
    }

    Future<void> readDetails() async {
      if (object == null) {
        selectedObjectDetails = null;
        selectedObjectPreview = null;
        return;
      }
      try {
        final details = await read(() => _loadEncryptedObjectDetails(
            engineId: engineId,
            profile: profile,
            bucketName: bucket.name,
            key: object.key));
        if (!isCurrent()) return;
        selectedObjectDetails = details;
        _primeSelectedObjectPreview(object, notify: false);
        notifyListeners();
      } on ListingCancelled {
        rethrow;
      } on EngineException catch (error) {
        if (!isCurrent()) return;
        selectedObjectDetails = null;
        bannerMessage =
            encryptionHintMessage(error.details?['encryptionHint']) ??
                error.message;
        bannerSeverity = BannerSeverity.error;
        if (error.details?['encryptionHint'] == 'sse_c_key_required') {
          selectedObjectPreview = ObjectPreview.unsupported(
            key: object.key,
            message:
                'Preview is unavailable for objects encrypted with a customer key. Download to view.',
          );
        }
        _addEvent(
            level: 'WARN',
            category: 'Objects',
            message: error.message,
            profileId: profile.id,
            bucketName: bucket.name,
            source: 'object-inspector');
      }
    }

    await Future.wait([readDetails(), readVersions()]);
    if (!isCurrent()) return;
    if (object == null) {
      notifyListeners();
      return;
    }
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message:
          'Loaded ${versions.length} version entries and object details for ${object.key}.',
      includeSelectionContext: true,
      objectKey: object.key,
      source: 'events-and-debug',
    );
    notifyListeners();
  }

  void _primeSelectedObjectPreview(
    ObjectEntry object, {
    bool notify = true,
  }) {
    final contentType = _objectContentType(object);
    final kind = _previewKindFor(object, contentType);
    _cancelTextPreview();
    final requestId = _previewRequestSequence;
    if (isClientEncrypted(object)) {
      selectedObjectPreview = ObjectPreview.loading(
        key: object.key,
        kind: ObjectPreviewKind.text,
        contentType: contentType,
      );
      unawaited(_loadClientPreview(object, requestId));
    } else if ((selectedObjectDetails?.key == object.key &&
            selectedObjectDetails?.encryption?.isCustomerKey == true) ||
        (selectedProfile != null &&
            selectedBucket != null &&
            _usesCustomerEncryption(
              selectedProfile!,
              selectedBucket!.name,
              object.key,
            ))) {
      selectedObjectPreview = ObjectPreview.unsupported(
        key: object.key,
        contentType: contentType,
        message:
            'Preview is unavailable for objects encrypted with a customer key. Download to view.',
      );
    } else if (object.isFolder) {
      selectedObjectPreview = ObjectPreview.unsupported(
        key: object.key,
        contentType: contentType,
      );
    } else if (kind == ObjectPreviewKind.unsupported) {
      selectedObjectPreview = ObjectPreview.unsupported(
        key: object.key,
        contentType: contentType,
      );
    } else if (kind == ObjectPreviewKind.image &&
        object.size > objectPreviewImageMaxBytes) {
      selectedObjectPreview = ObjectPreview.unsupported(
        key: object.key,
        contentType: contentType,
        message: 'Not supported. Image is too large for inline preview.',
      );
    } else {
      selectedObjectPreview = ObjectPreview.loading(
        key: object.key,
        kind: kind,
        contentType: contentType,
      );
      unawaited(_loadObjectPreview(object, kind, contentType, requestId));
    }
    if (notify) {
      notifyListeners();
    }
  }

  ObjectPreviewKind _previewKindFor(ObjectEntry object, String contentType) {
    final normalizedType = contentType.toLowerCase();
    final key = object.key.toLowerCase();
    if (normalizedType.startsWith('image/')) {
      return ObjectPreviewKind.image;
    }
    if (normalizedType.startsWith('video/') ||
        key.endsWith('.avi') ||
        key.endsWith('.mkv')) {
      return ObjectPreviewKind.video;
    }
    if (normalizedType.startsWith('text/') ||
        normalizedType == 'application/json' ||
        normalizedType == 'application/xml' ||
        normalizedType == 'application/x-yaml' ||
        key.endsWith('.jsonl') ||
        isCodePreview(key, contentType)) {
      return ObjectPreviewKind.text;
    }
    return ObjectPreviewKind.unsupported;
  }

  Future<void> _loadObjectPreview(
    ObjectEntry object,
    ObjectPreviewKind kind,
    String contentType,
    int requestId,
  ) async {
    final engineId = activeEngineId;
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (profile == null || bucket == null) {
      return;
    }
    bool isCurrent() =>
        activeEngineId == engineId &&
        selectedProfile?.id == profile.id &&
        selectedBucket?.name == bucket.name &&
        _isCurrentPreviewRequest(object.key, requestId);
    try {
      final expirationMinutes =
          settings.defaultPresignMinutes.clamp(1, 15).toInt();
      final url = await _engineService.generatePresignedUrl(
        engineId: engineId,
        profile: profile,
        bucketName: bucket.name,
        key: object.key,
        expiration: Duration(minutes: expirationMinutes),
      );
      if (!isCurrent()) {
        return;
      }
      if (kind == ObjectPreviewKind.text) {
        final preview = await _fetchPreviewText(url);
        if (!isCurrent()) {
          return;
        }
        selectedObjectPreview = ObjectPreview.ready(
          key: object.key,
          kind: kind,
          contentType: contentType,
          url: url,
          text: preview.text,
          truncated: preview.truncated,
          loadedBytes: preview.loadedBytes,
          message: preview.truncated
              ? 'Showing the first ${preview.loadedBytes} bytes.'
              : 'Preview loaded.',
        );
      } else {
        selectedObjectPreview = ObjectPreview.ready(
          key: object.key,
          kind: kind,
          contentType: contentType,
          url: url,
          message: kind == ObjectPreviewKind.video
              ? 'Video preview link generated.'
              : 'Preview loaded.',
        );
      }
    } catch (error) {
      if (!isCurrent()) {
        return;
      }
      selectedObjectPreview = ObjectPreview.unsupported(
        key: object.key,
        contentType: contentType,
      );
      _addEvent(
        level: 'WARN',
        category: 'Objects',
        message: 'Object preview is not supported for ${object.key}: $error',
        includeSelectionContext: true,
        objectKey: object.key,
        source: 'object-preview',
      );
    }
    notifyListeners();
  }

  bool _isCurrentPreviewRequest(String key, int requestId) {
    return _previewRequestSequence == requestId && selectedObject?.key == key;
  }

  Future<_TextPreviewResult> _fetchPreviewText(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) {
      throw const FormatException('Invalid preview URL.');
    }
    _textPreviewClient?.close(force: true);
    final client = _textPreviewClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    final deadline =
        Timer(const Duration(seconds: 30), () => client.close(force: true));
    try {
      final request = await client.getUrl(uri);
      request.followRedirects = true;
      request.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=0-${objectPreviewTextByteLimit - 1}',
      );
      final response = await request.close().timeout(
            const Duration(seconds: 15),
          );
      if (response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.partialContent) {
        throw HttpException(
            'Preview request failed with HTTP ${response.statusCode}.');
      }
      if (response.statusCode == HttpStatus.partialContent) {
        final range =
            response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        final match = RegExp(r'^bytes 0-(\d+)/(\d+|\*)$').firstMatch(range);
        if (match == null ||
            int.parse(match.group(1)!) >= objectPreviewTextByteLimit) {
          throw const FormatException('Invalid preview byte range.');
        }
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 10))) {
        final remaining = objectPreviewTextByteLimit - bytes.length;
        if (remaining <= 0) {
          break;
        }
        bytes.addAll(chunk.take(remaining));
        if (bytes.length >= objectPreviewTextByteLimit) {
          break;
        }
      }
      final contentLength = response.contentLength;
      final truncated = bytes.length >= objectPreviewTextByteLimit ||
          response.statusCode == HttpStatus.partialContent ||
          (contentLength > bytes.length && contentLength != -1);
      return _TextPreviewResult(
        text: const Utf8Decoder(allowMalformed: true).convert(bytes),
        truncated: truncated,
        loadedBytes: bytes.length,
      );
    } finally {
      deadline.cancel();
      client.close(force: true);
      if (identical(_textPreviewClient, client)) _textPreviewClient = null;
    }
  }

  static final Object _formErrorsKey = Object();
  List<Object>? get _formErrors =>
      Zone.current[_formErrorsKey] as List<Object>?;

  /// Isolate this form's result from errors in unrelated concurrent actions.
  Future<void> runFormAction(Future<void> Function() operation) async {
    final errors = <Object>[];
    await runZoned(operation, zoneValues: {_formErrorsKey: errors});
    if (errors.isNotEmpty) throw errors.first;
  }

  Future<void> _guard(
    String category,
    Future<void> Function() operation,
  ) async {
    try {
      await operation();
    } on ListingCancelled {
      _formErrors?.add(const ListingCancelled());
      if (ActionScope.current != null) {
        ActionScope.current!.cancel();
        final action = _busyTaskIds.entries
            .where((entry) => _actionScopes[entry.value] == ActionScope.current)
            .firstOrNull?.key;
        bannerMessage = switch (action) {
          'upload' => 'Upload cancelled.',
          'download' => 'Download cancelled.',
          final key? when _isListingActionKey(key) =>
              'Listing cancelled. Keeping the results already loaded.',
          _ => 'Action stopped. Completed work is retained.',
        };
      } else {
        _listingCancelled = true;
        _showListingCancelled();
      }
      notifyListeners();
    } on EngineException catch (error) {
      if (ActionScope.current?.superseded == true) return;
      _formErrors?.add(error);
      final message = encryptionHintMessage(error.details?['encryptionHint']) ??
          '${error.code.displayLabel}: ${error.message}';
      ActionScope.current?.failure = message;
      bannerMessage = message;
      bannerSeverity = BannerSeverity.error;
      _addEvent(
        level: 'ERROR',
        category: category,
        message: '${error.code.name}: ${error.message}',
        includeSelectionContext: true,
        source: 'error',
      );
      notifyListeners();
    } catch (error) {
      if (ActionScope.current?.superseded == true) return;
      _formErrors?.add(error);
      ActionScope.current?.failure = error.toString();
      bannerMessage = error.toString();
      bannerSeverity = BannerSeverity.error;
      _addEvent(
        level: 'ERROR',
        category: category,
        message: error.toString(),
        includeSelectionContext: true,
        source: 'error',
      );
      notifyListeners();
    }
  }

  /// Runs [operation] as a tracked busy action. When the operation does not
  /// replace the busy banner with its own result, [doneMessage] is shown; with
  /// no [doneMessage] the banner is dismissed quietly, because navigation and
  /// loading already show their result in place.
  Future<void> _runBusy(
      String actionKey, String busyMessage, Future<void> Function() operation,
      {bool trackTask = true,
      String? engineId,
      String? doneMessage,
      String? keepBannerTaskId,
      int? itemCount}) async {
    // A superseded read may still be unwinding. Only its replacement may
    // take over its busy slot. Writes always retain duplicate protection.
    if (_busyActions.contains(actionKey) &&
        _actionScopes[_busyTaskIds[actionKey]]?.superseded != true) {
      _formErrors?.add(StateError(
          'This action is already in progress. Wait for it to finish.'));
      _debug(
        category: 'Action',
        message: 'Skipped duplicate action $actionKey; already in progress.',
      );
      return;
    }
    final taskId = _nextTaskId(actionKey);
    final parentScope = ActionScope.current;
    final scope = ActionScope(engineId: engineId ?? activeEngineId);
    _actionScopes[taskId] = scope;
    final startedAt = DateTime.now();
    if (parentScope == null) {
      _bannerOwner = scope.owner;
    }
    _busyActions.add(actionKey);
    _busyVersion++;
    _busyTaskIds[actionKey] = taskId;
    bannerMessage = busyMessage;
    bannerTaskId = trackTask ? taskId : keepBannerTaskId;
    if (_bannerOwner == scope.owner) {
      _bannerActivity = (
        kind: _activityKind(actionKey),
        actionKey: actionKey,
        count: itemCount,
        done: false,
        cancelled: false,
        message: null,
      );
    }
    if (_activityKind(actionKey) == BannerActivityKind.listing) {
      _listingLoadedCount = 0;
    }
    if (trackTask) {
      _upsertTask(
        BrowserTaskRecord(
          id: taskId,
          kind: BrowserTaskKind.action,
          label: busyMessage,
          status: 'running',
          startedAt: startedAt,
          progress: 0,
          profileId: selectedProfile?.id,
          bucketName: selectedBucket?.name,
          outputLines: <String>[busyMessage],
          workspaceTab: activeTab,
          actionKey: actionKey,
          canCancel: true,
        ),
      );
    }
    _debug(
      category: 'Action',
      message: 'Started action $actionKey: $busyMessage',
    );
    notifyListeners();
    Object? uncaughtError;
    try {
      await scope.run(operation);
    } on ListingCancelled {
      scope.cancel();
    } catch (error) {
      uncaughtError = error;
      rethrow;
    } finally {
      final failed = uncaughtError != null || scope.failure != null;
      parentScope?.transferId ??= scope.transferId;
      if (failed && !scope.superseded && parentScope != null) {
        parentScope.failure ??= scope.failure ?? 'Action failed.';
      }
      final currentTask = trackTask ? _taskById(taskId) : null;
      if (currentTask != null) {
        final cancelled = scope.isCancelled || scope.listingCancelled;
        if (cancelled &&
            _isListingActionKey(actionKey) &&
            parentScope != null) {
          parentScope.listingCancelled = true;
        }
        final summary = scope.outcomeUnknown
            ? 'Action stopped. A remote change may already have completed; inspect the destination before retrying.'
            : cancelled
                ? 'Cancelled.'
                : failed
                    ? (scope.failure ?? 'Action failed.')
                    : 'Completed.';
        _upsertTask(
          currentTask.copyWith(
            status: scope.outcomeUnknown
                ? 'unknown'
                : cancelled
                    ? 'cancelled'
                    : failed
                        ? 'failed'
                        : 'completed',
            completedAt: DateTime.now(),
            progress: 1,
            outputLines: <String>[
              ...currentTask.outputLines,
              summary,
            ],
            canCancel: false,
          ),
        );
      }
      _actionScopes.remove(taskId);
      scope.dispose();
      if (_busyTaskIds[actionKey] == taskId) {
        _busyActions.remove(actionKey);
        _busyVersion++;
        _busyTaskIds.remove(actionKey);
      }
      final ownsBanner = _bannerOwner == scope.owner && !scope.superseded;
      if (ownsBanner &&
          !failed &&
          bannerSeverity == BannerSeverity.info &&
          !(bannerTask?.isRunningLike ?? false)) {
        if (bannerMessage == busyMessage && doneMessage == null) {
          bannerMessage = null;
          bannerTaskId = null;
        } else {
          if (bannerMessage == busyMessage) bannerMessage = doneMessage;
          bannerSeverity = BannerSeverity.success;
        }
      }
      // Any pending coalesced progress notification is superseded by the
      // notify below; cancelling keeps tests free of stray timers.
      if (_busyActions.isEmpty) {
        _busyLineNotifyTimer?.cancel();
        _busyLineNotifyTimer = null;
      }
      // The activity keeps the banner only for the message it ended with.
      final activity = _bannerActivity;
      if (ownsBanner &&
          activity != null &&
          activity.actionKey == actionKey &&
          !activity.done &&
          bannerMessage != null) {
        _bannerActivity = (
          kind: activity.kind,
          actionKey: actionKey,
          count: activity.count,
          done: true,
          cancelled: scope.isCancelled || scope.listingCancelled,
          message: bannerMessage,
        );
      }
      notifyListeners();
    }
  }

  void _appendBusyTaskLine(String actionKey, String line) {
    final taskId = _busyTaskIds[actionKey];
    if (taskId == null) {
      return;
    }
    final task = _taskById(taskId);
    if (task == null) {
      return;
    }
    // Keep only the most recent lines; a long-running listing can otherwise
    // grow a task's output unbounded (mirrors how eventLog is capped).
    final nextLines = <String>[...task.outputLines, line];
    if (nextLines.length > _taskOutputLineLimit) {
      nextLines.removeRange(0, nextLines.length - _taskOutputLineLimit);
    }
    _upsertTask(
      task.copyWith(outputLines: nextLines),
    );
    _notifyBusyLineAppended();
  }

  @override
  void dispose() {
    _retryTransfers.clear();
    _unstartedTransfers.clear();
    _clearClientPreviewBytes();
    _disposed = true;
    _keyFileSync?.dispose();
    _encryptionKeyStore?.lock();
    _encryptionKeyStore?.removeListener(_nameKeysChanged);
    _clearNameKeys();
    _activeDownloadNames.clear();
    _transferNotifyTimer?.cancel();
    objectSearchFocus.dispose();
    inspectorToggleRequest.dispose();
    deleteSelectionRequest.dispose();
    _objectQuery.dispose();
    _versionQuery.dispose();
    _cancelTextPreview();
    _busyLineNotifyTimer?.cancel();
    conformance.dispose();
    shutdownEngines();
    super.dispose();
  }

  /// Releases long-lived engine resources (desktop sidecar processes). Safe to
  /// call multiple times; also invoked on desktop app-exit requests.
  void shutdownEngines() {
    _keyFileSync?.dispose();
    _encryptionKeyStore?.lock();
    if (_engineService is EngineEncryptionResolver) {
      (_engineService as EngineEncryptionResolver).customerKeyResolver = null;
    }
    _engineService.shutdown();
  }

  // Progress lines can arrive per listing page; coalesce the resulting
  // listener notifications so large listings don't rebuild the UI per page.
  void _notifyBusyLineAppended() {
    if (_busyLineNotifyTimer?.isActive ?? false) {
      return;
    }
    _busyLineNotifyTimer = Timer(const Duration(milliseconds: 80), () {
      _busyLineNotifyTimer = null;
      notifyListeners();
    });
  }

  bool _isListingActionKey(String actionKey) {
    return actionKey == 'refresh-buckets' || actionKey == 'refresh-objects';
  }

  void _markListingTasksCancelling() {
    final updated = <BrowserTaskRecord>[];
    var changed = false;
    for (final task in browserTasks) {
      if (task.isRunningLike &&
          task.actionKey != null &&
          _isListingActionKey(task.actionKey!)) {
        updated.add(
          task.copyWith(
            status: 'cancelling',
            canCancel: false,
            outputLines: <String>[
              ...task.outputLines,
              'Cancellation requested. Stopping the listing and ignoring late results.',
            ],
          ),
        );
        changed = true;
      } else {
        updated.add(task);
      }
    }
    if (changed) {
      browserTasks = updated;
    }
  }

  Future<File> _writeJsonExport({
    required String prefix,
    required Map<String, Object?> payload,
  }) async {
    await Directory(settings.downloadPath).create(recursive: true);
    final file = File(
      '${settings.downloadPath}${Platform.pathSeparator}$prefix-${DateTime.now().millisecondsSinceEpoch}.json',
    );
    await file
        .writeAsString(const JsonEncoder.withIndent('  ').convert(payload));
    return file;
  }

  void _addEvent({
    required String level,
    required String category,
    required String message,
    bool includeSelectionContext = false,
    String? profileId,
    String? bucketName,
    String? objectKey,
    String? source,
    String? requestId,
    String? parentRequestId,
    String? tracePhase,
    String? engineId,
    String? method,
    String? responseStatus,
    int? latencyMs,
    Object? traceHead,
    Object? traceBody,
  }) {
    if ((level == 'API' || source == 'api') && !settings.enableApiLogging) {
      return;
    }
    if (level == 'DEBUG' && !settings.enableDebugLogging) {
      return;
    }
    _events.add(
      EventLogEntry(
        timestamp: DateTime.now(),
        level: level,
        category: category,
        message: DiagnosticSafety.text(message),
        profileId:
            profileId ?? (includeSelectionContext ? selectedProfile?.id : null),
        bucketName: bucketName ??
            (includeSelectionContext ? selectedBucket?.name : null),
        objectKey:
            objectKey ?? (includeSelectionContext ? selectedObject?.key : null),
        source: source,
        requestId: requestId,
        parentRequestId: parentRequestId,
        tracePhase: tracePhase,
        engineId: engineId,
        method: method,
        responseStatus: responseStatus,
        latencyMs: latencyMs,
        traceHead: DiagnosticSafety.trace(traceHead),
        traceBody: DiagnosticSafety.trace(traceBody),
      ),
    );
  }

  void _debug({
    required String category,
    required String message,
  }) {
    _addEvent(
      level: 'DEBUG',
      category: category,
      message: message,
      source: 'debug',
    );
  }

  void _attachEngineLogSink() {
    if (_engineLogSinkAttached || _engineService is! EngineLogSinkRegistrant) {
      return;
    }
    final registrant = _engineService as EngineLogSinkRegistrant;
    registrant.setLogSink((entry) {
      _addEvent(
        level: entry.level,
        category: entry.category,
        message: entry.message,
        profileId: entry.profileId,
        bucketName: entry.bucketName,
        objectKey: entry.objectKey,
        source: entry.source,
        requestId: entry.requestId,
        tracePhase: entry.tracePhase,
        engineId: entry.engineId,
        method: entry.method,
        responseStatus: entry.responseStatus,
        latencyMs: entry.latencyMs,
        traceHead: entry.traceHead,
        traceBody: entry.traceBody,
      );
      _notifyBusyLineAppended();
    });
    _engineLogSinkAttached = true;
  }

  Future<void> deleteSelectedBucket() async {
    final bucket = selectedBucket;
    if (bucket == null) {
      return;
    }
    await deleteBucketByName(bucket.name);
  }

  Future<void> deleteBucketByName(
    String bucketName, {
    bool force = false,
  }) async {
    final profile = selectedProfile;
    final bucket = _bucketByName(bucketName);
    if (profile == null || bucket == null) {
      return;
    }
    await _runBusy(
      force ? 'force-delete-bucket' : 'delete-bucket',
      force
          ? 'Force deleting bucket ${bucket.name}...'
          : 'Deleting bucket ${bucket.name}...',
      () async {
        await _guard('Buckets', () async {
          try {
            if (force) {
              await _forceDeleteBucketContents(bucket.name);
            }
            await _engineService.deleteBucket(
              engineId: activeEngineId,
              profile: profile,
              bucketName: bucket.name,
            );
          } on EngineException catch (error) {
            if (!force && _isBucketNotEmpty(error)) {
              bannerMessage =
                  'Bucket ${bucket.name} is not empty. Use Force delete to clear objects first.';
              _addEvent(
                level: 'WARN',
                category: 'Buckets',
                message:
                    'Delete bucket ${bucket.name} was blocked because the bucket is not empty.',
                profileId: profile.id,
                bucketName: bucket.name,
                source: 'bucket-admin',
              );
              notifyListeners();
              return;
            }
            rethrow;
          }
          buckets = buckets.where((item) => item.name != bucket.name).toList();
          _clearBucket();
          selectedBucket = buckets.isEmpty ? null : buckets.first;
          adminState = null;
          bannerMessage = 'Deleted bucket ${bucket.name}.';
          _addEvent(
            level: 'INFO',
            category: 'Buckets',
            message: 'Deleted bucket ${bucket.name}.',
            includeSelectionContext: true,
            bucketName: bucket.name,
            source: 'bucket-admin',
          );
          if (selectedBucket != null) {
            await refreshObjects();
            await refreshBucketAdminState();
          } else {
            objects = const [];
            versions = const [];
            selectedObject = null;
            selectedObjectDetails = null;
            selectedObjectPreview = null;
            currentPrefix = '';
            _syncObjectFilterWithPrefix();
            notifyListeners();
          }
        });
      },
    );
  }

  /// Directory paths returned by a provider, see [_rememberListedPaths].
  final _listedStoragePaths = <String>{};

  /// Counts completed reads of the bucket admin state, so a form can tell a
  /// fresh read from a failed or skipped one before it replaces a document.
  int bucketAdminReads = 0;

  Future<void> refreshBucketAdminState(
      {bool cancellableListing = false}) async {
    final engineId = activeEngineId;
    final profile = selectedProfile;
    final bucket = selectedBucket;
    // A duplicate action does not supersede the request already in flight.
    if (profile != null &&
        bucket != null &&
        isBusy('refresh-bucket-admin') &&
        _actionScopes[_busyTaskIds['refresh-bucket-admin']]?.superseded !=
            true) {
      return;
    }
    final requestId = ++_bucketAdminRequestSequence;
    bool isCurrent() =>
        requestId == _bucketAdminRequestSequence &&
        activeEngineId == engineId &&
        sameStorageTarget(selectedProfile, profile) &&
        selectedBucket?.name == bucket?.name;
    if (profile == null || bucket == null) {
      adminState = null;
      notifyListeners();
      return;
    }
    var superseded = false;
    await _runBusy('refresh-bucket-admin', 'Loading bucket admin state...',
        () async {
      await _guard('Buckets', () async {
        Future<BucketAdminState> request() =>
            _engineService.getBucketAdminState(
              engineId: engineId,
              profile: profile,
              bucketName: bucket.name,
            );
        final BucketAdminState result;
        try {
          result = cancellableListing
              ? await _awaitListing(request)
              : await request();
        } catch (_) {
          if (!isCurrent()) {
            superseded = true;
            return;
          }
          rethrow;
        }
        if (!isCurrent()) {
          superseded = true;
          return;
        }
        adminState = result;
        bucketAdminReads += 1;
        notifyListeners();
      });
    });
    // A refresh for the newly selected bucket was skipped while this one was
    // in flight; load it now instead of leaving the previous bucket's state.
    if (superseded &&
        requestId == _bucketAdminRequestSequence &&
        selectedProfile != null &&
        selectedBucket != null) {
      await refreshBucketAdminState(cancellableListing: cancellableListing);
    }
  }

  Future<void> setBucketVersioning(bool enabled) async {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (profile == null || bucket == null) {
      return;
    }
    await _runBusy('bucket-versioning', 'Updating bucket versioning...',
        () async {
      await _guard('Buckets', () async {
        adminState = await _engineService.setBucketVersioning(
          engineId: activeEngineId,
          profile: profile,
          bucketName: bucket.name,
          enabled: enabled,
        );
        _addEvent(
          level: 'INFO',
          category: 'Buckets',
          message:
              'Set bucket versioning for ${bucket.name} to ${enabled ? 'enabled' : 'suspended'}.',
          includeSelectionContext: true,
          source: 'bucket-admin',
        );
        notifyListeners();
      });
    }, doneMessage: 'Updated bucket versioning.');
  }

  Future<void> saveBucketPolicy(String policyJson) async {
    await _mutateBucketAdmin(
      actionKey: 'bucket-policy',
      busyMessage: 'Saving bucket policy...',
      doneMessage: 'Bucket policy saved.',
      operation: (profile, bucket) => _engineService.putBucketPolicy(
        engineId: activeEngineId,
        profile: profile,
        bucketName: bucket.name,
        policyJson: policyJson,
      ),
    );
  }

  Future<void> saveBucketLifecycle(String lifecycleJson) async {
    await _mutateBucketAdmin(
      actionKey: 'bucket-lifecycle',
      busyMessage: 'Saving lifecycle configuration...',
      doneMessage: 'Lifecycle policy saved.',
      operation: (profile, bucket) => _engineService.putBucketLifecycle(
        engineId: activeEngineId,
        profile: profile,
        bucketName: bucket.name,
        lifecycleJson: lifecycleJson,
        transitionDefaultMinimumObjectSize:
            adminState?.transitionDefaultMinimumObjectSize,
      ),
    );
  }

  Future<void> saveBucketCors(String corsJson) async {
    await _mutateBucketAdmin(
      actionKey: 'bucket-cors',
      busyMessage: 'Saving CORS configuration...',
      operation: (profile, bucket) => _engineService.putBucketCors(
        engineId: activeEngineId,
        profile: profile,
        bucketName: bucket.name,
        corsJson: corsJson,
      ),
    );
  }

  Future<void> deleteBucketCors() => _mutateBucketAdmin(
        actionKey: 'bucket-cors',
        busyMessage: 'Removing CORS configuration...',
        operation: (profile, bucket) => _engineService.deleteBucketCors(
          engineId: activeEngineId,
          profile: profile,
          bucketName: bucket.name,
        ),
      );

  Future<void> saveBucketEncryption(String encryptionJson) async {
    await _mutateBucketAdmin(
      actionKey: 'bucket-encryption',
      busyMessage: 'Saving encryption configuration...',
      operation: (profile, bucket) => _engineService.putBucketEncryption(
        engineId: activeEngineId,
        profile: profile,
        bucketName: bucket.name,
        encryptionJson: encryptionJson,
      ),
    );
  }

  Future<void> deleteBucketEncryption() async {
    await _mutateBucketAdmin(
      actionKey: 'bucket-encryption',
      busyMessage: 'Removing explicit encryption configuration...',
      operation: (profile, bucket) => _engineService.deleteBucketEncryption(
        engineId: activeEngineId,
        profile: profile,
        bucketName: bucket.name,
      ),
    );
  }

  Future<void> saveBucketTags(Map<String, String> tags) async {
    await _mutateBucketAdmin(
      actionKey: 'bucket-tags',
      busyMessage: 'Saving bucket tags...',
      doneMessage: 'Bucket tags saved.',
      operation: (profile, bucket) => _engineService.putBucketTagging(
        engineId: activeEngineId,
        profile: profile,
        bucketName: bucket.name,
        tags: tags,
      ),
    );
  }

  /// Provider-aware administration uses the desktop reference adapter. Profiles
  /// stay in memory; only their IDs may appear in job history.
  Future<Map<String, Object?>> storageAction(
    String action, {
    Map<String, Object?> arguments = const {},
    EndpointProfile? profile,
    EndpointProfile? destinationProfile,
  }) async {
    final source = profile ?? selectedProfile;
    if (source == null) throw StateError('Select an endpoint first.');
    final requiresEmptySource = _guardVaultStorageAction(
        action, arguments, destinationProfile ?? source,
        sameProfile:
            destinationProfile == null || destinationProfile.id == source.id);
    if (requiresEmptySource) {
      arguments = {...arguments, 'requireEmptySource': true};
    }
    ActionScope.current?.check();
    if (source.endpointType.isGoogleCloudStorage) {
      final service = _engineService;
      if (service is! NativeProviderActions) {
        throw const EngineException(
            code: ErrorCode.unsupportedFeature,
            message:
                'Native Cloud Storage actions require a compatible desktop engine.');
      }
      // The interface is unrelated to EngineService, so the check above
      // cannot promote the variable.
      return (service as NativeProviderActions).nativeProviderAction(
          engineId: activeEngineId,
          profile: source,
          action: action,
          arguments: arguments,
          destinationProfile: destinationProfile);
    }
    if (action == 'presignVersion' &&
        arguments['bucketName'] is String &&
        arguments['key'] is String &&
        _usesCustomerEncryption(
          source,
          arguments['bucketName'] as String,
          arguments['key'] as String,
        )) {
      throw const EngineException(
        code: ErrorCode.unsupportedFeature,
        message:
            'Objects encrypted with a customer key cannot be shared through a presigned URL.',
      );
    }
    if (action == 'copyObject' && !arguments.containsKey('encryption')) {
      final bucket = arguments['sourceBucketName'] as String?;
      final key = arguments['sourceKey'] as String?;
      if (bucket != null && key != null) {
        final info =
            _objectEncryption[_encryptionIdentity(source, bucket, key)];
        if (info?.isCustomerKey == true) await ensureEncryptionKeyStore();
        final encryption = _preservedEncryption(info);
        if (encryption != null) {
          await _requireEncryptionCapability(
            destinationProfile ?? source,
            activeEngineId,
            encryption,
          );
          arguments = {
            ...arguments,
            'encryption': encryption,
            if (encryption.mode.isCustomerKey) 'sourceEncryption': encryption,
          };
        }
      }
    }
    final service = _engineService;
    if (!AppPlatform.isMobile &&
        activeEngineId == 'rust-raw' &&
        destinationProfile == null &&
        rustRawStorageActions.contains(action) &&
        service is NativeProviderActions &&
        (source.endpointType == EndpointProfileType.s3Compatible ||
            source.endpointType == EndpointProfileType.awsS3)) {
      return (service as NativeProviderActions).nativeProviderAction(
        engineId: activeEngineId,
        profile: source,
        action: action,
        arguments: arguments,
      );
    }
    final result = await service.storageAction(
        profile: source,
        action: action,
        arguments: arguments,
        destinationProfile: destinationProfile);
    if (action == 'listDirectories') {
      _rememberListedPaths(source, arguments['bucketName'], result['items']);
    }
    return result;
  }

  Future<void> applyAccessPreset(String policy, String expectedPolicy,
      {String? acl}) async {
    final bucket = selectedBucket;
    if (bucket == null) return;
    await _runBusy(
      'access-preset',
      'Applying access preset...',
      () async {
        await storageAction('putAccess', arguments: {
          'bucketName': bucket.name,
          'policyJson': policy,
          'expectedPolicyJson': expectedPolicy,
          if (acl != null) 'acl': acl,
        });
        await refreshBucketAdminState();
      },
      doneMessage: 'Access preset applied.',
    );
  }

  Future<void> deleteGeneration(ObjectVersionEntry version) async {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (profile == null || bucket == null) return;
    await _runBusy('delete-generation', 'Deleting generation...', () async {
      await _guard('Versions', () async {
        final result = await _engineService.deleteObjectVersions(
          engineId: activeEngineId,
          profile: profile,
          bucketName: bucket.name,
          versions: [
            ObjectVersionRef(key: version.key, versionId: version.versionId),
          ],
        );
        if (result.failureCount > 0) {
          throw const EngineException(
            code: ErrorCode.partialBatchFailure,
            message: 'The generation could not be deleted.',
          );
        }
        await refreshObjects();
      });
    });
  }

  Future<void> loadMoreVersions() async {
    if (isBusy('more-versions')) return;
    final requestId = ++_versionPageRequestSequence;
    final engineId = activeEngineId;
    final profile = selectedProfile;
    final bucket = selectedBucket;
    final objectKey = selectedObject?.key;
    final prefix = currentPrefix;
    final cursor = versionCursor;
    final options = versionBrowserOptions;
    bool isCurrent() =>
        requestId == _versionPageRequestSequence &&
        activeEngineId == engineId &&
        selectedProfile?.id == profile?.id &&
        selectedBucket?.name == bucket?.name &&
        selectedObject?.key == objectKey &&
        currentPrefix == prefix &&
        identical(versionBrowserOptions, options);
    if (profile == null || bucket == null || !versionCursor.hasMore) return;
    await _runBusy('more-versions', 'Loading more versions...', () async {
      await _guard('Versions', () async {
        final ObjectVersionListResult page;
        try {
          var storedOptions = options;
          if (_versionPrefixNeedsTranslation(options)) {
            storedOptions = await _versionOptionsForStorage(options);
            if (!isCurrent()) return;
          }
          page = await _engineService.listObjectVersions(
              engineId: engineId,
              profile: profile,
              bucketName: bucket.name,
              key: objectKey,
              cursor: cursor,
              options: storedOptions);
        } catch (_) {
          if (!isCurrent()) return;
          rethrow;
        }
        if (!isCurrent()) return;
        _appendVersions(page.items);
        if (cursor.value != null) _visitedVersionCursors.add(cursor.value!);
        final next = page.cursor;
        if (next.hasMore &&
            (next.value == null ||
                next.value!.isEmpty ||
                _visitedVersionCursors.contains(next.value))) {
          versionCursor = const ListCursor(value: null, hasMore: false);
          _addEvent(
              level: 'WARN',
              category: 'Versions',
              message:
                  'The endpoint returned a missing or repeated version continuation token. Loaded versions are retained.',
              source: 'version-browser');
        } else {
          versionCursor = next;
        }
      });
    });
  }

  final Future<BucketCopyJournal> Function() _bucketCopyJournalProvider;

  void _setBucketCopyCount(int count) {
    final activity = _bannerActivity;
    if (activity == null ||
        activity.actionKey != 'copy-bucket' ||
        activity.count == count) {
      return;
    }
    _bannerActivity = (
      kind: activity.kind,
      actionKey: activity.actionKey,
      count: count,
      done: activity.done,
      cancelled: activity.cancelled,
      message: activity.message,
    );
  }

  Future<void> copyBucketContents({
    required String sourceBucketName,
    required String destinationBucketName,
    EndpointProfile? destinationProfile,
    EndpointProfile? sourceProfile,
    bool createDestinationIfMissing = false,
    String conflictPolicy = 'skip',
    String prefix = '',
    bool resume = false,
    bool includeHistory = false,
    List<String> configurationSections = const [],
    Future<bool> Function(Map<String, Object?> plan)? reviewPlan,
    Future<String?> Function(Map<String, Object?> outcome)?
        resolveHistoryOutcome,
  }) async {
    final profile = sourceProfile ?? selectedProfile;
    if (profile == null) return;
    final destination = destinationProfile ?? profile;
    final bucket = destinationBucketName.trim();
    String endpoint(EndpointProfile p) =>
        p.endpointType == EndpointProfileType.azureBlob && p.endpointUrl.isEmpty
            ? azureEndpointForAccount(p.accessKey)
            : p.endpointType.isGoogleCloudStorage && p.endpointUrl.isEmpty
                ? 'https://storage.googleapis.com'
                : p.endpointUrl;
    String endpointIdentity(EndpointProfile p) {
      final uri = Uri.parse(endpoint(p));
      return jsonEncode([
        uri.scheme.toLowerCase(),
        uri.host.toLowerCase(),
        uri.port,
        uri.path.replaceAll(RegExp(r'/+$'), '')
      ]);
    }

    final sameEndpoint =
        endpointIdentity(profile) == endpointIdentity(destination) ||
            (profile.endpointType == EndpointProfileType.awsS3 &&
                destination.endpointType == EndpointProfileType.awsS3 &&
                profile.region.startsWith('cn-') ==
                    destination.region.startsWith('cn-') &&
                profile.region.startsWith('us-gov-') ==
                    destination.region.startsWith('us-gov-'));
    if (bucket.isEmpty || (sameEndpoint && bucket == sourceBucketName)) {
      bannerMessage = 'Choose a different destination bucket or endpoint.';
      notifyListeners();
      return;
    }
    await _runBusy('copy-bucket',
        'Copying $sourceBucketName to ${destination.name}/$bucket...',
        () async {
      await _guard('Buckets', () async {
        _guardVaultCopyPrefix(profile, sourceBucketName, prefix);
        final journal = await _bucketCopyJournalProvider();
        final configuration = <String, Object?>{
          'sourceProfileId': profile.id,
          'destinationProfileId': destination.id,
          'sourceEndpoint': endpointIdentity(profile),
          'destinationEndpoint': endpointIdentity(destination),
          'sourceBucket': sourceBucketName,
          'destinationBucket': bucket,
          'prefix': prefix,
          'conflictPolicy': conflictPolicy,
          if (includeHistory) 'includeHistory': true,
          if (configurationSections.isNotEmpty)
            'configurationSections': configurationSections,
        };
        final checkpoint = resume ? await journal.read(configuration) : null;
        if (resume && checkpoint == null) {
          throw StateError('No saved bucket-copy checkpoint was found.');
        }
        if (createDestinationIfMissing) {
          await storageAction('ensureBucket', profile: destination, arguments: {
            'bucketName': bucket,
            if (includeHistory) 'versioningEnabled': true
          });
        }
        final references = <String, Object?>{
          'sourceBucketName': sourceBucketName,
          'destinationBucketName': bucket,
          'prefix': prefix,
        };
        Future<Map<String, Object?>> workflow(
                String action, Map<String, Object?> args) =>
            storageAction(action,
                profile: profile,
                destinationProfile: destination,
                arguments: {...references, ...args});
        String? configurationPlanId =
            checkpoint?['configurationPlanId'] as String?;
        var contentComplete = checkpoint?['contentComplete'] == true;
        if (configurationSections.isNotEmpty && configurationPlanId == null) {
          final plan = await workflow('planBucketConfigurationCopy',
              {'sections': configurationSections});
          if (reviewPlan == null || !await reviewPlan(plan)) return;
          if ((plan['blocked'] as List? ?? []).isNotEmpty) {
            throw StateError(
                'Some configuration changes are blocked. Select supported sections and review again.');
          }
          configurationPlanId = plan['planId'] as String;
        }
        Future<void> applyConfiguration() async {
          if (configurationPlanId == null) return;
          final result = await workflow(
              'applyBucketConfigurationCopy', {'planId': configurationPlanId});
          if (result['status'] != 'completed') {
            throw StateError(
                'Configuration copy did not complete: ${result['status']}');
          }
        }

        if (includeHistory) {
          var recoveryId = checkpoint?['historyRecoveryId'] as String?;
          if (recoveryId == null) {
            final plan = await workflow('planHistoryCopy', {});
            if (reviewPlan == null || !await reviewPlan(plan)) return;
            recoveryId = plan['recoveryId'] as String;
          }
          Future<void> saveHistory() => journal.write({
                'configuration': configuration,
                'historyRecoveryId': recoveryId,
                'configurationPlanId': configurationPlanId,
                'contentComplete': contentComplete,
              });
          await saveHistory();
          Map<String, Object?> result = {};
          if (!contentComplete) {
            while (true) {
              ActionScope.current?.check();
              result = await workflow('resumeHistoryCopy',
                  {'recoveryId': recoveryId, 'maxEntries': 25});
              _setBucketCopyCount(
                  (result['completedCount'] as num?)?.toInt() ?? 0);
              bannerMessage =
                  'Copied ${result['completedCount'] ?? 0} history entries; recovery $recoveryId';
              notifyListeners();
              if (result['status'] == 'completed') break;
              if (result['status'] == 'outcomeUnknown') {
                final resolvedVersion =
                    await resolveHistoryOutcome?.call(result);
                if (resolvedVersion == null || resolvedVersion.isEmpty) {
                  throw StateError(
                      'Copy paused with an uncertain write. Recovery $recoveryId. Resume after inspecting the destination version.');
                }
                await workflow('resolveHistoryCopy', {
                  'recoveryId': recoveryId,
                  'destinationVersionId': resolvedVersion
                });
              } else if (result['status'] != 'running') {
                throw StateError(
                    'History copy paused: ${result['status']}. Recovery $recoveryId.');
              }
            }
            contentComplete = true;
            await saveHistory();
          }
          await applyConfiguration();
          await journal.clear();
          bannerMessage =
              'Version history copied to ${destination.name}/$bucket. Version IDs were mapped to new destination IDs. Recovery: $recoveryId.';
          _addEvent(
              level: 'INFO',
              category: 'Buckets',
              message: bannerMessage!,
              profileId: profile.id,
              bucketName: sourceBucketName,
              source: 'bucket-copy');
          return;
        }
        Map<String, Object?>? cursor = checkpoint?['cursor'] is Map
            ? Map<String, Object?>.from(checkpoint!['cursor'] as Map)
            : null;
        final completed =
            Set<String>.from(checkpoint?['completed'] as List? ?? []);
        var copied = (checkpoint?['copied'] as num?)?.toInt() ?? 0;
        _setBucketCopyCount(copied);
        var skipped = (checkpoint?['skipped'] as num?)?.toInt() ?? 0;
        var failed = 0, bytes = (checkpoint?['bytes'] as num?)?.toInt() ?? 0;
        Future<void> save({String? inFlight}) => journal.write({
              'configuration': configuration,
              if (configurationPlanId != null)
                'configurationPlanId': configurationPlanId,
              if (contentComplete) 'contentComplete': true,
              'cursor': cursor,
              'completed': completed.toList(),
              'copied': copied,
              'skipped': skipped,
              'bytes': bytes,
              'inFlight': inFlight,
              'updatedAt': DateTime.now().toUtc().toIso8601String(),
            });
        if (checkpoint?['inFlight'] != null && conflictPolicy != 'skip') {
          throw StateError(
              'The last copy of ${checkpoint!['inFlight']} has an unknown outcome. Inspect the destination, then start a new copy with Skip existing keys.');
        }
        await save();
        final failures = <String>[];
        final seenCursors = <String>{};
        if (!contentComplete) {
          do {
            ActionScope.current?.check();
            final page = await storageAction('listObjects',
                profile: profile,
                arguments: {
                  'bucketName': sourceBucketName,
                  'prefix': prefix,
                  'flat': true,
                  if (cursor != null) 'cursor': cursor
                });
            final pageCursor = page['nextCursor'] ?? page['cursor'];
            if (page['items'] is! List ||
                pageCursor is! Map ||
                pageCursor['hasMore'] is! bool) {
              throw StateError(
                  'The endpoint returned an incomplete listing result. Copy stopped.');
            }
            for (final raw in page['items'] as List) {
              ActionScope.current?.check();
              final item = Map<String, Object?>.from(raw as Map);
              final key = item['key'] as String;
              final identity = jsonEncode([key, item['etag'], item['size']]);
              if (completed.contains(identity)) continue;
              await save(inFlight: key);
              // Flat listings contain actual zero-byte folder-marker objects too.
              try {
                final outcome = await storageAction('copyObject',
                    profile: profile,
                    destinationProfile: destination,
                    arguments: {
                      'sourceBucketName': sourceBucketName,
                      'sourceKey': key,
                      'destinationBucketName': bucket,
                      'destinationKey': key,
                      'conflictPolicy': conflictPolicy,
                      if (item['etag'] != null)
                        'expectedSourceETag': item['etag'],
                    });
                if (outcome['status'] == 'cancelled') {
                  throw const ListingCancelled();
                }
                if (outcome['status'] == 'unknown') {
                  throw StateError(
                      'Copy outcome unknown. Inspect the destination before retrying.');
                }
                final failuresInResult =
                    (outcome['failureCount'] as num?)?.toInt() ?? 0;
                if (failuresInResult > 0) {
                  throw StateError('${outcome['failures']}');
                }
                if (outcome['skipped'] == true ||
                    (outcome['skipped'] is num &&
                        (outcome['skipped'] as num) > 0)) {
                  skipped++;
                } else {
                  if (outcome['successCount'] != 1) {
                    throw StateError(
                        'Copy outcome is unknown. Inspect the destination before retrying.');
                  }
                  copied++;
                  bytes += (outcome['bytesCopied'] as num?)?.toInt() ?? 0;
                }
                completed.add(identity);
                await save();
              } on ListingCancelled {
                rethrow;
              } catch (error) {
                failed++;
                if (failures.length < 50) {
                  failures
                      .add('$key: ${DiagnosticSafety.text(error.toString())}');
                }
                throw StateError(
                    'Copy stopped at $key after $copied completed and $skipped skipped objects. ${DiagnosticSafety.text(error.toString())}');
              }
              bannerMessage =
                  'Copied $copied · skipped $skipped · failed $failed · $bytes bytes';
              _setBucketCopyCount(copied);
              notifyListeners();
            }
            if (failed > 0) {
              await save();
              throw StateError(
                  'Copy stopped after $failed failures. Completed objects in this page are checkpointed. ${failures.join(' | ')}');
            }
            completed.clear();
            cursor = Map<String, Object?>.from(pageCursor);
            if (cursor['hasMore'] != true) break;
            await save();
            if (seenCursors.length >= 64) seenCursors.remove(seenCursors.first);
            if (!seenCursors.add(jsonEncode(cursor))) {
              throw StateError(
                  'Endpoint repeated its listing cursor. Copy stopped.');
            }
          } while (true);
        }
        contentComplete = true;
        await save();
        await applyConfiguration();
        await journal.clear();
        final summary =
            'Copied $copied objects to ${destination.name}/$bucket; skipped $skipped; failed $failed.';
        bannerMessage = summary;
        _addEvent(
            level: failed == 0 ? 'INFO' : 'ERROR',
            category: 'Buckets',
            message:
                '$summary${failures.isEmpty ? '' : '\n${failures.join('\n')}'}',
            profileId: profile.id,
            bucketName: sourceBucketName,
            source: 'bucket-copy');
        if (failed > 0) throw StateError(summary);
      });
    }, itemCount: 0);
  }

  void _replaceTransfer(TransferJob updated) => _transfers.upsert(updated);

  EndpointProfile? _selectBootstrapProfile() {
    if (profiles.isEmpty) {
      return null;
    }
    if (settings.defaultProfileId.isNotEmpty) {
      for (final profile in profiles) {
        if (profile.id == settings.defaultProfileId) return profile;
      }
    }
    if (_initialSelectedProfileId == null) {
      return profiles.first;
    }
    return profiles.firstWhere(
      (profile) => profile.id == _initialSelectedProfileId,
      orElse: () => profiles.first,
    );
  }

  void _syncObjectFilterWithPrefix() {
    if (objectFilterMode == BrowserFilterMode.prefix) {
      objectFilterValue = visiblePrefix(currentPrefix);
    }
  }

  void _resetObjectPagination() {
    objectPage = 1;
    if (!showAllObjects && visibleObjects.length <= objectPageSize) {
      objectPage = 1;
    }
  }

  Future<bool> _persistState({
    Set<String> explicitProfileIds = const {},
    bool allowCredentialStoreRecovery = false,
  }) async {
    final repository = _appStateRepository;
    if (repository == null) {
      persistenceState.record(false);
      return false;
    }
    final durableProfiles = <EndpointProfile>[
      for (final profile in profiles)
        if (explicitProfileIds.contains(profile.id) ||
            persistenceState.profileSaved(profile.id) != false)
          profile
        else if (_persistedProfiles.containsKey(profile.id))
          _persistedProfiles[profile.id]!,
    ];
    try {
      await repository.saveState(
        settings: settings,
        profiles: durableProfiles,
        selectedProfileId: selectedProfile?.id,
        allowCredentialStoreRecovery: allowCredentialStoreRecovery,
      );
      _persistedProfiles
        ..clear()
        ..addEntries(
            durableProfiles.map((profile) => MapEntry(profile.id, profile)));
      for (final id in explicitProfileIds) {
        persistenceState.recordProfile(id, true);
      }
      persistenceState.record(true);
      return true;
    } on CredentialStoreException catch (error) {
      persistenceState.record(false);
      _credentialStoreError = error.message;
      _addEvent(
        level: 'ERROR',
        category: 'Persistence',
        message: 'Failed to persist application state: $error',
        source: 'persistence',
      );
      return false;
    } catch (error) {
      persistenceState.record(false);
      _addEvent(
        level: 'ERROR',
        category: 'Persistence',
        message: 'Failed to persist application state: $error',
        source: 'persistence',
      );
      return false;
    }
  }

  String _nextTaskId(String prefix) {
    _taskSequence += 1;
    return '$prefix-${DateTime.now().millisecondsSinceEpoch}-$_taskSequence';
  }

  BrowserTaskRecord? _taskById(String id) => _tasks.byId(id);

  BucketSummary? _bucketByName(String name) {
    for (final bucket in buckets) {
      if (bucket.name == name) {
        return bucket;
      }
    }
    return null;
  }

  ObjectEntry? _objectByKey(String key) {
    for (final entry in objects) {
      if (entry.key == key) {
        return entry;
      }
    }
    return null;
  }

  void _upsertTask(BrowserTaskRecord task) {
    _countJob(_tasks.byId(task.id), -1);
    _tasks.upsert(task);
    _countJob(task, 1);
  }

  void _trackTransferJob(TransferJob job) {
    ActionScope.current?.transferId ??= job.id;
    if (job.status == 'completed' || job.status == 'unknown') {
      _retryTransfers.remove(job.id);
      _unstartedTransfers.remove(job.id);
    }
    _jobEngineOwners.putIfAbsent(
        job.id, () => ActionScope.current?.engineId ?? activeEngineId);
    final currentTask = _taskById(job.id);
    final prep = _busyTaskIds[job.direction];
    if (prep != null && const {'upload', 'download'}.contains(job.direction)) {
      _countJob(_tasks.byId(prep), -1);
      _tasks.remove(prep);
      if (selectedTaskId == prep) selectedTaskId = job.id;
      if (const {'queued', 'running', 'paused', 'cancelling'}.contains(job.status)) {
        _foregroundTransferIds[job.direction] = job.id;
      } else if (_foregroundTransferIds[job.direction] == job.id) {
        _foregroundTransferIds.remove(job.direction);
      }
    }
    final now = DateTime.now();
    var rate = currentTask?.bytesPerSecond ?? 0.0;
    final previousTime = currentTask?.sampledAt;
    if (previousTime != null && currentTask?.bytesTransferred != null) {
      final seconds = now.difference(previousTime).inMicroseconds / 1000000;
      final bytes = job.bytesTransferred - currentTask!.bytesTransferred!;
      if (seconds > 0 && bytes >= 0) {
        final sample = bytes / seconds;
        rate = rate == 0 ? sample : rate + (2 / 11) * (sample - rate);
      }
    }
    _upsertTask(
      BrowserTaskRecord(
        id: job.id,
        kind: BrowserTaskKind.transfer,
        label: job.label,
        status: job.status,
        startedAt: currentTask?.startedAt ?? DateTime.now(),
        completedAt:
            ['running', 'queued', 'paused', 'cancelling'].contains(job.status)
                ? null
                : DateTime.now(),
        progress: job.progress,
        bytesPerSecond: rate,
        sampledAt: now,
        profileId: _pendingUploadRelists[job.id]?.profileId ??
            currentTask?.profileId ??
            selectedProfile?.id,
        bucketName: _pendingUploadRelists[job.id]?.bucketName ??
            currentTask?.bucketName ??
            selectedBucket?.name,
        outputLines: job.outputLines,
        bytesTransferred: job.bytesTransferred,
        totalBytes: job.totalBytes,
        strategyLabel: job.strategyLabel,
        currentItemLabel: job.currentItemLabel,
        itemCount: job.itemCount,
        itemsCompleted: job.itemsCompleted,
        partSizeBytes: job.partSizeBytes,
        partsCompleted: job.partsCompleted,
        partsTotal: job.partsTotal,
        canPause: job.canPause,
        canResume: job.canResume,
        canCancel: job.canCancel,
      ),
    );
    if (bannerTaskId == job.id) {
      bannerMessage = transferBannerMessage(job);
      bannerSeverity = const {'failed', 'error', 'unknown'}.contains(job.status)
          ? BannerSeverity.error
          : job.status == 'completed'
              ? BannerSeverity.success
              : BannerSeverity.info;
    }
    if (['running', 'queued'].contains(job.status)) {
      _transferNotifyTimer ??= Timer(
          Duration(milliseconds: settings.performance.progressIntervalMs), () {
        _transferNotifyTimer = null;
        if (!_disposed) notifyListeners();
      });
    } else {
      _transferNotifyTimer?.cancel();
      _transferNotifyTimer = null;
      notifyListeners();
    }
  }

  bool _disposed = false;
  Timer? _transferNotifyTimer;
  void _handleTransferJobUpdate(TransferJob job) {
    job = _safeDownloadJob(job);
    job = preserveTransferCancellation(_transfers.byId(job.id), job);
    if (_uploadBatch?.consume(job) ?? false) return;
    if (_downloadBatch?.consume(job) ?? false) return;
    if (_busyActions.contains(job.direction)) {
      final active = _actionScopes[_busyTaskIds[job.direction]];
      if (active != null && _bannerOwner == active.owner) {
        bannerTaskId = job.id;
      }
      if (const {'running', 'queued', 'paused'}.contains(job.status) &&
          _actionScopes[_busyTaskIds[job.direction]]?.isCancelled == true) {
        job = job.copyWith(
            status: 'cancelling', canCancel: false, canPause: false, canResume: false);
      }
    }
    _replaceTransfer(job);
    _trackTransferJob(job);
    _maybeRelistAfterUpload(job);
  }

  void _maybeRelistAfterUpload(TransferJob job) {
    if (job.direction != 'upload') {
      return;
    }
    final status = job.status.toLowerCase();
    final partial = (status == 'cancelled' || status == 'canceled') &&
        (job.itemsCompleted ?? 0) > 0;
    if (!partial &&
        const {'failed', 'error', 'cancelled', 'canceled', 'unknown'}
            .contains(status)) {
      _pendingUploadRelists.remove(job.id);
      return;
    }
    if (status != 'completed' && !partial) {
      return;
    }
    final pending = _pendingUploadRelists.remove(job.id);
    if (pending == null || !settings.relistObjectsAfterMutation) {
      return;
    }
    // A stopped transfer can still have committed files to show.
    // The relist survives cancellation, but cannot take the banner from
    // another action that started after this upload.
    final relist = ActionScope(
        inheritParent: false,
        bannerOwner: ActionScope.current?.owner ??
            (bannerTaskId == job.id ? _bannerOwner : null));
    unawaited(relist
        .run(() => _relistObjectsAfterUpload(job, pending))
        .whenComplete(relist.dispose));
  }

  Future<void> _relistObjectsAfterUpload(
    TransferJob job,
    _PendingObjectRelist pending,
  ) async {
    bool isSelectedBucket() => selectedProfile?.id == pending.profileId &&
        selectedBucket?.name == pending.bucketName;
    if (_disposed || !isSelectedBucket() || isBusy('refresh-objects')) {
      return;
    }
    _addEvent(
      level: 'INFO',
      category: 'Objects',
      message:
          'Refreshing object list for prefix "${pending.prefix}" after upload ${job.id}.',
      includeSelectionContext: true,
      source: 'object-browser',
    );
    await refreshObjects(prefix: pending.prefix, listAll: pending.listAll);
    if (_disposed ||
        !isSelectedBucket() ||
        currentPrefix != pending.prefix ||
        ActionScope.current?.listingCancelled == true ||
        ActionScope.current?.failure != null ||
        objectListingError != null) {
      return;
    }
    // Keep the finished transfer indicator after the listing replaces it.
    bannerTaskId = job.id;
    bannerMessage = '${transferBannerMessage(job)} · object list refreshed';
    bannerSeverity = job.status == 'completed'
        ? BannerSeverity.success
        : BannerSeverity.info;
    notifyListeners();
  }

  void _trackBenchmarkRun(BenchmarkRun run, {required String profileId}) {
    selectedBenchmarkRunId ??= run.id;
    final currentTask = _taskById(run.id);
    _upsertTask(
      BrowserTaskRecord(
        id: run.id,
        kind: BrowserTaskKind.benchmark,
        label: 'Benchmark ${run.id}',
        status: run.status,
        startedAt: currentTask?.startedAt ?? run.startedAt,
        completedAt: run.completedAt,
        progress: _benchmarkProgressForRun(run),
        profileId: profileId,
        bucketName: run.config.bucketName,
        outputLines: run.liveLog,
        workspaceTab: WorkspaceTab.benchmark,
        canCancel: run.status == 'running' ||
            run.status == 'paused' ||
            run.status == 'starting',
      ),
    );
  }

  Future<void> _mutateBucketAdmin({
    required String actionKey,
    required String busyMessage,
    String? doneMessage,
    required Future<BucketAdminState> Function(
      EndpointProfile profile,
      BucketSummary bucket,
    ) operation,
  }) async {
    final profile = selectedProfile;
    final bucket = selectedBucket;
    if (profile == null || bucket == null) {
      return;
    }
    final capabilityKey = actionKey == 'bucket-tags'
        ? 'bucket.tagging'
        : actionKey.replaceFirst('bucket-', 'bucket.');
    if (profile.endpointType.isGoogleCloudStorage &&
        !profileCapability(capabilityKey)) {
      bannerMessage = profileCapabilityReason(capabilityKey);
      bannerSeverity = BannerSeverity.warning;
      notifyListeners();
      return;
    }
    await _runBusy(actionKey, busyMessage, () async {
      await _guard('Buckets', () async {
        final sectionName = switch (actionKey) {
          'bucket-policy' => 'GetBucketPolicy',
          'bucket-lifecycle' => 'GetBucketLifecycleConfiguration',
          'bucket-cors' => 'GetBucketCors',
          'bucket-encryption' => 'GetBucketEncryption',
          'bucket-tags' => 'GetBucketTagging',
          _ => ''
        };
        final section = adminState?.sections[sectionName];
        if (section is Map &&
            {'denied', 'error', 'unsupported', 'unknown'}
                .contains(section['state'])) {
          throw EngineException(
              code: ErrorCode.invalidConfig,
              message:
                  'Cannot safely replace configuration that could not be read. ${section['message'] ?? section['state']}');
        }
        adminState = await operation(profile, bucket);
        _addEvent(
          level: 'INFO',
          category: 'Buckets',
          message:
              'Updated ${actionKey.replaceFirst('bucket-', '')} for ${bucket.name}.',
          includeSelectionContext: true,
          source: 'bucket-admin',
        );
        notifyListeners();
      });
    }, doneMessage: doneMessage);
  }

  bool _isBucketNotEmpty(EngineException error) {
    final awsCode = error.details?['awsCode']?.toString().toLowerCase();
    final message = error.message.toLowerCase();
    return error.code == ErrorCode.objectConflict ||
        awsCode == 'bucketnotempty' ||
        message.contains('bucketnotempty') ||
        message.contains('not empty');
  }

  Future<void> _forceDeleteBucketContents(String bucketName) async {
    final profile = selectedProfile;
    if (profile == null) {
      return;
    }
    deleteAllConfig = deleteAllConfig.copyWith(bucketName: bucketName);
    deleteAllState = deleteAllState.copyWith(running: true);
    notifyListeners();
    deleteAllState = await _engineService.runDeleteAll(
      engineId: activeEngineId,
      profile: profile,
      config: deleteAllConfig,
    );
    if (deleteAllState.running || deleteAllState.exitCode != 0) {
      throw EngineException(
          code: ErrorCode.objectConflict,
          message:
              'Bucket cleanup did not complete: ${deleteAllState.lastStatus}');
    }
    _addEvent(
      level: (deleteAllState.exitCode == null || deleteAllState.exitCode == 0)
          ? 'INFO'
          : 'WARN',
      category: 'Buckets',
      message: deleteAllState.lastStatus,
      profileId: profile.id,
      bucketName: bucketName,
      source: 'bucket-admin',
    );
  }

  String objectContentType(ObjectEntry object) => _objectContentType(object);

  String _objectContentType(ObjectEntry object) {
    if (object.isFolder) {
      return 'inode/directory';
    }
    final key = visibleObjectName(object).toLowerCase();
    if (key.endsWith('.json')) {
      return 'application/json';
    }
    if (key.endsWith('.csv')) {
      return 'text/csv';
    }
    if (key.endsWith('.txt') ||
        key.endsWith('.log') ||
        key.endsWith('.md') ||
        key.endsWith('.yaml') ||
        key.endsWith('.yml')) {
      return 'text/plain';
    }
    if (key.endsWith('.html') || key.endsWith('.htm')) {
      return 'text/html';
    }
    if (key.endsWith('.xml')) {
      return 'application/xml';
    }
    if (key.endsWith('.css')) {
      return 'text/css';
    }
    if (key.endsWith('.js') || key.endsWith('.mjs') || key.endsWith('.jsx')) {
      return 'text/javascript';
    }
    if (key.endsWith('.ts') || key.endsWith('.tsx')) {
      return 'text/typescript';
    }
    if (sourcePreviewLanguage(key, null) != null) {
      return 'text/plain';
    }
    if (key.endsWith('.png')) {
      return 'image/png';
    }
    if (key.endsWith('.jpg') || key.endsWith('.jpeg')) {
      return 'image/jpeg';
    }
    if (key.endsWith('.gif')) {
      return 'image/gif';
    }
    if (key.endsWith('.webp')) {
      return 'image/webp';
    }
    if (key.endsWith('.mp4') || key.endsWith('.m4v')) {
      return 'video/mp4';
    }
    if (key.endsWith('.webm')) {
      return 'video/webm';
    }
    if (key.endsWith('.mov')) {
      return 'video/quicktime';
    }
    if (key.endsWith('.pdf')) {
      return 'application/pdf';
    }
    if (key.endsWith('.zip')) {
      return 'application/zip';
    }
    if (key.endsWith('.parquet')) {
      return 'application/parquet';
    }
    return 'application/octet-stream';
  }

  double _benchmarkProgressForRun(BenchmarkRun run) {
    if (run.status == 'completed' || run.status == 'stopped') {
      return 1;
    }
    if (run.status == 'paused' || run.status == 'running') {
      if (run.config.testMode == 'operation-count') {
        return (run.processedCount /
                run.config.operationCount.clamp(1, 1 << 30))
            .clamp(0, 1)
            .toDouble();
      }
      final elapsedSeconds = run.activeElapsedSeconds?.round() ??
          DateTime.now().difference(run.startedAt).inSeconds;
      return (elapsedSeconds / run.config.durationSeconds.clamp(1, 1 << 30))
          .clamp(0, 1)
          .toDouble();
    }
    return 0;
  }
}
