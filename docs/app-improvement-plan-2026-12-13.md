# Object Data Browser improvement plan

**13 December 2026 · v2.4.1+6 · main at `966be58`**

Start with the cases where the interface can show the wrong target, repeat a write, or report the wrong outcome. Then make large listings and cancellations responsive. Keep the existing visual language, lazy object rows, directional workspace navigation and custom activity indicators. The biggest design gains come from always showing what an action affects and keeping the result readable at the user's chosen scale.

## Implementation decisions

The [updated Flutter comparison](ui-preview-2026-12-13/index.html) shows the implemented layouts. Selection actions stay on the toolbar and wrap when space runs out. The original animations remain in place. Section 5 records the review findings for reference and is outside the approved changes.

## Recommended sequence

| Order | Work | Why now | Exit condition |
|---|---|---|---|
| 1 · Release priority | Listing identity, selection and partial results | A user can act on rows from a different location or query | The visible location, actionable rows and confirmed keys always agree |
| 2 · Release priority | Job outcomes, control errors and retries | Successful jobs can appear failed and successful files can be uploaded again | One job cannot change another's result. Retry lists exactly the files it will send |
| 3 · High | Large listings, cancellation and encrypted transfers | A status update can scan the whole list. Cancelling fans out work per file | Unchanged listings incur zero row reads on progress. Cancellation publishes bounded updates |
| 4 · High, can start alongside 2 | Object table, toolbar, navigation and forms | Important values and action targets disappear even at supported widths | Selection scope, dates, units and primary actions are readable and reachable |
| 5 · Deferred by request | Motion and interaction | Some surfaces move with animations off. An object change looks like tab navigation | Reduced motion settles immediately. Only the current surface accepts input |
| 6 · Follow-up | Reports, preview lifetime, shared implementation and documentation | Repeated work and parallel implementations create avoidable cost and drift | Reports match their stated scope. Caches and platform differences have explicit owners |

These are recommended delivery boundaries. Each change should include its regression tests. Avoid a controller-wide rewrite as a prerequisite.

## Evidence and limits

Gemini Neon through Google Antigravity reviewed design and motion. Claude Opus 5.5 reviewed state and reliability. GPT-6.3 Astra reviewed performance. I checked the findings against the current source, exercised the Flutter app with synthetic data, and compared the results with earlier reviews. The local HTML design studies were treated as concepts.

I ran Flutter 3.44.6 against an isolated copy of the current app. Analysis found no issues. The full existing Flutter suite passed **1,298 tests with 13 skipped**. Additional temporary probes exercised failure paths, counted operations and rendered the current browser at widths of 390, 820, 1280 and 1600 logical pixels, at both 100% and 150% UI scale. The fixture used the Windows target theme on a macOS Flutter test host. The 390 px result represents a narrow desktop window, not a physical phone.

**Reproduced** below means an observed result from those probes. **Source review** identifies code paths whose user impact needs validation. Counts are logical work, not release frame times, memory measurements or network throughput. No live storage account, native release build, device run or new engine benchmark was used. The existing [local S3 harness](local-s3-performance.md) measures the storage path separately from rendering.

## 1. Keep listings and actions attached to the right location

**Reproduced.** Hold profile A's bucket refresh, pick B, then release A. Only A was queried. B remained selected while A supplied the bucket and benchmark draft. Separately, opening a second bucket and failing its first page left the original file visible under the new bucket. The delete dialog checks for changes *after* opening, so that check alone cannot establish where an already stale row came from. No destructive operation was attempted.

**Change.** Give each navigation request a sequence number and capture the profile revision, engine, bucket, prefix and flat-view mode. Invalidate the old request before starting the next one. Coalesce successive picks to the latest destination and ensure it actually runs after an outstanding request drains. Apply the same check to capabilities, admin data, errors, cursors and tool defaults. A profile ID alone misses edits to the same profile.

- On a location change, clear the previous listing, selections and derived inspector state together. Keep the heading stable and show loading, failure with Retry, or a genuine empty state. Never show an upload invitation while the first page is pending.
- On a refresh of the same location, retain useful rows with a visible refresh or stale-data notice. Keep the existing cancellation behavior for completed pages. Check the listing identity again before dispatching a row or batch action.
- Test A → B → A, a same-ID endpoint edit, a slow capability response, failed and cancelled switches, and identical keys in two buckets. Assert the requested backend calls as well as the final UI.

