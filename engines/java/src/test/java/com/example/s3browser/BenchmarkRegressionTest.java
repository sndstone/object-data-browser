package com.example.s3browser;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.sun.net.httpserver.HttpServer;

import java.io.IOException;
import java.lang.reflect.Method;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** Regression tests for benchmark payload caching, continuous write scheduling, controls, signing, and mixed workloads. */
final class BenchmarkRegressionTest {
    private static final ObjectMapper JSON = new ObjectMapper();

    public static void main(String[] args) throws Exception {
        run();
        System.out.println("Benchmark regression checks passed.");
    }

    static void run() throws Exception {
        fillAndFixedCacheSharing();
        writeOnlyDistinctKeysSigningAndOverwrite();
        pauseResumeAndFailureDrain();
        mixedWorkloadAndMultiDelete();
    }

    private static void check(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }

    private static void fillAndFixedCacheSharing() throws Exception {
        // Verify fast fill matches reference byte-by-byte for both fixed and random patterns at various offsets.
        byte[] fixedPattern = BenchmarkRuntime.pattern("run1", "k1", 4096, false);
        byte[] fixedTarget = new byte[4096];
        BenchmarkRuntime.fill(fixedTarget, fixedPattern, 0, fixedTarget.length);
        for (byte b : fixedTarget) check(b == 'A', "Fixed fill produced non-'A' byte");

        byte[] randPattern = BenchmarkRuntime.pattern("run1", "key-alpha", 10_000, true);
        for (long offset : new long[] {0, 17, randPattern.length - 3, randPattern.length * 3L + 5}) {
            byte[] actual = new byte[randPattern.length * 4 + 37];
            BenchmarkRuntime.fill(actual, randPattern, offset, actual.length);
            for (int i = 0; i < actual.length; i++) {
                byte expected = randPattern[(int) ((offset + i) % randPattern.length)];
                check(actual[i] == expected, "Random fill mismatch at offset=" + offset + " index=" + i);
            }
        }

        // Fixed payloads share one cached byte[] across keys, even when size > budget / workers.
        Map<String, Object> config = new LinkedHashMap<>();
        config.put("concurrentThreads", 16);
        config.put("maxPoolConnections", 16);
        config.put("dataCacheMb", 16); // budget / workers = 1 MiB, total budget = 16 MiB
        config.put("inMemoryData", true);
        config.put("objectSizes", List.of(4 * 1024 * 1024, 1024));
        try (BenchmarkRuntime runtime = new BenchmarkRuntime(config)) {
            int largeFixed = 4 * 1024 * 1024; // 4 MiB > 1 MiB per-worker share, but <= 16 MiB total budget
            try (var p1 = runtime.payload("run", "key-a", largeFixed, false);
                 var p2 = runtime.payload("run", "key-b", largeFixed, false)) {
                check(p1.path == null && p2.path == null, "Large fixed payload stayed in memory within total cache budget");
                check(p1.bytes == p2.bytes, "Identical fixed payloads share the same byte array across keys");
                check(runtime.cacheBytes() == largeFixed, "Shared fixed payload counted once in cacheBytes");
            }

            // Different fixed size is cached separately; random payloads stay per-key isolated.
            try (var pSmall = runtime.payload("run", "key-a", 1024, false);
                 var pRand1 = runtime.payload("run", "key-a", 1024, true);
                 var pRand2 = runtime.payload("run", "key-b", 1024, true)) {
                check(pRand1.bytes != pRand2.bytes, "Random payloads are not shared across keys");
                check(!Arrays.equals(pRand1.bytes, pRand2.bytes), "Random payload contents differ by key");
                check(!Arrays.equals(pSmall.bytes, pRand1.bytes), "Fixed and random payloads are distinct");
                check(runtime.cacheBytes() == largeFixed + 3072L, "Cache byte accounting matches distinct entries");
            }
        }
        config.put("dataCacheMb", 2);
        config.put("objectSizes", List.of(1024 * 1024, 2 * 1024 * 1024));
        try (BenchmarkRuntime runtime = new BenchmarkRuntime(config);
             var payload = runtime.payload("run", "key", 1024 * 1024, false)) {
            check(payload.path != null && runtime.cacheBytes() == 0,
                    "Oversubscribed fixed sizes must respect the per-worker memory limit");
        }
    }

