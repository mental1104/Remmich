import Foundation

nonisolated enum LibraryIndexSyncMode: Sendable {
    case recent
    case historical
    case incremental
    case fullReconciliation
}

nonisolated struct LibraryIndexSyncResult: Sendable {
    let mode: LibraryIndexSyncMode
    let generation: Int64
    let indexedAssetCount: Int
    let indexedPhotoCount: Int
    let indexedVideoCount: Int
    let expectedAssetCount: Int
    let hasMoreHistory: Bool
    let cleanup: LibraryIndexGenerationCleanup
    var hasPendingBucketChanges = false
    var removedBucketKeys: [String] = []
    var removedBucketAssetCount = 0
    /// Incomplete months may publish non-destructive row updates, never complete replacements.
    var deferredBucketReadCount = 0
    /// 只有完整默认时间线accept成功且持久证书与此代际一致时返回；不代表SwiftUI已经完成绘制。
    var appliedPartnerPolicy: PartnerTimelinePolicy?

    var isComplete: Bool {
        !hasMoreHistory && !hasPendingBucketChanges && deferredBucketReadCount == 0
    }
}

nonisolated struct LibraryIndexProgress: Sendable {
    let indexedAssetCount: Int
    let indexedPhotoCount: Int
    let indexedVideoCount: Int
    let expectedAssetCount: Int
}

