import Foundation
import WhoopStore
import StrandImport

/// Progress update emitted during a Garmin Connect sync pass.
struct GarminSyncProgress: Equatable, Sendable {
    let stage: String
    let completed: Int
    let total: Int
}

/// Orchestrates pulling daily summaries, sleep (+ stage hypnograms), HRV, all-day HR, and
/// workouts from Garmin Connect across a date window, then persists them into `WhoopStore`.
final class GarminSyncCoordinator {
    private let fetcher: GarminPageFetching
    private let store: WhoopStore

    init(fetcher: GarminPageFetching, store: WhoopStore) {
        self.fetcher = fetcher
        self.store = store
    }

    /// Sync the last `daysBack` calendar days (inclusive of `today`).
    func sync(daysBack: Int, today: Date = Date(),
              onProgress: @escaping @Sendable (GarminSyncProgress) -> Void = { _ in }) async throws -> GarminSyncSummary {
        let clamped = max(1, min(daysBack, 90))
        let days = Self.dayKeys(endingAt: today, count: clamped)
        guard let startDay = days.first, let endDay = days.last else {
            return GarminSyncSummary()
        }

        onProgress(GarminSyncProgress(stage: "Profile", completed: 0, total: days.count + 2))
        let displayName = try await fetcher.fetchDisplayName()

        var sleepRows: [WearableDailyRow] = []
        var hrvRows: [WearableDailyRow] = []
        var summaryRows: [WearableDailyRow] = []
        var sleeps: [WearableSleepSession] = []
        var hrPoints: [GarminHRPoint] = []
        var extras: [GarminDailyExtra] = []
        var workouts: [GarminWorkout] = []

        // 1. HRV range (single call covers the full window).
        onProgress(GarminSyncProgress(stage: "HRV", completed: 1, total: days.count + 2))
        if let hrvData = try? await fetcher.fetchHRV(startDay: startDay, endDay: endDay) {
            let parsed = GarminApiParser.parseHRV(hrvData)
            hrvRows.append(contentsOf: parsed.days)
            extras.append(contentsOf: parsed.extras)
        }

        // 2. Activities range.
        onProgress(GarminSyncProgress(stage: "Workouts", completed: 2, total: days.count + 2))
        if let actData = try? await fetcher.fetchActivities(startDay: startDay, endDay: endDay, limit: max(50, clamped * 2)) {
            workouts = GarminApiParser.parseActivities(actData)
        }

        // 3. Per-day wellness: sleep, daily summary, and daily HR stream.
        for (idx, dayKey) in days.enumerated() {
            onProgress(GarminSyncProgress(stage: dayKey, completed: idx + 3, total: days.count + 2))

            if let sleepData = try? await fetcher.fetchDailySleep(displayName: displayName, day: dayKey),
               let parsedSleep = GarminApiParser.parseDailySleep(sleepData, fallbackDay: dayKey) {
                sleepRows.append(parsedSleep.day)
                sleeps.append(parsedSleep.session)
                hrPoints.append(contentsOf: parsedSleep.hr)
                extras.append(contentsOf: parsedSleep.extras)
            }

            if let sumData = try? await fetcher.fetchDailySummary(displayName: displayName, day: dayKey),
               let parsedSum = GarminApiParser.parseDailySummary(sumData, fallbackDay: dayKey) {
                summaryRows.append(parsedSum.day)
                extras.append(contentsOf: parsedSum.extras)
            }

            if let hrData = try? await fetcher.fetchDailyHeartRate(displayName: displayName, day: dayKey) {
                hrPoints.append(contentsOf: GarminApiParser.parseDailyHeartRate(hrData))
            }
        }

        // Merge daily rows: sleep + HRV first (so overnight RHR / HRV take precedence), then daily summary.
        let mergedDays = GarminApiParser.mergeDays(sleepRows + hrvRows + summaryRows)
        // Deduplicate HR samples by timestamp.
        var hrByTs: [Int: Int] = [:]
        for pt in hrPoints { hrByTs[pt.ts] = pt.bpm }
        let dedupedHR = hrByTs.keys.sorted().map { GarminHRPoint(ts: $0, bpm: hrByTs[$0]!) }

        let result = GarminSyncResult(
            days: mergedDays,
            sleeps: sleeps,
            heartRate: dedupedHR,
            workouts: workouts,
            extras: extras,
            deviceModel: "Garmin Connect"
        )
        return try await GarminSyncWriter.persist(result, into: store)
    }

    /// Generate `count` consecutive `yyyy-MM-dd` keys ending on `endingAt` (ascending).
    static func dayKeys(endingAt date: Date, count: Int) -> [String] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = cal.timeZone
        fmt.dateFormat = "yyyy-MM-dd"
        let start = cal.startOfDay(for: date)
        return (0..<count).reversed().compactMap { offset in
            cal.date(byAdding: .day, value: -offset, to: start).map { fmt.string(from: $0) }
        }
    }
}
