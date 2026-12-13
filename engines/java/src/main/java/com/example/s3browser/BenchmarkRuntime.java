package com.example.s3browser;

import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.Instant;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicInteger;
import software.amazon.awssdk.core.interceptor.*;
import software.amazon.awssdk.core.sync.RequestBody;
import software.amazon.awssdk.http.ContentStreamProvider;

/** Resources belong to one running generation; nothing here is serialized with run state. */
final class BenchmarkRuntime implements AutoCloseable {
    static final int HISTORY_LIMIT = 10_000;
    private static final int MAX_WINDOWS = 3600;
    private static final int CSV_BUFFER_BYTES = 65_536;
    private static final DateTimeFormatter ISO = DateTimeFormatter.ISO_OFFSET_DATE_TIME.withZone(ZoneOffset.UTC);

    static final ThreadLocal<Counts> COUNTS = new ThreadLocal<>();
    static final class Counts { long retries, errors; }

    static final class Metrics implements ExecutionInterceptor {
        private static final ExecutionAttribute<AtomicInteger> ATTEMPTS =
                new ExecutionAttribute<>("object-browser-benchmark-attempts");
        @Override public void beforeExecution(Context.BeforeExecution c, ExecutionAttributes a) {
            if (COUNTS.get() != null) a.putAttribute(ATTEMPTS, new AtomicInteger());
        }
        @Override public void beforeTransmission(Context.BeforeTransmission c, ExecutionAttributes a) {
            var attempts = a.getAttribute(ATTEMPTS);
            if (attempts != null && attempts.getAndIncrement() > 0 && COUNTS.get() != null)
                COUNTS.get().retries++;
        }
        @Override public void onExecutionFailure(Context.FailedExecution c, ExecutionAttributes a) {
            if (COUNTS.get() != null) COUNTS.get().errors++;
        }
    }

    private static RequestBody byteArrayBody(byte[] bytes) {
        return RequestBody.fromContentProvider(
                ContentStreamProvider.fromByteArrayUnsafe(bytes),
                bytes.length,
                "application/octet-stream");
    }

    private record CachedEntry(byte[] bytes, RequestBody body) {}

    final ExecutorService executor;
    final int workers;
    long sliceStarted;
    long lastPersistNanos;
    double baseElapsed;
    private final long budget;
    private final long maxEntry;
    private final long fixedEntryLimit;
    private final boolean inMemory;
    private final LinkedHashMap<String, CachedEntry> cache = new LinkedHashMap<>(16, .75f, true);
    private long cacheBytes;
    private BufferedWriter csv;
    private final StringBuilder csvRow = new StringBuilder(256);

    BenchmarkRuntime(Map<String, Object> config) {
        int configured = Math.min(64, Math.max(1, number(config, "concurrentThreads", 1)));
        workers = Math.min(configured, Math.max(1, number(config, "maxPoolConnections", 10)));
        executor = Executors.newFixedThreadPool(workers, task -> {
            Thread thread = new Thread(task, "s3-benchmark-request");
            thread.setDaemon(true);
            return thread;
        });
        budget = (long) Math.min(1024, Math.max(0, number(config, "dataCacheMb", 64))) * 1024 * 1024;
        maxEntry = Math.max(256 * 1024, budget / workers);
        // A shared entry can exceed one worker's share only if the whole set
        // fits. Otherwise eviction could leave workers holding large old bodies.
        long fixedBytes = parseSizes(config).stream().distinct().mapToLong(Integer::longValue).sum();
        fixedEntryLimit = fixedBytes <= budget ? Math.max(maxEntry, budget) : maxEntry;
        inMemory = !Boolean.FALSE.equals(config.get("inMemoryData"));
    }

    static int number(Map<String, Object> c, String key, int fallback) {
        return c.get(key) instanceof Number n ? n.intValue() : fallback;
    }

    static byte[] pattern(String runId, String key, int size, boolean random) {
        if (!random) return new byte[] {'A'};
        byte[] seed = (runId + ":" + key + ":" + size).getBytes(StandardCharsets.UTF_8);
        byte[] pattern = new byte[Math.max(64, Math.min(seed.length * 8, 4096))];
        for (int i = 0; i < pattern.length; i++) pattern[i] = (byte) (seed[i % seed.length] + i * 17);
        return pattern;
    }

    static void fill(byte[] target, byte[] pattern, long offset, int count) {
        if (count <= 0) return;
        if (pattern.length == 1) {
            Arrays.fill(target, 0, count, pattern[0]);
            return;
        }
        int cycle = Math.min(count, pattern.length);
        int written = 0;
        while (written < cycle) {
            int start = (int) ((offset + written) % pattern.length);
            int length = Math.min(cycle - written, pattern.length - start);
            System.arraycopy(pattern, start, target, written, length);
            written += length;
        }
        while (written < count) {
            int length = Math.min(written, count - written);
            System.arraycopy(target, 0, target, written, length);
            written += length;
        }
    }

    final class Payload implements AutoCloseable {
        final byte[] bytes;
        final RequestBody cachedBody;
        final Path path;
        Payload(byte[] bytes, RequestBody cachedBody, Path path) {
            this.bytes = bytes;
            this.cachedBody = cachedBody;
            this.path = path;
        }
        RequestBody body() {
            if (cachedBody != null) return cachedBody;
            return path != null ? RequestBody.fromFile(path) : byteArrayBody(bytes);
        }
        @Override public void close() throws IOException { if (path != null) Files.deleteIfExists(path); }
    }

