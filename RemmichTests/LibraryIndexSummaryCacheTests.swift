import Foundation
import Testing
@testable import Remmich

struct LibraryIndexSummaryCacheTests {
    @Test func coldReadIsAccountIsolatedAndAcceptsServerDeletions() throws {
        let name = "RemmichSummary-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let previous = LibraryIndexSummaryCache(indexed: 88000, photos: 87000, videos: 1000, expected: 88000, updatedAt: Date())
        previous.save(to: defaults, namespace: "account-a")
        let coldDefaults = try #require(UserDefaults(suiteName: name))
        #expect(LibraryIndexSummaryCache.load(from: coldDefaults, namespace: "account-a") == previous)
        #expect(LibraryIndexSummaryCache.load(from: coldDefaults, namespace: "account-b") == nil)
        let empty = LibraryIndexSummaryCache(indexed: 0, photos: 0, videos: 0, expected: 0, updatedAt: Date())
        empty.save(to: defaults, namespace: "account-a")
        #expect(LibraryIndexSummaryCache.load(from: coldDefaults, namespace: "account-a") == empty)
    }

    @Test func corruptAndInconsistentCountsAreNotShownAsLibraryFacts() throws {
        let name = "RemmichSummary-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = LibraryIndexSummaryCache.key(namespace: "a")
        defaults.set(Data("bad-json".utf8), forKey: key)
        #expect(LibraryIndexSummaryCache.load(from: defaults, namespace: "a") == nil)
        try defaults.set(JSONEncoder().encode(LibraryIndexSummaryCache(indexed: 3, photos: 3, videos: 1, expected: 3, updatedAt: nil)), forKey: key)
        #expect(LibraryIndexSummaryCache.load(from: defaults, namespace: "a") == nil)
    }
}
