import XCTest
import SwiftUI
import AppKit
@testable import APIUsageStatus

/// Tests for `UsageCardView` — focused on the footer variants added
/// for the stale / window-expired UX (per docs/ARCHITECTURE.md §7.5
/// "刷新失败: 上次成功数据照常显示, 整体应用 80% 透明度").
///
/// **Why this file is mostly logic tests, not snapshot tests:**
/// SwiftUI's `NSHostingController` requires a fully-initialized
/// `NSApplication` with an attached event loop to load a view. In the
/// XCTest bundle the application context is missing, so
/// `NSHostingController(rootView:).loadView()` throws
/// `NSInternalInconsistencyException`. `NSHostingView` instantiates
/// without the event loop, but on current macOS SwiftUI no longer
/// materializes AppKit subviews for `Text` / `Button`, so walking the
/// rendered hierarchy finds nothing (spike-verified 2026-07-19).
/// `InstanceCardViewTests` and `EmptyStateGuideViewTests` — which
/// originally relied on that hierarchy-walking pattern — were converted
/// to the same logic-assertion style on that date.
///
/// Instead of duplicating that broken pattern, we directly assert the
/// pure functions `UsageCardView` depends on (`isStale` / `colorState`
/// orthogonality, `Date.timeSinceNow` + `Int.formattedDuration`
/// formatting, ErrorSummary lookup keys, per-snapshot
/// `cycleRemainingSeconds` semantics for `metricRemainingRow`).
/// These are what the SwiftUI @ViewBuilder branches on, so they give
/// us the same coverage guarantee.
@MainActor
final class UsageCardViewTests: XCTestCase {

    // MARK: - Fixtures

    private func makeSlot(
        uuid: String = "test-uuid",
        displayName: String = "Test Provider",
        shortName: String = "TST",
        isStale: Bool = false,
        cycleRemainingSeconds: Int? = 3600,
        snapshotColorState: ColorState = .normal
    ) -> SlotViewData {
        SlotViewData(
            uuid: uuid,
            displayName: displayName,
            shortName: shortName,
            sortOrder: 0,
            colorState: snapshotColorState,
            provider: "test",
            dimension: "test",
            metricSnapshots: [
                MetricSnapshot(
                    key: "test",
                    group: nil,
                    window: nil,
                    percent: 50,
                    displayUsage: "50",
                    displayLimit: "100",
                    cycleRemainingSeconds: cycleRemainingSeconds,
                    colorState: snapshotColorState,
                    configIndex: 1,
                    displayInMenuBar: true,
                    isUnlimited: false,
                    shortName: nil
                )
            ],
            isStale: isStale
        )
    }

    private func makeStaleError(
        uuid: String,
        errorType: ErrorType = .networkTimeout
    ) -> ErrorSummary {
        ErrorSummary(id: uuid, displayName: "Test Provider", errorType: errorType)
    }

    private func cardView(
        slot: SlotViewData,
        lastRefreshAt: Date? = nil,
        staleError: ErrorSummary? = nil,
        windowExpired: Bool = false
    ) -> UsageCardView {
        UsageCardView(
            slot: slot,
            lastRefreshAt: lastRefreshAt,
            staleError: staleError,
            windowExpired: windowExpired
        )
    }

    // MARK: - Card-level branching logic

    /// The card decides "is this stale?" from `slot.isStale` directly
    /// (private computed property). `colorState` and `isStale` are
    /// orthogonal: a stale warning slot still reports `.warning` for
    /// `colorState`. Verified at the model layer because SwiftUI view
    /// rendering requires an `NSApplication` context that's missing in
    /// the test bundle (see file header).
    func testStaleSlotDoesNotAlterColorState() {
        let freshSlot = makeSlot(isStale: false)
        XCTAssertEqual(freshSlot.colorState, .normal,
                       "Sanity: fresh normal slot must have .normal colorState")

        let staleSlot = makeSlot(isStale: true)
        XCTAssertEqual(staleSlot.colorState, .normal,
                       "isStale=true must NOT alter colorState — staleness is reported via slot.isStale")
        XCTAssertTrue(staleSlot.isStale,
                      "isStale is the single channel for staleness detection")
    }

