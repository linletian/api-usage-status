import Foundation

// MARK: - KimiSupplier

struct KimiSupplier: Supplier {
    let provider: Provider = .kimi

    /// Retired Kimi weekly metric key, kept only to clean persisted `metrics` on load.
    static let legacyWeeklyMetricKey = "kimi:weekly_percent"

    /// Fixed selectable windows for Kimi instances (no weekly window — officially removed).
    static let metricOptions: [MetricConfig] = [
        MetricConfig(key: "kimi", group: "kimi", window: "5h", displayInMenuBar: true),
        MetricConfig(key: "kimi:monthly", group: "kimi", window: "monthly", displayInMenuBar: true)
    ]

    /// M1 migration for persisted/editor Kimi metrics: drop weekly entries only and keep
    /// every surviving metric's key/group/window/order/shortName/displayInMenuBar untouched.
    ///
    /// If removal leaves a previously non-empty list empty (an instance that only tracked
    /// weekly), fall back to the default 5h metric so it does not render a dead placeholder
    /// slot. An already-empty list (`metrics == []`) is preserved unchanged so a user's
    /// intentional pause-tracking choice (issue #20) is never overridden.
    static func sanitizedMetrics(_ metrics: [MetricConfig]) -> [MetricConfig] {
        let filtered = metrics.filter {
            $0.key != legacyWeeklyMetricKey && $0.window != "weekly"
        }
        if filtered.isEmpty && !metrics.isEmpty {
            return [metricOptions[0]]
        }
        return filtered
    }

    private let networkClient = NetworkClient.shared
    private let parser = KimiResponseParser()
    private let logger = AppLogger(category: "supplier")

    func fetchUsage(apiKey: String) async throws -> SupplierResponse {
        // Do NOT set exposesFailureBodyInLog: /usages bodies carry booster_wallet
        // identifiers, so both non-2xx bodies and parse-failure bodies must never
        // be dumped raw at `privacy: .public`.
        let endpoint = Endpoint.get(
            url: URL(string: "https://api.kimi.com/coding/v1/usages")!
        )

        let response = try await networkClient.request(endpoint, apiKey: apiKey)
        let result: SupplierResponse
        do {
            result = try parser.parse(response)
        } catch {
            // Only emit the whitelisted numeric/tag summary — never the raw body,
            // which includes userId and wallet identifiers under booster_wallet.
            logger.osLogger.error(
                "Kimi response parse failed: provider=\(provider.rawValue, privacy: .public), url=\(endpoint.url.absoluteString, privacy: .public); error=\(String(describing: error), privacy: .public); body_summary=\(KimiResponseParser.diagnosticSummary(from: response), privacy: .public)"
            )
            throw error
        }
        logger.info("Kimi usage: 5h=\(result.rawData["kimi"] ?? "unknown")%, monthly=\(result.rawData["kimi:monthly"] ?? "unknown")%")
        return result
    }
}
