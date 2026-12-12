package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/Azure/azure-sdk-for-go/sdk/azcore"
	"github.com/Azure/azure-sdk-for-go/sdk/azcore/policy"
	"github.com/Azure/azure-sdk-for-go/sdk/azidentity"
)

const (
	azureAPIVersion          = "2021-12-02"
	azureSingleShotMaxBytes  = int64(64) * 1024 * 1024
	azureBlockSizeBytes      = int64(16) * 1024 * 1024
	azureDeleteConcurrency   = 16
	azureCopyPollAttempts    = 20
	azureCopyPollInterval    = 250 * time.Millisecond
	azureEndpointTypeLiteral = "azureBlob"
)

func isAzureProfilePayload(payload map[string]interface{}) bool {
	return strings.EqualFold(strings.TrimSpace(asString(payload["endpointType"])), azureEndpointTypeLiteral)
}

func isAzureProfile(p profile) bool {
	return strings.EqualFold(strings.TrimSpace(p.EndpointType), azureEndpointTypeLiteral)
}

type azureClient struct {
	account    string
	key        []byte
	base       *url.URL
	httpClient *http.Client
	sas        string
	attempts   int
	credential azcore.TokenCredential
	tokenMu    sync.Mutex
	token      azcore.AccessToken
}

var azureClientCache = struct {
	sync.Mutex
	clients map[profile]*azureClient
	order   []profile
}{clients: map[profile]*azureClient{}}

func buildAzureClient(p profile) (*azureClient, context.Context, error) {
	ctx := context.Background()
	azureClientCache.Lock()
	defer azureClientCache.Unlock()
	if client := azureClientCache.clients[p]; client != nil {
		return client, ctx, nil
	}
	var key []byte
	var err error
	if p.AuthMode != "azureSas" && p.AuthMode != "azureDefault" {
		if p.AuthMode != "" && p.AuthMode != "static" {
			return nil, ctx, &sidecarError{Code: "unsupported_feature", Message: "Azure supports Shared Key or SAS authentication in this engine."}
		}
		key, err = base64.StdEncoding.DecodeString(p.SecretKey)
		if err != nil {
			return nil, ctx, &sidecarError{Code: "invalid_config", Message: "Azure account access key must be valid base64."}
		}
	} else if p.AuthMode == "azureSas" && p.AzureSASToken == "" {
		return nil, ctx, &sidecarError{Code: "invalid_config", Message: "An Azure SAS token is required."}
	}
	endpoint := strings.TrimRight(strings.TrimSpace(p.EndpointURL), "/")
	if endpoint == "" {
		endpoint = fmt.Sprintf("https://%s.blob.core.windows.net", p.AccessKey)
	}
	base, err := url.Parse(endpoint)
	if err != nil || base.Host == "" {
		return nil, ctx, &sidecarError{Code: "invalid_config", Message: "Azure Blob endpoint URL is invalid."}
	}
	if base.RawQuery != "" {
		return nil, ctx, &sidecarError{Code: "invalid_config", Message: "Place SAS credentials in the secure SAS token field, not the endpoint URL."}
	}
	if p.AuthMode == "azureDefault" && base.Scheme != "https" {
		return nil, ctx, &sidecarError{Code: "invalid_config", Message: "Azure identity authentication requires an HTTPS endpoint."}
	}
	transport, err := profileTransport(p)
	if err != nil {
		return nil, ctx, err
	}
	client := &azureClient{account: p.AccessKey, key: key, base: base, sas: strings.TrimPrefix(p.AzureSASToken, "?"), attempts: p.MaxAttempts, httpClient: profileHTTPClient(p, transport)}
	if p.AuthMode == "azureDefault" {
		client.sas = ""
		client.credential, err = azidentity.NewDefaultAzureCredential(&azidentity.DefaultAzureCredentialOptions{ClientOptions: azcore.ClientOptions{Transport: &http.Client{Transport: transport}}})
		if err != nil {
			return nil, ctx, err
		}
	}
	if len(azureClientCache.order) >= 16 {
		oldest := azureClientCache.order[0]
		azureClientCache.order = azureClientCache.order[1:]
		azureClientCache.clients[oldest].httpClient.CloseIdleConnections()
		delete(azureClientCache.clients, oldest)
	}
	azureClientCache.order = append(azureClientCache.order, p)
	azureClientCache.clients[p] = client
	return client, ctx, nil
}

func (c *azureClient) urlFor(container, key string) *url.URL {
	u := *c.base
	path := strings.TrimSuffix(c.base.Path, "/")
	if container != "" {
		// A container name is one path segment. Escaping it leaves every
		// valid name unchanged and keeps one with a slash from addressing a
		// blob path in another container.
		path += "/" + url.PathEscape(container)
		if key != "" {
			path += "/" + key
		}
	}
	if path == "" {
		path = "/"
	}
	u.Path = path
	u.RawPath = ""
	u.RawQuery = ""
	u.Fragment = ""
	return &u
}

