# Native photo stack management

This independent stage5 slice adds **Library → Photo stacks**. It retains Remmich's SwiftUI cards, native sheets, authenticated thumbnails, account cache and existing timeline/viewer stack browsing. It is separate from Fork scene stacks. It has not been added to tonight's frozen candidate, pushed, or sent to CI.

## User flow

| Action | Visible flow and limit |
| --- | --- |
| List | Fresh official stack array, real representative thumbnail and visible-member count. Empty and failure are separate. Official GET has no pagination; this page does not invent a cursor. |
| Create | Choose at least two own timeline photos through real metadata pages, then choose a representative using real thumbnails. Review and confirm fixed ordered IDs; no new media upload. |
| Add | Open a stack, choose unstacked photos, review the replacement-stack behavior and confirm. Existing representative remains first. Other known stacks are excluded; each candidate is independently checked immediately before POST. |
| Representative | Review the chosen member and confirm. A fresh preflight must match the original ID/representative/visible-member set before one PUT. |
| Remove member | Available for a non-representative member when more than two visible members exist, matching official Web. It changes membership only. Two-member stacks offer whole-stack dissolution. |
| Dissolve | Confirm the entire stack relationship, including any server-omitted members. Originals are kept. No asset-trash/delete or “keep this, delete others” action exists. |

Only a successful fresh complete list unlocks writes. Unknown/partial results require explicit Reload and a new confirmation; Reload never resends the write. Any attempted change notifies the existing management revision so existing browsing can refresh even if the result is uncertain. It does not claim that a local timeline already reflects every remote change.

Creation/append candidates use the existing metadata search and its original continuation. A filtered empty page keeps the next cursor. Duplicate identities are removed; repeated cursors fail visibly. The current stack list excludes known members from selection; fresh per-asset GET rejects a candidate that was meanwhile stacked, moved to trash, changed owner, archived or changed to another media kind. The SDK's current metadata summary mapping does not preserve a stack field, so the full fresh stack list and final per-asset GET are both necessary; the candidate picker does not claim the first page contains all unstacked photos.

## Official contract evidence

Read from official `v3.4.2` (`b6b4b80df113656bfa4872cab31c7319e89438a9`) and the actual Fork server tree at `71540b42c96de91ce7fd147ac39483aebb0d7b35`. Existing controller/DTO paths are the same; Fork `appendPhotoEdit` and automatic RAW pairing are not called by this client slice. No server, official mobile or generated snapshot was changed. No upstream synchronization occurred; Remmich remains on its existing upstream baseline `672f02e`.

| HTTP operation | Official behavior and client handling |
| --- | --- |
| `GET /stacks` | `stack.read`, owner-scoped complete array; no page/size/cursor. SDK read-only operation `searchStacks`, management foreground GET bypasses completed durable-index requests. |
| `GET /stacks/:id` | `stack.read`, owner access before lookup. Missing/deleted IDs may yield400 from `requireAccess`; they are not automatically404. Fresh state must match the confirmed snapshot. |
| `POST /stacks` | `stack.create` plus `asset.update` for all submitted IDs, at least two UUIDv4 IDs. First ID becomes representative;201 response must contain exactly the expected visible IDs/representative. |
| Add via POST | Official Web submits `[oldPrimary, ...newIds]`. Repository creates a new stack ID, imports non-trashed members of stacks whose representative is included, and removes old stack records. Hidden non-trashed members transfer but are omitted from visible response. Trashed members lose their old stack link through `SET NULL`; originals remain. Picker and confirmation state this. |
| `PUT /stacks/:id` | `stack.update`, only `primaryAssetId`; representative must already belong to this stack. Exact200/value/identity receipt, then a new GET. |
| `DELETE /stacks/:id/assets/:assetId` | `stack.update`, member must belong and cannot be representative. Exact204, then a new GET verifies the precise remaining visible set. |
| `DELETE /stacks/:id` | `stack.delete`, exact204 removes stack relationship only. Confirmation uses a fresh owner-scoped list to verify absence; an arbitrary400/404 is never accepted as deletion proof. |

Sources: `server/src/controllers/stack.controller.ts`, `dtos/stack.dto.ts`, `services/stack.service.ts`, `repositories/stack.repository.ts`, `utils/access.ts`, `utils/database.ts`, `schema/tables/asset.table.ts`, `web/src/lib/services/stack.service.ts`; existing official e2e stack tests establish create/merge/asset-detail semantics but were **not run** here. API snapshots only add two read operation filters and wrapper models/methods; writes use `StackMutationClient`, not the shared general mutation client or relaxed SDK read-only policy.

Visible members are archive/timeline and non-trashed. Missing representative or fewer than two visible members leaves a stack read-only here. Whole-stack confirmation includes hidden/trashed relationships that the server omits. Cross-owner, duplicate or invalid members fail as malformed state. There is no ETag/If-Match/CAS: another client can change the stack between preflight and write or after confirmation. This slice detects observable changes and reports uncertainty; it cannot promise atomicity or roll back remote mutations.

## Lifetime and failure boundaries

The dedicated writer reuses validated session Bearer credentials, API-prefix-preserving URL construction, ephemeral uncached URLSession and the existing no-redirect delegate. Only fixed stack routes/methods are exposed. It never calls `DELETE /assets` or requests original overwrite.

The original repository owns the writer and cancels it on account/token/endpoint change and clear. All asynchronous preflight/write/read results require the original repository generation and cancellation checks before continuation/publication. Store/view generations clear old assets, cursor, detail and confirmation state. Closing the management page cancels its task; foreground SDK reads retain normal task cancellation. A read loader is a test HTTP byte source, not a replacement business operation.

## Validation and remaining acceptance

- **Actually run on NAS:** scoped SwiftFormat0.64.5 format/lint for the eleven changed/new Swift files, `git diff --check`, fixed OpenAPI read-operation/route verification and static parsing/required-field validation of the full synthetic AssetResponseDto fixture. Raw schema snapshot unchanged. No private media/network requests or production operations.
- **Added, not executed:** real Store→repository→SDK GET→URLSession writer→fresh GET flow; ordered append/new stack ID; exact primary/remove/dissolve routes and bodies; changed preflight; invalid/other-owner/trashed/already-stacked candidates; exact status/no replay; missing/duplicate/wrong representative/ID receipts; repeated fresh same-URL GET; malformed/partial read scopes; gated account/endpoint/clear before write and actual writer cancellation. Store tests cover uncertain write lock, accepted-write/failed-refresh distinction, late list/write suppression and empty/repeated cursor handling.
- **Not executed:** Swift compilation/tests, generated-operation build, actual stack service HTTP acceptance, UI/sheet confirmations, phone/iPad layouts, official iOS coexistence or private-library behavior. The earlier isolated backup HTTP report does not cover stack operations and is not counted here.

On the next authorized macOS build, run `NativeStackManagementContractTests` and `NativeStackManagementStoreTests`, then use an isolated synthetic account to create2 → append1 → change representative → remove non-primary → dissolve. Check all originals remain downloadable, old stack ID is replaced on append, no unknown permission failure becomes an empty list, and account/endpoint switching clears in-flight confirmations. Finally verify the unchanged native timeline expands stacks and reflects management revision refresh on iPhone15Pro and iPadPro2022.

Rollback: revert this independent slice; no new local database schema or server migration exists. Reverting the client does not undo stack relationships already changed by an explicitly confirmed user action. Stage5 still includes Fork scene-stack management, Steam presentation and subsequent integration/device acceptance; this slice does not mark the stage complete.