    @SuppressWarnings("unchecked")
    private static void writeOnlyDistinctKeysSigningAndOverwrite() throws Exception {
        Path outDir = Files.createTempDirectory("odb-bench-write-");
        ExecutorService handlers = Executors.newCachedThreadPool();
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.setExecutor(handlers);

        Set<String> inFlight = ConcurrentHashMap.newKeySet();
        AtomicBoolean concurrentSameKey = new AtomicBoolean(false);
        AtomicInteger expectHeaderSeen = new AtomicInteger();
        AtomicInteger signedRequests = new AtomicInteger();
        AtomicInteger matchingSha256 = new AtomicInteger();
        Map<String, Integer> storedSizes = new ConcurrentHashMap<>();
        AtomicInteger totalPuts = new AtomicInteger();

        int size64k = 64 * 1024;
        byte[] expectedFixed = new byte[size64k];
        Arrays.fill(expectedFixed, (byte) 'A');
        String expectedSha256Hex = HexFormat.of().formatHex(
                MessageDigest.getInstance("SHA-256").digest(expectedFixed));

        server.createContext("/", exchange -> {
            String key = exchange.getRequestURI().getPath();
            if (!inFlight.add(key)) concurrentSameKey.set(true);
            try {
                if (exchange.getRequestHeaders().containsKey("Expect")) {
                    expectHeaderSeen.incrementAndGet();
                }
                String auth = exchange.getRequestHeaders().getFirst("Authorization");
                if (auth != null && auth.startsWith("AWS4-HMAC-SHA256 ")) {
                    signedRequests.incrementAndGet();
                }
                String sha = exchange.getRequestHeaders().getFirst("x-amz-content-sha256");
                if (expectedSha256Hex.equalsIgnoreCase(sha)) {
                    matchingSha256.incrementAndGet();
                }
                byte[] body = exchange.getRequestBody().readAllBytes();
                storedSizes.put(key, body.length);
                totalPuts.incrementAndGet();
                exchange.getResponseHeaders().add("ETag", "\"ok\"");
                exchange.sendResponseHeaders(200, -1);
            } finally {
                inFlight.remove(key);
                exchange.close();
            }
        });
        server.start();
        try {
            // Case 1: distinct keys (objectCount == operationCount == 64, 8 workers)
            Map<String, Object> run1 = runBenchmarkToCompletion(
                    server.getAddress().getPort(), outDir.resolve("c1"),
                    "write-only", "single", size64k, 64, 64, 8, false, true);
            check("completed".equals(run1.get("status")), "Write-only run completed: " + run1.get("status"));
            check(((Number) run1.get("processedCount")).intValue() == 64, "All 64 PUTs completed");
            check(storedSizes.size() == 64, "64 distinct keys written, got " + storedSizes.size());
            for (int len : storedSizes.values()) check(len == size64k, "Each object is exactly 64 KiB");
            check(!concurrentSameKey.get(), "No key was written concurrently twice");
            check(expectHeaderSeen.get() == 0, "Expect: 100-continue omitted on PUT");
            check(signedRequests.get() == 64, "Every PUT was SigV4 signed");
            check(matchingSha256.get() == 64, "Every PUT carried exact SDK x-amz-content-sha256");

            Map<String, Object> summary1 = (Map<String, Object>) run1.get("resultSummary");
            check(summary1 != null && ((Number) summary1.get("totalOperations")).intValue() == 64, "Summary totalOperations");
            Map<String, Object> byType = (Map<String, Object>) summary1.get("operationsByType");
            check(((Number) byType.get("PUT")).intValue() == 64, "Summary PUT count");
            List<?> timeline = (List<?>) summary1.get("latencyTimeline");
            check(timeline.size() == 64, "Timeline records match");
            Map<String, Object> cfg1 = (Map<String, Object>) run1.get("config");
            Path csvPath = Path.of(String.valueOf(cfg1.get("csvOutputPath")));
            Path jsonPath = Path.of(String.valueOf(cfg1.get("jsonOutputPath")));
            check(Files.exists(csvPath) && Files.readAllLines(csvPath).size() == 65, "CSV header + 64 rows written");
            check(Files.exists(jsonPath) && JSON.readTree(jsonPath.toFile()).path("totalOperations").asInt() == 64, "Summary JSON written");

            // Case 2: overwrite mode with objectCount < workers (objectCount=3, ops=24, workers=8)
            storedSizes.clear();
            totalPuts.set(0);
            concurrentSameKey.set(false);
            Map<String, Object> run2 = runBenchmarkToCompletion(
                    server.getAddress().getPort(), outDir.resolve("c2"),
                    "write-only", "single", 4096, 24, 3, 8, false, true);
            check("completed".equals(run2.get("status")), "Overwrite run completed");
            check(((Number) run2.get("processedCount")).intValue() == 24, "All 24 overwrite PUTs completed");
            check(totalPuts.get() == 24, "Server received 24 PUTs");
            check(storedSizes.size() == 3, "Only 3 distinct keys created in overwrite mode, got " + storedSizes.size());
            check(!concurrentSameKey.get(), "No key overwritten concurrently in overwrite mode");
        } finally {
            server.stop(0);
            BoundedTasks.shutdownAndAwait(handlers);
            deleteTree(outDir);
        }
    }

