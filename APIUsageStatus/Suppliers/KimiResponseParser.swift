import Foundation

/// Parses Kimi For Coding usage API responses into internal dimension identifiers.
///
/// API response structure (verified 2026-12-25 against `GET https://api.kimi.com/coding/v1/usages`
/// with both Console API Key and CLI OAuth token):
/// ```json
/// {
///   "usage": { "limit": "100", "remaining": "100", "resetTime": "2026-12-27T07:28:22.405539Z" },
///   "limits": [
///     { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
///       "detail": { "limit": "100", "used": "10", "remaining": "90", "resetTime": "2026-12-25T10:28:22.405539Z" } }
///   ],
///   "usages": {
///     "limit_5h": { "used_ratio": 0.1033, "reset_time": "2026-12-25T10:28:22Z" },
///     "limit_month_total": { "used_ratio": 0.6183, "reset_time": "2027-01-07T00:00:00Z" },
///     "limit_month_code": { "used_ratio": 0.5485, "reset_time": "2027-01-07T00:00:00Z" }
///   }
/// }
/// ```
///
/// Kimi officially removed the weekly quota limit; `usages.limit_7d` is absent on live
/// responses. Fixed group `kimi` publishes two optional windows:
/// - 5h rolling window (`key = "kimi"`): prefers `usages.limit_5h` (`used_ratio` / `reset_time`,
///   same source as official CLI `/usage`), falling back to the 300-minute `limits[]` entry
///   when the `limit_5h` entry block is absent. RawData keys: `kimi`, `kimi:status`,
///   `kimi:remaining`, `kimi:end_time`.
/// - Monthly shared quota (`key = "kimi:monthly"`): from `usages.limit_month_total`
///   (`used_ratio` * 100, `reset_time`). RawData keys: `kimi:monthly`,
///   `kimi:monthly:end_time`, `kimi:monthly:unlimited`, `kimi:monthly:remaining`.
///
/// Top-level `usage` is a stale legacy compatibility block (its `remaining` and weekly-style
/// `resetTime` do not track real consumption): it is never read, even when malformed.
/// `usages.limit_month_code` is a breakdown share of `limit_month_total`, not a separate
/// monthly cap, and is not emitted as a standalone metric. `booster_wallet` belongs to the
/// Extra Usage wallet and is never parsed for quota.
///
/// Strictness: `used_ratio` is a JSON number (numeric strings tolerated; JSON booleans
/// rejected via CFBoolean type check, never bridged to 1.0/0.0). A missing
/// `used_ratio` key inside a present block is treated as 0 (proto3 zero omission); a present
/// non-numeric or `null` value throws `RefreshError.parsingError` without echoing the value.
/// Unparseable/missing `reset_time` writes `end_time = "0"` and declares
/// `.retainPreviousIfResponseMissing` under the full metric key (`"kimi"` or `"kimi:monthly"`).
/// When the whole `limit_month_total` block is absent, monthly reports `unlimited = "true"`
/// with `0.0` percent rather than failing a 5h-only refresh.
struct KimiResponseParser {
    /// Fixed group identifier — Kimi For Coding exposes one group for its windows.
    static let groupKey = "kimi"
    /// Full `MetricConfig.key` for the monthly shared-quota metric.
    static let monthlyKey = "kimi:monthly"

    func parse(_ data: Data) throws -> SupplierResponse {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RefreshError.parsingError("Invalid JSON from Kimi API")
        }

        var rawData: [String: String] = [:]
        let group = Self.groupKey
        let monthlyKey = Self.monthlyKey
        var metricCycleEndPolicies: [String: MetricCycleEndPolicy] = [:]

        let usages = json["usages"] as? [String: Any]
        let limits = json["limits"] as? [[String: Any]] ?? []
        let rollingEntry = limits.first(where: { entry in
            guard let window = entry["window"] as? [String: Any] else { return false }
            return Self.tolerantInt(window["duration"]) == 300
                && (window["timeUnit"] as? String) == "TIME_UNIT_MINUTE"
        }) ?? limits.first
        let rollingDetail = rollingEntry?["detail"] as? [String: Any]

