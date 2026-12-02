import Foundation

/// Original preference requires a measured private peer, unmetered Wi-Fi and enough recent headroom.
/// Wi-Fi or a user-named primary route alone never proves a fast local connection.
nonisolated struct VideoNetworkSample: Sendable {
    let endpoint: URL
    let privatePeer: Bool
    let bitsPerSecond: Double
    let recordedAt: Date

    static func isPrivatePeer(_ address: String) -> Bool {
        let value = address.lowercased().replacingOccurrences(of: "::ffff:", with: "")
        let parts = value.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4, parts.allSatisfy({ (0 ... 255).contains($0) }) {
            return parts[0] == 10 || (parts[0] == 172 && (16 ... 31).contains(parts[1]))
                || (parts[0] == 192 && parts[1] == 168)
        }
        return value.contains(":") && (value.hasPrefix("fc") || value.hasPrefix("fd"))
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        func port(_ value: URL) -> Int? {
            value.port ?? (value.scheme == "https" ? 443 : value.scheme == "http" ? 80 : nil)
        }
        return lhs.scheme?.lowercased() == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased()
            && port(lhs) == port(rhs)
    }

    func prefersOriginal(endpoint current: URL, unmeteredWiFi: Bool, originalBitrate: Double?, now: Date) -> Bool {
        let age = now.timeIntervalSince(recordedAt)
        guard unmeteredWiFi, privatePeer, Self.sameOrigin(endpoint, current), (0 ... 30).contains(age),
              let originalBitrate, originalBitrate.isFinite, originalBitrate > 0, bitsPerSecond.isFinite else { return false }
        return bitsPerSecond >= max(20_000_000, originalBitrate * 2.5)
    }
}