    @SuppressWarnings("unchecked")
    private static void pauseResumeAndFailureDrain() throws Exception {
        Path outDir = Files.createTempDirectory("odb-bench-ctrl-");
        ExecutorService handlers = Executors.newCachedThreadPool();
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.setExecutor(handlers);

        CountDownLatch twoInFlight = new CountDownLatch(2);
        CountDownLatch releaseFirstWave = new CountDownLatch(1);
        AtomicInteger hits = new AtomicInteger();
        AtomicBoolean failNext = new AtomicBoolean(false);
        Set<String> seenKeys = ConcurrentHashMap.newKeySet();

        server.createContext("/", exchange -> {
            try {
                exchange.getRequestBody().readAllBytes();
                int seq = hits.incrementAndGet();
                if (seq <= 2) {
                    twoInFlight.countDown();
                    releaseFirstWave.await(5, TimeUnit.SECONDS);
                }
                if (failNext.get()) {
                    byte[] err = "<Error><Code>InternalError</Code><Message>injected</Message></Error>"
                            .getBytes(StandardCharsets.UTF_8);
                    exchange.sendResponseHeaders(500, err.length);
                    exchange.getResponseBody().write(err);
                } else {
                    seenKeys.add(exchange.getRequestURI().getPath());
                    exchange.getResponseHeaders().add("ETag", "\"ok\"");
                    exchange.sendResponseHeaders(200, -1);
                }
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            } finally {
                exchange.close();
            }
        });
        server.start();
        try {
            Method start = Main.class.getDeclaredMethod("startBenchmark", JsonNode.class);
            Method status = Main.class.getDeclaredMethod("getBenchmarkStatus", JsonNode.class);
            Method pause = Main.class.getDeclaredMethod("pauseBenchmark", JsonNode.class);
            Method resume = Main.class.getDeclaredMethod("resumeBenchmark", JsonNode.class);
            start.setAccessible(true);
            status.setAccessible(true);
            pause.setAccessible(true);
            resume.setAccessible(true);

            ObjectNode params = benchmarkParams(server.getAddress().getPort(), outDir.resolve("pr"),
                    "write-only", "single", 4096, 10, 10, 2, false, true, 1);
            Map<String, Object> started = (Map<String, Object>) start.invoke(null, params);
            String runId = String.valueOf(started.get("id"));
            check(twoInFlight.await(5, TimeUnit.SECONDS), "Two workers entered flight");

            // Pause while two requests are in flight; release them after issuing pause.
            ExecutorService pauser = Executors.newSingleThreadExecutor();
            var pauseFuture = pauser.submit(() -> {
                ObjectNode p = JSON.createObjectNode().put("runId", runId);
                return (Map<String, Object>) pause.invoke(null, p);
            });
            Thread.sleep(50);
            releaseFirstWave.countDown();
            Map<String, Object> paused = pauseFuture.get(5, TimeUnit.SECONDS);
            pauser.shutdownNow();

            check("paused".equals(paused.get("status")), "Run paused cleanly: " + paused.get("status"));
            int pausedProcessed = ((Number) paused.get("processedCount")).intValue();
            int pausedNextObj = ((Number) paused.get("nextObjectIndex")).intValue();
            int pausedNextSize = ((Number) paused.get("nextSizeIndex")).intValue();
            check(pausedProcessed >= 2 && pausedProcessed < 10, "Paused mid-run with " + pausedProcessed + " ops");
            check(pausedNextObj == pausedProcessed && pausedNextSize == pausedProcessed,
                    "Pause did not advance undispatched cursors: processed=" + pausedProcessed
                            + " nextObj=" + pausedNextObj + " nextSize=" + pausedNextSize);

            // Resume and finish all 10 distinct keys with no gaps or duplicates.
            ObjectNode resumeParams = JSON.createObjectNode().put("runId", runId);
            resumeParams.set("profile", params.get("profile"));
            resume.invoke(null, resumeParams);
            Map<String, Object> finished = pollUntilDone(status, runId);
            check("completed".equals(finished.get("status")), "Resumed run completed: " + finished.get("status"));
            check(((Number) finished.get("processedCount")).intValue() == 10, "All 10 ops finished after resume");
            check(seenKeys.size() == 10, "All 10 distinct keys written across pause/resume, got " + seenKeys.size());

            // Failure drain: server returns 500 -> benchmark fails cleanly and stops dispatching.
            hits.set(100);
            failNext.set(true);
            ObjectNode failParams = benchmarkParams(server.getAddress().getPort(), outDir.resolve("fail"),
                    "write-only", "single", 4096, 20, 20, 4, false, true, 1);
            Map<String, Object> failStarted = (Map<String, Object>) start.invoke(null, failParams);
            Map<String, Object> failed = pollUntilDone(status, String.valueOf(failStarted.get("id")));
            check("failed".equals(failed.get("status")), "Failing benchmark marked failed: " + failed.get("status"));
            check(((Number) failed.get("errorCount")).longValue() >= 1, "Error count recorded on failure");
            check(hits.get() - 100 <= 4, "Failure drained without dispatching extra waves: hits=" + (hits.get() - 100));
        } finally {
            releaseFirstWave.countDown();
            server.stop(0);
            BoundedTasks.shutdownAndAwait(handlers);
            deleteTree(outDir);
        }
    }

