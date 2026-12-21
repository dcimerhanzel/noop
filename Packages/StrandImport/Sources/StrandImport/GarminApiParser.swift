import Foundation
import WhoopProtocol

/// Pure, stateless parsers for Garmin Connect REST API JSON payloads (`connectapi.garmin.com`).
///
/// HONEST DATA: Garmin's own scores (sleep score, Body Battery, stress) are emitted ONLY as
/// `GarminDailyExtra` reference series (`ref_*` / `garmin_*`) — never as NOOP Charge/Effort/Rest.
/// NOOP computes its own Charge/Effort/Rest locally from the raw RHR, HRV, sleep, HR, and workout data.
public enum GarminApiParser {

    // MARK: - Daily summary

    /// Parse `/usersummary-service/usersummary/daily/<displayName>?calendarDate=YYYY-MM-DD`.
    public static func parseDailySummary(_ data: Data, fallbackDay: String? = nil)
        -> (day: WearableDailyRow, extras: [GarminDailyExtra])?
    {
        guard let obj = jsonObject(data) else { return nil }
        guard let dayKey = WearableJSON.str(obj, "calendarDate") ?? fallbackDay,
              dayKey.count >= 10 else { return nil }
        let key = String(dayKey.prefix(10))

        var row = WearableDailyRow(day: key)
        var extras: [GarminDailyExtra] = []

        row.restingHr = WearableJSON.posInt(obj, "restingHeartRate")
        row.steps = WearableJSON.posInt(obj, "totalSteps") ?? WearableJSON.posInt(obj, "steps")
        row.distanceM = WearableJSON.posDbl(obj, "totalDistanceMeters")
        row.activeKcal = WearableJSON.posDbl(obj, "activeKilocalories")
        row.totalKcal = WearableJSON.posDbl(obj, "totalKilocalories")
        row.spo2Pct = WearableJSON.posDbl(obj, "averageSpo2")
        row.respRateBpm = WearableJSON.posDbl(obj, "averageWakingRespirationValue")
            ?? WearableJSON.posDbl(obj, "avgWakingRespirationValue")

        if let stress = WearableJSON.posInt(obj, "averageStressLevel"), stress <= 100 {
            row.avgStress = stress
            extras.append(GarminDailyExtra(day: key, key: "garmin_stress", value: Double(stress)))
        }
        if let bbHigh = WearableJSON.posInt(obj, "bodyBatteryHighestValue") {
            extras.append(GarminDailyExtra(day: key, key: "ref_body_battery_high", value: Double(bbHigh)))
        }
        if let bbLow = WearableJSON.posInt(obj, "bodyBatteryLowestValue") {
            extras.append(GarminDailyExtra(day: key, key: "ref_body_battery_low", value: Double(bbLow)))
        }
        if let bbNow = WearableJSON.posInt(obj, "bodyBatteryMostRecentValue") {
            extras.append(GarminDailyExtra(day: key, key: "ref_body_battery", value: Double(bbNow)))
        }

        // Ignore completely empty placeholder days (watch not worn).
        let hasSignal = row.restingHr != nil || row.steps != nil || row.activeKcal != nil
            || row.spo2Pct != nil || row.avgStress != nil || !extras.isEmpty
        return hasSignal ? (row, extras) : nil
    }

    // MARK: - Daily sleep + stage hypnogram + sleep HR

