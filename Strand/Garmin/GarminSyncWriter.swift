import Foundation
import WhoopStore
import WhoopProtocol
import StrandImport

/// Counts of rows written by one Garmin Connect sync pass.
struct GarminSyncSummary: Equatable, Sendable {
    var days: Int = 0
    var sleeps: Int = 0
    var hrSamples: Int = 0
    var workouts: Int = 0
    var metricPoints: Int = 0
}

/// Maps an assembled `GarminSyncResult` into `WhoopStore` under `deviceId = "garmin-api"` — the
/// live-sync sibling of `WearableImporter` (`"garmin-import"`).
///
/// HONEST DATA: Garmin's own scores (sleep score, Body Battery, stress) go only to `ref_*` / `garmin_*`
/// metricSeries keys; `DailyMetric.recovery` / `.strain` stay nil so NOOP computes its own Charge /
/// Effort / Rest locally from the raw RHR, HRV, sleep, HR, and workout inputs.
enum GarminSyncWriter {

    static let deviceId = "garmin-api"

    @discardableResult
    static func persist(_ result: GarminSyncResult, into store: WhoopStore,
                        deviceId: String = GarminSyncWriter.deviceId) async throws -> GarminSyncSummary {
        var summary = GarminSyncSummary()

        // 0. Register the cloud source as .cloudImport / .paired (never .active — preserves live BLE).
        let now = Int(Date().timeIntervalSince1970)
        let device = PairedDevice(
            id: deviceId,
            brand: "Garmin",
            model: result.deviceModel ?? "Garmin Connect",
            sourceKind: .cloudImport,
            capabilities: [],
            status: .paired,
            addedAt: now,
            lastSeenAt: now
        )
        try DeviceRegistryStore(dbQueue: store.registryWriter).add(device)

        // 1. Daily rollups → DailyMetric (recovery/strain ALWAYS nil).
        let metrics = result.days.map { d in
            DailyMetric(
                day: d.day,
                totalSleepMin: d.totalSleepMin,
                efficiency: d.efficiencyPct,
                deepMin: d.deepMin,
                remMin: d.remMin,
                lightMin: d.lightMin,
                disturbances: nil,
                restingHr: d.restingHr,
                avgHrv: d.avgHrvMs,
                recovery: nil,
                strain: nil,
                exerciseCount: nil,
                spo2Pct: d.spo2Pct,
                skinTempDevC: d.skinTempDevC,
                respRateBpm: d.respRateBpm,
                steps: d.steps,
                activeKcalEst: d.activeKcal
            )
        }
        if !metrics.isEmpty {
            summary.days = try await store.upsertDailyMetrics(metrics, deviceId: deviceId)
        }

        // 2. Sleep sessions → CachedSleepSession (with real stage hypnogram JSON when present).
        let sessions = result.sleeps.map { s in
            CachedSleepSession(
                startTs: Int(s.start.timeIntervalSince1970),
                endTs: Int(s.end.timeIntervalSince1970),
                efficiency: s.efficiencyPct,
                restingHr: s.lowestHr ?? s.avgHr,
                avgHrv: s.avgHrvMs,
                stagesJSON: stagesJSON(s.stages)
            )
        }
        if !sessions.isEmpty {
            summary.sleeps = try await store.upsertSleepSessions(sessions, deviceId: deviceId)
        }

        // 3. HR stream → hrSample via Streams insert.
        if !result.heartRate.isEmpty {
            let samples = result.heartRate.map { HRSample(ts: $0.ts, bpm: $0.bpm) }
            let counts = try await store.insert(Streams(hr: samples), deviceId: deviceId)
            summary.hrSamples = counts.hr
        }

        // 4. Activities → WorkoutRow.
        if !result.workouts.isEmpty {
            let rows = result.workouts.map { w in
                WorkoutRow(
                    startTs: Int(w.start.timeIntervalSince1970),
                    endTs: Int(w.end.timeIntervalSince1970),
                    sport: w.activity,
                    source: w.source,
                    durationS: w.end.timeIntervalSince(w.start),
                    energyKcal: w.energyKcal,
                    avgHr: w.avgHr,
                    maxHr: w.maxHr,
                    strain: nil,
                    distanceM: w.distanceM,
                    zonesJSON: nil,
                    notes: nil,
                    steps: w.steps
                )
            }
            summary.workouts = try await store.upsertWorkouts(rows, deviceId: deviceId)
        }

        // 5. Reference extras → metricSeries.
        if !result.extras.isEmpty {
            let points = result.extras.map { MetricPoint(day: $0.day, key: $0.key, value: $0.value) }
            summary.metricPoints = try await store.upsertMetricSeries(points, deviceId: deviceId)
        }

        return summary
    }

    private static func stagesJSON(_ stages: [WearableSleepStageInterval]) -> String? {
        guard !stages.isEmpty else { return nil }
        let segs: [[String: Any]] = stages.map {
            ["start": Int($0.start.timeIntervalSince1970),
             "end": Int($0.end.timeIntervalSince1970),
             "stage": $0.stage]
        }
        return (try? JSONSerialization.data(withJSONObject: segs))
            .flatMap { String(data: $0, encoding: .utf8) }
    }
}