actor LibraryIndexSynchronizer {
    private let source: any TimelineReading
    private let store: any LibraryIndexStoring
    private let batchSize: Int
    private let failureReporter: LibraryIndexFailureReporter?

    init(source: any TimelineReading, store: any LibraryIndexStoring, batchSize: Int = 2, failureReporter: LibraryIndexFailureReporter? = nil) {
        self.source = source
        self.store = store
        self.batchSize = max(1, batchSize)
        self.failureReporter = failureReporter
    }

    /// scope为隔离账号；recentOnly保留原短同步范围，dateProjections额外强制已验证日期的旧/新月。
    /// validateContext在异步边界拒绝退休上下文，nil保持原行为；progress报告已读取数量，返回原子接受结果。
    func synchronizeRecent(
        scope: MediaAccountScope,
        recentOnly: Bool = false,
        dateProjections: [AssetMetadataDateProjection] = [],
        validateContext: (@Sendable () async throws -> Void)? = nil,
        progress: (@Sendable (LibraryIndexProgress) async -> Void)? = nil
    ) async throws -> LibraryIndexSyncResult {
        let snapshot = try await store.snapshot(scope: scope)
        return try await synchronize(
            scope: scope,
            mode: snapshot == nil ? .recent : .incremental,
            fullReconciliation: false,
            recentOnly: recentOnly,
            dateProjections: dateProjections,
            validateContext: validateContext,
            progress: progress
        )
    }

    func resumeHistorical(
        scope: MediaAccountScope,
        progress: (@Sendable (LibraryIndexProgress) async -> Void)? = nil
    ) async throws -> LibraryIndexSyncResult {
        try await synchronize(
            scope: scope,
            mode: .historical,
            fullReconciliation: false,
            progress: progress
        )
    }

    /// scope指定账号；显式全量同步仍读所有桶，日期需求另须fresh完整性核对，context失效则拒绝接受。
    /// progress为原进度回调，返回本次接受代际；空dateProjections与nil validator保持原有契约。
    func fullSyncAndVerify(
        scope: MediaAccountScope,
        dateProjections: [AssetMetadataDateProjection] = [],
        validateContext: (@Sendable () async throws -> Void)? = nil,
        progress: (@Sendable (LibraryIndexProgress) async -> Void)? = nil
    ) async throws -> LibraryIndexSyncResult {
        try await synchronize(
            scope: scope,
            mode: .fullReconciliation,
            fullReconciliation: true,
            dateProjections: dateProjections,
            validateContext: validateContext,
            progress: progress
        )
    }

    /// 按mode/范围读取完整桶并复用原接受事务；可选日期投影及context只为日期pass增加写前一致性门禁。
    /// scope隔离持久数据，fullReconciliation决定是否复制旧代际，recentOnly限制普通选择，progress报告读取进度。
    private func synchronize(
        scope: MediaAccountScope,
        mode: LibraryIndexSyncMode,
        fullReconciliation: Bool,
        recentOnly: Bool = false,
        dateProjections: [AssetMetadataDateProjection] = [],
        validateContext: (@Sendable () async throws -> Void)? = nil,
        progress: (@Sendable (LibraryIndexProgress) async -> Void)?
    ) async throws -> LibraryIndexSyncResult {
        try await validateContext?()
        try await store.prepare(scope: scope)
        let previous = try await store.snapshot(scope: scope)
        guard previous?.syncState.isPaused != true else {
            guard dateProjections.isEmpty else { throw AssetMetadataError.dateRefreshUnavailable }
            return .init(
                mode: mode,
                generation: previous?.generation ?? 0,
                indexedAssetCount: previous?.syncState.indexedAssetCount ?? 0,
                indexedPhotoCount: previous?.assets.count { $0.kind == .image } ?? 0,
                indexedVideoCount: previous?.assets.count { $0.kind == .video } ?? 0,
                expectedAssetCount: previous?.syncState.expectedAssetCount ?? 0,
                hasMoreHistory: previous?.syncState.historicalCursor != nil,
                cleanup: .init(
                    generation: previous?.generation ?? 0,
                    removedGenerations: 0,
                    removedAssetRows: 0,
                    removedGroupRows: 0
                )
            )
        }

        do {
            // 日期和伙伴作用域变化使用原仓库代际绑定的前台读；原增量路径只有在持久scope证明匹配时复用GET。
            try await validateContext?()
            let policyReader = source as? any PartnerTimelinePolicyReading
            let certificateStore = store as? any PartnerTimelineCertificateStoring
            let partnerPolicy: PartnerTimelinePolicy?
            var forceFreshAllMonths = false
            var forceFreshAcceptedMonths = false
            var needsFreshPartnerRead = false
            var canRetainIncompleteMonths = false
            var canPublishFreshIncompleteMonths = false
            var incompleteBucketKeys = Set<String>()
            if let policyReader {
                guard let certificateStore else { throw PartnerTimelinePolicyError.unavailableStore }
                let current = try await policyReader.partnerTimelinePolicy(scope: scope)
                try current.validate(scope: scope); try await validateContext?()
                let certificate = try await certificateStore.loadPartnerTimelineCertificate(scope: scope)
                try await validateContext?()
                needsFreshPartnerRead = certificate?.allowsIncrementalReuse(generation: previous?.generation, policy: current, scope: scope) != true
                if !needsFreshPartnerRead {
                    incompleteBucketKeys = Set(certificate?.incompleteBucketKeys ?? [])
                }
                let hasPartialHistory = previous?.syncState.historicalCursor != nil
                canRetainIncompleteMonths = current.isKnown && !needsFreshPartnerRead && previous != nil
                    && !fullReconciliation && dateProjections.isEmpty
                // Legacy installs may have no scope certificate because their first complete
                // verification was already blocked by the server's short month. In that case
                // only freshly scoped rows may be published; no uncertified omissions are copied.
                canPublishFreshIncompleteMonths = current.isKnown && certificate == nil
                    && !fullReconciliation && dateProjections.isEmpty
                // 旧partial无凭据或策略改变时，fresh重核所有已接受月份再续小批；未读月份并无旧行可复用。
                // 完整旧目录或未知策略仍保留原全量校验，不能凭同计数猜作用域一致。
                forceFreshAllMonths = !current.isKnown || (previous != nil && needsFreshPartnerRead && !hasPartialHistory)
                forceFreshAcceptedMonths = current.isKnown && needsFreshPartnerRead && hasPartialHistory
                if needsFreshPartnerRead {
                    // 证书准备前先清退旧作用域的元数据GET；否则accept后崩溃可让旧队列在下次普通增量中重播。
                    try await policyReader.retirePartnerTimelineIndexReads(scope: scope)
                    try await validateContext?()
                }
                partnerPolicy = current
            } else {
                partnerPolicy = nil
            }
            let reader: any TimelineReading
            let usesOrdinaryReader = dateProjections.isEmpty && !forceFreshAllMonths && !needsFreshPartnerRead
            if usesOrdinaryReader {
                reader = source
            } else {
                guard let provider = source as? any ManagementTimelineProviding else {
                    throw AssetMetadataError.dateRefreshUnavailable
                }
                reader = try await provider.managementTimelineReader()
            }
            let summaries = try await reader.bucketSummaries(query: .init())
                .sorted { $0.id.rawValue > $1.id.rawValue }
            try await validateContext?()
            let expectedCount = summaries.reduce(0) { $0 + $1.assetCount }
            let serverBucketKeys = Set(summaries.map(\.id.rawValue))
            let removedBuckets = Set(previous?.assets.map(\.bucketKey) ?? []).subtracting(serverBucketKeys)
            let removedAssetCount = previous?.assets.count { removedBuckets.contains($0.bucketKey) } ?? 0
            let ordinary = bucketsToFetch(
                summaries: summaries,
                previous: previous,
                mode: mode,
                fullReconciliation: fullReconciliation,
                recentOnly: recentOnly
            )
            // 旧桶只来自真正accepted记录，新桶只匹配fresh详情的服务器墙上年月。
            let dateAssetIDs = Set(dateProjections.map { $0.assetID.lowercased() })
            let oldDateBuckets = Set(previous?.assets.filter { dateAssetIDs.contains($0.id.lowercased()) }.map(\.bucketKey) ?? [])
            let acceptedBucketKeys = Set(previous?.assets.map(\.bucketKey) ?? [])
            let forced = summaries.filter { summary in
                forceFreshAllMonths || (forceFreshAcceptedMonths && acceptedBucketKeys.contains(summary.id.rawValue))
                    || incompleteBucketKeys.contains(summary.id.rawValue)
                    || oldDateBuckets.contains(summary.id.rawValue) || dateProjections.contains { $0.occupiesMonth(summary.id) }
            }
            let forcedKeys = Set(forced.map(\.id.rawValue))
            let selected = Self.deduplicate(ordinary + forced)
            try Task.checkCancellation()

            // Refreshing a bucket does not remove its accepted local records.
            // Replace its contribution only after its new response arrives.
            let acceptedBuckets = Dictionary(grouping: fullReconciliation ? [] : previous?.assets ?? [], by: \.bucketKey)
            let retainedAssets = previous?.assets.filter { !removedBuckets.contains($0.bucketKey) } ?? []
            var progressCounts = Self.progress(from: fullReconciliation ? [] : retainedAssets, expectedAssetCount: expectedCount)
            // The complete summary response can omit months whose last asset
            // was removed. Empty replacements retire those copied local rows
            // only after every requested bucket has successfully loaded.
            var replacements = Dictionary(uniqueKeysWithValues: removedBuckets.map { ($0, [LibraryIndexAssetRecord]()) })
            var dateMembers: [TimelineAssetSummary] = []
            var deferredBucketReadCount = 0
            var verifiedBucketReadCount = 0
            var changedPartialBucketCount = 0
            for summary in selected {
                try Task.checkCancellation()
                var assets = try await reader.assets(in: summary.id, query: .init())
                try await validateContext?()
                if usesOrdinaryReader, partnerPolicy != nil,
                   assets.count != summary.assetCount,
                   Set(assets.map { $0.id.lowercased() }).count == assets.count,
                   assets.allSatisfy({ Self.belongsToMonth($0.captureLocalDate, bucket: summary.id) }),
                   let provider = source as? any ManagementTimelineProviding
                {
                    // 普通队列可能重放较旧的月成员，但摘要已经更新。只对这个数量不一致的响应绕过缓存复核一次。
                    // fresh仍核身份/月份和账号代际，数量不一致保持未完成状态，不能循环重试。
                    try Task.checkCancellation()
                    let fresh = try await provider.managementTimelineReader()
                    try await validateContext?()
                    assets = try await fresh.assets(in: summary.id, query: .init())
                    try Task.checkCancellation()
                    try await validateContext?()
                }
                if forcedKeys.contains(summary.id.rawValue) || partnerPolicy != nil {
                    let uniqueIDCount = Set(assets.map { $0.id.lowercased() }).count
                    let wrongMonthCount = assets.count { !Self.belongsToMonth($0.captureLocalDate, bucket: summary.id) }
                    guard assets.count == summary.assetCount,
                          uniqueIDCount == assets.count,
                          wrongMonthCount == 0
                    else {
                        if partnerPolicy != nil {
                            let reason: LibraryIndexFailureDiagnostic.Reason = assets.count != summary.assetCount ? .countMismatch
                                : uniqueIDCount != assets.count ? .duplicateIDs : .wrongMonth
                            await failureReporter?(.init(stage: .selectedMonth, reason: reason, expectedCount: summary.assetCount,
                                                         actualCount: assets.count, uniqueIDCount: uniqueIDCount, wrongMonthCount: wrongMonthCount))
                            if canRetainIncompleteMonths || canPublishFreshIncompleteMonths, reason == .countMismatch,
                               assets.count != summary.assetCount, uniqueIDCount == assets.count, wrongMonthCount == 0
                            {
                                // A malformed month must not hide valid arrivals in that same month.
                                // Under the unchanged certified scope, merge returned current rows
                                // without interpreting omitted rows as deletions. Keep the month
                                // explicitly incomplete; full/date/policy verification never uses this path.
                                deferredBucketReadCount += 1
                                incompleteBucketKeys.insert(summary.id.rawValue)
                                let accepted = acceptedBuckets[summary.id.rawValue] ?? []
                                let reusable = canRetainIncompleteMonths ? accepted : []
                                var retained = Dictionary(uniqueKeysWithValues: reusable.map { ($0.id.lowercased(), $0) })
                                for asset in assets {
                                    retained[asset.id.lowercased()] = LibraryIndexAssetRecord(asset: asset, bucketID: summary.id)
                                }
                                if canPublishFreshIncompleteMonths || Set(retained.values) != Set(accepted) {
                                    let records = retained.values.sorted { $0.id < $1.id }
                                    replacements[summary.id.rawValue] = records
                                    progressCounts = progressCounts.replacing(accepted, with: records)
                                    await progress?(progressCounts)
                                    changedPartialBucketCount += 1
                                }
                                continue
                            }
                            throw PartnerTimelinePolicyError.incompleteMonths
                        }
                        throw AssetMetadataError.dateProjectionChanged
                    }
                    dateMembers.append(contentsOf: assets)
                }
                verifiedBucketReadCount += 1
                incompleteBucketKeys.remove(summary.id.rawValue)
                let records = assets.map {
                    LibraryIndexAssetRecord(asset: $0, bucketID: summary.id)
                }
                replacements[summary.id.rawValue] = records
                progressCounts = progressCounts.replacing(acceptedBuckets[summary.id.rawValue] ?? [], with: records)
                await progress?(progressCounts)
            }

            if deferredBucketReadCount > 0, verifiedBucketReadCount == 0, changedPartialBucketCount == 0 {
                throw PartnerTimelinePolicyError.incompleteMonths
            }

            // 同query缺少stack子项不允许手工插入；任何目标日期变化/半桶都保留原accepted代际。
            for projection in dateProjections {
                let matches = dateMembers.filter { $0.id.lowercased() == projection.assetID.lowercased() }
                guard matches.count == 1 else { throw AssetMetadataError.dateAssetNotVisible }
                guard projection.matches(matches[0]) else { throw AssetMetadataError.dateProjectionChanged }
            }

            // 串行完整月仍可能在并发迁移中重复非目标资产；先核全局唯一，避免SQLite覆盖行而groups重复计数。
            var verifiedDateAssets = dateProjections.isEmpty && partnerPolicy == nil ? nil : mergedAssets(
                previous: fullReconciliation ? nil : previous,
                replacing: replacements
            )
            if let candidates = verifiedDateAssets {
                let byID = Dictionary(grouping: candidates, by: { $0.id.lowercased() })
                let uniqueIDCount = byID.count
                if uniqueIDCount != candidates.count {
                    if partnerPolicy != nil {
                        let conflicts = byID.filter { $0.value.count > 1 }
                        let cachedConflicts = canRetainIncompleteMonths
                            ? previous?.assets.filter { conflicts[$0.id.lowercased()] != nil } ?? [] : []
                        let affectedBuckets = Set(conflicts.values.flatMap { $0.map(\.bucketKey) } + cachedConflicts.map(\.bucketKey))
                        await failureReporter?(.init(stage: .mergedCatalog, reason: .duplicateIDs, expectedCount: candidates.count,
                                                     actualCount: candidates.count, uniqueIDCount: uniqueIDCount,
                                                     conflictingBucketCount: affectedBuckets.count,
                                                     sameCalendarMonthConflictCount: conflicts.values.count { Set($0.map(\.monthKey)).count == 1 },
                                                     differingRevisionConflictCount: conflicts.values.count { Set($0.map(\.updatedAt)).count > 1 }))
                        guard canRetainIncompleteMonths || canPublishFreshIncompleteMonths else { throw PartnerTimelinePolicyError.incompleteMonths }
                        // A cross-month conflict cannot select its own winner. Keep only a previously
                        // certified cached observation (if any), quarantine all conflicting fresh
                        // representations and publish unrelated rows under the ordinary partial contract.
                        var safe = candidates.filter { conflicts[$0.id.lowercased()] == nil }
                        safe += cachedConflicts
                        guard Set(safe.map { $0.id.lowercased() }).count == safe.count else { throw PartnerTimelinePolicyError.incompleteMonths }
                        for key in affectedBuckets {
                            replacements[key] = safe.filter { $0.bucketKey == key }
                        }
                        deferredBucketReadCount += affectedBuckets.subtracting(incompleteBucketKeys).count
                        incompleteBucketKeys.formUnion(affectedBuckets)
                        progressCounts = Self.progress(from: safe, expectedAssetCount: expectedCount)
                        await progress?(progressCounts)
                        verifiedDateAssets = safe
                    } else {
                        throw AssetMetadataError.dateProjectionChanged
                    }
                }
            }

            // Durable transfers may be replayed after suspension. Do not copy an
            // accepted generation until every selected response is available.
            try Task.checkCancellation()
            try await validateContext?()
            let generation = if fullReconciliation {
                try await store.beginReconciliation(scope: scope)
            } else {
                try await store.beginGeneration(scope: scope)
            }
            try await store.removeAssets(
                in: Set(replacements.keys),
                generation: generation,
                scope: scope
            )
            for records in replacements.values {
                try await store.upsert(assets: records, generation: generation, scope: scope)
            }
            let stagedAssets = verifiedDateAssets ?? mergedAssets(
                previous: fullReconciliation ? nil : previous,
                replacing: replacements
            )
            let stagedCounts = Dictionary(grouping: stagedAssets, by: \.bucketKey).mapValues(\.count)
            incompleteBucketKeys.formIntersection(serverBucketKeys)
            let hasPendingBucketChanges = !incompleteBucketKeys.isEmpty || deferredBucketReadCount > 0 || (recentOnly && summaries.contains {
                stagedCounts[$0.id.rawValue, default: 0] != $0.assetCount
            })
            try await store.replace(
                groups: LibraryIndexCatalogBuilder.build(from: stagedAssets),
                generation: generation,
                scope: scope
            )
            let nextCursor = fullReconciliation ? nil : summaries
                .first { !Set(stagedAssets.map(\.bucketKey)).contains($0.id.rawValue) }?
                .id.rawValue
            // 伙伴偏好在月读取期间改变时，暂存数据也不能accept；完全索引的证书先绑定新generation原子保存。
            // 崩溃若发生在accept前，证书与旧accepted代际不符，冷启动必强制重读，而不是丢失内存dirty标记。
            var appliedPartnerPolicy: PartnerTimelinePolicy?
            if let partnerPolicy, let policyReader, let certificateStore {
                let after = try await policyReader.partnerTimelinePolicy(scope: scope)
                try after.validate(scope: scope); try await validateContext?()
                guard after == partnerPolicy else { throw PartnerTimelinePolicyError.changedPolicy }
                if nextCursor == nil, !hasPendingBucketChanges {
                    let mismatchedBucketCount = summaries.count { stagedCounts[$0.id.rawValue, default: 0] != $0.assetCount }
                    guard stagedAssets.count == expectedCount,
                          mismatchedBucketCount == 0
                    else {
                        await failureReporter?(.init(stage: .finalCatalog, reason: stagedAssets.count != expectedCount ? .countMismatch : .bucketCountMismatch,
                                                     expectedCount: expectedCount, actualCount: stagedAssets.count, mismatchedBucketCount: mismatchedBucketCount))
                        throw PartnerTimelinePolicyError.incompleteMonths
                    }
                    try await certificateStore.stagePartnerTimelineCertificate(.init(generation: generation, policy: partnerPolicy), scope: scope)
                    if partnerPolicy.isKnown {
                        appliedPartnerPolicy = partnerPolicy
                    }
                } else if partnerPolicy.isKnown {
                    // partial只证明已接受行的查询作用域；下批可续读，但matches()/appliedPartnerPolicy仍不能报整库完成。
                    let certificate = incompleteBucketKeys.isEmpty
                        ? PartnerTimelineCertificate(partialGeneration: generation, policy: partnerPolicy)
                        : PartnerTimelineCertificate(partialGeneration: generation, policy: partnerPolicy, incompleteBucketKeys: incompleteBucketKeys)
                    try await certificateStore.stagePartnerTimelineCertificate(certificate, scope: scope)
                }
            }
            try Task.checkCancellation()
            try await validateContext?()
            try Task.checkCancellation()
            let cleanup = try await store.acceptGeneration(
                generation,
                watermark: stagedAssets.map(\.updatedAt).max(),
                historicalCursor: nextCursor,
                expectedAssetCount: expectedCount,
                scope: scope
            )
            try await store.setLastError(deferredBucketReadCount > 0 ? Self.message(for: PartnerTimelinePolicyError.incompleteMonths) : nil, scope: scope)
            return .init(
                mode: mode,
                generation: generation,
                indexedAssetCount: stagedAssets.count,
                indexedPhotoCount: stagedAssets.count { $0.kind == .image },
                indexedVideoCount: stagedAssets.count { $0.kind == .video },
                expectedAssetCount: expectedCount,
                hasMoreHistory: nextCursor != nil,
                cleanup: cleanup,
                hasPendingBucketChanges: hasPendingBucketChanges,
                removedBucketKeys: removedBuckets.sorted(),
                removedBucketAssetCount: removedAssetCount,
                deferredBucketReadCount: deferredBucketReadCount,
                appliedPartnerPolicy: appliedPartnerPolicy
            )
        } catch {
            if !(error is CancellationError) {
                try? await store.setLastError(Self.message(for: error), scope: scope)
            }
            throw error
        }
    }

    /// date是实际成员的墙上日期；只在现有桶的UTC年月内接受完整替换，不自造桶或改变过滤范围。
    private static func belongsToMonth(_ date: Date, bucket: TimelineBucketID) -> Bool {
        guard date.timeIntervalSinceReferenceDate.isFinite, let start = bucket.displayDate else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.dateComponents([.year, .month], from: date) == calendar.dateComponents([.year, .month], from: start)
    }

    private func bucketsToFetch(
        summaries: [TimelineBucketSummary],
        previous: LibraryIndexSnapshot?,
        mode: LibraryIndexSyncMode,
        fullReconciliation: Bool,
        recentOnly: Bool
    ) -> [TimelineBucketSummary] {
        if recentOnly {
            return Array(summaries.prefix(batchSize))
        }
        guard !fullReconciliation else { return summaries }
        switch mode {
        case .recent:
            return Array(summaries.prefix(batchSize))
        case .historical:
            let indexed = Set(previous?.assets.map(\.bucketKey) ?? [])
            return Array(summaries.filter { !indexed.contains($0.id.rawValue) }.prefix(batchSize))
        case .incremental:
            let indexedCounts = Dictionary(grouping: previous?.assets ?? [], by: \.bucketKey)
                .mapValues(\.count)
            if previous?.syncState.historicalCursor != nil {
                // 冷恢复的partial不能把每个尚未读取的月份都算作suspect，恢复后仍逐批持久提交。
                let changed = summaries.filter { indexedCounts[$0.id.rawValue] != nil && indexedCounts[$0.id.rawValue] != $0.assetCount }
                let missing = summaries.filter { indexedCounts[$0.id.rawValue] == nil }
                return Self.deduplicate(Array(summaries.prefix(batchSize)) + changed + Array(missing.prefix(batchSize)))
            }
            let suspect = summaries.filter { indexedCounts[$0.id.rawValue] != $0.assetCount }
            return Self.deduplicate(Array(summaries.prefix(batchSize)) + suspect)
        case .fullReconciliation:
            return summaries
        }
    }

    private func mergedAssets(
        previous: LibraryIndexSnapshot?,
        replacing replacements: [String: [LibraryIndexAssetRecord]]
    ) -> [LibraryIndexAssetRecord] {
        let replacedBuckets = Set(replacements.keys)
        let retained = previous?.assets.filter { !replacedBuckets.contains($0.bucketKey) } ?? []
        return (retained + replacements.values.flatMap(\.self))
            .sorted { lhs, rhs in
                lhs.capturedAt == rhs.capturedAt ? lhs.id < rhs.id : lhs.capturedAt < rhs.capturedAt
            }
    }

    private static func deduplicate(_ summaries: [TimelineBucketSummary]) -> [TimelineBucketSummary] {
        var seen = Set<TimelineBucketID>()
        return summaries.filter { seen.insert($0.id).inserted }
    }

    private static func message(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }

    private static func progress(
        from assets: [LibraryIndexAssetRecord],
        expectedAssetCount: Int
    ) -> LibraryIndexProgress {
        .init(
            indexedAssetCount: assets.count,
            indexedPhotoCount: assets.count { $0.kind == .image },
            indexedVideoCount: assets.count { $0.kind == .video },
            expectedAssetCount: expectedAssetCount
        )
    }
}

