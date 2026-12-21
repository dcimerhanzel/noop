import Foundation

/// One heart-rate sample parsed from Garmin Connect's daily heart-rate or sleep heart-rate payloads.
public struct GarminHRPoint: Sendable, Equatable {
    public var ts: Int   // unix seconds
    public var bpm: Int
    public init(ts: Int, bpm: Int) { self.ts = ts; self.bpm = bpm }
}

/// One activity / workout parsed from Garmin Connect's activitylist-service payload.
public struct GarminWorkout: Sendable, Equatable {
    public var start: Date
    public var end: Date
    public var activity: String
    public var source: String
    public var energyKcal: Double?
    public var distanceM: Double?
    public var avgHr: Int?
    public var maxHr: Int?
    public var steps: Int?

    public init(start: Date, end: Date, activity: String, source: String = "garmin-connect",
                energyKcal: Double? = nil, distanceM: Double? = nil,
                avgHr: Int? = nil, maxHr: Int? = nil, steps: Int? = nil) {
        self.start = start; self.end = end; self.activity = activity; self.source = source
        self.energyKcal = energyKcal; self.distanceM = distanceM
        self.avgHr = avgHr; self.maxHr = maxHr; self.steps = steps
    }
}

/// One per-day scalar written to `metricSeries` (Garmin reference scores, Body Battery, stress, etc.).
public struct GarminDailyExtra: Sendable, Equatable {
    public var day: String
    public var key: String
    public var value: Double
    public init(day: String, key: String, value: Double) { self.day = day; self.key = key; self.value = value }
}

/// One parsed Garmin sleep response: the session (with stage hypnogram when present), its day rollup,
/// optional in-sleep HR samples, and any reference extras (e.g. Garmin's own sleep score).
public struct GarminSleepResult: Sendable, Equatable {
    public var day: WearableDailyRow
    public var session: WearableSleepSession
    public var hr: [GarminHRPoint]
    public var extras: [GarminDailyExtra]

    public init(day: WearableDailyRow, session: WearableSleepSession,
                hr: [GarminHRPoint] = [], extras: [GarminDailyExtra] = []) {
        self.day = day; self.session = session; self.hr = hr; self.extras = extras
    }
}

/// Assembled output of a Garmin Connect sync pass, ready for `GarminSyncWriter.persist(_:into:)`.
public struct GarminSyncResult: Sendable, Equatable {
    public var days: [WearableDailyRow]
    public var sleeps: [WearableSleepSession]
    public var heartRate: [GarminHRPoint]
    public var workouts: [GarminWorkout]
    public var extras: [GarminDailyExtra]
    public var deviceModel: String?

    public init(days: [WearableDailyRow] = [], sleeps: [WearableSleepSession] = [],
                heartRate: [GarminHRPoint] = [], workouts: [GarminWorkout] = [],
                extras: [GarminDailyExtra] = [], deviceModel: String? = nil) {
        self.days = days; self.sleeps = sleeps; self.heartRate = heartRate
        self.workouts = workouts; self.extras = extras; self.deviceModel = deviceModel
    }
}
