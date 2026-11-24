# Read-only scene groups in Library

Independent stage5 slice from `87fabda`, branch `codex/feature-scene-stack-library`. **Library → Scene groups** opens a real month selector, authenticated photo thumbnails, complete original photo snapshot and optional server scene grouping. It uses Remmich's SwiftUI/card/media cache/native viewer stack. It is not included in tonight's frozen candidate, has not been pushed, and has not triggered CI.

This Library slice does not itself integrate the main Photos timeline. A subsequent independent [main Photos scene slice](photos-scene-folding.md) now implements that projection on this feature branch, pending macOS/device acceptance. The Library page does not write its projection into canonical Index, modify shared Photos algorithms, mutate official native stacks, or offer scene regroup/cover/delete/rescan controls that the server does not expose. Steam-specific browsing/presentation remains separate unfinished work.

## Actual contract

Source bound to parent server `301d51044c41d7f67044c2e58d3bdb588737961c`, whose scene controller/DTO/service are unchanged from the earlier `71540b4` inspection. No upstream sync or server change occurred; Remmich upstream remains `672f02e`.

- `POST /api/fork/scene-stacks/query`, normal authenticated `asset.read`, body exactly `{ "ids": ["asset UUID", ...] }`, at most5000 IDs per call. No owner/path/scan settings are accepted.
- Successful status is **201**, not smart search's200: controller has `@Post` and no `@HttpCode`; installed Nest `router-response-controller.js:getStatusByMethod` returns CREATED for POST. Real scene HTTP is not run in this slice.
- Response `{ "available": true|false, "groups": [{ "id": "opaque key", "coverId": "asset UUID", "members": ["asset UUID", ...] }] }`. Group ID is a nonempty case-sensitive opaque display key, never forced into UUID syntax or used as an API path. Covers/members are actual asset UUIDs. Current manifest implementation uses UUID group IDs, but the client does not impose that on the wire interface.
- `available=false` means evidence unavailable, not “no photos.” Empty IDs short-circuit on the server before checking a manifest and can report available=true merely because a directory is configured; this client never uses empty IDs as a readiness probe and sends no query for an empty photo month.
- The controller is excluded from official OpenAPI. The raw schema remains unchanged. SDK uses a narrowly named hand-written read-only operation through existing authentication and foreground transport, matching exact operationID/method/path. It does not weaken the general write policy or put POST into the persistent GET journal.

Server evidence: `server/src/controllers/scene-stack.controller.ts:9–21`, `dtos/scene-stack.dto.ts:4–17`, `services/scene-stack.service.ts:38–87`, `web/src/lib/queries/scene-stack.query.ts:10–28`, `web/src/lib/managers/timeline-manager/scene-stacks.ts`. Server returns only groups whose complete members are in that request and still owned IMAGE/timeline/non-trash/non-offline with matching updatedAt/native stackId. Any member becoming invalid unfolds the whole group. Groups do not overlap. Web retains the original bucket DTO and changes only its display projection.

## Page behavior and safety boundaries

1. Original repository creates a generation-bound `SceneStackReading` facade. It reads fresh standard owner-only timeline months and whole bucket GETs, bypassing durable completed GETs. The pinned official schema lacks the Fork Web's `assetType` query parameter, so complete standard buckets are decoded before IMAGE filtering. Month counts can include videos; the page labels only the actual loaded IMAGE count and may show an empty-photo month.
2. Source snapshot retains all eligible original visible photo summaries, capture dates and official stack fields. As in Web, `withStacked=true` returns native stack representatives and single photos; native stack hidden children are not independently fetched or unfolded here. “All loaded photos” refers to this complete native visible-unit snapshot, including all scene-folded members, not a claim to load every hidden native-stack original. The scene request is split at5000 IDs as in Web. A group spanning chunks remains unfolded; the client does not invent half a group or extra requests to guess a group.
3. Every chunk reply must contain complete unique members, cover among members, IDs inside that exact chunk, unique nonempty group keys and no member overlap. A second whole-month validation rejects duplicate/overlapping groups across chunks. Store validates before publication again. Any bad group invalidates the entire round.
4. All chunks must succeed before any grouping projection is published. A later HTTP failure throws; unsupported404/405/501 returns an explicit unsupported state; available=false returns an explicit unavailable state. Earlier successful chunk groups are discarded in all three cases. Other HTTP failures, badJSON and wrong success statuses remain visible failures. Full photos remain on screen; an error is never labeled “0 scene groups.”
5. Collapsed covers show the real member count. Expand puts existing members immediately after the cover in their original bucket order, retaining each summary's real date and official stack. Turning grouping off immediately restores the original complete order. No index/state mutation or scene write API exists.
6. Native viewer freezes the **whole original month**, including folded members. Later page expansion/refresh does not change that viewer scope. Existing management revision unfolds the page immediately before fresh reload so old evidence cannot hide a changed photo. Account/endpoint changes clear source, groups, expansion and viewer selection and cancel page tasks. Every facade method checks the original repository generation before/after asynchronous work; old facades cannot operate as credential clones.

## Validation

Actual NAS checks: SwiftFormat0.64.5 scoped format/lint for12 changed/new Swift files; diff whitespace; static raw-schema hash/path/policy/body-size/JSON fixture checks. No private media, production credentials, queues, databases or deployments accessed. No Swift compiler/Xcode is available here.

Added but **not executed**:

- SDK exact prefixed POST/Bearer/no-store/ids/201; rejected200/204/401/403/404/405/429/500/501, malformed/contradictory reply and invalid/empty/duplicate/>5000 request; exact read-only policy rejects other methods/routes.
- Strict group validation, opaque case-preserved keys, malformed cover/member/overlap/duplicate/foreign IDs; expansion preserves originals/stack/date and disables back to complete source.
- Store failure/unavailable/unsupported/empty distinctions, no empty-month capability probe, bad response preserves all photos, gated old-account reply cannot override new state.
- Actual repository/facade/SDK/HTTP-byte pipeline: fresh standard bucket GETs before scene POST, real IMAGE filtering with native stack retained,5000+1 splitting, partial-round failure/unavailable/unsupported discards all groups, cross-chunk half-group rejection, invalidated facade rejects before HTTP, in-flight old chunk cannot start the next chunk.

Not verified: Swift compilation, test execution, real service scene HTTP, phone/iPad layout, actual native viewer/sheet/account switching and official iOS coexistence. Prior backup HTTP results do not cover scene grouping. Parent candidates and their CI remain separate; keep the already-integrated shared nonisolated People protocol fix when merging this branch.

Next acceptance: authorized macOS compile + these focused suites, then isolated synthetic manifest/HTTP coverage for configured/unconfigured/missing/corrupt/current/invalidated groups and missing routes; finally real-device own-month browsing/expand/disable/refresh/account-switch. Main Photos folding integration and Steam remain follow-ups, not completed by this Library sub-slice.

Rollback this client slice to remove the card and projection. No persistent schema, service write, original-media modification or server recovery is involved.