    /// Parse `/wellness-service/wellness/dailySleepData/<displayName>?date=YYYY-MM-DD`.
    public static func parseDailySleep(_ data: Data, fallbackDay: String? = nil) -> GarminSleepResult? {
        guard let root = jsonObject(data) else { return nil }
        let dto = (root["dailySleepDTO"] as? [String: Any]) ?? root

        guard let start = instant(dto, "sleepStartTimestampGMT"),
              let end = instant(dto, "sleepEndTimestampGMT"),
              end > start else { return nil }

        let dayKey = WearableJSON.str(dto, "calendarDate")
            ?? WearableJSON.str(root, "calendarDate")
            ?? fallbackDay
            ?? WearableExportImporter.dayString(end)
        let key = String(dayKey.prefix(10))

        let deep = WearableJSON.posDbl(dto, "deepSleepSeconds").map { $0 / 60.0 }
        let light = WearableJSON.posDbl(dto, "lightSleepSeconds").map { $0 / 60.0 }
        let rem = WearableJSON.posDbl(dto, "remSleepSeconds").map { $0 / 60.0 }
        let awake = WearableJSON.posDbl(dto, "awakeSleepSeconds").map { $0 / 60.0 }

        let stagedTotal = [deep, light, rem].compactMap { $0 }.reduce(0, +)
        let fallbackTotal = WearableJSON.posDbl(dto, "sleepTimeSeconds").map { $0 / 60.0 }
        let totalSleep: Double? = stagedTotal > 0 ? stagedTotal : fallbackTotal

        let eff: Double? = {
            guard let t = totalSleep, t > 0 else { return nil }
            let denom = t + (awake ?? 0)
            return denom > 0 ? min(max(t / denom, 0.0), 1.0) : nil
        }()

        let restingHr = WearableJSON.posInt(root, "restingHeartRate")
            ?? WearableJSON.posInt(dto, "restingHeartRate")
        let avgHrv = WearableJSON.posDbl(root, "avgOvernightHrv")
            ?? WearableJSON.posDbl(dto, "avgOvernightHrv")
        let spo2 = WearableJSON.posDbl(dto, "averageSpO2Value")
            ?? WearableJSON.posDbl(root, "averageSpO2Value")
        let resp = WearableJSON.posDbl(dto, "averageRespirationValue")
            ?? WearableJSON.posDbl(root, "averageRespirationValue")
        let sleepScore = nestedSleepScore(dto) ?? WearableJSON.posInt(dto, "overallSleepScore")

        // Stage hypnogram: Garmin sleepLevels uses activityLevel 0=deep, 1=light, 2=rem, 3=awake.
        var stages: [WearableSleepStageInterval] = []
        if let rawLevels = root["sleepLevels"] as? [[String: Any]] {
            for seg in rawLevels {
                guard let sStart = instant(seg, "startGMT"),
                      let sEnd = instant(seg, "endGMT"),
                      sEnd > sStart,
                      let level = WearableJSON.dbl(seg, "activityLevel"),
                      let name = garminStageName(level) else { continue }
                stages.append(WearableSleepStageInterval(stage: name, start: sStart, end: sEnd))
            }
            stages.sort { $0.start < $1.start }
        }

        // In-sleep HR samples.
        var hrPoints: [GarminHRPoint] = []
        if let rawHR = root["sleepHeartRate"] as? [[String: Any]] {
            for item in rawHR {
                guard let tsDate = instant(item, "startGMT"),
                      let bpm = WearableJSON.posInt(item, "value"),
                      bpm >= 25 && bpm <= 240 else { continue }
                hrPoints.append(GarminHRPoint(ts: Int(tsDate.timeIntervalSince1970), bpm: bpm))
            }
        }

        let avgHr: Int? = hrPoints.isEmpty ? nil : hrPoints.map(\.bpm).reduce(0, +) / hrPoints.count
        let lowestHr = restingHr ?? hrPoints.map(\.bpm).min()

        let session = WearableSleepSession(
            start: start, end: end,
            deepMin: deep, lightMin: light, remMin: rem, awakeMin: awake,
            totalSleepMin: totalSleep, efficiencyPct: eff,
            avgHr: avgHr, lowestHr: lowestHr, avgHrvMs: avgHrv, respRateBpm: resp,
            sleepScore: sleepScore, stages: stages)

        var row = WearableDailyRow(day: key)
        row.totalSleepMin = totalSleep
        row.deepMin = deep
        row.lightMin = light
        row.remMin = rem
        row.awakeMin = awake
        row.efficiencyPct = eff
        row.restingHr = restingHr
        row.avgHrvMs = avgHrv
        row.spo2Pct = spo2
        row.respRateBpm = resp
        row.sleepScore = sleepScore

        var extras: [GarminDailyExtra] = []
        if let sc = sleepScore {
            extras.append(GarminDailyExtra(day: key, key: "ref_sleep_score", value: Double(sc)))
        }

        return GarminSleepResult(day: row, session: session, hr: hrPoints, extras: extras)
    }