private extension LibraryIndexProgress {
    nonisolated func replacing(_ previous: [LibraryIndexAssetRecord], with assets: [LibraryIndexAssetRecord]) -> LibraryIndexProgress {
        .init(
            indexedAssetCount: indexedAssetCount - previous.count + assets.count,
            indexedPhotoCount: indexedPhotoCount - previous.count { $0.kind == .image } + assets.count { $0.kind == .image },
            indexedVideoCount: indexedVideoCount - previous.count { $0.kind == .video } + assets.count { $0.kind == .video },
            expectedAssetCount: expectedAssetCount
        )
    }
}

private nonisolated enum LibraryIndexCatalogBuilder {
    static func build(from assets: [LibraryIndexAssetRecord]) -> [LibraryIndexGroupRecord] {
        LibraryIndexMediaScope.allCases.flatMap { scope in
            let scopedAssets = assets.filter { scope == .videos ? $0.kind == .video : $0.kind != .video }
            return ["day", "week", "month", "year"].flatMap { level in
                build(level: level, assets: scopedAssets, mediaScope: scope)
            }
        }
    }

    private static func build(
        level: String,
        assets: [LibraryIndexAssetRecord],
        mediaScope: LibraryIndexMediaScope
    ) -> [LibraryIndexGroupRecord] {
        let groups = Dictionary(grouping: assets) { asset in
            switch level {
            case "day": asset.dayKey
            case "week": asset.weekKey
            case "month": asset.monthKey
            default: asset.yearKey
            }
        }
        return groups.compactMap { key, members in
            let sorted = members.sorted { $0.capturedAt < $1.capturedAt }
            guard let start = members.map(\.captureLocalDate).min(),
                  let end = members.map(\.captureLocalDate).max() else { return nil }
            return LibraryIndexGroupRecord(
                mediaScope: mediaScope,
                level: level,
                key: key,
                intervalStart: start,
                intervalEnd: end.addingTimeInterval(0.001),
                assetCount: sorted.count,
                owningBucketKeys: Array(Set(sorted.map(\.bucketKey))).sorted(),
                coverAssetIDs: boundedIDs(from: sorted, limit: 12),
                mosaicSeed: stableSeed("\(mediaScope.rawValue):\(level):\(key):\(sorted.count)")
            )
        }
        .sorted { $0.intervalStart < $1.intervalStart }
    }

    private static func boundedIDs(from assets: [LibraryIndexAssetRecord], limit: Int) -> [String] {
        guard assets.count > limit else { return assets.map(\.id) }
        return (0 ..< limit).map { slot in
            assets[slot * (assets.count - 1) / (limit - 1)].id
        }
    }

    private static func stableSeed(_ value: String) -> UInt64 {
        value.utf8.reduce(1_469_598_103_934_665_603) { partial, byte in
            (partial ^ UInt64(byte)) &* 1_099_511_628_211
        }
    }
}

