import XCTest
@testable import APIUsageStatus

final class KimiResponseParserTests: XCTestCase {

    private let parser = KimiResponseParser()

    /// Live shape captured 2026-12-25 from `GET https://api.kimi.com/coding/v1/usages`
    /// (verified with both Console API Key and OAuth token). Sanitized: no user/wallet IDs.
    /// Note: legacy top-level `usage` is still sent by the server but is NOT consumed.
    private let liveResponseJSON = """
    {
      "usage": { "limit": "100", "remaining": "100", "resetTime": "2026-12-27T07:28:22.405539Z" },
      "limits": [
        { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
          "detail": { "limit": "100", "used": "10", "remaining": "90", "resetTime": "2026-12-25T10:28:22.405539Z" } }
      ],
      "booster_wallet": { "status": "STATUS_DISABLED" },
      "usages": {
        "limit_5h": { "used_ratio": 0.1033, "reset_time": "2026-12-25T10:28:22Z" },
        "limit_month_total": { "used_ratio": 0.6183, "reset_time": "2027-01-07T00:00:00Z" },
        "limit_month_code": { "used_ratio": 0.5485, "reset_time": "2027-01-07T00:00:00Z" }
      }
    }
    """

    // MARK: - 2026-12 contract

    func testSuccessfulParse2026Contract() throws {
        let response = try parser.parse(liveResponseJSON.data(using: .utf8)!)

        XCTAssertTrue(response.isAvailable)
        XCTAssertNil(response.currency)

        // 5h prefers usages.limit_5h.used_ratio (0.1033 -> 10.3%) over legacy detail 10/100.
        XCTAssertEqual(response.rawData["kimi"], "10.3")
        XCTAssertEqual(response.rawData["kimi:status"], "1")
        XCTAssertEqual(response.rawData["kimi:remaining"], "89.7")
        XCTAssertEqual(response.rawData["kimi:end_time"], String(epochMs("2026-12-25T10:28:22Z")))
        XCTAssertNil(response.metricCycleEndPolicies["kimi"])

        // Monthly shared quota from usages.limit_month_total.
        XCTAssertEqual(response.rawData["kimi:monthly"], "61.8")
        XCTAssertEqual(response.rawData["kimi:monthly:remaining"], "38.2")
        XCTAssertEqual(response.rawData["kimi:monthly:unlimited"], "false")
        XCTAssertEqual(response.rawData["kimi:monthly:end_time"], String(epochMs("2027-01-07T00:00:00Z")))
        XCTAssertNil(response.metricCycleEndPolicies["kimi:monthly"])

        // limit_month_code is a breakdown share, not a standalone metric.
        XCTAssertNil(response.rawData["kimi:month_code"])
        XCTAssertNil(response.rawData["kimi:monthly_code"])

        // Informational fields absent on 2026-12 responses are simply omitted.
        XCTAssertNil(response.rawData["kimi:membership"])
        XCTAssertNil(response.rawData["kimi:parallel_limit"])

        assertNoWeeklyKeys(response)
    }

    func testLegacyUsageIsIgnoredEvenWhenMalformed() throws {
        let json = """
        {
          "usage": { "limit": "abc", "used": "garbage", "resetTime": "not-a-date" },
          "limits": [
            { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
              "detail": { "limit": "100", "used": "25", "resetTime": "2026-12-25T12:00:00Z" } }
          ],
          "usages": {
            "limit_month_total": { "used_ratio": 0.2, "reset_time": "2027-01-07T00:00:00Z" }
          }
        }
        """.data(using: .utf8)!

        let response = try parser.parse(json)

        // No limit_5h entry -> 5h falls back to limits detail; legacy usage must not abort.
        XCTAssertEqual(response.rawData["kimi"], "25.0")
        XCTAssertEqual(response.rawData["kimi:monthly"], "20.0")
        assertNoWeeklyKeys(response)
    }

    func testNoWeeklyKeysEmittedWhenLegacyUsageHasWeeklyLikeShape() throws {
        let response = try parser.parse(liveResponseJSON.data(using: .utf8)!)
        XCTAssertFalse(response.rawData.keys.contains { $0.contains("weekly") })
        assertNoWeeklyKeys(response)
    }