    Payload payload(String runId, String key, int size, boolean random) throws IOException {
        long limit = random ? maxEntry : fixedEntryLimit;
        if (inMemory && size <= limit) {
            String identity = random ? (runId + '\0' + key + '\0' + size) : ("fixed\0" + size);
            synchronized (cache) {
                CachedEntry hit = cache.get(identity);
                if (hit != null) return new Payload(hit.bytes, hit.body, null);
                // Allocate only once on a cold miss, even when all workers start
                // with a single payload as large as the entire cache.
                if (!random && size <= budget - cacheBytes) {
                    byte[] bytes = new byte[size];
                    Arrays.fill(bytes, (byte) 'A');
                    RequestBody body = byteArrayBody(bytes);
                    cache.put(identity, new CachedEntry(bytes, body));
                    cacheBytes += size;
                    return new Payload(bytes, body, null);
                }
            }
            byte[] bytes = new byte[size];
            fill(bytes, pattern(runId, key, size, random), 0, size);
            RequestBody body = byteArrayBody(bytes);
            CachedEntry created = new CachedEntry(bytes, body);
            synchronized (cache) {
                CachedEntry existing = cache.get(identity);
                if (existing != null) return new Payload(existing.bytes, existing.body, null);
                if (size <= budget) {
                    while (cacheBytes + size > budget && !cache.isEmpty()) {
                        var iterator = cache.entrySet().iterator();
                        cacheBytes -= iterator.next().getValue().bytes.length;
                        iterator.remove();
                    }
                    CachedEntry replaced = cache.put(identity, created);
                    cacheBytes += size - (replaced == null ? 0 : replaced.bytes.length);
                }
            }
            return new Payload(bytes, body, null);
        }
        Path path = Files.createTempFile("object-browser-benchmark-", ".payload");
        try {
            byte[] buffer = new byte[256 * 1024], pattern = pattern(runId, key, size, random);
            try (OutputStream output = Files.newOutputStream(path)) {
                for (long offset = 0; offset < size; offset += buffer.length) {
                    int count = (int) Math.min(buffer.length, size - offset);
                    fill(buffer, pattern, offset, count);
                    output.write(buffer, 0, count);
                }
            }
            return new Payload(null, null, path);
        } catch (IOException | RuntimeException error) { Files.deleteIfExists(path); throw error; }
    }

    record Consumption(long bytes, boolean valid, String checksum) {}

    private static final class CrcDigest extends MessageDigest {
        private final java.util.zip.Checksum checksum;
        CrcDigest(String algorithm) {
            super(algorithm);
            checksum = "crc32c".equals(algorithm) ? new java.util.zip.CRC32C() : new java.util.zip.CRC32();
        }
        @Override protected void engineUpdate(byte value) { checksum.update(value); }
        @Override protected void engineUpdate(byte[] bytes, int offset, int count) { checksum.update(bytes, offset, count); }
        @Override protected byte[] engineDigest() {
            long value = checksum.getValue();
            checksum.reset();
            return new byte[] {(byte) (value >> 24), (byte) (value >> 16), (byte) (value >> 8), (byte) value};
        }
        @Override protected void engineReset() { checksum.reset(); }
    }

    private static MessageDigest digest(String algorithm) throws IOException {
        if (algorithm.equals("crc32") || algorithm.equals("crc32c")) return new CrcDigest(algorithm);
        try {
            return MessageDigest.getInstance(switch (algorithm) {
                case "sha256" -> "SHA-256";
                case "sha1" -> "SHA-1";
                case "md5" -> "MD5";
                default -> throw new IOException("Unsupported benchmark checksum algorithm.");
            });
        } catch (NoSuchAlgorithmException error) {
            throw new IOException("Selected benchmark checksum algorithm is unavailable.", error);
        }
    }

    static Consumption consume(InputStream input, String run, String key, int size, boolean random,
                               boolean validate, String algorithm) throws IOException {
        byte[] buffer = new byte[256 * 1024];
        byte[] expected = validate ? new byte[buffer.length] : null;
        byte[] pattern = validate ? pattern(run, key, size, random) : null;
        MessageDigest actualHash = validate ? digest(algorithm) : null;
        MessageDigest expectedHash = validate ? digest(algorithm) : null;
        long total = 0;
        int count;
        while ((count = input.read(buffer)) != -1) {
            if (validate) {
                fill(expected, pattern, total, count);
                actualHash.update(buffer, 0, count);
                expectedHash.update(expected, 0, count);
            }
            total += count;
        }
        byte[] actual = validate ? actualHash.digest() : null;
        boolean valid = total == size && (!validate || MessageDigest.isEqual(actual, expectedHash.digest()));
        return new Consumption(total, valid, validate ? HexFormat.of().formatHex(actual) : null);
    }

    long cacheBytes() { synchronized (cache) { return cacheBytes; } }

