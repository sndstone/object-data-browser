package com.example.s3browser;

import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import software.amazon.awssdk.auth.credentials.AwsBasicCredentials;
import software.amazon.awssdk.auth.credentials.AwsCredentialsProvider;
import software.amazon.awssdk.auth.credentials.AwsSessionCredentials;
import software.amazon.awssdk.auth.credentials.StaticCredentialsProvider;
import software.amazon.awssdk.core.sync.RequestBody;
import software.amazon.awssdk.core.ResponseInputStream;
import software.amazon.awssdk.core.client.config.ClientOverrideConfiguration;
import software.amazon.awssdk.core.exception.SdkClientException;
import software.amazon.awssdk.core.retry.RetryPolicy;
import software.amazon.awssdk.http.apache.ApacheHttpClient;
import software.amazon.awssdk.regions.Region;
import software.amazon.awssdk.services.s3.S3Client;
import software.amazon.awssdk.services.s3.S3Configuration;
import software.amazon.awssdk.services.s3.model.AbortMultipartUploadRequest;
import software.amazon.awssdk.services.s3.model.Bucket;
import software.amazon.awssdk.services.s3.model.BucketLocationConstraint;
import software.amazon.awssdk.services.s3.model.BucketVersioningStatus;
import software.amazon.awssdk.services.s3.model.CORSConfiguration;
import software.amazon.awssdk.services.s3.model.CORSRule;
import software.amazon.awssdk.services.s3.model.CreateBucketConfiguration;
import software.amazon.awssdk.services.s3.model.CreateBucketRequest;
import software.amazon.awssdk.services.s3.model.CreateMultipartUploadRequest;
import software.amazon.awssdk.services.s3.model.DefaultRetention;
import software.amazon.awssdk.services.s3.model.Delete;
import software.amazon.awssdk.services.s3.model.DeleteBucketCorsRequest;
import software.amazon.awssdk.services.s3.model.DeleteBucketEncryptionRequest;
import software.amazon.awssdk.services.s3.model.DeleteBucketLifecycleRequest;
import software.amazon.awssdk.services.s3.model.DeleteBucketPolicyRequest;
import software.amazon.awssdk.services.s3.model.DeleteBucketRequest;
import software.amazon.awssdk.services.s3.model.DeleteBucketTaggingRequest;
import software.amazon.awssdk.services.s3.model.DeleteMarkerEntry;
import software.amazon.awssdk.services.s3.model.DeleteObjectRequest;
import software.amazon.awssdk.services.s3.model.DeleteObjectsRequest;
import software.amazon.awssdk.services.s3.model.ExpirationStatus;
import software.amazon.awssdk.services.s3.model.CompletedMultipartUpload;
import software.amazon.awssdk.services.s3.model.CompletedPart;
import software.amazon.awssdk.services.s3.model.CompleteMultipartUploadRequest;
import software.amazon.awssdk.services.s3.model.GetBucketCorsRequest;
import software.amazon.awssdk.services.s3.model.GetBucketEncryptionRequest;
import software.amazon.awssdk.services.s3.model.GetBucketLifecycleConfigurationRequest;
import software.amazon.awssdk.services.s3.model.GetBucketPolicyRequest;
import software.amazon.awssdk.services.s3.model.GetBucketTaggingRequest;
import software.amazon.awssdk.services.s3.model.GetBucketVersioningRequest;
import software.amazon.awssdk.services.s3.model.GetObjectLockConfigurationRequest;
import software.amazon.awssdk.services.s3.model.GetObjectRequest;
import software.amazon.awssdk.services.s3.model.GetObjectTaggingRequest;
import software.amazon.awssdk.services.s3.model.HeadObjectRequest;
import software.amazon.awssdk.services.s3.model.LifecycleRule;
import software.amazon.awssdk.services.s3.model.ListBucketsRequest;
import software.amazon.awssdk.services.s3.model.ListObjectVersionsRequest;
import software.amazon.awssdk.services.s3.model.ListObjectsV2Request;
import software.amazon.awssdk.services.s3.model.NoncurrentVersionTransition;
import software.amazon.awssdk.services.s3.model.ObjectIdentifier;
import software.amazon.awssdk.services.s3.model.ObjectLockConfiguration;
import software.amazon.awssdk.services.s3.model.ObjectVersion;
import software.amazon.awssdk.services.s3.model.PutBucketCorsRequest;
import software.amazon.awssdk.services.s3.model.PutBucketEncryptionRequest;
import software.amazon.awssdk.services.s3.model.PutBucketLifecycleConfigurationRequest;
import software.amazon.awssdk.services.s3.model.PutBucketPolicyRequest;
import software.amazon.awssdk.services.s3.model.PutBucketTaggingRequest;
import software.amazon.awssdk.services.s3.model.PutBucketVersioningRequest;
import software.amazon.awssdk.services.s3.model.PutObjectRequest;
import software.amazon.awssdk.services.s3.model.S3Exception;
import software.amazon.awssdk.services.s3.model.ServerSideEncryptionByDefault;
import software.amazon.awssdk.services.s3.model.ServerSideEncryptionConfiguration;
import software.amazon.awssdk.services.s3.model.ServerSideEncryptionRule;
import software.amazon.awssdk.services.s3.model.Tag;
import software.amazon.awssdk.services.s3.model.Tagging;
import software.amazon.awssdk.services.s3.model.Transition;
import software.amazon.awssdk.services.s3.model.UploadPartRequest;
import software.amazon.awssdk.services.s3.model.VersioningConfiguration;
import software.amazon.awssdk.services.s3.presigner.S3Presigner;
import software.amazon.awssdk.services.s3.presigner.model.GetObjectPresignRequest;

import javax.net.ssl.TrustManager;
import javax.net.ssl.X509TrustManager;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.net.URI;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashSet;
import java.util.LinkedHashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

public final class Main {
    private static final String ENGINE_VERSION = "2.4.2";
    private static final int REQUEST_POOL_SIZE = 8;
    // The desktop host normally sends one request per process. Allow a burst of 32 queued
    // requests in addition to eight active requests, without retaining an unbounded backlog.
    static final int REQUEST_QUEUE_SIZE = 32;
    private static final int DELETE_BATCH_LIMIT = 1000;
    private static final Object STDOUT_LOCK = new Object();
    private static final ConcurrentHashMap<String, JobControl> TRANSFER_REGISTRY = new ConcurrentHashMap<>();
    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static final DateTimeFormatter ISO = DateTimeFormatter.ISO_OFFSET_DATE_TIME.withZone(ZoneOffset.UTC);
    static final TrustManager[] TRUST_ALL_MANAGERS = new TrustManager[] {
        new X509TrustManager() {
            @Override
            public void checkClientTrusted(java.security.cert.X509Certificate[] chain, String authType) {
            }

            @Override
            public void checkServerTrusted(java.security.cert.X509Certificate[] chain, String authType) {
            }

            @Override
            public java.security.cert.X509Certificate[] getAcceptedIssuers() {
                return new java.security.cert.X509Certificate[0];
            }
        }
    };
    private static final List<String> SUPPORTED_METHODS = List.of(
        "health",
        "getCapabilities",
        "testProfile",
        "listBuckets",
        "createBucket",
        "deleteBucket",
        "setBucketVersioning",
        "putBucketLifecycle",
        "deleteBucketLifecycle",
        "putBucketPolicy",
        "deleteBucketPolicy",
        "putBucketCors",
        "deleteBucketCors",
        "putBucketEncryption",
        "deleteBucketEncryption",
        "putBucketTagging",
        "deleteBucketTagging",
        "listObjects",
        "getBucketAdminState",
        "listObjectVersions",
        "getObjectDetails",
        "createFolder",
        "copyObject",
        "moveObject",
        "deleteObjects",
        "deleteObjectVersions",
        "startUpload",
        "startDownload",
        "pauseTransfer",
        "resumeTransfer",
        "cancelTransfer",
        "generatePresignedUrl",
        "runPutTestData",
        "runDeleteAll",
        "cancelToolExecution",
        "startBenchmark",
        "getBenchmarkStatus",
        "pauseBenchmark",
        "resumeBenchmark",
        "stopBenchmark",
        "exportBenchmarkResults",
        "s3ConformanceOp"
    );

    private Main() {
    }

    static void emitStructuredLog(String level, String category, String message, String source) {
        message = SecretHygiene.text(message);
        category = SecretHygiene.text(category);
        source = SecretHygiene.text(source);
        try {
            System.err.println("S3_BROWSER_LOG " + MAPPER.writeValueAsString(orderedMap(
                "level", level,
                "category", category,
                "message", message,
                "source", source
            )));
        } catch (IOException ignored) {
            System.err.println(
                    "S3_BROWSER_LOG {\"level\":\""
                            + level
                            + "\",\"category\":\""
                            + category
                            + "\",\"message\":\""
                            + message.replace("\"", "\\\"")
                            + "\",\"source\":\""
                            + source
                            + "\"}");
        }
    }

    public static void main(String[] args) throws Exception {
        SecretHygiene.disableWireLogging();
        var reader = new InputFrames(System.in, InputFrames.MAX_BYTES);
        ExecutorService requestPool = newRequestPool();
        ExecutorService controlPool = newControlPool();
        try {
            // Read requests on the main thread and dispatch each to a bounded worker pool so the
            // engine stays responsive to control requests (pause/resume/cancel) while long-running
            // transfers execute. All stdout writes are serialized through writeLine, and the desktop
            // host correlates responses by requestId, so out-of-order responses are expected.
            while (true) {
                String line;
                try { line = reader.read(); }
                catch (InputFrames.TooLargeException error) {
                    writeAdmissionError(null, "invalid_request", "Input frame exceeds the 64 MiB limit.");
                    continue;
                }
                if (line == null) break;
                final String request = line.trim();
                if (request.isEmpty()) {
                    continue;
                }
                dispatchRequest(requestPool, controlPool, request);
            }
        } finally {
            requestPool.shutdown();
            try {
                if (!requestPool.awaitTermination(60, TimeUnit.SECONDS))
                    BoundedTasks.shutdownAndAwait(requestPool);
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                BoundedTasks.shutdownAndAwait(requestPool);
            } finally {
                controlPool.shutdown();
                try {
                    if (!controlPool.awaitTermination(60, TimeUnit.SECONDS))
                        BoundedTasks.shutdownAndAwait(controlPool);
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    BoundedTasks.shutdownAndAwait(controlPool);
                }
            }
        }
    }

    static ThreadPoolExecutor newRequestPool() {
        return new ThreadPoolExecutor(REQUEST_POOL_SIZE, REQUEST_POOL_SIZE, 0, TimeUnit.MILLISECONDS,
            new ArrayBlockingQueue<>(REQUEST_QUEUE_SIZE));
    }

    static ThreadPoolExecutor newControlPool() {
        // Benchmark controls can wait on a benchmark's state lock. Keep that wait off the
        // reader so transfer resume/cancel can still land. A control flood applies reader
        // backpressure instead of rejecting controls or retaining an unbounded queue.
        return new ThreadPoolExecutor(4, 4, 0, TimeUnit.MILLISECONDS,
            new ArrayBlockingQueue<>(REQUEST_QUEUE_SIZE), new ThreadPoolExecutor.CallerRunsPolicy());
    }

    static void dispatchRequest(ExecutorService requestPool, ExecutorService controlPool, String request) {
        String method = requestMethod(request);
        if ("pauseTransfer".equals(method) || "resumeTransfer".equals(method)
                || "cancelTransfer".equals(method) || "cancelToolExecution".equals(method)) {
            // A paused transfer holds a worker. Its controls must bypass request admission.
            processRequest(request);
        } else if ("getBenchmarkStatus".equals(method) || "pauseBenchmark".equals(method)
                || "resumeBenchmark".equals(method) || "stopBenchmark".equals(method)) {
            controlPool.execute(() -> processRequest(request));
        } else {
            try { requestPool.execute(() -> processRequest(request)); }
            catch (RejectedExecutionException error) {
                String requestId = null;
                try { requestId = text(MAPPER.readTree(request), "requestId"); }
                catch (IOException ignored) {}
                writeAdmissionError(requestId, "overloaded", "Request queue is full; retry after active requests finish.");
            }
        }
    }

    private static void writeAdmissionError(String requestId, String code, String message) {
        writeResponse(orderedMap("requestId", requestId, "ok", false,
            "error", orderedMap("code", code, "message", message, "details", Map.of())));
    }

    private static String requestMethod(String line) {
        try {
            return text(MAPPER.readTree(line), "method");
        } catch (IOException error) {
            // Malformed JSON: let the worker path parse it and emit the proper error response.
            return "";
        }
    }

    private static void processRequest(String line) {
        String requestId = null;
        SecretHygiene secrets = null;
        try {
            JsonNode payload = MAPPER.readTree(line);
            secrets = new SecretHygiene(payload);
            requestId = text(payload, "requestId");
            Map<String, Object> result = handleRequest(payload);
            writeResponse(orderedMap(
                "requestId", requestId,
                "ok", true,
                "result", result
            ));
        } catch (Exception error) {
            SidecarException mapped = mapException(error);
            writeResponse(orderedMap(
                "requestId", requestId,
                "ok", false,
                "error", orderedMap(
                    "code", mapped.code,
                    "message", mapped.message,
                    "details", mapped.details
                )
            ));
        } finally {
            if (secrets != null) secrets.close();
        }
    }

    private static void writeLine(String json) {
        synchronized (STDOUT_LOCK) {
            // PrintStream's Windows encoding can differ from the UTF-8 input
            // and corrupt keys, cursors and request IDs in JSON responses.
            System.out.writeBytes((json + "\n").getBytes(StandardCharsets.UTF_8));
            System.out.flush();
        }
    }

    private static void writeResponse(Map<String, Object> response) {
        try {
            writeLine(MAPPER.writeValueAsString(SecretHygiene.clean(response)));
        } catch (IOException error) {
            emitStructuredLog("ERROR", "Transport",
                "Failed to serialize response: " + error.getMessage(), "engine");
        }
    }

    private static Map<String, Object> handleRequest(JsonNode payload) throws Exception {
        String method = text(payload, "method");
        JsonNode params = payload.path("params");
        return switch (method) {
            case "health" -> health();
            case "getCapabilities" -> getCapabilities(params);
            case "testProfile" -> testProfile(params.path("profile"));
            case "listBuckets" -> listBuckets(params.path("profile"));
            case "createBucket" -> createBucket(params);
            case "deleteBucket" -> deleteBucket(params);
            case "setBucketVersioning" -> setBucketVersioning(params);
            case "putBucketLifecycle" -> putBucketLifecycle(params);
            case "deleteBucketLifecycle" -> deleteBucketLifecycle(params);
            case "putBucketPolicy" -> putBucketPolicy(params);
            case "deleteBucketPolicy" -> deleteBucketPolicy(params);
            case "putBucketCors" -> putBucketCors(params);
            case "deleteBucketCors" -> deleteBucketCors(params);
            case "putBucketEncryption" -> putBucketEncryption(params);
            case "deleteBucketEncryption" -> deleteBucketEncryption(params);
            case "putBucketTagging" -> putBucketTagging(params);
            case "deleteBucketTagging" -> deleteBucketTagging(params);
            case "listObjects" -> listObjects(params);
            case "getBucketAdminState" -> getBucketAdminState(params);
            case "listObjectVersions" -> listObjectVersions(params);
            case "getObjectDetails" -> getObjectDetails(params);
            case "createFolder" -> createFolder(params);
            case "copyObject" -> copyObject(params);
            case "moveObject" -> moveObject(params);
            case "deleteObjects" -> deleteObjects(params);
            case "deleteObjectVersions" -> deleteObjectVersions(params);
            case "startUpload" -> startUpload(params);
            case "startDownload" -> startDownload(params);
            case "pauseTransfer" -> transferControl(params, "paused");
            case "resumeTransfer" -> transferControl(params, "running");
            case "cancelTransfer" -> transferControl(params, "cancelled");
            case "generatePresignedUrl" -> generatePresignedUrl(params);
            case "runPutTestData" -> runPutTestData(params);
            case "runDeleteAll" -> runDeleteAll(params);
            case "cancelToolExecution" -> cancelToolExecution(params);
            case "startBenchmark" -> startBenchmark(params);
            case "getBenchmarkStatus" -> getBenchmarkStatus(params);
            case "pauseBenchmark" -> pauseBenchmark(params);
            case "resumeBenchmark" -> resumeBenchmark(params);
            case "stopBenchmark" -> stopBenchmark(params);
            case "exportBenchmarkResults" -> exportBenchmarkResults(params);
            case "s3ConformanceOp" -> S3Conformance.run(params);
            default -> throw new SidecarException(
                "unsupported_feature",
                "Method " + method + " is not implemented in the Java engine."
            );
        };
    }

    private static Map<String, Object> health() {
        return orderedMap(
            "engine", "java",
            "version", ENGINE_VERSION,
            "available", true,
            "methods", SUPPORTED_METHODS,
            "nativeSdk", "aws-sdk-java-v2"
        );
    }

    private static Map<String, Object> getCapabilities(JsonNode params) {
        List<Map<String, Object>> items =
                List.of(
                        capability("bucket.lifecycle", "Lifecycle policy CRUD", "supported", null),
                        capability("bucket.policy", "Bucket policy CRUD", "supported", null),
                        capability("bucket.cors", "Bucket CORS CRUD", "supported", null),
                        capability("bucket.encryption", "Bucket encryption", "supported", null),
                        capability("object.encryption.sse-s3", "SSE-S3", "supported", null),
                        capability("object.encryption.sse-kms", "SSE-KMS", "supported", null),
                        capability("object.encryption.dsse-kms", "DSSE-KMS", "supported", null),
                        capability("object.encryption.sse-c", "SSE-C", "supported", null),
                        clientEncryptionCapability(),
                        capability("object.encryption.azure-scope", "Azure encryption scope", "unsupported", "The Java engine has no Azure support."),
                        capability("object.encryption.azure-cpk", "Azure customer key", "unsupported", "The Java engine has no Azure support."),
                        capability("bucket.tagging", "Bucket tagging", "supported", null),
                        capability("bucket.versioning", "Bucket versioning", "supported", null),
                        capability("object.copy_move", "Copy, move, rename", "supported", null),
                        capability(
                                "object.resumable",
                                "Resumable transfer jobs",
                                "unknown",
                                "Desktop host currently uses one request per sidecar process."),
                        capability(
                                "tools.bulk-delete",
                                "Delete-all maintenance tool",
                                "supported",
                                null),
                        capability("benchmark", "Integrated benchmark mode", "supported", null),
                        S3Conformance.capability(params));
        return orderedMap("items", items);
    }

    private static Map<String, Object> testProfile(JsonNode profileNode) {
        Profile profile = parseProfile(profileNode);
        try (S3Client client = buildClient(profile)) {
            String known = profileNode.path("knownBucket").asText("").trim();
            if (!known.isEmpty()) {
                client.listObjectsV2(
                        ListObjectsV2Request.builder().bucket(known).maxKeys(1).build());
                return orderedMap("ok", true, "bucketCount", 1, "endpoint", profile.endpointUrl);
            }
            var output = client.listBuckets(ListBucketsRequest.builder().build());
            String endpoint = URI.create(profile.endpointUrl).getHost();
            if (endpoint == null || endpoint.isBlank()) {
                endpoint = profile.endpointUrl;
            }
            return orderedMap(
                "ok", true,
                "bucketCount", output.buckets().size(),
                "endpoint", endpoint
            );
        }
    }

