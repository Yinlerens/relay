import CryptoKit
import Foundation

/// Pure SHA-256 fingerprinting and adjacent history folding utilities shared across game/timeline modules
/// (e.g. `WuwaStorage` and `ZzzStorage`).
enum SharedHistoryFingerprint: Sendable {
    /// Returns the lowercase 64-char hex SHA-256 digest of a UTF-8 string.
    static func sha256Hex(_ material: String) -> String {
        sha256Hex(Data(material.utf8))
    }

    /// Returns the lowercase 64-char hex SHA-256 digest of raw bytes.
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Formats normalized `key=value` pairs joined deterministically for fingerprint material construction.
    static func canonicalKeyValueList(
        _ pairs: [(String, String)],
        pairSeparator: String = "=",
        itemSeparator: String = ","
    ) -> String {
        pairs.map { key, value in
            let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(k)\(pairSeparator)\(v)"
        }.joined(separator: itemSeparator)
    }

    /// Sorts `existing + incoming` chronologically ascending by ISO-8601 timestamp, folds adjacent entries
    /// sharing the same fingerprint (preserving A -> B -> A progressions and keeping the earlier timestamp
    /// while enriching missing fields via `mergeDuplicate`), caps to the latest `limit` snapshots,
    /// assigns monotonic `1...N` sequential IDs, and returns entries in newest-first order.
    static func foldAdjacentHistory<Entry>(
        existing: [Entry],
        incoming: [Entry],
        limit: Int = 50,
        recordedAt: (Entry) -> String,
        fingerprint: (Entry) -> String,
        mergeDuplicate: (_ earlier: inout Entry, _ later: Entry) -> Void,
        assignSequentialId: (_ entry: inout Entry, _ id: Int) -> Void
    ) -> (newestFirst: [Entry], netAdded: Int) {
        let combined = (existing + incoming).sorted { lhs, rhs in
            SharedDateFormatters.compareISO8601Ascending(recordedAt(lhs), recordedAt(rhs))
        }

        var folded: [Entry] = []
        folded.reserveCapacity(combined.count)
        for item in combined {
            if var last = folded.last, fingerprint(last) == fingerprint(item) {
                mergeDuplicate(&last, item)
                folded[folded.count - 1] = last
            } else {
                folded.append(item)
            }
        }

        let effectiveLimit = max(1, limit)
        let capped = Array(folded.suffix(effectiveLimit))
        var newestFirst: [Entry] = []
        newestFirst.reserveCapacity(capped.count)
        for (idx, var entry) in capped.enumerated() {
            assignSequentialId(&entry, idx + 1)
            newestFirst.append(entry)
        }
        newestFirst.reverse()

        let netAdded = max(0, newestFirst.count - existing.count)
        return (newestFirst, netAdded)
    }

    /// Sanitizes an arbitrary identifier into a safe single path component.
    static func safePathComponent(_ raw: String, fallback: String = "default") -> String {
        let cleaned = raw.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return cleaned.isEmpty ? fallback : cleaned
    }
}
