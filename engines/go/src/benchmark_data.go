package main

import (
	"bytes"
	"context"
	"crypto/md5"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"hash"
	"hash/crc32"
	"io"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
)

const transferCopyBufferBytes = 1024 * 1024

var (
	transferCopyBufferPool = sync.Pool{
		New: func() any {
			buf := make([]byte, transferCopyBufferBytes)
			return &buf
		},
	}
	smallCopyBufferPool = sync.Pool{
		New: func() any {
			buf := make([]byte, 64*1024)
			return &buf
		},
	}
	noopCleanup = func() {}
)

const emptyPayloadSHA256Hex = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

func copyTransferRange(dst io.Writer, src io.Reader) (int64, error) {
	bufPtr := transferCopyBufferPool.Get().(*[]byte)
	defer transferCopyBufferPool.Put(bufPtr)
	return io.CopyBuffer(dst, src, *bufPtr)
}

func copyBenchmarkRead(dst io.Writer, src io.Reader, sizeHint int) (int64, error) {
	if sizeHint > 0 && sizeHint <= 64*1024 {
		bufPtr := smallCopyBufferPool.Get().(*[]byte)
		defer smallCopyBufferPool.Put(bufPtr)
		return io.CopyBuffer(dst, src, *bufPtr)
	}
	return copyTransferRange(dst, src)
}

type benchmarkCounters struct{ retries atomic.Int64 }
type benchmarkAttemptKey struct{}
type benchmarkPayloadHashKey struct{}
type benchmarkAttemptCounter struct {
	metrics  *benchmarkCounters
	attempts atomic.Int64
}

func benchmarkRequestContext(ctx context.Context, metrics *benchmarkCounters) context.Context {
	return context.WithValue(ctx, benchmarkAttemptKey{}, &benchmarkAttemptCounter{metrics: metrics})
}

func benchmarkPayloadHashContext(ctx context.Context, sha256Hex string) context.Context {
	return context.WithValue(ctx, benchmarkPayloadHashKey{}, sha256Hex)
}

// Called by the shared HTTP transport: captures SDK retries even when a request
// ultimately fails and therefore has no response metadata to inspect.
func recordBenchmarkAttempt(ctx context.Context) {
	if counter, ok := ctx.Value(benchmarkAttemptKey{}).(*benchmarkAttemptCounter); ok && counter.metrics != nil {
		if counter.attempts.Add(1) > 1 {
			counter.metrics.retries.Add(1)
		}
	}
}

type benchmarkCachedPayload struct {
	data      []byte
	sha256Hex string
}

type benchmarkPayloadStore struct {
	mu           sync.RWMutex
	inMemory     bool
	budget, used int64
	cache        map[string][]byte
	hashes       map[string]string
	fixedCache   map[int]benchmarkCachedPayload
}

func newBenchmarkPayloadStore(config map[string]interface{}) (*benchmarkPayloadStore, error) {
	if _, err := benchmarkHasher(config); err != nil {
		return nil, err
	}
	mb := asInt(config["dataCacheMb"])
	if mb < 0 || mb > 512 {
		return nil, &sidecarError{Code: "invalid_config", Message: "Benchmark data cache must be between 0 and 512 MiB."}
	}
	return &benchmarkPayloadStore{
		inMemory:   !payloadHasFalse(config["inMemoryData"]),
		budget:     int64(mb) * 1024 * 1024,
		cache:      map[string][]byte{},
		hashes:     map[string]string{},
		fixedCache: map[int]benchmarkCachedPayload{},
	}, nil
}

func benchmarkHasher(config map[string]interface{}) (hash.Hash, error) {
	switch strings.ToLower(asString(config["checksumAlgorithm"])) {
	case "", "sha256", "sha-256":
		return sha256.New(), nil
	case "md5":
		return md5.New(), nil
	case "sha1", "sha-1":
		return sha1.New(), nil
	case "crc32":
		return crc32.NewIEEE(), nil
	case "crc32c":
		return crc32.New(crc32.MakeTable(crc32.Castagnoli)), nil
	default:
		return nil, &sidecarError{Code: "invalid_config", Message: "Unsupported benchmark checksum algorithm."}
	}
}

type benchmarkPatternReader struct {
	pattern      []byte
	size, offset int64
}

