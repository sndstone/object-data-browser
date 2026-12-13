package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/aws/aws-sdk-go-v2/aws"
	v4 "github.com/aws/aws-sdk-go-v2/aws/signer/v4"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/credentials/stscreds"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/aws/aws-sdk-go-v2/service/sts"
	"github.com/aws/smithy-go"
	"github.com/aws/smithy-go/middleware"
	smithyhttp "github.com/aws/smithy-go/transport/http"
)

const engineVersion = "2.4.1"

var supportedMethods = []string{
	"health", "getCapabilities", "testProfile", "listBuckets",
	"createBucket", "deleteBucket", "setBucketVersioning",
	"putBucketLifecycle", "deleteBucketLifecycle", "putBucketPolicy",
	"deleteBucketPolicy", "putBucketCors", "deleteBucketCors",
	"putBucketEncryption", "deleteBucketEncryption", "putBucketTagging",
	"deleteBucketTagging", "listObjects", "getBucketAdminState",
	"listObjectVersions", "getObjectDetails", "createFolder",
	"copyObject", "moveObject", "deleteObjects", "deleteObjectVersions",
	"startUpload", "startDownload", "pauseTransfer", "resumeTransfer",
	"cancelTransfer", "generatePresignedUrl", "runPutTestData",
	"runDeleteAll", "cancelToolExecution", "startBenchmark",
	"getBenchmarkStatus", "pauseBenchmark", "resumeBenchmark",
	"stopBenchmark", "exportBenchmarkResults", "s3ConformanceOp",
}

type request struct {
	RequestID string                 `json:"requestId"`
	Method    string                 `json:"method"`
	Params    map[string]interface{} `json:"params"`
}

type response struct {
	RequestID string      `json:"requestId"`
	OK        bool        `json:"ok"`
	Result    interface{} `json:"result,omitempty"`
	Error     interface{} `json:"error,omitempty"`
}

type sidecarError struct {
	Code    string                 `json:"code"`
	Message string                 `json:"message"`
	Details map[string]interface{} `json:"details,omitempty"`
}

func (e *sidecarError) Error() string {
	return e.Message
}

type profile struct {
	AuthMode              string
	AWSProfileName        string
	RoleARN               string
	ExternalID            string
	RoleSessionName       string
	KnownBucket           string
	RequesterPays         bool
	ExpectedBucketOwner   string
	CABundlePath          string
	AzureSASToken         string
	EndpointURL           string
	EndpointType          string
	Region                string
	AccessKey             string
	SecretKey             string
	SessionToken          string
	PathStyle             bool
	VerifyTLS             bool
	ConnectTimeoutSeconds int
	ReadTimeoutSeconds    int
	MaxAttempts           int
	MaxPoolConnections    int
	Diagnostics           diagnosticsConfig
}

type diagnosticsConfig struct {
	EnableAPILogging   bool
	EnableDebugLogging bool
}

func parseDiagnostics(payload map[string]interface{}) diagnosticsConfig {
	raw := asMap(payload["diagnostics"])
	return diagnosticsConfig{
		EnableAPILogging:   asBool(raw["enableApiLogging"]),
		EnableDebugLogging: asBool(raw["enableDebugLogging"]),
	}
}

func emitStructuredLog(level, category, message, source string) {
	payload, err := json.Marshal(map[string]interface{}{
		"level":    level,
		"category": category,
		"message":  message,
		"source":   source,
	})
	if err != nil {
		return
	}
	fmt.Fprintln(os.Stderr, "S3_BROWSER_LOG "+string(payload))
}

func main() {
	requests := make(chan request, 32)
	done := make(chan struct{})
	go func() {
		defer close(done)
		for req := range requests {
			switch req.Method {
			case "startUpload":
				result, err := runTransfer(req, "upload")
				writeResult(req, result, err)
			case "startDownload":
				result, err := runTransfer(req, "download")
				writeResult(req, result, err)
			case "getBenchmarkStatus":
				if raw, ok := benchmarkStatusRawJSON(req.Params); ok {
					writeRawResult(req.RequestID, raw)
					continue
				}
				result, err := dispatchRequest(req)
				writeResult(req, result, err)
			default:
				result, err := dispatchRequest(req)
				writeResult(req, result, err)
			}
		}
	}()
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 64*1024), 64*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}

		var req request
		if err := json.Unmarshal([]byte(line), &req); err != nil {
			writeJSON(map[string]interface{}{"requestId": nil, "ok": false, "error": &sidecarError{Code: "invalid_config", Message: "Malformed JSON request."}})
			continue
		}
		if req.Params == nil {
			req.Params = map[string]interface{}{}
		}

		if req.Method == "cancelTransfer" {
			result, err := dispatchRequest(req)
			writeResult(req, result, err)
			continue
		}
		select {
		case requests <- req:
		default:
			writeResult(req, nil, &sidecarError{Code: "overloaded", Message: "Go engine request queue is full."})
		}
	}
	close(requests)
	<-done
	if err := scanner.Err(); err != nil {
		fmt.Fprintln(os.Stderr, "S3_BROWSER_FATAL failed to read from stdin: "+err.Error())
		os.Exit(1)
	}
}

func writeRawResult(requestID string, raw json.RawMessage) {
	out, _ := json.Marshal(response{RequestID: requestID, OK: true, Result: raw})
	fmt.Println(string(out))
}

func writeResult(req request, result map[string]interface{}, err error) {
	if err != nil {
		writeJSON(response{RequestID: req.RequestID, OK: false, Error: mapError(err)})
		return
	}
	if strings.Contains(strings.ToLower(req.Method), "benchmark") {
		out, _ := json.Marshal(response{RequestID: req.RequestID, OK: true, Result: benchmarkSafeValue(result)})
		fmt.Println(string(out))
		return
	}
	writeJSON(response{RequestID: req.RequestID, OK: true, Result: result})
}

// dispatchRequest wraps handleRequest with panic recovery so a panic in one
// request is converted into a normal error response instead of crashing the
// process. The recovered failure is surfaced as an internal_error sidecarError
// so mapError renders it in the standard error-response shape.
func dispatchRequest(req request) (result map[string]interface{}, err error) {
	defer func() {
		if strings.Contains(strings.ToLower(req.Method), "benchmark") && result != nil {
			safe := make(map[string]interface{}, len(result))
			for k, v := range result {
				if k != "profile" {
					safe[k] = v
				}
			}
			result = safe
		}
	}()
	defer func() {
		if r := recover(); r != nil {
			result = nil
			message := "Panic recovered while handling S3 conformance request."
			if req.Method != "s3ConformanceOp" {
				message = fmt.Sprintf("panic recovered while handling request: %v", r)
			}
			err = &sidecarError{Code: "internal_error", Message: message}
		}
	}()
	return handleRequest(req)
}

func writeJSON(value interface{}) {
	out, _ := json.Marshal(redactEncryptionFields(value))
	fmt.Println(string(out))
}

func handleRequest(req request) (map[string]interface{}, error) {
	if err := validateEndpointType(asString(asMap(req.Params["profile"])["endpointType"])); err != nil {
		return nil, err
	}
	if isGCSProfilePayload(asMap(req.Params["profile"])) && req.Method != "health" && req.Method != "s3ConformanceOp" {
		return handleGCSRequest(req.Method, req.Params)
	}
	if isAzureProfilePayload(asMap(req.Params["profile"])) {
		if handled, result, err := handleAzureRequest(req.Method, req.Params); handled {
			return result, err
		}
	}
	switch req.Method {
	case "health":
		return map[string]interface{}{
			"engine":        "go",
			"version":       engineVersion,
			"available":     true,
			"methods":       supportedMethods,
			"nativeSdk":     "aws-sdk-go-v2",
			"endpointTypes": []string{"s3Compatible", "awsS3", "azureBlob", "googleCloudStorage"},
		}, nil
	case "getCapabilities":
		state := "supported"
		reason := "Engine implementation available; service permissions are checked per operation."
		payload := asMap(req.Params["profile"])
		if asString(payload["endpointType"]) != "awsS3" {
			state = "unknown"
			reason = "S3-compatible endpoint capabilities require an operation probe."
		}
		items := []map[string]interface{}{}
		for _, key := range []string{"bucket.lifecycle", "bucket.policy", "bucket.cors", "bucket.encryption", "bucket.tagging", "bucket.versioning", "object.copy_move", "tools.bulk-delete"} {
			items = append(items, map[string]interface{}{"key": key, "label": key, "state": state, "implementationState": "supported", "reason": reason})
		}
		items = append(items, map[string]interface{}{"key": "benchmark", "label": "Benchmark", "state": "supported", "implementationState": "supported", "reason": "Engine benchmark runner is available; storage access is checked when the run starts."})
		items = append(items, map[string]interface{}{"key": "object.resumable", "label": "Resumable transfer jobs", "state": "unsupported", "reason": "Durable transfer checkpoints are not implemented."}, map[string]interface{}{"key": "storage.admin", "label": "Advanced administration adapter", "state": "unsupported", "reason": "Use the Python advanced storage adapter."}, map[string]interface{}{"key": "auth.awsProfiles", "label": "AWS credential providers", "state": "supported"})
		return map[string]interface{}{"items": encryptionCapabilities(append(items, s3ConformanceCapability(isS3ConformanceProfile(payload))))}, nil
	case "s3ConformanceOp":
		return s3ConformanceOp(req.Params)
	case "testProfile":
		return testProfile(asMap(req.Params["profile"]))
	case "listBuckets":
		return listBuckets(asMap(req.Params["profile"]))
	case "createBucket":
		return createBucket(req.Params)
	case "deleteBucket":
		return deleteBucket(req.Params)
	case "setBucketVersioning":
		return setBucketVersioning(req.Params)
	case "putBucketLifecycle":
		return putBucketLifecycle(req.Params)
	case "deleteBucketLifecycle":
		return deleteBucketLifecycle(req.Params)
	case "putBucketPolicy":
		return putBucketPolicy(req.Params)
	case "deleteBucketPolicy":
		return deleteBucketPolicy(req.Params)
	case "putBucketCors":
		return putBucketCors(req.Params)
	case "deleteBucketCors":
		return deleteBucketCors(req.Params)
	case "putBucketEncryption":
		return putBucketEncryption(req.Params)
	case "deleteBucketEncryption":
		return deleteBucketEncryption(req.Params)
	case "putBucketTagging":
		return putBucketTagging(req.Params)
	case "deleteBucketTagging":
		return deleteBucketTagging(req.Params)
	case "listObjects":
		return listObjects(req.Params)
	case "getBucketAdminState":
		return getBucketAdminState(req.Params)
	case "listObjectVersions":
		return listObjectVersions(req.Params)
	case "getObjectDetails":
		return getObjectDetails(req.Params)
	case "createFolder":
		return createFolder(req.Params)
	case "copyObject":
		return copyObject(req.Params)
	case "moveObject":
		return moveObject(req.Params)
	case "deleteObjects":
		return deleteObjects(req.Params)
	case "deleteObjectVersions":
		return deleteObjectVersions(req.Params)
	case "startUpload":
		return startUpload(req.Params)
	case "startDownload":
		return startDownload(req.Params)
	case "cancelTransfer":
		return cancelActiveTransfer(req.Params)
	case "pauseTransfer", "resumeTransfer":
		return nil, &sidecarError{Code: "unsupported_feature", Message: "The Go engine does not support pausing or resuming transfers."}
	case "generatePresignedUrl":
		return generatePresignedURL(req.Params)
	case "runPutTestData":
		return runPutTestData(req.Params)
	case "runDeleteAll":
		return runDeleteAll(req.Params), nil
	case "cancelToolExecution":
		return cancelToolExecution(req.Params), nil
	case "startBenchmark":
		return startBenchmark(req.Params)
	case "getBenchmarkStatus":
		return getBenchmarkStatus(req.Params)
	case "pauseBenchmark":
		return pauseBenchmark(req.Params)
	case "resumeBenchmark":
		return resumeBenchmark(req.Params)
	case "stopBenchmark":
		return stopBenchmark(req.Params)
	case "exportBenchmarkResults":
		return exportBenchmarkResults(req.Params)
	default:
		return nil, &sidecarError{
			Code:    "unsupported_feature",
			Message: fmt.Sprintf("Method %s is not implemented in the Go engine.", req.Method),
		}
	}
}

func parseProfile(payload map[string]interface{}) (profile, error) {
	endpointURL := strings.TrimSpace(asString(payload["endpointUrl"]))
	endpointType := strings.TrimSpace(asString(payload["endpointType"]))
	if err := validateEndpointType(endpointType); err != nil {
		return profile{}, err
	}
	accessKey := strings.TrimSpace(asString(payload["accessKey"]))
	secretKey := strings.TrimSpace(asString(payload["secretKey"]))
	region := strings.TrimSpace(asString(payload["region"]))
	if region == "" && !isGCSProfilePayload(payload) {
		region = "us-east-1"
	}
	if endpointURL == "" && !isAzureProfilePayload(payload) && !isGCSProfilePayload(payload) {
		return profile{}, &sidecarError{Code: "invalid_config", Message: "Endpoint URL is required."}
	}
	authMode := nonEmpty(asString(payload["authMode"]), "static")
	if signer := asString(payload["signerOverride"]); signer != "" && signer != "s3v4" {
		return profile{}, &sidecarError{Code: "unsupported_feature", Message: "The Go engine supports AWS Signature V4 only."}
	}
	if asFloat(payload["maxRequestsPerSecond"]) > 0 {
		return profile{}, &sidecarError{Code: "unsupported_feature", Message: "Profile request-rate limits are not implemented in the Go engine."}
	}
	if authMode == "assumeRole" && asString(payload["awsProfileName"]) == "" && ((accessKey != "") != (secretKey != "")) {
		return profile{}, &sidecarError{Code: "invalid_config", Message: "Both source access key and secret key are required for role assumption, or leave both empty to use AWS default credentials."}
	}

	if authMode == "static" && (accessKey == "" || secretKey == "") && !isGCSProfilePayload(payload) {
		return profile{}, &sidecarError{Code: "invalid_config", Message: "Access key and secret key are required."}
	}
	return profile{
		AuthMode: authMode, AWSProfileName: asString(payload["awsProfileName"]), RoleARN: asString(payload["roleArn"]), ExternalID: asString(payload["externalId"]), RoleSessionName: asString(payload["roleSessionName"]), KnownBucket: asString(payload["knownBucket"]), RequesterPays: asBool(payload["requesterPays"]), ExpectedBucketOwner: asString(payload["expectedBucketOwner"]), CABundlePath: asString(payload["caBundlePath"]), AzureSASToken: asString(payload["azureSasToken"]),
		EndpointURL:           endpointURL,
		EndpointType:          endpointType,
		Region:                region,
		AccessKey:             accessKey,
		SecretKey:             secretKey,
		SessionToken:          strings.TrimSpace(asString(payload["sessionToken"])),
		PathStyle:             asBool(payload["pathStyle"]),
		VerifyTLS:             !payloadHasFalse(payload["verifyTls"]),
		ConnectTimeoutSeconds: maxInt(asInt(payload["connectTimeoutSeconds"]), 1, 5),
		ReadTimeoutSeconds:    maxInt(asInt(payload["readTimeoutSeconds"]), 1, 60),
		MaxAttempts:           maxInt(asInt(payload["maxAttempts"]), 1, 5),
		MaxPoolConnections:    maxInt(asInt(payload["maxConcurrentRequests"]), 1, 10),
		Diagnostics:           parseDiagnostics(payload),
	}, nil
}

var s3ClientCache = struct {
	sync.Mutex
	clients    map[profile]*s3.Client
	transports map[profile]*http.Transport
	order      []profile
}{clients: map[profile]*s3.Client{}, transports: map[profile]*http.Transport{}}

func buildClient(p profile) (*s3.Client, context.Context, error) {
	ctx := context.Background()
	s3ClientCache.Lock()
	defer s3ClientCache.Unlock()
	if client := s3ClientCache.clients[p]; client != nil {
		return client, ctx, nil
	}
	baseTransport, err := profileTransport(p)
	if err != nil {
		return nil, ctx, err
	}
	client, err := newProfileS3Client(ctx, p, profileHTTPClient(p, baseTransport))
	if err != nil {
		return nil, ctx, err
	}
	if len(s3ClientCache.order) >= 16 {
		oldest := s3ClientCache.order[0]
		s3ClientCache.order = s3ClientCache.order[1:]
		s3ClientCache.transports[oldest].CloseIdleConnections()
		delete(s3ClientCache.clients, oldest)
		delete(s3ClientCache.transports, oldest)
	}
	s3ClientCache.order = append(s3ClientCache.order, p)
	s3ClientCache.clients[p] = client
	s3ClientCache.transports[p] = baseTransport
	return client, ctx, nil
}

func newProfileS3Client(ctx context.Context, p profile, httpClient *http.Client, customize ...func(*s3.Options)) (*s3.Client, error) {
	options := []func(*config.LoadOptions) error{config.WithRegion(p.Region), config.WithHTTPClient(httpClient), config.WithRetryMaxAttempts(p.MaxAttempts)}
	switch p.AuthMode {
	case "", "static":
		options = append(options, config.WithCredentialsProvider(credentials.NewStaticCredentialsProvider(p.AccessKey, p.SecretKey, p.SessionToken)))
	case "awsProfile":
		if p.AWSProfileName == "" {
			return nil, &sidecarError{Code: "invalid_config", Message: "An AWS profile name is required."}
		}
		options = append(options, config.WithSharedConfigProfile(p.AWSProfileName))
	case "assumeRole":
		if p.RoleARN == "" {
			return nil, &sidecarError{Code: "invalid_config", Message: "A role ARN is required."}
		}
		if p.AccessKey != "" && p.SecretKey != "" {
			options = append(options, config.WithCredentialsProvider(credentials.NewStaticCredentialsProvider(p.AccessKey, p.SecretKey, p.SessionToken)))
		} else if p.AWSProfileName != "" {
			options = append(options, config.WithSharedConfigProfile(p.AWSProfileName))
		}
	case "awsDefault":
	default:
		return nil, &sidecarError{Code: "unsupported_feature", Message: "Authentication mode is not supported by this S3 engine."}
	}
	cfg, err := config.LoadDefaultConfig(ctx, options...)
	if err != nil {
		return nil, err
	}
	if p.AuthMode == "assumeRole" {
		cfg.Credentials = aws.NewCredentialsCache(stscreds.NewAssumeRoleProvider(sts.NewFromConfig(cfg), p.RoleARN, func(o *stscreds.AssumeRoleOptions) {
			o.ExternalID = stringPtr(p.ExternalID)
			if p.RoleSessionName != "" {
				o.RoleSessionName = p.RoleSessionName
			}
		}))
	}
	applyProfile := func(o *s3.Options) {
		o.UsePathStyle = p.PathStyle
		if p.EndpointType != "awsS3" {
			o.RequestChecksumCalculation = aws.RequestChecksumCalculationWhenRequired
			o.ResponseChecksumValidation = aws.ResponseChecksumValidationWhenRequired
		}
		if p.EndpointURL != "" {
			o.BaseEndpoint = aws.String(p.EndpointURL)
		}
		o.APIOptions = append(o.APIOptions, func(stack *middleware.Stack) error {
			if err := stack.Build.Add(middleware.BuildMiddlewareFunc("ObjectBrowserRequestContext", func(ctx context.Context, in middleware.BuildInput, next middleware.BuildHandler) (middleware.BuildOutput, middleware.Metadata, error) {
				if req, ok := in.Request.(*smithyhttp.Request); ok {
					if p.RequesterPays {
						req.Header.Set("x-amz-request-payer", "requester")
					}
					if p.ExpectedBucketOwner != "" {
						req.Header.Set("x-amz-expected-bucket-owner", p.ExpectedBucketOwner)
					}
				}
				return next.HandleBuild(ctx, in)
			}), middleware.Before); err != nil {
				return err
			}
			return stack.Finalize.Add(middleware.FinalizeMiddlewareFunc("ObjectBrowserBenchmarkPayloadHash", func(ctx context.Context, in middleware.FinalizeInput, next middleware.FinalizeHandler) (middleware.FinalizeOutput, middleware.Metadata, error) {
				if hash, ok := ctx.Value(benchmarkPayloadHashKey{}).(string); ok && hash != "" && v4.GetPayloadHash(ctx) == "" {
					ctx = v4.SetPayloadHash(ctx, hash)
				}
				return next.HandleFinalize(ctx, in)
			}), middleware.Before)
		})
	}
	return s3.NewFromConfig(cfg, append([]func(*s3.Options){applyProfile}, customize...)...), nil
}