    BufferedWriter csv(Path path) throws IOException {
        if (csv == null) {
            if (path.getParent() != null) Files.createDirectories(path.getParent());
            boolean header = !Files.exists(path);
            csv = new BufferedWriter(Files.newBufferedWriter(path, StandardCharsets.UTF_8,
                    StandardOpenOption.CREATE, StandardOpenOption.APPEND), CSV_BUFFER_BYTES);
            if (header) csv.write("second,operation,operationCount,latencyMs,sizeBytes,bytesTransferred,success,checksumState,key,elapsedMs\n");
        }
        return csv;
    }

    void writeCsvRecord(Path path, OpRecord record) throws IOException {
        BufferedWriter output = csv(path);
        StringBuilder sb = csvRow;
        sb.setLength(0);
        sb.append(record.second)
          .append(',').append(record.operation)
          .append(',').append(record.operationCount)
          .append(',').append(record.latencyMs)
          .append(',').append(record.sizeBytes)
          .append(',').append(record.bytesTransferred)
          .append(",true,").append(record.checksumState)
          .append(",\"");
        String key = record.key;
        for (int i = 0; i < key.length(); i++) {
            char c = key.charAt(i);
            if (c == '"') sb.append("\"\"");
            else sb.append(c);
        }
        sb.append("\",").append(record.elapsedMs).append('\n');
        output.write(sb.toString());
    }

    void flushRecords() throws IOException { if (csv != null) csv.flush(); }

    @Override public void close() {
        executor.shutdownNow();
        synchronized (cache) { cache.clear(); cacheBytes = 0; }
        if (csv != null) try { csv.close(); } catch (IOException ignored) { }
    }

    /** Compact immutable per-operation record; materialized to Maps only when snapshotting. */
    record OpRecord(
            long timestampMillis,
            double elapsedMs,
            int second,
            String operation,
            String key,
            int sizeBytes,
            double latencyMs,
            int bytesTransferred,
            String checksumState,
            String checksum,
            String checksumAlgorithm,
            int operationCount) {

        Map<String, Object> toHistoryMap() {
            Map<String, Object> m = new LinkedHashMap<>(20);
            m.put("timestamp", ISO.format(Instant.ofEpochMilli(timestampMillis)));
            m.put("elapsedMs", elapsedMs);
            m.put("second", second);
            m.put("operation", operation);
            m.put("key", key);
            m.put("sizeBytes", sizeBytes);
            m.put("latencyMs", latencyMs);
            m.put("bytesTransferred", bytesTransferred);
            m.put("success", Boolean.TRUE);
            m.put("checksumState", checksumState);
            m.put("checksum", checksum);
            m.put("checksumAlgorithm", checksumAlgorithm);
            m.put("operationCount", operationCount);
            return m;
        }
    }

    static final class ActiveEntry {
        final String key;
        int sizeBytes;
        ActiveEntry(String key, int sizeBytes) {
            this.key = key;
            this.sizeBytes = sizeBytes;
        }
        Map<String, Object> toMap() {
            Map<String, Object> m = new LinkedHashMap<>(4);
            m.put("key", key);
            m.put("sizeBytes", sizeBytes);
            return m;
        }
    }

    static final class WindowStats {
        long operationsCount;
        long bytes;
        double latencyMs;
        long records;
        final Map<String, Long> operations = new LinkedHashMap<>(4);

        WindowStats copy() {
            WindowStats c = new WindowStats();
            c.operationsCount = this.operationsCount;
            c.bytes = this.bytes;
            c.latencyMs = this.latencyMs;
            c.records = this.records;
            c.operations.putAll(this.operations);
            return c;
        }

        Map<String, Object> toMap() {
            Map<String, Object> m = new LinkedHashMap<>(8);
            m.put("operationsCount", operationsCount);
            m.put("bytes", bytes);
            m.put("latencyMs", latencyMs);
            m.put("records", records);
            m.put("operations", new LinkedHashMap<>(operations));
            return m;
        }
    }

    /**
     * Mutable in-memory live benchmark session. All S3 I/O executes outside {@link #lock};
     * {@link #lock} is only held briefly for cursor reservation, result commit, and snapshotting.
     */
    static final class Session {
        final Object lock = new Object();
        final String id;
        final String profileId;
        final Map<String, Object> config;
        final String benchmarkPrefix;
        final String startedAt;
        final List<Integer> sizes;
        final int objectLimit;
        final int operationCount;
        final int durationSeconds;
        final boolean operationCountMode;
        final boolean writeOnly;
        final boolean randomData;
        final boolean validateChecksum;
        final boolean reducedLogging;
        final boolean debugMode;
        final String bucketName;
        final String checksumAlgorithm;
        final Path csvOutputPath;

        Map<String, Object> profile;
        String status;
        String lastUpdatedAt;
        String completedAt;
        String workerGeneration;
        boolean workerActive;
        volatile boolean pauseRequested;
        volatile boolean stopRequested;
        volatile boolean failed;
        Exception failure;

        double baseElapsedSeconds;
        long runStartedNanos;
        boolean clockRunning;
        double lastElapsedMs;

        long processedCount;
        long totalRecordCount;
        long totalBytes;
        double totalLatencyMs;
        long errorCount;
        long retryCount;
        long cacheBytes;

        int nextObjectIndex;
        int nextActiveIndex;
        int nextSizeIndex;
        long dispatchedOps;
        int inFlightNewKeys;
        final Set<String> inFlightKeys = new HashSet<>();