func newBenchmarkPatternReader(runID, key string, size int, random bool) *benchmarkPatternReader {
	pattern := []byte("A")
	if random {
		seed := []byte(fmt.Sprintf("%s:%s:%d", runID, key, size))
		length := min(4096, max(64, len(seed)*8))
		pattern = make([]byte, length)
		for index := range pattern {
			pattern[index] = byte((int(seed[index%len(seed)]) + index*17) % 256)
		}
	}
	return &benchmarkPatternReader{pattern: pattern, size: int64(size)}
}

func (r *benchmarkPatternReader) Read(p []byte) (int, error) {
	if r.offset >= r.size {
		return 0, io.EOF
	}
	length := int(min(int64(len(p)), r.size-r.offset))
	if length == 0 {
		return 0, nil
	}
	p = p[:length]
	phase := int(r.offset % int64(len(r.pattern)))
	filled := copy(p, r.pattern[phase:])
	if filled < length {
		filled += copy(p[filled:], r.pattern[:phase])
	}
	for filled < length {
		filled += copy(p[filled:], p[:filled])
	}
	r.offset += int64(length)
	return length, nil
}

func (r *benchmarkPatternReader) Seek(offset int64, whence int) (int64, error) {
	switch whence {
	case io.SeekStart:
	case io.SeekCurrent:
		offset += r.offset
	case io.SeekEnd:
		offset += r.size
	default:
		return r.offset, fmt.Errorf("invalid seek origin")
	}
	if offset < 0 {
		return r.offset, fmt.Errorf("negative payload offset")
	}
	r.offset = offset
	return offset, nil
}

func (s *benchmarkPayloadStore) open(runID, key string, size int, random bool) (io.ReadSeeker, func(), error) {
	reader, _, cleanup, err := s.openWithHash(runID, key, size, random)
	return reader, cleanup, err
}

func (s *benchmarkPayloadStore) openWithHash(runID, key string, size int, random bool) (io.ReadSeeker, string, func(), error) {
	if !s.inMemory {
		reader := newBenchmarkPatternReader(runID, key, size, random)
		file, err := os.CreateTemp(runtimeDir(), ".benchmark-payload-*")
		if err != nil {
			return nil, "", nil, err
		}
		cleanup := func() { file.Close(); os.Remove(file.Name()) }
		if _, err = copyTransferRange(file, reader); err == nil {
			_, err = file.Seek(0, io.SeekStart)
		}
		if err != nil {
			cleanup()
			return nil, "", nil, err
		}
		return file, "", cleanup, nil
	}
	if !random {
		if size <= 0 {
			return bytes.NewReader(nil), emptyPayloadSHA256Hex, noopCleanup, nil
		}
		s.mu.RLock()
		cached, ok := s.fixedCache[size]
		s.mu.RUnlock()
		if ok {
			return bytes.NewReader(cached.data), cached.sha256Hex, noopCleanup, nil
		}
		s.mu.Lock()
		if cached, ok = s.fixedCache[size]; ok {
			s.mu.Unlock()
			return bytes.NewReader(cached.data), cached.sha256Hex, noopCleanup, nil
		}
		if int64(size) <= s.budget-s.used {
			payload := make([]byte, size)
			payload[0] = 'A'
			for filled := 1; filled < size; filled *= 2 {
				copy(payload[filled:], payload[:filled])
			}
			sum := sha256.Sum256(payload)
			digest := hex.EncodeToString(sum[:])
			s.fixedCache[size] = benchmarkCachedPayload{data: payload, sha256Hex: digest}
			cacheKey := strconv.Itoa(size)
			s.cache[cacheKey] = payload
			s.hashes[cacheKey] = digest
			s.used += int64(size)
			s.mu.Unlock()
			return bytes.NewReader(payload), digest, noopCleanup, nil
		}
		s.mu.Unlock()
		// No whole-object allocation when the cache is disabled, full, or smaller
		// than this object. The seekable generator supports SDK signing/retries.
		return newBenchmarkPatternReader(runID, key, size, false), "", noopCleanup, nil
	}
	cacheKey := runID + ":" + key + ":" + strconv.Itoa(size)
	s.mu.RLock()
	payload, ok := s.cache[cacheKey]
	digest := s.hashes[cacheKey]
	s.mu.RUnlock()
	if ok {
		return bytes.NewReader(payload), digest, noopCleanup, nil
	}
	reader := newBenchmarkPatternReader(runID, key, size, true)
	s.mu.Lock()
	if payload, ok = s.cache[cacheKey]; ok {
		digest = s.hashes[cacheKey]
		s.mu.Unlock()
		return bytes.NewReader(payload), digest, noopCleanup, nil
	}
	if size > 0 && int64(size) <= s.budget-s.used {
		payload := make([]byte, size)
		if _, err := io.ReadFull(reader, payload); err != nil {
			s.mu.Unlock()
			return nil, "", nil, err
		}
		sum := sha256.Sum256(payload)
		digest = hex.EncodeToString(sum[:])
		s.cache[cacheKey] = payload
		s.hashes[cacheKey] = digest
		s.used += int64(size)
		s.mu.Unlock()
		return bytes.NewReader(payload), digest, noopCleanup, nil
	}
	s.mu.Unlock()
	return reader, "", noopCleanup, nil
}