    // MARK: - 5h fallback to limits[] (D3)

    func testFallsBackToDetailWhenLimit5hEntryMissing() throws {
        let json = """
        {
          "usages": {
            "limit_month_total": { "used_ratio": 0.1, "reset_time": "2027-01-07T00:00:00Z" }
          },
          "limits": [
            { "window": { "duration": 60, "timeUnit": "TIME_UNIT_MINUTE" },
              "detail": { "limit": "10", "used": "5", "resetTime": "2026-12-25T11:00:00Z" } },
            { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
              "detail": { "limit": "100", "used": "40", "resetTime": "2026-12-25T15:00:00Z" } }
          ]
        }
        """.data(using: .utf8)!

        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi"], "40.0")
        XCTAssertEqual(response.rawData["kimi:status"], "1")
        XCTAssertEqual(response.rawData["kimi:remaining"], "60.0")
        XCTAssertEqual(response.rawData["kimi:end_time"], String(epochMs("2026-12-25T15:00:00Z")))
        assertNoWeeklyKeys(response)
    }

    func testFallsBackToFirstLimitsEntryWhenWindowUnknownAndLimit5hAbsent() throws {
        let json = """
        {
          "limits": [
            { "window": { "duration": 1440, "timeUnit": "TIME_UNIT_MINUTE" },
              "detail": { "limit": "50", "used": "10", "resetTime": "2026-12-20T00:00:00Z" } }
          ]
        }
        """.data(using: .utf8)!

        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi"], "20.0")
        XCTAssertEqual(response.rawData["kimi:status"], "1")
    }

    func testFiveHourEndTimeFallsBackToDetailWhenLimit5hResetTimeInvalid() throws {
        let json = """
        {
          "limits": [
            { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
              "detail": { "limit": "100", "used": "5", "resetTime": "2026-12-25T10:28:22.405539Z" } }
          ],
          "usages": {
            "limit_5h": { "used_ratio": 0.05, "reset_time": "bad-time" }
          }
        }
        """.data(using: .utf8)!

        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi"], "5.0")
        let expectedDetailEnd = Int64(
            ISO8601DateFormatter.fractional.date(from: "2026-12-25T10:28:22.405539Z")!.timeIntervalSince1970 * 1000
        )
        XCTAssertEqual(response.rawData["kimi:end_time"], String(expectedDetailEnd))
        XCTAssertNil(response.metricCycleEndPolicies["kimi"])
    }

    func testMissingLimit5hAndEmptyLimitsReportsZeroWithRetainPolicy() throws {
        let json = """
        { "usages": { "limit_month_total": { "used_ratio": 0.3, "reset_time": "2027-01-07T00:00:00Z" } } }
        """.data(using: .utf8)!

        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi"], "0.0")
        XCTAssertEqual(response.rawData["kimi:status"], "0")
        XCTAssertEqual(response.rawData["kimi:remaining"], "100.0")
        XCTAssertEqual(response.rawData["kimi:end_time"], "0")
        XCTAssertEqual(response.metricCycleEndPolicies["kimi"], .retainPreviousIfResponseMissing)
        XCTAssertEqual(response.rawData["kimi:monthly"], "30.0")
    }

    func testMissingUsedInFallbackDetailTreatedAsZero() throws {
        let json = """
        {
          "limits": [
            { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
              "detail": { "limit": "100", "remaining": "100", "resetTime": "2026-12-25T10:28:22.405539Z" } }
          ]
        }
        """.data(using: .utf8)!

        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi"], "0.0")
        XCTAssertEqual(response.rawData["kimi:remaining"], "100.0")
        XCTAssertNotEqual(response.rawData["kimi:end_time"], "0")
    }

    // MARK: - Monthly ratio & block edge cases