    // MARK: - HRV summaries

    /// Parse `/hrv-service/hrv/daily/<start>/<end>` or `/hrv-service/hrv/<date>`.
    public static func parseHRV(_ data: Data) -> (days: [WearableDailyRow], extras: [GarminDailyExtra]) {
        guard let root = jsonObject(data) else { return ([], []) }
        var summaries: [[String: Any]] = []
        if let arr = root["hrvSummaries"] as? [[String: Any]] {
            summaries = arr
        } else if let single = root["hrvSummary"] as? [String: Any] {
            summaries = [single]
        } else if root["calendarDate"] != nil {
            summaries = [root]
        }

        var days: [WearableDailyRow] = []
        var extras: [GarminDailyExtra] = []
        for s in summaries {
            guard let rawDay = WearableJSON.str(s, "calendarDate"), rawDay.count >= 10 else { continue }
            let key = String(rawDay.prefix(10))
            let lastNight = WearableJSON.posDbl(s, "lastNightAvg")
            if let lastNight {
                var row = WearableDailyRow(day: key)
                row.avgHrvMs = lastNight
                days.append(row)
            }
            if let weekly = WearableJSON.posDbl(s, "weeklyAvg") {
                extras.append(GarminDailyExtra(day: key, key: "garmin_hrv_weekly_avg", value: weekly))
            }
        }
        return (days, extras)
    }

    // MARK: - Daily heart-rate stream

    /// Parse `/wellness-service/wellness/dailyHeartRate/<displayName>?date=YYYY-MM-DD`.
    public static func parseDailyHeartRate(_ data: Data) -> [GarminHRPoint] {
        guard let root = jsonObject(data),
              let values = root["heartRateValues"] as? [[Any]] else { return [] }
        var out: [GarminHRPoint] = []
        out.reserveCapacity(values.count)
        for pair in values {
            guard pair.count >= 2,
                  let tsNum = toDouble(pair[0]),
                  let bpmNum = toDouble(pair[1]) else { continue }
            let bpm = Int(bpmNum.rounded())
            guard bpm >= 25 && bpm <= 240 else { continue }
            let tsSec = tsNum >= 1e11 ? Int(tsNum / 1000.0) : Int(tsNum)
            guard tsSec > 0 else { continue }
            out.append(GarminHRPoint(ts: tsSec, bpm: bpm))
        }
        return out
    }

    // MARK: - Activities / Workouts

    /// Parse `/activitylist-service/activities/search/activities?...`.
    public static func parseActivities(_ data: Data) -> [GarminWorkout] {
        guard let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        var out: [GarminWorkout] = []
        for a in arr {
            guard let start = instant(a, "beginTimestamp") ?? parseGarminDateString(WearableJSON.str(a, "startTimeGMT")),
                  let duration = WearableJSON.posDbl(a, "duration"),
                  duration >= 30 else { continue }
            let end = start.addingTimeInterval(duration)
            let typeKey = (a["activityType"] as? [String: Any]).flatMap { WearableJSON.str($0, "typeKey") }
                ?? WearableJSON.str(a, "activityName")
                ?? "workout"
            let sport = normalizeSport(typeKey)
            let kcal = WearableJSON.posDbl(a, "calories")
            let dist = WearableJSON.posDbl(a, "distance")
            let avgHr = WearableJSON.posInt(a, "averageHR")
            let maxHr = WearableJSON.posInt(a, "maxHR")
            let steps = WearableJSON.posInt(a, "steps")
            out.append(GarminWorkout(
                start: start, end: end, activity: sport, source: "garmin-connect",
                energyKcal: kcal, distanceM: dist, avgHr: avgHr, maxHr: maxHr, steps: steps))
        }
        return out
    }

    // MARK: - Day merge helper