type fixedDigestKey struct {
	algorithm string
	size      int
}

var fixedBenchmarkDigests = struct {
	sync.RWMutex
	items map[fixedDigestKey][]byte
}{items: map[fixedDigestKey][]byte{}}

func normalizedChecksumAlgorithm(config map[string]interface{}) string {
	switch strings.ToLower(asString(config["checksumAlgorithm"])) {
	case "", "sha256", "sha-256":
		return "sha256"
	case "md5":
		return "md5"
	case "sha1", "sha-1":
		return "sha1"
	case "crc32":
		return "crc32"
	case "crc32c":
		return "crc32c"
	default:
		return strings.ToLower(asString(config["checksumAlgorithm"]))
	}
}

func expectedFixedBenchmarkDigest(config map[string]interface{}, size int) ([]byte, error) {
	key := fixedDigestKey{algorithm: normalizedChecksumAlgorithm(config), size: size}
	fixedBenchmarkDigests.RLock()
	if sum, ok := fixedBenchmarkDigests.items[key]; ok {
		fixedBenchmarkDigests.RUnlock()
		return sum, nil
	}
	fixedBenchmarkDigests.RUnlock()
	expected, err := benchmarkHasher(config)
	if err != nil {
		return nil, err
	}
	if _, err = copyBenchmarkRead(expected, newBenchmarkPatternReader("", "", size, false), size); err != nil {
		return nil, err
	}
	sum := expected.Sum(nil)
	fixedBenchmarkDigests.Lock()
	if len(fixedBenchmarkDigests.items) < 256 {
		fixedBenchmarkDigests.items[key] = sum
	}
	fixedBenchmarkDigests.Unlock()
	return sum, nil
}

func benchmarkReadResult(body io.Reader, runID string, config map[string]interface{}, plan benchmarkOpPlan) (int, string, error) {
	hash, err := benchmarkHasher(config)
	if err != nil {
		return 0, "not_used", err
	}
	validate := asBool(config["validateChecksum"])
	var target io.Writer = io.Discard
	if validate {
		target = hash
	}
	count, err := copyBenchmarkRead(target, io.LimitReader(body, int64(plan.sizeBytes)+1), plan.sizeBytes)
	if err != nil {
		return int(count), "not_used", err
	}
	if count != int64(plan.sizeBytes) {
		return int(count), "not_used", fmt.Errorf("benchmark read length mismatch: received %d, expected %d", count, plan.sizeBytes)
	}
	if !validate {
		return int(count), "not_used", nil
	}
	var expectedSum []byte
	if !asBool(config["randomData"]) {
		expectedSum, err = expectedFixedBenchmarkDigest(config, plan.sizeBytes)
		if err != nil {
			return int(count), "not_used", err
		}
	} else {
		expected, _ := benchmarkHasher(config)
		if _, err = copyBenchmarkRead(expected, newBenchmarkPatternReader(runID, plan.key, plan.sizeBytes, true), plan.sizeBytes); err != nil {
			return int(count), "not_used", err
		}
		expectedSum = expected.Sum(nil)
	}
	if !bytes.Equal(hash.Sum(nil), expectedSum) {
		return int(count), "validated_failure", nil
	}
	return int(count), "validated_success", nil
}
