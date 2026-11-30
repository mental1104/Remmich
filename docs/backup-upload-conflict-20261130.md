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

The initial production inspection used read-only source/log access and a PostgreSQL READ ONLY transaction with rollback. Conflict identifiers, file names/paths and checksum values were kept out of persisted sanitized evidence and this document. At that initial checkpoint, no NAS source, running image, database, configuration or media was modified. No byte equality or universal duplicate claim was made. Client build/install success is independent of resolving this server-side blocker.


## Follow-up: isolated server fix implemented and pushed

Server branch [codex/fix-remmich-upload-path-conflict](https://github.com/mental1104/immich/tree/codex/fix-remmich-upload-path-conflict) now contains [ef25b80efa72167e173ee711516ff78caebb3f0f](https://github.com/mental1104/immich/commit/ef25b80efa72167e173ee711516ff78caebb3f0f). It was created in an independent NAS worktree from local dev 34a0362eb; existing worktrees, dirty changes and client gitlinks were preserved. It has not been merged to dev or deployed.

The patch checks owner/library/path-checksum reservations before exclusive publication and skips occupied keys using the existing bounded suffix rule. Offline and soft-deleted rows still reserve their database key. Existing rows/checksums and original files are not rewritten. Both old/current checksum constraint names enter the existing authenticated content-checksum lookup; a conflict without matching content still fails rather than falsely reporting a duplicate. Published rollback files are synchronously removed while the publication lock is held and are no longer also queued for delayed deletion, preventing a later FileDelete from removing a new request's file at the reused pathname.

Validation executed: 149 existing upload-service tests plus 14 focused cases passed (163 total). Four real PostgreSQL 17 repository cases passed in an isolated tmpfs database, including reproduction of the actual 23505 index conflict, renamed-path reservation, offline/deleted reservation and owner/library boundaries. Both the temporary database and validation runner had no external network; the runner shared only that temporary database's network namespace, without production database/media mounts or exposed ports. The temporary PostgreSQL container was removed after validation.

The three changed production files transpiled successfully. A compiled-code smoke check imported them with the currently deployed image's runtime dependencies and synthetic storage/repository implementations, confirmed reservation skipping and exactly one exclusive publication, and accessed no production database. This is not a full server build or real-photo upload acceptance. Same-entry baseline/patched TypeScript comparison found the same existing archiver/ZipArchive TS2724 diagnostic and no additional errors. Full type checking and lint/format plugin checks are not green: the available development dependency tree differs from the runtime tree and required formatter plugins were absent. Dependencies were not upgraded. Standard Prettier layout used the repository's basic formatting options.

Logs and the code patch are retained in the Mac outputs directory; the NAS bundle is /volume2/code/validation/remmich-upload-path-conflict-20261130, including compiled files and validation logs. Production still runs the preceding image. The iPad remains checkpointed with 2,814 completed/existing of 2,865 saved jobs; the 33 unresolved current candidates have not resumed and are not declared complete. Integrating/building a release with consistent dependencies and controlled production deployment remains separate work.