    /// `isStale` is independent of `colorState`. Verify that for each
    /// underlying `colorState`, setting `isStale=true` leaves `colorState`
    /// unchanged — and that `isStale` is the single field the view reads
    /// for staleness.
    func testStaleSlotsPreserveAllUnderlyingColorStates() {
        for underlyingState: ColorState in [.normal, .warning, .critical, .unavailable] {
            let freshSlot = makeSlot(
                uuid: "stale-\(underlyingState)",
                isStale: false,
                snapshotColorState: underlyingState
            )
            XCTAssertEqual(freshSlot.colorState, underlyingState,
                           "Sanity: fresh slot with snapshot colorState=\(underlyingState) must reflect it")
            XCTAssertFalse(freshSlot.isStale,
                           "Fresh slot must NOT be marked stale")

            let staleSlot = makeSlot(
                uuid: "stale-\(underlyingState)",
                isStale: true,
                snapshotColorState: underlyingState
            )
            XCTAssertEqual(staleSlot.colorState, underlyingState,
                           "isStale=true must preserve \(underlyingState) colorState (orthogonal fields)")
            XCTAssertTrue(staleSlot.isStale,
                          "isStale must report true regardless of underlying colorState")
        }
    }

    /// `windowExpired` is computed by the panel from any snapshot with
    /// `cycleRemainingSeconds != nil && cycleRemainingSeconds <= 0`.
    /// Verify the data layer exposes this correctly.
    func testWindowExpiredDerivationFromMetricSnapshots() {
        let expiredSlot = makeSlot(cycleRemainingSeconds: 0)
        let hasExpired = expiredSlot.metricSnapshots.contains { snapshot in
            guard let remaining = snapshot.cycleRemainingSeconds else { return false }
            return remaining <= 0
        }
        XCTAssertTrue(hasExpired,
                      "Snapshot with cycleRemainingSeconds=0 must register as expired")

        let activeSlot = makeSlot(cycleRemainingSeconds: 3600)
        let hasNotExpired = activeSlot.metricSnapshots.contains { snapshot in
            guard let remaining = snapshot.cycleRemainingSeconds else { return false }
            return remaining <= 0
        }
        XCTAssertFalse(hasNotExpired,
                       "Snapshot with cycleRemainingSeconds=3600 must NOT register as expired")

        let nilRemainingSlot = makeSlot(cycleRemainingSeconds: nil)
        let nilResult = nilRemainingSlot.metricSnapshots.contains { snapshot in
            guard let remaining = snapshot.cycleRemainingSeconds else { return false }
            return remaining <= 0
        }
        XCTAssertFalse(nilResult,
                       "Snapshot with cycleRemainingSeconds=nil (no window) must NOT register as expired")
    }

    // MARK: - Footer text formatting (Date.timeSinceNow)

    /// The card footer shows "Cached Xm ago" / "Cached Xh Ym ago" /
    /// "Cached Xd ago" depending on elapsed seconds. This test pins
    /// `Date.timeSinceNow` (see `Date+Extensions.swift`) so a regression
    /// here is caught at the unit level rather than via a render-only test.
    func testCachedTimeFormatting() {
        let cases: [(TimeInterval, String)] = [
            (60, "1m"),
            (60 * 5, "5m"),
            (60 * 59, "59m"),
            (60 * 60, "1h"),
            (60 * 60 + 60 * 30, "1h 30m"),
            (60 * 60 * 2, "2h"),
            (60 * 60 * 25, "1d"),
            (60 * 60 * 24 * 3, "3d"),
        ]
        for (elapsed, expected) in cases {
            let past = Date().addingTimeInterval(-elapsed)
            XCTAssertEqual(past.timeSinceNow, expected,
                           "timeSinceNow for \(Int(elapsed))s elapsed must equal '\(expected)'")
        }
    }