func profileTransport(p profile) (*http.Transport, error) {
	tlsConfig := &tls.Config{InsecureSkipVerify: !p.VerifyTLS, MinVersion: tls.VersionTLS12}
	if p.CABundlePath != "" {
		roots, err := x509.SystemCertPool()
		if err != nil {
			roots = x509.NewCertPool()
		}
		data, err := os.ReadFile(p.CABundlePath)
		if err != nil {
			return nil, err
		}
		if !roots.AppendCertsFromPEM(data) {
			return nil, &sidecarError{Code: "invalid_config", Message: "CA bundle contains no certificates."}
		}
		tlsConfig.RootCAs = roots
	}
	return &http.Transport{
		Proxy:                 http.ProxyFromEnvironment,
		DialContext:           (&net.Dialer{Timeout: time.Duration(p.ConnectTimeoutSeconds) * time.Second}).DialContext,
		TLSHandshakeTimeout:   time.Duration(p.ConnectTimeoutSeconds) * time.Second,
		ResponseHeaderTimeout: time.Duration(p.ReadTimeoutSeconds) * time.Second,
		MaxIdleConns:          p.MaxPoolConnections,
		MaxIdleConnsPerHost:   p.MaxPoolConnections,
		IdleConnTimeout:       90 * time.Second,
		WriteBufferSize:       128 * 1024,
		ReadBufferSize:        64 * 1024,
		TLSClientConfig:       tlsConfig,
	}, nil
}

type loggingRoundTripper struct {
	base        http.RoundTripper
	diagnostics diagnosticsConfig
}

func (rt loggingRoundTripper) CloseIdleConnections() {
	if closer, ok := rt.base.(interface{ CloseIdleConnections() }); ok {
		closer.CloseIdleConnections()
	}
}

func (rt loggingRoundTripper) RoundTrip(request *http.Request) (*http.Response, error) {
	if _, ok := request.Context().Value(gcsRequestContextKey{}).(gcsRequestPrivacy); ok {
		return rt.roundTripGCS(request)
	}
	recordBenchmarkAttempt(request.Context())
	if !rt.diagnostics.EnableAPILogging && !rt.diagnostics.EnableDebugLogging {
		return rt.base.RoundTrip(request)
	}
	secrets, _ := request.Context().Value(encryptionContextKey{}).([]string)
	secrets = append(append([]string(nil), secrets...), encryptionSecrets(request.Header)...)
	if rt.diagnostics.EnableAPILogging {
		requestBody := summarizeHTTPBody(
			request.Header.Get("Content-Type"),
			request.ContentLength,
			readRequestBody(request),
		)
		emitStructuredLog(
			"API",
			"HttpSend",
			fmt.Sprintf(
				"SEND %s %s HEADERS=%s BODY=%s",
				request.Method,
				redactEncryptionText(redactedURL(request.URL), secrets),
				redactEncryptionText(mustJSONString(sanitizeHeaders(request.Header)), secrets),
				redactEncryptionText(requestBody, secrets),
			),
			"api",
		)
	}
	response, err := rt.base.RoundTrip(request)
	if err != nil {
		if rt.diagnostics.EnableDebugLogging {
			emitStructuredLog("DEBUG", "HttpError", redactEncryptionText(err.Error(), secrets), "debug")
		}
		return nil, err
	}
	if rt.diagnostics.EnableAPILogging {
		responseBody := summarizeHTTPBody(
			response.Header.Get("Content-Type"),
			response.ContentLength,
			readResponseBody(response),
		)
		emitStructuredLog(
			"API",
			"HttpReceive",
			fmt.Sprintf(
				"RECV %s %s STATUS=%d HEADERS=%s BODY=%s",
				request.Method,
				redactEncryptionText(redactedURL(request.URL), secrets),
				response.StatusCode,
				redactEncryptionText(mustJSONString(sanitizeHeaders(response.Header)), secrets),
				redactEncryptionText(responseBody, secrets),
			),
			"api",
		)
	}
	return response, nil
}

func readRequestBody(request *http.Request) []byte {
	if request.Body == nil || request.ContentLength < 0 || request.ContentLength > 256*1024 {
		return nil
	}
	body, err := io.ReadAll(request.Body)
	if err != nil {
		return nil
	}
	request.Body = io.NopCloser(bytes.NewReader(body))
	return body
}

func readResponseBody(response *http.Response) []byte {
	if response.Body == nil || response.ContentLength < 0 || response.ContentLength > 1024*256 {
		return nil
	}
	body, err := io.ReadAll(response.Body)
	if err != nil {
		return nil
	}
	response.Body = io.NopCloser(bytes.NewReader(body))
	return body
}

func sanitizeHeaders(headers http.Header) map[string]string {
	sanitized := map[string]string{}
	for key, values := range headers {
		lower := strings.ToLower(key)
		if strings.Contains(lower, "authorization") ||
			strings.Contains(lower, "security-token") ||
			strings.Contains(lower, "access-key") ||
			strings.Contains(lower, "secret") ||
			strings.Contains(lower, "token") || strings.Contains(lower, "copy-source") || encryptionSecretField(lower) {
			sanitized[key] = "[redacted]"
			continue
		}
		sanitized[key] = strings.Join(values, ", ")
	}
	return sanitized
}

func summarizeHTTPBody(contentType string, contentLength int64, body []byte) string {
	if len(body) == 0 {
		return "null"
	}
	if contentLength > 1024*256 {
		return "[omitted large body]"
	}
	lowerType := strings.ToLower(contentType)
	if strings.Contains(lowerType, "octet-stream") ||
		strings.Contains(lowerType, "application/x-www-form-urlencoded") {
		return "[omitted binary body]"
	}
	if !utf8.Valid(body) {
		return "[omitted binary body]"
	}
	var structured interface{}
	if json.Unmarshal(body, &structured) == nil {
		body, _ = json.Marshal(redactEncryptionFields(structured))
	}
	text := strings.TrimSpace(string(body))
	if text == "" {
		return "null"
	}
	if len(text) > 16000 {
		text = text[:16000] + "...(truncated)"
	}
	return text
}

func mustJSONString(value interface{}) string {
	data, err := json.Marshal(value)
	if err != nil {
		return "{}"
	}
	return string(data)
}

func testProfile(profilePayload map[string]interface{}) (map[string]interface{}, error) {
	p, err := parseProfile(profilePayload)
	if err != nil {
		return nil, err
	}
	client, ctx, err := buildClient(p)
	if err != nil {
		return nil, err
	}
	if p.KnownBucket != "" {
		_, err := client.HeadBucket(ctx, &s3.HeadBucketInput{Bucket: aws.String(p.KnownBucket)})
		if err != nil {
			return nil, err
		}
		return map[string]interface{}{"ok": true, "bucketCount": 1, "endpoint": p.EndpointURL, "items": []map[string]interface{}{{"name": p.KnownBucket, "region": p.Region, "objectCountHint": 0, "versioningEnabled": false}}}, nil
	}
	output, err := client.ListBuckets(ctx, &s3.ListBucketsInput{})
	if err != nil {
		return nil, err
	}
	host := p.EndpointURL
	if parsed, parseErr := url.Parse(p.EndpointURL); parseErr == nil && parsed.Host != "" {
		host = parsed.Host
	}
	return map[string]interface{}{
		"ok":          true,
		"bucketCount": len(output.Buckets),
		"endpoint":    host,
	}, nil
}

func listBuckets(profilePayload map[string]interface{}) (map[string]interface{}, error) {
	p, err := parseProfile(profilePayload)
	if err != nil {
		return nil, err
	}
	client, ctx, err := buildClient(p)
	if err != nil {
		return nil, err
	}
	if p.KnownBucket != "" {
		_, err := client.HeadBucket(ctx, &s3.HeadBucketInput{Bucket: aws.String(p.KnownBucket)})
		if err != nil {
			return nil, err
		}
		return map[string]interface{}{"ok": true, "bucketCount": 1, "endpoint": p.EndpointURL, "items": []map[string]interface{}{{"name": p.KnownBucket, "region": p.Region, "objectCountHint": 0, "versioningEnabled": false}}}, nil
	}
	items := make([]map[string]interface{}, 0)
	paginator := s3.NewListBucketsPaginator(client, &s3.ListBucketsInput{MaxBuckets: aws.Int32(1000)}, func(o *s3.ListBucketsPaginatorOptions) { o.StopOnDuplicateToken = true })
	for paginator.HasMorePages() {
		output, err := paginator.NextPage(ctx)
		if err != nil {
			return nil, err
		}
		for _, bucket := range output.Buckets {
			items = append(items, map[string]interface{}{"name": aws.ToString(bucket.Name), "region": nonEmpty(aws.ToString(bucket.BucketRegion), p.Region), "objectCountHint": 0, "versioningEnabled": false, "createdAt": serializeTime(bucket.CreationDate)})
		}
	}
	return map[string]interface{}{"items": items}, nil
}

func createBucket(params map[string]interface{}) (map[string]interface{}, error) {
	p, err := parseProfile(asMap(params["profile"]))
	if err != nil {
		return nil, err
	}
	bucketName := strings.TrimSpace(asString(params["bucketName"]))
	enableVersioning := asBool(params["enableVersioning"])
	enableObjectLock := asBool(params["enableObjectLock"])
	if bucketName == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name is required."}
	}

	client, ctx, err := buildClient(p)
	if err != nil {
		return nil, err
	}

	input := &s3.CreateBucketInput{
		Bucket: aws.String(bucketName),
	}
	if p.Region != "us-east-1" {
		input.CreateBucketConfiguration = &types.CreateBucketConfiguration{
			LocationConstraint: types.BucketLocationConstraint(p.Region),
		}
	}
	if enableObjectLock {
		input.ObjectLockEnabledForBucket = aws.Bool(true)
	}
	if _, err = client.CreateBucket(ctx, input); err != nil {
		return nil, err
	}
	if enableVersioning {
		if _, err = client.PutBucketVersioning(ctx, &s3.PutBucketVersioningInput{
			Bucket: aws.String(bucketName),
			VersioningConfiguration: &types.VersioningConfiguration{
				Status: types.BucketVersioningStatusEnabled,
			},
		}); err != nil {
			return nil, err
		}
	}
	return map[string]interface{}{
		"name":              bucketName,
		"region":            p.Region,
		"objectCountHint":   0,
		"versioningEnabled": enableVersioning,
		"createdAt":         serializeTimePtr(time.Now().UTC()),
	}, nil
}

func deleteBucket(params map[string]interface{}) (map[string]interface{}, error) {
	p, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	_ = p
	if _, err = client.DeleteBucket(ctx, &s3.DeleteBucketInput{Bucket: aws.String(bucketName)}); err != nil {
		return nil, err
	}
	return map[string]interface{}{"deleted": true, "bucketName": bucketName}, nil
}

func setBucketVersioning(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	status := types.BucketVersioningStatusSuspended
	if asBool(params["enabled"]) {
		status = types.BucketVersioningStatusEnabled
	}
	if _, err = client.PutBucketVersioning(ctx, &s3.PutBucketVersioningInput{
		Bucket: aws.String(bucketName),
		VersioningConfiguration: &types.VersioningConfiguration{
			Status: status,
		},
	}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func listObjects(params map[string]interface{}) (map[string]interface{}, error) {
	p, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	prefix := asString(params["prefix"])
	flat := asBool(params["flat"])
	var continuation *string
	if cursor := asMap(params["cursor"]); cursor != nil {
		value := strings.TrimSpace(asString(cursor["value"]))
		if value != "" {
			continuation = aws.String(value)
		}
	}

	input := &s3.ListObjectsV2Input{
		Bucket:       aws.String(bucketName),
		Prefix:       aws.String(prefix),
		MaxKeys:      aws.Int32(1000),
		EncodingType: types.EncodingTypeUrl,
	}
	if !flat {
		input.Delimiter = aws.String("/")
	}
	if continuation != nil {
		input.ContinuationToken = continuation
	}
	output, err := client.ListObjectsV2(ctx, input)
	if err != nil {
		return nil, err
	}

	items := make([]map[string]interface{}, 0, len(output.CommonPrefixes)+len(output.Contents))
	for _, commonPrefix := range output.CommonPrefixes {
		folderPrefix, err := decodeListingKey(aws.ToString(commonPrefix.Prefix), output.EncodingType)
		if err != nil {
			return nil, err
		}
		folderName := folderPrefix
		if strings.HasPrefix(folderPrefix, prefix) {
			folderName = folderPrefix[len(prefix):]
		}
		items = append(items, map[string]interface{}{
			"key":           folderPrefix,
			"name":          nonEmpty(folderName, folderPrefix),
			"size":          0,
			"storageClass":  "FOLDER",
			"modifiedAt":    serializeTimePtr(time.Now().UTC()),
			"isFolder":      true,
			"etag":          nil,
			"metadataCount": 0,
		})
	}
	for _, object := range output.Contents {
		key, err := decodeListingKey(aws.ToString(object.Key), output.EncodingType)
		if err != nil {
			return nil, err
		}
		if !flat && key == prefix {
			continue
		}
		name := key
		if prefix != "" && strings.HasPrefix(key, prefix) {
			name = key[len(prefix):]
		}
		items = append(items, map[string]interface{}{
			"key":           key,
			"name":          nonEmpty(name, key),
			"size":          object.Size,
			"storageClass":  string(object.StorageClass),
			"modifiedAt":    serializeTime(object.LastModified),
			"isFolder":      false,
			"etag":          trimQuotes(aws.ToString(object.ETag)),
			"metadataCount": 0,
		})
	}
	sort.Slice(items, func(i, j int) bool {
		leftFolder := asBool(items[i]["isFolder"])
		rightFolder := asBool(items[j]["isFolder"])
		if leftFolder != rightFolder {
			return leftFolder
		}
		return strings.ToLower(asString(items[i]["key"])) < strings.ToLower(asString(items[j]["key"]))
	})

	return map[string]interface{}{
		"items": items,
		"nextCursor": map[string]interface{}{
			"value":   aws.ToString(output.NextContinuationToken),
			"hasMore": output.IsTruncated,
		},
		"profileRegion": p.Region,
	}, nil
}

func getBucketAdminState(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}

	apiCalls := make([]map[string]interface{}, 0, 7)
	sections := map[string]interface{}{}
	requested := asStringSlice(params["sections"])
	inspect := func(operation string, fn func(context.Context, *s3.Client) (interface{}, error)) (interface{}, error) {
		section := map[string]string{"GetBucketVersioning": "versioning", "GetBucketEncryption": "encryption", "GetBucketLifecycleConfiguration": "lifecycle", "GetBucketPolicy": "policy", "GetBucketCors": "cors", "GetBucketTagging": "tagging", "GetObjectLockConfiguration": "objectLock"}[operation]
		if len(requested) > 0 {
			enabled := false
			for _, name := range requested {
				if name == section || name == operation {
					enabled = true
				}
			}
			if !enabled {
				sections[operation] = map[string]interface{}{"state": "notLoaded"}
				return nil, nil
			}
		}
		result, callErr := callAPI(ctx, client, &apiCalls, operation, fn)
		state := "supported"
		message := ""
		code := ""
		if callErr != nil {
			code = awsErrorCode(callErr)
			message = callErr.Error()
			state = "unknown"
			switch code {
			case "AccessDenied", "AccessDeniedException", "Forbidden", "401", "403":
				state = "denied"
			case "NotImplemented", "XNotImplemented", "MethodNotAllowed", "501", "405":
				state = "unsupported"
			default:
				if _, ok := missingBucketConfigCodes()[code]; ok && code != "NoSuchBucket" {
					state = "missing"
				}
			}
			result = nil
		}
		sections[operation] = map[string]interface{}{"state": state, "message": message, "code": code}
		return result, nil
	}
	versioningOut, err := inspect("GetBucketVersioning", func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.GetBucketVersioning(ctx, &s3.GetBucketVersioningInput{Bucket: aws.String(bucketName)})
	})
	if err != nil {
		return nil, err
	}

	encryptionOut, err := inspect("GetBucketEncryption", func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.GetBucketEncryption(ctx, &s3.GetBucketEncryptionInput{Bucket: aws.String(bucketName)})
	})
	if err != nil {
		return nil, err
	}
	lifecycleOut, err := inspect("GetBucketLifecycleConfiguration", func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.GetBucketLifecycleConfiguration(ctx, &s3.GetBucketLifecycleConfigurationInput{Bucket: aws.String(bucketName)})
	})
	if err != nil {
		return nil, err
	}
	policyOut, err := inspect("GetBucketPolicy", func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.GetBucketPolicy(ctx, &s3.GetBucketPolicyInput{Bucket: aws.String(bucketName)})
	})
	if err != nil {
		return nil, err
	}
	corsOut, err := inspect("GetBucketCors", func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.GetBucketCors(ctx, &s3.GetBucketCorsInput{Bucket: aws.String(bucketName)})
	})
	if err != nil {
		return nil, err
	}
	taggingOut, err := inspect("GetBucketTagging", func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.GetBucketTagging(ctx, &s3.GetBucketTaggingInput{Bucket: aws.String(bucketName)})
	})
	if err != nil {
		return nil, err
	}
	lockOut, err := inspect("GetObjectLockConfiguration", func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.GetObjectLockConfiguration(ctx, &s3.GetObjectLockConfigurationInput{Bucket: aws.String(bucketName)})
	})
	if err != nil {
		return nil, err
	}

	versioning := &s3.GetBucketVersioningOutput{Status: types.BucketVersioningStatus("Unknown")}
	if versioningOut != nil {
		versioning = versioningOut.(*s3.GetBucketVersioningOutput)
	}
	var encryption *s3.GetBucketEncryptionOutput
	if encryptionOut != nil {
		encryption = encryptionOut.(*s3.GetBucketEncryptionOutput)
	}
	var lifecycle *s3.GetBucketLifecycleConfigurationOutput
	if lifecycleOut != nil {
		lifecycle = lifecycleOut.(*s3.GetBucketLifecycleConfigurationOutput)
	}
	var policy *s3.GetBucketPolicyOutput
	if policyOut != nil {
		policy = policyOut.(*s3.GetBucketPolicyOutput)
	}
	var cors *s3.GetBucketCorsOutput
	if corsOut != nil {
		cors = corsOut.(*s3.GetBucketCorsOutput)
	}
	var tagging *s3.GetBucketTaggingOutput
	if taggingOut != nil {
		tagging = taggingOut.(*s3.GetBucketTaggingOutput)
	}
	var lockConfig *s3.GetObjectLockConfigurationOutput
	if lockOut != nil {
		lockConfig = lockOut.(*s3.GetObjectLockConfigurationOutput)
	}

	lifecycleRules := make([]map[string]interface{}, 0)
	if lifecycle != nil {
		for _, rule := range lifecycle.Rules {
			lifecycleRules = append(lifecycleRules, lifecycleRuleToMap(rule))
		}
	}

	encryptionSummary := "Not configured"
	if encryption != nil && encryption.ServerSideEncryptionConfiguration != nil && len(encryption.ServerSideEncryptionConfiguration.Rules) > 0 {
		applyDefault := encryption.ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault
		algo := ""
		if applyDefault != nil {
			algo = string(applyDefault.SSEAlgorithm)
		}
		if applyDefault != nil && applyDefault.KMSMasterKeyID != nil && aws.ToString(applyDefault.KMSMasterKeyID) != "" {
			encryptionSummary = fmt.Sprintf("%s (%s)", algo, aws.ToString(applyDefault.KMSMasterKeyID))
		} else {
			encryptionSummary = algo
		}
	}

	tags := map[string]string{}
	if tagging != nil {
		for _, tag := range tagging.TagSet {
			tags[aws.ToString(tag.Key)] = aws.ToString(tag.Value)
		}
	}

	objectLockMode := ""
	objectLockRetention := interface{}(nil)
	objectLockRetentionUnit := ""
	objectLockRetentionDays := interface{}(nil)
	objectLockRetentionYears := interface{}(nil)
	if lockConfig != nil && lockConfig.ObjectLockConfiguration != nil && lockConfig.ObjectLockConfiguration.Rule != nil && lockConfig.ObjectLockConfiguration.Rule.DefaultRetention != nil {
		objectLockMode = string(lockConfig.ObjectLockConfiguration.Rule.DefaultRetention.Mode)
		if lockConfig.ObjectLockConfiguration.Rule.DefaultRetention.Days != nil {
			objectLockRetention = aws.ToInt32(lockConfig.ObjectLockConfiguration.Rule.DefaultRetention.Days)
			objectLockRetentionUnit = "days"
			objectLockRetentionDays = objectLockRetention
		} else if lockConfig.ObjectLockConfiguration.Rule.DefaultRetention.Years != nil {
			objectLockRetention = aws.ToInt32(lockConfig.ObjectLockConfiguration.Rule.DefaultRetention.Years)
			objectLockRetentionUnit = "years"
			objectLockRetentionYears = objectLockRetention
		}
	}

	policyJSON := "{}"
	if policy != nil && policy.Policy != nil && aws.ToString(policy.Policy) != "" {
		policyJSON = aws.ToString(policy.Policy)
	}
	corsJSON := "[]"
	if cors != nil {
		corsJSON = mustJSON(cors.CORSRules)
	}
	encryptionJSON := "{}"
	if encryption != nil && encryption.ServerSideEncryptionConfiguration != nil {
		encryptionJSON = mustJSON(encryption.ServerSideEncryptionConfiguration)
	}
	lifecycleJSON := `{"Rules":[]}`
	lifecycleMinimumSize := ""
	if lifecycle != nil {
		lifecycleJSON = mustJSON(map[string]interface{}{"Rules": lifecycle.Rules})
		lifecycleMinimumSize = string(lifecycle.TransitionDefaultMinimumObjectSize)
	}

	return map[string]interface{}{
		"bucketName":               bucketName,
		"versioningEnabled":        versioning.Status == types.BucketVersioningStatusEnabled,
		"versioningStatus":         string(versioning.Status),
		"objectLockEnabled":        lockConfig != nil && lockConfig.ObjectLockConfiguration != nil,
		"lifecycleEnabled":         len(lifecycleRules) > 0,
		"policyAttached":           policy != nil && policy.Policy != nil && aws.ToString(policy.Policy) != "",
		"corsEnabled":              cors != nil && len(cors.CORSRules) > 0,
		"encryptionEnabled":        encryption != nil && encryption.ServerSideEncryptionConfiguration != nil && len(encryption.ServerSideEncryptionConfiguration.Rules) > 0,
		"encryptionSummary":        encryptionSummary,
		"objectLockMode":           emptyToNil(objectLockMode),
		"objectLockRetentionDays":  objectLockRetentionDays,
		"objectLockRetentionYears": objectLockRetentionYears,
		"objectLockRetention":      map[string]interface{}{"value": objectLockRetention, "unit": objectLockRetentionUnit},
		"objectLockRetentionValue": objectLockRetention, "objectLockRetentionUnit": objectLockRetentionUnit,
		"tags":                               tags,
		"lifecycleRules":                     lifecycleRules,
		"transitionDefaultMinimumObjectSize": emptyToNil(lifecycleMinimumSize),
		"lifecycleJson":                      lifecycleJSON,
		"policyJson":                         policyJSON,
		"corsJson":                           corsJSON,
		"encryptionJson":                     encryptionJSON,
		"sections":                           sections,
		"apiCalls":                           apiCalls,
	}, nil
}

