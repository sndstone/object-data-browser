package main

import (
	"encoding/json"
	"maps"
	"math"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type benchmarkOwner struct {
	mu                  sync.Mutex // private mutable execution state, never needed for status acknowledgement
	state               map[string]interface{}
	controlMu           sync.Mutex
	published           map[string]interface{}
	publishedJSON       json.RawMessage
	publishedCheckpoint time.Time
	publishedStatus     string
	pendingAction       string
	pendingProfile      map[string]interface{}
	pendingFlag         atomic.Bool
	exportWaiters       atomic.Int32
}

func (owner *benchmarkOwner) hasPendingControl() bool {
	return owner != nil && (owner.pendingFlag.Load() || owner.exportWaiters.Load() > 0)
}

func (owner *benchmarkOwner) publish() {
	checkpoint, _ := owner.state["_benchmarkCheckpoint"].(time.Time)
	status := asString(owner.state["status"])
	owner.controlMu.Lock()
	defer owner.controlMu.Unlock()
	// The full retained history is materialized only at checkpoint cadence,
	// not after every fast network batch. Terminal/control changes publish now.
	if owner.published != nil && owner.publishedCheckpoint.Equal(checkpoint) && owner.publishedStatus == status {
		return
	}
	if safe, ok := owner.state["_benchmarkPublishedSafe"].(map[string]interface{}); ok && safe != nil {
		if safeAt, ok := owner.state["_benchmarkPublishedSafeAt"].(time.Time); ok && safeAt.Equal(checkpoint) && asString(safe["status"]) == status {
			owner.published = safe
			if raw, ok := owner.state["_benchmarkPublishedJSON"].(json.RawMessage); ok && len(raw) > 0 {
				owner.publishedJSON = raw
			} else {
				owner.publishedJSON = nil
			}
			delete(owner.state, "_benchmarkPublishedSafe")
			delete(owner.state, "_benchmarkPublishedJSON")
			delete(owner.state, "_benchmarkPublishedSafeAt")
			owner.publishedCheckpoint, owner.publishedStatus = checkpoint, status
			return
		}
	}
	owner.published = benchmarkSnapshot(owner.state)
	owner.publishedJSON = nil
	owner.publishedCheckpoint, owner.publishedStatus = checkpoint, status
}

// benchmarkStatusRawJSON returns the pre-marshaled safe snapshot JSON for
// read-only getBenchmarkStatus polls over stdio without re-marshaling unchanged
// multi-megabyte histories between 250ms checkpoints.
func benchmarkStatusRawJSON(params map[string]interface{}) (json.RawMessage, bool) {
	// Non-S3 and invalid profiles must take the normal provider dispatch path.
	profile := asMap(params["profile"])
	if validateEndpointType(asString(profile["endpointType"])) != nil || isGCSProfilePayload(profile) || isAzureProfilePayload(profile) {
		return nil, false
	}
	id := asString(params["runId"])
	if id == "" {
		return nil, false
	}
	benchmarkOwners.Lock()
	owner := benchmarkOwners.items[id]
	benchmarkOwners.Unlock()
	if owner == nil {
		return nil, false
	}
	if !owner.mu.TryLock() {
		owner.controlMu.Lock()
		raw := owner.publishedJSON
		pending := owner.pendingAction
		owner.controlMu.Unlock()
		if pending == "" && len(raw) > 0 {
			return raw, true
		}
		return nil, false
	}
	status := asString(owner.state["status"])
	if status == "completed" || status == "stopped" || status == "failed" {
		owner.controlMu.Lock()
		raw := owner.publishedJSON
		pubStatus := owner.publishedStatus
		pending := owner.pendingAction
		owner.controlMu.Unlock()
		owner.mu.Unlock()
		if pending == "" && pubStatus == status && len(raw) > 0 {
			return raw, true
		}
		return nil, false
	}
	owner.mu.Unlock()
	return nil, false
}

// Acknowledgement is independent of network completion. Pause/stop are graceful:
// already-dispatched operations settle and are accounted before the state changes.
func (owner *benchmarkOwner) acknowledge(params map[string]interface{}, action string) map[string]interface{} {
	owner.controlMu.Lock()
	defer owner.controlMu.Unlock()
	snapshot := maps.Clone(owner.published)
	if snapshot == nil {
		snapshot = map[string]interface{}{}
	}
	status := asString(snapshot["status"])
	if action != "status" && status != "completed" && status != "failed" && status != "stopped" {
		if owner.pendingAction != "stopped" {
			owner.pendingAction = action
			owner.pendingProfile = asMap(params["profile"])
			owner.pendingFlag.Store(true)
		}
	}
	if owner.pendingAction != "" {
		snapshot["controlPending"] = owner.pendingAction
	}
	return snapshot
}

func (owner *benchmarkOwner) applyPending() error {
	owner.controlMu.Lock()
	action, p := owner.pendingAction, owner.pendingProfile
	owner.pendingAction = ""
	owner.pendingProfile = nil
	owner.pendingFlag.Store(false)
	owner.controlMu.Unlock()
	status := asString(owner.state["status"])
	if action == "" || status == "completed" || status == "failed" || status == "stopped" {
		return nil
	}
	state := owner.state
	if status == "running" {
		advanceBenchmarkClock(state)
	}
	if len(p) > 0 {
		state["profile"] = p
		delete(state, "_benchmarkExecutor")
	}
	state["status"] = action
	state["lastUpdatedAt"] = serializeTimePtr(time.Now().UTC())
	state["_benchmarkClock"] = time.Now()
	appendBenchmarkLog(state, "Benchmark "+action+" by user after in-flight operations settled.")
	if action == "stopped" {
		state["completedAt"] = serializeTimePtr(time.Now().UTC())
	}
	return checkpointBenchmarkState(state, true)
}

var benchmarkOwners = struct {
	sync.Mutex
	items map[string]*benchmarkOwner
}{items: map[string]*benchmarkOwner{}}

func benchmarkSafeValue(value interface{}) interface{} {
	switch v := value.(type) {
	case nil, string, bool, int, int32, int64, uint, uint32, uint64, float32, float64, json.Number:
		return value
	case map[string]interface{}:
		if v == nil {
			return (map[string]interface{})(nil)
		}
		out := make(map[string]interface{}, len(v))
		for k, item := range v {
			if encryptionSecretField(k) {
				out[k] = "[redacted]"
			} else {
				out[k] = benchmarkSafeValue(item)
			}
		}
		return out
	case map[string]string:
		if v == nil {
			return (map[string]string)(nil)
		}
		out := make(map[string]string, len(v))
		for k, item := range v {
			if encryptionSecretField(k) {
				out[k] = "[redacted]"
			} else {
				out[k] = item
			}
		}
		return out
	case []interface{}:
		if v == nil {
			return ([]interface{})(nil)
		}
		out := make([]interface{}, len(v))
		for i, item := range v {
			out[i] = benchmarkSafeValue(item)
		}
		return out
	case []map[string]interface{}:
		if v == nil {
			return ([]map[string]interface{})(nil)
		}
		out := make([]map[string]interface{}, len(v))
		for i, item := range v {
			if item == nil {
				continue
			}
			m := make(map[string]interface{}, len(item))
			for k, val := range item {
				if encryptionSecretField(k) {
					m[k] = "[redacted]"
				} else {
					m[k] = benchmarkSafeValue(val)
				}
			}
			out[i] = m
		}
		return out
	case []string:
		if v == nil {
			return ([]string)(nil)
		}
		out := make([]string, len(v))
		copy(out, v)
		return out
	default:
		return redactEncryptionFields(value)
	}
}

func benchmarkSafeState(state map[string]interface{}) map[string]interface{} {
	safe := make(map[string]interface{}, len(state))
	for key, value := range state {
		if key != "profile" && !strings.HasPrefix(key, "_benchmark") {
			if encryptionSecretField(key) {
				safe[key] = "[redacted]"
			} else {
				safe[key] = benchmarkSafeValue(value)
			}
		}
	}
	return safe
}

func benchmarkSnapshot(state map[string]interface{}) map[string]interface{} {
	return benchmarkSafeState(state)
}

const benchmarkCheckpointInterval = 250 * time.Millisecond

// The owning worker/control holds its mutex. Operation history and counters
// advance continuously; the expensive derived summary and disk artifacts are
// checkpointed at most four times a second, unless a complete flush is required.
func checkpointBenchmarkState(state map[string]interface{}, force bool) error {
	if status := asString(state["status"]); status != "running" && status != "" {
		defer closeBenchmarkCSV(state)
	}
	if previous, ok := state["_benchmarkCheckpoint"].(time.Time); !force && ok && time.Since(previous) < benchmarkCheckpointInterval {
		return nil
	}
	refreshBenchmarkSnapshot(state)
	outputErr := persistBenchmarkOutputs(state)
	// Keep recoverable state current even if an optional output path fails.
	safe := benchmarkSafeState(state)
	data, stateErr := writeBenchmarkSafeState(asString(state["id"]), safe)
	if outputErr != nil {
		return outputErr
	}
	if stateErr != nil {
		return stateErr
	}
	now := time.Now()
	state["_benchmarkCheckpoint"] = now
	state["_benchmarkPublishedSafe"] = safe
	state["_benchmarkPublishedJSON"] = json.RawMessage(data)
	state["_benchmarkPublishedSafeAt"] = now
	return nil
}

func registerBenchmarkOwner(state map[string]interface{}) map[string]interface{} {
	state["_benchmarkClock"] = time.Now()
	owner := &benchmarkOwner{state: state}
	state["_benchmarkOwner"] = owner
	owner.publish()
	owner.controlMu.Lock()
	snapshot := maps.Clone(owner.published)
	owner.controlMu.Unlock()
	benchmarkOwners.Lock()
	// Completed states remain on disk; retain at most 32 process-owned run objects.
	if len(benchmarkOwners.items) >= 32 {
		for id, item := range benchmarkOwners.items {
			item.controlMu.Lock()
			status := asString(item.published["status"])
			item.controlMu.Unlock()
			if status == "completed" || status == "stopped" || status == "failed" {
				delete(benchmarkOwners.items, id)
				break
			}
		}
	}
	benchmarkOwners.items[asString(state["id"])] = owner
	benchmarkOwners.Unlock()
	go func() {
		for {
			owner.mu.Lock()
			if err := owner.applyPending(); err != nil {
				state["status"] = "failed"
				appendBenchmarkLog(state, "Benchmark control checkpoint failed: "+err.Error())
			}
			status := asString(state["status"])
			if status == "completed" || status == "stopped" || status == "failed" {
				closeBenchmarkCSV(state)
				delete(state, "profile")
				delete(state, "_benchmarkPayloadStore")
				delete(state, "_benchmarkCounters")
				delete(state, "_benchmarkOwner")
				delete(state, "_benchmarkExecutor")
				delete(state, "_benchmarkActiveIndex")
				owner.publish()
				delete(state, "_benchmarkPublishedSafe")
				delete(state, "_benchmarkPublishedJSON")
				delete(state, "_benchmarkPublishedSafeAt")
				owner.mu.Unlock()
				return
			}
			if status != "paused" {
				if _, err := materializeBenchmarkState(state); err != nil {
					advanceBenchmarkClock(state)
					state["status"] = "failed"
					state["completedAt"] = serializeTimePtr(time.Now().UTC())
					appendBenchmarkLog(state, "Benchmark failed: "+err.Error())
					_ = checkpointBenchmarkState(state, true)
				}
			}
			if err := owner.applyPending(); err != nil {
				state["status"] = "failed"
				appendBenchmarkLog(state, "Benchmark control checkpoint failed: "+err.Error())
			}
			owner.publish()
			owner.mu.Unlock()
			if status == "paused" {
				time.Sleep(100 * time.Millisecond)
			} else {
				runtime.Gosched()
			}
		}
	}()
	return snapshot
}
func benchmarkOwnedControl(params map[string]interface{}, action string) (map[string]interface{}, error) {
	id := asString(params["runId"])
	benchmarkOwners.Lock()
	owner := benchmarkOwners.items[id]
	benchmarkOwners.Unlock()
	if owner == nil {
		state, err := loadBenchmarkState(params)
		if err != nil {
			return nil, err
		}
		status := asString(state["status"])
		if status == "running" {
			state["status"] = "paused"
			appendBenchmarkLog(state, "Owning engine exited. Resume with securely supplied credentials to continue.")
		}
		if action == "running" {
			if len(asMap(params["profile"])) == 0 {
				return nil, &sidecarError{Code: "invalid_config", Message: "Secure profile reauthorization is required to resume this benchmark."}
			}
			state["status"] = "running"
			state["lastUpdatedAt"] = serializeTimePtr(time.Now().UTC())
			state["_benchmarkClock"] = time.Now()
			if err = checkpointBenchmarkState(state, true); err != nil {
				return nil, err
			}
			return registerBenchmarkOwner(state), nil
		}
		if action == "stopped" {
			state["status"] = "stopped"
			state["completedAt"] = serializeTimePtr(time.Now().UTC())
		}
		defer closeBenchmarkCSV(state)
		if err = checkpointBenchmarkState(state, true); err != nil {
			return nil, err
		}
		return benchmarkSnapshot(state), nil
	}
	if action != "export" && !owner.mu.TryLock() {
		return owner.acknowledge(params, action), nil
	}
	if action == "export" {
		// Yield the continuous worker pool so an export can checkpoint a live
		// run without waiting for its full duration.
		owner.exportWaiters.Add(1)
		owner.mu.Lock()
		owner.exportWaiters.Add(-1)
	}
	defer owner.mu.Unlock()
	defer owner.publish()
	if err := owner.applyPending(); err != nil {
		return nil, err
	}
	state := owner.state
	status := asString(state["status"])
	if action != "status" && action != "export" && status != "completed" && status != "stopped" && status != "failed" {
		if status == "running" {
			advanceBenchmarkClock(state)
		}
		if p := asMap(params["profile"]); len(p) > 0 {
			state["profile"] = p
			delete(state, "_benchmarkExecutor")
		}
		state["status"] = action
		state["lastUpdatedAt"] = serializeTimePtr(time.Now().UTC())
		state["_benchmarkClock"] = time.Now()
		appendBenchmarkLog(state, "Benchmark "+action+" by user.")
		if action == "stopped" {
			state["completedAt"] = serializeTimePtr(time.Now().UTC())
		}
		if err := checkpointBenchmarkState(state, true); err != nil {
			return nil, err
		}
	}
	if action == "export" {
		if status == "running" {
			advanceBenchmarkClock(state)
		}
		if err := checkpointBenchmarkState(state, true); err != nil {
			return nil, err
		}
	}
	return benchmarkSnapshot(state), nil
}

// Keep duration independent of wall-clock adjustments and status polling.
func advanceBenchmarkClock(state map[string]interface{}) {
	advanceBenchmarkClockAt(state, time.Now())
}

func advanceBenchmarkClockAt(state map[string]interface{}, now time.Time) {
	status := asString(state["status"])
	if previous, ok := state["_benchmarkClock"].(time.Time); ok && (status == "running" || status == "") {
		state["activeElapsedSeconds"] = asFloat(state["activeElapsedSeconds"]) + math.Max(now.Sub(previous).Seconds(), 0)
	}
	state["_benchmarkClock"] = now
	state["lastUpdatedAt"] = serializeTimePtr(now)
}