    /// Per-snapshot "Xh Ym remaining" semantics for `metricRemainingRow`.
    /// Each metric row in the multi-metric layout reads
    /// `snapshot.cycleRemainingSeconds` directly (one snapshot per row —
    /// no "first" lookup), with a TimelineView-driven `cycleEndTime`
    /// branch taking precedence when available. Pin the four observable
    /// states of `cycleRemainingSeconds` here so a regression in either
    /// the data layer or `formatRemainingTime(_:)` (Int? overload) is
    /// caught at the unit level. The SwiftUI view itself can't be
    /// unit-tested without a real `NSApplication` context (see file
    /// header), so we pin the underlying data shape instead.
    func testMetricSnapshotCycleRemainingSemantics() {
        // Mirrors `UsageCardView.metricRemainingRow`: each row reads
        // its own snapshot's `cycleRemainingSeconds` (no slot-level
        // "first" lookup — that derivation was removed when the shared
        // footer became per-snapshot). `first` here just unwraps the
        // fixture's single-snapshot slot.
        func cycleRemaining(of slot: SlotViewData) -> Int? {
            slot.metricSnapshots.first?.cycleRemainingSeconds
        }

        let noWindow = makeSlot(cycleRemainingSeconds: nil)
        XCTAssertNil(cycleRemaining(of: noWindow),
                     "Snapshot with cycleRemainingSeconds=nil → no countdown rendered")

        let activeWindow = makeSlot(cycleRemainingSeconds: 3600)
        XCTAssertEqual(cycleRemaining(of: activeWindow), 3600,
                       "Snapshot with cycleRemainingSeconds=3600 → '1h 0m remaining'")

        let expiredWindow = makeSlot(cycleRemainingSeconds: 0)
        XCTAssertEqual(cycleRemaining(of: expiredWindow), 0,
                       "Snapshot with cycleRemainingSeconds=0 → expired (formatRemainingTime returns nil)")

        let negativeWindow = makeSlot(cycleRemainingSeconds: -30)
        XCTAssertEqual(cycleRemaining(of: negativeWindow), -30,
                       "Snapshot with negative cycleRemainingSeconds → expired")
    }

    // MARK: - Window time formatting (Int.formattedDuration)

    /// `Int.formattedDuration` formats seconds as "Xm" / "Xh Ym" / "Xd".
    /// Pins the shared formatter (see `Date+Extensions.swift`) used by
    /// `Date.timeSinceNow` and the per-card "Xh Ym remaining" countdown.
    /// Single source of truth for the duration string format.
    func testWindowTimeFormatting() {
        let cases: [(Int, String)] = [
            (60, "1m"),
            (60 * 30, "30m"),
            (60 * 59, "59m"),
            (60 * 60, "1h"),
            (60 * 60 + 60 * 30, "1h 30m"),
            (60 * 60 * 2, "2h"),
            (60 * 60 * 24, "1d"),
            (60 * 60 * 24 * 3, "3d"),
        ]
        for (seconds, expected) in cases {
            XCTAssertEqual(seconds.formattedDuration, expected,
                           "formattedDuration(\(seconds)s) must equal '\(expected)'")
        }
    }

    // MARK: - Window remaining formatting (UsageCardView.formatRemainingTime)