private extension LibraryIndexAssetRecord {
    nonisolated init(asset: TimelineAssetSummary, bucketID: TimelineBucketID) {
        let keys = LibraryIndexCaptureDateKeys(localDate: asset.captureLocalDate)
        self.init(
            id: asset.id,
            ownerID: asset.ownerID,
            kind: asset.mediaKind.libraryIndexKind,
            livePhotoVideoID: asset.livePhotoVideoID,
            capturedAt: asset.capturedAt,
            uploadedAt: asset.uploadedAt,
            updatedAt: asset.thumbnailRevision,
            checksum: nil,
            width: nil,
            height: nil,
            aspectRatio: asset.aspectRatio,
            durationMilliseconds: asset.durationMilliseconds,
            isFavorite: asset.isFavorite,
            visibility: asset.visibility.libraryIndexValue,
            isTrashed: false,
            isOffline: false,
            bucketKey: bucketID.rawValue,
            dayKey: keys.day,
            weekKey: keys.week,
            monthKey: keys.month,
            yearKey: keys.year,
            localOffsetHours: asset.localOffsetHours,
            stackID: asset.stack?.id,
            stackAssetCount: asset.stack?.assetCount,
            projectionType: asset.projectionType,
            thumbhash: asset.thumbhash
        )
    }
}

private extension TimelineVisibility {
    nonisolated var libraryIndexValue: String {
        switch self {
        case .archive: "archive"
        case .timeline: "timeline"
        case .hidden: "hidden"
        case .locked: "locked"
        case let .unknown(value): value
        }
    }
}