[Profile and bucket switching](../apps/flutter_app/lib/controllers/app_controller.dart#L853) · [Object refresh](../apps/flutter_app/lib/controllers/app_controller.dart#L1012) · [Bucket selection](../apps/flutter_app/lib/controllers/app_controller.dart#L1293) · [Duplicate action handling](../apps/flutter_app/lib/controllers/app_controller.dart#L4762) · [Listing states](../apps/flutter_app/lib/browser/object_panel.dart#L227)

### Make Select All and pagination truthful

**Reproduced.** Starting with two rows, applying a regex matching one and immediately invoking Select All checked both while the worker was pending. A repeated continuation token produced a partial-result error internally, yet the task completed and the banner said “Listed 2 objects”. The synthetic repeated page also duplicated the row. The UI currently advertises 100,000 keys even when the configured window is smaller.

**Change.** Track the query revision that produced the displayed rows. Block Select All and range selection until that revision matches the applied query, including after a timeout. Clearly identify retained results. Keep the count of checked objects across pages visible and exclude folders. Report partial listings explicitly in the footer, banner and Jobs. Preserve valid rows, stop on a bad cursor and handle duplicate page boundaries without losing distinct folder and object entries. Show the configured window and explain that long keys can end it earlier.

**Acceptance.** Cover a pending regex, timeout, invalid filter, 4,999 and 5,000 rows, 1,000-row and non-page-aligned windows, repeated or missing cursors, and the next-window action. No previous result set can be bulk-selected under a new filter. A partial list never claims completeness.

[Query worker](../apps/flutter_app/lib/controllers/object_query.dart#L23) · [Selection](../apps/flutter_app/lib/controllers/app_controller.dart#L547) · [Pagination](../apps/flutter_app/lib/controllers/app_controller.dart#L1215) · [Window settings](../apps/flutter_app/lib/models/performance_settings.dart#L23) · [List all dialog](../apps/flutter_app/lib/browser/object_panel.dart#L122)

## 2. Make Jobs a reliable record of what happened

**Reproduced.** A successful listing returned its file but Jobs marked it failed when a simultaneous connection test failed. Both operations compare against a shared error counter. Separately, injected Pause and Resume errors escaped the controller, left an informational control message and produced zero error events.

**Change.** Give each [action scope](../apps/flutter_app/lib/controllers/action_scope.dart#L6) its own outcome and error. Propagate child failures only to the appropriate parent. Let only the active banner owner change the banner. Guard pause and resume for standalone jobs and upload batches, including the race where the job finishes first. Keep confirmed terminal results authoritative and make a real control error visible once.

**Acceptance.** Complete two actions in both orders with one failing. Test nested failure, late pause after completion, resume rejection and cancellation. The correct task fails, the other succeeds, and the UI has neither a stuck status nor an uncaught future.

[Pause and resume](../apps/flutter_app/lib/controllers/app_controller.dart#L2174) · [Error handling](../apps/flutter_app/lib/controllers/app_controller.dart#L4695) · [Task completion](../apps/flutter_app/lib/controllers/app_controller.dart#L4831) · [Transfer completion](../apps/flutter_app/lib/controllers/app_controller.dart#L4222)

### Retry only the work that still needs doing

**Reproduced.** In a three-file upload with only the middle file failing, Retry issued three more uploads. This can create extra versions, repeat transfer costs or create duplicate objects with randomized names.

**Change.** Record confirmed success, known failure, never started and uncertain outcome per child. Offer “Retry 1 failed file” and a separate option for unstarted files. Require destination reconciliation for uncertain outcomes. Keep enough session-only state to retry independently of log eviction. Register retry state when a batch is published, release it on completion or dismissal, and discard abandoned preparation state. Revalidate the destination and current policy on each retry and generate fresh encryption material. Never persist keys or decrypted names in retry records.

**Acceptance.** The three-file fixture produces four total dispatches. A failed preflight retains no retry entry. An uncertain result stops the queue and cannot be blindly replayed. Verify cancellation, mixed outcomes and a changed connection or rule before retry.

[Retry registration](../apps/flutter_app/lib/controllers/app_controller.dart#L1898) · [Retry eligibility](../apps/flutter_app/lib/controllers/app_controller.dart#L3918) · [Child outcomes](../apps/flutter_app/lib/controllers/upload_batch.dart#L254)

## 3. Keep large workloads responsive

| Evidence | Change | Regression target |
|---|---|---|
| **Reproduced.** With 100,000 synthetic rows, no vault rules and no selection, one unlock check read 100,000 rows. A separate, already warmed browser signature read another 100,000. | Check for applicable rules before scanning. Cache token evidence by listing, bucket, rules and lock generation. Keep explicit unlock messages live. Return early on absent selection or missing size cache. | After warm-up, 100 progress updates over an unchanged listing cause zero row scans. Repeat with locked and unlocked rules and verify invalidation on lock or edits. |
| **Reproduced.** Cancelling a 1,000-file upload after the first request started sent one request, skipped 999 files and triggered 1,007 controller notifications from cancellation through completion. These are notifications, not rendered frames. | Check cancellation between preparation steps. Append per-file outcomes in batches to a bounded log, publish a lazy newest-first snapshot and coalesce progress. Build child log rows on expansion and page large groups. Keep terminal updates immediate after cleanup. | Repeat with 1,000 and 10,000 files. Zero further dispatches, accurate totals and bounded history. Target at most 10 notifications for the controlled cancellation fixture, independent of queue length. |
| **Source review.** Each encrypted download can rescan the live list, repeat capability checks and read new destination settings while plaintext siblings use captured settings. | Capture selected stored records and transfer options in one pass. Check support once per stable engine session. Recheck lock state and authenticate every file. Avoid retaining secrets or decrypted names in job metadata. | A mixed batch stays in the original destination after navigation or a settings change. A lock blocks subsequent encrypted children. Count capability calls and row reads against batch size. |

[Banner listener](../apps/flutter_app/lib/app/s3_browser_app.dart#L1234) · [Unlock check](../apps/flutter_app/lib/controllers/client_encryption_controller.dart#L10) · [Signature](../apps/flutter_app/lib/browser/browser_content_signature.dart#L21) · [Size lookup](../apps/flutter_app/lib/controllers/client_encryption_controller.dart#L692) · [Queued outcomes](../apps/flutter_app/lib/controllers/upload_batch.dart#L307) · [Event storage](../apps/flutter_app/lib/controllers/app_controller.dart#L5043) · [Batch log card](../apps/flutter_app/lib/logs/structured_log_list.dart#L197) · [Encrypted dispatch](../apps/flutter_app/lib/controllers/client_encryption_controller.dart#L814)

## 4. Make the object browser easier to read and operate

### Give the selection and its actions room

**Reproduced.** At 390 px, the reverse-scrolling toolbar exposed the ends of the breadcrumb and selected filename while the clear control was offscreen. At 150% scale, file sizes wrapped and their units were cut off. At 1600 px and 150%, the time portion of Modified and several size units were partially clipped inside fixed-height rows. No layout exception was needed for these defects to occur.

**Design.** At compact widths, give the current path its own line. Keep Clear beside the selected name or checked count. Show Download, Share link, Copy key, Manage and Delete directly, with Rename and encrypted download when supported. Keep the existing deletion confirmation. Show the name first and the modification date and size below it. Allow a third line when scaled text needs it. Reserve the full numeric value and unit together. Choose the row layout from available width and scaled text metrics. Keep a single measured extent per layout so scrolling remains lazy.

- Keep a visible route to Rename, Copy key and provider-specific sharing after inspection. Opening or dismissing a row menu should leave checked objects and the inspector intact. The current menu clears both batch selection and loaded details before the user chooses anything.
- Use distinct styling and accessibility labels for inspection and checked selection. Put a tri-state checkbox above the checkbox column with a label such as “Select all 1,247 matching loaded objects”. Compute it from the resolved query, excluding folders, across pages.
- The generic URI action currently offers an S3 URI on Azure. Offer a valid unsigned Azure address only when it can be represented correctly, otherwise retain Copy key. Keep S3 and GCS labels, clipboard values and confirmations consistent.

[Toolbar](../apps/flutter_app/lib/browser/object_panel.dart#L428) · [Row sizing and actions](../apps/flutter_app/lib/browser/object_table.dart#L52) · [Menu side effects](../apps/flutter_app/lib/browser/browser_workspace.dart#L639) · [URI selection](../apps/flutter_app/lib/browser/browser_workspace.dart#L707)

### Use the shell to show context and work in progress

**Reproduced.** At 1600 px and 100%, “Benchmark” was truncated. At 150%, four of five rail labels were truncated. At 1280 px, a blank area occupied the left side of the header. At 390 px the combined profile and engine label lost the engine name.

**Design.** Size the expanded rail from the longest scaled label within a width budget, then fall back to the existing icon rail with tooltips. Use the spare compact header space for the active workspace and bucket. Avoid repeating a profile name already visible in the selector. On phones, lead with the profile and put the full engine name in the connection sheet. Give Jobs a persistent running count and a distinct failure indication after banners disappear. Announce state changes without reading every progress tick.

**Acceptance.** Extend the [browser layout tests](../apps/flutter_app/test/browser_ui_polish_test.dart#L434) with the bundled fonts. Check 390, 820, 1000, 1280 and 1600 px at 100% and 150%, including inspector docking and widths just above and below table breakpoints. Assert actual text bounds, visible units and reachable controls. Test keyboard, secondary click, long press, touch targets and screen-reader labels. Preserve the existing [settings legibility matrix](../apps/flutter_app/test/settings_legibility_test.dart).

[Rail and header](../apps/flutter_app/lib/app/s3_browser_app.dart#L351) · [Rail labels](../apps/flutter_app/lib/app/s3_browser_app.dart#L611) · [Connection sheet](../apps/flutter_app/lib/app/s3_browser_app.dart#L937)

### Make saving unmistakable

**Reproduced.** A focused field continued receiving keyboard input during an awaited Save. The callback received “first” while the field displayed “second”. The form could then close and lose the later edit.

**Change.** Capture the submitted value, unfocus and prevent keyboard and pointer edits to the body and extra actions while busy. On failure keep the draft, show one accessible error and return focus. In the bucket encryption dialog, label the local action “Add vault rule” and show “Pending save” until persistence succeeds. The present draft summary says uploads are already encrypted. Keep Save as the primary action, preserve discard confirmation and distinguish server success from a session-only vault change.

**Acceptance.** Hold the save future and try typing, keyboard shortcuts, double submission and dismissal. Test failure and retry. Stage a rule, cancel and reopen, then test a successful save and a persistence failure. Preserve live configuration checks and the JSON-only path for unrepresentable rules.

[Form submission](../apps/flutter_app/lib/widgets/app_form_dialog.dart#L75) · [Form body](../apps/flutter_app/lib/widgets/app_form_dialog.dart#L159) · [Vault setup](../apps/flutter_app/lib/browser/bucket_encryption_dialog.dart#L223) · [Draft summary](../apps/flutter_app/lib/browser/bucket_encryption_dialog.dart#L430)

## 5. Motion review (deferred)

| Interaction | Recommended behavior | Verification |
|---|---|---|
| Moving between workspaces or inspector tabs | Keep the 300 ms directional push and smooth reversal. Settle the active panel if resize changes the navigation axis. | In a switcher probe, changing axis mid-push left horizontal motion running. Resize across the rail breakpoint during a push and reverse rapidly. Only the current panel should retain input and focus. |
| Inspecting another object on the same tab | Keep the tab frame still. Replace content immediately or use a short 120–160 ms fade. Clear stale values immediately when identity changes. | A different child key at the same position triggered a full push in the probe. Step through ten files, reverse direction and verify no horizontal tab motion or old actionable details. |
| Reduced motion | Route dialogs, sheets, navigation indicators, disclosures and theme changes through the same preference used by menus. Respect OS and app settings. Settle in-flight effects when the preference changes. | The connection sheet reported disabled animations but was only 32% through a 250 ms transition after 80 ms. Test open and close after one pump, plus a preference change mid-transition. |
| Banners and status indicators | Keep existing bucket, vault and transfer artwork. Remove outgoing banners from hit testing, focus and semantics immediately. For interrupted trace indicators, continue from the visible state. | During dismissal, tap the old control and traverse focus. Assert one live region, zero stale actions and no jump on working → success → failure. |
| Benchmark and conformance | Give deliberate sub-tab changes the same short transition as peer controls. Keep the table, scroll position and filters steady as results stream in. | Switch sections mid-run. A timer tick or new result must never restart navigation. |

These timings are design proposals. Validate in profile mode using normal and reduced motion. Record build and raster frame percentiles separately during navigation, resize, scrolling and active transfers. Use the display refresh interval as the frame budget. Compare like-for-like runs and check idle tickers after settling.

[Motion primitives](../apps/flutter_app/lib/theme/app_motion.dart#L168) · [Inspector identity](../apps/flutter_app/lib/browser/browser_workspace.dart#L1104) · [Banner transitions](../apps/flutter_app/lib/app/s3_browser_app.dart#L1300) · [Trace indicator](../apps/flutter_app/lib/widgets/banner_activity/trace_tile_indicator.dart#L58) · [Menu preference tests](../apps/flutter_app/test/menu_motion_preferences_test.dart#L31)

## 6. Reduce repeated work and maintenance risk

1. **Use one indexed report for display and export.** A synthetic four-engine report with 192 checks per engine took **168,288 check-list reads** to produce 192 structured matrix rows. This count covers the model method alone. Index checks by ID per run, preserve stable ordering and update the live index on append. Isolate the elapsed-time rebuild and render large tables lazily if profiling warrants it. Today CSV, Markdown and Copy receive the differences flag but omit phase and problems filters. Offer “Export visible rows” and explicitly label the full JSON report. Test stable ordering, missing checks, active filters, export parity and live additions. [Model lookup](../apps/flutter_app/lib/conformance/conformance_models.dart#L466) · [Matrix](../apps/flutter_app/lib/conformance/conformance_models.dart#L577) · [View and export](../apps/flutter_app/lib/benchmark/conformance_view.dart#L933)
2. **Limit preview cache lifetime.** Source review found two static maps keyed by source text. They cap entry count but can retain decrypted source and span trees after lock. Scope highlighting and measured layout to the preview session, release references on lock, replacement and disposal, and preserve the existing byte limits and selectable source. Test both inline and expanded views, including lock during loading. This limits retention and cannot guarantee erasure of immutable Dart strings. [Highlight cache](../apps/flutter_app/lib/widgets/source_code_preview.dart#L15) · [Layout](../apps/flutter_app/lib/browser/preview_source_view.dart#L50) · [Lock handler](../apps/flutter_app/lib/controllers/encryption_controller.dart#L177)
3. **Extract responsibilities as the fixes land.** The 6,410-line controller currently owns navigation, task outcomes, event buffering and retry lifetime. Extract listing state with step 1, action outcomes with step 2 and bounded event storage with step 3. Keep the public controller API stable while moving tests to the new owners. Use the existing [ordered records](../apps/flutter_app/lib/controllers/ordered_records.dart#L3) as a reference for lazy snapshots.
4. **Share the mobile adapter implementation.** A direct diff of the 1,838-line [Android adapter](../apps/flutter_app/lib/services/android_engine_service.dart#L16) and 1,831-line [iOS adapter](../apps/flutter_app/lib/services/ios_engine_service.dart#L16) showed only 39 added or removed lines. Run the same behavior tests against both first. Share dispatch, parsing and transfer controls behind thin platform wrappers. Retain platform IDs, channels and Android's metadata invalidation. Do not combine this with changes to native credentials or transport.
5. **Update the product guide.** The [README](../README.md) foregrounds older builds and omits native GCS and Rust Raw from the introduction. The [matrix](FEATURE_MATRIX.md) still opens with 2.3.0. Align the guide with the actual engine picker, distinguish Rust Raw from the Rust SDK and document which controls depend on provider and engine. Verify published assets separately before changing download links. Regenerate the screenshot fixtures after the UI changes.

## How to verify the work

- Turn the reproduced scenarios into permanent tests before changing behavior. Start with [listing cancellation](../apps/flutter_app/test/listing_cancellation_test.dart), [object selection](../apps/flutter_app/test/object_selection_test.dart), [transfer banners](../apps/flutter_app/test/transfer_status_banner_test.dart) and [upload batches](../apps/flutter_app/test/upload_batch_test.dart). Use delayed fake responses and counting lists so tests are deterministic.
- Run Flutter analysis and the full Flutter suite after app changes. Add scoped performance counts in CI. Collect profile-mode frame, memory and cancellation latency measurements on the same hardware before and after performance changes. Separate UI timing from network and storage benchmarks.
- Preserve credential isolation, default-off encryption, redaction, multipart limits and authenticated publication. For encryption changes run the shared engine vectors and Flutter interoperability tests with reference age. For mobile changes verify both platform adapters and complete the simulator and physical-device checks specified in the [project guide](../AGENTS.md).
- Defer backend rewrites and changes to worker counts until fresh storage measurements identify a bottleneck. The strongest current evidence points to application state, repeated work per event and presentation.
