package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestBenchmarkContinuousPipeliningDoesNotWaitForSlowPeer(t *testing.T) {
	isolateBenchmarkTempDir(t)
	releaseSlow := make(chan struct{})
	slowEntered := make(chan struct{}, 1)
	var slowOnce sync.Once
	var completedFast atomic.Int32
	var seenMu sync.Mutex
	seenKeys := map[string]int{}

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		seenMu.Lock()
		seenKeys[r.URL.Path]++
		seenMu.Unlock()
		isSlow := false
		slowOnce.Do(func() { isSlow = true })
		if isSlow {
			slowEntered <- struct{}{}
			<-releaseSlow
		} else {
			completedFast.Add(1)
		}
		w.Header().Set("ETag", `"fixture"`)
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()
	released := false
	defer func() {
		if !released {
			close(releaseSlow)
		}
	}()

	outDir := t.TempDir()
	res, err := startBenchmark(map[string]interface{}{
		"profile": testProfilePayload(server.URL),
		"config": map[string]interface{}{
			"bucketName":         "bucket",
			"workloadType":       "write-only",
			"testMode":           "operation-count",
			"operationCount":     40,
			"objectCount":        40,
			"concurrentThreads":  4,
			"maxPoolConnections": 4,
			"objectSizes":        []interface{}{1024},
			"inMemoryData":       true,
			"dataCacheMb":        4,
			"reducedLogging":     true,
			"csvOutputPath":      filepath.Join(outDir, "results.csv"),
			"jsonOutputPath":     filepath.Join(outDir, "results.json"),
			"logFilePath":        filepath.Join(outDir, "benchmark.log"),
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	id := asString(res["id"])

	select {
	case <-slowEntered:
	case <-time.After(3 * time.Second):
		t.Fatal("first request never reached server")
	}

	// With continuous pipelining, the remaining 3 workers must complete all 39
	// other operations while the first request is still blocked. A per-batch
	// barrier of size 4 would stall after only 3 fast operations.
	deadline := time.Now().Add(3 * time.Second)
	for completedFast.Load() < 39 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if got := completedFast.Load(); got < 39 {
		t.Fatalf("fast workers stalled behind slow peer: completedFast=%d, want 39", got)
	}

	close(releaseSlow)
	released = true

	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		status, statusErr := getBenchmarkStatus(map[string]interface{}{"runId": id})
		if statusErr != nil {
			t.Fatal(statusErr)
		}
		if status["status"] == "completed" {
			if asInt(status["processedCount"]) != 40 {
				t.Fatalf("expected 40 processed ops, got %v", status["processedCount"])
			}
			seenMu.Lock()
			uniqueCount := len(seenKeys)
			seenMu.Unlock()
			if uniqueCount != 40 {
				t.Fatalf("expected 40 distinct PUT keys, got %d", uniqueCount)
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("benchmark did not complete after releasing slow peer")
}

func TestBenchmarkPrecomputedSHA256MatchesWirePayload(t *testing.T) {
	isolateBenchmarkTempDir(t)
	for _, tc := range []struct {
		name     string
		size     int
		random   bool
		inMemory bool
		cacheMb  int
	}{
		{"fixed_64k_cached", 64 * 1024, false, true, 16},
		{"fixed_1m_cached", 1024 * 1024, false, true, 16},
		{"fixed_uncached_zero_budget", 4096, false, true, 0},
		{"random_cached", 8192, true, true, 16},
		{"disk_spooled", 4096, false, false, 16},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var verified atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				body, err := io.ReadAll(r.Body)
				if err != nil {
					t.Errorf("read body: %v", err)
					w.WriteHeader(http.StatusInternalServerError)
					return
				}
				if len(body) != tc.size {
					t.Errorf("body length=%d, want %d", len(body), tc.size)
				}
				sum := sha256.Sum256(body)
				wantHash := hex.EncodeToString(sum[:])
				gotHash := r.Header.Get("X-Amz-Content-Sha256")
				if gotHash != wantHash {
					t.Errorf("X-Amz-Content-Sha256=%q, want %q", gotHash, wantHash)
				}
				verified.Add(1)
				w.Header().Set("ETag", `"fixture"`)
				w.WriteHeader(http.StatusOK)
			}))
			defer server.Close()

			outDir := t.TempDir()
			res, err := startBenchmark(map[string]interface{}{
				"profile": testProfilePayload(server.URL),
				"config": map[string]interface{}{
					"bucketName":         "bucket",
					"workloadType":       "write-only",
					"testMode":           "operation-count",
					"operationCount":     4,
					"objectCount":        4,
					"concurrentThreads":  2,
					"maxPoolConnections": 2,
					"objectSizes":        []interface{}{tc.size},
					"randomData":         tc.random,
					"inMemoryData":       tc.inMemory,
					"dataCacheMb":        tc.cacheMb,
					"validateChecksum":   true,
					"checksumAlgorithm":  "sha256",
					"reducedLogging":     true,
					"csvOutputPath":      filepath.Join(outDir, "results.csv"),
					"jsonOutputPath":     filepath.Join(outDir, "results.json"),
					"logFilePath":        filepath.Join(outDir, "benchmark.log"),
				},
			})
			if err != nil {
				t.Fatal(err)
			}
			id := asString(res["id"])
			deadline := time.Now().Add(5 * time.Second)
			for time.Now().Before(deadline) {
				status, statusErr := getBenchmarkStatus(map[string]interface{}{"runId": id})
				if statusErr != nil {
					t.Fatal(statusErr)
				}
				if status["status"] == "completed" {
					if verified.Load() != 4 {
						t.Fatalf("verified=%d, want 4", verified.Load())
					}
					return
				}
				if status["status"] == "failed" {
					t.Fatalf("benchmark failed: %v", status["liveLog"])
				}
				time.Sleep(10 * time.Millisecond)
			}
			t.Fatal("benchmark timed out")
		})
	}
}

