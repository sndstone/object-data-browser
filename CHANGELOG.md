# Changelog

## 2.4.2 (Build 7) — Benchmark details and run comparison

- Compare two runs in History. See which settings changed and whether a stopped run contains only partial results.
- Inspect throughput and latency over time alongside per-operation percentiles, object sizes and checksum results. Export results as CSV or JSON.
- Restore workload defaults and validate thread counts against each desktop engine’s limits before starting a run.
- Review S3 conformance checks by phase, filter the compatibility matrix to differences and see the cleanup outcome.
- Reduce benchmark scheduling, payload preparation and reporting overhead in the Go, Java, Python and both Rust engines.
- Improve transfer controls and keep bucket listings aligned with the selected connection when switching profiles.

## 2.4.1 (Build 6) — Transfer cancellation and object administration

- Cancel uploads and downloads from Jobs. Queued files stop, and the active transfer reports its final outcome after cleanup.
- View and copy full S3 object and prefix URLs with custom ports and escaped keys.
- Configure CORS, lifecycle rules, and bucket policies with templates or custom JSON. Edit content headers on one object or a checked selection.
- Select all matching loaded objects or clear the checkboxes beside Name. The inspector resizes with the object list, and its tabs adapt to the available space.
- S3 conformance exercises listing limits, owner headers, conditional requests, ranges, and response overrides. Accepted inputs that the endpoint ignores are recorded as compatibility losses.

## 2.4.0 (Build 5) — Rust Raw HTTP S3 Engine & Desktop S3 API Conformance Suite

### Engines
- Added a desktop-only **Rust Raw HTTP Engine** (`rust-raw`, built on Hyper 1 + rustls + custom SigV4, with zero AWS SDK dependency) for S3 and S3-compatible profiles. Bundled alongside Rust AWS SDK, Go, Python and Java engines on desktop; mobile builds do not include it.

