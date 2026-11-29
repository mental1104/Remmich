import Foundation

/// Small account-scoped display snapshot. Never grants a completed sync or skips reconciliation.
nonisolated struct LibraryIndexSummaryCache: Codable, Equatable {
    let indexed: Int
    let photos: Int
    let videos: Int
    let expected: Int
    let updatedAt: Date?

    private var isValid: Bool {
        indexed >= 0 && photos >= 0 && videos >= 0 && expected >= 0
            && photos <= indexed && videos <= indexed - photos
    }

    static func key(namespace: String) -> String {
        "library-index-display-summary-\(namespace)"
    }

    static func load(from defaults: UserDefaults, namespace: String) -> Self? {
        guard let data = defaults.data(forKey: key(namespace: namespace)),
              let summary = try? JSONDecoder().decode(Self.self, from: data), summary.isValid else { return nil }
        return summary
    }

    func save(to defaults: UserDefaults, namespace: String) {
        guard isValid, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key(namespace: namespace))
    }
}