    private static Map<String, Object> listBuckets(JsonNode profileNode) {
        Profile profile = parseProfile(profileNode);
        try (S3Client client = buildClient(profile)) {
            String known = profileNode.path("knownBucket").asText("").trim();
            if (!known.isEmpty())
                return orderedMap(
                        "items",
                        List.of(
                                orderedMap(
                                        "name",
                                        known,
                                        "region",
                                        profile.region,
                                        "objectCountHint",
                                        0,
                                        "versioningEnabled",
                                        false,
                                        "createdAt",
                                        nowIso())));
            List<Map<String, Object>> items = new ArrayList<>();
            String token = null;
            java.util.Set<String> seen = new java.util.HashSet<>();
            do {
                var page =
                        client.listBuckets(
                                ListBucketsRequest.builder()
                                        .maxBuckets(1000)
                                        .continuationToken(token)
                                        .build());
                for (Bucket bucket : page.buckets())
                    items.add(
                            orderedMap(
                                    "name",
                                    bucket.name(),
                                    "region",
                                    profile.region,
                                    "objectCountHint",
                                    0,
                                    "versioningEnabled",
                                    false,
                                    "createdAt",
                                    serializeTime(bucket.creationDate())));
                token = blankToNull(page.continuationToken());
                if (token != null && !seen.add(token))
                    throw new SidecarException(
                            "invalid_response", "Bucket listing repeated a continuation token.");
            } while (token != null);
            return orderedMap("items", items);
        }
    }

    private static Map<String, Object> createBucket(JsonNode params) throws IOException {
        Profile profile = parseProfile(params.path("profile"));
        String bucketName = requiredText(params, "bucketName", "Bucket name is required.");
        boolean enableVersioning = params.path("enableVersioning").asBoolean(false);
        boolean enableObjectLock = params.path("enableObjectLock").asBoolean(false);
        try (S3Client client = buildClient(profile)) {
            CreateBucketRequest.Builder request = CreateBucketRequest.builder().bucket(bucketName);
            if (!"us-east-1".equals(profile.region)) {
                request.createBucketConfiguration(CreateBucketConfiguration.builder()
                    .locationConstraint(BucketLocationConstraint.fromValue(profile.region))
                    .build());
            }
            if (enableObjectLock) {
                request.objectLockEnabledForBucket(true);
            }
            client.createBucket(request.build());
            if (enableVersioning) {
                client.putBucketVersioning(PutBucketVersioningRequest.builder()
                    .bucket(bucketName)
                    .versioningConfiguration(VersioningConfiguration.builder()
                        .status(BucketVersioningStatus.ENABLED)
                        .build())
                    .build());
            }
        }
        return orderedMap(
            "name", bucketName,
            "region", profile.region,
            "objectCountHint", 0,
            "versioningEnabled", enableVersioning,
            "createdAt", nowIso()
        );
    }

    private static Map<String, Object> deleteBucket(JsonNode params) {
        BucketContext context = bucketContext(params);
        try (S3Client client = context.client()) {
            client.deleteBucket(DeleteBucketRequest.builder().bucket(context.bucketName()).build());
        }
        return orderedMap("deleted", true, "bucketName", context.bucketName());
    }