        final ArrayList<ActiveEntry> activeObjects = new ArrayList<>();
        final HashMap<String, Integer> activePositions = new HashMap<>();
        final ArrayDeque<OpRecord> history = new ArrayDeque<>(1024);
        final ArrayDeque<String> liveLog = new ArrayDeque<>(64);
        final Map<String, Long> operationsByType = new LinkedHashMap<>(4);
        final Map<String, Long> checksumStats = new LinkedHashMap<>(4);
        final TreeMap<Integer, WindowStats> windows = new TreeMap<>();

        Session(String id, String profileId, Map<String, Object> profile, Map<String, Object> config,
                String benchmarkPrefix, String startedAt) {
            this.id = id;
            this.profileId = profileId;
            this.profile = profile == null ? null : new LinkedHashMap<>(profile);
            this.config = new LinkedHashMap<>(config);
            this.benchmarkPrefix = benchmarkPrefix;
            this.startedAt = startedAt;
            this.lastUpdatedAt = startedAt;
            this.status = "running";
            this.sizes = parseSizes(config);
            this.objectLimit = Math.max(asInt(config.get("objectCount")), 1);
            this.operationCount = Math.max(asInt(config.get("operationCount")), 1);
            this.durationSeconds = Math.max(asInt(config.get("durationSeconds")), 1);
            this.operationCountMode = "operation-count".equals(String.valueOf(config.get("testMode")));
            this.writeOnly = "write-only".equals(String.valueOf(config.getOrDefault("workloadType", "mixed")));
            this.randomData = Boolean.TRUE.equals(config.getOrDefault("randomData", Boolean.TRUE));
            this.validateChecksum = Boolean.TRUE.equals(config.getOrDefault("validateChecksum", Boolean.TRUE));
            this.reducedLogging = Boolean.TRUE.equals(config.get("reducedLogging"));
            this.debugMode = Boolean.TRUE.equals(config.get("debugMode"));
            this.bucketName = String.valueOf(config.get("bucketName"));
            this.checksumAlgorithm = String.valueOf(config.getOrDefault("checksumAlgorithm", "sha256"));
            this.csvOutputPath = Path.of(String.valueOf(config.get("csvOutputPath")));
            this.checksumStats.put("validated_success", 0L);
            this.checksumStats.put("validated_failure", 0L);
            this.checksumStats.put("not_used", 0L);
        }

        @SuppressWarnings("unchecked")
        static Session fromPersistedState(Map<String, Object> state) {
            String id = String.valueOf(state.get("id"));
            String profileId = state.get("profileId") == null ? null : String.valueOf(state.get("profileId"));
            Map<String, Object> config = (Map<String, Object>) state.get("config");
            String prefix = String.valueOf(state.getOrDefault("benchmarkPrefix", ""));
            String startedAt = String.valueOf(state.getOrDefault("startedAt", ISO.format(Instant.now())));
            Session s = new Session(id, profileId, null, config, prefix, startedAt);
            s.status = String.valueOf(state.getOrDefault("status", "paused"));
            s.lastUpdatedAt = String.valueOf(state.getOrDefault("lastUpdatedAt", startedAt));
            s.completedAt = state.get("completedAt") == null ? null : String.valueOf(state.get("completedAt"));
            s.baseElapsedSeconds = asDouble(state.get("activeElapsedSeconds"));
            s.lastElapsedMs = s.baseElapsedSeconds * 1000.0;
            s.nextObjectIndex = asInt(state.get("nextObjectIndex"));
            s.nextActiveIndex = asInt(state.get("nextActiveIndex"));
            s.nextSizeIndex = asInt(state.get("nextSizeIndex"));
            s.errorCount = asLong(state.get("errorCount"));
            s.retryCount = asLong(state.get("retryCount"));
            s.cacheBytes = asLong(state.get("cacheBytes"));

            if (state.get("liveLog") instanceof List<?> log) {
                for (Object item : log) s.appendLogRaw(String.valueOf(item));
            }
            if (state.get("activeObjects") instanceof List<?> objs) {
                for (Object item : objs) {
                    if (item instanceof Map<?, ?> m) {
                        s.upsertActive(String.valueOf(m.get("key")), asInt(m.get("sizeBytes")));
                    }
                }
            }
            if (state.get("history") instanceof List<?> hist) {
                for (Object item : hist) {
                    if (item instanceof Map<?, ?> m) {
                        long ts;
                        try { ts = Instant.parse(String.valueOf(m.get("timestamp"))).toEpochMilli(); }
                        catch (Exception ignored) { ts = System.currentTimeMillis(); }
                        OpRecord rec = new OpRecord(
                                ts,
                                asDouble(m.get("elapsedMs")),
                                Math.max(asInt(m.get("second")), 1),
                                strOr(m, "operation", "PUT"),
                                strOr(m, "key", ""),
                                asInt(m.get("sizeBytes")),
                                asDouble(m.get("latencyMs")),
                                asInt(m.get("bytesTransferred")),
                                strOr(m, "checksumState", "not_used"),
                                m.get("checksum") == null ? null : String.valueOf(m.get("checksum")),
                                strOr(m, "checksumAlgorithm", s.checksumAlgorithm),
                                Math.max(asInt(m.get("operationCount")), 1));
                        s.history.addLast(rec);
                        if (s.history.size() > HISTORY_LIMIT) s.history.removeFirst();
                    }
                }
            }
            if (state.containsKey("totalRecordCount")) {
                s.processedCount = asLong(state.get("processedCount"));
                s.totalRecordCount = asLong(state.get("totalRecordCount"));
                s.totalBytes = asLong(state.get("totalBytes"));
                s.totalLatencyMs = asDouble(state.get("totalLatencyMs"));
                if (state.get("totalOperationsByType") instanceof Map<?, ?> ops) {
                    ops.forEach((k, v) -> s.operationsByType.put(String.valueOf(k), asLong(v)));
                }
                if (state.get("totalChecksumStats") instanceof Map<?, ?> cs) {
                    cs.forEach((k, v) -> s.checksumStats.put(String.valueOf(k), asLong(v)));
                }
                if (state.get("throughputWindows") instanceof Map<?, ?> tw) {
                    tw.forEach((k, v) -> {
                        if (v instanceof Map<?, ?> wm) {
                            try {
                                int sec = Integer.parseInt(String.valueOf(k));
                                WindowStats ws = new WindowStats();
                                ws.operationsCount = asLong(wm.get("operationsCount"));
                                ws.bytes = asLong(wm.get("bytes"));
                                ws.latencyMs = asDouble(wm.get("latencyMs"));
                                ws.records = asLong(wm.get("records"));
                                if (wm.get("operations") instanceof Map<?, ?> om) {
                                    om.forEach((ok, ov) -> ws.operations.put(String.valueOf(ok), asLong(ov)));
                                }
                                s.windows.put(sec, ws);
                            } catch (NumberFormatException ignored) {}
                        }
                    });
                }
            } else {
                for (OpRecord rec : s.history) s.accumulateOnly(rec);
            }
            s.dispatchedOps = s.processedCount;
            return s;
        }