        // --- 5h rolling window: prefer usages.limit_5h, fall back to limits[] detail ---
        if let limit5h = usages?["limit_5h"] as? [String: Any] {
            let ratio = try Self.numericValueOrZeroIfOmitted(limit5h, key: "used_ratio")
            let usagePercent = Self.usagePercentFromRatio(ratio)
            rawData[group] = Self.formatPercent(usagePercent)
            rawData["\(group):status"] = "1"
            rawData["\(group):remaining"] = Self.formatPercent(max(0, 100.0 - usagePercent))

            let limit5hEndMs = Self.parseISO8601ToMs(limit5h["reset_time"] as? String) ?? 0
            let detailEndMs = rollingDetail.flatMap { Self.parseISO8601ToMs($0["resetTime"] as? String) } ?? 0
            let endTimeMs = limit5hEndMs > 0 ? limit5hEndMs : detailEndMs
            rawData["\(group):end_time"] = String(endTimeMs)
            if endTimeMs <= 0 {
                metricCycleEndPolicies[group] = .retainPreviousIfResponseMissing
            }
        } else if let detail = rollingDetail {
            let limit = try Self.numericValue(detail, key: "limit")
            let used = try Self.numericValueOrZeroIfOmitted(detail, key: "used")
            let usagePercent = Self.usagePercent(used: used, limit: limit)
            rawData[group] = Self.formatPercent(usagePercent)
            rawData["\(group):status"] = "1"
            rawData["\(group):remaining"] = Self.formatPercent(max(0, 100.0 - usagePercent))
            let parsedEndTimeMs = Self.parseISO8601ToMs(detail["resetTime"] as? String) ?? 0
            rawData["\(group):end_time"] = String(parsedEndTimeMs)
            if parsedEndTimeMs <= 0 {
                metricCycleEndPolicies[group] = .retainPreviousIfResponseMissing
            }
        } else {
            rawData[group] = Self.formatPercent(0)
            rawData["\(group):status"] = "0"
            rawData["\(group):remaining"] = Self.formatPercent(100)
            rawData["\(group):end_time"] = "0"
            metricCycleEndPolicies[group] = .retainPreviousIfResponseMissing
        }

        // --- Monthly shared quota (usages.limit_month_total) ---
        if let monthTotal = usages?["limit_month_total"] as? [String: Any] {
            let ratio = try Self.numericValueOrZeroIfOmitted(monthTotal, key: "used_ratio")
            let usagePercent = Self.usagePercentFromRatio(ratio)
            rawData[monthlyKey] = Self.formatPercent(usagePercent)
            rawData["\(monthlyKey):remaining"] = Self.formatPercent(max(0, 100.0 - usagePercent))
            rawData["\(monthlyKey):unlimited"] = "false"

            let endTimeMs = Self.parseISO8601ToMs(monthTotal["reset_time"] as? String) ?? 0
            rawData["\(monthlyKey):end_time"] = String(endTimeMs)
            if endTimeMs <= 0 {
                metricCycleEndPolicies[monthlyKey] = .retainPreviousIfResponseMissing
            }
        } else {
            rawData[monthlyKey] = Self.formatPercent(0)
            rawData["\(monthlyKey):remaining"] = Self.formatPercent(100)
            rawData["\(monthlyKey):unlimited"] = "true"
            rawData["\(monthlyKey):end_time"] = "0"
            metricCycleEndPolicies[monthlyKey] = .retainPreviousIfResponseMissing
        }

        // --- Optional informational fields (absent on 2026-12+ responses) ---
        if let user = json["user"] as? [String: Any],
           let membership = user["membership"] as? [String: Any],
           let level = membership["level"] as? String {
            rawData["\(group):membership"] = level
        }
        if let parallel = json["parallel"] as? [String: Any],
           let limit = parallel["limit"] {
            rawData["\(group):parallel_limit"] = "\(limit)"
        }