func (c *azureClient) sign(req *http.Request, query url.Values) error {
	req.Header.Set("x-ms-version", azureAPIVersion)
	req.Header.Set("x-ms-date", time.Now().UTC().Format(http.TimeFormat))
	if c.sas != "" {
		return nil
	}
	if c.credential != nil {
		if req.URL.Scheme != "https" {
			return &sidecarError{Code: "invalid_config", Message: "Azure identity authentication requires HTTPS."}
		}
		c.tokenMu.Lock()
		defer c.tokenMu.Unlock()
		if c.token.Token == "" || time.Until(c.token.ExpiresOn) < 2*time.Minute {
			token, err := c.credential.GetToken(req.Context(), policy.TokenRequestOptions{Scopes: []string{"https://storage.azure.com/.default"}})
			if err != nil {
				return err
			}
			c.token = token
		}
		req.Header.Set("Authorization", "Bearer "+c.token.Token)
		return nil
	}

	contentLength := ""
	if req.ContentLength > 0 {
		contentLength = strconv.FormatInt(req.ContentLength, 10)
	}

	msHeaders := make([]string, 0, len(req.Header))
	for name, values := range req.Header {
		lower := strings.ToLower(name)
		if strings.HasPrefix(lower, "x-ms-") {
			msHeaders = append(msHeaders, lower+":"+strings.Join(values, ","))
		}
	}
	sort.Strings(msHeaders)
	canonicalHeaders := ""
	for _, header := range msHeaders {
		canonicalHeaders += header + "\n"
	}

	resource := "/" + c.account + req.URL.EscapedPath()
	if len(query) > 0 {
		lowered := map[string][]string{}
		for name, values := range query {
			lower := strings.ToLower(name)
			lowered[lower] = append(lowered[lower], values...)
		}
		names := make([]string, 0, len(lowered))
		for name := range lowered {
			names = append(names, name)
		}
		sort.Strings(names)
		for _, name := range names {
			values := append([]string(nil), lowered[name]...)
			sort.Strings(values)
			resource += "\n" + name + ":" + strings.Join(values, ",")
		}
	}

	stringToSign := strings.Join([]string{
		req.Method,
		req.Header.Get("Content-Encoding"),
		req.Header.Get("Content-Language"),
		contentLength,
		req.Header.Get("Content-MD5"),
		req.Header.Get("Content-Type"),
		"", // Date is empty because x-ms-date is set.
		req.Header.Get("If-Modified-Since"),
		req.Header.Get("If-Match"),
		req.Header.Get("If-None-Match"),
		req.Header.Get("If-Unmodified-Since"),
		req.Header.Get("Range"),
	}, "\n") + "\n" + canonicalHeaders + resource

	mac := hmac.New(sha256.New, c.key)
	mac.Write([]byte(stringToSign))
	signature := base64.StdEncoding.EncodeToString(mac.Sum(nil))
	req.Header.Set("Authorization", fmt.Sprintf("SharedKey %s:%s", c.account, signature))
	return nil
}

func (c *azureClient) do(ctx context.Context, method, container, key string, query url.Values, headers map[string]string, body []byte) (*http.Response, error) {
	return c.doReader(ctx, method, container, key, query, headers, int64(len(body)), func() io.Reader { return bytes.NewReader(body) })
}
func (c *azureClient) doReader(ctx context.Context, method, container, key string, query url.Values, headers map[string]string, length int64, body func() io.Reader) (*http.Response, error) {
	u := c.urlFor(container, key)
	merged := url.Values{}
	for k, values := range query {
		merged[k] = append([]string{}, values...)
	}
	if c.sas != "" {
		sas, err := url.ParseQuery(c.sas)
		if err != nil {
			return nil, &sidecarError{Code: "invalid_config", Message: "SAS token is not valid URL query data."}
		}
		for key, values := range sas {
			merged[key] = values
		}
	}
	u.RawQuery = merged.Encode()
	attempts := 1
	// Only reads and upload-unique block writes may be replayed automatically.
	if method == http.MethodGet || method == http.MethodHead || (method == http.MethodPut && query.Get("comp") == "block") {
		attempts = maxInt(c.attempts, 1, 3)
		if attempts > 5 {
			attempts = 5
		}
	}
	for attempt := 0; attempt < attempts; attempt++ {
		req, err := http.NewRequestWithContext(ctx, method, u.String(), body())
		if err != nil {
			return nil, err
		}
		req.ContentLength = length
		for name, value := range headers {
			req.Header.Set(name, value)
		}
		if encryption, ok := ctx.Value(azureEncryptionContextKey{}).(objectEncryption); ok && key != "" {
			if method == http.MethodPut || ((method == http.MethodHead || method == http.MethodGet) && encryption.customer()) {
				setEncryptionHeaders(req.Header, encryption.headers)
			}
		}

		if err = c.sign(req, merged); err != nil {
			return nil, err
		}
		resp, err := c.httpClient.Do(req)
		retry := err != nil
		if err == nil {
			retry = resp.StatusCode == 408 || resp.StatusCode == 429 || resp.StatusCode == 500 || resp.StatusCode == 502 || resp.StatusCode == 503 || resp.StatusCode == 504
		}
		if retry && attempt+1 < attempts {
			if resp != nil {
				drainAndClose(resp.Body)
			}
			if pauseErr := retryPause(ctx, attempt); pauseErr != nil {
				return nil, pauseErr
			}
			continue
		}
		if err != nil {
			if wrapped, ok := err.(*url.Error); ok {
				return nil, encryptionProviderError(wrapped.Err, req.Header, method, 0)
			}
			return nil, err
		}
		if resp.StatusCode >= 300 {
			defer resp.Body.Close()
			return nil, encryptionProviderError(azureResponseError(resp), req.Header, method, resp.StatusCode)
		}
		return resp, nil
	}
	return nil, fmt.Errorf("Azure request attempts exhausted")
}

func azureResponseError(resp *http.Response) error {
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	body = bytes.TrimPrefix(body, []byte("\xef\xbb\xbf"))
	var parsed struct {
		Code    string `xml:"Code"`
		Message string `xml:"Message"`
	}
	_ = xml.Unmarshal(body, &parsed)
	code := nonEmpty(strings.TrimSpace(parsed.Code), strings.TrimSpace(resp.Header.Get("x-ms-error-code")))
	message := strings.TrimSpace(parsed.Message)
	if index := strings.Index(message, "\n"); index > 0 {
		message = message[:index]
	}
	if message == "" {
		message = fmt.Sprintf("Azure Blob request failed with HTTP %d.", resp.StatusCode)
	}
	sidecarCode := "unknown"
	switch {
	case resp.StatusCode == 401 || resp.StatusCode == 403 || code == "AuthenticationFailed" || code == "AuthorizationFailure":
		sidecarCode = "auth_failed"
	case resp.StatusCode == 404:
		sidecarCode = "not_found"
	case resp.StatusCode == 503 || code == "ServerBusy":
		sidecarCode = "throttled"
	case code == "OperationTimedOut":
		sidecarCode = "timeout"
	}
	return &sidecarError{
		Code:    sidecarCode,
		Message: message,
		Details: map[string]interface{}{"azureCode": code, "httpStatus": resp.StatusCode},
	}
}