        void startClock() {
            runStartedNanos = System.nanoTime();
            clockRunning = true;
        }

        void stopClock() {
            if (clockRunning) {
                baseElapsedSeconds += (System.nanoTime() - runStartedNanos) / 1_000_000_000.0;
                clockRunning = false;
                lastUpdatedAt = ISO.format(Instant.now());
            }
        }

        double currentElapsedSeconds() {
            if (!clockRunning) return baseElapsedSeconds;
            return baseElapsedSeconds + (System.nanoTime() - runStartedNanos) / 1_000_000_000.0;
        }

        double nextMonotonicElapsedMs(long finishNanos) {
            double raw = (baseElapsedSeconds + (finishNanos - runStartedNanos) / 1_000_000_000.0) * 1000.0;
            if (raw < lastElapsedMs) raw = lastElapsedMs;
            lastElapsedMs = raw;
            return raw;
        }

        void appendLog(String line) {
            appendLogRaw(SecretHygiene.text(line));
        }

        private void appendLogRaw(String line) {
            liveLog.addLast(line);
            while (liveLog.size() > 60) liveLog.removeFirst();
        }

        void upsertActive(String key, int sizeBytes) {
            Integer idx = activePositions.get(key);
            if (idx != null) {
                activeObjects.get(idx).sizeBytes = sizeBytes;
            } else {
                activePositions.put(key, activeObjects.size());
                activeObjects.add(new ActiveEntry(key, sizeBytes));
            }
        }

        void removeActiveKeys(Set<String> keysToRemove) {
            if (keysToRemove.isEmpty() || activeObjects.isEmpty()) return;
            boolean removed = false;
            ArrayList<ActiveEntry> kept = new ArrayList<>(activeObjects.size());
            for (ActiveEntry entry : activeObjects) {
                if (keysToRemove.contains(entry.key)) {
                    removed = true;
                } else {
                    kept.add(entry);
                }
            }
            if (!removed) return;
            activeObjects.clear();
            activePositions.clear();
            for (int i = 0; i < kept.size(); i++) {
                ActiveEntry e = kept.get(i);
                activeObjects.add(e);
                activePositions.put(e.key, i);
            }
        }

        void removeActiveKey(String key) {
            Integer idx = activePositions.remove(key);
            if (idx == null) return;
            activeObjects.remove(idx.intValue());
            for (int i = idx; i < activeObjects.size(); i++) {
                activePositions.put(activeObjects.get(i).key, i);
            }
        }

        void record(OpRecord rec) {
            history.addLast(rec);
            if (history.size() > HISTORY_LIMIT) history.removeFirst();
            accumulateOnly(rec);
        }

        private void accumulateOnly(OpRecord rec) {
            long count = rec.operationCount;
            processedCount += count;
            totalRecordCount++;
            totalBytes += rec.bytesTransferred;
            totalLatencyMs += rec.latencyMs;
            operationsByType.merge(rec.operation, count, Long::sum);
            checksumStats.merge(rec.checksumState, count, Long::sum);
            WindowStats ws = windows.computeIfAbsent(rec.second, ignored -> new WindowStats());
            ws.operationsCount += count;
            ws.bytes += rec.bytesTransferred;
            ws.latencyMs += rec.latencyMs;
            ws.records++;
            ws.operations.merge(rec.operation, count, Long::sum);
            while (windows.size() > MAX_WINDOWS) {
                windows.pollFirstEntry();
            }
            if ("validated_failure".equals(rec.checksumState)) {
                errorCount++;
            }
        }