func TestBenchmarkPauseAndResumeInContinuousMode(t *testing.T) {
	isolateBenchmarkTempDir(t)
	entered := make(chan struct{}, 1)
	release := make(chan struct{})
	var reqCount atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		if reqCount.Add(1) == 1 {
			entered <- struct{}{}
			<-release
		}
		w.Header().Set("ETag", `"fixture"`)
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()

	outDir := t.TempDir()
	profilePayload := testProfilePayload(server.URL)
	res, err := startBenchmark(map[string]interface{}{
		"profile": profilePayload,
		"config": map[string]interface{}{
			"bucketName":         "bucket",
			"workloadType":       "write-only",
			"testMode":           "operation-count",
			"operationCount":     20,
			"objectCount":        20,
			"concurrentThreads":  1,
			"maxPoolConnections": 1,
			"objectSizes":        []interface{}{64},
			"reducedLogging":     true,
			"csvOutputPath":      filepath.Join(outDir, "results.csv"),
			"jsonOutputPath":     filepath.Join(outDir, "results.json"),
			"logFilePath":        filepath.Join(outDir, "benchmark.log"),
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	id := asString(res["id"])
	select {
	case <-entered:
	case <-time.After(3 * time.Second):
		t.Fatal("first request did not start")
	}

	ack, err := pauseBenchmark(map[string]interface{}{"runId": id})
	if err != nil {
		t.Fatal(err)
	}
	if ack["controlPending"] != "paused" {
		t.Fatalf("expected controlPending=paused, got %v", ack["controlPending"])
	}
	close(release)

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		status, err := getBenchmarkStatus(map[string]interface{}{"runId": id})
		if err != nil {
			t.Fatal(err)
		}
		if status["status"] == "paused" {
			if asInt(status["processedCount"]) != 1 || reqCount.Load() != 1 {
				t.Fatalf("pause dispatched extra work: processed=%v reqs=%d", status["processedCount"], reqCount.Load())
			}
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	if _, err := resumeBenchmark(map[string]interface{}{"runId": id, "profile": profilePayload}); err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		status, err := getBenchmarkStatus(map[string]interface{}{"runId": id})
		if err != nil {
			t.Fatal(err)
		}
		if status["status"] == "completed" {
			if asInt(status["processedCount"]) != 20 || reqCount.Load() != 20 {
				t.Fatalf("resume count mismatch: processed=%v reqs=%d", status["processedCount"], reqCount.Load())
			}
			// Raw JSON cache must also reflect terminal state without private keys.
			raw, ok := benchmarkStatusRawJSON(map[string]interface{}{"runId": id})
			if !ok {
				t.Fatal("expected cached raw JSON for completed benchmark")
			}
			if bytes.Contains(raw, []byte("_benchmark")) || bytes.Contains(raw, []byte("sentinel")) {
				t.Fatal("cached raw JSON leaked private state or secrets")
			}
			var decoded map[string]interface{}
			if err := json.Unmarshal(raw, &decoded); err != nil {
				t.Fatal(err)
			}
			if decoded["status"] != "completed" || asInt(decoded["processedCount"]) != 20 {
				t.Fatalf("cached raw JSON mismatch: %v", decoded)
			}
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("resumed benchmark did not complete")
}

func TestBenchmarkActiveIndexAndKeyFormattingParity(t *testing.T) {
	for _, index := range []int{0, 1, 42, 999999, 1000000} {
		got := formatBenchmarkObjectKey("bench/run/", index, 65536)
		want := fmt.Sprintf("%sobj-%06d-%d.bin", "bench/run/", index, 65536)
		if got != want {
			t.Fatalf("formatBenchmarkObjectKey(%d) = %q, want %q", index, got, want)
		}
	}

	state := map[string]interface{}{
		"activeObjects": []map[string]interface{}{},
	}
	upsertBenchmarkActiveObject(state, "k1", 64)
	upsertBenchmarkActiveObject(state, "k2", 128)
	upsertBenchmarkActiveObject(state, "k1", 256)
	active := asMapSlice(state["activeObjects"])
	if len(active) != 2 || asInt(active[0]["sizeBytes"]) != 256 || asString(active[1]["key"]) != "k2" {
		t.Fatalf("unexpected activeObjects after upsert: %v", active)
	}
	removeBenchmarkActiveObject(state, "k1")
	upsertBenchmarkActiveObject(state, "k2", 512)
	upsertBenchmarkActiveObject(state, "k3", 1024)
	active = asMapSlice(state["activeObjects"])
	if len(active) != 2 || asString(active[0]["key"]) != "k2" || asInt(active[0]["sizeBytes"]) != 512 || asString(active[1]["key"]) != "k3" {
		t.Fatalf("unexpected activeObjects after remove+upsert: %v", active)
	}
	snap := benchmarkSnapshot(state)
	if _, leaked := snap["_benchmarkActiveIndex"]; leaked {
		t.Fatal("_benchmarkActiveIndex leaked into snapshot")
	}
}

func TestBenchmarkSafeValuePreservesNilAndEmptyJSONTypesAndRedactsSecrets(t *testing.T) {
	var nilMaps []map[string]interface{}
	var nilStrings []string
	var nilMap map[string]interface{}
	input := map[string]interface{}{
		"nilMaps":      nilMaps,
		"emptyMaps":    []map[string]interface{}{},
		"nilStrings":   nilStrings,
		"emptyStrings": []string{},
		"nilMap":       nilMap,
		"emptyMap":     map[string]interface{}{},
		"customerKey":  "top-secret",
		"nested": []map[string]interface{}{
			{"fileKey": "nested-secret", "key": "ok"},
		},
		"precise": json.Number("9223372036854775807"),
	}
	safe := benchmarkSafeState(input)
	encoded, err := json.Marshal(safe)
	if err != nil {
		t.Fatal(err)
	}
	text := string(encoded)
	if strings.Contains(text, "top-secret") || strings.Contains(text, "nested-secret") {
		t.Fatalf("secret leaked in benchmarkSafeState: %s", text)
	}
	for _, wantSubstr := range []string{
		`"nilMaps":null`,
		`"emptyMaps":[]`,
		`"nilStrings":null`,
		`"emptyStrings":[]`,
		`"nilMap":null`,
		`"emptyMap":{}`,
		`"precise":9223372036854775807`,
	} {
		if !strings.Contains(text, wantSubstr) {
			t.Fatalf("missing expected JSON %s in %s", wantSubstr, text)
		}
	}
}

func TestBenchmarkFixedReadDigestCacheDetectsCorruption(t *testing.T) {
	plan := benchmarkOpPlan{operation: "GET", key: "k", sizeBytes: 128}
	valid := bytes.Repeat([]byte("A"), 128)
	corrupt := bytes.Repeat([]byte("A"), 128)
	corrupt[127] = 'B'
	for _, alg := range []string{"sha256", "md5", "sha1", "crc32", "crc32c"} {
		cfg := map[string]interface{}{"validateChecksum": true, "checksumAlgorithm": alg, "randomData": false}
		for i := 0; i < 2; i++ {
			n, state, err := benchmarkReadResult(bytes.NewReader(valid), "run", cfg, plan)
			if err != nil || n != 128 || state != "validated_success" {
				t.Fatalf("%s valid pass %d failed: n=%d state=%s err=%v", alg, i, n, state, err)
			}
		}
		n, state, err := benchmarkReadResult(bytes.NewReader(corrupt), "run", cfg, plan)
		if err != nil || n != 128 || state != "validated_failure" {
			t.Fatalf("%s corrupt payload not detected: n=%d state=%s err=%v", alg, n, state, err)
		}
	}
}

func TestBenchmarkMultiDeleteStaysWithinRemainingOperations(t *testing.T) {
	config := map[string]interface{}{
		"workloadType": "delete", "deleteMode": "multi-object-post",
		"testMode": "operation-count", "operationCount": 12, "concurrentThreads": 8,
	}
	active := []map[string]interface{}{{"key": "a"}, {"key": "b"}, {"key": "c"}}
	state := map[string]interface{}{"config": config, "activeObjects": active}
	plan := planBenchmarkOperation(state, 10, true)
	if benchmarkPlanExpectedCount(plan) != 2 || len(asMapSlice(state["activeObjects"])) != 1 {
		t.Fatalf("unexpected final batch %+v", plan)
	}
}