func isAzureNotFound(err error) bool {
	var sideErr *sidecarError
	return errors.As(err, &sideErr) && sideErr.Code == "not_found"
}

func drainAndClose(body io.ReadCloser) {
	if body == nil {
		return
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(body, 1024*1024))
	_ = body.Close()
}

func decodeAzureXML(resp *http.Response, target interface{}) error {
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	data = bytes.TrimPrefix(data, []byte("\xef\xbb\xbf"))
	return xml.Unmarshal(data, target)
}

func azureTimeToRFC3339(value string) string {
	parsed, err := http.ParseTime(strings.TrimSpace(value))
	if err != nil {
		return time.Unix(0, 0).UTC().Format(time.RFC3339)
	}
	return parsed.UTC().Format(time.RFC3339)
}

type azureContainerEntry struct {
	Name       string `xml:"Name"`
	Properties struct {
		LastModified string `xml:"Last-Modified"`
	} `xml:"Properties"`
}

type azureListContainersResult struct {
	Containers []azureContainerEntry `xml:"Containers>Container"`
	NextMarker string                `xml:"NextMarker"`
}

type azureBlobProperties struct {
	LastModified  string `xml:"Last-Modified"`
	ContentLength int64  `xml:"Content-Length"`
	Etag          string `xml:"Etag"`
	ContentType   string `xml:"Content-Type"`
	AccessTier    string `xml:"AccessTier"`
}

type azureBlobEntry struct {
	Name       string              `xml:"Name"`
	Properties azureBlobProperties `xml:"Properties"`
}

type azureBlobPrefixEntry struct {
	Name string `xml:"Name"`
}

type azureListBlobsResult struct {
	Blobs        []azureBlobEntry       `xml:"Blobs>Blob"`
	BlobPrefixes []azureBlobPrefixEntry `xml:"Blobs>BlobPrefix"`
	NextMarker   string                 `xml:"NextMarker"`
}

func (c *azureClient) listContainersPage(ctx context.Context, marker string, maxResults int) (*azureListContainersResult, error) {
	query := url.Values{"comp": []string{"list"}}
	if marker != "" {
		query.Set("marker", marker)
	}
	if maxResults > 0 {
		query.Set("maxresults", strconv.Itoa(maxResults))
	}
	resp, err := c.do(ctx, http.MethodGet, "", "", query, nil, nil)
	if err != nil {
		return nil, err
	}
	var result azureListContainersResult
	if err = decodeAzureXML(resp, &result); err != nil {
		return nil, err
	}
	return &result, nil
}

func (c *azureClient) putBlob(ctx context.Context, container, key string, payload []byte, extraHeaders map[string]string) error {
	headers := map[string]string{"x-ms-blob-type": "BlockBlob"}
	for name, value := range extraHeaders {
		headers[name] = value
	}
	resp, err := c.do(ctx, http.MethodPut, container, key, nil, headers, payload)
	if err != nil {
		return err
	}
	drainAndClose(resp.Body)
	return nil
}

func (c *azureClient) getBlobAll(ctx context.Context, container, key string) ([]byte, error) {
	resp, err := c.do(ctx, http.MethodGet, container, key, nil, nil, nil)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	return io.ReadAll(resp.Body)
}

func (c *azureClient) deleteBlob(ctx context.Context, container, key string) error {
	resp, err := c.do(ctx, http.MethodDelete, container, key, nil, nil, nil)
	if err != nil {
		return err
	}
	drainAndClose(resp.Body)
	return nil
}

func azureBucketClient(params map[string]interface{}) (profile, string, *azureClient, context.Context, error) {
	p, err := parseProfile(asMap(params["profile"]))
	if err != nil {
		return profile{}, "", nil, nil, err
	}
	bucketName := strings.TrimSpace(asString(params["bucketName"]))
	if bucketName == "" {
		return profile{}, "", nil, nil, &sidecarError{Code: "invalid_config", Message: "Bucket name is required."}
	}
	client, ctx, err := buildAzureClient(p)
	if err != nil {
		return profile{}, "", nil, nil, err
	}
	return p, bucketName, client, ctx, nil
}

func azureUnsupported(method string) error {
	return &sidecarError{
		Code:    "unsupported_feature",
		Message: fmt.Sprintf("Method %s is not supported for Azure Blob profiles.", method),
	}
}