    /// Merge multiple partial `WearableDailyRow` records for the same calendar day (e.g. daily
    /// summary + sleep + HRV). Earlier non-nil values win unless a later row fills a nil field;
    /// pass sleep/HRV rows before daily summary if sleep's RHR/HRV should take precedence.
    public static func mergeDays(_ rows: [WearableDailyRow]) -> [WearableDailyRow] {
        var byDay: [String: WearableDailyRow] = [:]
        for r in rows {
            var m = byDay[r.day] ?? WearableDailyRow(day: r.day)
            m.steps = m.steps ?? r.steps
            m.distanceM = m.distanceM ?? r.distanceM
            m.activeKcal = m.activeKcal ?? r.activeKcal
            m.totalKcal = m.totalKcal ?? r.totalKcal
            m.restingHr = m.restingHr ?? r.restingHr
            m.avgHrvMs = m.avgHrvMs ?? r.avgHrvMs
            m.respRateBpm = m.respRateBpm ?? r.respRateBpm
            m.skinTempDevC = m.skinTempDevC ?? r.skinTempDevC
            m.spo2Pct = m.spo2Pct ?? r.spo2Pct
            m.avgStress = m.avgStress ?? r.avgStress
            m.vo2max = m.vo2max ?? r.vo2max
            m.totalSleepMin = m.totalSleepMin ?? r.totalSleepMin
            m.deepMin = m.deepMin ?? r.deepMin
            m.lightMin = m.lightMin ?? r.lightMin
            m.remMin = m.remMin ?? r.remMin
            m.awakeMin = m.awakeMin ?? r.awakeMin
            m.efficiencyPct = m.efficiencyPct ?? r.efficiencyPct
            m.readinessScore = m.readinessScore ?? r.readinessScore
            m.sleepScore = m.sleepScore ?? r.sleepScore
            byDay[r.day] = m
        }
        return byDay.values.sorted { $0.day < $1.day }
    }

    // MARK: - Helpers

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func nestedSleepScore(_ dto: [String: Any]) -> Int? {
        guard let scores = dto["sleepScores"] as? [String: Any],
              let overall = scores["overall"] as? [String: Any] else { return nil }
        return WearableJSON.posInt(overall, "value")
    }

    private static func garminStageName(_ level: Double) -> String? {
        switch Int(level.rounded()) {
        case 0: return "deep"
        case 1: return "light"
        case 2: return "rem"
        case 3: return "wake"
        default: return nil
        }
    }

    private static func instant(_ obj: [String: Any], _ key: String) -> Date? {
        if let n = WearableJSON.dbl(obj, key) {
            return Date(timeIntervalSince1970: n >= 1e11 ? n / 1000.0 : n)
        }
        if let s = WearableJSON.str(obj, key) {
            return parseGarminDateString(s)
        }
        return nil
    }

    /// Garmin GMT strings come as `"2026-12-20T06:15:00.0"` or `"2026-12-20 06:15:00"` or ISO8601.
    static func parseGarminDateString(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let d = WhoopTime.parse(raw, offsetMinutes: 0) { return d }
        let normalized = raw.replacingOccurrences(of: " ", with: "T")
        let withZ = normalized.hasSuffix("Z") ? normalized : normalized + "Z"
        if let d = WhoopTime.parse(withZ, offsetMinutes: 0) { return d }
        let fmts = ["yyyy-MM-dd'T'HH:mm:ss.S'Z'", "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", "yyyy-MM-dd'T'HH:mm:ss'Z'"]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        for fmt in fmts {
            f.dateFormat = fmt
            if let d = f.date(from: withZ) { return d }
        }
        return nil
    }

    private static func toDouble(_ any: Any) -> Double? {
        if let d = any as? Double, d.isFinite { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func normalizeSport(_ raw: String) -> String {
        let k = raw.lowercased()
        if k.contains("run") || k.contains("treadmill") || k.contains("trail") { return "running" }
        if k.contains("walk") { return "walking" }
        if k.contains("cycl") || k.contains("bik") || k.contains("spin") { return "cycling" }
        if k.contains("swim") { return "swimming" }
        if k.contains("strength") || k.contains("weight") { return "strength_training" }
        if k.contains("hik") { return "hiking" }
        if k.contains("yoga") { return "yoga" }
        if k.contains("row") { return "rowing" }
        if k.contains("hiit") || k.contains("cardio") { return "hiit" }
        return k.replacingOccurrences(of: " ", with: "_")
    }
}
