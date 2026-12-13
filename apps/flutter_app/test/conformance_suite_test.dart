import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:s3_browser_crossplat/conformance/conformance_bytes.dart';
import 'package:s3_browser_crossplat/conformance/conformance_export.dart';
import 'package:s3_browser_crossplat/conformance/conformance_models.dart';
import 'package:s3_browser_crossplat/conformance/conformance_suite.dart';
import 'package:s3_browser_crossplat/conformance/s3_op_executor.dart';

import 'conformance_fake.dart';

S3ConformanceSuite _suite(FakeExecutor executor,
        {ConformanceConfig? config, ConformanceCancellation? cancellation, String url = 'https://s3.example.test'}) =>
    S3ConformanceSuite(
      executor: executor,
      config: config ?? const ConformanceConfig(baseBucketName: 'odb-test'),
      endpoint: ConformanceEndpoint(endpointUrl: url, region: 'us-east-1', pathStyle: true),
      cancellation: cancellation,
      sleep: (_) async {},
      multipartPartSize: 64 * 1024,
    );

void main() {
  test('body generator matches the shared vectors', () {
    final vectors = jsonDecode(File('../../contracts/vectors/s3-conformance-body.json').readAsStringSync()) as Map;
    for (final item in (vectors['cases'] as List).cast<Map>()) {
      final data = ConformanceBytes.generate(item['size'] as int, item['seed'] as int);
      expect(ConformanceBytes.sha256Hex(data), item['sha256']);
      expect(data.take(8).map((b) => b.toRadixString(16).padLeft(2, '0')).join(), item['first8Hex']);
    }
  });

  test('checksums match known values', () {
    final data = utf8.encode('123456789');
    // Standard check values: CRC32 0xCBF43926, CRC32C 0xE3069283.
    expect(ConformanceBytes.crc32Base64(data), base64.encode([0xCB, 0xF4, 0x39, 0x26]));
    expect(ConformanceBytes.crc32cBase64(data), base64.encode([0xE3, 0x06, 0x92, 0x83]));
  });

  test('base bucket names are validated', () {
    expect(ConformanceConfig.validateBaseName('odb-conformance'), isNull);
    expect(ConformanceConfig.validateBaseName('Bad_Name'), isNotNull);
    expect(ConformanceConfig.validateBaseName('a'), isNotNull);
    expect(ConformanceConfig.validateBaseName('trailing-'), isNotNull);
    expect(ConformanceConfig.validateBaseName('x' * 41), isNotNull);
  });

  test('stages run in order and teardown deletes every bucket', () async {
    final executor = FakeExecutor();
    final run = await _suite(executor).run();
    final ops = executor.calls.map((c) => c.op).toList();
    // Preflight HEADs every planned name before anything is created.
    expect(ops.take(3), everyElement('HeadBucket'));
    final firstCreate = executor.calls.firstWhere((c) => c.op == 'CreateBucket');
    expect(firstCreate.input['Bucket'], startsWith('odb-test-std-'));
    final enable = executor.calls.indexWhere((c) =>
        c.op == 'PutBucketVersioning' && (c.input['VersioningConfiguration'] as Map)['Status'] == 'Enabled');
    final lastPhaseOne = run.checks.lastIndexWhere((c) => c.phase == ConformancePhase.standard);
    expect(enable, greaterThan(0));
    // The gate is recorded before versioning is enabled.
    expect(run.gatePassed, isNotNull);
    final gateIndex = run.checks.indexWhere((c) => c.id == 'versioning.gate');
    expect(gateIndex, greaterThan(lastPhaseOne));
    final lockCreate = executor.calls.indexWhere((c) => c.op == 'CreateBucket' && c.input['ObjectLockEnabledForBucket'] == true);
    expect(lockCreate, greaterThan(enable));
    expect(executor.calls[lockCreate].input['Bucket'], startsWith('odb-test-lock-'));
    expect(executor.buckets, isEmpty, reason: 'teardown must delete every bucket');
    expect(run.teardown?.bucketsRetained, isEmpty);
    expect(run.status, ConformanceRunStatus.completed);
    expect(run.checks.length, greaterThan(100));
    for (final check in run.checks) {
      for (final call in check.calls) {
        expect(call.latencyMs, 1.5);
      }
    }
  });

  test('a bucket the run did not create is never purged or deleted', () async {
    final executor = FakeExecutor()..collideFirstCreate = true;
    final run = await _suite(executor).run();
    expect(run.check('bucket.create')?.status, ConformanceStatus.fail);
    final collided = executor.collidedBucket!;
    expect(executor.buckets, contains(collided));
    expect(executor.objects[collided]?.keys, contains('precious.txt'));
    expect(executor.calls.where((c) => c.input['Bucket'] == collided && c.op.startsWith('Delete')), isEmpty);
  });

  test('names that cannot be confirmed unused are never created', () async {
    final executor = FakeExecutor()..headForbidden = true;
    final run = await _suite(executor).run();
    expect(run.status, ConformanceRunStatus.failed);
    expect(executor.calls.any((c) => c.op == 'CreateBucket'), isFalse);
  });

  test('a DeleteBucket that leaves the bucket in place is not reported clean', () async {
    final executor = FakeExecutor()..noOpDeleteBucket = true;
    final run = await _suite(executor).run();
    expect(run.teardown?.bucketsRetained, isNotEmpty);
    expect(run.teardown?.clean, isFalse);
  });

  test('the scrub backstop removes credentials and signing values', () {
    final scrubbed = scrubConformanceResult({
      'errorMessage': 'bad test key Signature=abc HTTPS://H.example/k?X-Amz-Signature=def ${'y' * 300}',
      'headers': {'location': 'https://h/k?X-Amz-Credential=AKID', 'etag': '"test"'},
      'output': {'TagSet': [{'Key': 'env', 'Value': 'test'}], 'Note': 'long-secret-value-0123456789'},
    }, ['test', 'long-secret-value-0123456789']);
    final message = scrubbed['errorMessage'] as String;
    expect(message.length, lessThanOrEqualTo(256));
    expect(message, isNot(contains(' test ')));
    expect(message, isNot(contains('abc')));
    expect(message, isNot(contains('def')));
    expect((scrubbed['headers'] as Map)['location'], 'https://h/k?[query]');
    // Short credentials are ordinary words in S3 data.
    expect((scrubbed['headers'] as Map)['etag'], '"test"');
    expect(jsonEncode(scrubbed['output']), contains('"Value":"test"'));
    expect(jsonEncode(scrubbed['output']), isNot(contains('long-secret-value')));
  });

  test('error codes survive redaction and quoted signing values do not', () {
    final scrubbed = scrubConformanceResult({
      'errorCode': 'AccessDenied',
      'errorMessage': 'Denied: Signature="abc123" "X-Amz-Credential":"AKID/x"',
      'headers': {'x-amz-request-id': 'req-Denied'},
    }, ['Denied']);
    expect(scrubbed['errorCode'], 'AccessDenied');
    final unknown = scrubConformanceResult(
        {'errorCode': 'RejectedLongCredentialValue123'}, ['LongCredentialValue123']);
    expect(unknown['errorCode'], 'Rejected[redacted]');
    // An exact credential is removed even when it looks like a known code;
    // a credential that is only a substring of a code leaves the code intact.
    expect(scrubConformanceResult({'errorCode': 'InvalidEncryptionAlgorithmError'},
        ['InvalidEncryptionAlgorithmError'])['errorCode'], '[redacted]');
    expect(scrubConformanceResult({'errorCode': 'AccessDenied'}, ['Denied'])['errorCode'], 'AccessDenied');
    expect(scrubbed['errorMessage'], isNot(contains('abc123')));
    expect(scrubbed['errorMessage'], isNot(contains('AKID/x')));
    expect((scrubbed['headers'] as Map)['x-amz-request-id'], 'req-[redacted]');
  });

  test('a create without a definite outcome is reported, never purged', () async {
    final executor = FakeExecutor(onCall: (_) {});
    final wrapped = _DecodeFailingCreate(executor);
    final run = await S3ConformanceSuite(
      executor: wrapped,
      config: const ConformanceConfig(baseBucketName: 'odb-test', includeObjectLock: false),
      endpoint: const ConformanceEndpoint(endpointUrl: 'https://s3.example.test', region: 'us-east-1', pathStyle: true),
      sleep: (_) async {},
      multipartPartSize: 64 * 1024,
    ).run();
    expect(run.teardown?.bucketsRetained, contains(startsWith('odb-test-std-')));
    expect(run.teardown?.clean, isFalse);
    expect(executor.buckets, isNotEmpty);
  });

  test('an endpoint 501 for CreateBucket keeps the name uncertain', () async {
    final executor = _StatusOnCreate(FakeExecutor(), 501);
    final run = await S3ConformanceSuite(
      executor: executor,
      config: const ConformanceConfig(baseBucketName: 'odb-test', includeObjectLock: false),
      endpoint: const ConformanceEndpoint(endpointUrl: 'https://s3.example.test', region: 'us-east-1', pathStyle: true),
      sleep: (_) async {},
      multipartPartSize: 64 * 1024,
    ).run();
    expect(run.check('bucket.create')?.status, ConformanceStatus.rejected);
    // Teardown still checks the uncertain name; the fake never created it, so
    // HeadBucket answers 404 and there is nothing to report.
    final calls = executor.inner.calls;
    expect(calls.where((c) => c.op == 'HeadBucket' && '${c.input['Bucket']}'.startsWith('odb-test-std-')).length,
        greaterThanOrEqualTo(2), reason: 'preflight and teardown both check the name');
    expect(run.teardown?.bucketsRetained, isEmpty);
  });

  test('cancellation stops checks but still tears down', () async {
    final cancellation = ConformanceCancellation();
    late FakeExecutor executor;
    executor = FakeExecutor(onCall: (request) {
      if (executor.calls.length == 40) cancellation.cancel();
    });
    final run = await _suite(executor, cancellation: cancellation).run();
    expect(run.status, ConformanceRunStatus.cancelled);
    expect(executor.buckets, isEmpty);
    expect(run.checks.where((c) => c.phase == ConformancePhase.versioning), isEmpty);
  });

  test('force stop skips teardown and reports retained buckets', () async {
    final cancellation = ConformanceCancellation();
    late FakeExecutor executor;
    executor = FakeExecutor(onCall: (request) {
      if (executor.calls.length == 20) cancellation.cancel(skipTeardown: true);
    });
    final run = await _suite(executor, cancellation: cancellation).run();
    expect(run.teardown?.bucketsRetained, isNotEmpty);
    expect(executor.buckets, isNotEmpty);
  });

  test('engine without an operation reports unsupported, not failure', () async {
    final executor = FakeExecutor(ops: {...allConformanceOps}..remove('GetObjectAttributes'));
    final run = await _suite(executor).run();
    expect(run.check('object.attributes')?.status, ConformanceStatus.unsupported);
    expect(executor.calls.any((c) => c.op == 'GetObjectAttributes'), isFalse);
  });

  test('A missing SDK operation remains unsupported', () async {
    final executor = FakeExecutor(unsupportedOps: const {'PutBucketWebsite'});
    final run = await _suite(executor).run();
    expect(run.check('bucket.website')?.status, ConformanceStatus.unsupported);
  });

  test('ignored limits and owner headers are compatibility losses', () async {
    final executor = _ListingWithIgnoredInputs();
    final run = await _suite(executor, config: const ConformanceConfig(
        baseBucketName: 'odb-test', includeObjectLock: false,
        additionalListLimits: [19])).run();
    for (final id in ['list.v2.max-keys.0', 'list.v2.max-keys.7',
        'list.v2.max-keys.19', 'list.v2.fetch-owner',
        'headers.expected-owner.listobjectsv2',
        'headers.override.content-type']) {
      final check = run.check(id)!;
      expect(check.status, ConformanceStatus.rejected, reason: id);
      expect(check.status.isLoss, isTrue);
      expect(check.mismatches.any((item) =>
          item.explanation?.contains('accepted the request') == true), isTrue);
    }
    expect(executor.calls.any((call) => call.op == 'ListObjectsV2' &&
        call.input['MaxKeys'] == 19), isTrue);
  });

  test('an engine without the capability does not touch the endpoint', () async {
    final executor = FakeExecutor()..capabilitySupported = false;
    final run = await _suite(executor).run();
    expect(run.status, ConformanceRunStatus.failed);
    expect(executor.calls, isEmpty);
  });

  test('SSE-C runs only on HTTPS or loopback and keys never reach the report', () async {
    final https = FakeExecutor();
    final run = await _suite(https).run();
    expect(https.customerKeys, isNotEmpty);
    final report = ConformanceReport(
        id: 'r', config: const ConformanceConfig(baseBucketName: 'odb-test'), profileName: 'p', startedAt: DateTime(2026))
      ..engines.add(run);
    final exported = ConformanceExport.json(report) + ConformanceExport.markdown(report, includePassing: true);
    for (final key in https.customerKeys) {
      expect(exported.contains(key), isFalse);
    }
    final plain = FakeExecutor();
    final plainRun = await _suite(plain, url: 'http://10.0.0.5:9000').run();
    expect(plain.customerKeys, isEmpty);
    expect(plainRun.check('sse.c')?.status, ConformanceStatus.skipped);
  });

  test('object lock stage can be turned off', () async {
    final executor = FakeExecutor();
    final run = await _suite(executor,
            config: const ConformanceConfig(baseBucketName: 'odb-test', includeObjectLock: false))
        .run();
    expect(executor.calls.any((c) => c.input['ObjectLockEnabledForBucket'] == true), isFalse);
    expect(run.checks.any((c) => c.phase == ConformancePhase.objectLock), isFalse);
  });

  test('report round-trips through JSON and finds discrepancies', () async {
    final a = await _suite(FakeExecutor(engineId: 'python')).run();
    final b = await _suite(FakeExecutor(engineId: 'go', ops: {...allConformanceOps}..remove('ListObjects'))).run();
    final report = ConformanceReport(
        id: 'r', config: const ConformanceConfig(baseBucketName: 'odb-test', engineIds: ['python', 'go']), profileName: 'p', startedAt: DateTime(2026))
      ..engines.addAll([a, b]);
    final jsonMap = jsonDecode(ConformanceExport.json(report)) as Map<String, Object?>;
    final decoded = ConformanceReport.fromJson(jsonMap);
    expect(decoded.engines.length, 2);
    expect(decoded.engines.first.checks.length, a.checks.length);
    expect(report.discrepancies(), contains('list.v1.delimiter'));
    expect(ConformanceExport.markdown(report), contains('## Engine discrepancies'));

    // JSON includes structured compatibilityMatrix.
    final matrix = (jsonMap['compatibilityMatrix'] as List).cast<Map>();
    expect(matrix.length, report.checkIds().length);
    final diffRow = matrix.firstWhere((row) => row['id'] == 'list.v1.delimiter');
    expect(diffRow['discrepancy'], isTrue);
    expect((diffRow['engines'] as Map)['go']['status'], 'unsupported');

    // CSV matrix export (full and differences-only) escapes commas/quotes cleanly.
    final csvFull = ConformanceExport.matrixCsv(report);
    final csvLines = csvFull.trim().split('\n');
    expect(csvLines.first, startsWith('check_id,phase,category,severity,title,discrepancy,python_status,python_calls,python_latency_ms,python_detail,go_status,'));
    expect(csvLines.length, report.checkIds().length + 1);
    final csvDiff = ConformanceExport.matrixCsv(report, onlyDifferences: true);
    expect(csvDiff, contains('list.v1.delimiter'));
    expect(csvDiff.trim().split('\n').length, report.discrepancies().length + 1);

    // Markdown matrix export includes engine summary + compatibility matrix.
    final matrixMd = ConformanceExport.matrixMarkdown(report);
    expect(matrixMd, contains('# S3 API compatibility matrix'));
    expect(matrixMd, contains('## Engine summary'));
    expect(matrixMd, contains('| Check | Phase | Severity | python | go |'));
    expect(matrixMd, contains('`list.v1.delimiter`'));
    final diffMd = ConformanceExport.matrixMarkdown(report, onlyDifferences: true);
    expect(diffMd, contains('## Engine discrepancies'));
    expect(diffMd, contains('`list.v1.delimiter`'));

    final visible = ['bucket.create'];
    final csv = ConformanceExport.matrixCsv(report, visibleIds: visible);
    final md = ConformanceExport.matrixMarkdown(report, visibleIds: visible);
    expect(csv.trim().split('\n'), hasLength(2));
    expect(md, contains('`bucket.create`'));
    expect(md, isNot(contains('list.v1.delimiter')));
    expect(
        ConformanceExport.matrixCsv(report, visibleIds: const [])
            .trim()
            .split('\n'),
        hasLength(1));

    final first = a.checks.first;
    expect(a.check(first.id), same(first));
    a.checks.clear();
    expect(a.check(first.id), isNull);
    a.checks.add(first);
    expect(a.check(first.id), same(first));
    a.checks[0] = b.checks.last;
    expect(a.check(first.id), isNull);
    expect(a.check(b.checks.last.id), same(b.checks.last));
  });

  test('compatibility matrix CSV escapes special characters and leaks no customer keys', () async {
    final https = FakeExecutor(engineId: 'python');
    final run = await _suite(https).run();
    final report = ConformanceReport(
      id: 'sec',
      config: const ConformanceConfig(baseBucketName: 'odb-test'),
      profileName: 'Profile, "quoted"',
      startedAt: DateTime(2026),
      engines: [run],
    );
    final exported = ConformanceExport.matrixCsv(report) + ConformanceExport.matrixMarkdown(report);
    for (final key in https.customerKeys) {
      expect(exported.contains(key), isFalse);
    }
    expect(ConformanceExport.matrixMarkdown(report), contains('## Engine summary'));
    expect(ConformanceExport.matrixCsv(report), contains('bucket.create,'));
  });

  test('observations parse the wire result', () {
    final o = S3OpObservation.fromJson({
      'op': 'ListObjectsV2',
      'outcome': 'service',
      'httpStatus': 200,
      'headers': {'ETag': '"x"'},
      'output': {
        'Contents': [
          {'Key': 'a'}
        ]
      },
      'latencyMs': 2.25,
    });
    expect(o.header('etag'), '"x"');
    expect(o.field('Contents.0.Key'), 'a');
    expect(o.list('Contents').single['Key'], 'a');
    expect(o.isSuccess, isTrue);
  });
}