func handleAzureRequest(method string, params map[string]interface{}) (bool, map[string]interface{}, error) {
	switch method {
	case "getCapabilities":
		items := []map[string]interface{}{}
		for _, key := range []string{"benchmark", "azure.parallelTransfers", "auth.azureSas", "auth.azureDefault"} {
			items = append(items, map[string]interface{}{"key": key, "label": key, "state": "supported"})
		}
		copyState, copyReason := "supported", "Server-side copy and conditional source deletion are available."
		if asString(asMap(params["profile"])["authMode"]) == "azureDefault" {
			copyState, copyReason = "unsupported", "Azure identity copy requires source delegation; use the Python advanced adapter."
		}
		items = append(items, map[string]interface{}{"key": "object.copy_move", "label": "Copy / move", "state": copyState, "reason": copyReason})
		for _, key := range []string{"bucket.lifecycle", "bucket.policy", "bucket.cors", "bucket.encryption", "bucket.tagging", "bucket.versioning", "object.resumable", "storage.admin", "tools.bulk-delete"} {
			items = append(items, map[string]interface{}{"key": key, "label": key, "state": "unsupported", "reason": "Use the Python advanced storage adapter for supported Azure administration."})
		}
		return true, map[string]interface{}{"items": encryptionCapabilities(append(items, s3ConformanceCapability(false)))}, nil
	case "runPutTestData":
		raw, isObject := params["encryption"].(map[string]interface{})
		if params["sourceEncryption"] == nil && (params["encryption"] == nil || (isObject && len(raw) == 1 && raw["mode"] == "bucketDefault")) {
			return true, nil, azureUnsupported(method)
		}
		result, err := runPutTestData(params)
		return true, result, err
	case "runDeleteAll":
		return true, nil, azureUnsupported(method)
	case "testProfile":
		result, err := azureTestProfile(asMap(params["profile"]))
		return true, result, err
	case "listBuckets":
		result, err := azureListBuckets(asMap(params["profile"]))
		return true, result, err
	case "createBucket":
		result, err := azureCreateBucket(params)
		return true, result, err
	case "deleteBucket":
		result, err := azureDeleteBucket(params)
		return true, result, err
	case "listObjects":
		result, err := azureListObjects(params)
		return true, result, err
	case "getBucketAdminState":
		result, err := azureGetBucketAdminState(params)
		return true, result, err
	case "getObjectDetails":
		result, err := azureGetObjectDetails(params)
		return true, result, err
	case "createFolder":
		result, err := azureCreateFolder(params)
		return true, result, err
	case "copyObject":
		result, err := azureCopyObject(params)
		return true, result, err
	case "moveObject":
		result, err := azureMoveObject(params)
		return true, result, err
	case "deleteObjects":
		result, err := azureDeleteObjects(params)
		return true, result, err
	case "startUpload":
		result, err := azureStartUpload(params)
		return true, result, err
	case "startDownload":
		result, err := azureStartDownload(params)
		return true, result, err
	case "setBucketVersioning", "putBucketLifecycle", "deleteBucketLifecycle",
		"putBucketPolicy", "deleteBucketPolicy", "putBucketCors", "deleteBucketCors",
		"putBucketEncryption", "deleteBucketEncryption", "putBucketTagging",
		"deleteBucketTagging", "listObjectVersions", "deleteObjectVersions":
		return true, nil, azureUnsupported(method)
	case "generatePresignedUrl":
		p, err := parseProfile(asMap(params["profile"]))
		if err == nil {
			_, err = parseRequestEncryption(params, p, false)
		}
		if err != nil {
			return true, nil, err
		}
		return true, nil, azureUnsupported(method)
	default:
		return false, nil, nil
	}
}

func azureTestProfile(profilePayload map[string]interface{}) (map[string]interface{}, error) {
	p, err := parseProfile(profilePayload)
	if err != nil {
		return nil, err
	}
	client, ctx, err := buildAzureClient(p)
	if err != nil {
		return nil, err
	}
	if p.KnownBucket != "" {
		resp, err := client.do(ctx, http.MethodHead, p.KnownBucket, "", url.Values{"restype": {"container"}}, nil, nil)
		if err != nil {
			return nil, err
		}
		drainAndClose(resp.Body)
		return map[string]interface{}{"ok": true, "bucketCount": 1, "endpoint": client.base.Host, "items": []map[string]interface{}{{"name": p.KnownBucket, "region": p.Region, "objectCountHint": 0, "versioningEnabled": false}}}, nil
	}

	page, err := client.listContainersPage(ctx, "", 1)
	if err != nil {
		return nil, err
	}
	return map[string]interface{}{
		"ok":          true,
		"bucketCount": len(page.Containers),
		"endpoint":    client.base.Host,
	}, nil
}

func azureListBuckets(profilePayload map[string]interface{}) (map[string]interface{}, error) {
	p, err := parseProfile(profilePayload)
	if err != nil {
		return nil, err
	}
	client, ctx, err := buildAzureClient(p)
	if err != nil {
		return nil, err
	}
	if p.KnownBucket != "" {
		resp, err := client.do(ctx, http.MethodHead, p.KnownBucket, "", url.Values{"restype": {"container"}}, nil, nil)
		if err != nil {
			return nil, err
		}
		drainAndClose(resp.Body)
		return map[string]interface{}{"ok": true, "bucketCount": 1, "endpoint": client.base.Host, "items": []map[string]interface{}{{"name": p.KnownBucket, "region": p.Region, "objectCountHint": 0, "versioningEnabled": false}}}, nil
	}

	items := make([]map[string]interface{}, 0)
	marker := ""
	for {
		page, pageErr := client.listContainersPage(ctx, marker, 0)
		if pageErr != nil {
			return nil, pageErr
		}
		for _, container := range page.Containers {
			items = append(items, map[string]interface{}{
				"name":              container.Name,
				"region":            p.Region,
				"objectCountHint":   0,
				"versioningEnabled": false,
				"createdAt":         azureTimeToRFC3339(container.Properties.LastModified),
			})
		}
		marker = strings.TrimSpace(page.NextMarker)
		if marker == "" {
			break
		}
	}
	return map[string]interface{}{"items": items}, nil
}

func azureCreateBucket(params map[string]interface{}) (map[string]interface{}, error) {
	p, err := parseProfile(asMap(params["profile"]))
	if err != nil {
		return nil, err
	}
	bucketName := strings.TrimSpace(asString(params["bucketName"]))
	if bucketName == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name is required."}
	}
	client, ctx, err := buildAzureClient(p)
	if err != nil {
		return nil, err
	}
	resp, err := client.do(ctx, http.MethodPut, bucketName, "", url.Values{"restype": []string{"container"}}, nil, nil)
	if err != nil {
		return nil, err
	}
	drainAndClose(resp.Body)
	return map[string]interface{}{
		"name":              bucketName,
		"region":            p.Region,
		"objectCountHint":   0,
		"versioningEnabled": false,
		"createdAt":         serializeTimePtr(time.Now().UTC()),
	}, nil
}

func azureDeleteBucket(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := azureBucketClient(params)
	if err != nil {
		return nil, err
	}
	resp, err := client.do(ctx, http.MethodDelete, bucketName, "", url.Values{"restype": []string{"container"}}, nil, nil)
	if err != nil {
		return nil, err
	}
	drainAndClose(resp.Body)
	return map[string]interface{}{"deleted": true, "bucketName": bucketName}, nil
}

