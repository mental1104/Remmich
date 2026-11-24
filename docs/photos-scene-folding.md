# Scene folding in the main Photos timeline

Independent stage5 follow-up on `codex/feature-photos-scene-folding`, based on `3492432`. Upstream remains `672f02e`; no upstream sync, server change, candidate integration, push or CI run occurred. The earlier Library scene page remains available, but is no longer the only scene entry implemented on this feature branch. Stage5 and device acceptance remain unfinished.

## Reachable flow

Open the main **Photos** root in square or natural photo layout. The native stack-icon menu above the timeline exposes **Scene grouping**, current evidence status and **Reload scene evidence**. The default for the current browsing context is enabled. It is not an account-independent persisted preference. Once an eligible complete loaded month has been verified, covers show their actual scene member count. Tap a collapsed cover or its badge to expand; the badge collapses an expanded group. Long-press preview and a normal expanded photo still refer to one original asset. No scene editing, regrouping, rescan or write controls are invented.

The control does not query albums, Library collections, videos, memories, scoped day/week/month routes, inactive tabs, a covered Viewer, selection mode, opening prefixes or coarse date-card layouts. Turning it off restores the original projection immediately. Unsupported, unavailable and failed queries show distinct text; all discard accepted hiding evidence and show the originals until explicit Reload or a source-context change.

## Contract and snapshot boundary

The existing narrow authenticated `POST /api/fork/scene-stacks/query` transport, exact **201**, opaque case-sensitive group IDs, strict member/cover/UUID validation, no-store policy and original-repository generation facade from `3492432` are reused. No raw OpenAPI snapshot or official API changes. Actual Fork evidence is still the inspected parent server `301d51044c41d7f67044c2e58d3bdb588737961c`; no claim is made that this is the production image.

Official Web references are `web/src/lib/managers/timeline-manager/scene-stacks.ts` and its tests, plus `web/src/lib/queries/scene-stack.query.ts`. The Web retains its original bucket and inserts expanded members immediately after their cover in original bucket order, including members from a different capture day. This client follows those display rules while retaining Remmich's native layout and original local-capture date fields.

- `PhotosTimelineStore` grants eligibility only to an accepted complete bootstrap, a full bucket read or completed full opening-bucket reads. `isComplete=false`, an opening prefix and equal prefix/count values do not grant eligibility. The existing residency index maps visible IDs to full stored month arrays, avoiding a full-library scan on each viewport callback.
- Main Photos can contain partner assets, videos and the existing native-stack visibility scope. A new facade method filters only the current owner's IMAGE/timeline summaries for scene queries; all other original rows remain in the catalog and display. Existing main-timeline query settings and native-stack metadata/expansion are unchanged. Scene IDs are never copied into official stack fields.
- Real requests split eligible IDs at5000. The existing transport validates each exact chunk and then the whole result; cross-chunk groups stay unfolded. No first successful chunk is published when a later chunk fails. Empty snapshots make no reader/query, and a month without eligible own photos makes no empty-ID capability probe.
- Before geometry applies, every summary from the complete evidence month must still exist unchanged in the original catalog. Missing/changed summaries unfold that entire month. Global duplicate group keys or member overlap reject all evidence. Metadata or account identity mismatch disables old geometry immediately, even before the next async query starts.
- The coordinator cancels prior requests on new contexts, pause, Reload and account change; it also checks its generation after each await. The repository independently rejects stale original account/endpoint facades before/after I/O. No copied token reader is created. One request key covers the current owner, metadata revision and visible month IDs; expanding a group or scrolling within one month does not refetch. Genuine failures do not loop automatically.

## Original indexes, dates and scrolling

`TimelineSemanticCatalog` and canonical Index are unchanged. Only fine-grid item frames/visible items are projected; every rendered item retains its original asset ID, original `nodeIndex` and original `assetRange`. Date headers still describe the original capture-day membership. A child shown under another day's cover has its own actual capture-date annotation; the summary is never assigned its cover's date. Coarse day/week/month/year projections remain unchanged.

Because expanded children can have nonmonotonic original indexes, a fine-grid materialized window touching an evidence month expands to that complete month range. It cannot slice an expanded group in half at the ordinary raw-index window boundary. This can exceed the usual1080 metadata-item window for a large verified month; UIKit still creates viewport cells lazily. No performance benchmark or large-library device claim is made.

The actual UIKit controller captures the cover's viewport Y before a toggle and reinstalls the projection anchored to that same original asset. Dates/return focus targeting a folded member map to its cover without changing the target's original catalog index. Returning from a Viewer that visited an original folded child first expands that child's group so the original photo can be a real return target. Viewer neighbors are still the original catalog's existing reversed ±80 neighborhood, including originals that are currently folded.

Selection mode disables scene projection and returns all original items. It never interprets a cover tap as a multi-photo mutation. The optional `assetSelectionActive` input is an explicit seam for an existing/future selection owner; this slice does not add a new bulk-selection UI or alter current single-photo management flows. iPad layout, keyboard, split-view and resize work are excluded.

## Actual validation and remaining acceptance

NAS has no `swift` or `xcodebuild`. Scoped SwiftFormat0.64.5 syntax/format checks and `git diff --check` ran; they do not prove Swift type checking or runtime behavior. No scene service HTTP, simulator, screenshot or real-device run occurred. Earlier isolated backup HTTP evidence is unrelated to scene acceptance. All new fixtures are synthetic; no production/private media or credentials were accessed.

Written but **not executed**:

- Fine/coarse geometry, cross-day original metadata/native-stack preservation, contiguous source-order expansion, partial/changed catalog fallback, and a6000-asset month with a same-request-chunk group whose members cross the ordinary display-window boundary.
- Actual `UICollectionView`/diffable data source/layout toggle cycles with measured screen-Y assertions, hidden-member return/date focus, raw Viewer neighbor arrays, and entering/leaving selection mode with the full original list.
- Actual Photos Store completeness tests for all complete/opening combinations, equal count without completeness, and promotion only after a real full-bucket reader call.
- Real coordinator tasks with finite evidence scripts: same-month request coalescing, fresh reentry, explicit off/reload, no empty readiness probe, unsupported/unavailable/HTTP/malformed/overlap failure, delayed old-account results and cancellation before a task starts. Gate failure wakes the waiter instead of hanging or pretending success.
- Actual SDK/repository request serialization for mixed partner/video input: POST only includes eligible owned photos, no eligible IDs means no request, and stale facade timeline reads are rejected before HTTP.

Root-managed macOS compilation and the new tests must run before integration. Then a synthetic Fork manifest/service test should verify the public POST201 against actual complete months, including a cross5000-boundary group that remains unfolded. iPhone15Pro and, later, iPadPro2022 acceptance should cover toggle scrolling, true cross-day labels, pinch/date navigation, Viewer/swipe return, failure/off fallback, rapid tab/account/endpoint changes and selection behavior. No real Apple Photos/PhotoKit or official Immich coexistence acceptance is implied.

Remaining stage5 includes Steam-specific presentation and any further browsing gaps from the long-term checklist. This slice adds the main Photos scene integration; it does not claim all browsing/organization or device acceptance is complete. Rollback this client slice to remove the control/projection; no durable schema, photo, server group or restore-data change needs reversal.