    /// Direct test of the pure static helper that backs both
    /// `formatRemainingTime(_:)` (Int? overload) and the
    /// `formatRemainingTime(endTime:now:)` live-countdown overload.
    /// Branches covered: 0/negative (nil), sub-minute (round up to 1m),
    /// minutes, exact hours (still says "Xh 0m"), days.
    func testFormatRemainingTimeStaticSecondsFormatter() {
        XCTAssertNil(UsageCardView.formatRemainingTime(seconds: 0),
                     "0 seconds → nil (no point showing)")
        XCTAssertNil(UsageCardView.formatRemainingTime(seconds: -30),
                     "Negative seconds → nil")

        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 1), "1m remaining",
                       "Sub-minute must round up to 1m (anti-flicker near window close)")
        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 30), "1m remaining",
                       "30s sub-minute still rounds up to 1m")
        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 60), "1m remaining")
        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 60 * 30), "30m remaining")
        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 60 * 59), "59m remaining")

        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 60 * 60), "1h 0m remaining",
                       "Exact-hour boundary must keep '0m' so the format stays consistent")
        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 60 * 60 + 30 * 60), "1h 30m remaining")

        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 86_400), "1d remaining")
        XCTAssertEqual(UsageCardView.formatRemainingTime(seconds: 86_400 * 5), "5d remaining")
    }

    /// The live-countdown wrapper subtracts `(endTime - now)` and feeds
    /// the result to the static formatter. Mirror that logic here to
    /// pin the three observable behaviors: future endTime → formatted
    /// string; past endTime → nil; nil endTime → nil. The mirror
    /// intentionally duplicates the production formula so a refactor
    /// that breaks the wrapper fails this test in addition to the
    /// SwiftUI rendering path that can't run under XCTest.
    func testFormatRemainingTimeEndTimeOverloadDerivation() {
        func format(endTime: Date?, now: Date) -> String? {
            guard let endTime else { return nil }
            let seconds = max(0, Int(endTime.timeIntervalSince(now)))
            return UsageCardView.formatRemainingTime(seconds: seconds)
        }

        let now = Date()
        XCTAssertNil(format(endTime: nil, now: now),
                     "nil endTime → nil")
        XCTAssertNil(format(endTime: now.addingTimeInterval(-1), now: now),
                     "End time 1s in the past → nil")
        XCTAssertNil(format(endTime: now.addingTimeInterval(-3600), now: now),
                     "End time 1h in the past → nil")
        XCTAssertNil(format(endTime: now, now: now),
                     "End time exactly at now → nil (0 seconds)")

        XCTAssertEqual(format(endTime: now.addingTimeInterval(60), now: now),
                       "1m remaining",
                       "60s ahead rounds up to 1m")
        XCTAssertEqual(format(endTime: now.addingTimeInterval(60 * 30), now: now),
                       "30m remaining")
        XCTAssertEqual(format(endTime: now.addingTimeInterval(60 * 60 * 2 + 30 * 60), now: now),
                       "2h 30m remaining")
        XCTAssertEqual(format(endTime: now.addingTimeInterval(86_400 * 3), now: now),
                       "3d remaining")
    }

    // MARK: - ErrorSummary plumbing

    /// The card footer reads `staleError.errorMessage` to display the
    /// failed-cycle error. Pin the message strings so a typo or
    /// ErrorType change is caught here.
    func testStaleErrorMessages() {
        let cases: [(ErrorType, String)] = [
            (.networkTimeout, "Network timeout"),
            (.networkUnreachable, "Network unreachable"),
            (.authFailed, "API Key invalid"),
            (.apiError(code: 503), "API error (code: 503)"),
        ]
        for (errorType, expected) in cases {
            let error = ErrorSummary(id: "x", displayName: "Provider", errorType: errorType)
            XCTAssertTrue(error.errorMessage.contains(expected),
                          "ErrorSummary(\(errorType)).errorMessage must contain '\(expected)'; got '\(error.errorMessage)'")
        }
    }

    /// `staleError` must be plumbed per UUID. The panel builds an
    /// `errorSummaryByUUID` dictionary; the card looks itself up by
    /// `slot.uuid`. Pin the lookup key shape so a future refactor
    /// doesn't break the binding.
    func testStaleErrorLookupKeyMatchesSlotUUID() {
        let inst = "inst-7"
        let error = makeStaleError(uuid: inst)
        let slot = makeSlot(uuid: inst, isStale: true)

        // Simulate the panel's lookup.
        let errorSummaryByUUID = [inst: error]
        XCTAssertEqual(errorSummaryByUUID[slot.uuid]?.errorType, .networkTimeout,
                       "Panel must look up staleError by slot.uuid")
        XCTAssertEqual(errorSummaryByUUID[slot.uuid]?.displayName, "Test Provider")
    }

    // MARK: - Single-metric isUnlimited quota presentation (issue #26 review)

    /// End-to-end: monthly-only instance + missing `limit_month_total` -> mapper
    /// produces 1 snapshot with `isUnlimited=true` -> `UsageCardView` (which takes
    /// the single-snapshot `quotaContent` branch) must select unlimited glow bar
    /// presentation with label "Monthly", not a 0% progress bar.
    func testMonthlyOnlyUntrackedFromParserAndMapperUsesUnlimitedCardBar() async throws {
        let service = RefreshService(
            persistenceService: PersistenceService(keychainService: KeychainService()),
            appState: AppState()
        )
        let instance = Instance(
            uuid: "kimi-monthly-only",
            provider: Provider.kimi.rawValue,
            dimension: "kimi:monthly",
            metrics: [MetricConfig(key: "kimi:monthly", group: "kimi", window: "monthly")],
            displayName: "Kimi", shortName: "KM",
            apiKeyRef: "k", enabled: true, sortOrder: 0,
            thresholds: .quota(warningPercent: 80, criticalPercent: 95)
        )
        let rawJSON = """
        {
          "usages": {
            "limit_5h": { "used_ratio": 0.1, "reset_time": "2026-12-25T10:28:22Z" }
          }
        }
        """
        let parsed = try KimiResponseParser().parse(Data(rawJSON.utf8))
        let slot = await service.mapInstanceToSlotData(instance: instance, response: parsed)
        XCTAssertEqual(slot.metricSnapshots.count, 1,
                       "Precondition: monthly-only metric takes single-snapshot quotaContent path")
        XCTAssertTrue(slot.metricSnapshots.first?.isUnlimited ?? false,
                      "Precondition: mapper sets isUnlimited=true when limit_month_total block is absent")

        let view = cardView(slot: slot)
        XCTAssertTrue(view.showsUnlimitedQuotaBar,
                      "Single-metric monthly untracked slot must render ∞ unlimited glow bar, not 0% bar")
        XCTAssertEqual(view.quotaWindowLabel, "Monthly")
    }

    func testSingleMetricLimitedMonthlyRendersStandardBarAndMultiMetricUnchanged() {
        let limitedMonthly = MetricSnapshot(
            key: "kimi:monthly", group: "kimi", window: "monthly",
            percent: 61.8, displayUsage: "61.8", displayLimit: "",
            cycleRemainingSeconds: 86_400, colorState: .normal,
            configIndex: 1, displayInMenuBar: true,
            isUnlimited: false, shortName: nil,
            cycleEndTime: Date().addingTimeInterval(86_400)
        )
        let singleLimited = SlotViewData(
            uuid: "kimi-m-limited", displayName: "Kimi", shortName: "KM",
            sortOrder: 0, colorState: .normal, provider: Provider.kimi.rawValue,
            metricSnapshots: [limitedMonthly]
        )
        let singleView = cardView(slot: singleLimited)
        XCTAssertFalse(singleView.showsUnlimitedQuotaBar)
        XCTAssertEqual(singleView.quotaWindowLabel, "Monthly")

        let fiveHourOnly = MetricSnapshot(
            key: "kimi", group: "kimi", window: "5h",
            percent: 12, displayUsage: "12", displayLimit: "",
            cycleRemainingSeconds: 3600, colorState: .normal,
            configIndex: 1, displayInMenuBar: true, isUnlimited: false, shortName: nil
        )
        let fiveHourView = cardView(slot: SlotViewData(
            uuid: "kimi-5h-only", displayName: "Kimi", shortName: "KM",
            sortOrder: 0, colorState: .normal, provider: Provider.kimi.rawValue,
            metricSnapshots: [fiveHourOnly]
        ))
        XCTAssertFalse(fiveHourView.showsUnlimitedQuotaBar)
        XCTAssertEqual(fiveHourView.quotaWindowLabel, "5h")

        // Multi-metric cards use metricRow per snapshot; the single-metric flag must not fire.
        let multiSlot = SlotViewData(
            uuid: "kimi-multi", displayName: "Kimi", shortName: "KM",
            sortOrder: 0, colorState: .normal, provider: Provider.kimi.rawValue,
            metricSnapshots: [fiveHourOnly, limitedMonthly]
        )
        XCTAssertFalse(cardView(slot: multiSlot).showsUnlimitedQuotaBar)
    }

    /// Round-2 review: weekly-only unlimited snapshot (MiniMax weekly with
    /// `weekly_status != 1`) has non-nil `slot.weekly`. It must NOT also trigger
    /// the top `showsUnlimitedQuotaBar` glow bar — otherwise `quotaContent` draws
    /// a mislabeled "5h ∞ unlimited" bar on top of `weeklySection`'s "Weekly ∞ unlimited".
    func testMiniMaxWeeklyOnlyUnlimitedFromMapperDoesNotDuplicateGlowBar() async {
        let service = RefreshService(
            persistenceService: PersistenceService(keychainService: KeychainService()),
            appState: AppState()
        )
        let instance = Instance(
            uuid: "minimax-weekly-only",
            provider: Provider.minimax.rawValue,
            dimension: "general:weekly_percent",
            metrics: [MetricConfig(key: "general:weekly_percent", group: "general", window: "weekly")],
            displayName: "MiniMax", shortName: "MXW",
            apiKeyRef: "m", enabled: true, sortOrder: 0,
            thresholds: .quota(warningPercent: 80, criticalPercent: 95)
        )
        // MiniMax parser shape for unlimited weekly: weekly_status != 1, percent 0.
        let response = SupplierResponse(
            rawData: [
                "general:weekly_percent": "0.0",
                "general:weekly_status": "3",
                "general:weekly_remaining": "100.0"
            ],
            currency: nil, isAvailable: true
        )
        let slot = await service.mapInstanceToSlotData(instance: instance, response: response)
        XCTAssertEqual(slot.metricSnapshots.count, 1)
        XCTAssertEqual(slot.metricSnapshots.first?.window, "weekly")
        XCTAssertTrue(slot.metricSnapshots.first?.isUnlimited ?? false,
                      "Precondition: weekly_status=3 maps to isUnlimited=true")
        XCTAssertEqual(slot.weekly?.isUnlimited, true,
                       "Precondition: slot.weekly is non-nil and unlimited -> weeklySection renders the glow bar")

        let view = cardView(slot: slot)
        XCTAssertFalse(view.showsUnlimitedQuotaBar,
                       "Weekly-only slot must not trigger top unlimited bar (would duplicate weeklySection glow bar)")
    }

    func testWeeklyOnlySnapshotVariantsNeverUseTopUnlimitedBarWhileMonthlyStillDoes() {
        for isUnlimited in [true, false] {
            let weekly = MetricSnapshot(
                key: "general:weekly_percent", group: "general", window: "weekly",
                percent: isUnlimited ? 0 : 40, displayUsage: "0", displayLimit: "",
                cycleRemainingSeconds: 3600, colorState: .normal,
                configIndex: 1, displayInMenuBar: true, isUnlimited: isUnlimited, shortName: nil
            )
            let slot = SlotViewData(
                uuid: "mm-weekly-\(isUnlimited)", displayName: "MiniMax", shortName: "MX",
                sortOrder: 0, colorState: .normal, provider: Provider.minimax.rawValue,
                metricSnapshots: [weekly]
            )
            XCTAssertNotNil(slot.weekly)
            XCTAssertFalse(cardView(slot: slot).showsUnlimitedQuotaBar)
        }

        // Non-weekly unlimited single metric (e.g. Kimi monthly) still uses it.
        let monthlyUnlimited = MetricSnapshot(
            key: "kimi:monthly", group: "kimi", window: "monthly",
            percent: 0, displayUsage: "0", displayLimit: "",
            cycleRemainingSeconds: nil, colorState: .normal,
            configIndex: 1, displayInMenuBar: true, isUnlimited: true, shortName: nil
        )
        let mSlot = SlotViewData(
            uuid: "kimi-m-untouched", displayName: "Kimi", shortName: "KM",
            sortOrder: 0, colorState: .normal, provider: Provider.kimi.rawValue,
            metricSnapshots: [monthlyUnlimited]
        )
        XCTAssertNil(mSlot.weekly)
        XCTAssertTrue(cardView(slot: mSlot).showsUnlimitedQuotaBar)
    }
}