        /** Captures a consistent snapshot quickly under {@link #lock} so summary/JSON work runs unlocked. */
        Snapshot captureSnapshot() {
            double elapsed = currentElapsedSeconds();
            if (!operationCountMode && "completed".equals(status) && elapsed < durationSeconds) {
                elapsed = durationSeconds;
            }
            ArrayList<OpRecord> historyCopy = new ArrayList<>(history);
            ArrayList<ActiveEntry> activeCopy = new ArrayList<>(activeObjects.size());
            for (ActiveEntry e : activeObjects) activeCopy.add(new ActiveEntry(e.key, e.sizeBytes));
            TreeMap<Integer, WindowStats> windowsCopy = new TreeMap<>();
            for (var e : windows.entrySet()) windowsCopy.put(e.getKey(), e.getValue().copy());
            return new Snapshot(
                    id, profileId, new LinkedHashMap<>(config), benchmarkPrefix,
                    status, startedAt, clockRunning ? ISO.format(Instant.now()) : lastUpdatedAt, completedAt,
                    elapsed, processedCount, totalRecordCount, totalBytes, totalLatencyMs,
                    errorCount, retryCount, cacheBytes,
                    nextObjectIndex, nextActiveIndex, nextSizeIndex,
                    sizes, checksumAlgorithm,
                    new ArrayList<>(liveLog),
                    new LinkedHashMap<>(operationsByType),
                    new LinkedHashMap<>(checksumStats),
                    windowsCopy, historyCopy, activeCopy);
        }
    }

    /** Immutable point-in-time snapshot built outside any lock. */
    static final class Snapshot {
        final String id, profileId, benchmarkPrefix, status, startedAt, lastUpdatedAt, completedAt, checksumAlgorithm;
        final Map<String, Object> config;
        final double activeElapsedSeconds, totalLatencyMs;
        final long processedCount, totalRecordCount, totalBytes, errorCount, retryCount, cacheBytes;
        final int nextObjectIndex, nextActiveIndex, nextSizeIndex;
        final List<Integer> sizes;
        final List<String> liveLog;
        final Map<String, Long> operationsByType, checksumStats;
        final TreeMap<Integer, WindowStats> windows;
        final List<OpRecord> history;
        final List<ActiveEntry> activeObjects;

        Snapshot(String id, String profileId, Map<String, Object> config, String benchmarkPrefix,
                 String status, String startedAt, String lastUpdatedAt, String completedAt,
                 double activeElapsedSeconds, long processedCount, long totalRecordCount,
                 long totalBytes, double totalLatencyMs, long errorCount, long retryCount, long cacheBytes,
                 int nextObjectIndex, int nextActiveIndex, int nextSizeIndex,
                 List<Integer> sizes, String checksumAlgorithm, List<String> liveLog,
                 Map<String, Long> operationsByType, Map<String, Long> checksumStats,
                 TreeMap<Integer, WindowStats> windows, List<OpRecord> history, List<ActiveEntry> activeObjects) {
            this.id = id; this.profileId = profileId; this.config = config; this.benchmarkPrefix = benchmarkPrefix;
            this.status = status; this.startedAt = startedAt; this.lastUpdatedAt = lastUpdatedAt; this.completedAt = completedAt;
            this.activeElapsedSeconds = activeElapsedSeconds; this.processedCount = processedCount;
            this.totalRecordCount = totalRecordCount; this.totalBytes = totalBytes; this.totalLatencyMs = totalLatencyMs;
            this.errorCount = errorCount; this.retryCount = retryCount; this.cacheBytes = cacheBytes;
            this.nextObjectIndex = nextObjectIndex; this.nextActiveIndex = nextActiveIndex; this.nextSizeIndex = nextSizeIndex;
            this.sizes = sizes; this.checksumAlgorithm = checksumAlgorithm; this.liveLog = liveLog;
            this.operationsByType = operationsByType; this.checksumStats = checksumStats;
            this.windows = windows; this.history = history; this.activeObjects = activeObjects;
        }