    func testMonthlyRatioClampsToZeroAndHundred() throws {
        let low = try parser.parse(Data(#"{"usages":{"limit_month_total":{"used_ratio":-0.25,"reset_time":"2027-01-07T00:00:00Z"}}}"#.utf8))
        XCTAssertEqual(low.rawData["kimi:monthly"], "0.0")

        let high = try parser.parse(Data(#"{"usages":{"limit_month_total":{"used_ratio":1.5,"reset_time":"2027-01-07T00:00:00Z"}}}"#.utf8))
        XCTAssertEqual(high.rawData["kimi:monthly"], "100.0")
        XCTAssertEqual(high.rawData["kimi:monthly:unlimited"], "false")
    }

    func testMonthlyMissingUsedRatioInsidePresentBlockIsZeroAndNotUnlimited() throws {
        let json = """
        { "usages": { "limit_month_total": { "reset_time": "2027-01-07T00:00:00Z" } } }
        """.data(using: .utf8)!
        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi:monthly"], "0.0")
        XCTAssertEqual(response.rawData["kimi:monthly:unlimited"], "false")
        XCTAssertEqual(response.rawData["kimi:monthly:end_time"], String(epochMs("2027-01-07T00:00:00Z")))
        XCTAssertNil(response.metricCycleEndPolicies["kimi:monthly"])
    }

    func testMonthlyEmptyObjectWritesZeroEndTimeAndRetainPolicy() throws {
        let json = #"{ "usages": { "limit_month_total": {} } }"#.data(using: .utf8)!
        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi:monthly"], "0.0")
        XCTAssertEqual(response.rawData["kimi:monthly:unlimited"], "false")
        XCTAssertEqual(response.rawData["kimi:monthly:end_time"], "0")
        XCTAssertEqual(response.metricCycleEndPolicies["kimi:monthly"], .retainPreviousIfResponseMissing)
    }

    func testMissingMonthTotalBlockReportsUntrackedUnlimitedWithoutThrowing() throws {
        let json = """
        {
          "usages": {
            "limit_5h": { "used_ratio": 0.25, "reset_time": "2026-12-25T10:28:22Z" }
          }
        }
        """.data(using: .utf8)!

        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi"], "25.0")
        XCTAssertEqual(response.rawData["kimi:monthly"], "0.0")
        XCTAssertEqual(response.rawData["kimi:monthly:unlimited"], "true")
        XCTAssertEqual(response.rawData["kimi:monthly:end_time"], "0")
        XCTAssertEqual(response.metricCycleEndPolicies["kimi:monthly"], .retainPreviousIfResponseMissing)
    }

    func testMissingAllQuotaBlocksReportsDefaultsWithoutThrowing() throws {
        let json = """
        { "user": { "membership": { "level": "LEVEL_FREE" } } }
        """.data(using: .utf8)!
        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi"], "0.0")
        XCTAssertEqual(response.rawData["kimi:status"], "0")
        XCTAssertEqual(response.rawData["kimi:monthly"], "0.0")
        XCTAssertEqual(response.rawData["kimi:monthly:unlimited"], "true")
        XCTAssertEqual(response.metricCycleEndPolicies["kimi"], .retainPreviousIfResponseMissing)
        XCTAssertEqual(response.metricCycleEndPolicies["kimi:monthly"], .retainPreviousIfResponseMissing)
        XCTAssertEqual(response.rawData["kimi:membership"], "LEVEL_FREE")
        assertNoWeeklyKeys(response)
    }

    func testNumericJSONNumbersAndStringRatiosTolerated() throws {
        let json = """
        {
          "usages": {
            "limit_5h": { "used_ratio": 0.5, "reset_time": "2026-12-25T12:00:00Z" },
            "limit_month_total": { "used_ratio": "0.25", "reset_time": "2027-01-07T00:00:00Z" }
          }
        }
        """.data(using: .utf8)!
        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi"], "50.0")
        XCTAssertEqual(response.rawData["kimi:monthly"], "25.0")
    }

    func testInformationalFieldsStillParsedWhenPresent() throws {
        let json = """
        {
          "user": { "membership": { "level": "LEVEL_INTERMEDIATE" } },
          "parallel": { "limit": "20" }
        }
        """.data(using: .utf8)!
        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi:membership"], "LEVEL_INTERMEDIATE")
        XCTAssertEqual(response.rawData["kimi:parallel_limit"], "20")
    }

    // MARK: - Reset time independence

    func testUnparseableMonthlyResetTimeDoesNotDeclareFiveHourPolicy() throws {
        let json = """
        {
          "usages": {
            "limit_5h": { "used_ratio": 0.1, "reset_time": "2026-12-25T10:28:22Z" },
            "limit_month_total": { "used_ratio": 0.5, "reset_time": "not-a-date" }
          }
        }
        """.data(using: .utf8)!
        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi:monthly"], "50.0")
        XCTAssertEqual(response.rawData["kimi:monthly:end_time"], "0")
        XCTAssertEqual(response.metricCycleEndPolicies["kimi:monthly"], .retainPreviousIfResponseMissing)
        XCTAssertNil(response.metricCycleEndPolicies["kimi"])
    }

    func testUnparseableRollingResetTimeDoesNotDeclareMonthlyPolicyWhenMonthlyValid() throws {
        let json = """
        {
          "usages": {
            "limit_5h": { "used_ratio": 0.1, "reset_time": "not-a-date" },
            "limit_month_total": { "used_ratio": 0.5, "reset_time": "2027-01-07T00:00:00Z" }
          }
        }
        """.data(using: .utf8)!
        let response = try parser.parse(json)
        XCTAssertEqual(response.rawData["kimi:end_time"], "0")
        XCTAssertEqual(response.metricCycleEndPolicies["kimi"], .retainPreviousIfResponseMissing)
        XCTAssertNil(response.metricCycleEndPolicies["kimi:monthly"])
        XCTAssertNotEqual(response.rawData["kimi:monthly:end_time"], "0")
    }

    // MARK: - Strictness & error redaction

    func testNonNumericLimitThrowsInFallbackDetail() {
        let missingLimit = #"{ "limits": [ { "window": {"duration":300,"timeUnit":"TIME_UNIT_MINUTE"}, "detail": { "used": "1" } } ] }"#
        XCTAssertThrowsError(try parser.parse(Data(missingLimit.utf8))) { error in
            guard case RefreshError.parsingError = error else { return XCTFail("Expected parsingError, got \(error)") }
        }

        let badLimit = #"{ "limits": [ { "window": {"duration":300,"timeUnit":"TIME_UNIT_MINUTE"}, "detail": { "limit": "abc", "used": "1" } } ] }"#
        XCTAssertThrowsError(try parser.parse(Data(badLimit.utf8))) { error in
            guard case RefreshError.parsingError = error else { return XCTFail("Expected parsingError, got \(error)") }
        }
    }

    func testNonNumericUsedThrowsInFallbackDetail() {
        let json = #"{ "limits": [ { "window": {"duration":300,"timeUnit":"TIME_UNIT_MINUTE"}, "detail": { "limit": "100", "used": "abc" } } ] }"#
        XCTAssertThrowsError(try parser.parse(Data(json.utf8))) { error in
            guard case RefreshError.parsingError = error else { return XCTFail("Expected parsingError, got \(error)") }
        }
    }

    func testNonNumericOrNullMonthlyRatioThrows() {
        for badValue in [#""abc""#, "null", #""nan""#] {
            let json = "{ \"usages\": { \"limit_month_total\": { \"used_ratio\": \(badValue), \"reset_time\": \"2027-01-07T00:00:00Z\" } } }"
            XCTAssertThrowsError(try parser.parse(Data(json.utf8)), "Expected throw for \(badValue)") { error in
                guard case RefreshError.parsingError = error else { return XCTFail("Expected parsingError, got \(error)") }
            }
        }
    }

    func testNonNumericErrorMessageDoesNotEchoOffendingValue() {
        let sentinel = "SENTINEL_SECRET_TOKEN_VALUE"
        let json = "{ \"usages\": { \"limit_month_total\": { \"used_ratio\": \"\(sentinel)\", \"reset_time\": \"2027-01-07T00:00:00Z\" } } }"

        XCTAssertThrowsError(try parser.parse(Data(json.utf8))) { error in
            XCTAssertFalse(String(describing: error).contains(sentinel))
            XCTAssertFalse(error.localizedDescription.contains(sentinel))
        }
    }

    func testInvalidJSONThrows() {
        XCTAssertThrowsError(try parser.parse("not json".data(using: .utf8)!)) { error in
            guard case RefreshError.parsingError = error else { return XCTFail("Expected parsingError, got \(error)") }
        }
    }

    // MARK: - Whitelist diagnostic summary (D4 / L1)

    func testDiagnosticSummaryMatchesWhitelistShapeAndStripsIdentifiers() throws {
        let summary = KimiResponseParser.diagnosticSummary(from: liveResponseJSON.data(using: .utf8)!)
        let expected = "flags=[usages:1,limits:1,legacy_usage:1,booster:1]"
            + ";limit5h{ratio=0.1033,end=\(epochMs("2026-12-25T10:28:22Z"))}"
            + ";monthTotal{ratio=0.6183,end=\(epochMs("2027-01-07T00:00:00Z"))}"
            + ";detail{limit=100,used=10}"
        XCTAssertEqual(summary, expected)
        XCTAssertLessThanOrEqual(summary.count, 512)
    }

    func testDiagnosticSummaryNeverLeaksSentinelIdentifiersFromUserOrBoosterWallet() {
        let sentinelUser = "SENTINEL_USER_ID_LEAK_CHECK"
        let sentinelWallet = "SENTINEL_WALLET_ID_LEAK_CHECK"
        let json = """
        {
          "user": { "userId": "\(sentinelUser)", "businessId": "SENTINEL_BIZ_ID", "email": "SENTINEL_EMAIL_LEAK_CHECK" },
          "booster_wallet": {
            "id": "SENTINEL_WALLET_ID_LEAK_CHECK",
            "userId": "\(sentinelUser)",
            "balance": { "id": "SENTINEL_BALANCE_ID_LEAK_CHECK", "userId": "\(sentinelUser)", "walletId": "\(sentinelWallet)" }
          },
          "usages": {
            "limit_5h": { "used_ratio": 0.1033, "reset_time": "2026-12-25T10:28:22Z" },
            "limit_month_total": { "used_ratio": 0.6183, "reset_time": "2027-01-07T00:00:00Z" }
          },
          "SENTINEL_EXTRA_TOP_KEY": "SENTINEL_EXTRA_TOP_VALUE"
        }
        """.data(using: .utf8)!

        let summary = KimiResponseParser.diagnosticSummary(from: json)
        XCTAssertFalse(summary.contains("SENTINEL"))
        XCTAssertFalse(summary.contains("booster_wallet"))
        XCTAssertFalse(summary.contains("walletId"))
        XCTAssertFalse(summary.contains("userId"))
        XCTAssertTrue(summary.contains("ratio=0.6183"))
        XCTAssertTrue(summary.contains("ratio=0.1033"))
        XCTAssertLessThanOrEqual(summary.count, 512)
    }

    func testDiagnosticSummaryDoesNotEchoNonNumericRatioOrInvalidResetString() {
        let sentinel = "SENTINEL_USER_ID_LEAK_CHECK"
        let json = """
        {
          "usages": {
            "limit_5h": { "used_ratio": 0.1, "reset_time": "2026-12-25T10:28:22Z" },
            "limit_month_total": { "used_ratio": "\(sentinel)", "reset_time": "RESET_\(sentinel)" }
          }
        }
        """.data(using: .utf8)!

        let summary = KimiResponseParser.diagnosticSummary(from: json)
        XCTAssertFalse(summary.contains(sentinel))
        XCTAssertTrue(summary.contains("monthTotal{ratio=non_num,end=invalid}"), "Unexpected summary: \(summary)")
    }

    func testDiagnosticSummaryNonJSONBodyOmitsRawPayload() {
        let raw = "<html>SENTINEL_USER_ID_LEAK_CHECK body text</html>".data(using: .utf8)!
        let summary = KimiResponseParser.diagnosticSummary(from: raw)
        XCTAssertEqual(summary, "<non-json bytes=\(raw.count)>")
        XCTAssertFalse(summary.contains("SENTINEL"))
    }

    // MARK: - Boolean rejection & canonical remaining key (PR review)

    func testBooleanRatioValuesThrowForMonthlyAndFiveHourAndDetailFallback() {
        for bad in ["true", "false"] {
            // monthly used_ratio: true/false must throw (not parse as 100%/0%)
            let monthlyJSON = "{ \"usages\": { \"limit_month_total\": { \"used_ratio\": \(bad) } } }"
            XCTAssertThrowsError(try parser.parse(Data(monthlyJSON.utf8)), "monthly used_ratio=\(bad) must throw") { error in
                guard case RefreshError.parsingError = error else { return XCTFail("Expected parsingError, got \(error)") }
            }

            // limit_5h used_ratio: true/false must throw (even when limits fallback exists, never fall back)
            let fiveHourJSON = """
            {
              "limits": [ { "window": {"duration":300,"timeUnit":"TIME_UNIT_MINUTE"}, "detail": { "limit": "100", "used": "5" } } ],
              "usages": { "limit_5h": { "used_ratio": \(bad) } }
            }
            """
            XCTAssertThrowsError(try parser.parse(Data(fiveHourJSON.utf8)), "limit_5h used_ratio=\(bad) must throw") { error in
                guard case RefreshError.parsingError = error else { return XCTFail("Expected parsingError, got \(error)") }
            }

            // Fallback detail.used and detail.limit booleans must also throw.
            let usedJSON = "{ \"limits\": [ { \"window\": {\"duration\":300,\"timeUnit\":\"TIME_UNIT_MINUTE\"}, \"detail\": { \"limit\": \"100\", \"used\": \(bad) } } ] }"
            XCTAssertThrowsError(try parser.parse(Data(usedJSON.utf8)), "detail.used=\(bad) must throw")
            let limitJSON = "{ \"limits\": [ { \"window\": {\"duration\":300,\"timeUnit\":\"TIME_UNIT_MINUTE\"}, \"detail\": { \"limit\": \(bad), \"used\": \"1\" } } ] }"
            XCTAssertThrowsError(try parser.parse(Data(limitJSON.utf8)), "detail.limit=\(bad) must throw")
        }
    }

    func testDiagnosticSummaryTagsBooleanRatioAsNonNum() {
        let json = #"{ "usages": { "limit_5h": { "used_ratio": true }, "limit_month_total": { "used_ratio": false } } }"#
        let summary = KimiResponseParser.diagnosticSummary(from: Data(json.utf8))
        XCTAssertTrue(summary.contains("limit5h{ratio=non_num,end=invalid}"), "Summary: \(summary)")
        XCTAssertTrue(summary.contains("monthTotal{ratio=non_num,end=invalid}"), "Summary: \(summary)")
        XCTAssertFalse(summary.contains("ratio=1"), "Bool true must not become numeric ratio=1: \(summary)")
    }

    func testCanonicalMonthlyRemainingKeyUsesColonNamespace() throws {
        let response = try parser.parse(liveResponseJSON.data(using: .utf8)!)
        XCTAssertEqual(response.rawData["kimi:monthly:remaining"], "38.2")
        XCTAssertNil(response.rawData["kimi:monthly_remaining"],
                     "Underscored kimi:monthly_remaining is not the contract key; must stay nil")
    }

    // MARK: - Helpers

    private func assertNoWeeklyKeys(_ response: SupplierResponse, file: StaticString = #filePath, line: UInt = #line) {
        for key in response.rawData.keys {
            XCTAssertFalse(key.lowercased().contains("weekly"), "Unexpected weekly rawData key: \(key)", file: file, line: line)
        }
    }

    private func epochMs(_ iso: String) -> Int64 {
        if let date = ISO8601DateFormatter.fractional.date(from: iso) {
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        return Int64(ISO8601DateFormatter.plain.date(from: iso)!.timeIntervalSince1970 * 1000)
    }
}

private extension ISO8601DateFormatter {
    static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