func putBucketLifecycle(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	lifecycleJSON := strings.TrimSpace(asString(params["lifecycleJson"]))
	if lifecycleJSON == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and lifecycle JSON are required."}
	}
	var configPayload struct {
		Rules []types.LifecycleRule `json:"Rules"`
	}
	decoder := json.NewDecoder(strings.NewReader(lifecycleJSON))
	decoder.DisallowUnknownFields()
	if err = decoder.Decode(&configPayload); err != nil {
		return nil, &sidecarError{Code: "invalid_config", Message: "Lifecycle JSON could not be parsed.", Details: map[string]interface{}{"reason": err.Error()}}
	}
	if _, err = client.PutBucketLifecycleConfiguration(ctx, &s3.PutBucketLifecycleConfigurationInput{
		Bucket:                             aws.String(bucketName),
		TransitionDefaultMinimumObjectSize: types.TransitionDefaultMinimumObjectSize(asString(params["transitionDefaultMinimumObjectSize"])),
		LifecycleConfiguration: &types.BucketLifecycleConfiguration{
			Rules: configPayload.Rules,
		},
	}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func deleteBucketLifecycle(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	if _, err = client.DeleteBucketLifecycle(ctx, &s3.DeleteBucketLifecycleInput{Bucket: aws.String(bucketName)}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func putBucketPolicy(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	policyJSON := strings.TrimSpace(asString(params["policyJson"]))
	if policyJSON == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and policy JSON are required."}
	}
	if _, err = client.PutBucketPolicy(ctx, &s3.PutBucketPolicyInput{Bucket: aws.String(bucketName), Policy: aws.String(policyJSON)}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func deleteBucketPolicy(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	if _, err = client.DeleteBucketPolicy(ctx, &s3.DeleteBucketPolicyInput{Bucket: aws.String(bucketName)}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func putBucketCors(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	corsJSON := strings.TrimSpace(asString(params["corsJson"]))
	if corsJSON == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and CORS JSON are required."}
	}
	var rules []types.CORSRule
	if err = json.Unmarshal([]byte(corsJSON), &rules); err != nil {
		return nil, &sidecarError{Code: "invalid_config", Message: "CORS JSON could not be parsed.", Details: map[string]interface{}{"reason": err.Error()}}
	}
	if _, err = client.PutBucketCors(ctx, &s3.PutBucketCorsInput{
		Bucket: aws.String(bucketName),
		CORSConfiguration: &types.CORSConfiguration{
			CORSRules: rules,
		},
	}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func deleteBucketCors(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	if _, err = client.DeleteBucketCors(ctx, &s3.DeleteBucketCorsInput{Bucket: aws.String(bucketName)}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func putBucketEncryption(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	encryptionJSON := strings.TrimSpace(asString(params["encryptionJson"]))
	if encryptionJSON == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and encryption JSON are required."}
	}
	var configPayload types.ServerSideEncryptionConfiguration
	if err = json.Unmarshal([]byte(encryptionJSON), &configPayload); err != nil {
		return nil, &sidecarError{Code: "invalid_config", Message: "Encryption JSON could not be parsed.", Details: map[string]interface{}{"reason": err.Error()}}
	}
	if _, err = client.PutBucketEncryption(ctx, &s3.PutBucketEncryptionInput{
		Bucket:                            aws.String(bucketName),
		ServerSideEncryptionConfiguration: &configPayload,
	}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func deleteBucketEncryption(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	if _, err = client.DeleteBucketEncryption(ctx, &s3.DeleteBucketEncryptionInput{Bucket: aws.String(bucketName)}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func putBucketTagging(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	tagsMap := asMap(params["tags"])
	if tagsMap == nil {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and tags are required."}
	}
	tagSet := make([]types.Tag, 0, len(tagsMap))
	for key, value := range tagsMap {
		tagSet = append(tagSet, types.Tag{Key: aws.String(key), Value: aws.String(asString(value))})
	}
	if _, err = client.PutBucketTagging(ctx, &s3.PutBucketTaggingInput{
		Bucket:  aws.String(bucketName),
		Tagging: &types.Tagging{TagSet: tagSet},
	}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func deleteBucketTagging(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	if _, err = client.DeleteBucketTagging(ctx, &s3.DeleteBucketTaggingInput{Bucket: aws.String(bucketName)}); err != nil {
		return nil, err
	}
	return getBucketAdminState(params)
}

func listObjectVersions(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	key := asString(params["key"])
	options := asMap(params["options"])
	filterValue := ""
	filterMode := "prefix"
	if options != nil {
		filterValue = strings.TrimSpace(asString(options["filterValue"]))
		if value := strings.TrimSpace(asString(options["filterMode"])); value != "" {
			filterMode = value
		}
	}
	effectivePrefix := key
	if effectivePrefix == "" {
		if filterMode == "prefix" {
			effectivePrefix = filterValue
		}
	}
	keyMarker, versionMarker, err := decodeVersionCursor(asMap(params["cursor"]))
	if err != nil {
		return nil, err
	}
	output, err := client.ListObjectVersions(ctx, &s3.ListObjectVersionsInput{
		Bucket: aws.String(bucketName), Prefix: aws.String(effectivePrefix), MaxKeys: aws.Int32(1000),
		EncodingType: types.EncodingTypeUrl, KeyMarker: optionalString(keyMarker), VersionIdMarker: optionalString(versionMarker),
	})
	if err != nil {
		return nil, err
	}

	items := make([]map[string]interface{}, 0, len(output.Versions)+len(output.DeleteMarkers))
	for _, version := range output.Versions {
		versionKey, err := decodeListingKey(aws.ToString(version.Key), output.EncodingType)
		if err != nil {
			return nil, err
		}
		if key != "" && versionKey != key {
			continue
		}
		items = append(items, map[string]interface{}{
			"key":          versionKey,
			"versionId":    aws.ToString(version.VersionId),
			"modifiedAt":   serializeTime(version.LastModified),
			"latest":       version.IsLatest,
			"deleteMarker": false,
			"size":         version.Size,
			"storageClass": string(version.StorageClass),
		})
	}
	for _, marker := range output.DeleteMarkers {
		markerKey, err := decodeListingKey(aws.ToString(marker.Key), output.EncodingType)
		if err != nil {
			return nil, err
		}
		if key != "" && markerKey != key {
			continue
		}
		items = append(items, map[string]interface{}{
			"key":          markerKey,
			"versionId":    aws.ToString(marker.VersionId),
			"modifiedAt":   serializeTime(marker.LastModified),
			"latest":       marker.IsLatest,
			"deleteMarker": true,
			"size":         0,
			"storageClass": "DELETE_MARKER",
		})
	}
	sort.Slice(items, func(i, j int) bool {
		return asString(items[i]["modifiedAt"]) > asString(items[j]["modifiedAt"])
	})
	versionCount := 0
	deleteMarkerCount := 0
	for _, item := range items {
		if asBool(item["deleteMarker"]) {
			deleteMarkerCount++
		} else {
			versionCount++
		}
	}
	nextKey, err := decodeListingKey(aws.ToString(output.NextKeyMarker), output.EncodingType)
	if err != nil {
		return nil, err
	}
	cursor, err := encodeVersionCursor(aws.ToBool(output.IsTruncated), nextKey, aws.ToString(output.NextVersionIdMarker), keyMarker, versionMarker)
	if err != nil {
		return nil, err
	}
	return map[string]interface{}{
		"items":             items,
		"cursor":            cursor,
		"totalCount":        len(items),
		"versionCount":      versionCount,
		"deleteMarkerCount": deleteMarkerCount,
	}, nil
}

func getObjectDetails(params map[string]interface{}) (map[string]interface{}, error) {
	p, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	client, err = encryptedS3Client(params, p, client, false)
	if err != nil {
		return nil, err
	}

	key := asString(params["key"])
	if key == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and object key are required for object inspection."}
	}

	apiCalls := make([]map[string]interface{}, 0, 2)
	debugEvents := []map[string]interface{}{
		{
			"timestamp": serializeTimePtr(time.Now().UTC()),
			"level":     "DEBUG",
			"message":   fmt.Sprintf("Fetching object diagnostics for %s/%s.", bucketName, key),
		},
	}

	headAny, err := callAPI(ctx, client, &apiCalls, "HeadObject", func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.HeadObject(ctx, &s3.HeadObjectInput{Bucket: aws.String(bucketName), Key: aws.String(key), VersionId: stringPtr(asString(params["versionId"]))})
	})
	if err != nil {
		return nil, err
	}
	tagAny, err := optionalAPI(ctx, client, &apiCalls, "GetObjectTagging", missingBucketConfigCodes(), func(ctx context.Context, client *s3.Client) (interface{}, error) {
		return client.GetObjectTagging(ctx, &s3.GetObjectTaggingInput{Bucket: aws.String(bucketName), Key: aws.String(key), VersionId: stringPtr(asString(params["versionId"]))})
	})
	if err != nil {
		return nil, err
	}
	head := headAny.(*s3.HeadObjectOutput)
	metadata := map[string]string{}
	for key, value := range head.Metadata {
		metadata[key] = value
	}
	headers := map[string]string{
		"ETag":           trimQuotesString(aws.ToString(head.ETag)),
		"Content-Length": fmt.Sprintf("%d", aws.ToInt64(head.ContentLength)),
		"Content-Type":   aws.ToString(head.ContentType),
		"Last-Modified":  serializeTime(head.LastModified),
		"Storage-Class":  string(head.StorageClass),
		"Cache-Control":  aws.ToString(head.CacheControl),
	}
	for key, value := range headers {
		if strings.TrimSpace(value) == "" {
			delete(headers, key)
		}
	}
	tags := map[string]string{}
	if tagAny != nil {
		for _, tag := range tagAny.(*s3.GetObjectTaggingOutput).TagSet {
			tags[aws.ToString(tag.Key)] = aws.ToString(tag.Value)
		}
	}
	debugEvents = append(debugEvents, map[string]interface{}{
		"timestamp": serializeTimePtr(time.Now().UTC()),
		"level":     "INFO",
		"message":   fmt.Sprintf("Loaded metadata and %d tag(s) for %s.", len(tags), key),
	})
	result := map[string]interface{}{
		"key":         key,
		"metadata":    metadata,
		"headers":     headers,
		"tags":        tags,
		"debugEvents": debugEvents,
		"apiCalls":    apiCalls,
		"debugLogExcerpt": []string{
			fmt.Sprintf("Resolved endpoint %s.", p.EndpointURL),
			fmt.Sprintf("Completed HEAD and tagging diagnostics for %s/%s.", bucketName, key),
		},
		"rawDiagnostics": map[string]interface{}{
			"bucketName":  bucketName,
			"engineState": "healthy",
		},
	}
	if encryption := s3ObjectEncryption(head); encryption != nil {
		result["encryption"] = encryption
	}
	return result, nil
}

func createFolder(params map[string]interface{}) (map[string]interface{}, error) {
	p, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	client, err = encryptedS3Client(params, p, client, false)
	if err != nil {
		return nil, err
	}

	key := asString(params["key"])
	if key == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and key are required to create a folder."}
	}
	if !strings.HasSuffix(key, "/") {
		key += "/"
	}
	if _, err = client.PutObject(ctx, &s3.PutObjectInput{
		Bucket: aws.String(bucketName),
		Key:    aws.String(key),
		Body:   bytes.NewReader(nil),
	}); err != nil {
		return nil, err
	}
	return map[string]interface{}{"created": true, "key": key}, nil
}

func copyObject(params map[string]interface{}) (map[string]interface{}, error) {
	return copyObjectAdvanced(params)
}

func moveObject(params map[string]interface{}) (map[string]interface{}, error) {
	result, err := copyObject(params)
	if err != nil {
		return nil, err
	}
	p, err := parseProfile(asMap(params["profile"]))
	if err != nil {
		return nil, err
	}
	client, ctx, err := buildClient(p)
	if err != nil {
		return nil, err
	}
	if _, err = client.DeleteObject(ctx, &s3.DeleteObjectInput{
		Bucket:    aws.String(strings.TrimSpace(asString(params["sourceBucketName"]))),
		Key:       aws.String(asString(params["sourceKey"])),
		IfMatch:   stringPtr(asString(result["sourceETag"])),
		VersionId: stringPtr(asString(params["sourceVersionId"])),
	}); err != nil {
		result["successCount"] = 0
		result["failureCount"] = 1
		result["copiedCount"] = 1
		result["sourceRetained"] = true
		result["failures"] = []map[string]interface{}{{"target": asString(params["sourceKey"]), "code": "source_delete_failed", "message": "Copy completed; source deletion failed: " + err.Error()}}
		return result, nil
	}
	return result, nil
}

func deleteObjects(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	keys := asStringSlice(params["keys"])
	if len(keys) == 0 {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and keys are required."}
	}
	identifiers := make([]types.ObjectIdentifier, 0, len(keys))
	for _, key := range keys {
		identifiers = append(identifiers, types.ObjectIdentifier{Key: aws.String(key)})
	}
	return deleteIdentifiers(client, ctx, bucketName, identifiers)
}

func deleteObjectVersions(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	versionItems, ok := params["versions"].([]interface{})
	if !ok || len(versionItems) == 0 {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and versions are required."}
	}
	identifiers := make([]types.ObjectIdentifier, 0, len(versionItems))
	for _, item := range versionItems {
		version := asMap(item)
		identifiers = append(identifiers, types.ObjectIdentifier{
			Key:       aws.String(asString(version["key"])),
			VersionId: stringPtr(asString(version["versionId"])),
		})
	}
	return deleteIdentifiers(client, ctx, bucketName, identifiers)
}

func deleteIdentifiers(client *s3.Client, ctx context.Context, bucket string, identifiers []types.ObjectIdentifier) (map[string]interface{}, error) {
	completed := 0
	failures := make([]map[string]interface{}, 0)
	for start := 0; start < len(identifiers); start += 1000 {
		end := min(start+1000, len(identifiers))
		output, err := client.DeleteObjects(ctx, &s3.DeleteObjectsInput{
			Bucket: aws.String(bucket), Delete: &types.Delete{Objects: identifiers[start:end], Quiet: aws.Bool(false)},
		})
		if err != nil {
			for index, item := range identifiers[start:] {
				code, message := "unknown_outcome", "Delete was not confirmed: "+err.Error()
				if start+index >= end {
					code, message = "not_attempted", "Stopped after an unconfirmed delete batch."
				}
				failures = append(failures, map[string]interface{}{"target": aws.ToString(item.Key), "versionId": emptyToNil(aws.ToString(item.VersionId)), "code": code, "message": message})
			}
			break
		}
		completed += len(output.Deleted)
		for _, item := range output.Errors {
			failures = append(failures, map[string]interface{}{"target": aws.ToString(item.Key), "versionId": emptyToNil(aws.ToString(item.VersionId)), "code": nonEmpty(aws.ToString(item.Code), "unknown"), "message": nonEmpty(aws.ToString(item.Message), "Unknown delete error.")})
		}
	}
	return map[string]interface{}{"successCount": completed, "failureCount": len(failures), "failures": failures}, nil
}

// maxPartOutputLines caps how many per-part progress lines are appended to a
// transfer job's output; beyond this a single "omitted" line is added instead,
// keeping progress events bounded for large multipart transfers.
const maxPartOutputLines = 64

// transferConcurrency bounds parallel part transfers by the profile's
// connection pool size, capped at 8.
func transferConcurrency(p profile) int {
	limit := p.MaxPoolConnections
	if limit <= 0 || limit > 8 {
		limit = 8
	}
	return limit
}

func startUpload(params map[string]interface{}) (result map[string]interface{}, err error) {
	defer protectClientEncryptionResult(params, &result, &err)
	emitProgress := func(job map[string]interface{}) {
		if secrets := clientEncryptionSecrets(params); len(secrets) > 0 {
			job = redactEncryptionValues(redactEncryptionFields(job), secrets).(map[string]interface{})
		}
		reportTransfer(params, job)
	}
	ce, err := parseClientEncryption(params, true)
	if err != nil {
		return nil, err
	}
	p, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	ctx = transferContext(params, ctx)
	client, err = encryptedS3Client(params, p, client, false)
	if err != nil {
		return nil, err
	}

	prefix := asString(params["prefix"])
	filePaths := asStringSlice(params["filePaths"])
	objectKeyByPath := asStringMap(params["objectKeyByPath"])
	if len(filePaths) == 0 {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and file paths are required."}
	}
	thresholdBytes := int64(maxInt(asInt(params["multipartThresholdMiB"]), 1, 32)) * 1024 * 1024
	chunkBytes := int64(maxInt(asInt(params["multipartChunkMiB"]), 1, 8)) * 1024 * 1024
	if chunkBytes < 5*1024*1024 {
		chunkBytes = 5 * 1024 * 1024
	}
	if chunkBytes > 5*1024*1024*1024 {
		chunkBytes = 5 * 1024 * 1024 * 1024
	}
	totalBytes := int64(0)
	partsTotal := 0
	usesMultipart := false
	sources := make(map[string]os.FileInfo, len(filePaths))
	for _, filePath := range filePaths {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		info, statErr := os.Stat(filePath)
		if statErr != nil {
			return nil, statErr
		}
		storedSize := info.Size()
		if ce != nil {
			storedSize, err = ageObjectLength(ce.headerLength, info.Size())
			if err != nil {
				return nil, err
			}
		}
		if storedSize > 50000*1024*1024*1024 || (storedSize >= thresholdBytes && (storedSize+chunkBytes-1)/chunkBytes > 10000) {
			return nil, &sidecarError{Code: "invalid_config", Message: "Upload exceeds S3 object or 10,000-part limits; select a larger part size."}
		}
		sources[filePath] = info
		totalBytes += storedSize
		if storedSize >= thresholdBytes {
			usesMultipart = true
			partsTotal += int((storedSize + chunkBytes - 1) / chunkBytes)
		}
	}
	jobID := transferID(params, "upload")
	label := fmt.Sprintf("Upload %d file(s) to %s", len(filePaths), bucketName)
	outputLines := []string{fmt.Sprintf("Queued %d file(s) for upload to %s.", len(filePaths), bucketName)}
	bytesTransferred := int64(0)
	itemsCompleted := 0
	partsCompleted := 0
	partSize := interface{}(nil)
	partCount := interface{}(nil)
	partDone := interface{}(nil)
	if partsTotal > 0 {
		partSize = chunkBytes
		partCount = partsTotal
		partDone = 0
	}
	emitProgress(buildTransferJob(jobID, label, "upload", 0, "queued", bytesTransferred, totalBytes, transferStrategyLabel("upload", usesMultipart), filepath.Base(filePaths[0]), len(filePaths), itemsCompleted, partSize, partDone, partCount, true, false, true, append([]string{}, outputLines...)))
	for _, filePath := range filePaths {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		handle, openErr := os.Open(filePath)
		if openErr != nil {
			return nil, openErr
		}
		info, statErr := handle.Stat()
		if statErr != nil {
			handle.Close()
			return nil, statErr
		}
		if err = verifyUploadSource(handle, filePath, sources[filePath]); err != nil {
			handle.Close()
			return nil, err
		}
		fileSize := info.Size()
		var source io.ReaderAt = handle
		if ce != nil {
			reader, cipherErr := newAgeUploadReader(handle, func() error { return verifyUploadSource(handle, filePath, sources[filePath]) }, ce, info.Size())
			if cipherErr != nil {
				handle.Close()
				return nil, cipherErr
			}
			source = reader
			fileSize = reader.length
		}
		targetKey := filepath.Base(filePath)
		if mappedKey, ok := objectKeyByPath[filePath]; ok && strings.TrimSpace(mappedKey) != "" {
			targetKey = mappedKey
		}
		if prefix != "" {
			targetKey = prefix + targetKey
		}
		outputLines = append(outputLines, fmt.Sprintf("Uploading %s (%d bytes) to %s.", info.Name(), fileSize, targetKey))
		if fileSize >= thresholdBytes {
			createOutput, createErr := client.CreateMultipartUpload(context.WithoutCancel(ctx), &s3.CreateMultipartUploadInput{
				Bucket: aws.String(bucketName),
				Key:    aws.String(targetKey),
			})
			if createErr != nil {
				handle.Close()
				return nil, createErr
			}
			filePartCount := int((fileSize + chunkBytes - 1) / chunkBytes)
			completed := make([]types.CompletedPart, 0, filePartCount)
			fileName := info.Name()
			var (
				stateMu   sync.Mutex
				wg        sync.WaitGroup
				uploadErr error
			)
			workerCtx, cancelWorkers := context.WithCancel(ctx)
			sem := make(chan struct{}, transferConcurrency(p))
			for partIndex := 0; partIndex < filePartCount; partIndex++ {
				stateMu.Lock()
				failed := uploadErr != nil
				stateMu.Unlock()
				if failed || workerCtx.Err() != nil {
					break
				}
				sem <- struct{}{}
				wg.Add(1)
				go func(partIndex int) {
					defer wg.Done()
					defer func() { <-sem }()
					if workerCtx.Err() != nil {
						return
					}
					offset := int64(partIndex) * chunkBytes
					length := chunkBytes
					if offset+length > fileSize {
						length = fileSize - offset
					}
					partNumber := int32(partIndex + 1)
					partOutput, partErr := client.UploadPart(workerCtx, &s3.UploadPartInput{
						Bucket:        aws.String(bucketName),
						Key:           aws.String(targetKey),
						UploadId:      createOutput.UploadId,
						PartNumber:    aws.Int32(partNumber),
						Body:          io.NewSectionReader(source, offset, length),
						ContentLength: aws.Int64(length),
					})
					if partErr != nil {
						stateMu.Lock()
						if uploadErr == nil {
							uploadErr = partErr
						}
						stateMu.Unlock()
						cancelWorkers()
						return
					}
					stateMu.Lock()
					completed = append(completed, types.CompletedPart{
						ETag:       partOutput.ETag,
						PartNumber: aws.Int32(partNumber),
					})
					bytesTransferred += length
					partsCompleted++
					partDone = partsCompleted
					if partsCompleted <= maxPartOutputLines {
						outputLines = append(outputLines, fmt.Sprintf("Uploaded part %d for %s.", partNumber, fileName))
					} else if partsCompleted == maxPartOutputLines+1 {
						outputLines = append(outputLines, "... further part lines omitted.")
					}
					transferredSnapshot := bytesTransferred
					itemsSnapshot := itemsCompleted
					partDoneSnapshot := partDone
					linesSnapshot := append([]string{}, outputLines...)
					stateMu.Unlock()
					emitProgress(buildTransferJob(jobID, label, "upload", progressFraction(transferredSnapshot, totalBytes), "running", transferredSnapshot, totalBytes, transferStrategyLabel("upload", usesMultipart), fileName, len(filePaths), itemsSnapshot, partSize, partDoneSnapshot, partCount, true, false, true, linesSnapshot))
				}(partIndex)
			}
			wg.Wait()
			cancelWorkers()
			if uploadErr == nil {
				uploadErr = verifyUploadSource(handle, filePath, sources[filePath])
				if uploadErr == nil {
					uploadErr = ctx.Err()
				}
			}
			if uploadErr != nil {
				_, abortErr := client.AbortMultipartUpload(context.WithoutCancel(ctx), &s3.AbortMultipartUploadInput{
					Bucket:   aws.String(bucketName),
					Key:      aws.String(targetKey),
					UploadId: createOutput.UploadId,
				})
				if abortErr != nil && awsErrorCode(abortErr) != "NoSuchUpload" {
					markUnconfirmedTransfer(ctx)
				}
				handle.Close()
				return nil, uploadErr
			}
			sort.Slice(completed, func(i, j int) bool {
				return aws.ToInt32(completed[i].PartNumber) < aws.ToInt32(completed[j].PartNumber)
			})
			_, err = commitTransfer(ctx, func(commitCtx context.Context) (*s3.CompleteMultipartUploadOutput, error) {
				return client.CompleteMultipartUpload(commitCtx, &s3.CompleteMultipartUploadInput{
					Bucket:   aws.String(bucketName),
					Key:      aws.String(targetKey),
					UploadId: createOutput.UploadId,
					MultipartUpload: &types.CompletedMultipartUpload{
						Parts: completed,
					},
				})
			})
			if err != nil {
				_, _ = client.AbortMultipartUpload(context.WithoutCancel(ctx), &s3.AbortMultipartUploadInput{Bucket: aws.String(bucketName), Key: aws.String(targetKey), UploadId: createOutput.UploadId})
			}
		} else {
			var body io.Reader = handle
			var contentLength *int64
			if ce != nil {
				body = io.NewSectionReader(source, 0, fileSize)
				contentLength = aws.Int64(fileSize)
			}
			_, err = commitTransfer(ctx, func(commitCtx context.Context) (*s3.PutObjectOutput, error) {
				return client.PutObject(commitCtx, &s3.PutObjectInput{
					Bucket:        aws.String(bucketName),
					Key:           aws.String(targetKey),
					Body:          body,
					ContentLength: contentLength,
				})
			})
			bytesTransferred += fileSize
		}
		if err == nil {
			err = verifyUploadSource(handle, filePath, sources[filePath])
		}
		handle.Close()
		if err != nil {
			return nil, err
		}
		itemsCompleted++
		outputLines = append(outputLines, fmt.Sprintf("Finished uploading %s.", info.Name()))
		emitProgress(buildTransferJob(jobID, label, "upload", progressFraction(bytesTransferred, totalBytes), "running", bytesTransferred, totalBytes, transferStrategyLabel("upload", usesMultipart), info.Name(), len(filePaths), itemsCompleted, partSize, partDone, partCount, true, false, true, append([]string{}, outputLines...)))
	}
	outputLines = append(outputLines, fmt.Sprintf("Uploaded %d file(s) into %s.", len(filePaths), bucketName))
	return buildTransferJob(jobID, label, "upload", 1, "completed", bytesTransferred, totalBytes, transferStrategyLabel("upload", usesMultipart), filepath.Base(filePaths[len(filePaths)-1]), len(filePaths), itemsCompleted, partSize, partDone, partCount, false, false, false, outputLines), nil
}

func startDownload(params map[string]interface{}) (result map[string]interface{}, err error) {
	defer protectClientEncryptionResult(params, &result, &err)
	emitProgress := func(job map[string]interface{}) {
		if secrets := clientEncryptionSecrets(params); len(secrets) > 0 {
			job = redactEncryptionValues(redactEncryptionFields(job), secrets).(map[string]interface{})
		}
		reportTransfer(params, job)
	}
	ce, err := parseClientEncryption(params, false)
	if err != nil {
		return nil, err
	}
	p, bucketName, client, ctx, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	ctx = transferContext(params, ctx)
	client, err = encryptedS3Client(params, p, client, false)
	if err != nil {
		return nil, err
	}

	keys := asStringSlice(params["keys"])
	destinationPath := strings.TrimSpace(asString(params["destinationPath"]))
	if len(keys) == 0 || destinationPath == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket, keys, and destination path are required."}
	}
	thresholdBytes := int64(maxInt(asInt(params["multipartThresholdMiB"]), 1, 32)) * 1024 * 1024
	chunkBytes := int64(maxInt(asInt(params["multipartChunkMiB"]), 1, 8)) * 1024 * 1024
	if err = os.MkdirAll(destinationPath, 0o755); err != nil {
		return nil, err
	}
	totalBytes := int64(0)
	partsTotal := 0
	usesMultipart := false
	objectSizes := make(map[string]int64, len(keys))
	validators := make(map[string]string, len(keys))
	heads := make([]*s3.HeadObjectOutput, len(keys))
	preflight, stopPreflight := context.WithCancel(ctx)
	var headMu sync.Mutex
	var headErr error
	var headWorkers sync.WaitGroup
	nextHead := 0
	for worker := 0; worker < min(transferConcurrency(p), len(keys)); worker++ {
		headWorkers.Add(1)
		go func() {
			defer headWorkers.Done()
			for {
				headMu.Lock()
				index := nextHead
				if index >= len(keys) || headErr != nil {
					headMu.Unlock()
					return
				}
				nextHead++
				headMu.Unlock()
				head, failure := client.HeadObject(preflight, &s3.HeadObjectInput{Bucket: aws.String(bucketName), Key: aws.String(keys[index]), VersionId: stringPtr(asString(params["versionId"]))})
				if failure != nil {
					headMu.Lock()
					if headErr == nil {
						headErr = failure
						stopPreflight()
					}
					headMu.Unlock()
					return
				}
				heads[index] = head
			}
		}()
	}
	headWorkers.Wait()
	stopPreflight()
	if headErr != nil {
		return nil, headErr
	}
	for index, key := range keys {
		headOutput := heads[index]
		size := aws.ToInt64(headOutput.ContentLength)
		if ce != nil {
			if _, err = agePlaintextLength(ce.headerLength, size); err != nil {
				return nil, err
			}
		}
		objectSizes[key] = size
		validators[key] = aws.ToString(headOutput.ETag)
		totalBytes += size
		if size >= thresholdBytes {
			usesMultipart = true
			if ce != nil {
				plain, _ := agePlaintextLength(ce.headerLength, size)
				partsTotal += int(ageChunks(plain))
			} else {
				partsTotal += int((size + chunkBytes - 1) / chunkBytes)
			}
		}
	}
	jobID := transferID(params, "download")
	label := fmt.Sprintf("Download %d object(s) from %s", len(keys), bucketName)
	outputLines := []string{fmt.Sprintf("Queued %d object(s) for download to %s.", len(keys), destinationPath)}
	bytesTransferred := int64(0)
	itemsCompleted := 0
	partsCompleted := 0
	partSize := interface{}(nil)
	partCount := interface{}(nil)
	partDone := interface{}(nil)
	if partsTotal > 0 {
		partSize = chunkBytes
		if ce != nil {
			partSize = ageSealedChunkSize
		}
		partCount = partsTotal
		partDone = 0
	}
	destination, err := newDownloadDestination(destinationPath)
	if err != nil {
		return nil, err
	}
	progressGate := newTransferProgressGate(params)
	emitProgress(buildTransferJob(jobID, label, "download", 0, "queued", bytesTransferred, totalBytes, transferStrategyLabel("download", usesMultipart), keys[0], len(keys), itemsCompleted, partSize, partDone, partCount, true, false, true, append([]string{}, outputLines...)))
	for _, key := range keys {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		size := objectSizes[key]
		beforeObject := bytesTransferred
		handle, createErr := os.CreateTemp(destinationPath, ".odb-*.part")
		if createErr != nil {
			return nil, createErr
		}
		target := handle.Name()
		defer os.Remove(target)
		defer handle.Close()
		outputLines = append(outputLines, fmt.Sprintf("Downloading %s (%d bytes) to %s.", key, size, target))
		if ce != nil {
			var progressMu sync.Mutex
			workers := 1
			if size >= thresholdBytes {
				workers = transferConcurrency(p)
			}
			err = downloadAgePayload(ctx, handle, ce, size, workers, p.MaxAttempts, func(workerCtx context.Context, start, length int64) (io.ReadCloser, error) {
				output, getErr := client.GetObject(workerCtx, &s3.GetObjectInput{
					Bucket: aws.String(bucketName), Key: aws.String(key),
					VersionId: stringPtr(asString(params["versionId"])), IfMatch: optionalString(validators[key]),
					Range: aws.String(fmt.Sprintf("bytes=%d-%d", start, start+length-1)),
				})
				if getErr != nil {
					return nil, getErr
				}
				if aws.ToString(output.ContentRange) != fmt.Sprintf("bytes %d-%d/%d", start, start+length-1, size) {
					output.Body.Close()
					return nil, fmt.Errorf("download range mismatch")
				}
				if received := aws.ToString(output.ETag); received != "" && validators[key] != "" && received != validators[key] {
					output.Body.Close()
					return nil, fmt.Errorf("download source changed during range request")
				}
				return output.Body, nil
			}, func(copied int64, chunk bool) {
				progressMu.Lock()
				defer progressMu.Unlock()
				bytesTransferred += copied
				if size >= thresholdBytes && chunk {
					partsCompleted++
					partDone = partsCompleted
				}
				if progressGate.ready(false) {
					emitProgress(buildTransferJob(jobID, label, "download", progressFraction(bytesTransferred, totalBytes), "running", bytesTransferred, totalBytes, transferStrategyLabel("download", usesMultipart), key, len(keys), itemsCompleted, partSize, partDone, partCount, true, false, true, append([]string{}, outputLines...)))
				}
			})
			if err != nil {
				return nil, err
			}
		} else if size >= thresholdBytes {
			if err = handle.Truncate(size); err != nil {
				handle.Close()
				return nil, err
			}
			filePartCount := int((size + chunkBytes - 1) / chunkBytes)
			objectKey := key
			var (
				stateMu     sync.Mutex
				wg          sync.WaitGroup
				downloadErr error
			)
			workerCtx, cancelWorkers := context.WithCancel(ctx)
			sem := make(chan struct{}, transferConcurrency(p))
			for partIndex := 0; partIndex < filePartCount; partIndex++ {
				stateMu.Lock()
				failed := downloadErr != nil
				stateMu.Unlock()
				if failed || workerCtx.Err() != nil {
					break
				}
				sem <- struct{}{}
				wg.Add(1)
				go func(partIndex int) {
					defer wg.Done()
					defer func() { <-sem }()
					if workerCtx.Err() != nil {
						return
					}
					start := int64(partIndex) * chunkBytes
					end := start + chunkBytes - 1
					if end >= size {
						end = size - 1
					}
					recordFailure := func(failure error) {
						stateMu.Lock()
						if downloadErr == nil {
							downloadErr = failure
						}
						stateMu.Unlock()
						cancelWorkers()
					}
					rangeHeader := fmt.Sprintf("bytes=%d-%d", start, end)
					copied, readErr := downloadRangeWithRetry(workerCtx, handle, start, end-start+1, p.MaxAttempts, func() (io.ReadCloser, error) {
						output, getErr := client.GetObject(workerCtx, &s3.GetObjectInput{
							Bucket:    aws.String(bucketName),
							Key:       aws.String(objectKey),
							VersionId: stringPtr(asString(params["versionId"])),
							IfMatch:   optionalString(validators[objectKey]),
							Range:     aws.String(rangeHeader),
						})
						if getErr != nil {
							return nil, getErr
						}
						if aws.ToString(output.ContentRange) != fmt.Sprintf("bytes %d-%d/%d", start, end, size) {
							output.Body.Close()
							return nil, fmt.Errorf("download range mismatch")
						}
						if received := aws.ToString(output.ETag); received != "" && validators[objectKey] != "" && received != validators[objectKey] {
							output.Body.Close()
							return nil, fmt.Errorf("download source changed during range request")
						}
						return output.Body, nil
					})
					if readErr != nil {
						recordFailure(readErr)
						return
					}
					stateMu.Lock()
					bytesTransferred += copied
					partsCompleted++
					partDone = partsCompleted
					if partsCompleted <= maxPartOutputLines {
						outputLines = append(outputLines, fmt.Sprintf("Downloaded byte range %d-%d for %s.", start, end, objectKey))
					} else if partsCompleted == maxPartOutputLines+1 {
						outputLines = append(outputLines, "... further part lines omitted.")
					}
					transferredSnapshot := bytesTransferred
					itemsSnapshot := itemsCompleted
					partDoneSnapshot := partDone
					linesSnapshot := append([]string{}, outputLines...)
					stateMu.Unlock()
					emitProgress(buildTransferJob(jobID, label, "download", progressFraction(transferredSnapshot, totalBytes), "running", transferredSnapshot, totalBytes, transferStrategyLabel("download", usesMultipart), objectKey, len(keys), itemsSnapshot, partSize, partDoneSnapshot, partCount, true, false, true, linesSnapshot))
				}(partIndex)
			}
			wg.Wait()
			cancelWorkers()
			if downloadErr != nil {
				handle.Close()
				return nil, downloadErr
			}
		} else {
			output, getErr := client.GetObject(ctx, &s3.GetObjectInput{
				Bucket:    aws.String(bucketName),
				Key:       aws.String(key),
				VersionId: stringPtr(asString(params["versionId"])),
				IfMatch:   optionalString(validators[key]),
			})
			if getErr != nil {
				handle.Close()
				return nil, getErr
			}
			buffer := make([]byte, minInt64(chunkBytes, 1024*1024))
			for {
				readBytes, readErr := output.Body.Read(buffer)
				if readBytes > 0 {
					if _, writeErr := handle.Write(buffer[:readBytes]); writeErr != nil {
						output.Body.Close()
						handle.Close()
						return nil, writeErr
					}
					bytesTransferred += int64(readBytes)
					if progressGate.ready(false) {
						emitProgress(buildTransferJob(jobID, label, "download", progressFraction(bytesTransferred, totalBytes), "running", bytesTransferred, totalBytes, transferStrategyLabel("download", usesMultipart), key, len(keys), itemsCompleted, partSize, partDone, partCount, true, false, true, append([]string{}, outputLines...)))
					}
				}
				if errors.Is(readErr, io.EOF) {
					break
				}
				if readErr != nil {
					output.Body.Close()
					handle.Close()
					return nil, readErr
				}
			}
			output.Body.Close()
		}
		if bytesTransferred-beforeObject != size {
			return nil, fmt.Errorf("download length mismatch; partial file discarded")
		}
		if err = handle.Sync(); err != nil {
			return nil, err
		}
		if err = handle.Close(); err != nil {
			return nil, err
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		finalPath, publishErr := destination.publish(target, ce.downloadName(key), asString(params["conflictPolicy"]))
		if publishErr != nil {
			return nil, publishErr
		}
		os.Remove(target)
		publishedName := key
		if ce != nil {
			publishedName = filepath.Base(finalPath)
		}
		outputLines = append(outputLines, fmt.Sprintf("Saved %s to %s.", publishedName, finalPath))
		itemsCompleted++
		outputLines = append(outputLines, fmt.Sprintf("Finished downloading %s.", publishedName))
	}
	outputLines = append(outputLines, fmt.Sprintf("Downloaded %d object(s) into %s.", len(keys), destinationPath))
	return buildTransferJob(jobID, label, "download", 1, "completed", bytesTransferred, totalBytes, transferStrategyLabel("download", usesMultipart), keys[len(keys)-1], len(keys), itemsCompleted, partSize, partDone, partCount, false, false, false, outputLines), nil
}

func generatePresignedURL(params map[string]interface{}) (map[string]interface{}, error) {
	p, bucketName, client, _, err := bucketClient(params)
	if err != nil {
		return nil, err
	}
	encryption, err := parseRequestEncryption(params, p, false)
	if err != nil {
		return nil, err
	}
	if encryption.destination.customer() {
		return nil, &sidecarError{Code: "unsupported_feature", Message: "Customer-key encrypted objects require secret request headers and cannot be shared by URL."}
	}

	key := asString(params["key"])
	expiration := maxInt(asInt(params["expirationSeconds"]), 1, 3600)
	if key == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and object key are required to generate a presigned URL."}
	}
	presignClient := s3.NewPresignClient(client)
	output, err := presignClient.PresignGetObject(context.Background(), &s3.GetObjectInput{
		Bucket:    aws.String(bucketName),
		Key:       aws.String(key),
		VersionId: stringPtr(asString(params["versionId"])),
	}, func(options *s3.PresignOptions) {
		options.Expires = time.Duration(expiration) * time.Second
	})
	if err != nil {
		return nil, err
	}
	_ = p
	return map[string]interface{}{"url": output.URL}, nil
}

func buildTransferJob(jobID, label, direction string, progress float64, status string, bytesTransferred, totalBytes int64, strategyLabel, currentItemLabel string, itemCount, itemsCompleted int, partSize, partsCompleted, partsTotal interface{}, canPause, canResume, canCancel bool, outputLines []string) map[string]interface{} {
	return map[string]interface{}{
		"id":               jobID,
		"label":            label,
		"direction":        direction,
		"progress":         progress,
		"status":           status,
		"bytesTransferred": bytesTransferred,
		"totalBytes":       totalBytes,
		"strategyLabel":    emptyToNil(strategyLabel),
		"currentItemLabel": emptyToNil(currentItemLabel),
		"itemCount":        itemCount,
		"itemsCompleted":   itemsCompleted,
		"partSizeBytes":    partSize,
		"partsCompleted":   partsCompleted,
		"partsTotal":       partsTotal,
		"canPause":         false,
		"canResume":        false,
		"canCancel":        canCancel && (status == "queued" || status == "running"),
		"outputLines":      outputLines,
	}
}

func emitTransferEvent(job map[string]interface{}) {
	payload, err := json.Marshal(map[string]interface{}{
		"event": "transferProgress",
		"job":   redactEncryptionFields(job),
	})
	if err != nil {
		return
	}
	fmt.Println(string(payload))
}

func transferStrategyLabel(direction string, usesMultipart bool) string {
	if usesMultipart {
		return "Multipart " + direction
	}
	return "Single-part " + direction
}

func progressFraction(bytesTransferred, totalBytes int64) float64 {
	if totalBytes <= 0 {
		return 1
	}
	return float64(bytesTransferred) / float64(totalBytes)
}

func minInt64(left, right int64) int64 {
	if left < right {
		return left
	}
	return right
}

func toolState(label, lastStatus string, outputLines []string, exitCode int) map[string]interface{} {
	return map[string]interface{}{
		"label":       label,
		"running":     false,
		"lastStatus":  lastStatus,
		"jobId":       fmt.Sprintf("tool-%d", time.Now().UnixNano()),
		"cancellable": false,
		"outputLines": outputLines,
		"exitCode":    exitCode,
	}
}

func toolFailure(label string, err error) map[string]interface{} {
	message := "Unknown tool error."
	if err != nil {
		message = err.Error()
	}
	return toolState(label, message, []string{"Error: " + message}, 1)
}

func runPutTestData(params map[string]interface{}) (map[string]interface{}, error) {
	const label = "put-testdata"
	config := asMap(params["config"])
	bucketName := strings.TrimSpace(asString(config["bucketName"]))
	if bucketName == "" {
		return toolFailure(label, &sidecarError{Code: "invalid_config", Message: "Bucket name is required."}), nil
	}
	prefix := asString(config["prefix"])
	objectCount := max(asInt(config["objectCount"]), 0)
	versions := maxInt(asInt(config["versions"]), 1, 1)
	threads := maxInt(asInt(config["threads"]), 1, 1)
	if threads > 16 {
		threads = 16
	}
	sizeBytes := max(asInt(config["objectSizeBytes"]), 0)
	p, err := parseProfile(asMap(params["profile"]))
	if err != nil {
		return toolFailure(label, err), nil
	}

	encryption, err := parseRequestEncryption(params, p, false)
	if err != nil {
		return nil, err
	}
	// Azure's test-data tool was unsupported before object encryption. Keep the
	// default path unchanged; explicit Azure encryption opts into Put Blob writes.
	if isAzureProfile(p) && encryption.destination.mode == "" {
		return nil, azureUnsupported("runPutTestData")
	}

	var put func(string, []byte) error
	if isAzureProfile(p) {
		client, ctx, buildErr := buildAzureClient(p)
		if buildErr != nil {
			return toolFailure(label, buildErr), nil
		}
		ctx = context.WithValue(ctx, azureEncryptionContextKey{}, encryption.destination)
		put = func(key string, payload []byte) error {
			return client.putBlob(ctx, bucketName, key, payload, map[string]string{"Content-Type": "application/octet-stream"})
		}
	} else {
		client, ctx, buildErr := buildClient(p)
		if buildErr != nil {
			return toolFailure(label, buildErr), nil
		}
		client = s3ClientWithEncryption(client, encryption, false)
		put = func(key string, payload []byte) error {
			_, putErr := client.PutObject(ctx, &s3.PutObjectInput{Bucket: aws.String(bucketName), Key: aws.String(key), Body: bytes.NewReader(payload), ContentType: aws.String("application/octet-stream")})
			return putErr
		}
	}

	payload := bytes.Repeat([]byte{'A'}, sizeBytes)
	started := time.Now()
	var (
		wg           sync.WaitGroup
		countMu      sync.Mutex
		putCount     int
		failureCount int
		firstFailure error
	)
	sem := make(chan struct{}, threads)
	for objectIndex := 0; objectIndex < objectCount; objectIndex++ {
		sem <- struct{}{}
		wg.Add(1)
		go func(objectIndex int) {
			defer wg.Done()
			defer func() { <-sem }()
			key := fmt.Sprintf("%stestdata-%06d.bin", prefix, objectIndex)
			for versionIndex := 0; versionIndex < versions; versionIndex++ {
				putErr := put(key, payload)
				countMu.Lock()
				if putErr != nil {
					failureCount++
					if firstFailure == nil {
						firstFailure = putErr
					}
				} else {
					putCount++
				}
				countMu.Unlock()
			}
		}(objectIndex)
	}
	wg.Wait()
	duration := time.Since(started)
	outputLines := []string{
		fmt.Sprintf("Bucket: %s", bucketName),
		fmt.Sprintf("Prefix: %s", prefix),
		fmt.Sprintf("Threads: %d", threads),
		fmt.Sprintf("Objects: %d (%d version(s) each, %d bytes)", objectCount, versions, sizeBytes),
		fmt.Sprintf("Puts completed: %d", putCount),
		fmt.Sprintf("Failures: %d", failureCount),
		fmt.Sprintf("Duration: %s", duration.Round(time.Millisecond)),
	}
	if firstFailure != nil {
		outputLines = append(outputLines, fmt.Sprintf("First error: %s", firstFailure.Error()))
		return toolState(label, fmt.Sprintf("Completed with %d failure(s) writing test data to %s.", failureCount, bucketName), outputLines, 1), nil
	}
	return toolState(label, fmt.Sprintf("Created %d object(s) with %d version(s) each in %s.", objectCount, versions, bucketName), outputLines, 0), nil
}

func runDeleteAll(params map[string]interface{}) map[string]interface{} {
	return deleteAllAdvanced(params)
}

func cancelToolExecution(params map[string]interface{}) map[string]interface{} {
	jobID := strings.TrimSpace(asString(params["jobId"]))
	return map[string]interface{}{
		"label":       nonEmpty(jobID, "tool"),
		"running":     false,
		"lastStatus":  fmt.Sprintf("Cancelled tool execution %s.", jobID),
		"jobId":       jobID,
		"cancellable": false,
		"outputLines": []string{fmt.Sprintf("Tool execution %s cancelled.", jobID)},
		"exitCode":    130,
	}
}

func runtimeDir() string {
	path := filepath.Join(os.TempDir(), "object-data-browser-go-engine")
	_ = os.MkdirAll(path, 0o700)
	_ = os.Chmod(path, 0o700)
	return path
}

func benchmarkStatePath(runID string) string {
	return filepath.Join(runtimeDir(), "benchmark-"+runID+".json")
}

func benchmarkRatios(workloadType string) []struct {
	name  string
	ratio int
} {
	switch workloadType {
	case "write-heavy":
		return []struct {
			name  string
			ratio int
		}{
			{name: "PUT", ratio: 60},
			{name: "GET", ratio: 30},
			{name: "DELETE", ratio: 10},
		}
	case "read-heavy":
		return []struct {
			name  string
			ratio int
		}{
			{name: "PUT", ratio: 25},
			{name: "GET", ratio: 65},
			{name: "DELETE", ratio: 10},
		}
	case "delete":
		return []struct {
			name  string
			ratio int
		}{
			{name: "PUT", ratio: 0},
			{name: "GET", ratio: 0},
			{name: "DELETE", ratio: 100},
		}
	default:
		return []struct {
			name  string
			ratio int
		}{
			{name: "PUT", ratio: 34},
			{name: "GET", ratio: 33},
			{name: "DELETE", ratio: 33},
		}
	}
}

func benchmarkOperationForIndex(config map[string]interface{}, index int) string {
	mode := asString(config["workloadType"])
	if mode == "write-only" {
		return "PUT"
	}
	if mode == "read-only" {
		return "GET"
	}
	ratios := benchmarkRatios(mode)
	if mode == "custom" {
		ratios[0].ratio = max(0, asInt(config["writePercent"]))
		ratios[1].ratio = max(0, asInt(config["readPercent"]))
		ratios[2].ratio = max(0, asInt(config["deletePercent"]))
	}
	total := 0
	for _, ratio := range ratios {
		total += ratio.ratio
	}
	if total <= 0 {
		return "PUT"
	}
	slot := index % total
	cumulative := 0
	for _, ratio := range ratios {
		cumulative += ratio.ratio
		if slot < cumulative {
			return ratio.name
		}
	}
	return "PUT"
}

func benchmarkProfile(profilePayload, config map[string]interface{}) (profile, error) {
	merged := map[string]interface{}{}
	for key, value := range profilePayload {
		merged[key] = value
	}
	merged["connectTimeoutSeconds"] = maxInt(asInt(config["connectTimeoutSeconds"]), 1, asInt(profilePayload["connectTimeoutSeconds"]))
	merged["readTimeoutSeconds"] = maxInt(asInt(config["readTimeoutSeconds"]), 1, asInt(profilePayload["readTimeoutSeconds"]))
	merged["maxAttempts"] = maxInt(asInt(config["maxAttempts"]), 1, asInt(profilePayload["maxAttempts"]))
	merged["maxConcurrentRequests"] = maxInt(asInt(config["maxPoolConnections"]), 1, asInt(profilePayload["maxConcurrentRequests"]))
	return parseProfile(merged)
}

func appendBenchmarkLog(state map[string]interface{}, line string) {
	log := asStringSlice(state["liveLog"])
	log = append(log, line)
	if len(log) > 60 {
		log = log[len(log)-60:]
	}
	state["liveLog"] = log
}

func benchmarkSizeList(config map[string]interface{}) []int {
	items := asInterfaceSlice(config["objectSizes"])
	if len(items) == 0 {
		return []int{4096}
	}
	sizes := make([]int, 0, len(items))
	for _, item := range items {
		size := asInt(item)
		if size > 0 {
			sizes = append(sizes, size)
		}
	}
	if len(sizes) == 0 {
		return []int{4096}
	}
	return sizes
}

// benchmarkConfigWithRunDir redirects output artifacts into a per-run folder
// named after the run id so repeated Start presses never overwrite an earlier
// run's results.
func benchmarkConfigWithRunDir(config map[string]interface{}, runID string) map[string]interface{} {
	updated := map[string]interface{}{}
	for key, value := range config {
		updated[key] = value
	}
	defaults := map[string]string{
		"csvOutputPath":  "benchmark-results.csv",
		"jsonOutputPath": "benchmark-results.json",
		"logFilePath":    "benchmark.log",
	}
	for key, defaultName := range defaults {
		raw := strings.TrimSpace(asString(updated[key]))
		if raw == "" {
			raw = defaultName
		}
		dir := filepath.Dir(raw)
		if filepath.Base(dir) != runID {
			updated[key] = filepath.Join(dir, runID, filepath.Base(raw))
		}
	}
	return updated
}

func benchmarkBasePrefix(config map[string]interface{}, runID string) string {
	prefix := strings.TrimSpace(asString(config["prefix"]))
	if prefix != "" && !strings.HasSuffix(prefix, "/") {
		prefix += "/"
	}
	return prefix + runID + "/"
}

func benchmarkPayload(runID, key string, size int, randomData bool) []byte {
	if size <= 0 {
		return []byte{}
	}
	if !randomData {
		return bytes.Repeat([]byte("A"), size)
	}
	seed := []byte(runID + ":" + key + fmt.Sprintf(":%d", size))
	if len(seed) == 0 {
		seed = []byte("s3-benchmark")
	}
	patternLength := len(seed) * 8
	if patternLength < 64 {
		patternLength = 64
	}
	if patternLength > 4096 {
		patternLength = 4096
	}
	pattern := make([]byte, patternLength)
	for index := range pattern {
		pattern[index] = byte((int(seed[index%len(seed)]) + (index * 17)) % 256)
	}
	repeats := (size / len(pattern)) + 1
	return bytes.Repeat(pattern, repeats)[:size]
}

func isMissingBenchmarkKeyErr(err error) bool {
	var sideErr *sidecarError
	if errors.As(err, &sideErr) && sideErr.Code == "not_found" {
		return true
	}
	code := awsErrorCode(err)
	message := strings.ToLower(err.Error())
	return code == "NoSuchKey" || code == "NotFound" || code == "404" || strings.Contains(message, "does not exist")
}

func benchmarkOperationCount(record map[string]interface{}) int {
	return maxInt(asInt(record["operationCount"]), 1, 1)
}

func benchmarkTimelineLabel(elapsedSeconds float64) string {
	if elapsedSeconds >= 100 {
		return fmt.Sprintf("%.0fs", elapsedSeconds)
	}
	if elapsedSeconds >= 10 {
		return fmt.Sprintf("%.1fs", elapsedSeconds)
	}
	return fmt.Sprintf("%.2fs", elapsedSeconds)
}

func benchmarkDeleteMode(config map[string]interface{}) string {
	if asString(config["deleteMode"]) == "multi-object-post" {
		return "multi-object-post"
	}
	return "single"
}

func benchmarkDeleteBatchSize(config map[string]interface{}, activeCount int) int {
	if benchmarkDeleteMode(config) != "multi-object-post" {
		return 1
	}
	size := maxInt(asInt(config["concurrentThreads"]), 2, 1)
	if size > 1000 {
		size = 1000
	}
	if size > activeCount {
		size = activeCount
	}
	if size < 1 {
		size = 1
	}
	return size
}

func benchmarkPercentile(values []float64, percentile float64) float64 {
	if len(values) == 0 {
		return 0
	}
	sortedValues := append([]float64(nil), values...)
	sort.Float64s(sortedValues)
	return benchmarkPercentileSorted(sortedValues, percentile)
}

func benchmarkPercentileSorted(sortedValues []float64, percentile float64) float64 {
	if len(sortedValues) == 0 {
		return 0
	}
	if len(sortedValues) == 1 {
		return sortedValues[0]
	}
	rank := (float64(len(sortedValues)-1) * percentile) / 100
	lower := int(rank)
	upper := lower + 1
	if upper >= len(sortedValues) {
		upper = len(sortedValues) - 1
	}
	weight := rank - float64(lower)
	return sortedValues[lower] + ((sortedValues[upper] - sortedValues[lower]) * weight)
}

func benchmarkLatencyPercentiles(values []float64) map[string]interface{} {
	sortedValues := append([]float64(nil), values...)
	sort.Float64s(sortedValues)
	return map[string]interface{}{
		"p50":  roundFloat(benchmarkPercentileSorted(sortedValues, 50)),
		"p75":  roundFloat(benchmarkPercentileSorted(sortedValues, 75)),
		"p90":  roundFloat(benchmarkPercentileSorted(sortedValues, 90)),
		"p95":  roundFloat(benchmarkPercentileSorted(sortedValues, 95)),
		"p99":  roundFloat(benchmarkPercentileSorted(sortedValues, 99)),
		"p999": roundFloat(benchmarkPercentileSorted(sortedValues, 99.9)),
	}
}

// Old recovery files contain only a one-second bucket. Keep that coarse endpoint
// explicit rather than inventing evenly spaced subsecond completion timestamps.
func benchmarkRecordElapsed(record map[string]interface{}) (float64, string) {
	if value, present := record["elapsedMs"]; present && value != nil {
		elapsed := asFloat(value)
		if elapsed >= 0 && !math.IsNaN(elapsed) && !math.IsInf(elapsed, 0) {
			source := asString(record["timingSource"])
			if source == "" {
				source = "recorded-elapsed"
			}
			return elapsed, source
		}
	}
	return float64(max(asInt(record["second"]), 1)) * 1000, "legacy-coarse"
}

func benchmarkSummaryFromState(state map[string]interface{}) map[string]interface{} {
	history := asMapSlice(state["history"])
	cumulative := benchmarkCumulativeMetrics(state)
	operationsByType := maps.Clone(asMap(cumulative["operationsByType"]))
	checksumStats := maps.Clone(asMap(cumulative["checksumStats"]))
	latencies := make([]float64, 0, len(history))
	windows := map[int][]map[string]interface{}{}
	sizeLatency := map[int][]float64{}
	for _, record := range history {
		latency := asFloat(record["latencyMs"])
		latencies = append(latencies, latency)
		second := max(asInt(record["second"]), 1)
		windows[second] = append(windows[second], record)
		sizeBytes := asInt(record["sizeBytes"])
		if sizeBytes > 0 {
			sizeLatency[sizeBytes] = append(sizeLatency[sizeBytes], latency)
		}
	}
	windowKeys := make([]int, 0, len(windows))
	for second := range windows {
		windowKeys = append(windowKeys, second)
	}
	sort.Ints(windowKeys)
	throughputSeries := make([]map[string]interface{}, 0, len(windowKeys))
	totalOps := asInt(cumulative["operationCount"])
	totalBytes := asInt(cumulative["bytesTransferred"])
	peakOps := 0.0
	peakBytes := 0.0
	activeElapsed := math.Max(asFloat(state["activeElapsedSeconds"]), 0)
	for _, second := range windowKeys {
		records := windows[second]
		perOperation := map[string]interface{}{}
		windowLatencies := make([]float64, 0, len(records))
		windowBytes := 0
		windowOps := 0
		for _, record := range records {
			count := benchmarkOperationCount(record)
			operation := strings.ToUpper(asString(record["operation"]))
			perOperation[operation] = asInt(perOperation[operation]) + count
			windowLatencies = append(windowLatencies, asFloat(record["latencyMs"]))
			windowBytes += asInt(record["bytesTransferred"])
			windowOps += count
		}
		sort.Float64s(windowLatencies)
		windowSeconds := math.Min(1.0, math.Max(activeElapsed-float64(second-1), 0))
		opsPerSecond, bytesPerSecond := 0.0, 0.0
		if windowSeconds > 0 {
			opsPerSecond = float64(windowOps) / windowSeconds
			bytesPerSecond = float64(windowBytes) / windowSeconds
		}
		if opsPerSecond > peakOps {
			peakOps = opsPerSecond
		}
		if bytesPerSecond > peakBytes {
			peakBytes = bytesPerSecond
		}
		throughputSeries = append(throughputSeries, map[string]interface{}{
			"second":           second,
			"label":            fmt.Sprintf("%ds", second),
			"opsPerSecond":     roundFloat(opsPerSecond),
			"bytesPerSecond":   roundFloat(bytesPerSecond),
			"windowSeconds":    windowSeconds,
			"operationCount":   windowOps,
			"bytesTransferred": windowBytes,
			"averageLatencyMs": roundFloat(meanFloat(windowLatencies)),
			"p95LatencyMs":     roundFloat(benchmarkPercentileSorted(windowLatencies, 95)),
			"operations":       perOperation,
		})
	}
	latencyTimeline := make([]map[string]interface{}, 0, len(history))
	for index, record := range history {
		second := max(asInt(record["second"]), 1)
		elapsedMs, timingSource := benchmarkRecordElapsed(record)
		latencyTimeline = append(latencyTimeline, map[string]interface{}{
			"sequence":         asInt(cumulative["recordCount"]) - len(history) + index + 1,
			"operation":        strings.ToUpper(asString(record["operation"])),
			"second":           second,
			"elapsedMs":        elapsedMs,
			"timestamp":        record["timestamp"],
			"timingSource":     timingSource,
			"label":            benchmarkTimelineLabel(elapsedMs / 1000),
			"latencyMs":        roundFloat(asFloat(record["latencyMs"])),
			"sizeBytes":        asInt(record["sizeBytes"]),
			"bytesTransferred": asInt(record["bytesTransferred"]),
			"operationCount":   benchmarkOperationCount(record),
			"success":          asBool(record["success"]) || record["success"] == nil,
			"key":              asString(record["key"]),
		})
	}
	sizeKeys := make([]int, 0, len(sizeLatency))
	for sizeBytes := range sizeLatency {
		sizeKeys = append(sizeKeys, sizeBytes)
	}
	sort.Ints(sizeKeys)
	sizeLatencyBuckets := make([]map[string]interface{}, 0, len(sizeKeys))
	for _, sizeBytes := range sizeKeys {
		values := sizeLatency[sizeBytes]
		sort.Float64s(values)
		sizeLatencyBuckets = append(sizeLatencyBuckets, map[string]interface{}{
			"sizeBytes":    sizeBytes,
			"count":        len(values),
			"avgLatencyMs": roundFloat(meanFloat(values)),
			"p50LatencyMs": roundFloat(benchmarkPercentileSorted(values, 50)),
			"p95LatencyMs": roundFloat(benchmarkPercentileSorted(values, 95)),
			"p99LatencyMs": roundFloat(benchmarkPercentileSorted(values, 99)),
		})
	}
	sizes := benchmarkSizeList(asMap(state["config"]))
	averageObjectSize := 0
	for _, size := range sizes {
		averageObjectSize += size
	}
	if len(sizes) > 0 {
		averageObjectSize /= len(sizes)
	}
	averageOps, averageBytes := 0.0, 0.0
	if activeElapsed > 0 {
		averageOps = float64(totalOps) / activeElapsed
		averageBytes = float64(totalBytes) / activeElapsed
	}
	return map[string]interface{}{
		"totalOperations":       totalOps,
		"totalBytesTransferred": totalBytes,
		"operationsByType":      operationsByType,
		"latencyPercentilesMs":  benchmarkLatencyPercentiles(latencies),
		"throughputSeries":      throughputSeries,
		"latencyTimeline":       latencyTimeline,
		"sizeLatencyBuckets":    sizeLatencyBuckets,
		"checksumStats":         checksumStats,
		"detailMetrics": map[string]interface{}{
			"sampleCount":            len(throughputSeries),
			"historyLimit":           benchmarkHistoryLimit,
			"retainedHistoryCount":   len(history),
			"totalHistoryCount":      asInt(cumulative["recordCount"]),
			"historyTruncated":       asInt(cumulative["recordCount"]) > len(history),
			"latencyPercentileScope": "recent retained history",
			"peakThroughputScope":    "recent retained completion windows",
			"sampleWindowSeconds":    1,
			"activeElapsedSeconds":   activeElapsed,
			"throughputBasis":        "completed operations and transferred bytes per active second",
			"averageOpsPerSecond":    roundFloat(averageOps),
			"peakOpsPerSecond":       roundFloat(peakOps),
			"averageBytesPerSecond":  roundFloat(averageBytes),
			"peakBytesPerSecond":     roundFloat(peakBytes),
			"averageObjectSizeBytes": averageObjectSize,
			"checksumValidated":      asInt(checksumStats["validated_success"]),
			"errorCount":             asInt(state["errorCount"]),
			"retryCount":             asInt(state["retryCount"]),
			"errorCountMeaning":      "Failed logical storage operations and checksum mismatches.",
			"retryCountMeaning":      "Additional HTTP attempts within a logical storage operation.",
			"runMode":                asString(asMap(state["config"])["testMode"]),
			"workloadType":           asString(asMap(state["config"])["workloadType"]),
		},
	}
}

func readBenchmarkState(runID string) (map[string]interface{}, error) {
	data, err := os.ReadFile(benchmarkStatePath(runID))
	if err != nil {
		return nil, &sidecarError{Code: "invalid_config", Message: fmt.Sprintf("Benchmark run %s was not found.", runID)}
	}
	var state map[string]interface{}
	if err = json.Unmarshal(data, &state); err != nil {
		return nil, err
	}
	sanitized := false
	if history := asMapSlice(state["history"]); len(history) > benchmarkHistoryLimit {
		benchmarkCumulativeMetrics(state)
		// Upgrade old unbounded recovery files only after preserving the full CSV.
		csvErr := flushBenchmarkCSV(state)
		closeBenchmarkCSV(state)
		if csvErr != nil {
			return nil, csvErr
		}
		state["history"] = append([]map[string]interface{}(nil), history[len(history)-benchmarkHistoryLimit:]...)
		sanitized = true
	}
	for key := range state {
		if key == "profile" || strings.HasPrefix(key, "_benchmark") {
			delete(state, key)
			sanitized = true
		}
	}
	if sanitized {
		if err = writeBenchmarkState(state); err != nil {
			return nil, err
		}
	}
	return state, nil
}

func writeBenchmarkState(state map[string]interface{}) error {
	_, err := writeBenchmarkSafeState(asString(state["id"]), benchmarkSafeState(state))
	return err
}

func writeBenchmarkSafeState(runID string, safe map[string]interface{}) ([]byte, error) {
	data, err := json.Marshal(safe)
	if err != nil {
		return nil, err
	}
	path := benchmarkStatePath(runID)
	temp, err := os.CreateTemp(runtimeDir(), ".benchmark-*.tmp")
	if err != nil {
		return nil, err
	}
	defer os.Remove(temp.Name())
	if _, err = temp.Write(data); err != nil {
		temp.Close()
		return nil, err
	}
	if err = temp.Close(); err != nil {
		return nil, err
	}
	return data, os.Rename(temp.Name(), path)
}

func refreshBenchmarkSnapshot(state map[string]interface{}) {
	state["resultSummary"] = benchmarkSummaryFromState(state)
	cumulative := benchmarkCumulativeMetrics(state)
	state["averageLatencyMs"] = 0.0
	if count := asInt(cumulative["recordCount"]); count > 0 {
		state["averageLatencyMs"] = roundFloat(asFloat(cumulative["latencySumMs"]) / float64(count))
	}
	details := asMap(asMap(state["resultSummary"])["detailMetrics"])
	state["throughputOpsPerSecond"] = asFloat(details["averageOpsPerSecond"])
	state["throughputBytesPerSecond"] = asFloat(details["averageBytesPerSecond"])
	state["throughputBasis"] = "active-run-average"
}

func materializeBenchmarkState(state map[string]interface{}) (map[string]interface{}, error) {
	status := asString(state["status"])
	if status == "paused" || status == "completed" || status == "stopped" || status == "failed" {
		return state, nil
	}
	config := asMap(state["config"])
	advanceBenchmarkClock(state)
	activeElapsed := asFloat(state["activeElapsedSeconds"])
	if asBool(config["debugMode"]) {
		emitStructuredLog(
			"DEBUG",
			"BenchmarkTrace",
			fmt.Sprintf(
				"Benchmark tick status=%s elapsed=%.2fs processed=%d",
				asString(state["status"]),
				activeElapsed,
				asInt(state["processedCount"]),
			),
			"debug",
		)
	}
	durationSeconds := maxInt(asInt(config["durationSeconds"]), 1, 60)
	operationCount := maxInt(asInt(config["operationCount"]), 1, 1000)
	threads := maxInt(asInt(config["concurrentThreads"]), 1, 1)
	if threads > 64 {
		threads = 64
	}
	if pool := asInt(config["maxPoolConnections"]); pool > 0 && pool < threads {
		threads = pool
	}
	processedCount := asInt(state["processedCount"])
	durationComplete := asString(config["testMode"]) != "operation-count" && activeElapsed >= float64(durationSeconds)
	operationComplete := asString(config["testMode"]) == "operation-count" && processedCount >= operationCount
	owner, _ := state["_benchmarkOwner"].(*benchmarkOwner)
	// When running under a benchmark owner, execute continuously across worker
	// slots without waiting for a barrier after every threads-sized group.
	// Direct callers (tests without an owner) keep single-batch stepping.
	batchSize := threads
	if owner != nil {
		batchSize = 0
	} else {
		if batchSize > 64 {
			batchSize = 64
		}
		if asString(config["testMode"]) == "operation-count" && batchSize > operationCount-processedCount {
			batchSize = operationCount - processedCount
		}
	}
	shouldRun := !durationComplete && !operationComplete && (owner == nil || !owner.hasPendingControl())
	if shouldRun && (owner != nil || batchSize > 0) {
		payloads, ok := state["_benchmarkPayloadStore"].(*benchmarkPayloadStore)
		if !ok {
			var storeErr error
			payloads, storeErr = newBenchmarkPayloadStore(config)
			if storeErr != nil {
				return nil, storeErr
			}
			state["_benchmarkPayloadStore"] = payloads
		}
		counters, ok := state["_benchmarkCounters"].(*benchmarkCounters)
		if !ok {
			counters = &benchmarkCounters{}
			counters.retries.Store(int64(asInt(state["retryCount"])))
			state["_benchmarkCounters"] = counters
		}
		executor, _ := state["_benchmarkExecutor"].(*benchmarkExecutor)
		if executor == nil || owner == nil {
			p, profileErr := benchmarkProfile(asMap(state["profile"]), config)
			if profileErr != nil {
				return nil, profileErr
			}
			var executorErr error
			executor, executorErr = buildBenchmarkExecutor(p, asString(config["bucketName"]), counters)
			if executorErr != nil {
				return nil, executorErr
			}
			executor.payloads = payloads
			if owner != nil {
				state["_benchmarkExecutor"] = executor
			}
		} else {
			executor.payloads = payloads
		}
		if batchErr := runBenchmarkWorkerPool(state, executor, config, batchSize, threads, operationCount, durationSeconds, owner, counters); batchErr != nil {
			advanceBenchmarkClock(state)
			mapped := mapError(batchErr)
			state["status"] = "failed"
			state["completedAt"] = serializeTimePtr(time.Now().UTC())
			appendBenchmarkLog(state, "Benchmark failed: "+asString(mapped["message"]))
		}
		state["retryCount"] = int(counters.retries.Load())
	}
	// Keep scheduling and counters current without rebuilding the complete
	// history and rewriting every artifact after each worker batch.
	advanceBenchmarkClock(state)
	if asString(state["status"]) == "running" {
		completed := false
		if asString(config["testMode"]) == "operation-count" {
			completed = asInt(state["processedCount"]) >= operationCount
		} else {
			completed = asFloat(state["activeElapsedSeconds"]) >= float64(durationSeconds)
		}
		if completed {
			state["status"] = "completed"
			state["completedAt"] = serializeTimePtr(time.Now().UTC())
			appendBenchmarkLog(state, fmt.Sprintf("Benchmark completed after %d request(s).", asInt(state["processedCount"])))
		}
	}
	if err := checkpointBenchmarkState(state, asString(state["status"]) != "running"); err != nil {
		return nil, err
	}
	return state, nil
}

func startBenchmark(params map[string]interface{}) (map[string]interface{}, error) {
	config := asMap(params["config"])
	payloads, err := newBenchmarkPayloadStore(config)
	if err != nil {
		return nil, err
	}
	profilePayload := asMap(params["profile"])
	if len(profilePayload) == 0 {
		return nil, &sidecarError{Code: "invalid_config", Message: "Profile configuration is required for benchmark runs."}
	}
	runID := fmt.Sprintf("bench-%d", time.Now().UnixNano())
	config = benchmarkConfigWithRunDir(config, runID)
	state := map[string]interface{}{
		"_benchmarkPayloadStore": payloads,
		"id":                     runID,
		"profile":                profilePayload,
		"config":                 config,
		"status":                 "running",
		"processedCount":         0,
		"startedAt":              serializeTimePtr(time.Now().UTC()),
		"completedAt":            nil,
		"lastUpdatedAt":          serializeTimePtr(time.Now().UTC()),
		"activeElapsedSeconds":   0.0,
		"averageLatencyMs":       0,
		"throughputOpsPerSecond": 0,
		"liveLog":                []string{"Benchmark scheduled."},
		"resultSummary":          nil,
		"history":                []map[string]interface{}{},
		"activeObjects":          []map[string]interface{}{},
		"nextObjectIndex":        0,
		"nextActiveIndex":        0,
		"nextSizeIndex":          0,
		"benchmarkPrefix":        benchmarkBasePrefix(config, runID),
	}
	appendBenchmarkLog(state, fmt.Sprintf("Benchmark target bucket: %s via %s.", asString(config["bucketName"]), redactedEndpoint(asString(profilePayload["endpointUrl"]))))
	if err := checkpointBenchmarkState(state, true); err != nil {
		return nil, err
	}
	return registerBenchmarkOwner(state), nil
}

func getBenchmarkStatus(params map[string]interface{}) (map[string]interface{}, error) {
	return benchmarkOwnedControl(params, "status")
}
func pauseBenchmark(params map[string]interface{}) (map[string]interface{}, error) {
	return benchmarkOwnedControl(params, "paused")
}
func resumeBenchmark(params map[string]interface{}) (map[string]interface{}, error) {
	return benchmarkOwnedControl(params, "running")
}
func stopBenchmark(params map[string]interface{}) (map[string]interface{}, error) {
	return benchmarkOwnedControl(params, "stopped")
}

func exportBenchmarkResults(params map[string]interface{}) (map[string]interface{}, error) {
	state, err := benchmarkOwnedControl(params, "export")
	if err != nil {
		return nil, err
	}
	config := asMap(state["config"])
	formatName := strings.ToLower(strings.TrimSpace(asString(params["format"])))
	if formatName == "" {
		formatName = "csv"
	}
	path := asString(config["csvOutputPath"])
	if formatName == "json" {
		path = asString(config["jsonOutputPath"])
	}
	return map[string]interface{}{
		"format":  formatName,
		"path":    path,
		"summary": state["resultSummary"],
	}, nil
}

type benchmarkExecutor struct {
	payloads          *benchmarkPayloadStore
	putReader         func(key string, payload io.ReadSeeker, size int64) error
	putReaderWithHash func(key string, payload io.ReadSeeker, size int64, sha256Hex string) error
	getReader         func(key string) (io.ReadCloser, error)
	put               func(key string, payload []byte) error
	get               func(key string) ([]byte, error)
	deleteOne         func(key string) error
	deleteBatch       func(keys []string) (deleted map[string]bool, missing map[string]bool, fatalErrors []string, err error)
}

func buildBenchmarkExecutor(p profile, bucketName string, counters *benchmarkCounters) (*benchmarkExecutor, error) {
	if isAzureProfile(p) {
		return buildAzureBenchmarkExecutor(p, bucketName, counters)
	}
	return buildS3BenchmarkExecutor(p, bucketName, counters)
}

func buildS3BenchmarkExecutor(p profile, bucketName string, counters *benchmarkCounters) (*benchmarkExecutor, error) {
	client, ctx, err := buildClient(p)
	if err != nil {
		return nil, err
	}
	bucketPtr := aws.String(bucketName)
	putWithHash := func(key string, payload io.ReadSeeker, size int64, sha256Hex string) error {
		reqCtx := benchmarkRequestContext(ctx, counters)
		if sha256Hex != "" {
			reqCtx = benchmarkPayloadHashContext(reqCtx, sha256Hex)
		}
		_, putErr := client.PutObject(reqCtx, &s3.PutObjectInput{
			Bucket:        bucketPtr,
			Key:           aws.String(key),
			Body:          payload,
			ContentLength: aws.Int64(size),
		})
		return putErr
	}
	return &benchmarkExecutor{
		putReader: func(key string, payload io.ReadSeeker, size int64) error {
			return putWithHash(key, payload, size, "")
		},
		putReaderWithHash: putWithHash,
		getReader: func(key string) (io.ReadCloser, error) {
			output, getErr := client.GetObject(benchmarkRequestContext(ctx, counters), &s3.GetObjectInput{
				Bucket: aws.String(bucketName),
				Key:    aws.String(key),
			})
			if getErr != nil {
				return nil, getErr
			}
			return output.Body, nil
		},
		deleteOne: func(key string) error {
			_, deleteErr := client.DeleteObject(benchmarkRequestContext(ctx, counters), &s3.DeleteObjectInput{
				Bucket: aws.String(bucketName),
				Key:    aws.String(key),
			})
			return deleteErr
		},
		deleteBatch: func(keys []string) (map[string]bool, map[string]bool, []string, error) {
			identifiers := make([]types.ObjectIdentifier, 0, len(keys))
			for _, selectedKey := range keys {
				identifiers = append(identifiers, types.ObjectIdentifier{Key: aws.String(selectedKey)})
			}
			output, deleteErr := client.DeleteObjects(benchmarkRequestContext(ctx, counters), &s3.DeleteObjectsInput{
				Bucket: aws.String(bucketName),
				Delete: &types.Delete{Objects: identifiers, Quiet: aws.Bool(false)},
			})
			if deleteErr != nil {
				return nil, nil, nil, deleteErr
			}
			deletedKeys := map[string]bool{}
			for _, item := range output.Deleted {
				target := strings.TrimSpace(aws.ToString(item.Key))
				if target != "" {
					deletedKeys[target] = true
				}
			}
			missingKeys := map[string]bool{}
			fatalErrors := make([]string, 0, len(output.Errors))
			for _, item := range output.Errors {
				target := strings.TrimSpace(aws.ToString(item.Key))
				code := strings.ToLower(strings.TrimSpace(aws.ToString(item.Code)))
				message := strings.TrimSpace(aws.ToString(item.Message))
				if code == "nosuchkey" || code == "notfound" || code == "404" || strings.Contains(strings.ToLower(message), "does not exist") {
					if target != "" {
						missingKeys[target] = true
					}
					continue
				}
				fatalErrors = append(fatalErrors, fmt.Sprintf("%s: %s", nonEmpty(target, "(unknown)"), nonEmpty(message, aws.ToString(item.Code))))
			}
			return deletedKeys, missingKeys, fatalErrors, nil
		},
	}, nil
}

type benchmarkOpPlan struct {
	operation   string
	key         string
	sizeBytes   int
	multiDelete bool
	batchKeys   []string
}

type benchmarkOpResult struct {
	completedAt      time.Time
	displayKey       string
	sizeBytes        int
	latencyMs        float64
	bytesTransferred int
	checksumState    string
	operationCount   int
	retry            bool
	logLine          string
}

func benchmarkPlanExpectedCount(plan benchmarkOpPlan) int {
	if plan.multiDelete {
		return len(plan.batchKeys)
	}
	return 1
}

func removeBenchmarkActiveObject(state map[string]interface{}, key string) {
	activeObjects := asMapSlice(state["activeObjects"])
	filtered := make([]map[string]interface{}, 0, len(activeObjects))
	for _, item := range activeObjects {
		if asString(item["key"]) != key {
			filtered = append(filtered, item)
		}
	}
	state["activeObjects"] = filtered
	delete(state, "_benchmarkActiveIndex")
}

func formatBenchmarkObjectKey(prefix string, index, sizeBytes int) string {
	var buf [128]byte
	out := append(buf[:0], prefix...)
	out = append(out, "obj-"...)
	var numBuf [20]byte
	digits := strconv.AppendInt(numBuf[:0], int64(index), 10)
	for pad := 6 - len(digits); pad > 0; pad-- {
		out = append(out, '0')
	}
	out = append(out, digits...)
	out = append(out, '-')
	out = strconv.AppendInt(out, int64(sizeBytes), 10)
	out = append(out, ".bin"...)
	return string(out)
}

// planBenchmarkOperation selects the next operation and reserves the object
// pool slots it needs. The caller must hold the benchmark state mutex.
func planBenchmarkOperation(state map[string]interface{}, plannedCount int, supportsBatchDelete bool) benchmarkOpPlan {
	config := asMap(state["config"])
	return planBenchmarkOperationPrepared(state, config, benchmarkSizeList(config), asString(state["benchmarkPrefix"]), plannedCount, supportsBatchDelete)
}

func planBenchmarkOperationPrepared(state, config map[string]interface{}, sizes []int, prefix string, plannedCount int, supportsBatchDelete bool) benchmarkOpPlan {
	activeObjects := asMapSlice(state["activeObjects"])
	operation := benchmarkOperationForIndex(config, plannedCount)
	if (operation == "GET" || operation == "DELETE") && len(activeObjects) == 0 {
		operation = "PUT"
	}
	nextSizeIndex := asInt(state["nextSizeIndex"])
	sizeBytes := sizes[nextSizeIndex%len(sizes)]
	state["nextSizeIndex"] = nextSizeIndex + 1
	objectLimit := maxInt(asInt(config["objectCount"]), 1, len(sizes))
	nextActiveIndex := asInt(state["nextActiveIndex"])
	plan := benchmarkOpPlan{operation: operation, sizeBytes: sizeBytes}
	switch operation {
	case "PUT":
		if len(activeObjects) >= objectLimit && len(activeObjects) > 0 {
			plan.key = asString(activeObjects[nextActiveIndex%len(activeObjects)]["key"])
			state["nextActiveIndex"] = nextActiveIndex + 1
		} else {
			nextObjectIndex := asInt(state["nextObjectIndex"])
			plan.key = formatBenchmarkObjectKey(prefix, nextObjectIndex, sizeBytes)
			state["nextObjectIndex"] = nextObjectIndex + 1
		}
	case "GET":
		target := activeObjects[nextActiveIndex%len(activeObjects)]
		plan.key = asString(target["key"])
		plan.sizeBytes = asInt(target["sizeBytes"])
		state["nextActiveIndex"] = nextActiveIndex + 1
	default:
		deleteBatchSize := benchmarkDeleteBatchSize(config, len(activeObjects))
		if asString(config["testMode"]) == "operation-count" {
			if left := asInt(config["operationCount"]) - plannedCount; left > 0 && left < deleteBatchSize {
				deleteBatchSize = left
			}
		}
		if !supportsBatchDelete {
			deleteBatchSize = 1
		}
		selected := make([]map[string]interface{}, 0, deleteBatchSize)
		selectedKeys := map[string]bool{}
		for offset := 0; offset < deleteBatchSize; offset++ {
			item := activeObjects[(nextActiveIndex+offset)%len(activeObjects)]
			selected = append(selected, item)
			selectedKeys[asString(item["key"])] = true
			plan.batchKeys = append(plan.batchKeys, asString(item["key"]))
		}
		state["nextActiveIndex"] = nextActiveIndex + deleteBatchSize
		filtered := make([]map[string]interface{}, 0, len(activeObjects))
		for _, item := range activeObjects {
			if !selectedKeys[asString(item["key"])] {
				filtered = append(filtered, item)
			}
		}
		state["activeObjects"] = filtered
		delete(state, "_benchmarkActiveIndex")
		plan.multiDelete = supportsBatchDelete && benchmarkDeleteMode(config) == "multi-object-post" && len(plan.batchKeys) > 1
		plan.key = asString(selected[0]["key"])
		plan.sizeBytes = asInt(selected[0]["sizeBytes"])
		if plan.multiDelete {
			plan.sizeBytes = 0
		}
	}
	return plan
}

// executeBenchmarkOperation performs the network call for a planned operation.
// It must be called without holding the benchmark state mutex.
func executeBenchmarkOperation(executor *benchmarkExecutor, runID string, config map[string]interface{}, plan benchmarkOpPlan) (benchmarkOpResult, error) {
	result := benchmarkOpResult{
		displayKey:     plan.key,
		sizeBytes:      plan.sizeBytes,
		checksumState:  "not_used",
		operationCount: 1,
	}
	switch plan.operation {
	case "PUT":
		store := executor.payloads
		if store == nil {
			var err error
			store, err = newBenchmarkPayloadStore(config)
			if err != nil {
				return result, err
			}
		}
		payload, sha256Hex, cleanup, err := store.openWithHash(runID, plan.key, plan.sizeBytes, asBool(config["randomData"]))
		if err != nil {
			return result, err
		}
		defer cleanup()
		started := time.Now()
		if executor.putReaderWithHash != nil {
			err = executor.putReaderWithHash(plan.key, payload, int64(plan.sizeBytes), sha256Hex)
		} else if executor.putReader != nil {
			err = executor.putReader(plan.key, payload, int64(plan.sizeBytes))
		} else {
			var data []byte
			data, err = io.ReadAll(payload)
			if err == nil {
				err = executor.put(plan.key, data)
			}
		}
		if err != nil {
			return result, err
		}
		result.latencyMs = float64(time.Since(started)) / float64(time.Millisecond)
		result.bytesTransferred = plan.sizeBytes
	case "GET":
		started := time.Now()
		var body io.ReadCloser
		var err error
		if executor.getReader != nil {
			body, err = executor.getReader(plan.key)
		} else {
			var data []byte
			data, err = executor.get(plan.key)
			body = io.NopCloser(bytes.NewReader(data))
		}
		if err != nil {
			return result, err
		}
		defer body.Close()
		result.bytesTransferred, result.checksumState, err = benchmarkReadResult(body, runID, config, plan)
		if err != nil {
			return result, err
		}
		result.latencyMs = float64(time.Since(started)) / float64(time.Millisecond)
	default:
		started := time.Now()
		if plan.multiDelete {
			deletedKeys, missingKeys, fatalErrors, err := executor.deleteBatch(plan.batchKeys)
			if err != nil {
				return result, err
			}
			result.latencyMs = float64(time.Since(started)) / float64(time.Millisecond)
			if len(fatalErrors) > 0 {
				return result, &sidecarError{Code: "delete_failed", Message: strings.Join(fatalErrors, "; ")}
			}
			if len(missingKeys) > 0 {
				result.logLine = fmt.Sprintf("Skipped %d missing benchmark object(s) during multi-delete POST.", len(missingKeys))
			}
			result.operationCount = len(deletedKeys)
			if result.operationCount == 0 {
				result.retry = true
				return result, nil
			}
			display := ""
			for _, selectedKey := range plan.batchKeys {
				if deletedKeys[selectedKey] {
					display = selectedKey
					break
				}
			}
			if display == "" {
				for deletedKey := range deletedKeys {
					display = deletedKey
					break
				}
			}
			if result.operationCount > 1 {
				display = fmt.Sprintf("%s (+%d more)", display, result.operationCount-1)
			}
			result.displayKey = display
			result.sizeBytes = 0
		} else {
			if err := executor.deleteOne(plan.key); err != nil {
				return result, err
			}
			result.latencyMs = float64(time.Since(started)) / float64(time.Millisecond)
		}
	}
	return result, nil
}

// applyBenchmarkResult records a completed operation. The caller must hold
// the benchmark state mutex.
func applyBenchmarkResult(state map[string]interface{}, plan benchmarkOpPlan, result benchmarkOpResult, elapsedSeconds float64) {
	second := max(int(math.Ceil(elapsedSeconds)), 1)
	completedAt := result.completedAt
	if completedAt.IsZero() {
		completedAt = time.Now()
	}
	appendBenchmarkHistory(state, map[string]interface{}{
		"timestamp":        serializeTimePtr(completedAt),
		"second":           second,
		"elapsedMs":        elapsedSeconds * 1000,
		"timingSource":     "monotonic-completion",
		"operation":        plan.operation,
		"key":              result.displayKey,
		"sizeBytes":        result.sizeBytes,
		"latencyMs":        result.latencyMs,
		"bytesTransferred": result.bytesTransferred,
		"success":          result.checksumState != "validated_failure",
		"checksumState":    result.checksumState,
		"operationCount":   result.operationCount,
	})
	if plan.operation == "PUT" {
		upsertBenchmarkActiveObject(state, plan.key, plan.sizeBytes)
	}
	state["processedCount"] = asInt(state["processedCount"]) + result.operationCount
	if result.checksumState == "validated_failure" {
		state["errorCount"] = asInt(state["errorCount"]) + 1
		appendBenchmarkLog(state, "Checksum validation failed for "+plan.key)
	}
	if asBool(asMap(state["config"])["reducedLogging"]) {
		return
	}
	if plan.operation == "DELETE" && result.operationCount > 1 {
		appendBenchmarkLog(state, fmt.Sprintf("DELETE POST removed %d object(s) in %.1f ms.", result.operationCount, roundFloat(result.latencyMs)))
	} else {
		appendBenchmarkLog(state, fmt.Sprintf("%s %s completed in %.1f ms.", plan.operation, result.displayKey, roundFloat(result.latencyMs)))
	}
}

// upsertBenchmarkActiveObject maintains an O(1) private key index alongside
// state["activeObjects"] so PUT completion accounting does not degrade to O(N^2).
func upsertBenchmarkActiveObject(state map[string]interface{}, key string, sizeBytes int) {
	activeObjects := asMapSlice(state["activeObjects"])
	index, ok := state["_benchmarkActiveIndex"].(map[string]int)
	if !ok || len(index) != len(activeObjects) {
		index = make(map[string]int, len(activeObjects)+1)
		for pos, item := range activeObjects {
			index[asString(item["key"])] = pos
		}
		state["_benchmarkActiveIndex"] = index
	}
	if pos, exists := index[key]; exists && pos >= 0 && pos < len(activeObjects) && asString(activeObjects[pos]["key"]) == key {
		activeObjects[pos]["sizeBytes"] = sizeBytes
		return
	}
	index[key] = len(activeObjects)
	state["activeObjects"] = append(activeObjects, map[string]interface{}{"key": key, "sizeBytes": sizeBytes})
}

// runBenchmarkBatch executes one tick's worth of operations using a worker
// pool of up to config.concurrentThreads goroutines sharing one client.
func runBenchmarkBatch(state map[string]interface{}, executor *benchmarkExecutor, config map[string]interface{}, batchSize, threads, operationCount int) error {
	return runBenchmarkWorkerPool(state, executor, config, batchSize, threads, operationCount, 0, nil, nil)
}

// runBenchmarkWorkerPool executes operations across up to threads concurrent
// workers. When batchSize > 0, at most batchSize operations are dispatched.
// When batchSize <= 0 (continuous owner mode), workers run until the target
// operation count or duration is reached, a pause/stop control arrives, or an
// error occurs, checkpointing periodically without imposing per-batch barriers.
func runBenchmarkWorkerPool(state map[string]interface{}, executor *benchmarkExecutor, config map[string]interface{}, batchSize, threads, operationCount, durationSeconds int, owner *benchmarkOwner, counters *benchmarkCounters) error {
	continuous := batchSize <= 0
	workers := threads
	if !continuous && workers > batchSize {
		workers = batchSize
	}
	operationMode := asString(config["testMode"]) == "operation-count"
	plannedStart := asInt(state["processedCount"])
	if continuous && operationMode {
		if left := operationCount - plannedStart; left < workers {
			workers = left
		}
	}
	if workers < 1 {
		workers = 1
	}
	runID := asString(state["id"])
	baseElapsed := asFloat(state["activeElapsedSeconds"])
	tickStart, ok := state["_benchmarkClock"].(time.Time)
	if !ok {
		tickStart = time.Now()
	}
	supportsBatchDelete := executor.deleteBatch != nil
	sizes := benchmarkSizeList(config)
	prefix := asString(state["benchmarkPrefix"])
	lastCheckpoint, _ := state["_benchmarkCheckpoint"].(time.Time)

	var mu sync.Mutex
	remaining := batchSize
	plannedCount := plannedStart
	var failure error
	var wg sync.WaitGroup
	for worker := 0; worker < workers; worker++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				mu.Lock()
				if failure != nil || (operationMode && plannedCount >= operationCount) {
					mu.Unlock()
					return
				}
				if continuous {
					if owner.hasPendingControl() {
						mu.Unlock()
						return
					}
					if !operationMode && durationSeconds > 0 && baseElapsed+time.Since(tickStart).Seconds() >= float64(durationSeconds) {
						mu.Unlock()
						return
					}
				} else if remaining <= 0 {
					mu.Unlock()
					return
				} else {
					remaining--
				}
				plan := planBenchmarkOperationPrepared(state, config, sizes, prefix, plannedCount, supportsBatchDelete)
				expected := benchmarkPlanExpectedCount(plan)
				plannedCount += expected
				mu.Unlock()

				result, err := executeBenchmarkOperation(executor, runID, config, plan)
				result.completedAt = time.Now()
				if err != nil {
					mu.Lock()
					state["errorCount"] = asInt(state["errorCount"]) + 1
					if isMissingBenchmarkKeyErr(err) && plan.operation != "PUT" && !plan.multiDelete {
						if plan.operation == "GET" {
							removeBenchmarkActiveObject(state, plan.key)
						}
						appendBenchmarkLog(state, fmt.Sprintf("Skipped missing benchmark object %s; rotating to the next object.", plan.key))
						if !continuous {
							remaining++
						}
						plannedCount -= expected
						mu.Unlock()
						continue
					}
					if failure == nil {
						failure = err
					}
					mu.Unlock()
					return
				}
				elapsedSeconds := baseElapsed + result.completedAt.Sub(tickStart).Seconds()
				mu.Lock()
				if result.logLine != "" {
					appendBenchmarkLog(state, result.logLine)
				}
				if result.retry {
					if !continuous {
						remaining++
					}
					plannedCount -= expected
					mu.Unlock()
					continue
				}
				plannedCount += result.operationCount - expected
				applyBenchmarkResult(state, plan, result, elapsedSeconds)
				if continuous && owner != nil && time.Since(lastCheckpoint) >= benchmarkCheckpointInterval {
					if counters != nil {
						state["retryCount"] = int(counters.retries.Load())
					}
					now := time.Now()
					state["activeElapsedSeconds"] = baseElapsed + math.Max(now.Sub(tickStart).Seconds(), 0)
					state["_benchmarkClock"] = now
					state["lastUpdatedAt"] = serializeTimePtr(now)
					if cpErr := checkpointBenchmarkState(state, false); cpErr != nil {
						if failure == nil {
							failure = cpErr
						}
					} else {
						lastCheckpoint, _ = state["_benchmarkCheckpoint"].(time.Time)
						owner.publish()
					}
				}
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	if failure == nil {
		failure, _ = state["_benchmarkCSVError"].(error)
	}
	return failure
}

func persistBenchmarkOutputs(state map[string]interface{}) error {
	config := asMap(state["config"])
	csvPath := asString(config["csvOutputPath"])
	jsonPath := asString(config["jsonOutputPath"])
	logPath := asString(config["logFilePath"])
	for _, path := range []string{csvPath, jsonPath, logPath} {
		if path == "" {
			continue
		}
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return err
		}
	}
	if err := flushBenchmarkCSV(state); err != nil {
		return err
	}
	if jsonPath != "" {
		summaryBytes, err := json.Marshal(state["resultSummary"])
		if err != nil {
			return err
		}
		if err := os.WriteFile(jsonPath, summaryBytes, 0o644); err != nil {
			return err
		}
	}
	if logPath != "" {
		if err := os.WriteFile(logPath, []byte(strings.Join(asStringSlice(state["liveLog"]), "\n")), 0o644); err != nil {
			return err
		}
	}
	return nil
}

func bucketClient(params map[string]interface{}) (profile, string, *s3.Client, context.Context, error) {
	p, err := parseProfile(asMap(params["profile"]))
	if err != nil {
		return profile{}, "", nil, nil, err
	}
	bucketName := strings.TrimSpace(asString(params["bucketName"]))
	if bucketName == "" {
		return profile{}, "", nil, nil, &sidecarError{Code: "invalid_config", Message: "Bucket name is required."}
	}
	client, ctx, err := buildClient(p)
	if err != nil {
		return profile{}, "", nil, nil, err
	}
	return p, bucketName, client, ctx, nil
}

func callAPI(ctx context.Context, client *s3.Client, apiCalls *[]map[string]interface{}, operation string, fn func(context.Context, *s3.Client) (interface{}, error)) (interface{}, error) {
	started := time.Now()
	result, err := fn(ctx, client)
	status := "ERROR"
	if err == nil {
		status = "200"
	}
	*apiCalls = append(*apiCalls, map[string]interface{}{
		"timestamp": serializeTimePtr(time.Now().UTC()),
		"operation": operation,
		"status":    status,
		"latencyMs": int(time.Since(started).Milliseconds()),
	})
	return result, err
}

func optionalAPI(ctx context.Context, client *s3.Client, apiCalls *[]map[string]interface{}, operation string, allowedCodes map[string]struct{}, fn func(context.Context, *s3.Client) (interface{}, error)) (interface{}, error) {
	result, err := callAPI(ctx, client, apiCalls, operation, fn)
	if err == nil {
		return result, nil
	}
	if code := awsErrorCode(err); code != "" {
		if _, ok := allowedCodes[code]; ok {
			return nil, nil
		}
	}
	return nil, err
}

func missingBucketConfigCodes() map[string]struct{} {
	return map[string]struct{}{
		"NoSuchLifecycleConfiguration":                   {},
		"NoSuchBucketPolicy":                             {},
		"NoSuchCORSConfiguration":                        {},
		"NoSuchBucket":                                   {},
		"NoSuchTagSet":                                   {},
		"ObjectLockConfigurationNotFoundError":           {},
		"NoSuchObjectLockConfiguration":                  {},
		"ServerSideEncryptionConfigurationNotFoundError": {},
		"MethodNotAllowed":                               {},
		"NotImplemented":                                 {},
		"XNotImplemented":                                {},
	}
}

func lifecycleRuleToMap(rule types.LifecycleRule) map[string]interface{} {
	transitionStorageClass := ""
	transitionDays := interface{}(nil)
	if len(rule.Transitions) > 0 {
		transitionStorageClass = string(rule.Transitions[0].StorageClass)
		if rule.Transitions[0].Days != nil {
			transitionDays = aws.ToInt32(rule.Transitions[0].Days)
		}
	}
	nonCurrentStorageClass := ""
	nonCurrentDays := interface{}(nil)
	if len(rule.NoncurrentVersionTransitions) > 0 {
		nonCurrentStorageClass = string(rule.NoncurrentVersionTransitions[0].StorageClass)
		if rule.NoncurrentVersionTransitions[0].NoncurrentDays != nil {
			nonCurrentDays = aws.ToInt32(rule.NoncurrentVersionTransitions[0].NoncurrentDays)
		}
	}
	var expirationDays interface{}
	var deleteExpiredMarker bool
	if rule.Expiration != nil {
		if rule.Expiration.Days != nil {
			expirationDays = aws.ToInt32(rule.Expiration.Days)
		}
		deleteExpiredMarker = aws.ToBool(rule.Expiration.ExpiredObjectDeleteMarker)
	}
	var nonCurrentExpirationDays interface{}
	if rule.NoncurrentVersionExpiration != nil && rule.NoncurrentVersionExpiration.NoncurrentDays != nil {
		nonCurrentExpirationDays = aws.ToInt32(rule.NoncurrentVersionExpiration.NoncurrentDays)
	}
	var abortDays interface{}
	if rule.AbortIncompleteMultipartUpload != nil && rule.AbortIncompleteMultipartUpload.DaysAfterInitiation != nil {
		abortDays = aws.ToInt32(rule.AbortIncompleteMultipartUpload.DaysAfterInitiation)
	}
	prefix := ""
	if rule.Filter != nil && rule.Filter.Prefix != nil {
		prefix = aws.ToString(rule.Filter.Prefix)
	}
	return map[string]interface{}{
		"id":                                 nonEmpty(aws.ToString(rule.ID), "rule"),
		"enabled":                            rule.Status == types.ExpirationStatusEnabled,
		"prefix":                             prefix,
		"expirationDays":                     expirationDays,
		"deleteExpiredObjectDeleteMarkers":   deleteExpiredMarker,
		"transitionStorageClass":             emptyToNil(transitionStorageClass),
		"transitionDays":                     transitionDays,
		"nonCurrentExpirationDays":           nonCurrentExpirationDays,
		"nonCurrentTransitionStorageClass":   emptyToNil(nonCurrentStorageClass),
		"nonCurrentTransitionDays":           nonCurrentDays,
		"abortIncompleteMultipartUploadDays": abortDays,
	}
}

func mapError(err error) map[string]interface{} {
	var encrypted *encryptionFailure
	if errors.As(err, &encrypted) {
		result := redactEncryptionValues(redactEncryptionFields(mapError(encrypted.cause)), encrypted.secrets).(map[string]interface{})
		if encrypted.hint != "" {
			details := asMap(result["details"])
			details["encryptionHint"] = encrypted.hint
			result["details"] = details
		}
		return result
	}
	return mapErrorBase(err)
}

func mapErrorBase(err error) map[string]interface{} {
	var sideErr *sidecarError
	if errors.As(err, &sideErr) {
		return map[string]interface{}{
			"code":    sideErr.Code,
			"message": sideErr.Message,
			"details": sideErr.Details,
		}
	}

	var apiError smithy.APIError
	if errors.As(err, &apiError) {
		code := apiError.ErrorCode()
		message := apiError.ErrorMessage()
		switch code {
		case "AccessDenied", "InvalidAccessKeyId", "SignatureDoesNotMatch":
			return map[string]interface{}{"code": "auth_failed", "message": message, "details": map[string]interface{}{"awsCode": code}}
		case "RequestTimeout":
			return map[string]interface{}{"code": "timeout", "message": message, "details": map[string]interface{}{"awsCode": code}}
		case "SlowDown":
			return map[string]interface{}{"code": "throttled", "message": message, "details": map[string]interface{}{"awsCode": code}}
		default:
			lowered := strings.ToLower(message)
			switch {
			case messageIndicatesAuthFailure(lowered):
				return map[string]interface{}{"code": "auth_failed", "message": message, "details": map[string]interface{}{"awsCode": code}}
			case messageIndicatesTimeout(lowered):
				return map[string]interface{}{"code": "timeout", "message": message, "details": map[string]interface{}{"awsCode": code}}
			case messageIndicatesTLSFailure(lowered):
				return map[string]interface{}{"code": "tls_error", "message": message, "details": map[string]interface{}{"awsCode": code}}
			default:
				return map[string]interface{}{"code": "unknown", "message": message, "details": map[string]interface{}{"awsCode": code}}
			}
		}
	}

	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		if strings.Contains(strings.ToLower(urlErr.Error()), "tls") || strings.Contains(strings.ToLower(urlErr.Error()), "certificate") {
			return map[string]interface{}{"code": "tls_error", "message": urlErr.Error()}
		}
		if timeoutErr, ok := urlErr.Err.(interface{ Timeout() bool }); ok && timeoutErr.Timeout() {
			return map[string]interface{}{"code": "timeout", "message": urlErr.Error()}
		}
	}

	if timeoutErr, ok := err.(interface{ Timeout() bool }); ok && timeoutErr.Timeout() {
		return map[string]interface{}{"code": "timeout", "message": err.Error()}
	}

	lowered := strings.ToLower(err.Error())
	switch {
	case messageIndicatesAuthFailure(lowered):
		return map[string]interface{}{"code": "auth_failed", "message": err.Error()}
	case messageIndicatesTimeout(lowered):
		return map[string]interface{}{"code": "timeout", "message": err.Error()}
	case messageIndicatesTLSFailure(lowered):
		return map[string]interface{}{"code": "tls_error", "message": err.Error()}
	default:
		return map[string]interface{}{"code": "unknown", "message": err.Error()}
	}
}

// messageIndicatesAuthFailure, messageIndicatesTimeout, and
// messageIndicatesTLSFailure mirror the lowercase message heuristics used by the
// Rust engine (engines/rust/src/main.rs) so both engines classify auth, timeout,
// and TLS failures consistently when no explicit APIError code is available.
func messageIndicatesAuthFailure(message string) bool {
	return strings.Contains(message, "accessdenied") ||
		strings.Contains(message, "invalidaccesskeyid") ||
		strings.Contains(message, "signaturedoesnotmatch") ||
		strings.Contains(message, "forbidden") ||
		strings.Contains(message, "authorization") ||
		strings.Contains(message, "credentials")
}

func messageIndicatesTimeout(message string) bool {
	return strings.Contains(message, "timed out") || strings.Contains(message, "timeout")
}

func messageIndicatesTLSFailure(message string) bool {
	return strings.Contains(message, "certificate") ||
		strings.Contains(message, "tls") ||
		strings.Contains(message, "ssl") ||
		strings.Contains(message, "x509")
}

func awsErrorCode(err error) string {
	var apiError smithy.APIError
	if errors.As(err, &apiError) {
		return apiError.ErrorCode()
	}
	return ""
}

func asMap(value interface{}) map[string]interface{} {
	if value == nil {
		return nil
	}
	if typed, ok := value.(map[string]interface{}); ok {
		return typed
	}
	if typed, ok := value.(map[interface{}]interface{}); ok {
		converted := make(map[string]interface{}, len(typed))
		for key, item := range typed {
			converted[fmt.Sprint(key)] = item
		}
		return converted
	}
	return nil
}

func asMapSlice(value interface{}) []map[string]interface{} {
	items, ok := value.([]interface{})
	if !ok {
		if typed, ok := value.([]map[string]interface{}); ok {
			return typed
		}
		return nil
	}
	result := make([]map[string]interface{}, 0, len(items))
	for _, item := range items {
		if converted := asMap(item); len(converted) > 0 {
			result = append(result, converted)
		}
	}
	return result
}

func asString(value interface{}) string {
	switch typed := value.(type) {
	case nil:
		return ""
	case string:
		return typed
	case fmt.Stringer:
		return typed.String()
	default:
		return fmt.Sprint(value)
	}
}

func asFloat(value interface{}) float64 {
	switch typed := value.(type) {
	case float64:
		return typed
	case float32:
		return float64(typed)
	case int:
		return float64(typed)
	case int32:
		return float64(typed)
	case int64:
		return float64(typed)
	case json.Number:
		number, _ := typed.Float64()
		return number
	case string:
		var parsed float64
		fmt.Sscanf(strings.TrimSpace(typed), "%f", &parsed)
		return parsed
	default:
		return 0
	}
}

func asBool(value interface{}) bool {
	switch typed := value.(type) {
	case bool:
		return typed
	case string:
		return strings.EqualFold(strings.TrimSpace(typed), "true")
	default:
		return false
	}
}

func payloadHasFalse(value interface{}) bool {
	if value == nil {
		return false
	}
	return !asBool(value)
}

func asInt(value interface{}) int {
	switch typed := value.(type) {
	case int:
		return typed
	case int32:
		return int(typed)
	case int64:
		return int(typed)
	case float64:
		return int(typed)
	case json.Number:
		number, _ := typed.Int64()
		return int(number)
	case string:
		var parsed int
		fmt.Sscanf(strings.TrimSpace(typed), "%d", &parsed)
		return parsed
	default:
		return 0
	}
}

func asStringSlice(value interface{}) []string {
	items, ok := value.([]interface{})
	if !ok {
		if typed, ok := value.([]string); ok {
			return typed
		}
		return nil
	}
	result := make([]string, 0, len(items))
	for _, item := range items {
		text := asString(item)
		if text != "" {
			result = append(result, text)
		}
	}
	return result
}

func asStringMap(value interface{}) map[string]string {
	result := map[string]string{}
	raw, ok := value.(map[string]interface{})
	if !ok {
		if typed, ok := value.(map[string]string); ok {
			return typed
		}
		return result
	}
	for key, item := range raw {
		text := asString(item)
		if text != "" {
			result[key] = text
		}
	}
	return result
}

func asInterfaceSlice(value interface{}) []interface{} {
	switch typed := value.(type) {
	case []interface{}:
		return typed
	case []string:
		result := make([]interface{}, 0, len(typed))
		for _, item := range typed {
			result = append(result, item)
		}
		return result
	default:
		return nil
	}
}

func maxInt(value, minimum, fallback int) int {
	if value == 0 {
		value = fallback
	}
	if value < minimum {
		return minimum
	}
	return value
}

func max(a, b int) int {
	if a > b {
		return a
	}
	return b
}

func meanFloat(values []float64) float64 {
	if len(values) == 0 {
		return 0
	}
	total := 0.0
	for _, value := range values {
		total += value
	}
	return total / float64(len(values))
}

func roundFloat(value float64) float64 {
	return float64(int((value*10)+0.5)) / 10
}

func serializeTime(value *time.Time) string {
	if value == nil || value.IsZero() {
		return time.Unix(0, 0).UTC().Format(time.RFC3339)
	}
	return value.UTC().Format(time.RFC3339)
}

func serializeTimePtr(value time.Time) string {
	return value.UTC().Format(time.RFC3339Nano)
}

func mustJSON(value interface{}) string {
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return "{}"
	}
	return string(data)
}

func nonEmpty(value, fallback string) string {
	if strings.TrimSpace(value) == "" {
		return fallback
	}
	return value
}

func emptyToNil(value string) interface{} {
	if strings.TrimSpace(value) == "" {
		return nil
	}
	return value
}

func trimQuotes(value string) interface{} {
	trimmed := strings.Trim(strings.TrimSpace(value), "\"")
	if trimmed == "" {
		return nil
	}
	return trimmed
}

func trimQuotesString(value string) string {
	return strings.Trim(strings.TrimSpace(value), "\"")
}

func stringPtr(value string) *string {
	if strings.TrimSpace(value) == "" {
		return nil
	}
	return aws.String(value)
}

func decodeListingKey(value string, encoding types.EncodingType) (string, error) {
	if encoding != types.EncodingTypeUrl {
		return value, nil
	}
	result, err := url.QueryUnescape(value)
	if err != nil {
		return "", &sidecarError{Code: "invalid_response", Message: "Invalid URL-encoded object key in listing."}
	}
	return result, nil
}
