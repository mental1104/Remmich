# Native backup upload conflict: read-only production evidence

## Observed failure

On 2026-11-30, the physical iPad's ordinary backup worker repeatedly received HTTP 500. Its durable queue and retry/backoff continued; remaining current candidates did not finish. The client was backgrounded after retry attempt 20, and persisted diagnostics confirmed running=false with all aggregate counts retained. Bringing Remmich foreground while native backup remains enabled can retry again; this is deliberately not presented as a completed server fix.

## Confirmed running-server defects

The running AssetMediaService publishes iPhone backup originals into an external library. Its asset checksum is SHA1 of `path:` plus the published destination; the original-byte checksum is recorded separately. PostgreSQL rejected an asset insert with code 23505 on `asset_ownerId_libraryId_checksum_idx`. The installed `isAssetChecksumConstraint` predicate recognizes only `UQ_assets_owner_checksum`, so this conflict escapes the normal checksum-duplicate branch as HTTP 500.

A read-only transaction located exactly one conflicted row. Sanitized evidence outputs/immich-conflict-after-checkpoint-sanitized-20261130.json confirms it is online/not deleted, has contentChecksum and backupChecksum, and its current original exists (3,908,754 bytes). Crucially, SHA1(`path:` + current originalPath) differs from its stored checksum. Thus the conflict is not proof that the incoming original bytes already exist. A prior path change without corresponding path-key maintenance is consistent with this evidence; the code path and timing responsible for that change have not been proven.

The running StorageRepository.publishFile uses an exclusive temporary copy followed by an exclusive hard link to the destination; an existing target throws EEXIST. The caller adds a path to its cleanup list only after successful publication. This inspection did not reveal silent overwrite of a pre-existing destination. No original file was opened for content inspection in this diagnosis.

## Required server-side closure

1. Reproduce the actual current index and stale path-key case in an isolated server checkout before changing production. Read that checkout's AGENTS.md and preserve all existing modifications.
2. Recognize actual supported constraint names, but never treat a path collision as content identity. Duplicate proof must compare authenticated-owner original content checksum against an active, usable original, retaining the configured library boundaries.
3. Make external-library path selection and path-key maintenance consistent. A free filesystem pathname can still be reserved by a stale database path key; blindly republishing into it and retrying the same insert cannot make progress. Preserve both originals when their contents differ. Handle concurrent library indexing and transaction rollback without deleting another request's published file.
4. After a uniqueness conflict, perform fresh content lookup; only return a duplicate when it proves the requested original. Otherwise allocate a safe distinct destination/key or return an actionable failure. Include compensation cleanup and interrupted-request retry cases.
5. Add focused cases for old/current index names, renamed external originals, equal bytes, different bytes with identical timestamps, checksum precheck misses, concurrent indexing, failed inserts and paired-original continuation. Existing official API DTOs/routes/semantics must remain compatible.
6. Deployment is separate from this read-only handoff. Validate backup/storage rollback and obtain the applicable production deployment authorization; do not mutate database checksum values or delete media as an ad hoc fix.

## Evidence and limits

All server inspection used read-only source/log access and a PostgreSQL READ ONLY transaction with rollback. Conflict identifiers, file names/paths and checksum values were kept out of persisted sanitized evidence and this document. No NAS source, running image, database, configuration or media was modified. No byte equality or universal duplicate claim was made. Client build/install success is independent of resolving this server-side blocker.