    private static Map<String, Object> setBucketVersioning(JsonNode params) {
        BucketContext context = bucketContext(params);
        boolean enabled = params.path("enabled").asBoolean(false);
        try (S3Client client = context.client()) {
            client.putBucketVersioning(PutBucketVersioningRequest.builder()
                .bucket(context.bucketName())
                .versioningConfiguration(VersioningConfiguration.builder()
                    .status(enabled ? BucketVersioningStatus.ENABLED : BucketVersioningStatus.SUSPENDED)
                    .build())
                .build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> putBucketLifecycle(JsonNode params) throws IOException {
        BucketContext context = bucketContext(params);
        String lifecycleJson =
                requiredText(
                        params, "lifecycleJson", "Bucket name and lifecycle JSON are required.");
        JsonNode configuration = MAPPER.readTree(lifecycleJson);
        configuration
                .fieldNames()
                .forEachRemaining(
                        field -> {
                            if (!List.of("Rules", "TransitionDefaultMinimumObjectSize")
                                    .contains(field))
                                throw new SidecarException(
                                        "unsupported_feature",
                                        "Unsupported lifecycle configuration field "
                                                + field
                                                + "; configuration was not changed.");
                        });
        try (S3Client client = context.client()) {
            client.putBucketLifecycleConfiguration(
                    PutBucketLifecycleConfigurationRequest.builder()
                            .transitionDefaultMinimumObjectSize(
                                    MAPPER.readTree(lifecycleJson)
                                            .path("TransitionDefaultMinimumObjectSize")
                                            .asText(null))
                            .bucket(context.bucketName())
                            .lifecycleConfiguration(
                                    software.amazon.awssdk.services.s3.model
                                            .BucketLifecycleConfiguration.builder()
                                            .rules(
                                                    parseLifecycleRules(
                                                            MAPPER.readTree(lifecycleJson)
                                                                    .path("Rules")))
                                            .build())
                            .build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> deleteBucketLifecycle(JsonNode params) {
        BucketContext context = bucketContext(params);
        try (S3Client client = context.client()) {
            client.deleteBucketLifecycle(DeleteBucketLifecycleRequest.builder().bucket(context.bucketName()).build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> putBucketPolicy(JsonNode params) {
        BucketContext context = bucketContext(params);
        String policyJson =
                requiredText(params, "policyJson", "Bucket name and policy JSON are required.");
        try (S3Client client = context.client()) {
            client.putBucketPolicy(PutBucketPolicyRequest.builder()
                .bucket(context.bucketName())
                .policy(policyJson)
                .build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> deleteBucketPolicy(JsonNode params) {
        BucketContext context = bucketContext(params);
        try (S3Client client = context.client()) {
            client.deleteBucketPolicy(DeleteBucketPolicyRequest.builder().bucket(context.bucketName()).build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> putBucketCors(JsonNode params) throws IOException {
        BucketContext context = bucketContext(params);
        String corsJson =
                requiredText(params, "corsJson", "Bucket name and CORS JSON are required.");
        try (S3Client client = context.client()) {
            client.putBucketCors(PutBucketCorsRequest.builder()
                .bucket(context.bucketName())
                .corsConfiguration(CORSConfiguration.builder()
                    .corsRules(parseCorsRules(MAPPER.readTree(corsJson)))
                    .build())
                .build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> deleteBucketCors(JsonNode params) {
        BucketContext context = bucketContext(params);
        try (S3Client client = context.client()) {
            client.deleteBucketCors(DeleteBucketCorsRequest.builder().bucket(context.bucketName()).build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> putBucketEncryption(JsonNode params) throws IOException {
        BucketContext context = bucketContext(params);
        String encryptionJson =
                requiredText(
                        params, "encryptionJson", "Bucket name and encryption JSON are required.");
        try (S3Client client = context.client()) {
            client.putBucketEncryption(PutBucketEncryptionRequest.builder()
                .bucket(context.bucketName())
                .serverSideEncryptionConfiguration(parseEncryptionConfiguration(MAPPER.readTree(encryptionJson)))
                .build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> deleteBucketEncryption(JsonNode params) {
        BucketContext context = bucketContext(params);
        try (S3Client client = context.client()) {
            client.deleteBucketEncryption(DeleteBucketEncryptionRequest.builder().bucket(context.bucketName()).build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> putBucketTagging(JsonNode params) {
        BucketContext context = bucketContext(params);
        JsonNode tagsNode = params.path("tags");
        if (!tagsNode.isObject()) {
            throw new SidecarException("invalid_config", "Bucket name and tags are required.");
        }
        List<Tag> tagSet = new ArrayList<>();
        tagsNode.fields()
                .forEachRemaining(
                        entry ->
                                tagSet.add(
                                        Tag.builder()
                                                .key(entry.getKey())
                                                .value(entry.getValue().asText(""))
                                                .build()));
        try (S3Client client = context.client()) {
            client.putBucketTagging(PutBucketTaggingRequest.builder()
                .bucket(context.bucketName())
                .tagging(Tagging.builder().tagSet(tagSet).build())
                .build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> deleteBucketTagging(JsonNode params) {
        BucketContext context = bucketContext(params);
        try (S3Client client = context.client()) {
            client.deleteBucketTagging(DeleteBucketTaggingRequest.builder().bucket(context.bucketName()).build());
        }
        return getBucketAdminState(params);
    }

    private static Map<String, Object> listObjects(JsonNode params) {
        BucketContext context = bucketContext(params);
        String prefix = params.path("prefix").asText("");
        boolean flat = params.path("flat").asBoolean(false);
        String continuation = params.path("cursor").path("value").asText("");
        try (S3Client client = context.client()) {
            ListObjectsV2Request.Builder request = ListObjectsV2Request.builder()
                .bucket(context.bucketName())
                .prefix(prefix)
                .maxKeys(1000);
            if (!flat) {
                request.delimiter("/");
            }
            if (!continuation.isBlank()) {
                request.continuationToken(continuation);
            }
            var output = client.listObjectsV2(request.build());
            List<Map<String, Object>> items = new ArrayList<>();
            output.commonPrefixes().forEach(commonPrefix -> {
                String folderPrefix = commonPrefix.prefix();
                String folderName = folderPrefix.startsWith(prefix) ? folderPrefix.substring(prefix.length()) : folderPrefix;
                items.add(orderedMap(
                    "key", folderPrefix,
                    "name", folderName.isBlank() ? folderPrefix : folderName,
                    "size", 0,
                    "storageClass", "FOLDER",
                    "modifiedAt", nowIso(),
                    "isFolder", true,
                    "etag", null,
                    "metadataCount", 0
                ));
            });
            output.contents().forEach(object -> {
                String key = object.key();
                if (!flat && Objects.equals(key, prefix)) {
                    return;
                }
                String name = prefix.isBlank() || !key.startsWith(prefix) ? key : key.substring(prefix.length());
                items.add(orderedMap(
                    "key", key,
                    "name", name.isBlank() ? key : name,
                    "size", object.size(),
                    "storageClass", object.storageClassAsString(),
                    "modifiedAt", serializeTime(object.lastModified()),
                    "isFolder", false,
                    "etag", trimQuotesOrNull(object.eTag()),
                    "metadataCount", 0
                ));
            });
            items.sort(
                    (left, right) -> {
                        boolean leftFolder = Boolean.TRUE.equals(left.get("isFolder"));
                        boolean rightFolder = Boolean.TRUE.equals(right.get("isFolder"));
                        if (leftFolder != rightFolder) {
                            return leftFolder ? -1 : 1;
                        }
                        return String.valueOf(left.get("key"))
                                .compareToIgnoreCase(String.valueOf(right.get("key")));
                    });
            return orderedMap(
                "items", items,
                "nextCursor", orderedMap(
                    "value", output.nextContinuationToken(),
                    "hasMore", output.isTruncated()
                )
            );
        }
    }

    private static Map<String, Object> getBucketAdminState(JsonNode params) {
        BucketContext context = bucketContext(params);
        List<Map<String, Object>> apiCalls = new ArrayList<>();
        try (S3Client client = context.client()) {
            var versioning =
                    optionalBucketApi(
                            apiCalls,
                            "GetBucketVersioning",
                            () ->
                                    client.getBucketVersioning(
                                            GetBucketVersioningRequest.builder()
                                                    .bucket(context.bucketName())
                                                    .build()));
            var encryption = optionalBucketApi(apiCalls, "GetBucketEncryption", () ->
                client.getBucketEncryption(GetBucketEncryptionRequest.builder().bucket(context.bucketName()).build())
            );
            var lifecycle = optionalBucketApi(apiCalls, "GetBucketLifecycleConfiguration", () ->
                client.getBucketLifecycleConfiguration(GetBucketLifecycleConfigurationRequest.builder().bucket(context.bucketName()).build())
            );
            var policy = optionalBucketApi(apiCalls, "GetBucketPolicy", () ->
                client.getBucketPolicy(GetBucketPolicyRequest.builder().bucket(context.bucketName()).build())
            );
            var cors = optionalBucketApi(apiCalls, "GetBucketCors", () ->
                client.getBucketCors(GetBucketCorsRequest.builder().bucket(context.bucketName()).build())
            );
            var tagging = optionalBucketApi(apiCalls, "GetBucketTagging", () ->
                client.getBucketTagging(GetBucketTaggingRequest.builder().bucket(context.bucketName()).build())
            );
            var objectLock = optionalBucketApi(apiCalls, "GetObjectLockConfiguration", () ->
                client.getObjectLockConfiguration(GetObjectLockConfigurationRequest.builder().bucket(context.bucketName()).build())
            );

            List<Map<String, Object>> lifecycleRules = new ArrayList<>();
            String lifecycleJson = "{\n  \"Rules\": []\n}";
            if (lifecycle != null) {
                lifecycle.rules().forEach(rule -> lifecycleRules.add(lifecycleRuleSummary(rule)));
                lifecycleJson =
                        writeJson(
                                orderedMap(
                                        "Rules",
                                        lifecycle.rules().stream()
                                                .map(Main::lifecycleRuleRaw)
                                                .toList(),
                                        "TransitionDefaultMinimumObjectSize",
                                        lifecycle.transitionDefaultMinimumObjectSizeAsString()));
            }

            String encryptionSummary = "Not configured";
            String encryptionJson = "{}";
            boolean encryptionEnabled = false;
            if (encryption != null && encryption.serverSideEncryptionConfiguration() != null) {
                encryptionEnabled = !encryption.serverSideEncryptionConfiguration().rules().isEmpty();
                encryptionJson = writeJson(encryptionRaw(encryption.serverSideEncryptionConfiguration()));
                if (encryptionEnabled) {
                    var applyDefault = encryption.serverSideEncryptionConfiguration().rules().getFirst().applyServerSideEncryptionByDefault();
                    encryptionSummary =
                            applyDefault.kmsMasterKeyID() == null
                                            || applyDefault.kmsMasterKeyID().isBlank()
                                    ? applyDefault.sseAlgorithmAsString()
                                    : applyDefault.sseAlgorithmAsString()
                                            + " ("
                                            + applyDefault.kmsMasterKeyID()
                                            + ")";
                }
            }

            Map<String, String> tags = new LinkedHashMap<>();
            if (tagging != null) {
                tagging.tagSet().forEach(tag -> tags.put(tag.key(), tag.value()));
            }

            String policyJson = policy == null || policy.policy() == null || policy.policy().isBlank()
                ? "{}"
                : policy.policy();
            String corsJson =
                    cors == null
                            ? "[]"
                            : writeJson(cors.corsRules().stream().map(Main::corsRuleRaw).toList());

            String objectLockMode = null;
            Integer objectLockRetentionDays = null;
            Integer objectLockRetentionValue = null;
            String objectLockRetentionUnit = null;
            boolean objectLockEnabled = false;
            if (objectLock != null && objectLock.objectLockConfiguration() != null) {
                objectLockEnabled = true;
                ObjectLockConfiguration configuration = objectLock.objectLockConfiguration();
                if (configuration.rule() != null && configuration.rule().defaultRetention() != null) {
                    DefaultRetention retention = configuration.rule().defaultRetention();
                    objectLockMode = retention.modeAsString();
                    if (retention.days() != null) {
                        objectLockRetentionDays = retention.days();
                        objectLockRetentionValue = retention.days();
                        objectLockRetentionUnit = "days";
                    } else if (retention.years() != null) {
                        objectLockRetentionValue = retention.years();
                        objectLockRetentionUnit = "years";
                    }
                }
            }

            return orderedMap(
                    "bucketName", context.bucketName(),
                    "versioningEnabled",
                            versioning != null
                                    && versioning.status() == BucketVersioningStatus.ENABLED,
                    "versioningStatus",
                            versioning == null
                                    ? "unknown"
                                    : blankToDefault(versioning.statusAsString(), "never-enabled"),
                    "objectLockEnabled", objectLockEnabled,
                    "lifecycleEnabled", !lifecycleRules.isEmpty(),
                    "policyAttached",
                            policy != null && policy.policy() != null && !policy.policy().isBlank(),
                    "corsEnabled", cors != null && !cors.corsRules().isEmpty(),
                    "encryptionEnabled", encryptionEnabled,
                    "encryptionSummary", encryptionSummary,
                    "objectLockMode", objectLockMode,
                    "objectLockRetentionDays", objectLockRetentionDays,
                    "objectLockRetentionYears",
                            "years".equals(objectLockRetentionUnit)
                                    ? objectLockRetentionValue
                                    : null,
                    "objectLockRetentionValue", objectLockRetentionValue,
                    "objectLockRetentionUnit", objectLockRetentionUnit,
                    "tags", tags,
                    "lifecycleRules", lifecycleRules,
                    "lifecycleJson", lifecycleJson,
                    "policyJson", policyJson,
                    "corsJson", corsJson,
                    "encryptionJson", encryptionJson,
                    "sections", sectionStatuses(apiCalls),
                    "versioningState",
                            versioning == null
                                    ? "unknown"
                                    : blankToDefault(versioning.statusAsString(), "never-enabled"),
                    "apiCalls", apiCalls);
        }
    }

    private static Map<String, Object> listObjectVersions(JsonNode params) throws IOException {
        BucketContext context = bucketContext(params);
        String key = params.path("key").asText("");
        String filterValue = params.path("options").path("filterValue").asText("");
        String filterMode = params.path("options").path("filterMode").asText("prefix");
        String effectivePrefix =
                key.isEmpty() ? ("prefix".equals(filterMode) ? filterValue : "") : key;
        // Decode the incoming cursor. listObjectVersions paginates on two markers (key + versionId),
        // so the opaque cursor value carries both encoded as JSON. Mirrors listObjects' cursor shape
        // of {value, hasMore}, but the value is a compound token rather than a single string.
        String cursorValue = params.path("cursor").path("value").asText("");
        String keyMarker = null;
        String versionIdMarker = null;
        if (!cursorValue.isBlank()) {
            try {
                JsonNode marker = MAPPER.readTree(cursorValue);
                keyMarker = blankToNull(marker.path("keyMarker").asText(""));
                versionIdMarker = blankToNull(marker.path("versionIdMarker").asText(""));
            } catch (IOException ignored) {
                // Tolerate a legacy/plain cursor value by treating it as a bare key marker.
                keyMarker = cursorValue;
            }
        }
        try (S3Client client = context.client()) {
            ListObjectVersionsRequest.Builder request = ListObjectVersionsRequest.builder()
                .bucket(context.bucketName())
                .prefix(effectivePrefix)
                .maxKeys(1000);
            if (keyMarker != null) {
                request.keyMarker(keyMarker);
            }
            if (versionIdMarker != null) {
                request.versionIdMarker(versionIdMarker);
            }
            var output = client.listObjectVersions(request.build());
            List<Map<String, Object>> items = new ArrayList<>();
            for (ObjectVersion version : output.versions()) {
                if (!key.isEmpty() && !Objects.equals(version.key(), key)) {
                    continue;
                }
                items.add(orderedMap(
                    "key", version.key(),
                    "versionId", version.versionId(),
                    "modifiedAt", serializeTime(version.lastModified()),
                    "latest", version.isLatest(),
                    "deleteMarker", false,
                    "size", version.size(),
                    "storageClass", version.storageClassAsString()
                ));
            }
            for (DeleteMarkerEntry marker : output.deleteMarkers()) {
                if (!key.isEmpty() && !Objects.equals(marker.key(), key)) {
                    continue;
                }
                items.add(orderedMap(
                    "key", marker.key(),
                    "versionId", marker.versionId(),
                    "modifiedAt", serializeTime(marker.lastModified()),
                    "latest", marker.isLatest(),
                    "deleteMarker", true,
                    "size", 0,
                    "storageClass", "DELETE_MARKER"
                ));
            }
            items.sort(
                    (left, right) ->
                            String.valueOf(right.get("modifiedAt"))
                                    .compareTo(String.valueOf(left.get("modifiedAt"))));
            long deleteMarkerCount =
                    items.stream()
                            .filter(item -> Boolean.TRUE.equals(item.get("deleteMarker")))
                            .count();
            String nextCursorValue = null;
            if (output.isTruncated()) {
                nextCursorValue = MAPPER.writeValueAsString(orderedMap(
                    "keyMarker", output.nextKeyMarker(),
                    "versionIdMarker", output.nextVersionIdMarker()
                ));
            }
            return orderedMap(
                "items", items,
                "cursor", orderedMap("value", nextCursorValue, "hasMore", output.isTruncated()),
                "totalCount", items.size(),
                "versionCount", items.size() - (int) deleteMarkerCount,
                "deleteMarkerCount", (int) deleteMarkerCount
            );
        }
    }

    private static Map<String, Object> getObjectDetails(JsonNode params) {
        ObjectEncryption encryption = ObjectEncryption.parse(params, "encryption");
        BucketContext context = bucketContext(params);
        String key =
                requiredText(
                        params,
                        "key",
                        "Bucket name and object key are required for object inspection.");
        List<Map<String, Object>> apiCalls = new ArrayList<>();
        List<Map<String, Object>> debugEvents = new ArrayList<>();
        debugEvents.add(orderedMap(
            "timestamp", nowIso(),
            "level", "DEBUG",
            "message", "Fetching object diagnostics for " + context.bucketName() + "/" + key + "."
        ));
        try (S3Client client = context.client()) {
            var head =
                    recordApi(
                            apiCalls,
                            "HeadObject",
                            () ->
                                    client.headObject(
                                            encryption.read(HeadObjectRequest.builder()
                                                    .bucket(context.bucketName())
                                                    .key(key)
                                                    .versionId(
                                                            params.path("versionId").asText(null)))
                                                    .build()));
            var tagging =
                    optionalBucketApi(
                            apiCalls,
                            "GetObjectTagging",
                            () ->
                                    client.getObjectTagging(
                                            GetObjectTaggingRequest.builder()
                                                    .bucket(context.bucketName())
                                                    .key(key)
                                                    .versionId(
                                                            params.path("versionId").asText(null))
                                                    .build()));

            Map<String, String> metadata = new LinkedHashMap<>(head.metadata());
            Map<String, String> headers = new LinkedHashMap<>();
            putIfNotBlank(headers, "ETag", trimQuotes(head.eTag()));
            headers.put("Content-Length", String.valueOf(head.contentLength()));
            putIfNotBlank(headers, "Content-Type", head.contentType());
            putIfNotBlank(headers, "Last-Modified", serializeTime(head.lastModified()));
            putIfNotBlank(headers, "Storage-Class", head.storageClassAsString());
            putIfNotBlank(headers, "Cache-Control", head.cacheControl());

            Map<String, String> tags = new LinkedHashMap<>();
            if (tagging != null) {
                tagging.tagSet().forEach(tag -> tags.put(tag.key(), tag.value()));
            }

            debugEvents.add(orderedMap(
                "timestamp", nowIso(),
                "level", "INFO",
                "message", "Loaded metadata and " + tags.size() + " tag(s) for " + key + "."
            ));

            Map<String, Object> result = orderedMap(
                    "key", key,
                    "metadata", metadata,
                    "headers", headers,
                    "tags", tags,
                    "debugEvents", debugEvents,
                    "sections", sectionStatuses(apiCalls),
                    "apiCalls", apiCalls,
                    "debugLogExcerpt",
                            List.of(
                                    "Resolved endpoint " + context.profile().endpointUrl + ".",
                                    "Completed HEAD and tagging diagnostics for "
                                            + context.bucketName()
                                            + "/"
                                            + key
                                            + "."),
                    "rawDiagnostics",
                            orderedMap(
                                    "bucketName", context.bucketName(), "engineState", "healthy"));
            var reported = ObjectEncryption.reported(head);
            if (!reported.isEmpty()) result.put("encryption", reported);
            return result;
        }
    }

    private static Map<String, Object> createFolder(JsonNode params) {
        ObjectEncryption encryption = ObjectEncryption.parse(params, "encryption");
        BucketContext context = bucketContext(params);
        String key =
                requiredText(params, "key", "Bucket name and key are required to create a folder.");
        if (!key.endsWith("/")) {
            key += "/";
        }
        try (S3Client client = context.client()) {
            client.putObject(encryption.write(PutObjectRequest.builder()
                    .bucket(context.bucketName())
                    .key(key))
                    .build(),
                software.amazon.awssdk.core.sync.RequestBody.empty());
        }
        return orderedMap("created", true, "key", key);
    }

    private static Map<String, Object> copyObject(JsonNode params) {
        ObjectEncryption encryption = ObjectEncryption.parse(params, "encryption");
        ObjectEncryption sourceEncryption = ObjectEncryption.parse(params, "sourceEncryption");
        Profile profile = parseProfile(params.path("profile"));
        try (S3Client client = buildClient(profile)) {
            return ServerCopy.run(client, params, transferPoolSize(profile), encryption, sourceEncryption);
        }
    }

    private static Map<String, Object> moveObject(JsonNode params) {
        if (params.path("sourceBucketName").equals(params.path("destinationBucketName"))
                && params.path("sourceKey").equals(params.path("destinationKey")))
            throw new SidecarException(
                    "invalid_config",
                    "A move requires different source and destination keys or buckets.");
        Map<String, Object> result = copyObject(params);
        String version = params.path("sourceVersionId").asText(params.path("versionId").asText(null));
        if (version == null
                && !"awsS3".equals(params.path("profile").path("endpointType").asText())) {
            result.put("successCount", 0);
            result.put("failureCount", 1);
            result.put("copyCompleted", true);
            result.put("sourceRetained", true);
            result.put(
                    "failures",
                    List.of(orderedMap("target", params.path("sourceKey").asText(), "code", "source_delete_unsupported", "message",
                            "Copy completed. Source retained because this endpoint has no verified conditional-delete capability.")));
            return result;
        }
        try (S3Client client = buildClient(parseProfile(params.path("profile")))) {
            client.deleteObject(
                    DeleteObjectRequest.builder()
                            .bucket(
                                    requiredText(
                                            params, "sourceBucketName", "Source bucket required."))
                            .key(requiredText(params, "sourceKey", "Source key required."))
                            .versionId(version)
                            .ifMatch((String) result.get("sourceETag"))
                            .build());
        } catch (RuntimeException error) {
            result.put("successCount", 0);
            result.put("failureCount", 1);
            result.put("copiedCount", 1);
            result.put("sourceRetained", true);
            result.put("failures", List.of(orderedMap("target", params.path("sourceKey").asText(), "versionId", version,
                "code", "source_delete_failed", "message", "Copy completed; source deletion was not confirmed: " + error.getMessage())));
        }
        return result;
    }

    private static Map<String, Object> deleteObjects(JsonNode params) {
        BucketContext context = bucketContext(params);
        List<String> keys = stringArray(params.path("keys"));
        if (keys.isEmpty()) {
            throw new SidecarException("invalid_config", "Bucket name and keys are required.");
        }
        int successCount = 0;
        int failureCount = 0;
        List<Map<String, Object>> failures = new ArrayList<>();
        try (S3Client client = context.client()) {
            // S3 DeleteObjects accepts at most 1000 keys per request; chunk larger requests and
            // aggregate results so callers can delete arbitrarily large selections in one call.
            for (int offset = 0; offset < keys.size(); offset += DELETE_BATCH_LIMIT) {
                List<String> batch = keys.subList(offset, Math.min(offset + DELETE_BATCH_LIMIT, keys.size()));
                try {
                    var output = client.deleteObjects(DeleteObjectsRequest.builder()
                        .bucket(context.bucketName())
                        .delete(Delete.builder()
                            .objects(batch.stream().map(key -> ObjectIdentifier.builder().key(key).build()).toList())
                            .quiet(false)
                            .build())
                        .build());
                    successCount += output.deleted().size();
                    failureCount += output.errors().size();
                    output.errors().forEach(error -> failures.add(orderedMap(
                        "target", error.key(),
                        "code", blankToDefault(error.code(), "unknown"),
                        "message", blankToDefault(error.message(), "Unknown delete error.")
                    )));
                } catch (Exception batchError) {
                    // A batch-level failure (e.g. network/auth) must not fail the whole call: record
                    // each key in the failed batch as an individual failure entry instead.
                    SidecarException mapped = mapException(batchError);
                    failureCount += batch.size();
                    for (String key : batch) {
                        failures.add(orderedMap(
                            "target", key,
                            "code", mapped.code,
                            "message", mapped.message
                        ));
                    }
                }
            }
        }
        return orderedMap(
            "successCount", successCount,
            "failureCount", failureCount,
            "failures", failures
        );
    }

    private static Map<String, Object> deleteObjectVersions(JsonNode params) {
        BucketContext context = bucketContext(params);
        JsonNode versionsNode = params.path("versions");
        if (!versionsNode.isArray() || versionsNode.isEmpty()) {
            throw new SidecarException("invalid_config", "Bucket name and versions are required.");
        }
        List<ObjectIdentifier> identifiers = new ArrayList<>();
        versionsNode.forEach(item -> identifiers.add(ObjectIdentifier.builder()
            .key(text(item, "key"))
            .versionId(blankToNull(text(item, "versionId")))
            .build()));
        int successCount = 0;
        int failureCount = 0;
        List<Map<String, Object>> failures = new ArrayList<>();
        try (S3Client client = context.client()) {
            // S3 DeleteObjects accepts at most 1000 versions per request; chunk and aggregate.
            for (int offset = 0; offset < identifiers.size(); offset += DELETE_BATCH_LIMIT) {
                List<ObjectIdentifier> batch =
                    identifiers.subList(offset, Math.min(offset + DELETE_BATCH_LIMIT, identifiers.size()));
                try {
                    var output = client.deleteObjects(DeleteObjectsRequest.builder()
                        .bucket(context.bucketName())
                        .delete(Delete.builder().objects(batch).quiet(false).build())
                        .build());
                    successCount += output.deleted().size();
                    failureCount += output.errors().size();
                    output.errors().forEach(error -> failures.add(orderedMap(
                        "target", error.key(),
                        "versionId", blankToNull(error.versionId()),
                        "code", blankToDefault(error.code(), "unknown"),
                        "message", blankToDefault(error.message(), "Unknown delete error.")
                    )));
                } catch (Exception batchError) {
                    // Convert a batch-level failure into per-version failure entries rather than
                    // failing the entire call.
                    SidecarException mapped = mapException(batchError);
                    failureCount += batch.size();
                    for (ObjectIdentifier identifier : batch) {
                        failures.add(orderedMap(
                            "target", identifier.key(),
                            "versionId", identifier.versionId(),
                            "code", mapped.code,
                            "message", mapped.message
                        ));
                    }
                }
            }
        }
        return orderedMap(
            "successCount", successCount,
            "failureCount", failureCount,
            "failures", failures
        );
    }

    static long uploadPartSizeBytes(JsonNode value) {
        long mib = value.isIntegralNumber() && !value.canConvertToLong()
            ? value.bigIntegerValue().signum() > 0 ? 5120 : 5
            : value.asLong(8);
        return Math.clamp(mib, 5L, 5120L) * 1024L * 1024L;
    }

    static void validateUploadSize(long size, long threshold, long chunk) {
        if (size > 50000L * 1024L * 1024L * 1024L
                || (size >= threshold && (size / chunk + (size % chunk == 0 ? 0 : 1)) > 10000)) {
            throw new SidecarException(
                "invalid_config",
                "Upload exceeds S3 object or 10,000-part limits; select a larger part size.");
        }
    }

    private static Map<String, Object> startUpload(JsonNode params) throws IOException {
        ObjectEncryption encryption = ObjectEncryption.parse(params, "encryption");
        Profile profile = parseProfile(params.path("profile"));
        String bucket = requiredText(params, "bucketName", "Bucket name is required.");
        List<Path> paths = stringArray(params.path("filePaths")).stream().map(Path::of).toList();
        if (paths.isEmpty()) throw new SidecarException("invalid_config", "File paths are required.");
        ClientEncryption cipher = ClientEncryption.parse(params, true, paths.size());
        Map<String, String> names = stringMap(params.path("objectKeyByPath"));
        String prefix = params.path("prefix").asText("");
        long threshold = Math.max(params.path("multipartThresholdMiB").asInt(32), 1) * 1024L * 1024L;
        long chunk = uploadPartSizeBytes(params.path("multipartChunkMiB"));
        Map<Path, UploadSource.Snapshot> sources = new LinkedHashMap<>();
        long total = 0;
        int partCount = 0;
        for (Path path : paths) {
            var snapshot = UploadSource.Snapshot.capture(path);
            long size = cipher == null ? snapshot.size() : cipher.uploadLayout(snapshot.size()).ciphertext();
            validateUploadSize(size, threshold, chunk);
            sources.put(path, snapshot);
            total += size;
            if (size >= threshold) partCount += (int) ((size + chunk - 1) / chunk);
        }
        String job = "upload-" + UUID.randomUUID().toString().substring(0, 8);
        JobControl control = new JobControl();
        TransferProgress progress = new TransferProgress(job, "Upload " + paths.size() + " file(s) to " + bucket,
            "upload", total, paths.size(), chunk, partCount, params.path("progressIntervalMs").asInt(100));
        progress.item = paths.getFirst().getFileName().toString();
        progress.line("Queued " + paths.size() + " file(s) for upload to " + bucket + ".");
        int workers = transferPoolSize(profile);
        ExecutorService executor = Executors.newFixedThreadPool(workers);
        TRANSFER_REGISTRY.put(job, control);
        boolean cancelled = false;
        try (S3Client client = buildClient(profile)) {
            progress.emit("queued");
            for (Path path : paths) {
                checkTransfer(control, progress);
                progress.item = path.getFileName().toString();
                var snapshot = sources.get(path);
                // Validation is repeated immediately before dispatch, not only during preparation.
                try (UploadSource source = new UploadSource(path, snapshot)) {
                    long size = cipher == null ? snapshot.size() : cipher.uploadLayout(snapshot.size()).ciphertext();
                    String name = names.getOrDefault(path.toString(), path.getFileName().toString())
                        .replace('\\', '/').replaceFirst("^/+", "");
                    String key = prefix.isBlank() ? name : prefix + name;
                    progress.line("Uploading " + path.getFileName() + " (" + size + " bytes) to " + key + ".");
                    if (size >= threshold) {
                        String id = client.createMultipartUpload(encryption.write(CreateMultipartUploadRequest.builder()
                            .bucket(bucket).key(key)).build()).uploadId();
                        try (MultipartUploadSession upload = new MultipartUploadSession(client, bucket, key, id, encryption)) {
                            List<CompletedPart> parts = new ArrayList<>();
                            try (BoundedTasks<CompletedPart> tasks = new BoundedTasks<>(executor, workers, parts::add)) {
                                int count = (int) ((size + chunk - 1) / chunk);
                                for (int index = 0; index < count; index++) {
                                    final int number = index + 1;
                                    final long offset = index * chunk;
                                    final long length = Math.min(chunk, size - offset);
                                    tasks.submit(() -> {
                                        checkTransfer(control, progress);
                                        var result = client.uploadPart(encryption.read(UploadPartRequest.builder().bucket(bucket)
                                            .key(key).uploadId(id).partNumber(number)).build(),
                                            sourceBody(source, offset, length, control, progress, cipher));
                                        progress.part(length, "Uploaded part " + number + " for " + path.getFileName() + ".");
                                        return CompletedPart.builder().partNumber(number).eTag(result.eTag()).build();
                                    });
                                }
                                tasks.finish();
                            }
                            checkTransfer(control, progress);
                            source.verify();
                            parts.sort(Comparator.comparingInt(CompletedPart::partNumber));
                            upload.complete(CompletedMultipartUpload.builder().parts(parts).build());
                        }
                    } else {
                        client.putObject(encryption.write(PutObjectRequest.builder().bucket(bucket).key(key)).build(),
                            sourceBody(source, 0, size, control, progress, cipher));
                        source.verify();
                        progress.bytes(size);
                    }
                    // A successful server commit remains reflected in counters even if cancel raced it.
                    progress.finished("Finished uploading " + path.getFileName() + ".");
                }
            }
            if (!control.awaitRunnable()) cancelled = true;
        } catch (Exception error) {
            if (isTransferCancellation(error)) cancelled = true;
            else if (error instanceof InterruptedException) {
                Thread.currentThread().interrupt();
                throw new java.io.InterruptedIOException("Upload interrupted.");
            } else throw unwrapTransferFailure(error instanceof ExecutionException ? error.getCause() : error);
        } finally {
            BoundedTasks.shutdownAndAwait(executor);
            TRANSFER_REGISTRY.remove(job);
        }
        progress.line(cancelled ? "Upload cancelled after " + progress.items + " of " + paths.size() + " file(s)."
            : "Uploaded " + paths.size() + " file(s) into " + bucket + ".");
        return progress.snapshot(cancelled ? "cancelled" : "completed");
    }

    private static RequestBody sourceBody(UploadSource source, long offset, long length,
                                           JobControl control, TransferProgress progress, ClientEncryption cipher) {
        return RequestBody.fromContentProvider(() -> {
            try {
                source.verify();
                return cipher == null ? new FilePartStream(source.channel, offset, length, () -> checkTransfer(control, progress))
                    : cipher.stream(source, offset, length, () -> checkTransfer(control, progress));
            } catch (IOException error) { throw new java.io.UncheckedIOException(error); }
        }, length, "application/octet-stream");
    }

    private static void checkTransfer(JobControl control, TransferProgress progress) {
        if (!control.awaitRunnable()) throw new TransferCancelledException();
        progress.heartbeat();
    }

    /** Shared state snapshots are coalesced; acknowledged bytes never include retry attempts. */
    private static final class TransferProgress {
        final String id, label, direction, strategy;
        final long total, chunk, intervalNanos;
        final int count, partCount;
        private long transferred, lastEmission;
        private int items, parts, partLines;
        volatile String item = "";
        final List<String> lines = new ArrayList<>();
        TransferProgress(String id, String label, String direction, long total, int count,
                         long chunk, int partCount, int intervalMs) {
            this.id = id; this.label = label; this.direction = direction; this.total = total;
            this.count = count; this.chunk = chunk; this.partCount = partCount;
            this.intervalNanos = Math.clamp(intervalMs, 50, 2000) * 1_000_000L;
            this.strategy = transferStrategyLabel(direction, partCount > 0);
        }
        synchronized void line(String line) { lines.add(line); }
        synchronized void bytes(long bytes) { transferred += bytes; }
        synchronized void part(long bytes, String line) {
            transferred += bytes; parts++;
            if (++partLines <= MAX_PART_OUTPUT_LINES) lines.add(line);
            else if (partLines == MAX_PART_OUTPUT_LINES + 1) lines.add("... further part progress lines omitted.");
            heartbeat();
        }
        synchronized void finished(String line) { items++; lines.add(line); emit("running"); }
        synchronized void heartbeat() {
            if (System.nanoTime() - lastEmission >= intervalNanos) emit("running");
        }
        synchronized void emit(String status) { lastEmission = System.nanoTime(); emitTransferEvent(snapshot(status)); }
        synchronized Map<String, Object> snapshot(String status) {
            boolean active = status.equals("queued") || status.equals("running");
            return transferJob(id, label, direction, progressFraction(transferred, total), status,
                transferred, total, strategy, item, count, items, partCount > 0 ? chunk : null,
                partCount > 0 ? parts : null, partCount > 0 ? partCount : null,
                active, false, active, List.copyOf(lines));
        }
    }

    private static int transferPoolSize(Profile profile) {
        return Math.min(8, Math.max(profile.maxPoolConnections(), 1));
    }

    private static final int MAX_PART_OUTPUT_LINES = 64;

    private static void addPartOutputLine(List<String> outputLines, AtomicInteger partOutputLineCount, String line) {
        int count = partOutputLineCount.incrementAndGet();
        if (count <= MAX_PART_OUTPUT_LINES) {
            outputLines.add(line);
        } else if (count == MAX_PART_OUTPUT_LINES + 1) {
            outputLines.add("... further part progress lines omitted.");
        }
    }

    private static RuntimeException unwrapTransferFailure(Throwable cause) throws IOException {
        if (cause instanceof IOException ioCause) {
            throw ioCause;
        }
        if (cause instanceof RuntimeException runtimeCause) {
            return runtimeCause;
        }
        return new RuntimeException(cause);
    }

    private static Map<String, Object> startDownload(JsonNode params) throws IOException {
        ObjectEncryption encryption = ObjectEncryption.parse(params, "encryption");
        List<String> keys = stringArray(params.path("keys"));
        ClientEncryption cipher = ClientEncryption.parse(params, false, keys.size());
        BucketContext context = bucketContext(params);
        String destinationPath = requiredText(params, "destinationPath", "Download directory is required.");
        if (keys.isEmpty()) throw new SidecarException("invalid_config", "Object keys are required.");
        Path destination = Path.of(destinationPath);
        Files.createDirectories(destination);
        long threshold = Math.max(params.path("multipartThresholdMiB").asInt(32), 1) * 1024L * 1024L;
        long chunk = Math.clamp(params.path("multipartChunkMiB").asLong(8), 1, 5120) * 1024L * 1024L;
        String job = "download-" + UUID.randomUUID().toString().substring(0, 8);
        JobControl control = new JobControl();
        int workers = transferPoolSize(context.profile());
        ExecutorService executor = Executors.newFixedThreadPool(workers);
        TRANSFER_REGISTRY.put(job, control);
        try (S3Client client = context.client()) {
            Map<String, Long> sizes = new LinkedHashMap<>();
            Map<String, String> validators = new LinkedHashMap<>();
            long total = 0;
            int partCount = 0;
            String version = params.path("versionId").asText(null);
            try (BoundedTasks<Map.Entry<String, software.amazon.awssdk.services.s3.model.HeadObjectResponse>> reads = new BoundedTasks<>(executor, workers, entry -> {
                sizes.put(entry.getKey(), entry.getValue().contentLength());
                validators.put(entry.getKey(), entry.getValue().eTag());
            })) {
                for (String key : keys) reads.submit(() -> {
                    if (!control.awaitRunnable()) throw new TransferCancelledException();
                    return Map.entry(key, client.headObject(encryption.read(HeadObjectRequest.builder().bucket(context.bucketName()).key(key).versionId(version)).build()));
                });
                reads.finish();
            } catch (Exception error) {
                if (error instanceof InterruptedException) Thread.currentThread().interrupt();
                throw unwrapTransferFailure(error instanceof ExecutionException ? error.getCause() : error);
            }
            for (String key : keys) {
                long size = sizes.get(key); total += size;
                if (cipher != null) partCount += (int) cipher.downloadLayout(size).chunks();
                else if (size >= threshold) partCount += (int) ((size + chunk - 1) / chunk);
            }
            TransferProgress progress = new TransferProgress(job, "Download " + keys.size() + " object(s) from "
                + context.bucketName(), "download", total, keys.size(), cipher == null ? chunk : ClientEncryption.SEALED, partCount,
                params.path("progressIntervalMs").asInt(100));
            progress.item = keys.getFirst();
            progress.line("Queued " + keys.size() + " object(s) for download to " + destinationPath + ".");
            progress.emit("queued");
            DownloadDestination.Allocator allocator = new DownloadDestination.Allocator(destination);
            boolean cancelled = false;
            try {
                for (String key : keys) {
                    checkTransfer(control, progress);
                    progress.item = key;
                    long size = sizes.get(key);
                    try (DownloadDestination staged = new DownloadDestination(destination);
                         FileChannel channel = FileChannel.open(staged.path, StandardOpenOption.WRITE)) {
                        progress.line("Downloading " + key + " (" + size + " bytes) to " + staged.path + ".");
                        if (cipher != null) {
                            var layout = cipher.downloadLayout(size);
                            byte[] nonce = cipherRange(client, context, encryption, key, version, validators.get(key),
                                size, cipher.headerLength, cipher.headerLength + 15L, control, progress);
                            byte[] payloadKey = cipher.key(nonce);
                            try {
                                progress.bytes(layout.prefix());
                                try (BoundedTasks<Void> tasks = new BoundedTasks<>(executor, workers, ignored -> {})) {
                                    for (long index = 0; index < layout.chunks(); index++) {
                                        final long part = index, from = layout.offset(index);
                                        final long to = from + layout.plainLength(index) + ClientEncryption.TAG - 1;
                                        tasks.submit(() -> {
                                            byte[] sealed = cipherRange(client, context, encryption, key, version, validators.get(key),
                                                size, from, to, control, progress);
                                            byte[] plaintext = ClientEncryption.open(payloadKey, part, part == layout.chunks() - 1, sealed);
                                            ByteBuffer bytes = ByteBuffer.wrap(plaintext);
                                            long position = part * ClientEncryption.CHUNK;
                                            while (bytes.hasRemaining()) {
                                                checkTransfer(control, progress);
                                                position += channel.write(bytes, position);
                                            }
                                            progress.part(sealed.length, "Authenticated chunk " + part + " for " + key + ".");
                                            return null;
                                        });
                                    }
                                    tasks.finish();
                                }
                            } finally { java.util.Arrays.fill(payloadKey, (byte) 0); }
                        } else if (size > 0) {
                            boolean ranged = size >= threshold;
                            long rangeSize = ranged ? chunk : size;
                            try (BoundedTasks<Void> tasks = new BoundedTasks<>(executor, workers, ignored -> {})) {
                                for (long start = 0; start < size; start += rangeSize) {
                                    final long from = start, to = Math.min(start + rangeSize - 1, size - 1);
                                    tasks.submit(() -> {
                                        long bytes = RangedDownload.transfer(channel, from, to, size, validators.get(key),
                                            context.profile().maxAttempts(), ranged, () -> {
                                                var response = client.getObject(encryption.read(GetObjectRequest.builder()
                                                    .bucket(context.bucketName()).key(key).versionId(version)
                                                    .ifMatch(validators.get(key)).range(ranged ? "bytes=" + from + "-" + to : null)).build());
                                                return new RangedDownload.Response(response, response.response().contentRange(),
                                                    response.response().eTag(), response.response().contentLength());
                                            }, () -> checkTransfer(control, progress));
                                        if (ranged) progress.part(bytes, "Downloaded byte range " + from + "-" + to + " for " + key + ".");
                                        else progress.bytes(bytes);
                                        return null;
                                    });
                                }
                                tasks.finish();
                            }
                        }
                        checkTransfer(control, progress);
                        long expectedSize = cipher == null ? size : cipher.downloadLayout(size).plaintext();
                        if (channel.size() != expectedSize) throw new IOException("Download size mismatch; partial file discarded.");
                        channel.force(true);
                        // Close the handle before publication, including on Windows.
                        channel.close();
                        String publishKey = key;
                        if (cipher != null) {
                            String normalized = key.replace('\\', '/');
                            publishKey = normalized.substring(normalized.lastIndexOf('/') + 1);
                            if (publishKey.endsWith(".age") && publishKey.length() > 4) {
                                publishKey = publishKey.substring(0, publishKey.length() - 4);
                            }
                        }
                        if (cipher != null && cipher.fileName != null) publishKey = cipher.fileName;
                        Path target = staged.publish(allocator, publishKey, params.path("conflictPolicy").asText("keepBoth"));
                        progress.line("Saved " + key + " to " + target + ".");
                        progress.finished("Finished downloading " + (cipher == null ? key : target.getFileName()) + ".");
                    }
                }
            } catch (Exception error) {
                if (isTransferCancellation(error)) cancelled = true;
                else if (error instanceof InterruptedException) {
                    Thread.currentThread().interrupt();
                    throw new java.io.InterruptedIOException("Download interrupted.");
                } else throw unwrapTransferFailure(error instanceof ExecutionException ? error.getCause() : error);
            }
            progress.line(cancelled ? "Download cancelled after " + progress.items + " of " + keys.size() + " object(s)."
                : "Downloaded " + keys.size() + " object(s) into " + destinationPath + ".");
            return progress.snapshot(cancelled ? "cancelled" : "completed");
        } finally {
            BoundedTasks.shutdownAndAwait(executor);
            TRANSFER_REGISTRY.remove(job);
        }
    }

    private static byte[] cipherRange(S3Client client, BucketContext context, ObjectEncryption encryption,
                                      String key, String version, String etag, long size, long from, long to,
                                      JobControl control, TransferProgress progress) throws IOException {
        return RangedDownload.read(from, to, size, etag, context.profile().maxAttempts(), () -> {
            var response = client.getObject(encryption.read(GetObjectRequest.builder()
                .bucket(context.bucketName()).key(key).versionId(version).ifMatch(etag)
                .range("bytes=" + from + "-" + to)).build());
            return new RangedDownload.Response(response, response.response().contentRange(),
                response.response().eTag(), response.response().contentLength());
        }, () -> checkTransfer(control, progress));
    }

    private static Map<String, Object> transferControl(JsonNode params, String action) {
        String jobId = text(params, "jobId").trim();
        if (jobId.isBlank()) {
            throw new SidecarException("invalid_config", "A transfer job ID is required.");
        }
        JobControl control = TRANSFER_REGISTRY.get(jobId);
        if (control == null) {
            // The transfer has already finished or was never registered; do not fabricate success.
            throw new SidecarException(
                    "invalid_config",
                    "Transfer "
                            + jobId
                            + " is not active; it may have already completed or been cancelled.");
        }
        switch (action) {
            case "paused" -> control.pause();
            case "running" -> control.resume();
            case "cancelled" -> control.cancel();
            default ->
                    throw new SidecarException(
                            "invalid_config", "Unknown transfer action: " + action + ".");
        }
        String status = control.status();
        boolean cancelled = "cancelled".equals(status);
        boolean paused = "paused".equals(status);
        return transferJob(
            jobId,
            "Transfer " + status,
            "transfer",
            0.0,
            cancelled ? "cancelling" : status,
            0,
            0,
            "",
            "",
            0,
            0,
            null,
            null,
            null,
            !paused && !cancelled,
            paused,
            !cancelled,
            List.of("Transfer " + status + ".")
        );
    }

    private static Map<String, Object> generatePresignedUrl(JsonNode params) {
        ObjectEncryption encryption = ObjectEncryption.parse(params, "encryption");
        if (encryption.customer()) throw new SidecarException("unsupported_feature", "Customer-key encryption cannot be shared through a presigned URL.");
        Profile profile = parseProfile(params.path("profile"));
        String bucketName =
                requiredText(
                        params,
                        "bucketName",
                        "Bucket name and object key are required to generate a presigned URL.");
        String key =
                requiredText(
                        params,
                        "key",
                        "Bucket name and object key are required to generate a presigned URL.");
        int expirationSeconds = Math.max(params.path("expirationSeconds").asInt(3600), 1);
        AwsCredentialsProvider credentialsProvider = credentialsProvider(profile);
        S3Configuration serviceConfiguration = S3Configuration.builder().pathStyleAccessEnabled(profile.pathStyle).build();
        var builder = S3Presigner.builder()
            .region(Region.of(profile.region))
            .credentialsProvider(credentialsProvider)
            .endpointOverride(URI.create(profile.endpointUrl))
            .serviceConfiguration(serviceConfiguration);
        try (S3Presigner presigner = builder.build()) {
            var request =
                    GetObjectPresignRequest.builder()
                            .signatureDuration(Duration.ofSeconds(expirationSeconds))
                            .getObjectRequest(
                                    requestBuilder ->
                                            requestBuilder
                                                    .bucket(bucketName)
                                                    .key(key)
                                                    .versionId(
                                                            params.path("versionId").asText(null))
                                                    .requestPayer(
                                                            profile.requesterPays
                                                                    ? "requester"
                                                                    : null)
                                                    .expectedBucketOwner(
                                                            blankToNull(
                                                                    profile.expectedBucketOwner)))
                            .build();
            return orderedMap("url", presigner.presignGetObject(request).url().toString());
        }
    }

    private static Map<String, Object> runPutTestData(JsonNode params) {
        ObjectEncryption encryption = ObjectEncryption.parse(params, "encryption");
        Profile profile = parseProfile(params.path("profile"));
        JsonNode config = params.path("config");
        String bucketName =
                requiredText(config, "bucketName", "Bucket name is required for put-testdata.");
        String rawPrefix = text(config, "prefix").trim();
        String prefix =
                rawPrefix.isBlank() || rawPrefix.endsWith("/") ? rawPrefix : rawPrefix + "/";
        int objectCount = Math.max(config.path("objectCount").asInt(1), 0);
        int objectSizeBytes = Math.max(config.path("objectSizeBytes").asInt(1024), 0);
        int versions = Math.max(config.path("versions").asInt(1), 1);
        int threads = Math.min(Math.max(config.path("threads").asInt(4), 1), 16);
        long started = System.nanoTime();
        AtomicInteger putsCompleted = new AtomicInteger();
        AtomicInteger objectsCompleted = new AtomicInteger();
        AtomicInteger failedObjects = new AtomicInteger();
        List<String> failures = Collections.synchronizedList(new ArrayList<>());
        byte[] payload = new byte[objectSizeBytes];
        for (int index = 0; index < payload.length; index += 1) {
            payload[index] = (byte) ('A' + (index % 26));
        }
        ExecutorService executor = Executors.newFixedThreadPool(threads);
        try (S3Client client = buildClient(profile);
             BoundedTasks<Void> tasks = new BoundedTasks<>(executor, threads, ignored -> {})) {
            for (int index = 0; index < objectCount; index += 1) {
                final String key = prefix + "testdata-" + String.format("%06d", index) + ".bin";
                tasks.submit(() -> {
                    try {
                        for (int version = 0; version < versions; version += 1) {
                            client.putObject(
                                encryption.write(PutObjectRequest.builder().bucket(bucketName).key(key)).build(),
                                RequestBody.fromContentProvider(
                                    () -> new ByteArrayInputStream(payload),
                                    payload.length,
                                    "application/octet-stream"
                                )
                            );
                            putsCompleted.incrementAndGet();
                        }
                        objectsCompleted.incrementAndGet();
                    } catch (Exception error) {
                        failedObjects.incrementAndGet();
                        if (failures.size() < 10) {
                            failures.add("Failed " + key + ": " + mapException(error).message);
                        }
                    }
                    return null;
                });
            }
            tasks.finish();
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            failedObjects.incrementAndGet();
            failures.add("Interrupted while writing test data.");
        } catch (ExecutionException error) {
            failedObjects.incrementAndGet();
            failures.add("Worker failed: " + (error.getCause() instanceof Exception cause
                ? mapException(cause).message
                : String.valueOf(error.getCause())));
        } finally {
            BoundedTasks.shutdownAndAwait(executor);
        }
        double durationSeconds = (System.nanoTime() - started) / 1_000_000_000.0;
        boolean failed = failedObjects.get() > 0;
        List<String> outputLines = new ArrayList<>(List.of(
            "Bucket: " + bucketName,
            "Prefix: " + prefix,
            "Threads: " + threads,
            "Object size: " + objectSizeBytes + " byte(s), versions per object: " + versions + ".",
            "Created " + objectsCompleted.get() + "/" + objectCount + " object(s) with "
                + putsCompleted.get() + " put(s) total.",
            String.format(java.util.Locale.US, "Duration: %.2fs.", durationSeconds)
        ));
        synchronized (failures) {
            outputLines.addAll(failures);
        }
        if (failed && failedObjects.get() > failures.size()) {
            outputLines.add(
                    "... plus "
                            + (failedObjects.get() - failures.size())
                            + " more failed object(s).");
        }
        return orderedMap(
            "label", "put-testdata",
            "running", false,
            "lastStatus", failed
                ? "put-testdata completed with " + failedObjects.get() + " failed object(s)."
                : "Created " + objectsCompleted.get() + " object(s) with " + versions
                    + " version(s) each in " + bucketName + ".",
            "jobId", "tool-" + UUID.randomUUID().toString().substring(0, 8),
            "cancellable", false,
            "outputLines", outputLines,
            "exitCode", failed ? 1 : 0
        );
    }

    private static Map<String, Object> runDeleteAll(JsonNode params) {
        var profileNode = params.path("profile").deepCopy();
        ((com.fasterxml.jackson.databind.node.ObjectNode) profileNode).put("maxAttempts", 1);
        try (S3Client client = buildClient(parseProfile(profileNode))) {
            return DeleteAll.run(client, params);
        }
    }

    private static Map<String, Object> cancelToolExecution(JsonNode params) {
        return DeleteAll.cancel(params);
    }

    private static final Map<String, BenchmarkRuntime.Session> LIVE_BENCHMARKS =
            new ConcurrentHashMap<>();
    private static final Map<String, Map<String, Object>> COMPLETED_BENCHMARKS =
            Collections.synchronizedMap(new LinkedHashMap<>(8, 0.75f, true) {
                @Override
                protected boolean removeEldestEntry(Map.Entry<String, Map<String, Object>> eldest) {
                    return size() > 4;
                }
            });

    private static synchronized Map<String, Object> startBenchmark(JsonNode params) throws IOException {
        if (!params.hasNonNull("profile")) {
            throw new SidecarException(
                    "invalid_config", "Profile configuration is required for benchmark runs.");
        }
        JsonNode config = params.path("config");
        validateBenchmarkConfig(config);
        if (LIVE_BENCHMARKS.size() >= 4)
            throw new SidecarException("invalid_config", "Stop an existing benchmark before starting another (maximum four live runs).");
        String runId = "bench-" + UUID.randomUUID().toString().substring(0, 8);
        Map<String, Object> rawConfig = MAPPER.convertValue(config, new TypeReference<Map<String, Object>>() {});
        Map<String, Object> benchmarkConfig = benchmarkConfigWithRunDir(
            MAPPER.convertValue(SecretHygiene.clean(config), new TypeReference<Map<String, Object>>() {}),
            runId
        );
        Map<String, Object> profileMap = MAPPER.convertValue(
            params.path("profile"),
            new TypeReference<Map<String, Object>>() {}
        );
        parseProfile(params.path("profile"));
        String startedAt = nowIso();
        BenchmarkRuntime.Session session = new BenchmarkRuntime.Session(
            runId,
            params.path("profile").path("id").asText(null),
            profileMap,
            benchmarkConfig,
            benchmarkBasePrefix(rawConfig, runId),
            startedAt
        );
        session.appendLog("Benchmark scheduled.");
        session.appendLog(
            "Benchmark target bucket: "
                + String.valueOf(benchmarkConfig.getOrDefault("bucketName", ""))
                + " via "
                + String.valueOf(profileMap.getOrDefault("endpointUrl", ""))
                + "."
        );
        String generation = UUID.randomUUID().toString();
        session.workerGeneration = generation;
        Map<String, Object> initialPublic = publicBenchmarkState(session.captureSnapshot().toPublicState(false));
        writeBenchmarkState(initialPublic);
        LIVE_BENCHMARKS.put(runId, session);
        synchronized (session.lock) {
            spawnBenchmarkWorker(session, generation);
        }
        return initialPublic;
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> publicBenchmarkState(Map<String, Object> state) {
        Map<String, Object> copy = new LinkedHashMap<>(state.size() + 2);
        for (Map.Entry<String, Object> entry : state.entrySet()) {
            String key = entry.getKey();
            if ("profile".equals(key) || "workerGeneration".equals(key)) continue;
            copy.put(key, entry.getValue());
        }
        return (Map<String, Object>) SecretHygiene.clean(copy);
    }

    private static BenchmarkRuntime.Session liveBenchmark(JsonNode params) throws IOException {
        String id = requiredText(params, "runId", "Benchmark run ID is required.");
        BenchmarkRuntime.Session live = LIVE_BENCHMARKS.get(id);
        if (live != null) return live;
        Map<String, Object> completed = COMPLETED_BENCHMARKS.get(id);
        if (completed != null) return BenchmarkRuntime.Session.fromPersistedState(completed);
        var state = readBenchmarkState(id);
        BenchmarkRuntime.Session restored = BenchmarkRuntime.Session.fromPersistedState(state);
        if ("running".equals(restored.status)) {
            restored.status = "paused";
            restored.appendLog("Engine restarted; resume with the owning endpoint credentials.");
        }
        if (!"paused".equals(restored.status)) return restored;
        if (LIVE_BENCHMARKS.size() >= 4) throw new SidecarException("invalid_config", "Maximum four live benchmark runs.");
        var existing = LIVE_BENCHMARKS.putIfAbsent(id, restored);
        return existing == null ? restored : existing;
    }

    private static void spawnBenchmarkWorker(BenchmarkRuntime.Session session, String generation) {
        Profile ownerProfile = benchmarkProfile(session.profile, session.config);
        Map<String, Object> ownerConfig = new LinkedHashMap<>(session.config);
        boolean chunked = "awsS3".equals(ownerProfile.endpointType)
                || shouldUseChunkedBenchmarkSigning(ownerConfig);
        session.workerActive = true;
        Thread worker =
                new Thread(
                        () -> {
                            try (BenchmarkRuntime resources = new BenchmarkRuntime(ownerConfig);
                                 S3Client client = buildBenchmarkClient(ownerProfile, chunked)) {
                                synchronized (session.lock) {
                                    if (!"running".equals(session.status)
                                            || !generation.equals(session.workerGeneration)) {
                                        return;
                                    }
                                    session.startClock();
                                }
                                if (session.writeOnly) {
                                    runWriteOnlyBenchmark(session, client, resources, generation);
                                } else {
                                    runMixedBenchmark(session, client, resources, generation);
                                }
                                BenchmarkRuntime.Snapshot finalSnap = null;
                                String finalStatus = null;
                                synchronized (session.lock) {
                                    session.stopClock();
                                    resources.flushRecords();
                                    if (session.failed) {
                                        finalStatus = "failed";
                                        session.status = "failed";
                                        session.completedAt = nowIso();
                                        session.appendLog("Benchmark failed: " + mapException(session.failure).message);
                                    } else if (!session.pauseRequested && !session.stopRequested
                                            && "running".equals(session.status)
                                            && generation.equals(session.workerGeneration)) {
                                        finalStatus = "completed";
                                        if (!session.operationCountMode && session.baseElapsedSeconds < session.durationSeconds) {
                                            session.baseElapsedSeconds = session.durationSeconds;
                                        }
                                        session.completedAt = nowIso();
                                        session.appendLog("Benchmark completed after " + session.processedCount + " request(s).");
                                        // Capture snapshot as completed while status transitions after disk flush.
                                        session.status = "completed";
                                    }
                                    if (session.debugMode) {
                                        emitStructuredLog(
                                                "DEBUG",
                                                "BenchmarkTrace",
                                                "Benchmark status="
                                                        + session.status
                                                        + " processed="
                                                        + session.processedCount
                                                        + " elapsedSeconds="
                                                        + String.format(java.util.Locale.US, "%.2f", session.currentElapsedSeconds()),
                                                "benchmark");
                                    }
                                    if (finalStatus != null) {
                                        finalSnap = session.captureSnapshot();
                                        // Hold status visible as running until outputs are written on disk.
                                        session.status = "running";
                                    }
                                }
                                if (finalSnap != null) {
                                    Map<String, Object> persisted = persistBenchmarkSnapshot(finalSnap, true);
                                    synchronized (session.lock) {
                                        session.status = finalStatus;
                                        session.profile = null;
                                        session.workerGeneration = null;
                                        COMPLETED_BENCHMARKS.put(session.id, persisted);
                                        LIVE_BENCHMARKS.remove(session.id, session);
                                    }
                                }
                            } catch (Exception error) {
                                BenchmarkRuntime.Snapshot failedSnap;
                                synchronized (session.lock) {
                                    session.stopClock();
                                    session.status = "failed";
                                    session.completedAt = nowIso();
                                    session.errorCount++;
                                    session.appendLog("Benchmark failed: " + mapException(error).message);
                                    failedSnap = session.captureSnapshot();
                                    session.profile = null;
                                    session.workerGeneration = null;
                                }
                                try {
                                    Map<String, Object> persisted = persistBenchmarkSnapshot(failedSnap, true);
                                    COMPLETED_BENCHMARKS.put(session.id, persisted);
                                } catch (IOException ignored) {}
                                LIVE_BENCHMARKS.remove(session.id, session);
                            } finally {
                                synchronized (session.lock) {
                                    session.workerActive = false;
                                    session.lock.notifyAll();
                                }
                            }
                        },
                        "s3-benchmark-" + session.id);
        worker.setDaemon(true);
        worker.start();
    }

    private static void awaitBenchmarkWorkerDrain(BenchmarkRuntime.Session session) {
        synchronized (session.lock) {
            boolean interrupted = false;
            while (session.workerActive) {
                try {
                    session.lock.wait(25);
                } catch (InterruptedException e) {
                    interrupted = true;
                }
            }
            if (interrupted) Thread.currentThread().interrupt();
        }
    }

    private static Map<String, Object> getBenchmarkStatus(JsonNode params) throws IOException {
        String id = requiredText(params, "runId", "Benchmark run ID is required.");
        BenchmarkRuntime.Session live = LIVE_BENCHMARKS.get(id);
        if (live != null) {
            BenchmarkRuntime.Snapshot snap;
            synchronized (live.lock) {
                snap = live.captureSnapshot();
            }
            return publicBenchmarkState(snap.toPublicState(true));
        }
        Map<String, Object> completed = COMPLETED_BENCHMARKS.get(id);
        if (completed != null) {
            return publicBenchmarkState(completed);
        }
        BenchmarkRuntime.Session restored = liveBenchmark(params);
        BenchmarkRuntime.Snapshot snap;
        synchronized (restored.lock) {
            snap = restored.captureSnapshot();
        }
        return publicBenchmarkState(snap.toPublicState(true));
    }

    private static Map<String, Object> pauseBenchmark(JsonNode params) throws IOException {
        BenchmarkRuntime.Session session = liveBenchmark(params);
        synchronized (session.lock) {
            if (!"running".equals(session.status)) {
                return publicBenchmarkState(session.captureSnapshot().toPublicState(true));
            }
            session.pauseRequested = true;
            session.lock.notifyAll();
        }
        awaitBenchmarkWorkerDrain(session);
        BenchmarkRuntime.Snapshot snap;
        synchronized (session.lock) {
            if ("running".equals(session.status)) {
                session.stopClock();
                session.status = "paused";
                session.workerGeneration = null;
                session.profile = null;
                session.appendLog("Benchmark paused by user.");
            }
            snap = session.captureSnapshot();
        }
        return persistBenchmarkSnapshot(snap, true);
    }

    private static Map<String, Object> resumeBenchmark(JsonNode params) throws IOException {
        BenchmarkRuntime.Session session = liveBenchmark(params);
        String generation = UUID.randomUUID().toString();
        BenchmarkRuntime.Snapshot snap;
        synchronized (session.lock) {
            if (!"paused".equals(session.status)) {
                return publicBenchmarkState(session.captureSnapshot().toPublicState(true));
            }
            parseProfile(params.path("profile"));
            if (session.profileId != null
                    && !session.profileId.equals(params.path("profile").path("id").asText()))
                throw new SidecarException(
                        "invalid_config", "Resume requires the original endpoint profile.");
            session.profile = MAPPER.convertValue(
                    params.path("profile"), new TypeReference<Map<String, Object>>() {});
            session.pauseRequested = false;
            session.stopRequested = false;
            session.failed = false;
            session.failure = null;
            session.dispatchedOps = session.processedCount;
            session.inFlightKeys.clear();
            session.inFlightNewKeys = 0;
            session.status = "running";
            session.lastUpdatedAt = nowIso();
            session.workerGeneration = generation;
            session.appendLog("Benchmark resumed by user.");
            snap = session.captureSnapshot();
            Map<String, Object> resumedPublic = publicBenchmarkState(snap.toPublicState(false));
            writeBenchmarkState(resumedPublic);
            spawnBenchmarkWorker(session, generation);
            return resumedPublic;
        }
    }

    private static Map<String, Object> stopBenchmark(JsonNode params) throws IOException {
        BenchmarkRuntime.Session session = liveBenchmark(params);
        synchronized (session.lock) {
            if ("running".equals(session.status)) {
                session.stopRequested = true;
                session.lock.notifyAll();
            }
        }
        awaitBenchmarkWorkerDrain(session);
        BenchmarkRuntime.Snapshot snap;
        synchronized (session.lock) {
            session.stopClock();
            session.status = "stopped";
            session.workerGeneration = null;
            session.profile = null;
            session.completedAt = nowIso();
            session.appendLog("Benchmark stopped by user.");
            snap = session.captureSnapshot();
        }
        Map<String, Object> persisted = persistBenchmarkSnapshot(snap, true);
        COMPLETED_BENCHMARKS.put(session.id, persisted);
        LIVE_BENCHMARKS.remove(session.id, session);
        return persisted;
    }

    private static Map<String, Object> exportBenchmarkResults(JsonNode params) throws IOException {
        Map<String, Object> state = getBenchmarkStatus(params);
        @SuppressWarnings("unchecked")
        Map<String, Object> config = (Map<String, Object>) state.get("config");
        String format = params.path("format").asText("csv").toLowerCase();
        String path = "json".equals(format)
            ? String.valueOf(config.get("jsonOutputPath"))
            : String.valueOf(config.get("csvOutputPath"));
        return orderedMap(
            "format", format,
            "path", path,
            "summary", state.get("resultSummary")
        );
    }

    static Profile parseProfile(JsonNode payload) {
        if ("azureBlob".equals(payload.path("endpointType").asText("").trim())) {
            throw new SidecarException(
                    "unsupported_feature",
                    "Azure Blob profiles are not supported by the java engine yet. Switch the"
                        + " engine to Go or Python in Settings.");
        }
        // Only S3 profile types may reach the S3 client; a non-S3 secret must
        // never be sent to an S3 endpoint as an access key.
        String endpointType = payload.path("endpointType").asText("").trim();
        if ("googleCloudStorage".equals(endpointType)) {
            throw new SidecarException(
                    "unsupported_feature",
                    "Google Cloud Storage profiles are not supported by the java engine yet. Switch the"
                        + " engine to Go or Python in Settings.");
        }
        if (!List.of("", "s3Compatible", "awsS3").contains(endpointType)) {
            throw new SidecarException("invalid_config", "Unknown endpoint type.");
        }
        String authMode = payload.path("authMode").asText("static");
        if (!List.of("static", "awsProfile", "awsDefault", "assumeRole").contains(authMode))
            throw new SidecarException("invalid_config", "Unknown authentication mode.");
        String endpointUrl = payload.path("endpointUrl").asText("").trim();
        String accessKey = payload.path("accessKey").asText("").trim();
        String secretKey = payload.path("secretKey").asText("").trim();
        String region = payload.path("region").asText("us-east-1").trim();
        if (endpointUrl.isBlank()) {
            throw new SidecarException("invalid_config", "Endpoint URL is required.");
        }
        if ("static".equals(authMode) && (accessKey.isBlank() || secretKey.isBlank())) {
            throw new SidecarException("invalid_config", "Access key and secret key are required.");
        }
        return new Profile(
            payload.path("endpointType").asText("s3Compatible"),
                authMode,
                payload.path("awsProfileName").asText(""),
                payload.path("roleArn").asText(""),
                payload.path("externalId").asText(""),
                payload.path("roleSessionName").asText("object-browser"),
                payload.path("caBundlePath").asText(""),
                payload.path("requesterPays").asBoolean(false),
                payload.path("expectedBucketOwner").asText(""),
                endpointUrl,
                region.isBlank() ? "us-east-1" : region,
                accessKey,
                secretKey,
                payload.path("sessionToken").asText("").trim(),
                payload.path("pathStyle").asBoolean(false),
                !payload.has("verifyTls") || payload.path("verifyTls").asBoolean(true),
                Math.max(payload.path("connectTimeoutSeconds").asInt(5), 1),
                Math.max(payload.path("readTimeoutSeconds").asInt(60), 1),
                Math.max(payload.path("maxAttempts").asInt(5), 1),
                Math.max(payload.path("maxConcurrentRequests").asInt(10), 1),
                payload.path("diagnostics").path("enableApiLogging").asBoolean(false),
                payload.path("diagnostics").path("enableDebugLogging").asBoolean(false));
    }

    private static final Map<Profile, S3Client> CLIENTS = new LinkedHashMap<>();
    private static final Map<Profile, S3Client> BENCHMARK_CLIENTS = new LinkedHashMap<>();

    private static synchronized S3Client buildClient(Profile profile) {
        S3Client existing = CLIENTS.get(profile);
        if (existing != null) return clientLease(existing);
        S3Client built = createClient(profile);
        if (CLIENTS.size() >= 16) return built;
        CLIENTS.put(profile, built);
        return clientLease(built);
    }

    private static synchronized S3Client buildBenchmarkClient(Profile profile, boolean chunkedEncoding) {
        if (chunkedEncoding) {
            return buildClient(profile);
        }
        S3Client existing = BENCHMARK_CLIENTS.get(profile);
        if (existing != null) return clientLease(existing);
        S3Client built = createClient(profile, false);
        if (BENCHMARK_CLIENTS.size() >= 16) return built;
        BENCHMARK_CLIENTS.put(profile, built);
        return clientLease(built);
    }

    static S3Client clientLease(S3Client client) {
        return (S3Client)
                java.lang.reflect.Proxy.newProxyInstance(
                        S3Client.class.getClassLoader(),
                        new Class<?>[] {S3Client.class},
                        (proxy, method, args) -> {
                            if (method.getName().equals("close")) return null;
                            try {
                                return method.invoke(client, args);
                            } catch (java.lang.reflect.InvocationTargetException error) {
                                throw error.getCause();
                            }
                        });
    }

    static TrustManager[] customCa(String path) {
        try (var input = Files.newInputStream(Path.of(path))) {
            var certificates =
                    java.security.cert.CertificateFactory.getInstance("X.509")
                            .generateCertificates(input);
            if (certificates.isEmpty())
                throw new IllegalArgumentException("CA bundle contains no certificates.");
            var store = java.security.KeyStore.getInstance(java.security.KeyStore.getDefaultType());
            store.load(null, null);
            int index = 0;
            for (var certificate : certificates)
                store.setCertificateEntry("ca-" + (index++), certificate);
            var factory =
                    javax.net.ssl.TrustManagerFactory.getInstance(
                            javax.net.ssl.TrustManagerFactory.getDefaultAlgorithm());
            factory.init(store);
            return factory.getTrustManagers();
        } catch (Exception error) {
            throw new SidecarException(
                    "invalid_config", "Cannot load custom CA bundle: " + error.getMessage());
        }
    }

    private static final software.amazon.awssdk.core.interceptor.ExecutionInterceptor STRIP_EXPECT_INTERCEPTOR =
            new software.amazon.awssdk.core.interceptor.ExecutionInterceptor() {
                @Override
                public software.amazon.awssdk.http.SdkHttpRequest modifyHttpRequest(
                        software.amazon.awssdk.core.interceptor.Context.ModifyHttpRequest context,
                        software.amazon.awssdk.core.interceptor.ExecutionAttributes attributes) {
                    if (context.request() instanceof PutObjectRequest
                            && context.httpRequest().firstMatchingHeader("Expect").isPresent()) {
                        return context.httpRequest().toBuilder().removeHeader("Expect").build();
                    }
                    return context.httpRequest();
                }
            };

    private static S3Client createClient(Profile profile) {
        return createClient(profile, true);
    }

    private static S3Client createClient(Profile profile, boolean chunkedEncoding) {
        SecretHygiene.disableWireLogging();
        ApacheHttpClient.Builder httpClient = ApacheHttpClient.builder()
            .connectionTimeout(Duration.ofSeconds(profile.connectTimeoutSeconds))
            .socketTimeout(Duration.ofSeconds(profile.readTimeoutSeconds))
            .maxConnections(profile.maxPoolConnections);
        if (!chunkedEncoding) httpClient.expectContinueEnabled(false).tcpKeepAlive(true);
        if (!profile.caBundlePath.isBlank())
            httpClient.tlsTrustManagersProvider(() -> customCa(profile.caBundlePath));
        if (!profile.verifyTls) {
            httpClient.tlsTrustManagersProvider(() -> TRUST_ALL_MANAGERS);
            emitStructuredLog("WARN", "Security",
                "TLS certificate verification is DISABLED for endpoint " + profile.endpointUrl
                    + "; server certificates are not validated.",
                "engine");
        }
        ClientOverrideConfiguration.Builder overrideBuilder = ClientOverrideConfiguration.builder()
                .addExecutionInterceptor(new BenchmarkRuntime.Metrics())
                .addExecutionInterceptor(new EncryptionErrors())
                .addExecutionInterceptor(new RequestTimeouts(Duration.ofSeconds(profile.readTimeoutSeconds)));
        if (!chunkedEncoding) overrideBuilder.addExecutionInterceptor(STRIP_EXPECT_INTERCEPTOR);
        if (profile.requesterPays) overrideBuilder.putHeader("x-amz-request-payer", "requester");
        if (!profile.expectedBucketOwner.isBlank())
            overrideBuilder.putHeader("x-amz-expected-bucket-owner", profile.expectedBucketOwner);
        ClientOverrideConfiguration overrides =
                overrideBuilder
                        .retryPolicy(
                                RetryPolicy.builder()
                                        .numRetries(Math.max(profile.maxAttempts - 1, 0))
                                        .build())
                        .build();
        return S3Client.builder()
            .endpointOverride(URI.create(profile.endpointUrl))
            .region(Region.of(profile.region))
            .credentialsProvider(credentialsProvider(profile))
            .serviceConfiguration(S3Configuration.builder()
                    .pathStyleAccessEnabled(profile.pathStyle)
                    .chunkedEncodingEnabled(chunkedEncoding)
                    .build())
            .requestChecksumCalculation("awsS3".equals(profile.endpointType) ? software.amazon.awssdk.core.checksums.RequestChecksumCalculation.WHEN_SUPPORTED : software.amazon.awssdk.core.checksums.RequestChecksumCalculation.WHEN_REQUIRED)
            .responseChecksumValidation("awsS3".equals(profile.endpointType) ? software.amazon.awssdk.core.checksums.ResponseChecksumValidation.WHEN_SUPPORTED : software.amazon.awssdk.core.checksums.ResponseChecksumValidation.WHEN_REQUIRED)
            .httpClientBuilder(httpClient)
            .overrideConfiguration(overrides)
            .build();
    }

    static AwsCredentialsProvider credentialsProvider(Profile profile) {
        if ("awsProfile".equals(profile.authMode))
            return software.amazon.awssdk.auth.credentials.ProfileCredentialsProvider.create(
                    blankToDefault(profile.awsProfileName, "default"));
        if ("awsDefault".equals(profile.authMode))
            return software.amazon.awssdk.auth.credentials.DefaultCredentialsProvider.builder()
                    .build();
        if ("assumeRole".equals(profile.authMode)) {
            if (profile.roleArn.isBlank())
                throw new SidecarException("invalid_config", "Role ARN is required.");
                AwsCredentialsProvider source =
                    !profile.accessKey.isBlank() && !profile.secretKey.isBlank()
                            ? StaticCredentialsProvider.create(profile.sessionToken.isBlank()
                                ? AwsBasicCredentials.create(profile.accessKey, profile.secretKey)
                                : AwsSessionCredentials.create(profile.accessKey, profile.secretKey, profile.sessionToken))
                            : profile.awsProfileName.isBlank()
                                ? software.amazon.awssdk.auth.credentials.DefaultCredentialsProvider.builder().build()
                                : software.amazon.awssdk.auth.credentials.ProfileCredentialsProvider.create(profile.awsProfileName);
            var sts =
                    software.amazon.awssdk.services.sts.StsClient.builder()
                            .region(Region.of(profile.region))
                            .credentialsProvider(source)
                            .build();
            return software.amazon.awssdk.services.sts.auth.StsAssumeRoleCredentialsProvider
                    .builder()
                    .stsClient(sts)
                    .refreshRequest(
                            r -> {
                                r.roleArn(profile.roleArn)
                                        .roleSessionName(
                                                blankToDefault(
                                                        profile.roleSessionName, "object-browser"));
                                if (!profile.externalId.isBlank()) r.externalId(profile.externalId);
                            })
                    .build();
        }
        if (!profile.sessionToken.isBlank()) {
            return StaticCredentialsProvider.create(AwsSessionCredentials.create(
                profile.accessKey,
                profile.secretKey,
                profile.sessionToken
            ));
        }
        return StaticCredentialsProvider.create(AwsBasicCredentials.create(profile.accessKey, profile.secretKey));
    }

    private static BucketContext bucketContext(JsonNode params) {
        Profile profile = parseProfile(params.path("profile"));
        String bucketName = requiredText(params, "bucketName", "Bucket name is required.");
        return new BucketContext(profile, bucketName, buildClient(profile));
    }

    private static <T> T recordApi(List<Map<String, Object>> apiCalls, String operation, ThrowingSupplier<T> fn) {
        long started = System.nanoTime();
        try {
            T result = fn.get();
            apiCalls.add(orderedMap(
                "timestamp", nowIso(),
                "operation", operation,
                "status", "200",
                "latencyMs", Duration.ofNanos(System.nanoTime() - started).toMillis()
            ));
            return result;
        } catch (RuntimeException error) {
            apiCalls.add(orderedMap(
                "timestamp", nowIso(),
                "operation", operation,
                "status", "ERROR",
                "latencyMs", Duration.ofNanos(System.nanoTime() - started).toMillis()
            ));
            throw error;
        } catch (Exception error) {
            apiCalls.add(orderedMap(
                "timestamp", nowIso(),
                "operation", operation,
                "status", "ERROR",
                "latencyMs", Duration.ofNanos(System.nanoTime() - started).toMillis()
            ));
            throw new RuntimeException(error);
        }
    }

    private static <T> T optionalBucketApi(
            List<Map<String, Object>> calls, String operation, ThrowingSupplier<T> fn) {
        try {
            T result = recordApi(calls, operation, fn);
            calls.getLast().put("sectionState", "available");
            return result;
        } catch (RuntimeException error) {
            var mapped = mapException(error);
            String code = String.valueOf(mapped.details.getOrDefault("awsCode", "Unknown"));
            String state =
                    List.of(
                                            "AccessDenied",
                                            "InvalidAccessKeyId",
                                            "SignatureDoesNotMatch",
                                            "AllAccessDisabled")
                                    .contains(code)
                            ? "denied"
                            : List.of("NotImplemented", "XNotImplemented", "MethodNotAllowed")
                                            .contains(code)
                                    ? "unsupported"
                                    : MISSING_BUCKET_CONFIGURATION_CODES.contains(code)
                                                    && !"NoSuchBucket".equals(code)
                                            ? "absent"
                                            : "error";
            calls.getLast().put("sectionState", state);
            calls.getLast().put("code", code);
            calls.getLast().put("reason", mapped.message);
            return null;
        }
    }

    private static Map<String, Object> sectionStatuses(List<Map<String, Object>> calls) {
        Map<String, Object> result = new LinkedHashMap<>();
        for (var call : calls)
            result.put(
                    String.valueOf(call.get("operation")),
                    orderedMap(
                            "state",
                            call.getOrDefault(
                                    "sectionState",
                                    "200".equals(call.get("status")) ? "available" : "error"),
                            "code",
                            call.get("code"),
                            "reason",
                            call.get("reason"),
                            "message",
                            call.get("reason")));
        return result;
    }

    private static final List<String> MISSING_BUCKET_CONFIGURATION_CODES = List.of(
        "NoSuchLifecycleConfiguration",
        "NoSuchBucketPolicy",
        "NoSuchCORSConfiguration",
        "NoSuchBucket",
        "NoSuchTagSet",
        "ObjectLockConfigurationNotFoundError",
        "NoSuchObjectLockConfiguration",
        "ServerSideEncryptionConfigurationNotFoundError",
        "MethodNotAllowed",
        "NotImplemented",
        "XNotImplemented"
    );

    private static List<LifecycleRule> parseLifecycleRules(JsonNode rulesNode) {
        return LifecycleJson.parse(rulesNode);
    }

    private static List<CORSRule> parseCorsRules(JsonNode rulesNode) {
        List<CORSRule> rules = new ArrayList<>();
        if (!rulesNode.isArray()) {
            return rules;
        }
        for (JsonNode rule : rulesNode) {
            CORSRule.Builder builder = CORSRule.builder();
            builder.allowedHeaders(stringArray(rule.path("AllowedHeaders")));
            builder.allowedMethods(stringArray(rule.path("AllowedMethods")));
            builder.allowedOrigins(stringArray(rule.path("AllowedOrigins")));
            builder.exposeHeaders(stringArray(rule.path("ExposeHeaders")));
            putIfNotBlank(builder::id, text(rule, "ID"));
            if (rule.has("MaxAgeSeconds")) {
                builder.maxAgeSeconds(rule.path("MaxAgeSeconds").asInt());
            }
            rules.add(builder.build());
        }
        return rules;
    }

    private static ServerSideEncryptionConfiguration parseEncryptionConfiguration(JsonNode node) {
        List<ServerSideEncryptionRule> rules = new ArrayList<>();
        JsonNode rulesNode = node.path("Rules");
        if (rulesNode.isArray()) {
            for (JsonNode ruleNode : rulesNode) {
                ServerSideEncryptionRule.Builder rule = ServerSideEncryptionRule.builder();
                JsonNode applyDefault = ruleNode.path("ApplyServerSideEncryptionByDefault");
                if (!applyDefault.isMissingNode() && !applyDefault.isNull()) {
                    ServerSideEncryptionByDefault.Builder defaults = ServerSideEncryptionByDefault.builder();
                    putIfNotBlank(value ->
                        defaults.sseAlgorithm(value)
                    , text(applyDefault, "SSEAlgorithm"));
                    putIfNotBlank(defaults::kmsMasterKeyID, text(applyDefault, "KMSMasterKeyID"));
                    rule.applyServerSideEncryptionByDefault(defaults.build());
                }
                if (ruleNode.hasNonNull("BucketKeyEnabled")) {
                    rule.bucketKeyEnabled(ruleNode.path("BucketKeyEnabled").asBoolean(false));
                }
                JsonNode blocked = ruleNode.path("BlockedEncryptionTypes");
                if (blocked.isObject()) rule.blockedEncryptionTypes(software.amazon.awssdk.services.s3.model.BlockedEncryptionTypes.builder()
                    .encryptionTypeWithStrings(stringArray(blocked.path("EncryptionType"))).build());
                rules.add(rule.build());
            }
        }
        return ServerSideEncryptionConfiguration.builder().rules(rules).build();
    }

    private static Map<String, Object> lifecycleRuleSummary(LifecycleRule rule) {
        Transition transition = rule.transitions().isEmpty() ? null : rule.transitions().getFirst();
        NoncurrentVersionTransition noncurrent = rule.noncurrentVersionTransitions().isEmpty()
            ? null
            : rule.noncurrentVersionTransitions().getFirst();
        return orderedMap(
                "id",
                blankToDefault(rule.id(), "rule"),
                "enabled",
                rule.status() == ExpirationStatus.ENABLED,
                "prefix",
                rule.filter() != null ? blankToDefault(rule.filter().prefix(), "") : "",
                "expirationDays",
                rule.expiration() != null ? rule.expiration().days() : null,
                "deleteExpiredObjectDeleteMarkers",
                rule.expiration() != null
                        && Boolean.TRUE.equals(rule.expiration().expiredObjectDeleteMarker()),
                "transitionStorageClass",
                transition == null ? null : transition.storageClassAsString(),
                "transitionDays",
                transition == null ? null : transition.days(),
                "nonCurrentExpirationDays",
                rule.noncurrentVersionExpiration() == null
                        ? null
                        : rule.noncurrentVersionExpiration().noncurrentDays(),
                "nonCurrentTransitionStorageClass",
                noncurrent == null ? null : noncurrent.storageClassAsString(),
                "nonCurrentTransitionDays",
                noncurrent == null ? null : noncurrent.noncurrentDays(),
                "abortIncompleteMultipartUploadDays",
                rule.abortIncompleteMultipartUpload() == null
                        ? null
                        : rule.abortIncompleteMultipartUpload().daysAfterInitiation());
    }

    private static Map<String, Object> lifecycleRuleRaw(LifecycleRule rule) {
        return LifecycleJson.raw(rule);
    }

    private static Map<String, Object> corsRuleRaw(CORSRule rule) {
        return orderedMap(
            "AllowedHeaders", rule.allowedHeaders(),
            "AllowedMethods", rule.allowedMethods(),
            "AllowedOrigins", rule.allowedOrigins(),
            "ExposeHeaders", rule.exposeHeaders(),
            "ID", rule.id(),
            "MaxAgeSeconds", rule.maxAgeSeconds()
        );
    }

    private static Map<String, Object> encryptionRaw(ServerSideEncryptionConfiguration configuration) {
        return orderedMap(
                "Rules",
                configuration.rules().stream()
                        .map(
                                rule ->
                                        orderedMap(
                                                "ApplyServerSideEncryptionByDefault",
                                                rule.applyServerSideEncryptionByDefault() == null
                                                        ? null
                                                        : orderedMap(
                                                                "SSEAlgorithm",
                                                                        rule.applyServerSideEncryptionByDefault()
                                                                                .sseAlgorithmAsString(),
                                                                "KMSMasterKeyID",
                                                                        rule.applyServerSideEncryptionByDefault()
                                                                                .kmsMasterKeyID()),
                                                "BucketKeyEnabled",
                                                rule.bucketKeyEnabled(),
                                                "BlockedEncryptionTypes", rule.blockedEncryptionTypes() == null ? null :
                                                    orderedMap("EncryptionType", rule.blockedEncryptionTypes().encryptionTypeAsStrings())))
                        .toList());
    }

    private static Map<String, Object> transferJob(
        String jobId,
        String label,
        String direction,
        double progress,
        String status,
        long bytesTransferred,
        long totalBytes,
        String strategyLabel,
        String currentItemLabel,
        int itemCount,
        int itemsCompleted,
        Long partSizeBytes,
        Integer partsCompleted,
        Integer partsTotal,
        boolean canPause,
        boolean canResume,
        boolean canCancel,
        List<String> outputLines
    ) {
        return orderedMap(
            "id", jobId,
            "label", label,
            "direction", direction,
            "progress", progress,
            "status", status,
            "bytesTransferred", bytesTransferred,
            "totalBytes", totalBytes,
            "strategyLabel", blankToNull(strategyLabel),
            "currentItemLabel", blankToNull(currentItemLabel),
            "itemCount", itemCount,
            "itemsCompleted", itemsCompleted,
            "partSizeBytes", partSizeBytes,
            "partsCompleted", partsCompleted,
            "partsTotal", partsTotal,
            "canPause", canPause,
            "canResume", canResume,
            "canCancel", canCancel,
            "outputLines", outputLines
        );
    }

    private static void emitTransferEvent(Map<String, Object> job) {
        try {
            writeLine(MAPPER.writeValueAsString(SecretHygiene.clean(orderedMap(
                "event", "transferProgress",
                "job", job
            ))));
        } catch (IOException ignored) {
        }
    }

    private static String transferStrategyLabel(String direction, boolean usesMultipart) {
        return (usesMultipart ? "Multipart " : "Single-part ") + direction;
    }

    private static double progressFraction(long bytesTransferred, long totalBytes) {
        if (totalBytes <= 0) {
            return 1.0;
        }
        return (double) bytesTransferred / (double) totalBytes;
    }

    private static Path runtimeDir() throws IOException {
        Path path =
                Path.of(System.getProperty("java.io.tmpdir"), "object-data-browser-java-engine");
        Files.createDirectories(path);
        return path;
    }

    private static Path benchmarkStatePath(String runId) throws IOException {
        return runtimeDir().resolve("benchmark-" + runId + ".json");
    }

    private static Map<String, Object> readBenchmarkState(String runId) throws IOException {
        Path path = benchmarkStatePath(runId);
        if (!Files.exists(path)) {
            throw new SidecarException(
                    "invalid_config", "Benchmark run " + runId + " was not found.");
        }
        Map<String, Object> state =
                MAPPER.readValue(Files.readString(path), new TypeReference<>() {});
        var clean = publicBenchmarkState(state);
        if (!clean.equals(state)) writeBenchmarkState(clean);
        return clean;
    }

    private static void writeBenchmarkState(Map<String, Object> state) throws IOException {
        Map<String, Object> clean = publicBenchmarkState(state);
        Path path = benchmarkStatePath(String.valueOf(clean.get("id")));
        MAPPER.writeValue(path.toFile(), clean);
    }

    private static boolean shouldUseChunkedBenchmarkSigning(Map<String, Object> config) {
        if (Boolean.FALSE.equals(config.get("inMemoryData"))) return true;
        int maxSize = 0;
        for (int size : BenchmarkRuntime.parseSizes(config)) {
            if (size > maxSize) maxSize = size;
        }
        return maxSize > 16 * 1024 * 1024;
    }

    private static String formatSixDigits(int value) {
        if (value < 0 || value >= 1_000_000) return String.format("%06d", value);
        char[] digits = new char[6];
        int rem = value;
        for (int i = 5; i >= 0; i--) {
            digits[i] = (char) ('0' + (rem % 10));
            rem /= 10;
        }
        return new String(digits);
    }

    private static Profile benchmarkProfile(Map<String, Object> profileMap, Map<String, Object> config) {
        Map<String, Object> merged = new LinkedHashMap<>(profileMap);
        merged.put("connectTimeoutSeconds", asInt(config.get("connectTimeoutSeconds")));
        merged.put("readTimeoutSeconds", asInt(config.get("readTimeoutSeconds")));
        merged.put("maxAttempts", asInt(config.get("maxAttempts")));
        merged.put("maxConcurrentRequests", asInt(config.get("maxPoolConnections")));
        return parseProfile(MAPPER.valueToTree(merged));
    }

    /**
     * Redirects output artifacts into a per-run folder named after the run id so
     * repeated Start presses never overwrite an earlier run's results.
     */
    private static Map<String, Object> benchmarkConfigWithRunDir(Map<String, Object> config, String runId) {
        Map<String, Object> updated = new LinkedHashMap<>(config);
        Map<String, String> defaults = Map.of(
            "csvOutputPath", "benchmark-results.csv",
            "jsonOutputPath", "benchmark-results.json",
            "logFilePath", "benchmark.log"
        );
        for (Map.Entry<String, String> entry : defaults.entrySet()) {
            String raw = String.valueOf(updated.getOrDefault(entry.getKey(), "")).trim();
            if (raw.isBlank() || "null".equals(raw)) {
                raw = entry.getValue();
            }
            Path path = Path.of(raw);
            Path parent = path.getParent() == null ? Path.of("") : path.getParent();
            if (parent.getFileName() == null || !runId.equals(parent.getFileName().toString())) {
                updated.put(entry.getKey(), parent.resolve(runId).resolve(path.getFileName()).toString());
            }
        }
        return updated;
    }

    private static String benchmarkBasePrefix(Map<String, Object> config, String runId) {
        String prefix = String.valueOf(config.getOrDefault("prefix", "")).trim();
        if (!prefix.isBlank() && !prefix.endsWith("/")) {
            prefix += "/";
        }
        return prefix + runId + "/";
    }

    private static byte[] benchmarkPayload(String runId, String key, int sizeBytes, boolean randomData) {
        if (sizeBytes <= 0) {
            return new byte[0];
        }
        if (!randomData) {
            return "A".repeat(sizeBytes).getBytes(StandardCharsets.UTF_8);
        }
        byte[] seed = (runId + ":" + key + ":" + sizeBytes).getBytes(StandardCharsets.UTF_8);
        if (seed.length == 0) {
            seed = "s3-benchmark".getBytes(StandardCharsets.UTF_8);
        }
        int patternLength = Math.max(64, Math.min(seed.length * 8, 4096));
        byte[] pattern = new byte[patternLength];
        for (int index = 0; index < patternLength; index += 1) {
            pattern[index] = (byte) ((seed[index % seed.length] + (index * 17)) & 0xFF);
        }
        byte[] payload = new byte[sizeBytes];
        for (int index = 0; index < sizeBytes; index += 1) {
            payload[index] = pattern[index % pattern.length];
        }
        return payload;
    }

    private static List<Map.Entry<String, Integer>> benchmarkRatios(String workloadType) {
        if ("write-heavy".equals(workloadType)) {
            return List.of(Map.entry("PUT", 60), Map.entry("GET", 30), Map.entry("DELETE", 10));
        }
        if ("read-heavy".equals(workloadType)) {
            return List.of(Map.entry("PUT", 25), Map.entry("GET", 65), Map.entry("DELETE", 10));
        }
        if ("delete".equals(workloadType)) {
            return List.of(Map.entry("PUT", 0), Map.entry("GET", 0), Map.entry("DELETE", 100));
        }
        return List.of(Map.entry("PUT", 34), Map.entry("GET", 33), Map.entry("DELETE", 33));
    }

    private static List<Map<String, Object>> mapList(Object value) {
        if (!(value instanceof List<?> list)) {
            return new ArrayList<>();
        }
        List<Map<String, Object>> result = new ArrayList<>();
        for (Object item : list) {
            if (item instanceof Map<?, ?> map) {
                result.add(new LinkedHashMap<>((Map<String, Object>) map));
            }
        }
        return result;
    }

    private static List<Integer> benchmarkSizes(Map<String, Object> config) {
        if (!(config.get("objectSizes") instanceof List<?> sizes)) {
            return List.of(4096);
        }
        List<Integer> result = new ArrayList<>();
        for (Object item : sizes) {
            int size = asInt(item);
            if (size > 0) {
                result.add(size);
            }
        }
        return result.isEmpty() ? List.of(4096) : result;
    }

    private static boolean isMissingBenchmarkKey(Exception error) {
        if (error instanceof S3Exception s3) {
            String code =
                    s3.awsErrorDetails() == null
                            ? ""
                            : blankToDefault(s3.awsErrorDetails().errorCode(), "");
            if (List.of("NoSuchKey", "NotFound", "404").contains(code)) {
                return true;
            }
        }
        return (error.getMessage() == null ? "" : error.getMessage())
                .toLowerCase()
                .contains("does not exist");
    }

    private static int benchmarkOperationCount(Map<String, Object> record) {
        return Math.max(asInt(record.get("operationCount")), 1);
    }

    private static String benchmarkTimelineLabel(double elapsedSeconds) {
        if (elapsedSeconds >= 100) {
            return String.format(java.util.Locale.US, "%.0fs", elapsedSeconds);
        }
        if (elapsedSeconds >= 10) {
            return String.format(java.util.Locale.US, "%.1fs", elapsedSeconds);
        }
        return String.format(java.util.Locale.US, "%.2fs", elapsedSeconds);
    }

    private static String benchmarkDeleteMode(Map<String, Object> config) {
        return "multi-object-post"
                        .equals(String.valueOf(config.getOrDefault("deleteMode", "single")))
                ? "multi-object-post"
                : "single";
    }

    private static int benchmarkDeleteBatchSize(Map<String, Object> config, int activeCount) {
        if (!Objects.equals(benchmarkDeleteMode(config), "multi-object-post")) {
            return 1;
        }
        return Math.max(
                1,
                Math.min(
                        Math.min(Math.max(asInt(config.get("concurrentThreads")), 2), 1000),
                        activeCount));
    }

    private static void runWriteOnlyBenchmark(
            BenchmarkRuntime.Session session,
            S3Client client,
            BenchmarkRuntime resources,
            String generation) throws InterruptedException, IOException {
        int activeWorkers = Math.max(1, Math.min(resources.workers, session.objectLimit));
        java.util.concurrent.CountDownLatch workersDone = new java.util.concurrent.CountDownLatch(activeWorkers);
        for (int w = 0; w < activeWorkers; w++) {
            resources.executor.execute(() -> {
                var counts = new BenchmarkRuntime.Counts();
                BenchmarkRuntime.COUNTS.set(counts);
                try {
                    while (true) {
                        String key;
                        int sizeBytes;
                        boolean isNewKey;
                        synchronized (session.lock) {
                            while (true) {
                                if (session.pauseRequested || session.stopRequested || session.failed
                                        || !"running".equals(session.status)
                                        || !generation.equals(session.workerGeneration)) {
                                    return;
                                }
                                if (session.operationCountMode) {
                                    if (session.dispatchedOps >= session.operationCount) return;
                                } else if (session.currentElapsedSeconds() >= session.durationSeconds) {
                                    return;
                                }
                                sizeBytes = session.sizes.get(session.nextSizeIndex % session.sizes.size());
                                if (session.activeObjects.size() + session.inFlightNewKeys < session.objectLimit) {
                                    int objIdx = session.nextObjectIndex;
                                    key = session.benchmarkPrefix + "obj-"
                                            + formatSixDigits(objIdx) + "-" + sizeBytes + ".bin";
                                    session.nextObjectIndex = objIdx + 1;
                                    session.nextSizeIndex++;
                                    session.dispatchedOps++;
                                    session.inFlightNewKeys++;
                                    session.inFlightKeys.add(key);
                                    isNewKey = true;
                                    break;
                                }
                                int activeSize = session.activeObjects.size();
                                String chosen = null;
                                int chosenOffset = 0;
                                if (activeSize > 0) {
                                    int base = session.nextActiveIndex;
                                    for (int offset = 0; offset < activeSize; offset++) {
                                        String candidate = session.activeObjects.get((base + offset) % activeSize).key;
                                        if (!session.inFlightKeys.contains(candidate)) {
                                            chosen = candidate;
                                            chosenOffset = offset;
                                            break;
                                        }
                                    }
                                }
                                if (chosen != null) {
                                    key = chosen;
                                    session.nextActiveIndex += chosenOffset + 1;
                                    session.nextSizeIndex++;
                                    session.dispatchedOps++;
                                    session.inFlightKeys.add(key);
                                    isNewKey = false;
                                    break;
                                }
                                try {
                                    session.lock.wait(10);
                                } catch (InterruptedException interrupted) {
                                    Thread.currentThread().interrupt();
                                    return;
                                }
                            }
                        }

                        counts.retries = 0;
                        counts.errors = 0;
                        long started = System.nanoTime();
                        try {
                            try (var payload = resources.payload(session.id, key, sizeBytes, session.randomData)) {
                                client.putObject(
                                        PutObjectRequest.builder().bucket(session.bucketName).key(key).build(),
                                        payload.body());
                            }
                            long finished = System.nanoTime();
                            double roundedLatency = round1((finished - started) / 1_000_000.0);
                            long nowMs = System.currentTimeMillis();
                            synchronized (session.lock) {
                                session.inFlightKeys.remove(key);
                                if (isNewKey) session.inFlightNewKeys--;
                                session.upsertActive(key, sizeBytes);
                                double elapsedMs = session.nextMonotonicElapsedMs(finished);
                                int second = Math.max(1, ((int) (elapsedMs / 1000.0)) + 1);
                                var rec = new BenchmarkRuntime.OpRecord(
                                        nowMs, elapsedMs, second, "PUT", key, sizeBytes,
                                        roundedLatency, sizeBytes, "not_used", null,
                                        session.checksumAlgorithm, 1);
                                session.record(rec);
                                session.retryCount += counts.retries;
                                session.errorCount += counts.errors;
                                session.cacheBytes = resources.cacheBytes();
                                resources.writeCsvRecord(session.csvOutputPath, rec);
                                if (!session.reducedLogging) {
                                    session.appendLog("PUT " + key + " completed in " + roundedLatency + " ms.");
                                }
                                session.lock.notifyAll();
                            }
                        } catch (Exception error) {
                            if (counts.errors == 0) counts.errors++;
                            synchronized (session.lock) {
                                session.inFlightKeys.remove(key);
                                if (isNewKey) session.inFlightNewKeys--;
                                session.retryCount += counts.retries;
                                session.errorCount += counts.errors;
                                session.failed = true;
                                if (session.failure == null) session.failure = error;
                                session.lock.notifyAll();
                            }
                            return;
                        }
                    }
                } finally {
                    BenchmarkRuntime.COUNTS.remove();
                    workersDone.countDown();
                }
            });
        }

        while (!workersDone.await(1, TimeUnit.SECONDS)) {
            BenchmarkRuntime.Snapshot periodicSnap;
            synchronized (session.lock) {
                if (session.pauseRequested || session.stopRequested || session.failed
                        || !"running".equals(session.status)
                        || !generation.equals(session.workerGeneration)) {
                    break;
                }
                resources.flushRecords();
                periodicSnap = session.captureSnapshot();
            }
            persistBenchmarkSnapshot(periodicSnap, false);
        }
        workersDone.await();
    }

    private record MixedTask(String operation, String key, int sizeBytes, List<String> deleteKeys) {}

    private static final class MixedOutcome {
        BenchmarkRuntime.OpRecord record;
        String upsertedKey;
        int upsertedSize;
        final Set<String> removedKeys = new LinkedHashSet<>();
        final List<String> logs = new ArrayList<>();
        long retries;
        long errors;
        Exception failure;
    }

    private static void runMixedBenchmark(
            BenchmarkRuntime.Session session,
            S3Client client,
            BenchmarkRuntime resources,
            String generation) throws Exception {
        long lastPersistNanos = System.nanoTime();
        while (true) {
            List<MixedTask> batch = new ArrayList<>();
            synchronized (session.lock) {
                if (session.pauseRequested || session.stopRequested || session.failed
                        || !"running".equals(session.status)
                        || !generation.equals(session.workerGeneration)) {
                    return;
                }
                long remaining;
                if (session.operationCountMode) {
                    remaining = session.operationCount - session.processedCount;
                    if (remaining <= 0) return;
                } else {
                    if (session.currentElapsedSeconds() >= session.durationSeconds) return;
                    remaining = Long.MAX_VALUE;
                }
                int maxBatch = (int) Math.min(Math.min(resources.workers, session.objectLimit), remaining);
                Set<String> reserved = new HashSet<>();
                int plannedNew = 0;
                long plannedOps = 0;
                for (int slot = 0; slot < maxBatch && plannedOps < remaining; slot++) {
                    String op = benchmarkOperation(session.config, (int) (session.processedCount + plannedOps));
                    int activeSize = session.activeObjects.size();
                    if ((Objects.equals(op, "GET") || Objects.equals(op, "DELETE")) && activeSize == 0) {
                        op = "PUT";
                    }
                    int sizeBytes = session.sizes.get(session.nextSizeIndex % session.sizes.size());
                    if ("PUT".equals(op)) {
                        String key;
                        if (activeSize + plannedNew < session.objectLimit) {
                            key = session.benchmarkPrefix + "obj-"
                                    + formatSixDigits(session.nextObjectIndex++) + "-" + sizeBytes + ".bin";
                            plannedNew++;
                        } else {
                            key = pickUnreservedActive(session, reserved);
                            if (key == null) break;
                        }
                        session.nextSizeIndex++;
                        reserved.add(key);
                        batch.add(new MixedTask("PUT", key, sizeBytes, List.of()));
                        plannedOps++;
                    } else if ("GET".equals(op)) {
                        BenchmarkRuntime.ActiveEntry entry = pickUnreservedActiveEntry(session, reserved);
                        if (entry == null) break;
                        session.nextSizeIndex++;
                        reserved.add(entry.key);
                        batch.add(new MixedTask("GET", entry.key, entry.sizeBytes, List.of()));
                        plannedOps++;
                    } else {
                        int budget = remaining == Long.MAX_VALUE
                                ? activeSize
                                : (int) Math.min(activeSize, remaining - plannedOps);
                        int deleteCount = Math.min(benchmarkDeleteBatchSize(session.config, activeSize), budget);
                        List<String> keys = new ArrayList<>(deleteCount);
                        int firstSize = 0;
                        for (int i = 0; i < deleteCount; i++) {
                            BenchmarkRuntime.ActiveEntry entry = pickUnreservedActiveEntry(session, reserved);
                            if (entry == null) break;
                            if (keys.isEmpty()) firstSize = entry.sizeBytes;
                            reserved.add(entry.key);
                            keys.add(entry.key);
                        }
                        if (keys.isEmpty()) break;
                        session.nextSizeIndex++;
                        batch.add(new MixedTask("DELETE", keys.getFirst(), firstSize, keys));
                        plannedOps += keys.size();
                    }
                }
                if (batch.isEmpty()) return;
            }

            List<Future<MixedOutcome>> futures = new ArrayList<>(batch.size());
            for (MixedTask task : batch) {
                futures.add(resources.executor.submit(() -> executeMixedTask(session, client, resources, task)));
            }
            List<MixedOutcome> outcomes = new ArrayList<>(futures.size());
            for (Future<MixedOutcome> f : futures) {
                outcomes.add(f.get());
            }
            outcomes.sort(Comparator.comparingDouble(o -> o.record == null ? Double.MAX_VALUE : o.record.elapsedMs()));

            BenchmarkRuntime.Snapshot periodicSnap = null;
            synchronized (session.lock) {
                for (MixedOutcome o : outcomes) {
                    session.retryCount += o.retries;
                    session.errorCount += o.errors;
                    for (String line : o.logs) session.appendLog(line);
                    if (!o.removedKeys.isEmpty()) session.removeActiveKeys(o.removedKeys);
                    if (o.upsertedKey != null) session.upsertActive(o.upsertedKey, o.upsertedSize);
                    if (o.record != null) {
                        session.record(o.record);
                        resources.writeCsvRecord(session.csvOutputPath, o.record);
                    }
                    if (o.failure != null && !session.failed) {
                        session.failed = true;
                        session.failure = o.failure;
                    }
                }
                session.cacheBytes = resources.cacheBytes();
                session.dispatchedOps = session.processedCount;
                if (session.failed) return;
                long nowNanos = System.nanoTime();
                if (nowNanos - lastPersistNanos >= 1_000_000_000L) {
                    resources.flushRecords();
                    periodicSnap = session.captureSnapshot();
                    lastPersistNanos = nowNanos;
                }
            }
            if (periodicSnap != null) {
                persistBenchmarkSnapshot(periodicSnap, false);
            }
        }
    }

    private static String pickUnreservedActive(BenchmarkRuntime.Session session, Set<String> reserved) {
        BenchmarkRuntime.ActiveEntry entry = pickUnreservedActiveEntry(session, reserved);
        return entry == null ? null : entry.key;
    }

    private static BenchmarkRuntime.ActiveEntry pickUnreservedActiveEntry(
            BenchmarkRuntime.Session session, Set<String> reserved) {
        int activeSize = session.activeObjects.size();
        if (activeSize == 0) return null;
        int base = session.nextActiveIndex;
        for (int offset = 0; offset < activeSize; offset++) {
            BenchmarkRuntime.ActiveEntry candidate = session.activeObjects.get((base + offset) % activeSize);
            if (!reserved.contains(candidate.key)) {
                session.nextActiveIndex = base + offset + 1;
                return candidate;
            }
        }
        return null;
    }

    private static MixedOutcome executeMixedTask(
            BenchmarkRuntime.Session session,
            S3Client client,
            BenchmarkRuntime resources,
            MixedTask task) {
        MixedOutcome out = new MixedOutcome();
        var counts = new BenchmarkRuntime.Counts();
        BenchmarkRuntime.COUNTS.set(counts);
        try {
            long started = System.nanoTime();
            String operation = task.operation;
            String key = task.key;
            int sizeBytes = task.sizeBytes;
            int bytesTransferred = 0;
            String checksumState = "not_used";
            String actualChecksum = null;
            int opCount = 1;

            if ("PUT".equals(operation)) {
                try (var payload = resources.payload(session.id, key, sizeBytes, session.randomData)) {
                    client.putObject(
                            PutObjectRequest.builder().bucket(session.bucketName).key(key).build(),
                            payload.body());
                }
                out.upsertedKey = key;
                out.upsertedSize = sizeBytes;
                bytesTransferred = sizeBytes;
            } else if ("GET".equals(operation)) {
                try (ResponseInputStream<?> stream = client.getObject(
                        GetObjectRequest.builder().bucket(session.bucketName).key(key).build())) {
                    var consumed = BenchmarkRuntime.consume(
                            stream, session.id, key, sizeBytes, session.randomData,
                            session.validateChecksum, session.checksumAlgorithm);
                    bytesTransferred = Math.toIntExact(consumed.bytes());
                    actualChecksum = consumed.checksum();
                    checksumState = session.validateChecksum
                            ? (consumed.valid() ? "validated_success" : "validated_failure")
                            : "not_used";
                } catch (Exception error) {
                    if (isMissingBenchmarkKey(error)) {
                        out.removedKeys.add(key);
                        out.logs.add("Skipped missing benchmark object " + key + "; rotating to the next object.");
                        return out;
                    }
                    throw error;
                }
            } else {
                if ("multi-object-post".equals(benchmarkDeleteMode(session.config)) && task.deleteKeys.size() > 1) {
                    var output = client.deleteObjects(DeleteObjectsRequest.builder()
                            .bucket(session.bucketName)
                            .delete(Delete.builder()
                                    .objects(task.deleteKeys.stream()
                                            .map(item -> ObjectIdentifier.builder().key(item).build()).toList())
                                    .quiet(false)
                                    .build())
                            .build());
                    LinkedHashSet<String> deletedKeys = new LinkedHashSet<>();
                    output.deleted().forEach(item -> {
                        String target = blankToDefault(item.key(), "");
                        if (!target.isEmpty()) deletedKeys.add(target);
                    });
                    LinkedHashSet<String> missingKeys = new LinkedHashSet<>();
                    List<String> fatalErrors = new ArrayList<>();
                    output.errors().forEach(item -> {
                        String target = blankToDefault(item.key(), "");
                        String code = blankToDefault(item.code(), "").toLowerCase();
                        String message = blankToDefault(item.message(), "");
                        if (List.of("nosuchkey", "notfound", "404").contains(code)
                                || message.toLowerCase().contains("does not exist")) {
                            if (!target.isEmpty()) missingKeys.add(target);
                            return;
                        }
                        fatalErrors.add((target.isEmpty() ? "(unknown)" : target) + ": "
                                + (message.isEmpty() ? blankToDefault(item.code(), "delete error") : message));
                    });
                    if (!fatalErrors.isEmpty()) {
                        throw new SidecarException("delete_failed", String.join("; ", fatalErrors));
                    }
                    if (!missingKeys.isEmpty()) {
                        out.logs.add("Skipped " + missingKeys.size() + " missing benchmark object(s) during multi-delete POST.");
                    }
                    out.removedKeys.addAll(deletedKeys);
                    out.removedKeys.addAll(missingKeys);
                    opCount = deletedKeys.size();
                    if (opCount == 0) return out;
                    key = task.deleteKeys.stream().filter(deletedKeys::contains).findFirst()
                            .orElseGet(() -> deletedKeys.iterator().next());
                    if (opCount > 1) key = key + " (+" + (opCount - 1) + " more)";
                    sizeBytes = 0;
                } else {
                    try {
                        client.deleteObject(DeleteObjectRequest.builder()
                                .bucket(session.bucketName).key(key).build());
                        out.removedKeys.add(key);
                    } catch (Exception error) {
                        if (isMissingBenchmarkKey(error)) {
                            out.removedKeys.add(key);
                            out.logs.add("Skipped missing benchmark object " + key + "; rotating to the next object.");
                            return out;
                        }
                        throw error;
                    }
                }
            }

            long finished = System.nanoTime();
            double roundedLatency = round1((finished - started) / 1_000_000.0);
            double elapsedMs;
            synchronized (session.lock) {
                elapsedMs = session.nextMonotonicElapsedMs(finished);
            }
            int second = Math.max(1, ((int) (elapsedMs / 1000.0)) + 1);
            out.record = new BenchmarkRuntime.OpRecord(
                    System.currentTimeMillis(), elapsedMs, second, operation, key, sizeBytes,
                    roundedLatency, bytesTransferred, checksumState, actualChecksum,
                    session.checksumAlgorithm, opCount);
            if (!session.reducedLogging) {
                if ("DELETE".equals(operation) && opCount > 1) {
                    out.logs.add("DELETE POST removed " + opCount + " object(s) in " + roundedLatency + " ms.");
                } else {
                    out.logs.add(operation + " " + key + " completed in " + roundedLatency + " ms.");
                }
            }
        } catch (Exception error) {
            if (counts.errors == 0) counts.errors++;
            out.failure = error;
        } finally {
            out.retries = counts.retries;
            out.errors = counts.errors;
            BenchmarkRuntime.COUNTS.remove();
        }
        return out;
    }

    private static String benchmarkOperation(Map<String, Object> config, int index) {
        String workload = String.valueOf(config.getOrDefault("workloadType", "mixed"));
        List<Map.Entry<String, Integer>> ratios;
        if ("custom".equals(workload))
            ratios =
                    List.of(
                            Map.entry("PUT", Math.max(0, asInt(config.get("writePercent")))),
                            Map.entry("GET", Math.max(0, asInt(config.get("readPercent")))),
                            Map.entry("DELETE", Math.max(0, asInt(config.get("deletePercent")))));
        else if ("write-only".equals(workload)) return "PUT";
        else if ("read-only".equals(workload)) return "GET";
        else ratios = benchmarkRatios(workload);
        int total = ratios.stream().mapToInt(Map.Entry::getValue).sum(),
                slot = index % Math.max(total, 1),
                cumulative = 0;
        for (var ratio : ratios) {
            cumulative += ratio.getValue();
            if (slot < cumulative) return ratio.getKey();
        }
        return "PUT";
    }

    private static long asLong(Object value) { return value instanceof Number n ? n.longValue() : 0; }

    private static void validateBenchmarkConfig(JsonNode config) {
        if (!List.of("sha256", "sha1", "md5", "crc32", "crc32c").contains(config.path("checksumAlgorithm").asText("sha256")))
            throw new SidecarException("invalid_config", "Benchmark checksum algorithm must be sha256, sha1, md5, crc32 or crc32c.");
        if (config.path("objectCount").asInt(100) < 1 || config.path("objectCount").asInt(100) > 100_000
                || config.path("concurrentThreads").asInt(1) < 1 || config.path("concurrentThreads").asInt(1) > 64
                || config.path("dataCacheMb").asInt(64) < 0 || config.path("dataCacheMb").asInt(64) > 1024)
            throw new SidecarException("invalid_config", "Benchmark requires 1–100000 objects, 1–64 workers and 0–1024 MiB cache.");
        for (JsonNode size : config.path("objectSizes"))
            if (!size.canConvertToInt() || size.asInt() < 1 || size.asInt() > 512 * 1024 * 1024)
                throw new SidecarException("invalid_config", "Benchmark object sizes must be 1 byte–512 MiB.");
    }

    private static void persistBenchmarkOutputs(Map<String, Object> state) throws IOException {
        @SuppressWarnings("unchecked")
        Map<String, Object> config = (Map<String, Object>) state.get("config");
        Path csvPath = Path.of(String.valueOf(config.get("csvOutputPath")));
        Path jsonPath = Path.of(String.valueOf(config.get("jsonOutputPath")));
        Path logPath = Path.of(String.valueOf(config.get("logFilePath")));
        if (csvPath.getParent() != null) Files.createDirectories(csvPath.getParent());
        if (jsonPath.getParent() != null) Files.createDirectories(jsonPath.getParent());
        if (logPath.getParent() != null) Files.createDirectories(logPath.getParent());
        if (!Files.exists(csvPath)) {
            List<Map<String, Object>> history = mapList(state.get("history"));
            StringBuilder csv = new StringBuilder(Math.max(128, history.size() * 96));
            csv.append("second,operation,operationCount,latencyMs,sizeBytes,bytesTransferred,success,checksumState,key\n");
            for (Map<String, Object> record : history) {
                csv.append(asInt(record.get("second"))).append(',')
                        .append(record.getOrDefault("operation", "")).append(',')
                        .append(benchmarkOperationCount(record)).append(',')
                        .append(round1(asDouble(record.get("latencyMs")))).append(',')
                        .append(asInt(record.get("sizeBytes"))).append(',')
                        .append(asInt(record.get("bytesTransferred"))).append(",true,")
                        .append(record.getOrDefault("checksumState", "not_used")).append(',')
                        .append(record.getOrDefault("key", "")).append('\n');
            }
            Files.writeString(csvPath, SecretHygiene.text(csv.toString()));
        }
        Files.writeString(jsonPath, writeJson(state.get("resultSummary")));
        Files.writeString(logPath, SecretHygiene.text(String.join("\n", stringList(state.get("liveLog")))));
    }

    private static Map<String, Object> persistBenchmarkSnapshot(BenchmarkRuntime.Snapshot snap, boolean includeSummary)
            throws IOException {
        Map<String, Object> publicState = publicBenchmarkState(snap.toPublicState(includeSummary));
        Path csvPath = Path.of(String.valueOf(snap.config.get("csvOutputPath")));
        Path jsonPath = Path.of(String.valueOf(snap.config.get("jsonOutputPath")));
        Path logPath = Path.of(String.valueOf(snap.config.get("logFilePath")));
        if (csvPath.getParent() != null) Files.createDirectories(csvPath.getParent());
        if (jsonPath.getParent() != null) Files.createDirectories(jsonPath.getParent());
        if (logPath.getParent() != null) Files.createDirectories(logPath.getParent());
        if (!Files.exists(csvPath)) {
            StringBuilder csv = new StringBuilder(Math.max(128, snap.history.size() * 96));
            csv.append("second,operation,operationCount,latencyMs,sizeBytes,bytesTransferred,success,checksumState,key\n");
            for (BenchmarkRuntime.OpRecord rec : snap.history) {
                csv.append(rec.second()).append(',')
                        .append(rec.operation()).append(',')
                        .append(rec.operationCount()).append(',')
                        .append(rec.latencyMs()).append(',')
                        .append(rec.sizeBytes()).append(',')
                        .append(rec.bytesTransferred()).append(",true,")
                        .append(rec.checksumState()).append(',')
                        .append(rec.key()).append('\n');
            }
            Files.writeString(csvPath, SecretHygiene.text(csv.toString()));
        }
        Object summary = includeSummary ? publicState.get("resultSummary") : SecretHygiene.clean(snap.buildSummary());
        MAPPER.writerWithDefaultPrettyPrinter().writeValue(jsonPath.toFile(), summary);
        Files.writeString(logPath, SecretHygiene.text(String.join("\n", snap.liveLog)));
        MAPPER.writeValue(benchmarkStatePath(snap.id).toFile(), publicState);
        return publicState;
    }

    private static double round1(double value) {
        return Math.round(value * 10.0) / 10.0;
    }

    private static SidecarException mapException(Exception error) {
        if (error instanceof SidecarException sidecar) {
            return sidecar;
        }
        if (error instanceof com.fasterxml.jackson.core.JsonProcessingException) {
            // Parser diagnostics may quote a malformed customerKey token before a scope exists.
            return new SidecarException("unknown", "Invalid JSON request or configuration.");
        }
        Throwable cause = error instanceof RuntimeException runtime && runtime.getCause() != null
            ? runtime.getCause()
            : error;
        String encryptionHint = null;
        for (Throwable nested = error; nested != null; nested = nested.getCause()) {
            for (Throwable suppressed : nested.getSuppressed()) {
                if (suppressed instanceof EncryptionErrors.Hint hint) {
                    encryptionHint = hint.hint;
                    cause = nested;
                    break;
                }
            }
            if (encryptionHint != null) break;
        }
        if (cause instanceof S3Exception s3) {
            // Bodiless responses such as a denied HEAD carry no error code.
            String code = s3.awsErrorDetails() == null || s3.awsErrorDetails().errorCode() == null
                    ? "Unknown" : s3.awsErrorDetails().errorCode();
            String message = s3.awsErrorDetails() == null ? s3.getMessage() : s3.awsErrorDetails().errorMessage();
            Map<String, Object> details = orderedMap("awsCode", code);
            // Only HEAD answers 400 without a body, so a code-less 400 is treated as a read.
            boolean bodilessBadRequest = s3.statusCode() == 400
                    && (s3.awsErrorDetails() == null || s3.awsErrorDetails().errorCode() == null);
            if (encryptionHint == null) encryptionHint = EncryptionErrors.hint(s3, bodilessBadRequest, false);
            if (encryptionHint != null) details.put("encryptionHint", encryptionHint);
            if (List.of("AccessDenied", "InvalidAccessKeyId", "SignatureDoesNotMatch")
                    .contains(code)) {
                return new SidecarException("auth_failed", message, details);
            }
            if ("RequestTimeout".equals(code)) {
                return new SidecarException("timeout", message, details);
            }
            if ("SlowDown".equals(code)) {
                return new SidecarException("throttled", message, details);
            }
            return new SidecarException("unknown", message, details);
        }
        if (cause instanceof SdkClientException client) {
            String message = client.getMessage() == null ? client.toString() : client.getMessage();
            String lowered = message.toLowerCase();
            if (lowered.contains("timed out") || lowered.contains("timeout")) {
                return new SidecarException("timeout", message);
            }
            if (lowered.contains("certificate")
                    || lowered.contains("ssl")
                    || lowered.contains("tls")) {
                return new SidecarException("tls_error", message);
            }
            return new SidecarException("engine_unavailable", message);
        }
        return new SidecarException(
                "unknown", error.getMessage() == null ? error.toString() : error.getMessage());
    }

    private static Map<String, Object> clientEncryptionCapability() {
        var item = capability("object.clientEncryption", "Client-side encryption", "supported", null);
        item.put("formats", List.of("age-v1"));
        return item;
    }

    private static Map<String, Object> capability(String key, String label, String state, String reason) {
        return orderedMap(
            "key", key,
            "label", label,
            "state", state,
            "reason", reason
        );
    }

    private static Map<String, Object> orderedMap(Object... values) {
        Map<String, Object> result = new LinkedHashMap<>();
        for (int index = 0; index < values.length; index += 2) {
            result.put(String.valueOf(values[index]), values[index + 1]);
        }
        return result;
    }

    private static String text(JsonNode node, String field) {
        if (node == null || node.isMissingNode() || node.isNull()) {
            return "";
        }
        JsonNode child = node.path(field);
        return child.isMissingNode() || child.isNull() ? "" : child.asText("");
    }

    private static String textEither(JsonNode node, String first, String second) {
        String value = text(node, first);
        return value.isBlank() ? text(node, second) : value;
    }

    private static String requiredText(JsonNode node, String field, String message) {
        String value = text(node, field);
        if (!List.of("key", "sourceKey", "destinationKey").contains(field)) value = value.trim();
        if (value.isEmpty()) {
            throw new SidecarException("invalid_config", message);
        }
        return value;
    }

    private static void putIfNotBlank(Map<String, String> target, String key, String value) {
        if (value != null && !value.isBlank()) {
            target.put(key, value);
        }
    }

    private static void putIfNotBlank(ThrowingConsumer<String> consumer, String value) {
        if (value != null && !value.isBlank()) {
            try {
                consumer.accept(value);
            } catch (Exception error) {
                throw new RuntimeException(error);
            }
        }
    }

    private static List<String> stringArray(JsonNode node) {
        List<String> values = new ArrayList<>();
        if (node == null || !node.isArray()) {
            return values;
        }
        node.forEach(
                item -> {
                    String value = item.asText("");
                    if (!value.isEmpty()) {
                        values.add(value);
                    }
                });
        return values;
    }

    private static Map<String, String> stringMap(JsonNode node) {
        Map<String, String> values = new LinkedHashMap<>();
        if (node == null || !node.isObject()) {
            return values;
        }
        node.fields().forEachRemaining(entry -> {
            String value = entry.getValue().asText("").trim();
            if (!value.isBlank()) {
                values.put(entry.getKey(), value);
            }
        });
        return values;
    }

    private static List<String> stringList(Object value) {
        if (value instanceof List<?> list) {
            return list.stream().map(String::valueOf).toList();
        }
        return List.of();
    }

    private static int asInt(Object value) {
        if (value instanceof Number number) {
            return number.intValue();
        }
        try {
            return Integer.parseInt(String.valueOf(value));
        } catch (Exception ignored) {
            return 0;
        }
    }

    private static double asDouble(Object value) {
        if (value instanceof Number number) {
            return number.doubleValue();
        }
        try {
            return Double.parseDouble(String.valueOf(value));
        } catch (Exception ignored) {
            return 0;
        }
    }

    private static String serializeTime(Instant value) {
        return value == null ? ISO.format(Instant.EPOCH) : ISO.format(value);
    }

    private static String nowIso() {
        return ISO.format(Instant.now());
    }

    private static String writeJson(Object value) {
        try {
            return MAPPER.writerWithDefaultPrettyPrinter().writeValueAsString(SecretHygiene.clean(value));
        } catch (Exception error) {
            return "{}";
        }
    }

    private static String trimQuotes(String value) {
        return value == null ? "" : value.replace("\"", "").trim();
    }

    private static String trimQuotesOrNull(String value) {
        String trimmed = trimQuotes(value);
        return trimmed.isBlank() ? null : trimmed;
    }

    private static String blankToDefault(String value, String fallback) {
        return value == null || value.isBlank() ? fallback : value;
    }

    private static String blankToNull(String value) {
        return value == null || value.isBlank() ? null : value;
    }

    private static String urlEncode(String value) {
        return java.net.URLEncoder.encode(value, StandardCharsets.UTF_8).replace("+", "%20");
    }

    @FunctionalInterface
    private interface ThrowingSupplier<T> {
        T get() throws Exception;
    }

    @FunctionalInterface
    private interface ThrowingConsumer<T> {
        void accept(T value) throws Exception;
    }

    record Profile(
            String endpointType,
            String authMode,
            String awsProfileName,
            String roleArn,
            String externalId,
            String roleSessionName,
            String caBundlePath,
            boolean requesterPays,
            String expectedBucketOwner,
            String endpointUrl,
            String region,
            String accessKey,
            String secretKey,
            String sessionToken,
            boolean pathStyle,
            boolean verifyTls,
            int connectTimeoutSeconds,
            int readTimeoutSeconds,
            int maxAttempts,
            int maxPoolConnections,
            boolean enableApiLogging,
            boolean enableDebugLogging) {}

    private record BucketContext(Profile profile, String bucketName, S3Client client) {
    }

    /**
     * Thread-safe control handle for an in-flight transfer. Registered in TRANSFER_REGISTRY while a
     * transfer runs so that pause/resume/cancel requests arriving on other worker threads can steer
     * it. Transfer worker threads call {@link #awaitRunnable()} at each part/file boundary.
     */
    private static final class JobControl {
        private volatile String status = "running"; // running | paused | cancelled
        private final Object monitor = new Object();

        void pause() {
            synchronized (monitor) {
                if (!"cancelled".equals(status)) {
                    status = "paused";
                }
            }
        }

        void resume() {
            synchronized (monitor) {
                if ("paused".equals(status)) {
                    status = "running";
                    monitor.notifyAll();
                }
            }
        }

        void cancel() {
            synchronized (monitor) {
                status = "cancelled";
                monitor.notifyAll();
            }
        }

        String status() {
            return status;
        }

        /**
         * Blocks the calling worker while the transfer is paused.
         *
         * @return true if the transfer should continue, false if it has been cancelled.
         */
        boolean awaitRunnable() {
            synchronized (monitor) {
                while ("paused".equals(status)) {
                    try {
                        monitor.wait();
                    } catch (InterruptedException error) {
                        Thread.currentThread().interrupt();
                        return false;
                    }
                }
                return !Thread.currentThread().isInterrupted() && !"cancelled".equals(status);
            }
        }
    }

    private static final class TransferCancelledException extends RuntimeException {
        private TransferCancelledException() {
            super("Transfer cancelled by request.");
        }
    }

    private static boolean isTransferCancellation(Throwable error) {
        for (Throwable cause = error; cause != null; cause = cause.getCause()) {
            if (cause instanceof TransferCancelledException) {
                return true;
            }
        }
        return false;
    }

    static final class SidecarException extends RuntimeException {
        private final String code;
        private final String message;
        private final Map<String, Object> details;

        SidecarException(String code, String message) {
            this(code, message, Map.of());
        }

        SidecarException(String code, String message, Map<String, Object> details) {
            super(SecretHygiene.text(message));
            this.code = code;
            this.message = SecretHygiene.text(message);
            this.details = details == null ? Map.of() : details;
        }
    }
}