        Map<String, Object> buildSummary() {
            int n = history.size();
            double[] allLatencies = new double[n];
            TreeMap<Integer, DoubleList> windowLatencies = new TreeMap<>();
            TreeMap<Integer, DoubleList> sizeLatencies = new TreeMap<>();
            List<Map<String, Object>> latencyTimeline = new ArrayList<>(n);
            long seqBase = Math.max(0L, totalRecordCount - n);

            for (int i = 0; i < n; i++) {
                OpRecord r = history.get(i);
                allLatencies[i] = r.latencyMs;
                int sec = Math.max(r.second, 1);
                windowLatencies.computeIfAbsent(sec, ignored -> new DoubleList()).add(r.latencyMs);
                if (r.sizeBytes > 0) {
                    sizeLatencies.computeIfAbsent(r.sizeBytes, ignored -> new DoubleList()).add(r.latencyMs);
                }
                Map<String, Object> pt = new LinkedHashMap<>(16);
                pt.put("sequence", seqBase + i + 1);
                pt.put("operation", r.operation.toUpperCase(Locale.ROOT));
                pt.put("second", sec);
                pt.put("elapsedMs", round1(r.elapsedMs));
                pt.put("label", timelineLabel(r.elapsedMs / 1000.0));
                pt.put("latencyMs", round1(r.latencyMs));
                pt.put("sizeBytes", r.sizeBytes);
                pt.put("bytesTransferred", r.bytesTransferred);
                pt.put("operationCount", r.operationCount);
                pt.put("success", Boolean.TRUE);
                pt.put("key", r.key);
                latencyTimeline.add(pt);
            }

            Arrays.sort(allLatencies);

            int lastSecond = Math.max(1, (int) Math.ceil(activeElapsedSeconds));
            if (!windows.isEmpty()) lastSecond = Math.max(lastSecond, windows.lastKey());
            if (!windowLatencies.isEmpty()) lastSecond = Math.max(lastSecond, windowLatencies.lastKey());
            int firstSecond = Math.max(1, lastSecond - (MAX_WINDOWS - 1));

            List<Map<String, Object>> throughputSeries = new ArrayList<>(lastSecond - firstSecond + 1);
            int peakOps = 0;
            long peakBytes = 0;
            for (int sec = firstSecond; sec <= lastSecond; sec++) {
                WindowStats ws = windows.get(sec);
                DoubleList wl = windowLatencies.get(sec);
                int opsPerSecond = ws == null ? 0 : (int) ws.operationsCount;
                long bytesPerSecond = ws == null ? 0L : ws.bytes;
                double avgLat = ws == null ? 0.0 : round1(ws.latencyMs / Math.max(ws.records, 1L));
                double p95Lat = wl == null ? 0.0 : round1(wl.percentile(95.0));
                Map<String, Object> winOps = new LinkedHashMap<>(4);
                if (ws != null) winOps.putAll(ws.operations);
                if (opsPerSecond > peakOps) peakOps = opsPerSecond;
                if (bytesPerSecond > peakBytes) peakBytes = bytesPerSecond;

                Map<String, Object> point = new LinkedHashMap<>(10);
                point.put("second", sec);
                point.put("label", sec + "s");
                point.put("opsPerSecond", opsPerSecond);
                point.put("bytesPerSecond", bytesPerSecond);
                point.put("averageLatencyMs", avgLat);
                point.put("p95LatencyMs", p95Lat);
                point.put("operations", winOps);
                throughputSeries.add(point);
            }

            List<Map<String, Object>> sizeLatencyBuckets = new ArrayList<>(sizeLatencies.size());
            for (var entry : sizeLatencies.entrySet()) {
                DoubleList dl = entry.getValue();
                dl.sort();
                Map<String, Object> bucket = new LinkedHashMap<>(8);
                bucket.put("sizeBytes", entry.getKey());
                bucket.put("count", dl.size);
                bucket.put("avgLatencyMs", round1(dl.mean()));
                bucket.put("p50LatencyMs", round1(dl.percentileSorted(50.0)));
                bucket.put("p95LatencyMs", round1(dl.percentileSorted(95.0)));
                bucket.put("p99LatencyMs", round1(dl.percentileSorted(99.0)));
                sizeLatencyBuckets.add(bucket);
            }

            long averageObjectSize = 0;
            for (int sz : sizes) averageObjectSize += sz;
            if (!sizes.isEmpty()) averageObjectSize /= sizes.size();

            double denom = Math.max(activeElapsedSeconds, 0.000001);
            Map<String, Object> percentiles = new LinkedHashMap<>(8);
            percentiles.put("p50", round1(percentileSorted(allLatencies, allLatencies.length, 50.0)));
            percentiles.put("p75", round1(percentileSorted(allLatencies, allLatencies.length, 75.0)));
            percentiles.put("p90", round1(percentileSorted(allLatencies, allLatencies.length, 90.0)));
            percentiles.put("p95", round1(percentileSorted(allLatencies, allLatencies.length, 95.0)));
            percentiles.put("p99", round1(percentileSorted(allLatencies, allLatencies.length, 99.0)));
            percentiles.put("p999", round1(percentileSorted(allLatencies, allLatencies.length, 99.9)));

            Map<String, Object> detailMetrics = new LinkedHashMap<>(24);
            detailMetrics.put("checksumAlgorithm", checksumAlgorithm);
            detailMetrics.put("sampleCount", Math.max(throughputSeries.size(), 1));
            detailMetrics.put("sampleWindowSeconds", 1);
            detailMetrics.put("averageOpsPerSecond", round1(processedCount / denom));
            detailMetrics.put("peakOpsPerSecond", peakOps);
            detailMetrics.put("averageBytesPerSecond", round1(totalBytes / denom));
            detailMetrics.put("peakBytesPerSecond", peakBytes);
            detailMetrics.put("averageObjectSizeBytes", averageObjectSize);
            detailMetrics.put("checksumValidated", checksumStats.getOrDefault("validated_success", 0L));
            detailMetrics.put("errorCount", errorCount);
            detailMetrics.put("retryCount", retryCount);
            detailMetrics.put("historyLimit", HISTORY_LIMIT);
            detailMetrics.put("historyRecordsRetained", n);
            detailMetrics.put("historyTruncated", totalRecordCount > n);
            detailMetrics.put("latencyStatisticsScope", "retained-recent-requests");
            detailMetrics.put("cacheBytes", cacheBytes);

            Map<String, Object> summary = new LinkedHashMap<>(12);
            summary.put("totalOperations", processedCount);
            summary.put("operationsByType", new LinkedHashMap<>(operationsByType));
            summary.put("latencyPercentilesMs", percentiles);
            summary.put("throughputSeries", throughputSeries);
            summary.put("latencyTimeline", latencyTimeline);
            summary.put("sizeLatencyBuckets", sizeLatencyBuckets);
            summary.put("checksumStats", new LinkedHashMap<>(checksumStats));
            summary.put("detailMetrics", detailMetrics);
            return summary;
        }

