"""Unit and local loopback tests for Python S3 engine throughput improvements."""

from __future__ import annotations

import csv
import hashlib
import http.server
import io
import json
import socketserver
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import Mock

ENGINE_SRC = Path(__file__).resolve().parents[1] / "src"
if str(ENGINE_SRC) not in sys.path:
    sys.path.insert(0, str(ENGINE_SRC))

import main as engine  # noqa: E402


class _ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class _LocalS3Stub:
    """In-process loopback HTTP/1.1 keep-alive S3 stub verifying PUT bodies and SHA-256."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.objects: dict[str, int] = {}
        self.sha_mismatches: list[str] = []
        self.auth_missing: int = 0
        self.expect_headers_seen: int = 0
        stub = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):  # noqa: A002
                pass

            def do_PUT(self):
                length = int(self.headers.get("Content-Length") or 0)
                if self.headers.get("Expect"):
                    with stub.lock:
                        stub.expect_headers_seen += 1
                    self.send_response_only(100, "Continue")
                    self.end_headers()
                body = self.rfile.read(length) if length else b""
                auth = self.headers.get("Authorization") or ""
                declared_sha = self.headers.get("X-Amz-Content-SHA256") or ""
                actual_sha = hashlib.sha256(body).hexdigest()
                with stub.lock:
                    if not auth.startswith("AWS4-HMAC-SHA256 "):
                        stub.auth_missing += 1
                    if declared_sha != actual_sha:
                        stub.sha_mismatches.append(f"{self.path}: {declared_sha} != {actual_sha}")
                    stub.objects[self.path] = len(body)
                self.send_response(200)
                self.send_header("ETag", f'"{hashlib.md5(body).hexdigest()}"')
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "keep-alive")
                self.end_headers()

        self.server = _ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    @property
    def endpoint(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)


class PythonEngineThroughputTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="odb-py-test-")
        self.tmp_path = Path(self._tmp.name)
        self._orig_runtime_dir = engine._runtime_dir
        runtime = self.tmp_path / "runtime"
        runtime.mkdir(parents=True, exist_ok=True)
        engine._runtime_dir = lambda: runtime

    def tearDown(self) -> None:
        engine._runtime_dir = self._orig_runtime_dir
        self._tmp.cleanup()

    def _profile(self, endpoint: str = "http://127.0.0.1:9", concurrency: int = 8, **overrides):
        base = {
            "id": "profile-test",
            "name": "Local Test",
            "endpointUrl": endpoint,
            "region": "us-east-1",
            "accessKey": "AKIA-TEST",
            "secretKey": "SECRET-TEST-KEY",
            "pathStyle": True,
            "verifyTls": True,
            "maxConcurrentRequests": concurrency,
            "maxAttempts": 3,
            "connectTimeoutSeconds": 5,
            "readTimeoutSeconds": 30,
        }
        base.update(overrides)
        return base

    def test_small_inline_bytes_skip_expect_and_keep_sigv4_sha256(self) -> None:
        profile = engine._parse_profile(self._profile())
        client = engine._new_client(profile, conformance=False)
        captured: dict[str, object] = {}

        def capture(request, **kwargs):
            captured["headers"] = {
                k: (v.decode("utf-8") if isinstance(v, bytes) else v)
                for k, v in request.headers.items()
            }
            captured["body"] = request.body
            raise RuntimeError("captured")

        client.meta.events.register_last("before-send.s3.PutObject", capture)
        payload = b"A" * 65536
        with self.assertRaisesRegex(RuntimeError, "captured"):
            client.put_object(Bucket="bench", Key="k1", Body=payload)

        headers = captured["headers"]
        assert isinstance(headers, dict)
        self.assertNotIn("Expect", headers)
        self.assertEqual(headers["X-Amz-Content-SHA256"], hashlib.sha256(payload).hexdigest())
        self.assertTrue(str(headers["Authorization"]).startswith("AWS4-HMAC-SHA256 "))
        self.assertEqual(headers["Content-Length"], str(len(payload)))
        self.assertIs(captured["body"], payload)

    def test_conformance_and_large_streaming_bodies_preserve_expect(self) -> None:
        profile = engine._parse_profile(self._profile())
        conf_client = engine._new_client(profile, conformance=True)
        captured_conf: dict[str, str] = {}

        def cap_conf(request, **kwargs):
            captured_conf.update(
                {k: (v.decode() if isinstance(v, bytes) else v) for k, v in request.headers.items()}
            )
            raise RuntimeError("stop")

        conf_client.meta.events.register_last("before-send.s3.PutObject", cap_conf)
        with self.assertRaisesRegex(RuntimeError, "stop"):
            conf_client.put_object(Bucket="bench", Key="k1", Body=b"A" * 1024)
        self.assertEqual(captured_conf.get("Expect"), "100-continue")

        normal_client = engine._new_client(profile, conformance=False)
        captured_stream: dict[str, str] = {}

        def cap_stream(request, **kwargs):
            captured_stream.update(
                {k: (v.decode() if isinstance(v, bytes) else v) for k, v in request.headers.items()}
            )
            raise RuntimeError("stop")

        normal_client.meta.events.register_last("before-send.s3.PutObject", cap_stream)
        with self.assertRaisesRegex(RuntimeError, "stop"):
            normal_client.put_object(Bucket="bench", Key="k2", Body=io.BytesIO(b"A" * 1024))
        self.assertEqual(captured_stream.get("Expect"), "100-continue")

    def test_aws_s3_preserves_flexible_checksum_trailer_and_request_context(self) -> None:
        profile = engine._parse_profile(
            self._profile(
                endpointType="awsS3",
                endpointUrl="https://s3.us-east-1.amazonaws.com",
                requesterPays=True,
                expectedBucketOwner="123456789012",
            )
        )
        client = engine._new_client(profile, conformance=False)
        captured: dict[str, str] = {}

        def cap(request, **kwargs):
            captured.update(
                {k: (v.decode() if isinstance(v, bytes) else v) for k, v in request.headers.items()}
            )
            raise RuntimeError("stop")

        client.meta.events.register_last("before-send.s3.PutObject", cap)
        with self.assertRaisesRegex(RuntimeError, "stop"):
            client.put_object(Bucket="bench", Key="k1", Body=b"A" * 65536)

        self.assertEqual(captured.get("x-amz-request-payer"), "requester")
        self.assertEqual(captured.get("x-amz-expected-bucket-owner"), "123456789012")
        self.assertEqual(captured.get("X-Amz-Trailer"), "x-amz-checksum-crc32")
        self.assertEqual(captured.get("Content-Encoding"), "aws-chunked")

    def test_parallel_write_only_benchmark_64k_and_1m_at_8_and_16_workers(self) -> None:
        stub = _LocalS3Stub()
        try:
            for size_bytes, ops, workers in ((65536, 96, 8), (65536, 128, 16), (1048576, 32, 8), (1048576, 32, 16)):
                out_dir = self.tmp_path / f"run-{size_bytes}-w{workers}"
                out_dir.mkdir(parents=True, exist_ok=True)
                profile = self._profile(endpoint=stub.endpoint, concurrency=workers)
                config = {
                    "profileId": profile["id"],
                    "engineId": "python",
                    "bucketName": "bench-bucket",
                    "prefix": f"p-{size_bytes}-w{workers}/",
                    "workloadType": "write-only",
                    "deleteMode": "single",
                    "objectSizes": [size_bytes],
                    "concurrentThreads": workers,
                    "testMode": "operation-count",
                    "operationCount": ops,
                    "durationSeconds": 60,
                    "validateChecksum": True,
                    "checksumAlgorithm": "sha256",
                    "randomData": False,
                    "inMemoryData": True,
                    "objectCount": ops,
                    "connectTimeoutSeconds": 5,
                    "readTimeoutSeconds": 30,
                    "maxAttempts": 3,
                    "maxPoolConnections": workers,
                    "dataCacheMb": 64,
                    "csvOutputPath": str(out_dir / "bench.csv"),
                    "jsonOutputPath": str(out_dir / "bench.json"),
                    "logFilePath": str(out_dir / "bench.log"),
                    "debugMode": False,
                    "reducedLogging": True,
                }
                with stub.lock:
                    before_count = len(stub.objects)
                state = engine._start_benchmark({"profile": profile, "config": config})
                run_id = state["id"]
                deadline = time.monotonic() + 30
                while state["status"] not in {"completed", "failed", "stopped"}:
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(0.025)
                    state = engine._get_benchmark_status({"runId": run_id})

                self.assertEqual(state["status"], "completed")
                self.assertEqual(state["processedCount"], ops)
                summary = state["resultSummary"]
                self.assertEqual(summary["totalOperations"], ops)
                self.assertEqual(summary["operationsByType"], {"PUT": ops})
                self.assertEqual(summary["detailMetrics"]["errorCount"], 0)
                self.assertEqual(summary["detailMetrics"]["totalBytesTransferred"], ops * size_bytes)
                self.assertEqual(len(summary["latencyTimeline"]), ops)
                self.assertLessEqual(
                    max(r["elapsedMs"] for r in summary["latencyTimeline"]),
                    state["activeElapsedSeconds"] * 1000 + 1e-6,
                )
                self.assertEqual(state["liveLog"], ["Benchmark started."])
                self.assertNotIn("SECRET-TEST-KEY", json.dumps(state))

                with stub.lock:
                    self.assertEqual(len(stub.objects) - before_count, ops)
                    self.assertEqual(stub.sha_mismatches, [])
                    self.assertEqual(stub.auth_missing, 0)
                    self.assertEqual(stub.expect_headers_seen, 0)

                csv_path = Path(state["config"]["csvOutputPath"])
                with csv_path.open(encoding="utf-8", newline="") as handle:
                    rows = list(csv.DictReader(handle))
                self.assertEqual(len(rows), ops)
                self.assertEqual([int(r["sequence"]) for r in rows], list(range(1, ops + 1)))
                self.assertTrue(Path(state["config"]["jsonOutputPath"]).is_file())
                self.assertTrue(Path(state["config"]["logFilePath"]).is_file())

                # Ensure owner is cleaned up shortly after completion.
                cleanup_deadline = time.monotonic() + 5
                while run_id in engine._BENCHMARKS and time.monotonic() < cleanup_deadline:
                    time.sleep(0.01)
                self.assertNotIn(run_id, engine._BENCHMARKS)
        finally:
            stub.close()

    def test_fixed_digest_cache_and_mixed_active_object_index(self) -> None:
        store = engine._BenchmarkPayloadStore({"inMemoryData": True, "dataCacheMb": 4})
        expected_sha = hashlib.sha256(b"A" * 4096).digest()
        self.assertEqual(store.expected_fixed_digest("sha256", 4096), expected_sha)
        self.assertEqual(store.expected_fixed_digest("SHA-256", 4096), expected_sha)

        objects: dict[str, bytes] = {}
        client = Mock()
        client.put_object.side_effect = lambda Bucket, Key, Body: (
            objects.__setitem__(Key, bytes(Body)) or {"ResponseMetadata": {"RetryAttempts": 0}}
        )
        client.get_object.side_effect = lambda Bucket, Key: {
            "Body": io.BytesIO(objects[Key]),
            "ResponseMetadata": {"RetryAttempts": 0},
        }
        client.delete_object.side_effect = lambda Bucket, Key: (
            objects.pop(Key, None) and {"ResponseMetadata": {"RetryAttempts": 0}} or {"ResponseMetadata": {"RetryAttempts": 0}}
        )

        state = {
            "id": "bench-mixed",
            "config": {
                "bucketName": "bucket",
                "workloadType": "mixed",
                "objectSizes": [1024],
                "objectCount": 3,
                "randomData": False,
                "validateChecksum": True,
                "checksumAlgorithm": "sha256",
                "reducedLogging": True,
            },
            "benchmarkPrefix": "mix/",
            "history": [],
            "activeObjects": [],
            "processedCount": 0,
        }
        active_map: dict[str, dict[str, object]] = {}
        for _ in range(12):
            engine._run_benchmark_operation(
                state, client, active_index_map=active_map, payload_store=store
            )
        self.assertEqual(len(state["history"]), 12)
        self.assertTrue(all(row["success"] for row in state["history"]))
        self.assertEqual(set(active_map.keys()), {item["key"] for item in state["activeObjects"]})

    def test_public_benchmark_redacts_customer_keys_and_direct_registry_mutations(self) -> None:
        secret = "SUPER-SECRET-CUSTOMER-KEY-123"
        payload = {"method": "getBenchmarkStatus", "params": {"customerKey": secret}}
        with engine._customer_key_scope(payload):
            state = {
                "id": "bench-sec",
                "profile": {"id": "p", "secretKey": "NEVER"},
                "history": [{"key": f"prefix/{secret}/obj", "operation": "PUT"}],
                "resultSummary": {"latencyTimeline": [{"key": f"prefix/{secret}/obj"}]},
            }
            public = engine._public_benchmark(state)
            serialized = json.dumps(public)
            self.assertNotIn(secret, serialized)
            self.assertNotIn("NEVER", serialized)
            self.assertIn("[redacted]", serialized)

        # Verify direct _CUSTOMER_KEYS registry mutations (used by GCS secret scopes)
        # are always respected without any separate active flag.
        token = "DIRECT-GCS-ACCESS-TOKEN-XYZ"
        with engine._CUSTOMER_KEYS_LOCK:
            engine._CUSTOMER_KEYS[token] = engine._CUSTOMER_KEYS.get(token, 0) + 1
        try:
            self.assertEqual(engine._redact_customer_text(f"Bearer {token}"), "Bearer [redacted]")
            self.assertEqual(engine._safe_diagnostics({"msg": token}), {"msg": "[redacted]"})
            self.assertEqual(
                engine._public_benchmark({"id": "bench-gcs", "liveLog": [token]})["liveLog"],
                ["[redacted]"],
            )
        finally:
            with engine._CUSTOMER_KEYS_LOCK:
                engine._CUSTOMER_KEYS[token] -= 1
                if not engine._CUSTOMER_KEYS[token]:
                    del engine._CUSTOMER_KEYS[token]

    def test_rebuild_benchmark_summary_percentiles_and_buckets(self) -> None:
        rows = [
            {"sequence": 1, "second": 1, "elapsedMs": 100.0, "operation": "PUT", "operationCount": 1,
             "latencyMs": 10.0, "sizeBytes": 65536, "bytesTransferred": 65536, "success": True,
             "checksumState": "not_used", "retryCount": 0, "key": "k1"},
            {"sequence": 2, "second": 1, "elapsedMs": 200.0, "operation": "PUT", "operationCount": 1,
             "latencyMs": 20.0, "sizeBytes": 65536, "bytesTransferred": 65536, "success": True,
             "checksumState": "not_used", "retryCount": 1, "key": "k2"},
            {"sequence": 3, "second": 2, "elapsedMs": 1100.0, "operation": "GET", "operationCount": 1,
             "latencyMs": 30.0, "sizeBytes": 65536, "bytesTransferred": 65536, "success": True,
             "checksumState": "validated_success", "retryCount": 0, "key": "k1"},
        ]
        summary = engine._rebuild_benchmark_summary(
            {"config": {"objectSizes": [65536]}, "history": rows, "activeElapsedSeconds": 1.5}
        )
        self.assertEqual(summary["totalOperations"], 3)
        self.assertEqual(summary["operationsByType"], {"PUT": 2, "GET": 1})
        self.assertEqual(summary["latencyPercentilesMs"]["p50"], 20.0)
        self.assertEqual(summary["latencyPercentilesMs"]["p99"], 29.8)
        self.assertEqual(summary["detailMetrics"]["retryCount"], 1)
        self.assertEqual(summary["detailMetrics"]["checksumValidated"], 1)
        self.assertEqual(summary["sizeLatencyBuckets"][0]["count"], 3)
        self.assertEqual(summary["sizeLatencyBuckets"][0]["p50LatencyMs"], 20.0)
        self.assertEqual([w["second"] for w in summary["throughputSeries"]], [1, 2])


if __name__ == "__main__":
    unittest.main()