    @SuppressWarnings("unchecked")
    private static void mixedWorkloadAndMultiDelete() throws Exception {
        Path outDir = Files.createTempDirectory("odb-bench-mixed-");
        ExecutorService handlers = Executors.newCachedThreadPool();
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.setExecutor(handlers);

        Map<String, byte[]> store = new ConcurrentHashMap<>();
        Pattern keyPattern = Pattern.compile("<Key>([^<]+)</Key>");

        server.createContext("/", exchange -> {
            try {
                String method = exchange.getRequestMethod();
                String path = exchange.getRequestURI().getPath();
                String query = exchange.getRequestURI().getRawQuery();
                String key = path.startsWith("/bucket/") ? path.substring("/bucket/".length()) : path;
                if ("PUT".equals(method)) {
                    byte[] body = exchange.getRequestBody().readAllBytes();
                    store.put(key, body);
                    exchange.getResponseHeaders().add("ETag", "\"ok\"");
                    exchange.sendResponseHeaders(200, -1);
                } else if ("GET".equals(method)) {
                    byte[] body = store.get(key);
                    if (body == null) {
                        byte[] err = "<Error><Code>NoSuchKey</Code><Message>Missing</Message></Error>"
                                .getBytes(StandardCharsets.UTF_8);
                        exchange.sendResponseHeaders(404, err.length);
                        exchange.getResponseBody().write(err);
                    } else {
                        exchange.sendResponseHeaders(200, body.length);
                        exchange.getResponseBody().write(body);
                    }
                } else if ("DELETE".equals(method)) {
                    store.remove(key);
                    exchange.sendResponseHeaders(204, -1);
                } else if ("POST".equals(method) && query != null && query.contains("delete")) {
                    String xml = new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
                    StringBuilder resp = new StringBuilder("<DeleteResult>");
                    Matcher m = keyPattern.matcher(xml);
                    while (m.find()) {
                        String k = m.group(1);
                        store.remove(k);
                        resp.append("<Deleted><Key>").append(k).append("</Key></Deleted>");
                    }
                    resp.append("</DeleteResult>");
                    byte[] bytes = resp.toString().getBytes(StandardCharsets.UTF_8);
                    exchange.getResponseHeaders().add("Content-Type", "application/xml");
                    exchange.sendResponseHeaders(200, bytes.length);
                    exchange.getResponseBody().write(bytes);
                } else {
                    exchange.sendResponseHeaders(400, -1);
                }
            } finally {
                exchange.close();
            }
        });
        server.start();
        try {
            Map<String, Object> mixed = runBenchmarkToCompletion(
                    server.getAddress().getPort(), outDir.resolve("mix"),
                    "mixed", "multi-object-post", 8192, 80, 34, 4, true, false);
            check("completed".equals(mixed.get("status")), "Mixed workload completed: " + mixed.get("status"));
            check(((Number) mixed.get("processedCount")).intValue() == 80, "Mixed workload ran 80 ops");
            Map<String, Object> summary = (Map<String, Object>) mixed.get("resultSummary");
            Map<String, Object> byType = (Map<String, Object>) summary.get("operationsByType");
            check(((Number) byType.getOrDefault("PUT", 0)).longValue() > 0, "Mixed workload ran PUTs");
            check(((Number) byType.getOrDefault("GET", 0)).longValue() > 0, "Mixed workload ran GETs");
            check(((Number) byType.getOrDefault("DELETE", 0)).longValue() > 0, "Mixed workload ran DELETEs");
            Map<String, Object> cs = (Map<String, Object>) summary.get("checksumStats");
            check(((Number) cs.get("validated_success")).longValue() > 0, "GET checksum validation succeeded");
            check(((Number) cs.get("validated_failure")).longValue() == 0, "No checksum validation failures");
        } finally {
            server.stop(0);
            BoundedTasks.shutdownAndAwait(handlers);
            deleteTree(outDir);
        }
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> runBenchmarkToCompletion(
            int port, Path outDir, String workload, String deleteMode,
            int sizeBytes, int ops, int objectCount, int workers,
            boolean randomData, boolean reducedLogging) throws Exception {
        Method start = Main.class.getDeclaredMethod("startBenchmark", JsonNode.class);
        Method status = Main.class.getDeclaredMethod("getBenchmarkStatus", JsonNode.class);
        start.setAccessible(true);
        status.setAccessible(true);
        ObjectNode params = benchmarkParams(port, outDir, workload, deleteMode,
                sizeBytes, ops, objectCount, workers, randomData, reducedLogging, 2);
        Map<String, Object> started = (Map<String, Object>) start.invoke(null, params);
        return pollUntilDone(status, String.valueOf(started.get("id")));
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> pollUntilDone(Method status, String runId) throws Exception {
        ObjectNode poll = JSON.createObjectNode().put("runId", runId);
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(20);
        while (System.nanoTime() < deadline) {
            Map<String, Object> state = (Map<String, Object>) status.invoke(null, poll);
            String st = String.valueOf(state.get("status"));
            if ("completed".equals(st) || "failed".equals(st) || "stopped".equals(st)) {
                return state;
            }
            Thread.sleep(10);
        }
        throw new AssertionError("Benchmark did not finish within 20s: " + runId);
    }

    private static ObjectNode benchmarkParams(
            int port, Path outDir, String workload, String deleteMode,
            int sizeBytes, int ops, int objectCount, int workers,
            boolean randomData, boolean reducedLogging, int maxAttempts) {
        ObjectNode params = JSON.createObjectNode();
        params.putObject("profile")
                .put("id", "bench-profile")
                .put("endpointType", "s3Compatible")
                .put("endpointUrl", "http://127.0.0.1:" + port)
                .put("region", "us-east-1")
                .put("accessKey", "ak")
                .put("secretKey", "sk")
                .put("pathStyle", true)
                .put("verifyTls", true)
                .put("connectTimeoutSeconds", 5)
                .put("readTimeoutSeconds", 30)
                .put("maxAttempts", maxAttempts)
                .put("maxConcurrentRequests", workers);
        ObjectNode cfg = params.putObject("config");
        cfg.put("bucketName", "bucket");
        cfg.put("prefix", "bench/");
        cfg.put("workloadType", workload);
        cfg.put("deleteMode", deleteMode);
        cfg.putArray("objectSizes").add(sizeBytes);
        cfg.put("concurrentThreads", workers);
        cfg.put("testMode", "operation-count");
        cfg.put("operationCount", ops);
        cfg.put("durationSeconds", 60);
        cfg.put("validateChecksum", true);
        cfg.put("checksumAlgorithm", "sha256");
        cfg.put("randomData", randomData);
        cfg.put("inMemoryData", true);
        cfg.put("objectCount", objectCount);
        cfg.put("connectTimeoutSeconds", 5);
        cfg.put("readTimeoutSeconds", 30);
        cfg.put("maxAttempts", maxAttempts);
        cfg.put("maxPoolConnections", workers);
        cfg.put("dataCacheMb", 16);
        cfg.put("csvOutputPath", outDir.resolve("results.csv").toString());
        cfg.put("jsonOutputPath", outDir.resolve("results.json").toString());
        cfg.put("logFilePath", outDir.resolve("results.log").toString());
        cfg.put("debugMode", false);
        cfg.put("reducedLogging", reducedLogging);
        return params;
    }

    private static void deleteTree(Path root) throws IOException {
        if (!Files.exists(root)) return;
        try (var entries = Files.walk(root)) {
            for (Path entry : entries.sorted(Comparator.reverseOrder()).toList()) {
                Files.deleteIfExists(entry);
            }
        }
    }
}