        Map<String, Object> toPublicState(boolean includeSummary) {
            Map<String, Object> summary = includeSummary ? buildSummary() : null;
            List<Map<String, Object>> historyMaps = new ArrayList<>(history.size());
            for (OpRecord r : history) historyMaps.add(r.toHistoryMap());
            List<Map<String, Object>> activeMaps = new ArrayList<>(activeObjects.size());
            for (ActiveEntry e : activeObjects) activeMaps.add(e.toMap());
            Map<String, Object> windowMaps = new LinkedHashMap<>(windows.size() * 2 + 1);
            for (var e : windows.entrySet()) windowMaps.put(String.valueOf(e.getKey()), e.getValue().toMap());

            double denom = Math.max(activeElapsedSeconds, 0.000001);
            Map<String, Object> state = new LinkedHashMap<>(36);
            state.put("id", id);
            state.put("profileId", profileId);
            state.put("config", config);
            state.put("status", status);
            state.put("processedCount", processedCount);
            state.put("startedAt", startedAt);
            state.put("lastUpdatedAt", lastUpdatedAt);
            state.put("activeElapsedSeconds", activeElapsedSeconds);
            state.put("completedAt", completedAt);
            state.put("averageLatencyMs", round1(totalLatencyMs / Math.max(totalRecordCount, 1L)));
            state.put("throughputOpsPerSecond", round1(processedCount / denom));
            state.put("liveLog", liveLog);
            state.put("resultSummary", summary);
            state.put("history", historyMaps);
            state.put("activeObjects", activeMaps);
            state.put("nextObjectIndex", nextObjectIndex);
            state.put("nextActiveIndex", nextActiveIndex);
            state.put("nextSizeIndex", nextSizeIndex);
            state.put("benchmarkPrefix", benchmarkPrefix);
            state.put("totalRecordCount", totalRecordCount);
            state.put("totalBytes", totalBytes);
            state.put("totalLatencyMs", totalLatencyMs);
            state.put("totalOperationsByType", new LinkedHashMap<>(operationsByType));
            state.put("totalChecksumStats", new LinkedHashMap<>(checksumStats));
            state.put("throughputWindows", windowMaps);
            state.put("errorCount", errorCount);
            state.put("retryCount", retryCount);
            state.put("cacheBytes", cacheBytes);
            return state;
        }
    }

    private static final class DoubleList {
        private double[] values = new double[16];
        int size;
        private double sum;
        private boolean sorted;

        void add(double v) {
            if (size == values.length) values = Arrays.copyOf(values, values.length * 2);
            values[size++] = v;
            sum += v;
            sorted = false;
        }

        void sort() {
            if (!sorted) {
                Arrays.sort(values, 0, size);
                sorted = true;
            }
        }

        double mean() { return size == 0 ? 0.0 : sum / size; }

        double percentile(double p) {
            sort();
            return percentileSorted(p);
        }

        double percentileSorted(double p) {
            return BenchmarkRuntime.percentileSorted(values, size, p);
        }
    }

    static double percentileSorted(double[] sorted, int length, double percentile) {
        if (length == 0) return 0.0;
        if (length == 1) return sorted[0];
        double rank = ((length - 1) * percentile) / 100.0;
        int lower = (int) Math.floor(rank);
        int upper = Math.min(lower + 1, length - 1);
        double weight = rank - lower;
        return sorted[lower] + ((sorted[upper] - sorted[lower]) * weight);
    }

    static double round1(double value) {
        return Math.round(value * 10.0) / 10.0;
    }

    static String timelineLabel(double elapsedSeconds) {
        if (elapsedSeconds >= 100) return String.format(Locale.US, "%.0fs", elapsedSeconds);
        if (elapsedSeconds >= 10) return String.format(Locale.US, "%.1fs", elapsedSeconds);
        return String.format(Locale.US, "%.2fs", elapsedSeconds);
    }

    static List<Integer> parseSizes(Map<String, Object> config) {
        if (!(config.get("objectSizes") instanceof List<?> raw)) return List.of(4096);
        List<Integer> result = new ArrayList<>(raw.size());
        for (Object item : raw) {
            int size = asInt(item);
            if (size > 0) result.add(size);
        }
        return result.isEmpty() ? List.of(4096) : result;
    }

    private static String strOr(Map<?, ?> map, String key, String fallback) {
        Object value = map.get(key);
        return value == null ? fallback : String.valueOf(value);
    }

    private static int asInt(Object value) {
        if (value instanceof Number n) return n.intValue();
        try { return Integer.parseInt(String.valueOf(value)); } catch (Exception ignored) { return 0; }
    }

    private static long asLong(Object value) {
        if (value instanceof Number n) return n.longValue();
        try { return Long.parseLong(String.valueOf(value)); } catch (Exception ignored) { return 0L; }
    }

    private static double asDouble(Object value) {
        if (value instanceof Number n) return n.doubleValue();
        try { return Double.parseDouble(String.valueOf(value)); } catch (Exception ignored) { return 0.0; }
    }
}