/// Creates the bucket but reports an undecodable response.
class _DecodeFailingCreate implements S3OpExecutor {
  _DecodeFailingCreate(this.inner);
  final FakeExecutor inner;
  @override
  String get engineId => inner.engineId;
  @override
  Future<S3ConformanceCapability?> capability() => inner.capability();
  @override
  Future<S3OpObservation> execute(S3OpRequest request) async {
    final o = await inner.execute(request);
    if (request.op == 'CreateBucket' && o.isSuccess) {
      return const S3OpObservation(op: 'CreateBucket', outcome: 'sdk_decode', httpStatus: 200, errorCode: 'ParseError');
    }
    return o;
  }
}

/// Answers CreateBucket with a fixed status without creating anything.
class _StatusOnCreate implements S3OpExecutor {
  _StatusOnCreate(this.inner, this.status);
  final FakeExecutor inner;
  final int status;
  @override
  String get engineId => inner.engineId;
  @override
  Future<S3ConformanceCapability?> capability() => inner.capability();
  @override
  Future<S3OpObservation> execute(S3OpRequest request) async {
    if (request.op == 'CreateBucket') {
      return S3OpObservation(op: 'CreateBucket', outcome: 'service', httpStatus: status, errorCode: 'NotImplemented');
    }
    return inner.execute(request);
  }
}

class _ListingWithIgnoredInputs extends FakeExecutor {
  @override
  Future<S3OpObservation> execute(S3OpRequest request) async {
    final o = await super.execute(request);
    if (request.op != 'ListObjectsV2') return o;
    final prefix = request.input['Prefix'] as String? ?? '';
    final bucket = request.input['Bucket'] as String?;
    final keys = (objects[bucket]?.keys ?? const <String>[])
        .where((key) => key.startsWith(prefix)).toList()..sort();
    return S3OpObservation(op: request.op, outcome: 'service', httpStatus: 200,
        output: {
          'Contents': [for (final key in keys) {'Key': key}],
          'KeyCount': keys.length,
          'MaxKeys': 1000,
          'IsTruncated': false,
        });
  }
}