func azureListObjects(params map[string]interface{}) (map[string]interface{}, error) {
	p, bucketName, client, ctx, err := azureBucketClient(params)
	if err != nil {
		return nil, err
	}
	prefix := asString(params["prefix"])
	flat := asBool(params["flat"])
	marker := ""
	if cursor := asMap(params["cursor"]); cursor != nil {
		marker = strings.TrimSpace(asString(cursor["value"]))
	}

	query := url.Values{
		"restype":    []string{"container"},
		"comp":       []string{"list"},
		"maxresults": []string{"1000"},
	}
	if prefix != "" {
		query.Set("prefix", prefix)
	}
	if !flat {
		query.Set("delimiter", "/")
	}
	if marker != "" {
		query.Set("marker", marker)
	}
	resp, err := client.do(ctx, http.MethodGet, bucketName, "", query, nil, nil)
	if err != nil {
		return nil, err
	}
	var listing azureListBlobsResult
	if err = decodeAzureXML(resp, &listing); err != nil {
		return nil, err
	}

	items := make([]map[string]interface{}, 0, len(listing.BlobPrefixes)+len(listing.Blobs))
	for _, blobPrefix := range listing.BlobPrefixes {
		folderPrefix := blobPrefix.Name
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
	for _, blob := range listing.Blobs {
		key := blob.Name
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
			"size":          blob.Properties.ContentLength,
			"storageClass":  nonEmpty(blob.Properties.AccessTier, "STANDARD"),
			"modifiedAt":    azureTimeToRFC3339(blob.Properties.LastModified),
			"isFolder":      false,
			"etag":          trimQuotes(blob.Properties.Etag),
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

	nextMarker := strings.TrimSpace(listing.NextMarker)
	return map[string]interface{}{
		"items": items,
		"nextCursor": map[string]interface{}{
			"value":   nextMarker,
			"hasMore": nextMarker != "",
		},
		"profileRegion": p.Region,
	}, nil
}

func azureGetBucketAdminState(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, _, _, err := azureBucketClient(params)
	if err != nil {
		return nil, err
	}
	return map[string]interface{}{
		"bucketName":              bucketName,
		"versioningEnabled":       false,
		"versioningStatus":        "",
		"objectLockEnabled":       false,
		"lifecycleEnabled":        false,
		"policyAttached":          false,
		"corsEnabled":             false,
		"encryptionEnabled":       false,
		"encryptionSummary":       "Not configured",
		"objectLockMode":          nil,
		"objectLockRetentionDays": nil,
		"tags":                    map[string]string{},
		"lifecycleRules":          []map[string]interface{}{},
		"lifecycleJson":           `{"Rules":[]}`,
		"policyJson":              "{}",
		"corsJson":                "[]",
		"encryptionJson":          "{}",
		"apiCalls":                []map[string]interface{}{},
	}, nil
}

func azureGetObjectDetails(params map[string]interface{}) (map[string]interface{}, error) {
	p, bucketName, client, ctx, err := azureBucketClient(params)
	if err != nil {
		return nil, err
	}
	ctx, err = encryptedAzureContext(params, p, ctx, false)
	if err != nil {
		return nil, err
	}

	key := asString(params["key"])
	if key == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and object key are required for object inspection."}
	}

	apiCalls := make([]map[string]interface{}, 0, 1)
	debugEvents := []map[string]interface{}{
		{
			"timestamp": serializeTimePtr(time.Now().UTC()),
			"level":     "DEBUG",
			"message":   fmt.Sprintf("Fetching object diagnostics for %s/%s.", bucketName, key),
		},
	}

	started := time.Now()
	resp, headErr := client.do(ctx, http.MethodHead, bucketName, key, nil, nil, nil)
	status := "ERROR"
	if headErr == nil {
		status = "200"
	}
	apiCalls = append(apiCalls, map[string]interface{}{
		"timestamp": serializeTimePtr(time.Now().UTC()),
		"operation": "GetBlobProperties",
		"status":    status,
		"latencyMs": int(time.Since(started).Milliseconds()),
	})
	if headErr != nil {
		return nil, headErr
	}
	drainAndClose(resp.Body)

	metadata := map[string]string{}
	for name, values := range resp.Header {
		lower := strings.ToLower(name)
		if strings.HasPrefix(lower, "x-ms-meta-") && len(values) > 0 {
			metadata[lower[len("x-ms-meta-"):]] = values[0]
		}
	}
	headers := map[string]string{
		"ETag":           trimQuotesString(resp.Header.Get("ETag")),
		"Content-Length": resp.Header.Get("Content-Length"),
		"Content-Type":   resp.Header.Get("Content-Type"),
		"Storage-Class":  resp.Header.Get("x-ms-access-tier"),
		"Cache-Control":  resp.Header.Get("Cache-Control"),
	}
	if lastModified := strings.TrimSpace(resp.Header.Get("Last-Modified")); lastModified != "" {
		headers["Last-Modified"] = azureTimeToRFC3339(lastModified)
	}
	for name, value := range headers {
		if strings.TrimSpace(value) == "" {
			delete(headers, name)
		}
	}
	debugEvents = append(debugEvents, map[string]interface{}{
		"timestamp": serializeTimePtr(time.Now().UTC()),
		"level":     "INFO",
		"message":   fmt.Sprintf("Loaded metadata and %d tag(s) for %s.", 0, key),
	})
	result := map[string]interface{}{
		"key":         key,
		"metadata":    metadata,
		"headers":     headers,
		"tags":        map[string]string{},
		"debugEvents": debugEvents,
		"apiCalls":    apiCalls,
		"debugLogExcerpt": []string{
			fmt.Sprintf("Resolved endpoint %s.", client.base.String()),
			fmt.Sprintf("Completed HEAD diagnostics for %s/%s.", bucketName, key),
		},
		"rawDiagnostics": map[string]interface{}{
			"bucketName":  bucketName,
			"engineState": "healthy",
		},
	}
	if encryption := azureObjectEncryption(resp.Header); encryption != nil {
		result["encryption"] = encryption
	}
	return result, nil
}

func azureCreateFolder(params map[string]interface{}) (map[string]interface{}, error) {
	p, bucketName, client, ctx, err := azureBucketClient(params)
	if err != nil {
		return nil, err
	}
	ctx, err = encryptedAzureContext(params, p, ctx, false)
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
	if err = client.putBlob(ctx, bucketName, key, nil, nil); err != nil {
		return nil, err
	}
	return map[string]interface{}{"created": true, "key": key}, nil
}

func azureCopyObject(params map[string]interface{}) (map[string]interface{}, error) {
	p, err := parseProfile(asMap(params["profile"]))
	if err != nil {
		return nil, err
	}
	if p.AuthMode == "azureDefault" {
		return nil, &sidecarError{Code: "unsupported_feature", Message: "Azure identity copy requires source delegation; use the Python advanced adapter."}
	}
	sourceBucket := strings.TrimSpace(asString(params["sourceBucketName"]))
	sourceKey := asString(params["sourceKey"])
	destinationBucket := strings.TrimSpace(asString(params["destinationBucketName"]))
	destinationKey := asString(params["destinationKey"])
	if sourceBucket == "" || sourceKey == "" || destinationBucket == "" || destinationKey == "" {
		return nil, &sidecarError{Code: "invalid_config", Message: "Copy source and destination are required."}
	}
	client, ctx, err := buildAzureClient(p)
	if err != nil {
		return nil, err
	}
	plainContext := ctx
	ctx, err = encryptedAzureContext(params, p, ctx, true)
	if err != nil {
		return nil, err
	}

	sourceHead, headErr := client.do(plainContext, http.MethodHead, sourceBucket, sourceKey, nil, nil, nil)
	if headErr != nil {
		return nil, headErr
	}
	sourceETag := sourceHead.Header.Get("ETag")
	drainAndClose(sourceHead.Body)
	if sourceETag == "" {
		return nil, &sidecarError{Code: "unsupported_feature", Message: "Source has no validator; a consistent copy cannot be guaranteed."}
	}
	source := client.urlFor(sourceBucket, sourceKey)
	source.RawQuery = client.sas
	sourceURL := source.String()
	resp, err := client.do(ctx, http.MethodPut, destinationBucket, destinationKey, nil, map[string]string{
		"x-ms-copy-source":     sourceURL,
		"x-ms-source-if-match": sourceETag,
	}, nil)
	if err != nil {
		return nil, err
	}
	copyStatus := strings.ToLower(strings.TrimSpace(resp.Header.Get("x-ms-copy-status")))
	copyID := resp.Header.Get("x-ms-copy-id")
	if copyID == "" {
		drainAndClose(resp.Body)
		return nil, &sidecarError{Code: "unknown", Message: "Azure copy identity missing; source retained."}
	}
	drainAndClose(resp.Body)
	copyTimeout := asInt(params["copyTimeoutSeconds"])
	if copyTimeout == 0 {
		copyTimeout = 300
	}
	copyTimeout = max(5, min(3600, copyTimeout))
	copyContext, cancelObservation := context.WithTimeout(ctx, time.Duration(copyTimeout)*time.Second)
	defer cancelObservation()
	for delay := azureCopyPollInterval; copyStatus == "pending"; delay = min(2*time.Second, delay*2) {
		select {
		case <-copyContext.Done():
			return nil, &sidecarError{Code: "timeout", Message: "Azure copy observation timed out; source retained. Inspect the destination copy before retrying."}
		case <-time.After(delay):
		}

		head, headErr := client.do(copyContext, http.MethodHead, destinationBucket, destinationKey, nil, nil, nil)
		if headErr != nil {
			return nil, headErr
		}
		if head.Header.Get("x-ms-copy-id") != copyID {
			drainAndClose(head.Body)
			return nil, &sidecarError{Code: "object_conflict", Message: "Azure copy identity changed; source retained."}
		}
		copyStatus = strings.ToLower(strings.TrimSpace(head.Header.Get("x-ms-copy-status")))
		drainAndClose(head.Body)
	}
	if copyStatus != "success" {
		code := "unknown"
		if copyStatus == "pending" {
			code = "timeout"
		}
		return nil, &sidecarError{
			Code:    code,
			Message: fmt.Sprintf("Azure copy not confirmed (%q); source retained. Inspect destination before retrying.", copyStatus),
		}
	}
	return map[string]interface{}{"successCount": 1, "failureCount": 0, "failures": []interface{}{}, "sourceETag": sourceETag}, nil
}

func azureMoveObject(params map[string]interface{}) (map[string]interface{}, error) {
	if strings.TrimSpace(asString(params["sourceBucketName"])) == strings.TrimSpace(asString(params["destinationBucketName"])) && asString(params["sourceKey"]) == asString(params["destinationKey"]) {
		return nil, &sidecarError{Code: "invalid_config", Message: "Move source and destination must differ."}
	}
	result, err := azureCopyObject(params)
	if err != nil {
		return nil, err
	}
	p, err := parseProfile(asMap(params["profile"]))
	if err != nil {
		return nil, err
	}
	client, ctx, err := buildAzureClient(p)
	if err != nil {
		return nil, err
	}
	response, err := client.do(ctx, http.MethodDelete, asString(params["sourceBucketName"]), asString(params["sourceKey"]), nil, map[string]string{"If-Match": asString(result["sourceETag"])}, nil)
	if err != nil {
		return nil, err
	}
	drainAndClose(response.Body)

	return result, nil
}

func azureDeleteObjects(params map[string]interface{}) (map[string]interface{}, error) {
	_, bucketName, client, ctx, err := azureBucketClient(params)
	if err != nil {
		return nil, err
	}
	keys := asStringSlice(params["keys"])
	if len(keys) == 0 {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and keys are required."}
	}
	var mu sync.Mutex
	successCount := 0
	failures := make([]map[string]interface{}, 0)
	semaphore := make(chan struct{}, azureDeleteConcurrency)
	var wg sync.WaitGroup
	for _, key := range keys {
		wg.Add(1)
		semaphore <- struct{}{}
		go func(key string) {
			defer wg.Done()
			defer func() { <-semaphore }()
			deleteErr := client.deleteBlob(ctx, bucketName, key)
			mu.Lock()
			defer mu.Unlock()
			if deleteErr == nil || isAzureNotFound(deleteErr) {
				successCount++
				return
			}
			code := "unknown"
			message := deleteErr.Error()
			var sideErr *sidecarError
			if errors.As(deleteErr, &sideErr) {
				message = sideErr.Message
				if azureCode := asString(sideErr.Details["azureCode"]); azureCode != "" {
					code = azureCode
				} else {
					code = sideErr.Code
				}
			}
			failures = append(failures, map[string]interface{}{
				"target":  key,
				"code":    nonEmpty(code, "unknown"),
				"message": nonEmpty(message, "Unknown delete error."),
			})
		}(key)
	}
	wg.Wait()
	return map[string]interface{}{
		"successCount": successCount,
		"failureCount": len(failures),
		"failures":     failures,
	}, nil
}

func azureStartUpload(params map[string]interface{}) (result map[string]interface{}, err error) {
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
	p, bucketName, client, ctx, err := azureBucketClient(params)
	if err != nil {
		return nil, err
	}
	ctx, err = encryptedAzureContext(params, p, transferContext(params, ctx), false)
	if err != nil {
		return nil, err
	}

	prefix := asString(params["prefix"])
	filePaths := asStringSlice(params["filePaths"])
	objectKeyByPath := asStringMap(params["objectKeyByPath"])
	if len(filePaths) == 0 {
		return nil, &sidecarError{Code: "invalid_config", Message: "Bucket name and file paths are required."}
	}
	thresholdBytes := azureSingleShotMaxBytes
	chunkBytes := azureBlockSizeBytes
	if ce != nil {
		thresholdBytes = int64(maxInt(asInt(params["multipartThresholdMiB"]), 1, 32)) * 1024 * 1024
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
		sources[filePath] = info
		totalBytes += storedSize
		if storedSize >= thresholdBytes {
			usesMultipart = true
			chosen, sizingErr := azureBlockSizing(storedSize, int64(asInt(params["multipartChunkMiB"]))*1024*1024)
			if sizingErr != nil {
				return nil, sizingErr
			}
			partsTotal += int((storedSize + chosen - 1) / chosen)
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
			chunkBytes, err = azureBlockSizing(fileSize, int64(asInt(params["multipartChunkMiB"]))*1024*1024)
			if err != nil {
				handle.Close()
				return nil, err
			}
			partSize = chunkBytes
			count := int((fileSize + chunkBytes - 1) / chunkBytes)
			blockIDs := make([]string, count)
			nonce := make([]byte, 16)
			if _, err = rand.Read(nonce); err != nil {
				handle.Close()
				return nil, err
			}
			for index := range blockIDs {
				blockIDs[index] = base64.StdEncoding.EncodeToString([]byte(fmt.Sprintf("%x-%08d", nonce, index)))
			}
			var stateMu sync.Mutex
			err = parallelParts(ctx, count, transferConcurrency(p), func(workerCtx context.Context, index int) error {
				offset := int64(index) * chunkBytes
				length := minInt64(chunkBytes, fileSize-offset)
				resp, partErr := client.doReader(workerCtx, http.MethodPut, bucketName, targetKey, url.Values{"comp": {"block"}, "blockid": {blockIDs[index]}}, nil, length, func() io.Reader { return io.NewSectionReader(source, offset, length) })
				if partErr != nil {
					return partErr
				}
				drainAndClose(resp.Body)
				stateMu.Lock()
				defer stateMu.Unlock()
				bytesTransferred += length
				partsCompleted++
				partDone = partsCompleted
				if partsCompleted <= maxPartOutputLines {
					outputLines = append(outputLines, fmt.Sprintf("Uploaded part %d for %s.", index+1, info.Name()))
				}
				emitProgress(buildTransferJob(jobID, label, "upload", progressFraction(bytesTransferred, totalBytes), "running", bytesTransferred, totalBytes, transferStrategyLabel("upload", usesMultipart), info.Name(), len(filePaths), itemsCompleted, partSize, partDone, partCount, true, false, true, append([]string{}, outputLines...)))
				return nil
			})
			if err != nil {
				handle.Close()
				return nil, err
			}
			if err = verifyUploadSource(handle, filePath, sources[filePath]); err != nil {
				handle.Close()
				return nil, err
			}
			blockListXML := &strings.Builder{}
			blockListXML.WriteString(`<?xml version="1.0" encoding="utf-8"?><BlockList>`)
			for _, blockID := range blockIDs {
				blockListXML.WriteString("<Latest>" + blockID + "</Latest>")
			}
			blockListXML.WriteString("</BlockList>")
			if err := ctx.Err(); err != nil {
				handle.Close()
				return nil, err
			}
			resp, commitErr := commitTransfer(ctx, func(commitCtx context.Context) (*http.Response, error) {
				return client.do(commitCtx, http.MethodPut, bucketName, targetKey, url.Values{"comp": {"blocklist"}}, map[string]string{"Content-Type": "application/xml"}, []byte(blockListXML.String()))
			})
			if commitErr != nil {
				handle.Close()
				return nil, commitErr
			}
			drainAndClose(resp.Body)
		} else {
			response, uploadErr := commitTransfer(ctx, func(commitCtx context.Context) (*http.Response, error) {
				return client.doReader(commitCtx, http.MethodPut, bucketName, targetKey, nil, map[string]string{"x-ms-blob-type": "BlockBlob"}, fileSize, func() io.Reader { return io.NewSectionReader(source, 0, fileSize) })
			})
			if response != nil {
				drainAndClose(response.Body)
			}
			if err = uploadErr; err != nil {
				handle.Close()
				return nil, err
			}
			bytesTransferred += fileSize
		}
		if err = verifyUploadSource(handle, filePath, sources[filePath]); err != nil {
			handle.Close()
			return nil, err
		}
		handle.Close()
		itemsCompleted++
		outputLines = append(outputLines, fmt.Sprintf("Finished uploading %s.", info.Name()))
		emitProgress(buildTransferJob(jobID, label, "upload", progressFraction(bytesTransferred, totalBytes), "running", bytesTransferred, totalBytes, transferStrategyLabel("upload", usesMultipart), info.Name(), len(filePaths), itemsCompleted, partSize, partDone, partCount, true, false, true, append([]string{}, outputLines...)))
	}
	outputLines = append(outputLines, fmt.Sprintf("Uploaded %d file(s) into %s.", len(filePaths), bucketName))
	return buildTransferJob(jobID, label, "upload", 1, "completed", bytesTransferred, totalBytes, transferStrategyLabel("upload", usesMultipart), filepath.Base(filePaths[len(filePaths)-1]), len(filePaths), itemsCompleted, partSize, partDone, partCount, false, false, false, outputLines), nil
}

func azureStartDownload(params map[string]interface{}) (result map[string]interface{}, err error) {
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
	p, bucketName, client, ctx, err := azureBucketClient(params)
	if err != nil {
		return nil, err
	}
	ctx, err = encryptedAzureContext(params, p, transferContext(params, ctx), false)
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
	for _, key := range keys {
		head, headErr := client.do(ctx, http.MethodHead, bucketName, key, nil, nil, nil)
		if headErr != nil {
			return nil, headErr
		}
		size, _ := strconv.ParseInt(head.Header.Get("Content-Length"), 10, 64)
		drainAndClose(head.Body)
		if ce != nil {
			if _, err = agePlaintextLength(ce.headerLength, size); err != nil {
				return nil, err
			}
		}
		objectSizes[key] = size
		validators[key] = head.Header.Get("ETag")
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
				resp, getErr := client.do(workerCtx, http.MethodGet, bucketName, key, nil, map[string]string{
					"Range": fmt.Sprintf("bytes=%d-%d", start, start+length-1), "If-Match": validators[key],
				}, nil)
				if getErr != nil {
					return nil, getErr
				}
				if resp.StatusCode != http.StatusPartialContent || resp.Header.Get("Content-Range") != fmt.Sprintf("bytes %d-%d/%d", start, start+length-1, size) {
					resp.Body.Close()
					return nil, fmt.Errorf("download range mismatch; partial file discarded")
				}
				if received := resp.Header.Get("ETag"); received != "" && validators[key] != "" && received != validators[key] {
					resp.Body.Close()
					return nil, fmt.Errorf("download source changed during range request; partial file discarded")
				}
				return resp.Body, nil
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
			count := int((size + chunkBytes - 1) / chunkBytes)
			var stateMu sync.Mutex
			err = parallelParts(ctx, count, transferConcurrency(p), func(workerCtx context.Context, index int) error {
				start := int64(index) * chunkBytes
				end := minInt64(start+chunkBytes, size) - 1
				copied, copyErr := downloadRangeWithRetry(workerCtx, handle, start, end-start+1, p.MaxAttempts, func() (io.ReadCloser, error) {
					resp, getErr := client.do(workerCtx, http.MethodGet, bucketName, key, nil, map[string]string{"Range": fmt.Sprintf("bytes=%d-%d", start, end), "If-Match": validators[key]}, nil)
					if getErr != nil {
						return nil, getErr
					}
					if resp.StatusCode != http.StatusPartialContent || resp.Header.Get("Content-Range") != fmt.Sprintf("bytes %d-%d/%d", start, end, size) {
						resp.Body.Close()
						return nil, fmt.Errorf("download range mismatch; partial file discarded")
					}
					if received := resp.Header.Get("ETag"); received != "" && validators[key] != "" && received != validators[key] {
						resp.Body.Close()
						return nil, fmt.Errorf("download source changed during range request; partial file discarded")
					}
					return resp.Body, nil
				})
				if copyErr != nil {
					return copyErr
				}
				stateMu.Lock()
				defer stateMu.Unlock()
				bytesTransferred += copied
				partsCompleted++
				partDone = partsCompleted
				if partsCompleted <= maxPartOutputLines {
					outputLines = append(outputLines, fmt.Sprintf("Downloaded byte range %d-%d for %s.", start, end, key))
				}
				if progressGate.ready(false) {
					emitProgress(buildTransferJob(jobID, label, "download", progressFraction(bytesTransferred, totalBytes), "running", bytesTransferred, totalBytes, transferStrategyLabel("download", usesMultipart), key, len(keys), itemsCompleted, partSize, partDone, partCount, true, false, true, append([]string{}, outputLines...)))
				}
				return nil
			})
			if err != nil {
				handle.Close()
				return nil, err
			}

		} else {
			resp, getErr := client.do(ctx, http.MethodGet, bucketName, key, nil, map[string]string{"If-Match": validators[key]}, nil)
			if getErr != nil {
				handle.Close()
				return nil, getErr
			}
			buffer := make([]byte, minInt64(chunkBytes, 1024*1024))
			for {
				readBytes, readErr := resp.Body.Read(buffer)
				if readBytes > 0 {
					if _, writeErr := handle.Write(buffer[:readBytes]); writeErr != nil {
						resp.Body.Close()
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
					resp.Body.Close()
					handle.Close()
					return nil, readErr
				}
			}
			resp.Body.Close()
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

func buildAzureBenchmarkExecutor(p profile, bucketName string, counters *benchmarkCounters) (*benchmarkExecutor, error) {
	client, ctx, err := buildAzureClient(p)
	if err != nil {
		return nil, err
	}
	return &benchmarkExecutor{
		putReader: func(key string, payload io.ReadSeeker, size int64) error {
			resp, err := client.doReader(benchmarkRequestContext(ctx, counters), http.MethodPut, bucketName, key, nil, map[string]string{"x-ms-blob-type": "BlockBlob"}, size, func() io.Reader { return struct{ io.Reader }{payload} })
			if resp != nil {
				drainAndClose(resp.Body)
			}
			return err
		},
		getReader: func(key string) (io.ReadCloser, error) {
			resp, err := client.do(benchmarkRequestContext(ctx, counters), http.MethodGet, bucketName, key, nil, nil, nil)
			if err != nil {
				return nil, err
			}
			return resp.Body, nil
		},
		deleteOne: func(key string) error {
			return client.deleteBlob(benchmarkRequestContext(ctx, counters), bucketName, key)
		},
		deleteBatch: nil,
	}, nil
}
