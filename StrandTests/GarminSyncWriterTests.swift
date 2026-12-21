import XCTest
import WhoopStore
import WhoopProtocol
@testable import StrandImport
@testable import Strand

private struct StubGarminFetcher: GarminPageFetching {
    let summaryJSON: Data
    let sleepJSON: Data
    let hrJSON: Data
    let hrvJSON: Data
    let activitiesJSON: Data

    func fetchDisplayName() async throws -> String { "danny-garmin" }
    func fetchDailySummary(displayName: String, day: String) async throws -> Data? { summaryJSON }
    func fetchDailySleep(displayName: String, day: String) async throws -> Data? { sleepJSON }
    func fetchDailyHeartRate(displayName: String, day: String) async throws -> Data? { hrJSON }
    func fetchHRV(startDay: String, endDay: String) async throws -> Data? { hrvJSON }
    func fetchActivities(startDay: String, endDay: String, limit: Int) async throws -> Data? { activitiesJSON }
}

final class GarminSyncWriterTests: XCTestCase {

    func testPersistWritesAllStoresAndRegistersGarminCloudSource() async throws {
        let store = try await WhoopStore.inMemory()
        let iso = ISO8601DateFormatter()

        var day = WearableDailyRow(day: "2026-12-20")
        day.restingHr = 47
        day.avgHrvMs = 68.5
        day.steps = 12450
        day.totalSleepMin = 450
        day.efficiencyPct = 0.9375

        let session = WearableSleepSession(
            start: iso.date(from: "2026-12-20T02:00:00Z")!,
            end: iso.date(from: "2026-12-20T10:00:00Z")!,
            deepMin: 90, lightMin: 240, remMin: 120, awakeMin: 30,
            totalSleepMin: 450, efficiencyPct: 0.9375,
            avgHr: 50, lowestHr: 47, avgHrvMs: 68.5, respRateBpm: 14.2,
            sleepScore: 86,
            stages: [
                WearableSleepStageInterval(
                    stage: "deep",
                    start: iso.date(from: "2026-12-20T02:00:00Z")!,
                    end: iso.date(from: "2026-12-20T03:30:00Z")!
                )
            ]
        )

        let result = GarminSyncResult(
            days: [day],
            sleeps: [session],
            heartRate: [GarminHRPoint(ts: 1766200000, bpm: 58)],
            workouts: [
                GarminWorkout(
                    start: iso.date(from: "2026-12-20T13:00:00Z")!,
                    end: iso.date(from: "2026-12-20T13:40:00Z")!,
                    activity: "running",
                    energyKcal: 480,
                    distanceM: 8050,
                    avgHr: 146,
                    maxHr: 168,
                    steps: 6800
                )
            ],
            extras: [
                GarminDailyExtra(day: "2026-12-20", key: "ref_sleep_score", value: 86),
                GarminDailyExtra(day: "2026-12-20", key: "ref_body_battery_high", value: 94),
            ],
            deviceModel: "Garmin Connect"
        )

        let summary = try await GarminSyncWriter.persist(result, into: store)
        XCTAssertEqual(summary.days, 1)
        XCTAssertEqual(summary.sleeps, 1)
        XCTAssertEqual(summary.hrSamples, 1)
        XCTAssertEqual(summary.workouts, 1)
        XCTAssertEqual(summary.metricPoints, 2)

        let devices = try DeviceRegistryStore(dbQueue: store.registryWriter).all()
        let garmin = devices.first { $0.id == "garmin-api" }
        XCTAssertEqual(garmin?.brand, "Garmin")
        XCTAssertEqual(garmin?.sourceKind, .cloudImport)
        XCTAssertEqual(garmin?.status, .paired)

        let days = try await store.dailyMetrics(deviceId: "garmin-api", from: "2026-12-19", to: "2026-12-21")
        XCTAssertEqual(days.first?.restingHr, 47)
        XCTAssertEqual(days.first?.avgHrv, 68.5)
        XCTAssertNil(days.first?.recovery)
        XCTAssertNil(days.first?.strain)
    }

    func testCoordinatorSyncsAndMergesOneDay() async throws {
        let store = try await WhoopStore.inMemory()
        let fetcher = StubGarminFetcher(
            summaryJSON: #"{"calendarDate":"2026-12-20","restingHeartRate":50,"totalSteps":10500,"activeKilocalories":550}"#.data(using: .utf8)!,
            sleepJSON: #"{"dailySleepDTO":{"calendarDate":"2026-12-20","sleepStartTimestampGMT":1766196000000,"sleepEndTimestampGMT":1766224800000,"deepSleepSeconds":5400,"lightSleepSeconds":14400,"remSleepSeconds":7200,"awakeSleepSeconds":1800},"restingHeartRate":47,"avgOvernightHrv":66.0}"#.data(using: .utf8)!,
            hrJSON: #"{"heartRateValues":[[1766200000000,56],[1766200120000,60]]}"#.data(using: .utf8)!,
            hrvJSON: #"{"hrvSummaries":[{"calendarDate":"2026-12-20","lastNightAvg":66.0,"weeklyAvg":62.0}]}"#.data(using: .utf8)!,
            activitiesJSON: #"[{"beginTimestamp":1766232000000,"duration":1800,"activityType":{"typeKey":"running"},"calories":350,"distance":5000,"averageHR":145,"maxHR":165}]"#.data(using: .utf8)!
        )

        let coord = GarminSyncCoordinator(fetcher: fetcher, store: store)
        let summary = try await coord.sync(daysBack: 1)
        XCTAssertEqual(summary.days, 1)
        XCTAssertEqual(summary.sleeps, 1)
        XCTAssertEqual(summary.hrSamples, 2)
        XCTAssertEqual(summary.workouts, 1)
    }

    func testOAuth1SignerProducesRFC5849Header() {
        let consumer = GarminOAuth1Signer.Consumer(consumer_key: "ck", consumer_secret: "cs")
        let url = URL(string: "https://connectapi.garmin.com/oauth-service/oauth/preauthorized?ticket=ST-123")!
        let header = GarminOAuth1Signer.authorizationHeader(
            method: "GET", url: url, consumer: consumer,
            timestamp: "1700000000", nonce: "abc123"
        )
        XCTAssertTrue(header.hasPrefix("OAuth "))
        XCTAssertTrue(header.contains(#"oauth_consumer_key="ck""#))
        XCTAssertTrue(header.contains(#"oauth_signature_method="HMAC-SHA1""#))
        XCTAssertTrue(header.contains("oauth_signature="))
    }
}
