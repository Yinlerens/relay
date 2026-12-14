import Foundation
import os

/// Thread-safe cached date formatters & ISO-8601 timestamp helpers shared across Relay modules.
/// Eliminates repeated `DateFormatter` / `ISO8601DateFormatter` allocations on hot paths.
enum SharedDateFormatters: Sendable {
    private final class FormatterBox: @unchecked Sendable {
        let isoFractional: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()

        let isoPlain: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()

        var customFormatters: [String: DateFormatter] = [:]

        func customFormatter(format: String, timeZoneIdentifier: String, localeIdentifier: String) -> DateFormatter {
            let key = "\(format)|\(timeZoneIdentifier)|\(localeIdentifier)"
            if let existing = customFormatters[key] {
                return existing
            }
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: localeIdentifier)
            fmt.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 8 * 3600)
            fmt.dateFormat = format
            if customFormatters.count > 32 {
                customFormatters.removeAll(keepingCapacity: true)
            }
            customFormatters[key] = fmt
            return fmt
        }
    }

    private static let lock = OSAllocatedUnfairLock(initialState: FormatterBox())

    /// Encodes `date` as an Internet ISO-8601 string (UTC).
    static func iso8601String(from date: Date = Date(), fractionalSeconds: Bool = false) -> String {
        lock.withLock { box in
            if fractionalSeconds {
                return box.isoFractional.string(from: date)
            }
            return box.isoPlain.string(from: date)
        }
    }

    /// Parses an ISO-8601 date string, tolerating:
    /// - fractional seconds up to 9 digits (e.g. Rust Chrono nanoseconds),
    /// - space separator instead of `T`,
    /// - timezone-less `yyyy-MM-dd'T'HH:mm:ss` (interpreted as UTC+8).
    static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "current" else { return nil }
        let withT = trimmed.contains("T") ? trimmed : trimmed.replacingOccurrences(of: " ", with: "T")
        let normalized = collapseFractionalSeconds(withT)

        return lock.withLock { box in
            if let d = box.isoFractional.date(from: normalized) {
                return d
            }
            if let d = box.isoPlain.date(from: normalized) {
                return d
            }
            let fallback = box.customFormatter(
                format: "yyyy-MM-dd'T'HH:mm:ss",
                timeZoneIdentifier: "Asia/Shanghai",
                localeIdentifier: "en_US_POSIX"
            )
            return fallback.date(from: normalized)
        }
    }

    /// Parses an ISO-8601 string into Unix epoch seconds.
    static func parseISO8601Timestamp(_ raw: String) -> TimeInterval? {
        parseISO8601Date(raw)?.timeIntervalSince1970
    }

    /// Chronological ascending comparator for ISO-8601 timestamps with lexicographical fallback.
    static func compareISO8601Ascending(_ lhs: String, _ rhs: String) -> Bool {
        if let t1 = parseISO8601Timestamp(lhs), let t2 = parseISO8601Timestamp(rhs), t1 != t2 {
            return t1 < t2
        }
        return lhs < rhs
    }

    /// Parses a date using a cached `DateFormatter` for the given format/timezone/locale.
    static func parseDate(
        _ raw: String,
        format: String,
        timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current,
        localeIdentifier: String = "en_US_POSIX"
    ) -> Date? {
        lock.withLock { box in
            let fmt = box.customFormatter(
                format: format,
                timeZoneIdentifier: timeZone.identifier,
                localeIdentifier: localeIdentifier
            )
            return fmt.date(from: raw)
        }
    }

    /// Formats a date using a cached `DateFormatter` for the given format/timezone/locale.
    static func formatDate(
        _ date: Date,
        format: String,
        timeZone: TimeZone = .current,
        localeIdentifier: String = "zh_Hans_CN"
    ) -> String {
        lock.withLock { box in
            let fmt = box.customFormatter(
                format: format,
                timeZoneIdentifier: timeZone.identifier,
                localeIdentifier: localeIdentifier
            )
            return fmt.string(from: date)
        }
    }

    /// Collapses fractional digits beyond millisecond precision (e.g. `.123456789` -> `.123`)
    /// without invoking NSRegularExpression on every call.
    private static func collapseFractionalSeconds(_ input: String) -> String {
        guard let dotIdx = input.firstIndex(of: ".") else { return input }
        var idx = input.index(after: dotIdx)
        var digitCount = 0
        var keepEnd = idx
        while idx < input.endIndex, input[idx].isASCII, input[idx].isNumber {
            digitCount += 1
            let next = input.index(after: idx)
            if digitCount <= 3 {
                keepEnd = next
            }
            idx = next
        }
        guard digitCount > 3 else { return input }
        return String(input[..<keepEnd]) + String(input[idx...])
    }
}
