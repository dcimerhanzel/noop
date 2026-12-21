import XCTest
@testable import StrandImport

final class GarminApiParserTests: XCTestCase {

    func testParseDailySummaryExtractsMetricsAndReferenceExtras() {
        let json = """
        {
          "calendarDate": "2026-12-20",
          "restingHeartRate": 48,
          "totalSteps": 12450,
          "totalDistanceMeters": 9820.5,
          "activeKilocalories": 640.0,
          "totalKilocalories": 2540.0,
          "averageSpo2": 97.2,
          "averageStressLevel": 24,
          "bodyBatteryHighestValue": 94,
          "bodyBatteryLowestValue": 28,
          "bodyBatteryMostRecentValue": 62
        }
        """.data(using: .utf8)!

        let parsed = GarminApiParser.parseDailySummary(json)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.day.day, "2026-12-20")
        XCTAssertEqual(parsed?.day.restingHr, 48)
        XCTAssertEqual(parsed?.day.steps, 12450)
        XCTAssertEqual(parsed?.day.distanceM, 9820.5)
        XCTAssertEqual(parsed?.day.activeKcal, 640.0)
        XCTAssertEqual(parsed?.day.spo2Pct, 97.2)
        XCTAssertEqual(parsed?.day.avgStress, 24)
        XCTAssertEqual(parsed?.extras.first { $0.key == "ref_body_battery_high" }?.value, 94)
        XCTAssertEqual(parsed?.extras.first { $0.key == "garmin_stress" }?.value, 24)
    }

    func testParseDailySleepExtractsStagesEfficiencyHRAndExtras() {
        let json = """
        {
          "dailySleepDTO": {
            "calendarDate": "2026-12-20",
            "sleepStartTimestampGMT": 1766196000000,
            "sleepEndTimestampGMT": 1766224800000,
            "deepSleepSeconds": 5400,
            "lightSleepSeconds": 14400,
            "remSleepSeconds": 7200,
            "awakeSleepSeconds": 1800,
            "averageSpO2Value": 96.5,
            "averageRespirationValue": 14.2,
            "sleepScores": { "overall": { "value": 86 } }
          },
          "restingHeartRate": 47,
          "avgOvernightHrv": 68.5,
          "sleepLevels": [
            { "startGMT": "2026-12-20T02:00:00.0", "endGMT": "2026-12-20T03:30:00.0", "activityLevel": 0.0 },
            { "startGMT": "2026-12-20T03:30:00.0", "endGMT": "2026-12-20T05:30:00.0", "activityLevel": 1.0 },
            { "startGMT": "2026-12-20T05:30:00.0", "endGMT": "2026-12-20T07:30:00.0", "activityLevel": 2.0 },
            { "startGMT": "2026-12-20T07:30:00.0", "endGMT": "2026-12-20T08:00:00.0", "activityLevel": 3.0 }
          ],
          "sleepHeartRate": [
            { "startGMT": 1766196000000, "value": 52 },
            { "startGMT": 1766196300000, "value": 48 }
          ]
        }
        """.data(using: .utf8)!

        let parsed = GarminApiParser.parseDailySleep(json)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.day.day, "2026-12-20")
        XCTAssertEqual(parsed?.day.totalSleepMin, 450.0)
        XCTAssertEqual(parsed?.day.deepMin, 90.0)
        XCTAssertEqual(parsed?.day.lightMin, 240.0)
        XCTAssertEqual(parsed?.day.remMin, 120.0)
        XCTAssertEqual(parsed?.day.awakeMin, 30.0)
        // Efficiency must be a fraction (0..1): 450 / 480 = 0.9375
        XCTAssertEqual(parsed?.day.efficiencyPct ?? 0, 0.9375, accuracy: 0.001)
        XCTAssertEqual(parsed?.day.avgHrvMs, 68.5)
        XCTAssertEqual(parsed?.day.restingHr, 47)
        XCTAssertEqual(parsed?.day.spo2Pct, 96.5)
        XCTAssertEqual(parsed?.day.respRateBpm, 14.2)
        XCTAssertEqual(parsed?.session.stages.map(\.stage), ["deep", "light", "rem", "wake"])
        XCTAssertEqual(parsed?.hr.count, 2)
        XCTAssertEqual(parsed?.extras.first { $0.key == "ref_sleep_score" }?.value, 86)
    }

    func testParseHRVAndActivitiesAndDailyHeartRate() {
        let hrvJson = """
        {
          "hrvSummaries": [
            { "calendarDate": "2026-12-19", "lastNightAvg": 61.0, "weeklyAvg": 59.5 },
            { "calendarDate": "2026-12-20", "lastNightAvg": 70.0, "weeklyAvg": 61.0 }
          ]
        }
        """.data(using: .utf8)!
        let hrv = GarminApiParser.parseHRV(hrvJson)
        XCTAssertEqual(hrv.days.count, 2)
        XCTAssertEqual(hrv.days[1].avgHrvMs, 70.0)
        XCTAssertEqual(hrv.extras.count, 2)

        let hrJson = """
        {
          "heartRateValues": [
            [1766200000000, 58],
            [1766200120000, null],
            [1766200240000, 62]
          ]
        }
        """.data(using: .utf8)!
        let pts = GarminApiParser.parseDailyHeartRate(hrJson)
        XCTAssertEqual(pts.count, 2)
        XCTAssertEqual(pts[0], GarminHRPoint(ts: 1766200000, bpm: 58))
        XCTAssertEqual(pts[1], GarminHRPoint(ts: 1766200240, bpm: 62))

        let actJson = """
        [
          {
            "beginTimestamp": 1766232000000,
            "duration": 2400.0,
            "activityType": { "typeKey": "running" },
            "calories": 480.0,
            "distance": 8050.0,
            "averageHR": 146,
            "maxHR": 168,
            "steps": 6800
          }
        ]
        """.data(using: .utf8)!
        let acts = GarminApiParser.parseActivities(actJson)
        XCTAssertEqual(acts.count, 1)
        XCTAssertEqual(acts[0].activity, "running")
        XCTAssertEqual(acts[0].energyKcal, 480.0)
        XCTAssertEqual(acts[0].distanceM, 8050.0)
        XCTAssertEqual(acts[0].avgHr, 146)
        XCTAssertEqual(acts[0].maxHr, 168)
        XCTAssertEqual(acts[0].steps, 6800)
    }

    func testMergeDaysPreservesExistingAndFillsMissing() {
        var sleepDay = WearableDailyRow(day: "2026-12-20")
        sleepDay.totalSleepMin = 450
        sleepDay.restingHr = 47

        var summaryDay = WearableDailyRow(day: "2026-12-20")
        summaryDay.restingHr = 50
        summaryDay.steps = 11000
        summaryDay.activeKcal = 520

        var hrvDay = WearableDailyRow(day: "2026-12-20")
        hrvDay.avgHrvMs = 66

        let merged = GarminApiParser.mergeDays([sleepDay, hrvDay, summaryDay])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].restingHr, 47)
        XCTAssertEqual(merged[0].steps, 11000)
        XCTAssertEqual(merged[0].avgHrvMs, 66)
        XCTAssertEqual(merged[0].totalSleepMin, 450)
    }
}