### Packaging
- Windows MSI installers (x64 and ARM64) now install strictly in userspace (`%LOCALAPPDATA%\Programs\Object Data Browser`, `perUser` / `InstallPrivileges="limited"`) so installing or updating never requires Administrator / UAC elevation.
- Added a standalone single-file portable Windows x64 executable (`object-data-browser-windows-2.4.0-build5-x64-portable.exe`) built with a zero-dependency Go GUI launcher (`packaging/windows/portable-launcher/`) that extracts into a verified userspace cache (`%LOCALAPPDATA%\ObjectDataBrowserPortable\`) on first launch and starts immediately on subsequent runs with no admin privileges required.
- New desktop engine method `s3ConformanceOp` performs one S3 operation through the Python, Go, Rust AWS SDK and Java engines with one attempt, checksums only on request and no redirect following.
- The Java engine no longer redacts pagination cursors whose field names contain "token", such as `NextContinuationToken`; credential fields remain redacted.
- The Rust AWS SDK engine's conformance client trusts a profile's CA bundle.

### Benchmark & S3 API Conformance
- The desktop Benchmark workspace has an **S3 API conformance** mode beside the performance benchmark. It checks an S3 endpoint against the AWS S3 API specification through the Python, Go, Rust AWS SDK and Java engines, one engine or several for comparison, and records the latency of every call. Mobile builds do not include it.
- Live status updates stream across all tabs during a run with elapsed time, overall and per-engine progress, queued/running/completed engine status chips, and live streaming into both the Results view and the Compatibility Matrix.
- Added a **Compatibility matrix** view (for one or more engines) with an engine summary table (Pass/Fail/Deviation/Unsupported/Skipped/Error, Phase 1 gate, mean/p50/p95 ms, teardown), Check × Engine status matrix with phase/discrepancy/problem filters, and direct **Export CSV**, **Export Markdown**, **Export JSON** (with `compatibilityMatrix`) and **Copy Matrix** actions.
- Checks run in stages on temporary buckets: a standard bucket before and after versioning is enabled, then an Object Lock bucket with short GOVERNANCE retention, legal holds and an optional 5-second COMPLIANCE lock. Teardown releases holds, bypasses governance retention, aborts uploads, deletes every version and removes the buckets, unless you keep them for inspection after failures.
- Each check shows the AWS expectation and every Expected-vs-Actual comparison. Reports and matrices never contain credentials, customer keys or presigned URLs. A headless runner (`tool/s3_conformance.dart`) runs the same suite and writes JSON, Markdown and CSV matrix files. See `docs/s3-api-conformance-spec.md`.

## 2.4.0 — review fixes, provider templates, encryption and Google Cloud Storage

### Fixes
- A share link is attached only to the object it was generated for. Changing the selection before the link returns no longer shows it on another object.
- An upload keeps the bucket and folder that were open when it was started, even if you navigate while files are still being prepared.
- With API logging on, the Python engine no longer reads streamed download bodies into its log, which had buffered whole downloads and could break them.
- Go and Java no longer stop a slow but progressing transfer at a fixed total time. A stalled connection still fails within the read timeout.
- Go retries an interrupted download range instead of discarding the whole download. Java waits for transfer workers to stop before reporting the result.
- Changing an unrelated setting no longer resets the benchmark draft. Cancelling a profile export no longer writes a file. Breadcrumbs keep prefixes that contain empty segments. Inspector "current object" actions act on the inspected object only.
- A denied HEAD with no error body no longer crashes Java's error mapping.
- Java preserves object names, pagination cursors and request IDs that contain short credential text while continuing to redact credential fields and encryption keys.

### Interface
- Settings captions, helper text and responsive layouts stay readable at larger UI scales and on narrow screens.
- Desktop Upload opens a menu beneath its button; compact layouts retain the upload sheet.
- Jobs filters (Running, Failed, All) push as one panel with the same timing as the workspaces, including to and from an empty filter.
- Dialogs keep their text fields alive until the closing animation ends.

### Performance and memory
- Retained API trace bodies are bounded. The inspector's Events tab builds only visible rows. Open dialogs no longer rebuild on unrelated progress updates. A loading surface appears before credentials are read at startup.
- Python recoverable downloads stream to disk instead of holding whole ranges. Finished Python benchmarks release their payload cache. Python, Java and Rust bound queued requests and input frame size. Rust's request dispatch no longer reserves a megabyte of stack per request.

### Providers
- The profile editor offers provider templates for 21 services that prefill the endpoint, region and addressing style.
- Google Cloud Storage can be used natively with a service-account key on desktop (Python and Go engines).

### Encryption (optional, off by default)
- Build 4 keeps key-file sync changes pending unless the endpoint can safely enforce conditional writes. Currently, automatic writes are enabled for standard AWS S3 endpoints with TLS verification. Compatible stores can still merge the bucket's copy locally or import earlier versions.
- Passphrase rotation survives interrupted sync and restart. Recovery offers an explicit choice when the bucket uses a different passphrase.
- Bucket encryption now checks the live configuration on JSON save and after delete confirmation, and displays unreadable configuration as unavailable.
- Vault rules can encrypt names deterministically per folder, or use a strict policy with a fresh random name for each upload; unlocked names appear in the browser and decrypted downloads.
- A generated vault or customer key is shown before it is saved, with Copy and "Generate another"; import fields can be revealed, and the key-file dialog can generate a random passphrase.
- Mobile: a vault upload into a folder now lands in that folder instead of the bucket root.
- Copies into a vault location accept only verified empty folder markers. Use the encrypted upload workflow for files coming from outside the vault. Version-history copies into a vault location are refused.
- A name with spaces, control characters, a backslash or a leading slash that an engine could rewrite into a vault location is refused instead of being uploaded, copied or created unencrypted there.
- The benchmark and the test-data tool refuse to write their unencrypted generated data into a vault location.
- With the key file locked, a folder name typed into the prefix filter of a name-encrypting location is no longer sent to the provider; the filter asks you to unlock instead.
- The bucket encryption form saves only after it has read the current server configuration; a failed read no longer lets it overwrite a change made elsewhere.
- "Bucket encryption" is now a form: choose SSE-S3, SSE-KMS or DSSE-KMS as the bucket default, and turn on vault encryption for the bucket in one step. "Edit as JSON" remains for everything the form does not cover.
- Settings → Encryption lists each connection's upload encryption and vault rules with an Edit button, and ends with a setup guide for SSE-S3, SSE-KMS, DSSE-KMS, SSE-C, Azure and vault encryption.
- Provider-side encryption on upload, copy and folder creation: SSE-S3, SSE-KMS, DSSE-KMS and customer keys (SSE-C) for S3; encryption scopes and customer-provided keys for Azure. All four desktop engines support the S3 modes; Python, Go and mobile support the Azure modes. The inspector shows an object's encryption.
- Client-side encryption for chosen buckets or prefixes, using the standard age format, in all four desktop engines and on Android and iOS. Encrypted objects stay readable outside the app with the `age` tool and the vault key.
- Encryption keys are kept in a passphrase-protected key file that can be backed up and imported on another machine.
- The key file can sync through one bucket you assign. Changes made on two devices merge per key instead of overwriting each other, and with bucket versioning on, earlier key files can be listed and keys brought back from them.

## 2.3.5 — performance, S3 safety and adaptive dialogs

### Transfers and resource use
- Batch mobile S3 selection deletes at the 1,000-entry API limit and retain per-object and partial-batch failures. Go and Rust enforce the same limit.
- Run mobile download ranges and desktop download metadata preflight with bounded concurrency, retaining source validators, range checks, retry isolation and atomic publication.
- Show mobile transfer progress during a file, support in-flight cancellation, stop queued work after uncertain outcomes, and stream generated mobile test data without full temporary payload files.
- Bound transfer workers, queued tasks, logs, query datasets, preview images and cached runtime state. Package smaller relocatable Python and Java runtimes with pinned Python dependencies.
- Keep unrelated Settings, Benchmark and Event Log content stable during progress updates, cache benchmark timeline ordering, and improve motion continuity and reduced-motion handling.

### S3 correctness
- Preserve exact object keys during moves and distinguish versions pinned for copying from versions explicitly selected for permanent deletion. Report a completed copy and retained source when deletion cannot be confirmed.
- Preserve ACL and Object Lock settings during metadata/header rewrites, or stop before mutation when the required settings cannot be read safely.
- Support historical same-key restores on mobile, including the literal `null` version; handle encoded history keys, XML-safe listings, bucket pagination and explicit Signature V4 signing.
- Use compatible-endpoint checksum defaults, honor explicit AssumeRole source credentials, and recover safe mobile reads from trusted AWS bucket-region corrections.
- Omit restore expiration for Intelligent-Tiering archives and reject retrieval tiers unsupported by Deep Archive.

### Dialogs and mobile readiness
- Add keyboard-aware bucket/prefix forms, full-height phone JSON editors, stacked tag fields, spaced header inputs, retained drafts, dirty-change confirmation and inline save errors.
- Add focused AWS object and Azure directory rename dialogs, validate names and key lengths, require typed force-delete confirmation, and reset lifecycle approval whenever its inputs change.
- Apply UI scale and motion preferences to modal routes, enlarge touch menu rows, cap benchmark result windows and improve technical-field keyboard behavior.
- Update the universal iPhone/iPad target to iOS 15, use the app artwork for icons and launch screen, add privacy declarations, fix status-bar contrast, and support Command shortcuts on iPad.
- Stop foreground iOS transfers on backgrounding with a short cleanup window. Durable background resume and physical-device qualification remain follow-up work.

This release provides an Apple Silicon macOS 13+ development DMG only. The
minimum now matches the bundled Objective-C interop framework. It is ad-hoc
signed and not notarized; Developer ID signing and stable Keychain identity remain
required for a production macOS release.

## 2.3.4 — GUI review fixes

### Browser
- The bucket refresh, create-bucket and presign controls show their busy state again. The browser now rebuilds whenever any action starts or finishes, instead of watching a hand-maintained list that had fallen behind.
- The inspector button, Cmd/Ctrl+I and the object context menu decide how to show the inspector from the browser's own width. Windows of about 1,000–1,070 px, where the navigation rail leaves a tablet-width browser, now open the inspector dialog instead of silently changing a hidden setting.

### Settings and profiles
- Settings fields show "Saved" only after the write succeeds and report a failed write. Profile fields that only change the unsaved draft say "Draft", and the profile editor shows how many changes are unsaved.
- Unsaved profile drafts stay in memory when you leave Settings, so returning to Settings keeps them. Leaving Settings with unsaved changes asks whether to discard, keep editing or save them; a failed save keeps you in Settings. Drafts are never written to the state file.
- Keyboard shortcuts that open the Browser or Event Log from Settings take effect only if you confirm leaving, so choosing Keep editing does not leave a delayed action behind.

### Logs and accessibility
- The log text-size preference now multiplies the system text size instead of replacing it, so enlarged macOS or mobile text also enlarges log rows.
- Expanded API traces stay attached to their own request when new requests arrive above them.
- The compact section selector and ruler sliders keep their appearance but have 48 px touch targets on Android, iOS and phone-width windows.

## 2.3.3 — animated status banner

### Transfers
- The status banner now animates while a transfer is working. Single-file uploads and downloads, including multipart files, use a document that is scanned while it is being prepared and then fills with progress. Transfers with several files or objects use a row of multipart segments.
- The long preparation stage before the first bytes move is shown as its own animated state from the moment an upload or download starts, instead of a static icon with "Starting upload...".
- The banner keeps one indicator from preparation through completion. The percent appears inside it with fixed-width figures, consistent spacing replaces the cramped icon and percent label, and messages no longer repeat the percent.
- Pausing, resuming or cancelling a transfer keeps the transfer indicator in the banner and then shows the transfer's real state, instead of a generic action message and a green "Transfer paused." notice.
- After an upload's automatic object-list refresh, the banner returns to the completed transfer.

### Other banner activity
- Listing, deleting, quick changes and plain messages use animated glyphs. Listing shows how many objects have loaded, and deleting shows the object count.
- Benchmarks and exports use a bordered tile: benchmarks show their progress, and exports trace the tile border while the file is written.
- Bucket copies use the multipart segments with a copy icon until the copy ends.
- Working states change in place to done, failed, cancelled or partial results. All indicators respect reduced motion and stop animating when paused or finished.

## 2.3.2 — workspace and object preview redesign

### Object previews
- Added the Split preview: a compact object-details rail beside selectable source or image content, with collapsible file details on narrow windows and at larger text sizes.
- Simplified the inspector with counted Metadata, Headers and Tags disclosures, hover/focus copy actions, and a persistent Open preview action for loaded text and images.
- Added line numbers and horizontal scrolling for highlighted source, image zoom/fit controls, and retained bounded loading, truncation notices and the animated HTML source/static-page switch.
- Expanded previews retain the object identity and loaded content they opened, even if the selection behind the popup changes.

### Workspaces
- Reorganized Benchmark into Configure, Run, Results and History views so results no longer sit several screens below configuration on laptop windows.
- Show only benchmark controls that apply to the current run. Completed results cannot be overwritten by Pause, Resume or Stop.
- Reworked Jobs into a compact list with explicit selection, details and applicable actions. Fixed selection changes during rebuilds, clearer elapsed/remaining times, profile names and completed-task labels.
- Reorganized Settings navigation and descriptions, surfaced startup defaults, retained profile and engine selectors, and stopped empty legacy notes from appearing as unsaved edits.
- Tightened bucket and object layouts while preserving the existing visual style, left-menu icons, bucket search/add/refresh controls, and reduced-motion-aware transitions.

## 2.3.1 — macOS development prerelease

### Transfers and engines
- All four engines now limit manual multipart part sizes to 5 MiB–5 GiB and reject uploads over the S3 10,000-part or 50,000 GiB limits before any network work.
- Download publication lists the destination folder once when choosing a collision-free name, keeping case-insensitive collision, symlink and overwrite protections.
- The Python engine bounds queued upload parts, registers transfer jobs before the first progress event, and closes ranged responses on cancellation.

### Reliability
- Late inspector, version, preview, bucket-administration and version-page responses no longer overwrite a newer selection. Switching buckets during an administration refresh now loads the new bucket's settings.
- Queued profile saves capture the profiles as they were when the save started. Delete-result validation is linear: a 40,000-key result now takes about 5 ms instead of 960 ms.
- A failed object listing shows an error with Retry instead of an empty bucket.

### Interface
- Object browser: a clear-filter button, clearer inspector empty/loading/error states, a single-row list footer, an inline preview truncation notice, edge fades above the footer, and phone navigation labels that don't overflow.
- Settings: profile Save shows progress, blocks repeat clicks and makes a session-only result actionable with Retry. Numeric fields accept digits only, and timeout errors open the section that contains them.
- Benchmark and event log: theme-aware method and live-log colours with accessible contrast, shared empty states, screen-reader expanded states, larger switch and slider labels, and a time column that fits at 130% text scale.

## 2.3.0 — local development build

- Added bucket-aware access/ACL presets and lifecycle tiering presets, preserving advanced lifecycle fields.
- Added cross-endpoint bucket copy, resumable version-history copy with version mappings, and reviewed bucket-configuration copy with freshness checks.
- Added bounded stale-metadata delete recovery for proven non-versioned S3-compatible buckets; versioned and suspended buckets retain normal delete retries.
- Added object protection, metadata/content headers, archive restore, multipart administration, durable S3/Azure upload and download recovery, Azure account lifecycle/container protection, and ADLS directory administration.
- Improved benchmark streaming, cache bounds, continuous execution, actual retry/error metrics, and credential-free recovery across engines. Added a shared mobile REST adapter and benchmark runtime.
- Added repeatable MinIO/Azurite qualification and local S3 performance measurements. This build uses local verification and ad-hoc macOS signing; live-cloud and physical-device qualification are outside this build.

## Earlier unreleased iOS foundation

### iOS support
- Added an iOS 13+ Flutter target with a native AWS SDK for Swift engine bridge for S3-compatible and AWS S3 endpoints.
- Added iPhone/iPad browsing, object versions and metadata, core bucket/object mutations, transfers, presigned URLs, inspector tools, Files.app downloads, and profile export sharing.
- Added local-network privacy/ATS configuration, Keychain sharing entitlements, unsigned compile verification, signed IPA packaging configuration, and an iOS CI lane.
- Fixed simulator credential persistence guidance after confirming unsigned direct launches fail with Keychain error `-34018`; Keychain failures now retain their platform detail and direct users to an Xcode or provisioned launch instead of showing only a generic session warning.
- Generalized Android-only mobile UI and engine metadata branches so iOS uses the mobile layouts without desktop drag/drop or unsupported directory picking.
- The original native iOS benchmark/encryption gaps are covered by the shared mobile adapter in 2.3.0.

## 2.2.8

### Reliability and Settings
- Stage and validate downloads before publishing; preserve existing files on failure and offer keep-both or validated replacement on desktop.
- Require confirmed matching Azure copy success before move deletion, and reject same-object moves.
- Route Cancel to the action shown in details, preserve transfer counters, and report unconfirmed mutation outcomes honestly.
- Remove fabricated production benchmark metrics; separate profile Test, Save, activation, and startup preferences with durable save-failure feedback.
- Group Settings into six sections with one connection editor, effective transport controls, and capability guidance.
- Extract action/persistence/metric/destination helpers, pin Flutter 3.44.6, and add cross-engine safety and responsive Settings regressions.
- See [implementation and verification limits](docs/improvements-implementation-2026-09.md).

## 2.2.7

- Fixed Cancel for stalled bucket/object listings: stop waiting immediately, retain completed pages and ignore late responses or timeouts.
- Stop desktop listing processes and queued reads without interrupting transfer workers; cancellation also covers version/inspector reads in the listing workflow.
- Added regression coverage for the Cancel button, retry after cancellation, response races, process recovery and unaffected uploads.
- Build Linux packages against Ubuntu 20.04 / glibc 2.31 to target Linux Mint 20 and newer, with bundled-ELF compatibility checks and a headless startup smoke test.
- Added the backend/settings improvement plan and reproducible local review evidence. The other proposed backend fixes and settings redesign are not implemented in this release.

## 2.2.6

- Implemented the GUI improvement plan: consistent destructive confirmations, severity-aware banners, one debounced object search, desktop shortcuts and copy actions.
- Grouped inspector navigation, validated JSON/tag and settings editors, protected secret reveal, and retained profile drafts across settings sections.
- Added job status/rate/ETA and retry/cleanup controls, searchable Event Log filters, actionable empty states and accessible navigation.
- Improved phone scrolling and connection selection, dark-mode surfaces, object/version rows and live breadcrumbs; bundled Inter/Sora for offline typography.
- Added GUI regression/layout tests and a local render-review harness. See [the implementation ledger](docs/2.2.6-gui-implementation.md), including the G22 version-download engine follow-up.

## 2.2.5

### Testing feedback revision (build 2)
- Replaced the long View & actions menu with an expandable icon tray; Name, Modified and Size headers now sort directly and reverse direction on repeated clicks.
- Made bucket configuration, tools, events and sharing visible alongside inspector tabs.
- Aligned workspace, mobile browser and preview transitions with destination order; outgoing panels leave through the opposite edge.
- Split multi-file uploads into independently sized, sequential engine requests under one aggregate job, with nested per-file logs and truthful failure/cancellation outcomes.

- Simplified browser actions, explicit loaded-window search, separate Preview tab, contextual inspector, and genuine checkbox/range batch selection with destructive confirmation.
- Separated row density from accessible text sizing, organized settings into sections with visible save states, and simplified job summaries with honest progress/capabilities.
- Added short eased slide/fade transitions and reduced-motion support; cached the browser frame to avoid rebuilding it for unrelated task events.
- Fixed partial-delete reporting, job-owner control routing, bounded process admission/queues, operation deadlines, diagnostic redaction/bounds, and atomic recoverable metadata writes. Credentials remain in Keychain.
- Added bounded listing windows and isolated/cancellable large or regex queries, four-engine CI contract verification, loopback storage failure fixtures, and reliability regressions.
- Go/Rust live controls now explicitly report unsupported instead of fabricated success.

## 2.2.4 - 2026-07-20

### Benchmark workspace refresh
- Reworked the active-run dashboard with clearer run identity, status, progress, live throughput, latency, data-rate cards, output controls, and a terminal-style live log.
- Refined benchmark history and result presentation with denser summaries, clearer metric cards, and improved chart axes, smoothing, fills, markers, and stacked-series rendering.

### Per-run benchmark outputs
- Benchmark CSV, JSON, and log artifacts now write to a folder named after the run ID so repeated runs no longer overwrite earlier results.
- Applied the per-run output layout consistently across the Python, Go, Rust, Java, Android, and mock benchmark implementations.

## 2.2.3 - 2026-07-18

### Dynamic multipart sizing
- Uploads now choose an S3-compliant part size from the largest selected file, balancing parallel throughput with bounded worker memory and the 10 000-part limit.
- Automatic sizing is enabled by default. Disabling it restores the manual multipart chunk setting; downloads continue to use the manual range size.

### macOS credentials and expanded previews
- macOS credentials persist in Keychain-backed secure storage, and metadata-only imports no longer erase existing credentials.
- Profile credentials now use one versioned Keychain bundle, reducing post-update authorization to one prompt. Data Protection per-field items migrate with one bulk read, and unchanged settings no longer rewrite credentials.
- Fixed ad-hoc macOS packaging that sandboxed the app without provisioned Keychain access. Ad-hoc artifacts now restore legacy Keychain access, probe both historical Keychain modes during migration, and stop automatic listing with a direct error when hydration fails.
- macOS startup now recovers the newest profile metadata across sandboxed and unsandboxed Application Support locations, preventing an update from pairing valid Keychain items with an older empty profile list.
- Text and image previews can open in a larger dialog; text is selectable and scrollable, while images support pan and zoom.
- Recognized source files now use selectable syntax highlighting. Expanded HTML previews default to source and can switch to a static page render without executing scripts.
- Added a Developer ID release lane with an embedded provisioning profile, stable team-scoped Data Protection Keychain identity, hardened signing, DMG signing, and notarization. GitHub releases now fail closed when the required Apple signing secrets are missing instead of publishing an update-unsafe ad-hoc build.
- Signed releases migrate credentials from the legacy Keychain into the stable Data Protection Keychain bundle. Ad-hoc builds retain the reverse migration fallback for local development only.
- Upgraded secure storage to fix macOS `errSecParam` (`-50`) when updating an existing Keychain credential bundle; Android now explicitly targets API 23 or newer as required by the upgraded secure-storage implementation.
- Stopped issuing the legacy macOS Keychain bulk-read query that also returns `errSecParam` (`-50`) during startup migration. Older ad-hoc profiles now enter a safe one-time recovery state and can be consolidated by re-entering credentials and saving once.
- Credential-bearing profile imports now act as an explicit Keychain recovery operation, while metadata-only imports preserve existing secrets and generated exports remain credential-free.
- Added a separately persisted default endpoint selector beside the default engine setting; runtime endpoint switches no longer determine the next startup endpoint when a default is configured.

## 2.2.2 - 2026-07-07

### Fixed: release version metadata
- Updated the in-app version details, engine version fallbacks, and bundled engine catalog so the Settings version panel matches the packaged release.
- Bumped all engine-reported versions to 2.2.2 for this release.

## 2.2.1 - 2026-07-03

### Fixed: bucket and object context menus
- Restored right-click context menus for bucket rows and object rows so actions are anchored to the element under the pointer.
- Object row context menus select the target cheaply before offering inspect, folder open, download, presign, and delete actions.

## 2.2.0 - 2026-07-02

### Parallel large-file transfers (all engines)
- Multipart uploads now upload parts concurrently in the Python, Go, Rust, and Java engines with a bounded worker pool (up to 8 concurrent parts, capped by the profile's max concurrent requests).
- Ranged downloads fetch byte ranges concurrently and write them at the correct offsets into a pre-sized file.
- Go and Java no longer read the entire file into memory for multipart uploads; parts are read on demand with positional reads. Rust no longer buffers whole objects in memory on either path — uploads read per-part and downloads stream each range straight to disk.
- Failed multipart uploads are now aborted server-side (previously the Rust engine leaked incomplete multipart uploads on failure).
- Progress events, response shapes, and single-part paths are unchanged.

### Fixed: Python engine "token is malformed" on AWS S3
- When a profile had no session token, the Python engine serialized JSON `null` to the literal string "None" and sent it as `x-amz-security-token`, which AWS rejects with "the provided token is malformed or otherwise invalid". Session tokens are now only passed to the client when actually present, matching the other engines.

### Inspector tools now run natively on the selected engine
- "Put test data" and "Delete all" are real implementations in all four engines instead of Python-script stubs: put-testdata creates the configured objects/versions with a bounded worker pool; delete-all pages through object versions (falling back to plain listing where versioning is unsupported), batch-deletes with configurable batch size, workers, and delay, and reports counts, durations, and failures.
- Tool labels changed from "put-testdata.py"/"delete-all.py" to "put-testdata"/"delete-all"; whatever engine is selected performs the work.

### UI: anchored, downward-opening select menus
- All dropdown selectors (endpoint profile, backend engine, default engine, inspector placement, endpoint type, AWS region, filter/sort modes, page and copy-destination selectors) use a new shared `AppSelectField` widget.
- Menus now open anchored directly beneath the field and animate downward (fade + top-aligned expansion); when there is not enough room below, they flip and open upward from the field instead. The selected item is highlighted with a check mark and scrolled into view.

### UI: more compact desktop layout
- Reduced desktop chrome: header margins/padding 14→12, outer panel padding 14→12, panel gaps 10→8, bucket panel width 300→272, inspector section dividers 28→16, lifecycle card padding 12→10, resize handles 14→10.
- Desktop list tiles are now dense with compact visual density by default.

## 2.1.0 - 2026-06-12

### Azure Blob Storage support
- Added Azure Blob Storage as a third endpoint type alongside S3-compatible and AWS S3.
- Authentication uses the storage account name (access key field) and account access key (secret key field). An empty endpoint URL resolves to `https://<account>.blob.core.windows.net`; a custom URL supports Azurite and sovereign clouds.
- Implemented in the Go and Python engines via raw REST and Shared Key signing — no new runtime dependencies.
- Rust and Java engines return a clean `unsupported_feature` response with instructions to switch engine.
- S3-only features (versioning, presigned URLs, lifecycle/policy/CORS/encryption/tagging) are hidden in the UI for Azure profiles and rejected by engines.
- Containers map to buckets; folder markers are zero-byte blobs with a trailing `/`; objects upload single-shot under 64 MiB and use 16 MiB block uploads above that threshold.

### Benchmark — real parallel execution
- Fixed a serial-execution bug where the Go benchmark ran all operations in a single loop regardless of the thread count setting.
- Replaced with a true goroutine worker pool: mutex-guarded slot planning, lock-free per-op execution, and post-batch result aggregation.
- Per-tick batch cap raised from `threads × 8` (min 32) to `threads × 32` (max 8 192).
- Benchmark now works against Azure Blob Storage targets as well as S3.
- Added four benchmark presets to the UI — Quick check, Standard, Throughput stress (16/64 MiB objects, 128 threads, 5 min), and IOPS stress (4/16 KiB objects, 256 threads, 8 192-object pool).

### Performance — persistent engine processes
- The desktop engine host previously spawned a new engine process for every API call (fork/exec + Python interpreter startup per request). Engine processes are now persistent and pooled.
- Requests are matched to idle workers by request ID; a new worker is spawned only when all existing workers are busy. Crash recovery fails pending requests cleanly and respawns the process automatically. `dispose()` kills all child processes.

### Responsive layout overhaul
- Unified responsive breakpoints into a single `Breakpoints` class: phone < 700 px, tablet 700–1 199 px, desktop ≥ 1 200 px, wide ≥ 1 500 px.
- Breakpoints are window-width driven, so resizing a desktop window walks through the same layouts as physical device sizes — no separate "compact desktop" path.
- Tablet layout now docks the inspector below the object list with a resize handle instead of hiding it entirely.
- Wide desktop (≥ 860 px object panel) adds Storage Class and ETag columns to the object table.

### Performance hygiene
- In-memory event log capped at 5 000 entries (was unbounded).
- Per-page listing-progress notifications coalesced with an 80 ms debounce timer to prevent O(n) UI rebuilds on large buckets.

### Engine versions
- All four engines bumped to version 2.1.0.

## 2.0.17 - 2026-05-18

- Fixed compact desktop inspector resize bounds so small macOS and Windows windows no longer crash with invalid clamp arguments.
- Reworked the 700-1199px browser layout to prioritize object rows by moving the inspector and lesser-used object actions into nested menus.
- Hid the compact desktop drag-and-drop hint while preserving desktop drop uploads.
- Updated fresh-install defaults to 70% UI scale and 80% log text scale for denser mid-size layouts.
- Added macOS DMG packaging verification and refreshed app, sidecar, and packaging metadata.

## 2.0.16 - 2026-05-16

- Added folder-aware uploads that preserve relative object keys for backup-style transfers.
- Hid the benchmark workspace on Android and iOS navigation surfaces.
- Fixed Android platform-channel map normalization for bucket listing.

## 2.0.15 - 2026-05-08

- Renamed the application and packaging metadata to Object Data Browser.
- Updated release artifact names and documentation links for the object data pivot.
- Kept existing S3 workflows while preparing the app identity for broader object data sources.

## 2.0.14 - 2026-05-05

- Redesigned the app shell with a dark storage navigation rail, compact header controls, and a quieter white workspace canvas.
- Restyled bucket browsing, object listing, inspector panels, settings, tasks, tools, and event log surfaces around the new 0.2.14 design reference.
- Bumped app metadata to 2.0.14.

## 2.0.13 - 2026-05-05

- Improved settings readability and spacing for diagnostics and endpoint profile editing.
- Updated default UI scale to 75% and kept log text scale at 90%.
- Bumped app metadata to 2.0.13.

## 2.0.12 - 2026-04-28

- Added task/listing cancellation hooks so long bucket and object listings can stop cleanly and show partial results.
- Improved benchmark startup feedback, default throughput settings, and reduced-noise benchmark logging for heavier test runs.
- Refined desktop density, browser panel sizing, compact selectors, and mobile bucket-to-object navigation.
- Fixed Android profile import handling and Android version details so desktop-only dependencies and engines are filtered out.
- Bumped app metadata to 2.0.12.

## 2.0.10 - 2026-03-25

- Refined the Tasks tab selector hover and selection styling to remove the awkward square overlay artifact.
- Fixed the Inspector tab chips so the selected state no longer renders the broken default icon/check treatment.
- Bumped app, sidecar, and packaging metadata to 2.0.10.

## 2.0.9 - 2026-03-24

- Fixed the Android native bridge build issues and bumped app, sidecar, and packaging metadata to 2.0.9.

## 2.0.8 - 2026-03-22

- Improved Event Log and inspector trace rendering with grouped send/response cards.
- Added separate log text scaling and phone-oriented layout updates.
- Bumped app, sidecar, and packaging metadata to 2.0.8.

## 2.0.7 - 2026-03-16

- Promoted Tasks into a dedicated top-level workspace and expanded task detail cards for transfers, tools, and browser actions.
- Added richer transfer telemetry plumbing so desktop sidecars can stream detailed upload/download progress into the Tasks workspace.
- Improved browser create flows with a named Create prefix dialog, refined selected-profile readability, and expanded Windows Android APK build support.
- Bumped app, sidecar, and packaging metadata to 2.0.7.

## 2.0.6 - 2026-03-14

- Routed benchmark runs through the selected S3 profile so all sidecar engines execute real benchmark traffic.
- Updated the benchmark throughput area chart to stack per-operation metrics for total request visibility.
- Bumped app, sidecar, and packaging metadata to 2.0.6.

## 2.0.5 - 2026-03-12

- Improved browser object pagination with local 1000-item pages plus a show-all mode.
- Refined object, settings, task, and benchmark preview UX, including richer chart controls and preview image export.
- Bumped app, sidecar, and packaging metadata to 2.0.5.

## 2.0.4 - 2026-03-11

- Bump app, sidecar, and packaging metadata to 2.0.4.

## 2.0.3 - 2026-03-11

- Bump app, sidecar, and packaging metadata to 2.0.3.

## 2.0.0 - 2026-03-08

- Rebuilt the project as `Object Data Browser`, a Flutter-based cross-platform object data browser targeting Windows, macOS, Linux, and Android.
- Added a desktop sidecar engine model with packaged Python, Go, Rust, and Java engines, with the Python engine implemented as the first real S3 backend.
- Added Windows MSI packaging and engine staging so desktop releases bundle the app plus the engine sidecars under `engines/`.
- Added a benchmark workspace, adaptive navigation shell, clustered settings, and an Event Log workspace with export support.
- Added endpoint profile management with secure-secret integration points, profile testing, selection, creation, and deletion.
- Added bucket and object browsing flows with real Python-backed bucket listing, object listing, object details, versions, tags, headers, presigned URLs, and bucket admin inspection.
- Added bucket creation with versioning and object-lock options.
- Added transfer, diagnostics, debug logging, and busy-state feedback improvements so actions immediately show progress in the UI.
- Added portable bootstrap and build scripts that stage local toolchains and produce self-contained Windows artifacts.

## 1.x

- Legacy Python Tkinter object data browser implementation before the `Object Data Browser` rewrite.