        return SupplierResponse(
            rawData: rawData,
            currency: nil,
            isAvailable: true,
            metricCycleEndPolicies: metricCycleEndPolicies
        )
    }

    /// Redacted diagnostic summary safe for `privacy: .public` logs.
    ///
    /// The raw `/usages` body contains `booster_wallet` with real `userId` and wallet IDs
    /// inside the first 512 characters. This summary emits ONLY fixed labels, 0/1 flags,
    /// numeric values, parsed epoch-ms integers, and fixed tags (`missing` / `non_num` /
    /// `invalid`) — it never interpolates raw strings from the response (not even field
    /// values for non-numeric entries or raw key names), so PII cannot leak by construction.
    static func diagnosticSummary(from data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            return "<non-json bytes=\(data.count)>"
        }

        func flag(_ present: Bool) -> String { present ? "1" : "0" }
        let flags = "flags=[usages:\(flag(json["usages"] is [String: Any])),"
            + "limits:\(flag(json["limits"] != nil)),"
            + "legacy_usage:\(flag(json["usage"] != nil)),"
            + "booster:\(flag(json["booster_wallet"] != nil))]"

        let usages = json["usages"] as? [String: Any]
        let limit5hSummary = (usages?["limit_5h"] as? [String: Any])
            .map { windowTag($0, timeKey: "reset_time") } ?? "missing"
        let monthSummary = (usages?["limit_month_total"] as? [String: Any])
            .map { windowTag($0, timeKey: "reset_time") } ?? "missing"

        let limits = json["limits"] as? [[String: Any]] ?? []
        let rollingEntry = limits.first(where: { entry in
            guard let window = entry["window"] as? [String: Any] else { return false }
            return tolerantInt(window["duration"]) == 300
                && (window["timeUnit"] as? String) == "TIME_UNIT_MINUTE"
        }) ?? limits.first
        let detailSummary: String
        if let detail = rollingEntry?["detail"] as? [String: Any] {
            detailSummary = "{limit=\(scalarTag(detail["limit"])),used=\(scalarTag(detail["used"]))}"
        } else {
            detailSummary = "{missing}"
        }

        let summary = "\(flags);limit5h{\(limit5hSummary)};monthTotal{\(monthSummary)};detail\(detailSummary)"
        return String(summary.prefix(512))
    }

    private static func windowTag(_ entry: [String: Any], timeKey: String) -> String {
        "ratio=\(scalarTag(entry["used_ratio"])),end=\(endTimeTag(entry[timeKey]))"
    }

    private static func scalarTag(_ value: Any?) -> String {
        guard let value else { return "missing" }
        guard let d = numericDouble(value) else { return "non_num" }
        return String(format: "%g", d)
    }

    private static func endTimeTag(_ value: Any?) -> String {
        guard let s = value as? String,
              let ms = parseISO8601ToMs(s),
              ms > 0 else {
            return "invalid"
        }
        return String(ms)
    }

    private static func usagePercent(used: Double, limit: Double) -> Double {
        guard limit > 0 else { return 0 }
        return max(0, min(100, used / limit * 100.0))
    }

    private static func usagePercentFromRatio(_ ratio: Double) -> Double {
        guard ratio.isFinite else { return 0 }
        return max(0, min(100, ratio * 100.0))
    }

    /// Throws when present-but-non-numeric (never echoing the offending value into error text).
    private static func numericValue(_ entry: [String: Any], key: String) throws -> Double {
        if let raw = entry[key] {
            if let d = numericDouble(raw) { return d }
            throw RefreshError.parsingError(
                "Non-numeric value for \(key) in Kimi response (type: \(type(of: raw)))"
            )
        }
        throw RefreshError.parsingError("Missing field in Kimi response: \(key)")
    }

    /// Like `numericValue` but treats an absent key as 0 (proto3 JSON zero omission; used for
    /// `used` and `used_ratio`). JSON `null` (`NSNull`) is NOT treated as missing and throws.
    private static func numericValueOrZeroIfOmitted(_ entry: [String: Any], key: String) throws -> Double {
        guard entry[key] != nil else { return 0 }
        return try numericValue(entry, key: key)
    }

    private static func numericDouble(_ value: Any?) -> Double? {
        // JSONSerialization bridges JSON true/false to __NSCFBoolean (NSNumber
        // subclass) whose `as? Double` is 1.0 / 0.0 — reject CFBoolean before any
        // numeric cast so booleans never satisfy strict numeric fields.
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return nil
        }
        if let d = value as? Double { return d.isFinite ? d : nil }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { let d = n.doubleValue; return d.isFinite ? d : nil }
        if let s = value as? String, let d = Double(s.trimmed), d.isFinite { return d }
        return nil
    }

    private static func tolerantInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private static func formatPercent(_ value: Double) -> String {
        let clamped = min(100.0, max(0.0, value))
        return String(format: "%.1f", clamped)
    }

    /// Parse ISO 8601 timestamps (fractional seconds optional) into epoch milliseconds.
    static func parseISO8601ToMs(_ string: String?) -> Int64? {
        guard let string, !string.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: string) {
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: string) {
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        return nil
    }
}
