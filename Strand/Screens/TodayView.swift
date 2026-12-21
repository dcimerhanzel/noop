import SwiftUI
import StrandDesign
import StrandAnalytics
import WhoopStore
import WhoopProtocol
import Foundation

// MARK: - Control Center (the home dashboard), HomeDensity rewrite
//
// The owner's complaint was "cards then random space". This rebuild is a tight,
// GAPLESS dashboard grid: one column of uniform sections, every gap == NoopMetrics.gap,
// every section break == NoopMetrics.sectionGap, equal margins from ScreenScaffold.
//
// Composition (top → bottom):
//   (a) HERO, full-width HStack that fills the width EQUALLY: RecoveryRing (left card)
//               + InsightCard "Today's Synthesis" (right card). No lone card, no gap.
//   (b) METRICS, one adaptive LazyVGrid of fixed-104pt StatTiles (Recovery, Strain,
//               Sleep, HRV, RHR, SpO2, Respiratory, Steps, Weight, Calories) each with
//               a 14-day sparkline so the grid tiles perfectly with no empty cells.
//   (c) LAST WORKOUTS, the SAME adaptive grid of fixed-104pt workout StatTiles.
//   (d) DATA SOURCES, one full-width NoopCard footer of SourceBadges + counts.
//
// Sparse series (weight) fall back to ALL history so a tile never shows an empty
// state when data exists. Only locked StrandDesign components are used.

/// #762: carries the hero ring ROW's measured width up so `scoreHeroRow` can size the three rings off the
/// real available width WITHOUT wrapping them in a height-clamped GeometryReader. The old GeometryReader was
/// pinned to `.frame(height: 150)`; once a Charge/Rest ring also showed a provenance badge (the two-line
/// SourceBadge + ScoreStatePill block), the column's intrinsic height climbed past 150 and the fixed frame
/// CLIPPED it, so the badge under the Rest ring overlapped the content below (the reported overlap glitch).
/// Measuring width via a zero-impact background reader instead lets the row self-size in height, so it grows
/// to fit the rings + labels + badges and never clips. Reduce keeps the max, ignoring any 0 default.
private struct HeroRingRowWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// #829 follow-up: the Today HR chart's frame in the day-swipe gesture's coordinate space, published by a
/// zero-impact background reader on the chart. The page-level day-swipe uses it as a MASK: a drag that
/// STARTS inside this frame belongs to the chart's own pinch/pan/double-tap gestures, so a chart pan can
/// never also flip the day underneath it. Both the gesture's locations and this frame are measured in the
/// SAME named space, so plain rect containment is layout-direction safe (no leading/trailing or
/// alignment-guide math to break under RTL). The frame is content-relative (the named space scrolls with
/// the content), so scrolling never churns the preference; it only re-publishes on a real layout change.
/// When the chart leaves the tree (the sparse-day empty card) no view emits, the value falls back to
/// `.null`, and `.null.contains(_:)` is always false, so the mask disarms itself.
private struct HRChartFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}

// MARK: - Active-workout-in-progress indicator (Today)
//
// A "workout in progress" card the Today dashboard shows whenever a manual workout is active. Tapping it
// routes to the Live surface and opens the in-exercise screen (via NavRouter.openActiveWorkout()). Detection
// reads the single source of truth, `AppModel.activeWorkout`, which already survives an app kill (it's
// rehydrated from the durable snapshot on launch), so the card auto-appears and auto-clears with no new
// lifecycle wiring.

/// The Today indicator's value-typed view model: just the sport label + the workout's start, derived from
/// `AppModel.ActiveWorkout`. Equatable so the leaf below only re-renders when one of these actually changes,
/// and the elapsed clock is formatted from a pure function the tests pin.
struct ActiveWorkoutIndicatorModel: Equatable {
    let sport: String
    let startedAt: Date
    /// The pause state has to be CARRIED, not just consulted: this value type is what the card renders
    /// from, so without these two fields the indicator cannot subtract the paused time or say it is
    /// paused, however correct `AppModel` is. That is precisely how it kept counting through #1533.
    var pausedAt: Date? = nil
    var pausedDuration: TimeInterval = 0

    var isPaused: Bool { pausedAt != nil }

    static func make(from workout: AppModel.ActiveWorkout?) -> ActiveWorkoutIndicatorModel? {
        guard let workout else { return nil }
        return ActiveWorkoutIndicatorModel(sport: workout.sport, startedAt: workout.start,
                                           pausedAt: workout.pausedAt,
                                           pausedDuration: workout.pausedDuration)
    }

    /// Elapsed ACTIVE time, formatted M:SS up to an hour and H:MM:SS once an hour has passed (so a
    /// 90-minute session reads "1:30:00", not "90:00"). Clamped at zero so a clock-skew negative reads 0:00.
    /// Pure + injectable `now` for deterministic tests. (StrandFont.bodyNumber already applies tabular figures,
    /// so the call site does NOT add `.monospacedDigit()`.)
    ///
    /// `pausedAt`/`pausedDuration` default to "never paused" so the existing call sites and tests that
    /// predate pause keep their exact meaning; the math itself lives in `ActiveWorkoutClock`.
    static func elapsed(since start: Date, pausedAt: Date? = nil, pausedDuration: TimeInterval = 0,
                        now: Date = Date()) -> String {
        ActiveWorkoutClock.clock(Int(ActiveWorkoutClock.activeElapsed(
            start: start, pausedAt: pausedAt, pausedDuration: pausedDuration, now: now)))
    }
}

private struct ActiveWorkoutIndicatorCard: View {
    let model: ActiveWorkoutIndicatorModel
    let onReturn: () -> Void

    var body: some View {
        NoopCard(tint: StrandPalette.metricRose) {
            VStack(alignment: .leading, spacing: NoopMetrics.cardInnerSpacing) {
                HStack(alignment: .firstTextBaseline, spacing: NoopMetrics.space2) {
                    // Decorative "live" dot, hidden from VoiceOver (the card itself reads the full state).
                    Circle()
                        .fill(StrandPalette.metricRose)
                        .frame(width: NoopMetrics.space2, height: NoopMetrics.space2)
                        .accessibilityHidden(true)
                    Text("WORKOUT IN PROGRESS")
                        .font(StrandFont.overline)
                        .tracking(StrandFont.overlineTracking)
                        .foregroundStyle(StrandPalette.metricRose)
                    // A frozen clock alone is ambiguous with a STALLED one, so say which it is. Reuses the
                    // "Paused" string #1533 already localized rather than minting new copy for a tag.
                    if model.isPaused {
                        Text("Paused")
                            .font(StrandFont.overline)
                            .tracking(StrandFont.overlineTracking)
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                    Spacer(minLength: NoopMetrics.space2)
                    // A per-second live clock. The TimelineView re-evaluates ONLY this Text every second, so
                    // the tick never re-renders the rest of the card (let alone TodayView.body). bodyNumber
                    // already carries `.monospacedDigit()`, so no extra modifier here.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(ActiveWorkoutIndicatorModel.elapsed(
                            since: model.startedAt, pausedAt: model.pausedAt,
                            pausedDuration: model.pausedDuration, now: context.date))
                            .font(StrandFont.bodyNumber)
                            .foregroundStyle(StrandPalette.textPrimary)
                    }
                }

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: NoopMetrics.cardInnerSpacing) {
                        sportLabel
                        Spacer(minLength: NoopMetrics.space2)
                        NoopButton("Return to workout", systemImage: "arrow.forward.circle.fill",
                                   kind: .primary, action: onReturn)
                    }

                    VStack(alignment: .leading, spacing: NoopMetrics.cardInnerSpacing) {
                        sportLabel
                        NoopButton("Return to workout", systemImage: "arrow.forward.circle.fill",
                                   kind: .primary, fullWidth: true, action: onReturn)
                    }
                }
            }
        }
        // Combine the card into one VoiceOver element so the dot + label + clock + button read as a single
        // "Workout in progress" actionable item rather than five separate stops.
        .accessibilityElement(children: .combine)
    }

    private var sportLabel: some View {
        Text(model.sport)
            .font(StrandFont.headline)
            .foregroundStyle(StrandPalette.textPrimary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

/// Leaf-isolated so an in-progress workout's ~per-sample `AppModel` churn (the elapsed clock tick + the
/// rewritten `activeWorkout`) re-renders ONLY this card, never the whole Today dashboard, the same
/// leaf-isolation pattern the file documents for the live status/sync rows. Renders nothing when no workout
/// is active, so the card auto-appears/clears purely off `AppModel.activeWorkout`.
///
/// Non-private so the liquid Home (`LiquidTodayView`) renders the SAME leaf — the liquid rewrite dropped this
/// indicator (#105), and sharing one implementation keeps the two Today screens (and Android's
/// `WorkoutInProgressCard`) from drifting. It carries its own `app`/`router` environment objects, so a caller
/// only needs to place `ActiveWorkoutIndicatorSection()` in its body.
struct ActiveWorkoutIndicatorSection: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var router: NavRouter

    var body: some View {
        if let model = ActiveWorkoutIndicatorModel.make(from: app.activeWorkout) {
            ActiveWorkoutIndicatorCard(model: model) {
                StrandHaptic.selection.play()
                router.openActiveWorkout()
            }
            .transition(.opacity)
        }
    }
}

struct TodayView: View {
    @AppStorage(DayCycleMode.storageKey) private var dayCycleModeRaw = DayCycleMode.sleepOnset.rawValue
    private var dayCycleMode: DayCycleMode { DayCycleMode.persisted(dayCycleModeRaw) }
    /// Product mark, never natural-language copy. Keeping it out of localization also makes source
    /// classification and tint selection stable when the app language changes.
    private static let whoopBrandName = "WHOOP"
    @EnvironmentObject var repo: Repository
    // PERF (scroll stutter): TodayView deliberately does NOT observe `LiveState` directly. A connected
    // strap publishes `LiveState` ~1 Hz (heart rate + each R-R packet), and an `@EnvironmentObject live`
    // here would invalidate the ENTIRE Today `body` on every tick, re-evaluating the scene backdrop, the
    // three rings, every sparkline tile, the HR chart and the cards while the user is mid-scroll, which is
    // the reported jank. Instead the handful of regions that actually show live values (the top-bar
    // recording light, the "syncing history" note, the strap battery + sync rows) are extracted into small
    // leaf subviews that each own their OWN `@EnvironmentObject live`, so a 1 Hz tick only re-renders those
    // dots/rows, never the rest of the dashboard. The memoized derivations below already absorbed the
    // EXPENSIVE recomputes; this removes the cheap-but-constant view-tree re-evaluation flood on top.
    //
    // #755 FIX-3 (DEFERRED, note only, not done): a `repo.refreshSeq` bump still re-evaluates the WHOLE
    // Today `body` (TodayView observes `repo` via @EnvironmentObject, and every section reads it). #755's
    // fixes 1+2 cut the bump FREQUENCY hard (a multi-chunk backfill now coalesces to a handful of refreshes,
    // and the Repository diff-guard already drops no-op bumps), so the per-bump full-body re-eval is no
    // longer a STORM, that was the scroll-stutter root cause and it is addressed. A true fix-3 (stop a
    // single bump re-evaluating the full body) would mean extracting each section, heroSection,
    // heartRateTrendSection, the Key-Metrics grid, yourCardsSection, workoutsSection, sourcesSection, into
    // its own leaf view that reads ONLY the @State snapshot loadAll commits (sparks / restScore / hrPoints /
    // workouts / provenanceByMetric / the your-cards values) plus the specific `repo`-derived values it
    // needs (displayDay, selectedDayKey, repo.today) passed in as plain values, so the parent no longer
    // re-renders them on every `repo` change, exactly the leaf-isolation pattern used for LiveState above,
    // but for `repo`. That touches 10+ sections and dozens of `repo.*` references; doing it minimally is not
    // possible without risking the reactivity regressions #755 warns about (a 7.0.3-class subtle break that
    // passes clean tests), so it is left as a follow-up rather than rushed in alongside the load-path fix.
    @EnvironmentObject var profile: ProfileStore
    @EnvironmentObject var router: NavRouter
    /// The "update ringer", the bell in the top bar opens this inbox; dismissed Today cards post into it.
    @EnvironmentObject var updateStore: UpdateStore

    // Imperial/Metric display preference (D#103). Only the Weight tile carries a convertible unit here.
    @AppStorage(UnitPrefs.systemKey) private var unitSystemRaw = UnitSystem.metric.rawValue
    private var unitSystem: UnitSystem { UnitSystem(rawValue: unitSystemRaw) ?? .metric }
    /// °C / °F for the Skin Temp card, resolved the way every other screen resolves it (`FullDayChartView`,
    /// `MetricExplorerView`, Liquid Today): the explicit override when set, else derived from the unit
    /// system. This screen used to print a bare `%+.1f°` and was the last one ignoring the preference.
    @AppStorage(UnitPrefs.temperatureKey) private var temperatureRaw = ""
    @AppStorage(UnitPrefs.skinTempDisplayKey) private var skinTempDisplayRaw = ""   // #1846
    private var temperatureUnit: TemperatureUnit {
        UnitPrefs.resolveTemperature(system: unitSystem, override: temperatureRaw)
    }
    // Day-cycle scene backdrop (#698). Default ON. When the user turns it off in Settings → Appearance,
    // Today drops the SceneScreenBackground and falls back to the plain dark surfaceBase canvas. The
    // cards already sit on an opaque canvas, so readability is unchanged either way.
    @AppStorage(SceneBackgroundPrefs.enabledKey) private var showDayCycleBackground = true
    // Effort display scale (#268), drives the Effort tile's value + caption. Display-only.
    @AppStorage(UnitPrefs.effortScaleKey) private var effortScaleRaw = EffortScale.hundred.rawValue
    private var effortScale: EffortScale { UnitPrefs.resolveEffortScale(effortScaleRaw) }
    // #233: the HRV window setting, read here only to explain (never recompute) an empty Charge ring
    // caused by the Deep window finding no deep-stage sleep. Same key/default SettingsView reads.
    @AppStorage(UnitPrefs.hrvWindowKey) private var hrvWindowRaw = HrvWindow.whole.rawValue
    private var hrvWindow: HrvWindow { HrvWindow(rawValue: hrvWindowRaw) ?? .whole }

    // Editable Key-Metrics layout (#251), an ordered list of the enabled tiles, persisted display-only.
    // Empty/unset shows the full default order. Every edit affordance routes into one customization sheet.
    @AppStorage(KeyMetricPrefs.layoutKey) private var keyMetricsRaw = ""
    // #1512: the strap family behind the steps-calibration prompt. Read through @AppStorage rather
    // than `WhoopModel.persisted` because `stepsPipelineActive` is evaluated inside `keyMetricTile`, once
    // per metric per body pass, and this body recomposes with live heart rate — that made it a
    // UserDefaults lookup on a ~1 Hz path. Android memoises the analogous preference reads on this same
    // body for the same reason. Also makes the value observed, so a strap-model change re-renders the
    // tile rather than waiting on an unrelated recomposition.
    @AppStorage("selectedWhoopModel") private var selectedWhoopModelRaw = ""
    @AppStorage("today.keyMetricsDetailed") private var keyMetricsDetailed = false
    @AppStorage("today.keyMetricsWindowDays") private var keyMetricsWindowDays = 14
    private var enabledKeyMetrics: [KeyMetric] { KeyMetricPrefs.decodeEnabled(keyMetricsRaw) }

    // "Your cards" customisable dashboard (WHOOP "My Dashboard"), a persisted, reorderable selection of
    // metric cards. Empty/unset shows the sensible default set (Stress / Fitness age / Vitality + HRV +
    // Resting HR). The "CUSTOMISE" link on the section header opens a local sheet (no new nav destination).
    // Persistence is display-only, these cards read the SAME values the rest of Today already loads.
    @AppStorage(DashboardCardPrefs.selectionKey) private var dashboardCardsRaw = ""
    /// #today-hosted-cards: the ordered Trends/Sleep cards hosted in Today (empty/opt-in). Shared key
    /// with Android; rendered by the `.addedCards` section.
    @AppStorage(HostedCardPrefs.selectionKey) private var hostedCardsRaw = ""
    @AppStorage(TodayLayoutPrefs.orderKey) private var sectionOrderRaw = ""
    @AppStorage(TodayLayoutPrefs.hiddenKey) private var hiddenSectionsRaw = ""
    @AppStorage(LiveSessionPrefs.betaKey) private var liveSessionsBeta = true
    private var sectionOrder: [TodaySection] {
        TodayLayoutPrefs.visibleOrder(orderRaw: sectionOrderRaw, hiddenRaw: hiddenSectionsRaw)
    }
    @State private var customizationDestination: TodayCustomizationDestination?
    // Hydration tracker (opt-in, default OFF). When off the hydration dashboard card is hidden even if a
    // user had it in their saved selection, the feature owns its own gate.
    /// The Coach master switch (`noop.coachEnabled`, shared by name with Android). Default ON. Gates the
    /// Today launcher card here; the tab and the daily brief read the same key.
    @AppStorage("noop.coachEnabled") private var coachEnabled = true
    @AppStorage(HydrationStore.enabledKey) private var hydrationEnabled = false
    /// Today's hydration total + goal (ml), loaded in loadAll when the feature is on. nil hides the value.
    @State private var hydrationTotalML: Double?
    @State private var hydrationGoalML: Int?
    private var enabledDashboardCards: [DashboardCard] {
        // Opt-in gate (mirrors the Android TodayScreen filter `it != HYDRATION || hydrationEnabled`):
        // the hydration card only renders when the feature is on AND the user has added it via CUSTOMISE.
        // It's not in the default selection, so a fresh install never shows it until both are true.
        DashboardCardPrefs.decodeEnabled(dashboardCardsRaw)
            .filter { hydrationEnabled || $0 != .hydration }
            // Coach off means the AI is off, so the launcher card goes with the tab: leaving it on
            // Today would offer a feature the wearer has just switched off. Same gate shape as
            // hydration above, so a card they had added keeps its place and returns on re-enable.
            .filter { coachEnabled || $0 != .coach }
    }

    // #755: a mirror of `LiveState.backfilling` (strap mid history-offload). TodayView must NOT observe
    // LiveState directly (the 1 Hz flood, see the top-of-type note), so a tiny leaf `BackfillFlagBridge`
    // owns the observation and pushes only the boolean EDGE into this @State. loadAll reads it to DEFER the
    // heavy history-wide reads while the offload's bulk writes are in flight, and the off→false edge re-runs
    // the deferred set immediately (belt-and-braces alongside the coalesced refreshSeq bump). A bare boolean
    // that flips ~twice per offload, so it costs nothing like the per-tick chunk count would.
    @State private var liveBackfillingFlag = false
    // #1164: mirror of `LiveState.historyPendingSync` (strap has banked records newer than our frontier).
    // Bridged through the same `BackfillFlagBridge` as `liveBackfillingFlag` (no second LiveState observer).
    // Drives the Today Rest "Pending sync" state so a provisional score isn't shown as final.
    @State private var liveHistoryPendingSyncFlag = false
    // #755: have the history-wide reads ever populated this session? Used so the FIRST load always runs them
    // (even mid-offload, so a cold launch during a sync is never a blank dashboard), while later re-loads can
    // safely defer them during an active backfill.
    @State private var loadedHistoryWideOnce = false

    // 14-day sparkline series, keyed by metric key. Loaded once in .task.
    @State private var sparks: [String: [Double]] = [:]
    @State private var workouts: [WorkoutRow] = []
    /// #1694: a tapped Latest-Workouts tile. Wrapped so `.sheet(item:)` drives presentation, mirroring
    /// WorkoutsView's own detail target — the feed was read-only, so the only route to a session's
    /// detail was More > Workouts.
    private struct WorkoutDetailTarget: Identifiable {
        let row: WorkoutRow
        let id = UUID()
    }
    @State private var workoutDetail: WorkoutDetailTarget?
    @State private var appleDays: [AppleDaily] = []
    // Design Reset / #582, the pinned "Your cards" values (Stress / Fitness age / Vitality), surfaced
    // on Today so the buried Explore features sit on the home screen. Loaded in loadAll; nil hides the row.
    @State private var stressToday: Double?
    @State private var fitnessAgeToday: Double?
    @State private var vo2maxToday: Double?   // #1391
    @State private var vitalityToday: Double?
    /// #1505: whether this strap's R-R is read under the WHOOP 5 single-transport unit policy, plus the
    /// two local days that bound the era it could not score: the first day it banked ANY beat, and the
    /// first day it banked a scorable one (nil when it has banked none). Device-level and cheap, so they
    /// are re-read on every load rather than snapshotted, exactly like hydration: the scorable day moves
    /// the moment a sync lands labelled beats, and a stale copy would keep telling a wearer their last
    /// night could not be scored after it had been.
    @State private var whoop5StrictRR = false
    @State private var firstRecordedRRDay: String?
    @State private var firstScorableRRDay: String?

    /// Distinct days + sleep sessions imported from a Mi Band (Mi Fitness), for the Data Sources row.
    @State private var xiaomiDays = 0
    @State private var xiaomiSleeps = 0

    // The Rest SCORE (0–100) for the logical day, IntelligenceEngine's Rest composite, written to the
    // `sleep_performance` metric series (imported export wins, computed strap fills). The Key-Metrics
    // "Rest" tile shows THIS, formatted like Charge/Effort, with hours-in-bed kept as the caption, the
    // tile previously showed hours where the score belonged (#248). nil until loaded / no night yet.
    @State private var restScore: Double?

    // The raw per-day merge winners remain available for watch-specific confidence behavior.
    @State private var provenanceByMetric: [String: String] = [:]
    /// The sensor/import provider behind each score cell. Computed rows without durable provenance are
    /// omitted rather than guessed; direct imported rows always resolve.
    @State private var providerByMetric: [String: ScoreInputProvider] = [:]

    // On-device steps ESTIMATE per day (key "steps_est", computed "-noop" source). The Steps tile
    // prefers a REAL step count (strap @57 counter / Apple Health); only when a day has neither does it
    // fall back to this estimate, shown with an "est." caption so it's never read as a measured count.
    // Loaded once via exploreSeries (same merged read fitness_age/vitality use), keyed by day. (#150)
    @State private var stepsEstByDay: [String: Int] = [:]

    // The SELECTED day's representative activity class (#316 / @63): the most-recent non-nil step-sample
    // activityClass (0=still, 1=walk, 2=run) over the day's window. nil when the day has no classed step
    // sample (a 4.0 strap, a pre-v19 row, or every record's @63 byte was invalid), then the steps tile
    // shows NO activity icon. A lightweight on-device readout that rides alongside the @57 step counter.
    @State private var stepActivityClassToday: Int?

    // Today's heart rate as 5-minute bucket means (midnight → now), for the 24h trend chart.
    @State private var hrPoints: [TrendPoint] = []
    /// The day's true lowest and highest SAMPLES, not the extremes of the plotted five-minute means.
    /// `hrPoints` carries only each bucket's mean, so a Min/Max read off it describes the calmest and
    /// busiest five minutes rather than the day, which is why a workout's max could exceed it (#2032).
    @State private var hrDayMin: Double?
    @State private var hrDayMax: Double?

    // The night's sleep session overlapping the HR window, shaded as a band on the HR chart and
    // used to anchor the recovery marker at wake time (WHOOP-style Overview HR annotations).
    @State private var sleepToday: CachedSleepSession?

    // #today-hosted-cards: the shared SleepModel backing every SleepModel-derived hosted sleep card (Stages
    // vs typical today; more to follow). Built in loadAll() from the SAME inputs the Sleep tab uses, and only
    // when a sleep-origin card is hosted. Twin of the LiquidTodayView `hostedSleepModel`.
    @State private var hostedSleepModel: SleepModel? = nil

    // #2040: today's scored stress for the hosted curve card. Loaded only when that card is hosted, the
    // same "hosting none pays nothing" rule the sleep model follows. `StressDayCurve` self-gates on a
    // cheap heart-rate fingerprint, so a refresh that changed nothing costs one indexed COUNT and no
    // rows, and the iOS widget shares the same computation rather than scoring the day twice.
    @State private var hostedStressHours: [DaytimeStress.HourPoint] = []
    @State private var hostedStressActivityMaskedHours = 0

    // TODAY's in-progress Effort (NOOP 0–100 axis), recomputed over the day's HR (local-midnight→now)
    // each load so the gauge tracks today as it accumulates rather than waiting on the heavy daily pass
    // to persist, which early in the day would otherwise surface yesterday's completed Effort or a stale
    // 0.0 (#402). nil below StrainScorer.minReadings (we then fall back to the stored daily row) and on
    // any navigated past day (those use the stored value).
    @State private var liveTodayStrain: Double?

    // The HR chart's x-axis window. Today → midnight…now; a navigated PAST day → the full calendar
    // day (midnight…next midnight) so a morning with no banked data reads as empty space rather than
    // the axis silently starting at the first sample (#overview-hr gap clarity).
    @State private var hrAxis: ClosedRange<Date>?

    // #829 - the Today HR chart's pinch/drag ZOOM window. nil falls back to the full `hrAxis` day (the
    // chart uses its xRange). Unlike the Deep Timeline, this never re-reads the DB: the day's 5-minute
    // buckets are already loaded, so pinch/pan only narrows the visible x-domain over the points in hand,
    // which keeps it cheap (no per-frame query) and never touches the read layer. A double-tap on the
    // chart (or the Reset link below it) drops it back to nil. Cleared on day change / fresh load so a new
    // day always opens at full scale, never inheriting the prior day's zoom. `zoomBounds: hrAxis` clamps
    // it to the loaded day, and a non-nil bound also tells OverviewHRChart to keep full point resolution.
    @State private var hrZoomDomain: ClosedRange<Date>?
    /// Reduce Motion gates the Today HR reset animation (the pinch/pan frames are never animated).
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // #829 follow-up: the HR chart's frame in the day-swipe coordinate space (see HRChartFrameKey). The
    // day-swipe gesture skips any drag that STARTS inside it, giving the chart's pinch/pan/double-tap
    // exclusive ownership of touches over the chart. `.null` (no chart on screen) contains nothing, so
    // the swipe behaves exactly as before wherever the chart isn't.
    @State private var hrChartFrame: CGRect = .null

    // Day navigation, 0 = today (the logical day), 1 = yesterday, … The DayNavBar chevrons and date
    // jump drive this, and every day-scoped read-out (hero synthesis, the Key-Metrics tiles, the HR
    // trend and Rest score) resolves to the selected day instead of always showing today. Mirrors the
    // Android TodayScreen.selectedDayOffset. Loads re-run when this changes (see .task(id:)).
    @State private var selectedDayOffset = 0
    // #762: the hero ring row's measured width, set by a zero-impact background preference reader so the
    // three rings size off the real available width without a height-clamped GeometryReader clipping the
    // badge under the Rest/Charge ring. 0 until first layout (the row falls back to a sensible default
    // width then). Only changes on a genuine width change (rotation / size class), never on the ~1 Hz
    // live-HR re-render, so this @State doesn't add to the body-eval flood the type note warns about.
    @State private var heroRingRowWidth: CGFloat = 0
    // iOS top-bar state: the date-jump popover and the profile/settings sheet.
    @State private var showDayPicker = false
    @State private var showSettings = false
    @State private var showLiveSession = false
    /// The Updates inbox sheet (opened by the header bell). Shared across both platforms.
    /// #1862: the optional Coach launcher sheet, opened from the default-OFF Coach dashboard card.
    /// Presentation state only — nothing is requested from a provider by opening it.
    @State private var showCoachLauncher = false
    @State private var showUpdatesInbox = false

    /// The NEWEST day-key (max yyyy-MM-dd in `repo.days`) announced to the inbox. Persisted (not @State)
    /// so a relaunch over the same history never re-announces (#521). We trigger on a strictly-newer KEY,
    /// not a count: a recompute that deletes-then-reinserts the window dips/recovers the count but keeps
    /// the same max key, so churn can't masquerade as new history. Empty = no baseline yet (first load
    /// just records the key silently, we only announce genuine forward growth).
    @AppStorage("today.lastAnnouncedDayKey") private var lastAnnouncedDayKey = ""

    // Per-card "dismissed into the inbox" flags for the two Today info-cards. A small × on each card
    // sets these (and posts a `.dismissedCard` update); "Restore to Today" in the inbox flips them back
    // (via the shared `TodayCardDismissal.flagKey`). @AppStorage matches the file's existing prefs style.
    @AppStorage(TodayCardDismissal.flagKey("scoresBuilding")) private var scoresBuildingDismissed = false
    @AppStorage(TodayCardDismissal.flagKey("newHere")) private var newHereDismissed = false
    // #827: the Charge calibration countdown repeats for several consecutive nights, so it's dismissible
    // into the inbox (restorable) like the cards above, rather than nagging a returning user every day. Same
    // card id as Android ("calibratingBaseline") so a dismissed flag round-trips an export/import.
    @AppStorage(TodayCardDismissal.flagKey("calibratingBaseline")) private var calibratingDismissed = false

    // Memoized repo-derived values that are expensive (a full-history sort + per-call
    // `repo.days.map`) yet INDEPENDENT of the ~1 Hz live-HR ticks that re-evaluate `body`
    // while a strap streams. `LiveState` publishes R-R every second, so `body` (and every
    // section it renders) re-runs ~1 Hz; recomputing Readiness and the recovery calibration
    // over the whole history on each of those passes is pure waste. Cache them keyed on a
    // cheap repo fingerprint and rebuild only when that changes, the same memoization
    // SleepView and StressView already use to absorb the live-HR re-render flood.
    @State private var derived: TodayDerived?
    @State private var derivedKey: TodayInputKey?

    // "How your scores work" guide, presented at a specific score's section when the ⓘ on that
    // score (or the first-run card) is tapped. nil = not shown. ScoreSection is Identifiable, so
    // .sheet(item:) drives both presentation and the deep-link target in one binding.
    @State private var guideSection: ScoreSection?
    /// `nil` means the user tapped the generic first-run card / a non-section entry: open at the top.
    @State private var showGuideTop = false

    // One-time, dismissible first-run card pointing at the guide. Set true by either the primary tap
    // or the ✕, so it never shows again. @AppStorage matches the file's existing prefs style (#103).
    @AppStorage(Self.guideCardSeenKey) private var scoringGuideCardSeen = false
    static let guideCardSeenKey = "scoringGuideCardSeen"

    /// #860 item 1: the launch day-landing policy, as ONE pure decision so the rule can't drift between the
    /// view and its test and stays byte-identical to the Kotlin twin. A FRESH-PROCESS launch ALWAYS lands on
    /// today (offset 0), even when today has no data yet and the only banked data is N days back (that exact
    /// case is what stranded a calibrating user on an old day after an app update, the reporter's case). A
    /// non-fresh (in-session) call returns `savedOffset` UNCHANGED, so tabbing away to an old day and coming
    /// back within the same process preserves the user-navigated day (#739/#614). `hasTodayData` and
    /// `latestDataDayBack` are accepted so the signature documents the inputs the retired auto-land consumed,
    /// but on a fresh launch they intentionally have NO effect: the old "land on the most recent data day"
    /// behaviour (#605/#739) is retired. Mirror EXACTLY in Kotlin.
    static func launchDayOffset(isFreshLaunch: Bool,
                                savedOffset: Int,
                                hasTodayData: Bool,
                                latestDataDayBack: Int) -> Int {
        // Fresh process: snap to today unconditionally. The data-shape inputs are deliberately ignored so a
        // calibrating user whose newest data is days back still opens on today, not on that old day.
        guard isFreshLaunch else { return savedOffset }
        return 0
    }

    /// Dashboard-card placeholder for a baseline-relative metric (Stress) still seeding its window, an
    /// honest "building your baseline" state rather than a bare dash (#706/#684). Rendered dimmed.
    /// Localized: it shows in the card value slot, and the dimming check compares against this same
    /// constant, so localizing both sides keeps the placeholder/real-value distinction intact.
    static let calibratingPlaceholder = String(localized: "Calibrating")

    // H6, the steps-calibration sheet, opened from the Steps tile when it's showing an ESTIMATE (a WHOOP
    // 4.0 user, whose strap doesn't transmit steps). Presents the SAME StepsCalibrationSheet Settings uses,
    // so a 4.0 user can reach calibration from where they actually notice the "est." caption.
    @State private var showStepsCalibration = false

    // A1 (#514/#706): the Charge breakdown sheet, opened by tapping the Today hero Charge ring. Its body
    // builds LAZILY on tap (#819 lag) and reads the drivers/confidence DERIVED from the same `displayDay`
    // the ring shows (never a second store read) plus the folded Readiness, so the sheet can never disagree
    // with the ring. A calibrating night (empty drivers) taps through to the EXISTING calibration countdown.
    @State private var showChargeBreakdown = false

    // S4: the Synthesis card collapses to a single one-liner that expands on tap. Default collapsed so the
    // home screen stays tight; the live content (#506) is unchanged, only the chrome folds. @State (not
    // persisted) so a relaunch starts collapsed again.
    @State private var synthesisExpanded = false

    // S5: the Key Metrics grid caps at the first `metricsCollapsedCap` tiles behind a "Show all metrics"
    // expander, collapsing OVERFLOW only (never dropping or reordering a user-selected tile, #251). @State
    // (not persisted) so the home screen reopens compact.
    @State private var metricsExpanded = false
    /// The number of Key-Metric tiles shown before the "Show all metrics" expander (S5). Two columns, so
    /// six fills three clean rows; the rest fold behind the expander. Static so the cap is unit-testable.
    static let metricsCollapsedCap = 6

    // S5: the Data Sources footer collapses to a single "Synced from: …" summary line that expands inline
    // to the full per-source rows + strap battery/sync on tap. Default collapsed so the home screen ends
    // tight; nothing is removed, only folded behind a tap. @State (not persisted) so it reopens collapsed.
    @State private var sourcesExpanded = false

    // THE single grid definition, every tile group reuses it so margins line up. minimum 150 (not
    // 168) so two tiles reliably fit a phone's ~345pt content width; at 168 the grid sat on the
    // single-vs-two-column boundary and could collapse to one full-width column on a narrow phone.
    private let grid = [GridItem(.adaptive(minimum: 150), spacing: NoopMetrics.gap)]

    /// #817 - the furthest-back offset the day-nav (swipe + chevrons + date jump) may reach: today's
    /// logical day back to the earliest banked day across all sources. 0 when there's no data yet, so
    /// today stays the only navigable day. Drives the swipe clamp so a swipe can't strand the user on a
    /// day with no data behind it.
    private var earliestDayOffset: Int {
        Self.maxDayOffset(earliestDayKey: repo.freshness.earliestDay,
                          todayKey: Repository.logicalDayKey(Date()))
    }

    /// The logical day the selector resolves to: offset 0 is today's logical day (rolls at 04:00 like
    /// `repo.today`), past offsets count back from it. Presentation-only, used to pick which stored row
    /// is on screen and to anchor the HR-trend window. Mirrors Android TodayScreen.selectedDay.
    private var selectedLogicalDay: Date {
        let base = Repository.logicalDay(Date())
        return Calendar.current.date(byAdding: .day, value: -selectedDayOffset, to: base) ?? base
    }
    /// The day key the day-scoped read-outs (Rest score, HR window, sleep band) key on. At offset 0 it
    /// follows `repo.today?.day` so it tracks the row the resolver actually surfaces, including the
    /// non-UTC pre-04:00 case (#304) where Today is the LOCAL-calendar-day row, not the logical-day one.
    /// Falls back to the logical key when no row is banked yet. Past offsets use the logical key directly.
    private var selectedDayKey: String {
        if selectedDayOffset == 0, let todayKey = repo.today?.day { return todayKey }
        return Repository.localDayKey(selectedLogicalDay)
    }

    /// The DailyMetric shown for the selected day. Offset 0 prefers the live `repo.today` (so the small
    /// hours after midnight still show the logical day's banked row), past offsets look the stored row up
    /// by key. nil when no row exists for that day, every read-out then renders its honest empty state.
    private var displayDay: DailyMetric? {
        if selectedDayOffset == 0 {
            return repo.today ?? repo.days.last(where: { $0.day == selectedDayKey })
        }
        return repo.days.last(where: { $0.day == selectedDayKey })
    }

    /// Recovery cold-start: recovery is nil until the HRV baseline crosses the seed gate
    /// (Baselines.minNightsSeed valid nights). While calibrating, this is the count of nights
    /// banked so far, it drives an honest "Calibrating, N of 4 nights" on the recovery ring,
    /// the synthesis card and the Key Metrics tile instead of a bare empty state. It self-clears
    /// the moment recovery populates, and never claims "calibrating" at/above the seed gate.
    /// Mirrors Android TodayScreen.recoveryCalibrationNights (7b5f212). Only meaningful for today,     /// a past day with no recovery is missing data, not mid-calibration, so navigated days return nil.
    private var recoveryCalibration: Int? {
        guard selectedDayOffset == 0 else { return nil }
        if derivedKey == todayInputKey, let d = derived { return d.calibration }
        return computeCalibration()
    }

    /// The most recent fully-SCORED recovery day to carry over on TODAY while tonight's recovery hasn't
    /// been computed yet (#543). Right after the logical-day rollover the new day has no recovery (the new
    /// night isn't scored until you wear it tonight), so a baseline-established user, past calibration,
    /// so `recoveryCalibration` is nil, saw the whole recovery side blank ("No Data" Charge AND blank
    /// HRV / resting-HR / respiratory / SpO₂ tiles + Synthesis) while live HR kept ticking, which reads
    /// as broken. This is the ONE prior row every recovery-derived read-out carries over from, the way
    /// WHOOP keeps showing last recovery until the new one lands. It NEVER fabricates a number for the new
    /// day, each carried tile shows the REAL prior value, labelled as prior, and any metric the prior row
    /// genuinely lacks still falls through to ", ". Non-nil only when: it's today, today itself has no
    /// recovery, and we're not mid-calibration (calibration owns its own copy). Past offsets / scored
    /// today / mid-calibration all return nil so live behaviour is unchanged.
    private var lastScoredRecoveryDay: DailyMetric? {
        Self.lastScoredRecoveryDay(
            days: repo.days,
            selectedDayKey: selectedDayKey,
            isToday: selectedDayOffset == 0,
            todayScored: displayDay?.recovery != nil,
            isCalibrating: recoveryCalibration != nil)
    }

    /// The recovery-INDEPENDENT prior-day vitals carry for the recovery-VITALS card only (HRV / RHR /
    /// respiratory). Unlike `lastScoredRecoveryDay` (gated on the prior night's recovery), this carries the
    /// last night that recorded any vital, so a night with real HRV/RHR but a null recovery still feeds the
    /// vitals — it is read PER-FIELD, today-first, so today's own value always wins. Only on today (a
    /// navigated past day shows its own row verbatim); today's own key bounds it so it can't echo today.
    private var lastVitalsDay: DailyMetric? {
        guard selectedDayOffset == 0 else { return nil }
        return Repository.lastVitalsDay(days: repo.days, todayKey: displayDay?.day ?? selectedDayKey)
    }

    /// PER-FIELD SpO₂ carry — the twin of `lastVitalsDay` for the field its predicate does NOT check. The
    /// on-device engine writes `spo2Pct = nil` for WHOOP 5/MG (no raw red/IR in the v18 layout; the
    /// `spo2_candidate_82` @82 byte is surfaced behind an experimental toggle, never as `spo2Pct`), and
    /// for WHOOP 4.0 the ratio-of-ratios computation may still return nil on too few samples. Only
    /// imported rows carry a calibrated percentage. A whole-row carry (`lastScoredRecoveryDay` or
    /// `lastVitalsDay`) therefore lands on a row with null `spo2Pct` and the Blood Oxygen card reads
    /// "No Data" even though an imported row holds a real reading. Resolving SpO₂ independently (the last
    /// strictly-prior row that HAS it) mirrors the Android `lastSpo2Row`. Only on today; today's key bounds it.
    private var lastSpo2Day: DailyMetric? {
        guard selectedDayOffset == 0 else { return nil }
        return Repository.lastSpo2Day(days: repo.days, todayKey: displayDay?.day ?? selectedDayKey)
    }

    /// PER-FIELD HRV carry — twin of `lastSpo2Day` for a field `lastVitalsDay`'s OR predicate checks but can
    /// still resolve nil on: it picks the freshest row with ANY vital, so a respiratory-only row blanks HRV
    /// (#1842). Mirrors the Android `lastHrvRow`.
    private var lastHrvDay: DailyMetric? {
        guard selectedDayOffset == 0 else { return nil }
        return Repository.lastHrvDay(days: repo.days, todayKey: displayDay?.day ?? selectedDayKey)
    }

    /// PER-FIELD resting-HR carry — twin of `lastHrvDay`. Mirrors the Android `lastRestingHrRow`.
    private var lastRestingHrDay: DailyMetric? {
        guard selectedDayOffset == 0 else { return nil }
        return Repository.lastRestingHrDay(days: repo.days, todayKey: displayDay?.day ?? selectedDayKey)
    }

    /// The carry for the surfaces that LEAD WITH THE ABSOLUTE (#1844): the freshest strictly-prior row
    /// holding EITHER skin-temp number, so a calibrating night — real temperature, no deviation yet — is
    /// found instead of being skipped for an older deviation. Mirrors the Android `lastSkinTempReadingRow`.
    private var lastSkinTempReadingDay: DailyMetric? {
        guard selectedDayOffset == 0 else { return nil }
        return Repository.lastSkinTempReadingDay(days: repo.days, todayKey: displayDay?.day ?? selectedDayKey)
    }

    /// The skin-temp reading a Today surface leads with: today's row if it has either number, else the
    /// carry. Both numbers always come off the SAME row, so an absolute is never paired with another
    /// night's deviation.
    private var skinTempLeadReading: SkinTempDisplay.Reading? {
        let row = [displayDay, lastVitalsDay, lastSkinTempReadingDay]
            .compactMap { $0 }
            .first { $0.skinTempC != nil || $0.skinTempDevC != nil }
        return SkinTempDisplay.leadReading(absC: row?.skinTempC, devC: row?.skinTempDevC,
                                           prefer: skinTempPreferred)
    }

    /// The user's Settings choice (#1846), resolved from the stored raw. Absent/unrecognised reads as
    /// `.absolute`, so an install that never opens Settings behaves exactly as before the setting existed.
    private var skinTempPreferred: SkinTempDisplay.Kind {
        SkinTempDisplay.Kind(rawValue: skinTempDisplayRaw) ?? .absolute
    }

    /// PER-FIELD respiratory carry, and the only one of these that is STALENESS-BOUNDED
    /// (`Baselines.vitalCarryDays`). SpO₂ and skin temperature are sparse or import-fed, so last-known-of-
    /// any-age is the honest answer for them. Respiration is measured every night, so a value that old is
    /// not a missed night — it is a number nobody measured, printed where today's belongs (#1331).
    private var lastRespDay: DailyMetric? {
        guard selectedDayOffset == 0 else { return nil }
        return Repository.lastRespDay(days: repo.days, todayKey: displayDay?.day ?? selectedDayKey)
    }

    /// Pure carry-over selector behind `lastScoredRecoveryDay`, extracted so the gate + selection can be
    /// unit-tested without a live view (mirrors `buildingHintCopy` / the Android `lastScoredRecoveryDay`).
    /// Returns the freshest scored prior row to carry over, or nil. `days` is oldest→newest; the chosen
    /// row is the last with a non-nil recovery that ISN'T today's (still-nil) key. nil unless: it's today,
    /// today itself isn't scored, and we're not mid-calibration (calibration owns its own copy), so past
    /// days / a scored today / a calibrating today all carry nothing and live behaviour is unchanged.
    static func lastScoredRecoveryDay(days: [DailyMetric], selectedDayKey: String,
                                      isToday: Bool, todayScored: Bool, isCalibrating: Bool) -> DailyMetric? {
        guard isToday, !todayScored, !isCalibrating else { return nil }
        // Defensive future-day guard (#547): the carry-over must NEVER select a day after today's key, or a
        // stray future-dated row (a bad-clock strap that slipped past the ingest gate / pre-heal DB) would
        // surface as "last night · 12 Jul". `selectedDayKey` is today's logical-day key here (isToday), and
        // yyyy-MM-dd compares lexicographically, so `$0.day < selectedDayKey` keeps only genuine prior days.
        // Belt-and-suspenders on top of the gate + one-time heal, cheap and never wrong.
        return days.last(where: { $0.recovery != nil && $0.day < selectedDayKey })
    }

    /// #817 - day-nav swipe/arrow clamp. Pure + unit-testable so the bounds can't drift between the
    /// swipe gesture, the chevrons and the date jump. `current` is the days-back offset (0 = today),
    /// `delta` is +1 to step one day OLDER, -1 to step one day NEWER. The result is clamped to
    /// `0 ... maxOffset`: never past today (no future day), never older than the earliest data day.
    /// `maxOffset` is the number of whole days from today's logical day back to the earliest banked day
    /// (0 when there's no data yet, so the only reachable day is today). Mirror EXACTLY in Kotlin.
    static func clampedDayOffset(current: Int, delta: Int, maxOffset: Int) -> Int {
        let upper = max(0, maxOffset)
        return min(upper, max(0, current + delta))
    }

    /// #2378 - the day step a horizontal swipe of `dx` points asks for: +1 OLDER, -1 NEWER.
    ///
    /// Rightward (dx > 0) is OLDER and leftward is NEWER, which is direct manipulation — dragging the
    /// content left brings the page to its right, the later day, into view — and the direction the
    /// Kotlin twin already takes (`dayNavSwipeTarget`, pinned by `DayNavTest`). Apple ran the opposite
    /// way in both shells, so the same gesture moved the day backwards here and forwards there.
    ///
    /// Pure and shared by both Apple shells so the direction is pinned by a test rather than living
    /// twice inside gesture closures, which is how the two platforms drifted apart unnoticed.
    /// Mirror EXACTLY in Kotlin.
    static func daySwipeDelta(dx: CGFloat) -> Int {
        dx > 0 ? 1 : -1
    }

    /// #16 - whole days-back offset for a date chosen in the day-nav picker, measured from the LOGICAL day
    /// (not raw Date()). Pure + unit-testable so the 00:00-04:00 rollover case is locked: in that window the
    /// logical day is the PREVIOUS calendar day, so anchoring the offset here (rather than on raw Date())
    /// keeps the picked day in step with the visible date and the a11y label. Clamped at 0 so a future-
    /// relative pick collapses to today. Both dates are reduced to their start-of-day before counting.
    static func pickedDayOffset(pickedDate: Date, anchorLogicalDay: Date) -> Int {
        let cal = Calendar.current
        let days = cal.dateComponents([.day],
                                      from: cal.startOfDay(for: pickedDate),
                                      to: cal.startOfDay(for: anchorLogicalDay)).day ?? 0
        return max(0, days)
    }

    /// Whole days from today's logical day back to `earliestDayKey` (the oldest banked day across all
    /// sources). nil/unparseable earliest, or a key on/after today, both yield 0 - today is then the only
    /// navigable day. Both keys are "yyyy-MM-dd". Pure + unit-testable.
    static func maxDayOffset(earliestDayKey: String?, todayKey: String) -> Int {
        guard let earliestKey = earliestDayKey,
              let earliest = dayKeyParser.date(from: earliestKey),
              let today = dayKeyParser.date(from: todayKey) else { return 0 }
        let gap = Calendar.current.dateComponents([.day],
                                                  from: Calendar.current.startOfDay(for: earliest),
                                                  to: Calendar.current.startOfDay(for: today)).day ?? 0
        return max(0, gap)
    }

    /// Carry-over recency cap (#779): the "Last night" framing only holds when the carried scored day is
    /// within this many days of today. A weeks-old import is still carried so the recovery side isn't a bare
    /// blank, but it is relabelled "Latest sleep · <date>" so a stale number is NEVER passed off as today's.
    static let carryFreshnessDays = 2

    /// True when the carried scored day is OLDER than the freshness cap (#779), which drives the "Latest
    /// sleep" relabel. Pure + unit-testable. Both keys are "yyyy-MM-dd"; an unparseable key (or non-positive gap)
    /// reads as fresh so we never over-claim staleness. `todayKey` is today's logical-day key (carry-over is
    /// today-only). Mirror EXACTLY in Kotlin.
    static func isCarryStale(priorDayKey: String, todayKey: String) -> Bool {
        guard let prior = dayKeyParser.date(from: priorDayKey),
              let today = dayKeyParser.date(from: todayKey) else { return false }
        let days = Calendar.current.dateComponents([.day], from: prior, to: today).day ?? 0
        return days > carryFreshnessDays
    }

    /// #977 — HONEST Rest resolution for the selected day. Today's own scored Rest wins; otherwise, ONLY on
    /// today, tail-fall-back to the last scored night — but ONLY when that night is within the carry-freshness
    /// window (`isCarryStale == false`). A live 5.0 whose sleep never scores (no overnight gravity ⇒ no
    /// `sleep_performance` point ever written) used to pin Rest to a weeks-old scored night while Charge kept
    /// advancing; gating the tail-fallback lets the Rest hero fall through to its No-Data/calibrating state
    /// instead of freezing on a stale number. The legitimate morning carry of last night's Rest (before today
    /// scores) is preserved unchanged. Pure + unit-testable. Mirror EXACTLY in Kotlin.
    static func freshRestScore(todayValue: Double?, lastDay: String?, lastValue: Double?,
                               isTodaySelected: Bool, todayKey: String) -> Double? {
        if let v = todayValue { return v }
        guard isTodaySelected, let lastDay, let lastValue,
              !isCarryStale(priorDayKey: lastDay, todayKey: todayKey) else { return nil }
        return lastValue
    }

    /// #1164/#2012 — should today's Rest be MARKED provisional? When the strap has banked records not yet
    /// offloaded, the Rest score is computed from partial data and may change once the full night lands and
    /// `analyzeRecent` re-scores it. Saying so reads honestly instead of as a bug when the number moves.
    ///
    /// True means "caption it as pending", NOT "hide it". #2012: the number used to be withheld on both
    /// surfaces while this was true, so a user whose night was scored saw nothing for as long as the strap
    /// had anything left to send, which on a continuously banking strap is most of the day. A number that
    /// may still move is not the same as no number, and it is the one the screen exists to show.
    ///
    /// Two honest signals, either of which means more data is expected:
    /// - `backfilling`: an offload is actively running right now (data is draining).
    /// - `historyPendingSync`: the strap reports banked records newer than our local frontier (the strap
    ///   has data we haven't ingested yet, even when no offload is running — e.g. right after connect,
    ///   before the first offload starts).
    ///
    /// Only applies to TODAY (a past day's score is final — no more data is coming for it) and only when a
    /// Rest score EXISTS (pending annotates a score; it never fabricates one where there is none). Pure +
    /// unit-testable. Mirror EXACTLY in Kotlin.
    static func restPendingSync(restScore: Double?, backfilling: Bool,
                                historyPendingSync: Bool, isTodaySelected: Bool) -> Bool {
        guard isTodaySelected, restScore != nil else { return false }
        return backfilling || historyPendingSync
    }

    /// The carried recovery caption stamp, keyed on that scored day's own date and its recency. Within the
    /// freshness cap it reads "Last night · <date>"; once the carried day is older than the cap (#779) it
    /// reads "Latest sleep · <date>" so a weeks-old import is never surfaced as "Last night". Shared by every
    /// carried recovery read-out so the prior-day provenance reads identically. Mirror EXACTLY in Kotlin.
    static func carriedCaption(priorDayKey: String, todayKey: String) -> String {
        let date = lastChargeDateFmt(priorDayKey)
        return isCarryStale(priorDayKey: priorDayKey, todayKey: todayKey)
            ? String(localized: "Latest sleep · \(date)")
            : String(localized: "Last night · \(date)")
    }

    /// Instance convenience over the pure `carriedCaption`. `selectedDayKey` is today's logical-day key in
    /// every carry-over context (the selector gates `isToday`), so it supplies the recency anchor.
    private func carriedCaption(_ prior: DailyMetric) -> String {
        Self.carriedCaption(priorDayKey: prior.day, todayKey: selectedDayKey)
    }

    /// The most recent SCORED Charge to carry over on TODAY (#543), the prior row's recovery value plus
    /// its "Last night · <date>" caption. Derived from `lastScoredRecoveryDay` so Charge and every other
    /// recovery tile carry the SAME prior day; recovery is always present on that row by construction.
    private var lastScoredCharge: (value: Double, caption: String)? {
        guard let prior = lastScoredRecoveryDay, let rec = prior.recovery else { return nil }
        return (rec, carriedCaption(prior))
    }

    // MARK: A1/A3 Charge breakdown drivers (DERIVED from the displayed row, never a second read)

    /// The row the breakdown reads, mirroring the ring: today's own when scored, else the carried last-
    /// scored day (#543) so the sheet matches the carried ring instead of being empty at the rollover.
    private var chargeBreakdownRow: DailyMetric? { lastScoredRecoveryDay ?? displayDay }

    /// The ordered "What shaped it" Charge drivers for the displayed Charge ring, PLUS the confidence tier
    /// computed from the SAME folded HRV baseline. PURE derivation from the SAME `displayDay` (post-#814
    /// union-read row) the ring already shows, plus the HRV/RHR/resp baselines `repo.chargeBaselines`
    /// resolved with the engine's own rule (#2525), so a row can NEVER describe a term the ring's number
    /// didn't use. This is NOT a second store read: it reads only data already resolved into
    /// `repo.chargeBaselines`/`displayDay`. nil for a calibrating / cold-start night (no usable HRV baseline
    /// or no value), so the sheet gates through to the calibration countdown instead.
    ///
    /// PERF: this replaces the two separate computed properties (`chargeDrivers` +
    /// `chargeBreakdownConfidence`) that EACH re-folded the full `repo.days` history per body evaluation of
    /// the open sheet. The baselines are now resolved once per refresh, so a body evaluation folds nothing,
    /// and the sheet reads drivers + confidence out of a single sheet-local `let`.
    private func chargeBreakdown() -> (drivers: [ChargeDriver], confidence: ScoreConfidence)? {
        guard let row = chargeBreakdownRow else { return nil }
        guard let baselines = repo.chargeBaselines else { return nil }
        return ChargeBreakdownWiring.breakdown(baselines: baselines, row: row, sleepPerfPercent: restScore)
    }

    /// The night's relative skin-temp marker for the displayed row (A5), or nil. Surfaced verbatim from
    /// `RecoveryScorer.skinTempRelative` (no recompute) so it reads identically to the Intelligence screen.
    private var chargeSkinTempRel: SkinTempRelative? {
        RecoveryScorer.skinTempRelative(deviationC: chargeBreakdownRow?.skinTempDevC)
    }

    /// #205 (one-word readiness read kept on the hero: Push / Maintain / Rest). PURE mapping of the
    /// existing `ReadinessEngine.Level` so the hero keeps a glanceable verdict even though the full
    /// Readiness card folds into the Charge breakdown sheet (S4). `insufficient` returns nil (the hero then
    /// shows no readiness word, matching the old card hiding itself). Mirror EXACTLY in Kotlin.
    static func readinessWord(_ level: ReadinessEngine.Level) -> String? {
        switch level {
        case .primed:       return String(localized: "Push")
        case .balanced:     return String(localized: "Maintain")
        case .strained:     return String(localized: "Rest")
        case .rundown:      return String(localized: "Rest")
        case .insufficient: return nil
        }
    }

    // MARK: Component 2, explained score states (calibrating / carriedLastNight / needsStrap)

    /// The Charge (recovery) score's explained state for the selected day. Built ENTIRELY from the
    /// bindings the rings/tiles already drive, today's recovery, the running calibration count, the
    /// #543 carry-over, re-expressed through the honest `MetricTileState` precedence so the hero/tile show
    /// a clear state, detail and next step rather than a bare blank when there's no number. `calibrating`
    /// reports the nights REMAINING (seed gate minus banked), never a fabricated value.
    private var chargeScoreState: MetricTileState {
        MetricTileState.resolve(
            hasTodayValue: displayDay?.recovery != nil,
            calibratingNightsRemaining: recoveryCalibration.map { max(1, Baselines.minNightsSeed - $0) },
            carriedDate: lastScoredRecoveryDay.map { Self.lastChargeDateFmt($0.day) },
            carriedStale: lastScoredRecoveryDay.map {
                Self.isCarryStale(priorDayKey: $0.day, todayKey: selectedDayKey)
            } ?? false)
    }

    // MARK: Component 3, recording status

    /// The strap's live recording state, mapped from the connection, the live heart-rate sample, and the
    /// last-sync timestamp. Only TODAY carries a recording chip (a navigated past day isn't "recording
    /// now"), so this returns the honest state at offset 0 and `nil` otherwise (the chip then isn't
    /// rendered). "Recording" requires BOTH a live connection AND a current live HR sample, so a connected
    /// strap that isn't yet streaming HR reads as a last-sync / not-recording state, not a false "Recording".
    /// Resolves the recording state for the selected day from a `LiveState` snapshot. Takes `live` as a
    /// parameter rather than reading `self.live` so TodayView itself doesn't observe `LiveState` (see the
    /// PERF note on the missing `@EnvironmentObject live`); the small `RecordingStatusLight` subview that
    /// DOES observe `live` calls this. Past days aren't "recording", so it's nil off offset 0.
    static func recordingState(live: LiveState, selectedDayOffset: Int) -> RecordingState? {
        guard selectedDayOffset == 0 else { return nil }
        // #580, a connected WHOOP 5/MG streaming live HR but offloading no history reads "Connected,         // history sync is experimental on 5.0" rather than a WHOOP-4-style "not recording"/sync-error.
        // BLEManager only flips this true while connected + streaming, so it overrides the honest mapper.
        if live.connected && live.historySyncExperimental { return .historyExperimental }
        return RecordingState.resolve(connected: live.connected,
                                      heartRate: live.heartRate,
                                      lastSyncedAt: live.lastSyncedAt,
                                      sustainedEmptyOffload: live.sustainedEmptyOffload)
    }

    // MARK: Component 4, provenance badge (the real per-day merge winner)

    /// The provider name behind a derived score, or nil when the attribution is unavailable.
    private func provenanceLabel(_ metricKey: String) -> String? {
        guard let provider = providerByMetric[metricKey] else { return nil }
        return Self.todayScoreProviderLabel(sourceId: provider.sourceId, brand: provider.brand)
    }

    /// PURE mapper (unit-testable), a raw resolver source id onto the spec's provenance labels, given
    /// the strap's real `deviceId`. ANY NOOP-computed strap sibling (a "-noop"-suffixed id, not just the
    /// active strap's) reads "On-device" — matching by suffix so a computed row from a non-active strap
    /// can't fall through to `FusionSource.noopComputed`'s raw "NOOP" displayName; the imported strap source
    /// (`deviceId`, normally "my-whoop") reads "Whoop"; the Apple-Health source reads "Apple Health".
    /// Any other real source (Mi Band, Health Connect, nutrition) keeps its `FusionSource.displayName`
    ///, still the genuine merge winner, never a blanket claim. Mirror EXACTLY in Kotlin.
    static func provenanceDisplayLabel(rawSource: String, deviceId: String) -> String {
        if rawSource.hasPrefix(vo2MaxAttributionPrefix) {
            let raw = String(rawSource.dropFirst(vo2MaxAttributionPrefix.count))
            let method = vo2MaxEstimatorDisplayName(Vo2MaxEstimator(rawValue: raw))
            return "\(String(localized: "On-device")) · \(method)"
        }
        // #103/queue-11a follow-up: the Explorer's spo2 candidate-fallback rows (see
        // `spo2CandidateAttributionSource`) must read "strap estimate (unverified)", the SAME copy every
        // other candidate-fallback surface uses — never a device name, which would misrepresent an
        // unvalidated estimate as a calibrated reading in this table's Source column.
        if rawSource == spo2CandidateAttributionSource {
            return String(localized: "strap estimate (unverified)")
        }
        if rawSource.hasSuffix("-noop") { return String(localized: "On-device") }
        if rawSource == deviceId || rawSource == Repository.whoopSource { return Self.whoopBrandName }
        if rawSource == Repository.appleHealthSource { return "Apple Health" }
        // Localize the non-brand source names here rather than exposing the analytics layer's
        // intentionally locale-free wire/display vocabulary on Home.
        switch FusionSource(rawValue: rawSource) {
        case .healthConnect: return "Health Connect"
        case .xiaomiBand:    return "Mi Band"
        case .nutritionCsv:  return String(localized: "Nutrition")
        case .localCache:    return String(localized: "Cached")
        case .whoopImport:   return Self.whoopBrandName
        case .noopComputed:  return String(localized: "On-device")
        case .appleHealth:   return "Apple Health"
        case nil:            return rawSource
        }
    }

    /// The tint for a provenance badge, gold for Whoop, cyan for Apple Health, the positive status hue
    /// for on-device, matching the Data Sources footer so the same source reads the same colour on Today.
    private func provenanceTint(_ metricKey: String) -> Color {
        guard let provider = providerByMetric[metricKey] else { return StrandPalette.statusPositive }
        let source = provider.sourceId.lowercased()
        if source.hasSuffix("-noop") { return StrandPalette.statusPositive }
        if source == Repository.appleHealthSource { return StrandPalette.metricCyan }
        if source == Repository.whoopSource
            || provider.brand?.caseInsensitiveCompare("WHOOP") == .orderedSame {
            return StrandPalette.accent
        }
        return StrandPalette.statusPositive
    }

    // MARK: Apple Watch provenance (M1): "the watch is the sensor, NOOP is the brain"

    /// True when the selected day's value for `metricKey` was supplied by the Apple-Health source (a
    /// watch-only user's Charge/Rest). The store source stays `apple-health` so the engines and the
    /// multi-source resolver are unchanged; the friendlier "Apple Watch" label + its confidence are a
    /// Today-only presentation layer over that source. We don't touch the cross-lane
    /// `provenanceDisplayLabel` (it's Kotlin-mirrored and feeds the Data Sources footer's "Apple Health").
    private func isWatchSourced(_ metricKey: String) -> Bool {
        Self.isWatchSource(provenanceByMetric[metricKey], appleHealthSource: Repository.appleHealthSource)
    }

    /// PURE (unit-testable), whether a resolved raw source id is the Apple-Health/watch source. Kept
    /// separate from the cross-lane `provenanceDisplayLabel` so the Today-only "Apple Watch" relabel never
    /// leaks into the Kotlin-mirrored footer mapping.
    static func isWatchSource(_ rawSource: String?, appleHealthSource: String) -> Bool {
        rawSource == appleHealthSource
    }

    /// PURE (unit-testable), the Today chip label for a resolved source, relabelling the Apple-Health
    /// source as "Apple Watch" (the device the audience knows) and otherwise deferring to the shared
    /// provenance label so Whoop / on-device read identically to the footer.
    static func todayProvenanceChipLabel(rawSource: String, deviceId: String, appleHealthSource: String) -> String {
        if rawSource == appleHealthSource { return "Apple Watch" }
        return provenanceDisplayLabel(rawSource: rawSource, deviceId: deviceId)
    }

    /// Today hero wording names the provider that supplied the score inputs, not where NOOP ran the math.
    /// Registered device brands cover every live source; stable import ids cover providers without a paired
    /// registry row. Unknown ids remain visible rather than being falsely labelled as Whoop.
    static func todayScoreProviderLabel(sourceId: String, brand: String?) -> String {
        let source = sourceId.lowercased()
        switch source {
        case Repository.appleHealthSource: return "Apple Watch"
        case Repository.healthConnectSource: return "Health Connect"
        case "oura-import", "oura-api": return "Oura"
        case "fitbit-import": return "Fitbit"
        case "garmin-import", "garmin-api": return "Garmin"
        case "xiaomi-band": return "Mi Band"
        case Repository.activityFileSource: return String(localized: "Workout files")
        default: break
        }

        if let brand = brand?.trimmingCharacters(in: .whitespacesAndNewlines), !brand.isEmpty {
            return brand.caseInsensitiveCompare("WHOOP") == .orderedSame ? Self.whoopBrandName : brand
        }
        if source == Repository.whoopSource { return Self.whoopBrandName }
        switch FusionSource(rawValue: sourceId) {
        case .nutritionCsv: return String(localized: "Nutrition")
        case .localCache: return String(localized: "Cached")
        case let known?: return known.displayName
        case nil: return sourceId
        }
    }

    /// True for a watch-context user with no strap supplying scores (Apple-Health days present and no WHOOP
    /// recovery banked anywhere). Used for the calibrating case, where there's no value yet so the resolver
    /// returns no winning source for `provenanceByMetric`, `isWatchSourced` can only fire once a number
    /// lands. Robust watch-only detection is the onboarding lane's job; this is the minimal Today-side gate
    /// so the "Needs more data" affordance shows for the obvious watch-only case without claiming a strap.
    private var isWatchOnlyContext: Bool {
        !appleDays.isEmpty && !repo.days.contains { $0.recovery != nil }
    }

    /// The Today chip label for a watch-sourced score: the audience knows the device, not the framework,
    /// so a watch-derived number reads "Apple Watch" rather than the generic "Apple Health" the footer uses.
    /// Delegates to the pure `todayProvenanceChipLabel` so the relabel logic is unit-tested.
    private func watchProvenanceLabel(_ metricKey: String) -> String {
        let raw = provenanceByMetric[metricKey] ?? Repository.appleHealthSource
        return Self.todayProvenanceChipLabel(rawSource: raw, deviceId: repo.deviceId,
                                             appleHealthSource: Repository.appleHealthSource)
    }

    /// The watch chip's confidence tier for the selected day, bound to the SAME `ScoreState` affordance the
    /// rest of the app uses (`ScoreStatePill`'s dot+label). Charge rides the HRV baseline exactly like the
    /// strap path, `.calibrating` until ~a week of nights, then `.building`, then `.solid` once trusted,     /// so an honest watch week reads differently from a thin one, never a blind number. Rest follows whether
    /// the night actually has a score; any other key falls back to `.building`.
    private func watchScoreState(_ metricKey: String) -> ScoreState {
        let conf: ScoreConfidence
        switch metricKey {
        case "recovery":
            // Same HRV-baseline gate the Charge engine uses, fed by the loaded nightly SDNN history.
            // #2315: with the recalibration epoch, which is what makes the claim above true. Without it this
            // gate folded the whole history while the Charge engine folded from the epoch, so the pill could
            // read solid off nights the ring is no longer using.
            let hrvBase = Baselines.foldHistory(repo.days.map(\.avgHrv), dayKeys: repo.days.map(\.day),
                                                cfg: Baselines.hrvCfg,
                                                baselineEpoch: Baselines.hrvBaselineEpoch())
            conf = ScoreConfidence.charge(recovery: displayDay?.recovery, hrvBaseline: hrvBase)
        case "sleep_performance":
            // A watch night with a Rest score reads as built; without one it's still calibrating.
            conf = restScore != nil ? .building : .calibrating
        default:
            conf = .building
        }
        return InsightsHubView.scoreState(conf)
    }

    /// Whether a watch-context score is still calibrating for the selected day, so the chip area shows an
    /// honest "Needs more data" rather than a bare dash/number. Only meaningful on today (a past day with no
    /// value is missing data, not mid-calibration), mirroring `recoveryCalibration`'s today-only gate, and
    /// only when the value itself is absent (a scored watch day shows its "Apple Watch" chip + confidence).
    private func watchNeedsMoreData(_ metricKey: String) -> Bool {
        guard selectedDayOffset == 0, isWatchOnlyContext, !ringHasValue(metricKey) else { return false }
        return watchScoreState(metricKey) == .calibrating
    }

    /// Parses a stored `yyyy-MM-dd` day key in the device-local zone (matching how DailyMetric.day
    /// is written), local so a key never shifts a day under timezone conversion.
    private static let dayKeyParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    /// "d MMM" for a stored `yyyy-MM-dd` day key, used by the carried-over Charge caption (#543). Falls
    /// back to the raw key if it can't be parsed so the caption is never empty.
    private static func lastChargeDateFmt(_ dayKey: String) -> String {
        guard let date = dayKeyParser.date(from: dayKey) else { return dayKey }
        let f = DateFormatter()
        f.locale = AppLanguage.activeLocale
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f.string(from: date)
    }

    /// On-device training-readiness synthesis (HRV / resting-HR / load). Read through the
    /// memoized cache so the full-history sort inside `evaluate` runs once per data change,
    /// not once per ~1 Hz `body` pass while HR streams.
    private var readiness: ReadinessEngine.Readiness {
        if derivedKey == todayInputKey, let d = derived { return d.readiness }
        return computeReadiness()
    }

    // MARK: Memoization plumbing (absorbs the 1 Hz live-HR body flood)

    /// Cached expensive derivations and the inputs they were built from.
    private struct TodayDerived { let readiness: ReadinessEngine.Readiness; let calibration: Int? }

    /// A cheap, O(1) fingerprint of the inputs `derived` depends on. Recomputed every render
    /// (and per accessor call), but it only holds counts + the identity of the first/last and
    /// today rows + the selected offset, so equality is fast and never walks the history.
    private struct TodayInputKey: Equatable {
        let loaded: Bool
        let daysCount: Int
        let firstDay: String?
        let lastDay: DailyMetric?
        let today: DailyMetric?   // covers repo.today?.recovery (calibration) and day rollover
        let offset: Int
        let refreshSeq: Int
    }

    private var todayInputKey: TodayInputKey {
        TodayInputKey(
            loaded: repo.loaded,
            daysCount: repo.days.count,
            firstDay: repo.days.first?.day,
            lastDay: repo.days.last,
            today: repo.today,
            offset: selectedDayOffset,
            refreshSeq: repo.refreshSeq)
    }

    private func computeReadiness() -> ReadinessEngine.Readiness {
        // Carry-over (#543): Readiness anchors on the day whose row carries today's vitals. Normally that's
        // today's logical day; right after the rollover today has no scored row, so `evaluate` would read
        // `.insufficient` and the whole Readiness card would VANISH while live HR ticks, the same blank
        // the carried Charge/Synthesis avoid. So when carrying, anchor Readiness on the last scored day's
        // key instead (the section header then stamps "Last night · <date>"). Honest: it's the real prior
        // read, not a fabricated today's, and today's own readiness wins the instant tonight is scored.
        let anchor = lastScoredRecoveryDay?.day ?? Repository.logicalDayKey(Date())
        return ReadinessEngine.evaluate(days: repo.days, today: anchor)
    }

    private func computeCalibration() -> Int? {
        guard selectedDayOffset == 0 else { return nil }
        return RecoveryScorer.calibrationNights(nightlyHrv: repo.chargeBaselines?.hrvHistory.values ?? [],
                                                dayKeys: repo.chargeBaselines?.hrvHistory.dayKeys ?? [],
                                                hasRecovery: repo.today?.recovery != nil)
    }

    private func buildDerived() -> TodayDerived {
        TodayDerived(readiness: computeReadiness(), calibration: computeCalibration())
    }

    /// Synthesis-card copy while the recovery baseline calibrates; nil otherwise. Built as
    /// LocalizedStringKey literals so the String Catalog picks up the %lld patterns.
    private var calibrationStatus: LocalizedStringKey? {
        recoveryCalibration == nil ? nil : "Calibrating"
    }
    private var calibrationDetail: LocalizedStringKey? {
        guard let n = recoveryCalibration else { return nil }
        // #612: if the baseline aged out silently — connected, but no new night for > staleDays — say WHY
        // it's calibrating instead of only "learning your baseline". The honest calibrating state is correct;
        // this attaches its reason. `stale` is always > staleDays (14) here, so the copy is always plural.
        if let stale = Baselines.nightsSinceNewestValidNight(dayKeys: repo.days.map(\.day),
                                                             nightlyHrv: repo.days.map(\.avgHrv),
                                                             today: Repository.logicalDayKey(Date())),
           stale > Baselines.staleDays {
            return "No new nights from your strap for \(stale) days. Check it's connected and saving data."
        }
        // #612 covers a TOTAL drought (nothing valid for staleDays). The common shape is the other one:
        // nights arriving, most of them empty — five days in with three HRV-less nights sits at "2 of 4"
        // with no reason given, which reads as a stuck counter. Name the missing nights so the wearer has
        // something to act on instead of something to wait for.
        let cov = Baselines.recentHrvCoverage(dayKeys: repo.days.map(\.day),
                                              nightlyHrv: repo.days.map(\.avgHrv),
                                              today: Repository.logicalDayKey(Date()))
        if cov.missing > 0, cov.observed > 0 {
            return "Learning your baseline, \(n) of \(Baselines.minNightsSeed) nights. \(cov.missing) of the last \(cov.observed) nights recorded no HRV. Check the strap is worn overnight and syncing."
        }
        return "Learning your baseline, \(n) of \(Baselines.minNightsSeed) nights."
    }

    /// The iOS tab is already labelled "Today", and "Control Center" collides with the OS feature of
    /// that name (on both platforms). Match the tab on iOS; keep the established name on macOS.
    private var screenTitle: LocalizedStringKey {
        #if os(iOS)
        "Today"
        #else
        "Control Center"
        #endif
    }

    /// The big scaffold title, suppressed on iOS, where `todayTopBar` replaces it; macOS keeps its
    /// "Control Center" header.
    private var scaffoldTitle: LocalizedStringKey? {
        #if os(iOS)
        nil
        #else
        screenTitle
        #endif
    }

    #if os(iOS)
    /// The day-nav label: relative for today/yesterday, else a short date.
    private var dayNavLabel: String {
        switch selectedDayOffset {
        case 0:  return String(localized: "Today")
        case 1:  return String(localized: "Yesterday")
        default:
            // Anchor to the LOGICAL day, not raw Date(), so the a11y date label agrees with the visible
            // date and the picker highlight in the 00:00-04:00 window (a raw Date() reads a calendar day
            // ahead there, mismatching at offset >= 2) (#16).
            return selectedLogicalDay.formatted(
                .dateTime.weekday(.abbreviated).day().month(.abbreviated)
                    .locale(AppLanguage.activeLocale)
            )
        }
    }

    /// The selected day as a small locale-aware numeric date ("28/06/2026" or "6/28/2026" per region). The
    /// top bar shows just this now, no "Today" / "Yesterday" word and no prev/next arrows. Day-change is by
    /// horizontal swipe or by tapping to open the picker, and the rotating hint below teaches both.
    private var dayNavDateText: String {
        // At offset 0 date off the row the resolver actually surfaces (`repo.today?.day`, same as
        // `selectedDayKey`) so the top-bar date matches Android (which dates off `today?.day`) and the
        // data on screen, including the pre-04:00 case where `repo.today` is still the logical day's row
        // but raw `selectedLogicalDay` formatting could read a calendar day ahead (#15). Past offsets, and
        // a not-yet-banked today, fall back to the logical day.
        if selectedDayOffset == 0, let day = repo.today?.day, let date = Self.dayParser.date(from: day) {
            return date.formatted(date: .numeric, time: .omitted)
        }
        return selectedLogicalDay.formatted(date: .numeric, time: .omitted)
    }

    /// Periodic one-word hint shown in place of the date for ~1.5s every ~10s (nil = show the date). With the
    /// arrows gone the day-nav affordances are otherwise invisible, so this teaches them in the accent colour.
    @State private var dayNavHint: String? = nil
    private static var dayNavHints: [String] {
        [String(localized: "Swipe"), String(localized: "Tap")]
    }
    #endif

    /// #829 follow-up: the named coordinate space the day-swipe drag and the HR-chart frame reader share,
    /// declared on the scaffold's content stack (the view the swipe gesture is attached to), so the mask's
    /// containment check compares like with like. Content-relative, so it is scroll-position independent.
    /// OUTSIDE the iOS conditional: the `.coordinateSpace` modifier and the chart's frame reader compile
    /// on macOS too (only iOS consults the mask), so the constant must exist on both platforms.
    private static let daySwipeSpace = "todayDaySwipeSpace"
    #if os(iOS)

    /// #817 - the day-nav swipe. A horizontal drag flips the day: swipe right (toward today) to the newer
    /// day, swipe left to the older one. Gated so it only fires on a clearly-horizontal drag past a small
    /// threshold (vertical scrolling keeps winning), and clamped to `0 ... earliestDayOffset` so it can't
    /// reach a future day or step older than the earliest banked day. Mirrors the chevron bounds exactly.
    /// #829 follow-up: measured in the named `daySwipeSpace` and MASKED over the HR chart, a drag that
    /// starts inside the chart's frame belongs to the chart's pinch/pan/double-tap, never a day flip.
    private var daySwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .named(Self.daySwipeSpace))
            .onEnded { value in
                // #829 follow-up: the chart owns every touch that starts within its frame (its pan is the
                // same horizontal drag). startLocation and hrChartFrame share the daySwipeSpace coordinate
                // space, so this containment check is layout-direction safe with no RTL special-casing.
                guard !hrChartFrame.contains(value.startLocation) else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                // Horizontal-dominant and far enough to count as a deliberate day flip.
                guard abs(dx) > abs(dy) * 1.5, abs(dx) > 50 else { return }
                // Swipe RIGHT (dx > 0) -> OLDER day (+1 offset); swipe LEFT -> NEWER day (-1 offset).
                let delta = Self.daySwipeDelta(dx: dx)
                let next = Self.clampedDayOffset(current: selectedDayOffset, delta: delta,
                                                 maxOffset: earliestDayOffset)
                guard next != selectedDayOffset else { return }
                withAnimation(StrandMotion.interactive) { selectedDayOffset = next }
            }
    }

    /// Picker binding that converts a chosen date back to a whole-day offset (capped at today).
    private var dayPickerBinding: Binding<Date> {
        Binding(
            // Pre-highlight the LOGICAL day for the current offset (not raw Date()), so in the 00:00-04:00
            // window the calendar opens on the day actually shown rather than a calendar day ahead (#16).
            get: { selectedLogicalDay },
            set: { newValue in
                // Offset from today's logical day (pure helper, unit-tested), so a pick in the rollover
                // window maps to the same offset the visible date and a11y label count back from (#16).
                selectedDayOffset = Self.pickedDayOffset(pickedDate: newValue,
                                                         anchorLogicalDay: Repository.logicalDay(Date()))
                showDayPicker = false
            }
        )
    }

    /// Compact WHOOP-style top bar: a profile/settings button (left), the centred ‹ Today › day-nav
    /// (bold, tappable to jump to a date), and the strap-battery badge (right).
    /// Apple-style large-title header: a tappable "Today ⌄" + full date on the left (taps to change day),
    /// then updates / quick-add / and an OBVIOUS menu avatar (opens Settings) on the right.
    @ViewBuilder private var todayTopBar: some View {
        HStack(alignment: .center, spacing: 10) {
            Button { showDayPicker = true } label: {
                // Just the date, small (locale numeric), no relative word and no prev/next arrows. Every ~10s
                // it swaps for ~1.5s to a one-word "Swipe" / "Tap" hint in the accent colour so users learn
                // they can change the day by swiping across or tapping here. fixedSize makes it claim its own
                // width so a tight top bar never compresses it, and the trailing icon cluster keeps its room.
                Text(dayNavHint ?? dayNavDateText)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(dayNavHint != nil ? StrandPalette.accent : StrandPalette.textPrimary)
                    .lineLimit(1)
                    .fixedSize()
                    .contentTransition(.opacity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel("\(dayNavLabel). Swipe or tap to change day")
            .popover(isPresented: $showDayPicker) {
                // Cap at the LOGICAL day (not raw Date()) so the calendar never offers a day ahead of the
                // data in the 00:00-04:00 window, matching the visible date + a11y label (#16).
                DatePicker("", selection: dayPickerBinding, in: ...Repository.logicalDay(Date()),
                           displayedComponents: [.date])
                    .datePickerStyle(.graphical).labelsHidden().padding(12)
                    // #840, give the graphical picker an explicit size so the iPad popover bubble doesn't
                    // clip the calendar grid (anchored to a 13pt label it otherwise sizes too small).
                    .frame(minWidth: 320, minHeight: 360)
            }

            Spacer(minLength: 8)

            // Uniform 36pt circular icon set: recording-status light, updates bell, quick-add (+), menu.
            HStack(spacing: 8) {
                // Recording status, a colour-coded light (green recording / amber synced / red not
                // recording), replacing the old full-width banner. Taps to Devices to connect. Its OWN
                // subview observes LiveState so a ~1 Hz HR tick re-renders just this 36pt dot, not all of
                // Today (the scroll-stutter fix, see the @EnvironmentObject note at the top of the type).
                RecordingStatusLight(selectedDayOffset: selectedDayOffset) {
                    StrandHaptic.selection.play(); router.openDevices()
                }
                // Updates bell.
                Button { showUpdatesInbox = true } label: {
                    Image(systemName: updateStore.unreadCount > 0 ? "bell.badge" : "bell")
                        .font(.system(size: 15, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(StrandPalette.textSecondary)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(StrandPalette.surfaceInset))
                        .overlay(alignment: .topTrailing) {
                            if updateStore.unreadCount > 0 {
                                Text("\(min(updateStore.unreadCount, 99))")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(StrandPalette.goldDeepText)
                                    .padding(.horizontal, 3.5).padding(.vertical, 1)
                                    .frame(minWidth: 14)
                                    .background(Capsule().fill(StrandPalette.statusCritical))
                                    .offset(x: 2, y: -1)
                            }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Updates")
                // Quick-action + (the accented primary, gold, same 36 size as the rest).
                Button { router.requestQuickActions() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(StrandPalette.goldDeepText)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(StrandPalette.accent))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Quick actions")
                .accessibilityHint("Start a workout, log your journal, or breathe")
                // Menu (Settings), the avatar, same 36 size.
                Button { showSettings = true } label: {
                    ProfileAvatarView(imageData: profile.avatarImageData, size: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Menu and settings")
            }
        }
        .frame(height: 46)
        // Cycle the swipe/tap hint: roughly every 10s flash a one-word hint for ~1.5s, alternating "Swipe" /
        // "Tap", then return to the date. One async loop, auto-cancelled when Today goes away (no leaked timer).
        .task {
            var i = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if Task.isCancelled { break }
                withAnimation(.easeInOut(duration: 0.3)) { dayNavHint = Self.dayNavHints[i % Self.dayNavHints.count] }
                i += 1
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                withAnimation(.easeInOut(duration: 0.3)) { dayNavHint = nil }
            }
        }
    }

    /// Settings presented as a sheet from the top-bar profile button (sheets inherit the app
    /// environment on iOS, so SettingsView gets the same objects it has under the More tab).
    private var settingsSheet: some View {
        NavigationStack {
            SettingsView()
                .background(StrandPalette.surfaceBase.ignoresSafeArea())
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showSettings = false }.foregroundStyle(StrandPalette.accent)
                    }
                }
        }
    }
    #endif

    /// The Updates "ringer": a bell button (~30pt) with a small gold unread-count badge. Tapping opens
    /// the Updates inbox sheet. Shared by the iOS top bar and the macOS toolbar.
    private var updateBell: some View {
        Button { showUpdatesInbox = true } label: {
            Image(systemName: updateStore.unreadCount > 0 ? "bell.badge" : "bell")
                .font(.system(size: 18))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(StrandPalette.textSecondary)
                .frame(width: 34, height: 34)
                .overlay(alignment: .topTrailing) {
                    if updateStore.unreadCount > 0 {
                        Text("\(min(updateStore.unreadCount, 99))")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(StrandPalette.goldDeepText)
                            // Fixed 14pt square + Circle() = a true CIRCLE on both platforms, kept INSIDE
                            // the 34pt bell frame (offset -1,1) so the macOS toolbar (at the window's top
                            // edge) no longer clips the badge's top (2026-06-23).
                            .frame(width: 14, height: 14)
                            .background(Circle().fill(StrandPalette.statusCritical))
                            .offset(x: -1, y: 1)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(updateStore.unreadCount > 0
                            ? "Updates, \(updateStore.unreadCount) unread"
                            : "Updates")
    }

    /// The local hour driving the day-cycle scene. DEBUG promo harness: a pinned `--demo-hour` frame
    /// overrides it; otherwise (and always in Release) the live clock hour. Byte-identical in Release.
    private var demoSceneHour: Int {
        #if DEBUG
        return DemoDayHarness.hour ?? Calendar.current.component(.hour, from: Date())
        #else
        return Calendar.current.component(.hour, from: Date())
        #endif
    }

    var body: some View {
        ScreenScaffold(title: scaffoldTitle, onRefresh: { await repo.refresh() },
                       // PERF (scroll): lazy column so the scaffold materialises Today's content on demand.
                       // Today supplies its own inner eager VStack (below), so the staggered section reveal is
                       // unchanged, this only defers building the single inner stack until it scrolls in.
                       // Byte-identical layout (LazyVStack == eager VStack alignment/spacing/header).
                       lazy: true,
                       // PERF (scroll stutter): the day-cycle scene is a static masked Image. CoreAnimation
                       // already caches it as a stable image layer, so it does NOT re-rasterize on body
                       // re-evals or scroll. NO .drawingGroup(), wrapping this 600pt masked image in a
                       // second offscreen pass DOUBLED its cost and re-rasterised it on every TodayView
                       // body re-eval (the masked image is itself one offscreen pass). That was a v7.0.2
                       // lag regression; removing the flatten restores native layer caching.
                       topBackground: showDayCycleBackground
                           ? AnyView(SceneScreenBackground(hour: demoSceneHour)) : nil) {
            VStack(alignment: .leading, spacing: NoopMetrics.sectionGap) {
                #if os(iOS)
                // Compact top bar: profile/settings (left) · ‹ Today › day-nav (centre, bold) · strap
                // battery (right). Replaces the big title + the full-width day-nav pill (WHOOP-style).
                todayTopBar
                if selectedDayOffset == 0, let currentDay = repo.today?.day,
                   currentDay == repo.days.last?.day { HealthAlertBanner() }
                #else
                if selectedDayOffset == 0, let currentDay = repo.today?.day,
                   currentDay == repo.days.last?.day { HealthAlertBanner() }
                // Browse past days: chevrons + a date jump capped at today (no future days). Anchored to
                // the LOGICAL day (the same anchor `selectedLogicalDay` uses) so the full-date label tracks
                // the data shown in the 00:00-04:00 window instead of jumping a calendar day ahead (#14).
                DayNavBar(selectedOffset: selectedDayOffset,
                          today: Repository.logicalDay(Date())) { selectedDayOffset = $0 }
                #endif
                // A "workout in progress" indicator whenever a manual workout is active. A tap routes to Live
                // and opens the in-exercise screen. Its own leaf owns the AppModel observation + per-second
                // clock, so the live tick never re-renders TodayView.body.
                //
                // No Start here, the Android twin carries the reasoning (TodayScreen.kt, the same block):
                // #2467 wanted Today's Start to arrive WITH the recording-plus-coaching merge, and only the
                // button was built, so Today held both of the entry points the report was about.
                ActiveWorkoutIndicatorSection()
                // The "still building" and "new here?" prompts are about getting today's scores going,
                // so they stay anchored to today rather than reappearing on every navigated past day.
                if selectedDayOffset == 0 && repo.today?.recovery == nil {
                    // While the strap is mid-offload, say so, empty tiles read as final otherwise (#77).
                    // Its own subview observes LiveState (backfilling + chunk count tick during an offload)
                    // so it refreshes without re-rendering the rest of Today (scroll-stutter fix).
                    SyncingHistoryNoteIfBackfilling()
                    if !scoresBuildingDismissed {
                        DataPendingNote(
                            title: "Live now. Your scores are building.",
                            message: "Your live heart rate is working from the strap, and charge, effort and rest build from it over your next few nights of wear, sharpening as it learns your baseline. Want your full history instantly? Import your WHOOP export in Data Sources and it backfills in about a minute."
                        )
                        // A small × dismisses the card INTO the Updates inbox (restorable from there).
                        .overlay(alignment: .topTrailing) {
                            todayCardDismissButton {
                                dismissTodayCard(
                                    id: "scoresBuilding",
                                    title: String(localized: "Live now. Your scores are building."),
                                    message: String(localized: "Charge, Effort and Rest build over your next few nights of wear.")
                                )
                            }
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }
                }
                // Design Reset: the "New here?" first-run card is off the dashboard for the clean WHOOP
                // look. The scoring guide stays reachable from the i on each score and in Settings.
                // The hero rings sit over a WHISPER of time-of-day atmosphere (dawn/day/dusk/night), the
                // backdrop is confined to the ring region via `.background`, so it lifts the identity rings
                // without tinting the rest of the dashboard. The day-cycle scene wash caps at ~0.42 opacity
                // and fades top-down with a bottom dark scrim, no glow, so the white ring numbers + labels
                // stay crisp and high-contrast.
                // The same full order/visibility registry as Liquid Today and Android. Every editor row maps
                // to one real section here, so a change saved from the shared sheet immediately affects this
                // reference implementation too.
                ForEach(sectionOrder) { section in
                    todaySection(section)
                }
                // Opt-in "looks like a workout?" suggestion (default OFF). Renders only when the
                // Settings toggle is on AND the detector finds a recent unsaved, un-dismissed window.
                AutoWorkoutCard()
                sourcesSection
            }
            #if os(iOS)
            // #817 - horizontal swipe to change day. A right-swipe (positive X) steps to the NEWER day
            // (toward today), a left-swipe to the OLDER day, both clamped by `clampedDayOffset` so it can't
            // pass today or go older than the earliest banked day - the same bounds the chevrons use. A
            // height/width ratio gate keeps a near-vertical scroll from registering as a day swipe, and a
            // ~50pt minimum distance avoids stray taps flipping the day. minimumDistance lets the scroll view
            // win short drags so vertical scrolling is unaffected. #829 follow-up: the gesture is masked over
            // the HR chart's frame (see daySwipeGesture), the chart's own pinch/pan owns that region.
            .gesture(daySwipeGesture)
            #endif
            // #829 follow-up: the shared space the day-swipe drag + the HR-chart frame reader both measure
            // in (see daySwipeSpace). Declared on BOTH platforms so the chart's `.named` frame lookup is
            // always defined; only iOS reads it (the swipe is iOS-only, macOS never consults the mask).
            .coordinateSpace(name: Self.daySwipeSpace)
            .onPreferenceChange(HRChartFrameKey.self) { hrChartFrame = $0 }
            // #755: mirror `LiveState.backfilling` into `liveBackfillingFlag` WITHOUT TodayView observing
            // LiveState (which would re-flood `body` ~1 Hz, see the top-of-type note). The bridge is a
            // zero-size leaf in `.background` (no layout impact) that owns the observation and pushes only
            // the boolean EDGE up. loadAll reads the flag to defer the heavy history-wide reads during an
            // active offload; the off→false edge below re-runs them as a safety net to the coalesced refresh.
            .background(BackfillFlagBridge(flag: $liveBackfillingFlag,
                                            pendingSyncFlag: $liveHistoryPendingSyncFlag))
        }
        // Reload when the data refreshes OR the selected day changes, the HR trend and Rest score are
        // day-scoped, so navigating must re-fetch them for the newly selected window.
        .task(id: TodayLoadKey(seq: repo.refreshSeq, offset: selectedDayOffset,
                              dayCycleMode: dayCycleModeRaw)) { await loadAll() }
        // #989: hydration writes don't bump refreshSeq, so the card needs its own triggers, a logged /
        // edited / deleted drink (hydrationSeq) and the Settings feature toggle both re-read just the two
        // hydration fields. Cheap (one metricSeries row), never re-runs the heavy loads.
        .task(id: repo.hydrationSeq) { await reloadHydration() }
        .onChangeCompat(of: hydrationEnabled) { _ in Task { await reloadHydration() } }
        // #755: NO per-edge safety net here, on purpose. A deep offload segments into many slices that each
        // flip `backfilling` false→true, so re-running the heavy history-wide reads on that edge would re-fire
        // them dozens of times mid-offload and re-create the very write-contention this fix removes. The
        // deferred reads land via the SINGLE coalesced trigger instead: AppModel's debounced `lastSyncedAt`
        // sink fires one refresh ~2s after the offload quiesces, which bumps `refreshSeq` and re-fires the
        // task above with `backfilling` now settled false (and a return-to-tab re-fires it too). If that final
        // refresh diffs byte-identical, nothing new landed, so the already-shown history-wide data is correct.
        // Persist the freshly-built derivations so subsequent (1 Hz) renders with the same
        // inputs hit the cache instead of recomputing. Writing @State during `body` is not
        // allowed, so commit it after layout, the memoized accessors already return the
        // correct value for the change frame, so there is no flash and no missed update.
        // macOS-13-safe single-param onChange.
        .onChangeCompat(of: todayInputKey) { newKey in
            derived = buildDerived()
            derivedKey = newKey
        }
        .onAppear {
            DashboardCardPrefs.migrateLegacyStepsAverage()
            if derivedKey != todayInputKey {
                derived = buildDerived()
                derivedKey = todayInputKey
            }
        }
        #if os(macOS)
        .toolbar {
            // The Updates "ringer" on the TRAILING (top-right) edge of the window toolbar
            // (iOS hosts it in the compact top bar instead).
            ToolbarItem(placement: .primaryAction) {
                updateBell.help("Updates")
            }
        }
        #else
        // Profile/settings from the top-bar button.
        .sheet(isPresented: $showSettings) { settingsSheet }
        #endif
        // The scoring guide, opened at a specific score from its ⓘ.
        .sheet(item: $guideSection) { section in
            ScoringGuideView(initialSection: section, onClose: { guideSection = nil })
        }
        // The scoring guide opened at the top (the first-run card's primary action).
        .sheet(isPresented: $showGuideTop) {
            ScoringGuideView(onClose: { showGuideTop = false })
        }
        // The Updates inbox (the header bell). Both platforms.
        .sheet(isPresented: $showCoachLauncher) {
            CoachLauncherSheet()
        }
        .sheet(isPresented: $showUpdatesInbox) {
            UpdatesInboxView(onClose: { showUpdatesInbox = false })
        }
        // H6, the steps-calibration sheet, opened from an estimated Steps tile (the same sheet Settings
        // hosts). Presented from Today so a WHOOP 4.0 user can calibrate from where the "est." caption shows.
        .sheet(isPresented: $showStepsCalibration) {
            StepsCalibrationSheet(repo: repo, onClose: { showStepsCalibration = false })
        }
        // A1 (#514/#706): the Charge breakdown, opened by tapping the Today hero Charge ring. The body
        // builds lazily here (#819 lag) from the drivers DERIVED off the displayed row (never a second read).
        .sheet(isPresented: $showChargeBreakdown) { chargeBreakdownSheet }
        // Every Today layout/card affordance presents the same draft-based editor. Section-level buttons
        // deep-link to their child page; Cancel/Save semantics and Shown/Hidden rows stay identical.
        .sheet(item: $customizationDestination) { destination in
            TodayCustomizationSheet(
                initialDestination: destination,
                sectionOrderRaw: $sectionOrderRaw,
                hiddenSectionsRaw: $hiddenSectionsRaw,
                keyMetricsRaw: $keyMetricsRaw,
                keyMetricsDetailed: $keyMetricsDetailed,
                keyMetricsWindowDays: $keyMetricsWindowDays,
                dashboardCardsRaw: $dashboardCardsRaw,
                hostedCardsRaw: $hostedCardsRaw
            )
        }
        // #1694: the same read-only WorkoutDetailView the Workouts list opens. Nothing here can edit or
        // delete, so a tap from Today carries no risk that list does not already carry. Rides its own
        // NavigationStack because these shared screens are not in a per-screen one — mirrors WorkoutsView.
        .sheet(item: $workoutDetail) { target in
            NavigationStack {
                WorkoutDetailView(row: target.row)
                    .environmentObject(repo)
            }
            #if os(iOS)
            .noopSheetPresentation(largeFirst: true)
            #else
            .frame(width: 620, height: 720)
            #endif
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showLiveSession) {
            LiveSessionView(onClose: { showLiveSession = false })
        }
        #else
        .sheet(isPresented: $showLiveSession) {
            LiveSessionView(onClose: { showLiveSession = false })
        }
        #endif
        // Honour a "Restore to Today" tap from the inbox: flip the matching dismissed flag back so the
        // card reappears (the inbox also clears the @AppStorage key directly, but this covers an
        // already-mounted Today). Cleared once handled.
        .onChangeCompat(of: updateStore.restoreRequest) { payload in
            guard let payload else { return }
            withAnimation(StrandMotion.interactive) { restoreTodayCard(payload) }
            updateStore.restoreRequest = nil
        }
    }

    /// Flip a Today info-card's dismissed flag back to false so it reappears (driven by the inbox's
    /// "Restore to Today"). Keyed on the card id stored in the update's `restorePayload`.
    private func restoreTodayCard(_ cardID: String) {
        switch cardID {
        case "scoresBuilding":      scoresBuildingDismissed = false
        case "newHere":             newHereDismissed = false
        case "calibratingBaseline": calibratingDismissed = false
        default:                    break
        }
    }

    /// Dismiss a Today info-card INTO the inbox: set its @AppStorage flag (so it stays gone) and post a
    /// `.dismissedCard` update carrying the card id so it can be restored.
    private func dismissTodayCard(id: String, title: String, message: String) {
        StrandHaptic.selection.play()
        switch id {
        case "scoresBuilding":      scoresBuildingDismissed = true
        case "newHere":             newHereDismissed = true
        case "calibratingBaseline": calibratingDismissed = true
        default:                    break
        }
        updateStore.post(UpdateItem(
            kind: .dismissedCard,
            title: title,
            message: message,
            restorePayload: id
        ))
    }

    /// A small top-trailing × for a Today info-card that has no built-in dismiss control (the shared
    /// `DataPendingNote`). Matches the "New here?" card's × styling.
    private func todayCardDismissButton(_ action: @escaping () -> Void) -> some View {
        Button { withAnimation(StrandMotion.interactive) { action() } } label: {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(StrandPalette.textTertiary)
                .padding(8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss to Updates")
    }

    // MARK: First-run scoring-guide card (one-time, dismissible)

    // MARK: Readiness, on-device training-readiness synthesis (HRV / resting-HR / load).

    /// S4: Readiness now lives behind the Charge-ring tap (in `chargeBreakdownSheet`), not as a standalone
    /// home-screen card. This wrapper is retained for the sheet's use: a titled header + the card body. A
    /// one-word readiness read (Push / Maintain / Rest, #205) stays on the hero so the home screen keeps a
    /// glanceable verdict. Hidden when there isn't enough history (the `.insufficient` level).
    @ViewBuilder
    private func readinessCard(_ r: ReadinessEngine.Readiness) -> some View {
        let headline = readinessHeadlineText(r.level)
        let summary = readinessSummaryText(r.level)
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            // When Readiness is anchored on the carried last-scored day (#543), the overline stamps its
            // date so the prior read isn't passed off as today's; otherwise the usual prompt.
            SectionHeader("Readiness",
                          overline: lastScoredRecoveryDay.map { "\(carriedCaption($0))" } ?? "Should you push today?")
            NoopCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Circle().fill(readinessColor(r.level)).frame(width: 10, height: 10)
                                .accessibilityHidden(true)
                            Text(headline).font(StrandFont.headline)
                                .foregroundStyle(StrandPalette.textPrimary)
                                .accessibilityLabel("Readiness: \(levelWord(r.level)). \(headline)")
                            Spacer()
                            if let acwr = r.acwr {
                                Text("load \(String(format: "%.2f", locale: AppLanguage.activeLocale, acwr))")
                                    .font(StrandFont.captionNumber)
                                    .foregroundStyle(StrandPalette.textTertiary)
                                    .help("Acute (7-day) vs chronic (28-day) training load. 0.8–1.3 is the sweet spot.")
                            }
                        }
                        // #1405: mark this as a DIFFERENT axis from the home Synthesis word (the Charge-%
                        // band). Stated where the two get compared, so "Primed" here vs "Steady" there
                        // doesn't read as one value contradicting itself. Keep parity with Kotlin.
                        Text("A training read, separate from your Charge score.")
                            .font(StrandFont.footnote)
                            .foregroundStyle(StrandPalette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(summary).font(StrandFont.subhead)
                            .foregroundStyle(StrandPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !r.signals.isEmpty {
                            Divider().overlay(StrandPalette.hairline)
                            ForEach(r.signals, id: \.key) { s in
                                let label = readinessSignalLabel(s.key)
                                let detail = readinessDetailText(s)
                                HStack(alignment: .top, spacing: 8) {
                                    // Glyph + colour (not colour alone) so the flag reads
                                    // for colour-blind users; hidden from VoiceOver since the
                                    // flag word is folded into the row's combined label below.
                                    Image(systemName: flagSymbol(s.flag))
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(flagColor(s.flag))
                                        .padding(.top, 4)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(label).font(StrandFont.caption)
                                            .foregroundStyle(StrandPalette.textSecondary)
                                        if let evidence = readinessEvidenceText(s.evidenceData) {
                                            Text(evidence).font(StrandFont.captionNumber)
                                                .foregroundStyle(StrandPalette.textTertiary)
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.8)
                                        }
                                    }
                                        .frame(width: 104, alignment: .leading)
                                    Text(detail).font(StrandFont.caption)
                                        .foregroundStyle(StrandPalette.textTertiary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(label), \(flagWord(s.flag)): \(detail)")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }

    // Word + glyph equivalents so the colour-coded severity isn't carried by hue
    // alone, read by VoiceOver and visible to colour-blind users.
    private func readinessHeadlineText(_ level: ReadinessEngine.Level) -> String {
        switch level {
        case .primed: return String(localized: "Primed")
        case .balanced: return String(localized: "Balanced")
        case .strained: return String(localized: "Strained")
        case .rundown: return String(localized: "Run down")
        case .insufficient: return String(localized: "Readiness")
        }
    }

    private func readinessSummaryText(_ level: ReadinessEngine.Level) -> String {
        switch level {
        case .primed:
            return String(localized: "Your signals are aligned and your load is supported. A harder session is well backed today.")
        case .balanced:
            return String(localized: "Nothing's flagging. Train to feel - your body's holding steady.")
        case .strained:
            return String(localized: "One of your signals is flagging. You can train, but keep it controlled and bank the recovery.")
        case .rundown:
            return String(localized: "Several signals are down at once. Treat today as recovery - easy movement, real sleep tonight.")
        case .insufficient:
            return String(localized: "A few more nights of data and your readiness read will sharpen.")
        }
    }

    private func readinessSignalLabel(_ key: String) -> String {
        switch key {
        case "hrv": return String(localized: "HRV")
        case "rhr": return String(localized: "Resting HR")
        case "respRate": return String(localized: "Respiratory rate")
        case "acwr": return String(localized: "Training load")
        case "monotony": return String(localized: "Training variety")
        default: return key
        }
    }

    private func readinessEvidenceText(_ evidence: ReadinessEngine.Evidence?) -> String? {
        guard let evidence else { return nil }
        switch evidence {
        case .metric(let value, let baseline, let unit, let decimals):
            let valueText = readinessNumber(value, decimals: decimals)
            let baselineText = readinessNumber(baseline, decimals: decimals)
            return String(localized: "\(valueText) vs \(baselineText) \(unit)")
        case .trainingLoad(let acute, let chronic):
            let acuteText = readinessNumber(acute, decimals: 1)
            let chronicText = readinessNumber(chronic, decimals: 1)
            return String(localized: "7d \(acuteText) / 28d \(chronicText)")
        case .monotony(let value):
            return String(localized: "monotony \(readinessNumber(value, decimals: 1))")
        }
    }

    private func readinessDetailText(_ signal: ReadinessEngine.Signal) -> String {
        if signal.key == "acwr", let evidence = signal.evidenceData,
           case .trainingLoad(let acute, let chronic) = evidence {
            let ratio = readinessNumber(chronic > 0 ? acute / chronic : 0, decimals: 2)
            switch signal.flag {
            case .good: return String(localized: "in the sweet spot (acute:chronic \(ratio))")
            case .bad: return String(localized: "spiking (acute:chronic \(ratio)) - higher injury risk")
            case .watch: return acute < chronic
                ? String(localized: "ramping down (acute:chronic \(ratio)) - room to build")
                : String(localized: "building fast (acute:chronic \(ratio)) - watch fatigue")
            case .neutral: return String(localized: "in the sweet spot (acute:chronic \(ratio))")
            }
        }
        switch (signal.key, signal.flag) {
        case ("hrv", .good): return String(localized: "above your baseline - well recovered")
        case ("hrv", .neutral), ("rhr", .neutral): return String(localized: "in your normal range")
        case ("hrv", .watch): return String(localized: "a touch below baseline")
        case ("hrv", .bad): return String(localized: "suppressed - a sign of autonomic fatigue")
        case ("rhr", .good): return String(localized: "at or below baseline")
        case ("rhr", .watch): return String(localized: "running a little high")
        case ("rhr", .bad): return String(localized: "elevated - overtraining or illness can do this")
        case ("respRate", .bad): return String(localized: "up vs baseline - sometimes an early sign of getting sick")
        case ("respRate", .watch): return String(localized: "slightly raised vs baseline")
        case ("monotony", _): return String(localized: "low - similar strain every day raises strain/illness risk")
        default: return String(localized: "in your normal range")
        }
    }

    private func readinessNumber(_ value: Double, decimals: Int) -> String {
        decimals == 0
            ? String(Int(value.rounded()))
            : String(format: "%.\(decimals)f", locale: AppLanguage.activeLocale, value)
    }

    private func levelWord(_ l: ReadinessEngine.Level) -> String {
        switch l {
        case .primed:       return String(localized: "Primed")
        case .balanced:     return String(localized: "Balanced")
        case .strained:     return String(localized: "Strained")
        case .rundown:      return String(localized: "Run down")
        case .insufficient: return String(localized: "Not enough data")
        }
    }

    private func flagWord(_ f: ReadinessEngine.Flag) -> String {
        switch f {
        case .good:    return String(localized: "Good")
        case .neutral: return String(localized: "Neutral")
        case .watch:   return String(localized: "Watch")
        case .bad:     return String(localized: "Alert")
        }
    }

    /// Colour-independent glyph so severity isn't conveyed by hue alone.
    private func flagSymbol(_ f: ReadinessEngine.Flag) -> String {
        switch f {
        case .good:    return "checkmark.circle.fill"
        case .neutral: return "minus.circle.fill"
        case .watch:   return "exclamationmark.circle.fill"
        case .bad:     return "exclamationmark.triangle.fill"
        }
    }

    private func readinessColor(_ l: ReadinessEngine.Level) -> Color {
        switch l {
        case .primed:       return StrandPalette.accent
        case .balanced:     return StrandPalette.statusPositive
        case .strained:     return StrandPalette.statusWarning
        case .rundown:      return StrandPalette.metricRose
        case .insufficient: return StrandPalette.textTertiary
        }
    }

    private func flagColor(_ f: ReadinessEngine.Flag) -> Color {
        switch f {
        case .good:    return StrandPalette.accent
        case .neutral: return StrandPalette.textTertiary
        case .watch:   return StrandPalette.statusWarning
        case .bad:     return StrandPalette.metricRose
        }
    }

    // MARK: (a) HERO, three ring scores (Charge / Effort / Rest) over a scenic backdrop,
    // then the green-tinted Synthesis coaching card. Bevel layout.

    @ViewBuilder
    private func todaySection(_ section: TodaySection) -> some View {
        switch section {
        case .hero:
            classicHeroSection
        case .liveSession:
            if liveSessionsBeta { liveSessionStartSection }
        case .synthesis:
            synthesisSection
        case .keyMetrics:
            metricsSection
        case .workouts:
            workoutsSection
        case .heartRate:
            heartRateTrendSection
        case .recoveryVitals:
            recoveryVitalsSection
        case .yourCards:
            yourCardsSection
        case .menstrualCycle:
            if selectedDayOffset == 0 { MenstrualCycleHomeCard() }
        case .journal:
            if selectedDayOffset == 0 { JournalReminderCard() }
        case .addedCards:
            hostedCardsSection
        }
    }

    private var classicHeroSection: some View {
        heroSection
            .padding(.vertical, NoopMetrics.space4)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: NoopMetrics.cardRadius, style: .continuous)
                    .fill(StrandPalette.surfaceBase.opacity(0.72))
            )
    }

    private var liveSessionStartSection: some View {
        Button { showLiveSession = true } label: {
            NoopCard(tint: StrandPalette.metricCyan) {
                HStack(spacing: NoopMetrics.space3) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(StrandFont.headline)
                        .foregroundStyle(StrandPalette.metricCyan)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: NoopMetrics.space1) {
                        Text("Start session")
                            .font(StrandFont.headline)
                            .foregroundStyle(StrandPalette.textPrimary)
                        Text("Silent strap coaching against today's Charge.")
                            .font(StrandFont.caption)
                            .foregroundStyle(StrandPalette.textSecondary)
                    }
                    Spacer(minLength: NoopMetrics.space2)
                    Text("BETA")
                        .strandOverline()
                    Image(systemName: "chevron.right")
                        .font(StrandFont.caption.weight(.semibold))
                        .foregroundStyle(StrandPalette.textTertiary)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Start a live session. Beta. Silent strap coaching against today's Charge.")
    }

    private var recoveryVitalsSection: some View {
        recoveryVitalsCard(displayDay)
    }

    @ViewBuilder
    private var heroSection: some View {
        let d = displayDay
        let score = d?.recovery
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            // Recording status now lives as a colour-coded light in the header icon row, not a full-width
            // banner sandwiched above the rings. The three clean rings lead the screen directly.
            scoreHeroRow(d: d, score: score)

            // #233: when THIS specific day's empty Charge is explained by the Deep-sleep HRV window
            // finding no deep-stage sleep, say so plainly instead of an unexplained blank ring. Checked
            // BEFORE the generic Component-2 note (and on every day, not just today): unlike an ordinary
            // "missing data" gap, here the exact cause and the fix are known, so a past day gets the same
            // honest explanation rather than the usual silent bare ring.
            // #1505 is checked BEFORE #233 because it is the stronger claim: when the night has no
            // scorable beats at all, the Deep-window note would name a window that was never reached and
            // send the wearer to a setting that cannot help.
            if chargeLegacyRRGap {
                ChargeLegacyRRGapNote()
            } else if chargeDeepWindowGap {
                chargeDeepWindowGapNote
            } else if selectedDayOffset == 0 && !chargeScoreState.isCalibrating {
                // Component 2, when Charge has no real today value, an explained state with its detail +
                // next step replaces a bare blank, sitting directly under the rings. The CALIBRATING case is
                // already richly explained by the data-confidence pill + calibration Synthesis card + the ring
                // overlay below, so the note shows for the two states the existing UI doesn't spell out a next
                // step for, "Last night · <date>" (carry-over) and "Needs the strap", keeping the hero from
                // saying "calibrating" twice in two phrasings. `.scored` renders nothing (the ring has the
                // value). TODAY-only: the "No data for today" copy would be wrong on a navigated past day, and
                // a past day with no score is missing data the user can't act on now, so it keeps a bare ring.
                explainedScoreNote(chargeScoreState)
            }

            // A4 , while the Charge baseline is still building, a clear "N nights to go" countdown +
            // "more overnight wear to unlock your Charge baseline" sits under the rings, in place of an
            // empty/zero Charge. Uses the EXISTING calibrating-nights value (no recompute) and only on
            // TODAY (a past day with no Charge is missing data, not mid-calibration).
            // #827: this repeats nightly through the calibration window, so it's dismissible into the inbox
            // (restorable) instead of nagging a returning user every day. Hidden once dismissed.
            if selectedDayOffset == 0, !calibratingDismissed, let banked = recoveryCalibration {
                chargeCalibrationCountdown(banked: banked)
                    // A small × tucks the calibration note into the Updates inbox (restorable from there).
                    .overlay(alignment: .topTrailing) {
                        todayCardDismissButton {
                            dismissTodayCard(
                                id: "calibratingBaseline",
                                title: String(localized: "Building your baseline"),
                                message: String(localized: "Charge, Effort and Rest become personal after a few nights of wear.")
                            )
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
    }

    /// #1505: whether the SELECTED day's empty Charge is explained by the WHOOP 5 unit policy having no
    /// scorable beats for that night. Reads two device-level facts loaded once (`whoop5StrictRR`,
    /// `firstScorableRRDay`) plus fields `displayDay` already carries; the judgement itself is the pure
    /// `Whoop5RR.legacyUnscorableNight`, shared byte for byte with Android.
    private var chargeLegacyRRGap: Bool {
        guard let d = displayDay, d.recovery == nil else { return false }
        return Whoop5RR.legacyUnscorableNight(strictWhoop5: whoop5StrictRR, day: d.day,
                                              firstRecordedDay: firstRecordedRRDay,
                                              firstScorableDay: firstScorableRRDay,
                                              avgHrv: d.avgHrv, totalSleepMin: d.totalSleepMin)
    }

    /// #233: whether the SELECTED day's empty Charge is explained by the Deep-sleep HRV window finding no
    /// deep-stage sleep that night (see `ChargeBreakdownFormat.chargeDeepWindowGap`). Reads only fields
    /// `displayDay` already carries (`avgHrv`, `deepMin`) — no recompute, no new analytics.
    private var chargeDeepWindowGap: Bool {
        guard let d = displayDay, d.recovery == nil else { return false }
        return ChargeBreakdownFormat.chargeDeepWindowGap(hrvWindow: hrvWindow, avgHrv: d.avgHrv, deepMin: d.deepMin)
    }

    /// #233: the Deep-sleep HRV-window gap note, shown instead of a bare "-" when this specific day's
    /// Charge is empty because the Deep window found no deep-stage sleep. Distinct from the generic
    /// calibrating/needs-strap states because here the exact cause and fix are known, so it says so, on
    /// today AND a navigated past day alike.
    private var chargeDeepWindowGapNote: some View {
        NoopCard(padding: 14, tint: StrandPalette.chargeColor) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(StrandPalette.chargeColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(ChargeBreakdownFormat.chargeDeepWindowGapTitle)
                        .font(StrandFont.headline)
                        .foregroundStyle(StrandPalette.textPrimary)
                    Text(ChargeBreakdownFormat.chargeDeepWindowGapDetail)
                        .font(StrandFont.subhead)
                        .foregroundStyle(StrandPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ChargeBreakdownFormat.chargeDeepWindowGapAccessibility)
    }

    /// A4 , the Charge calibrating countdown callout. `banked` is the existing `recoveryCalibration`
    /// (nights gathered so far); the nights-to-go and progress copy come from the pure
    /// `ChargeBreakdownFormat` helpers so they read identically here and in tests. Near-black Charge card,
    /// slate confidence tier, no fabricated number.
    @ViewBuilder
    private func chargeCalibrationCountdown(banked: Int) -> some View {
        let remaining = max(1, Baselines.minNightsSeed - banked)
        let countdown = ChargeBreakdownFormat.calibrationCountdown(nightsRemaining: remaining)
        let unlock = ChargeBreakdownFormat.calibrationUnlockCopy(scoreName: String(localized: "Charge"))
        let progress = ChargeBreakdownFormat.calibrationProgress(banked: banked, seed: Baselines.minNightsSeed)
        NoopCard(padding: 14, tint: StrandPalette.chargeColor) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "gauge.with.dots.needle.bottom.50percent")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(StrandPalette.chargeColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(countdown)
                            .font(StrandFont.headline)
                            .foregroundStyle(StrandPalette.textPrimary)
                        Spacer(minLength: 0)
                        ConfidenceTierChip(confidence: .calibrating)
                    }
                    Text(unlock)
                        .font(StrandFont.subhead)
                        .foregroundStyle(StrandPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(progress)
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.textTertiary)
                    // #731: when the countdown restarted because the user tapped "Recalibrate baseline",
                    // say so — otherwise the natural response to a fresh countdown is to tap it again,
                    // which resets it once more. nil (and no line) for anyone who never recalibrated.
                    if let restarted = ChargeBreakdownFormat.currentCalibrationRestartCause() {
                        Text(restarted)
                            .font(StrandFont.footnote)
                            .foregroundStyle(StrandPalette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Charge baseline calibrating. \(countdown), \(unlock). \(progress).")
    }

    // MARK: A1/S4 Charge breakdown sheet (the Charge-ring tap target)

    /// The sheet opened by tapping the Today hero Charge ring (A1). Its body builds LAZILY here (#819 lag),
    /// reading the drivers/confidence DERIVED from the same `displayDay` the ring shows (never a second
    /// store read). A scored night shows the existing `ChargeBreakdownSection` (the A3 confidence dot + tier
    /// ride in its header) plus the folded Readiness card (S4); a calibrating night (empty drivers) shows
    /// the EXISTING `chargeCalibrationCountdown` instead, so it never opens to a blank breakdown.
    @ViewBuilder
    private var chargeBreakdownSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: NoopMetrics.sectionGap) {
                    // One chargeBreakdown() call per sheet body eval: drivers + confidence share the same
                    // baseline folds (see chargeBreakdown's PERF note).
                    let breakdown = chargeBreakdown()
                    if let breakdown, !breakdown.drivers.isEmpty {
                        NoopCard(padding: 18, tint: StrandPalette.chargeColor) {
                            ChargeBreakdownSection(drivers: breakdown.drivers,
                                                   confidence: breakdown.confidence,
                                                   skinTempRel: chargeSkinTempRel)
                        }
                    } else {
                        // #1505 / #233: a night whose beats predate transport labelling, and a night with no
                        // deep sleep under the Deep HRV window, both have a known specific cause, so each
                        // taps through to its own explanation rather than the generic empty note. Same
                        // precedence as the note above the rings: no scorable beats outranks no deep sleep.
                        if chargeLegacyRRGap {
                            ChargeLegacyRRGapNote()
                        } else if chargeDeepWindowGap {
                            chargeDeepWindowGapNote
                        } else if let banked = recoveryCalibration {
                            // A calibrating / cold-start night has no contributions to attribute: tap through
                            // to the honest countdown rather than an empty breakdown.
                            chargeCalibrationCountdown(banked: banked)
                        } else {
                            chargeBreakdownEmptyNote
                        }
                    }
                    // S4: the SEPARATE Readiness block now lives here, behind the Charge-ring tap, instead of
                    // a full-width card on the home screen (a one-word read stays on the hero, #205).
                    readinessSheetBody

                    // UX differentiation: everything above is what shaped YOUR Charge today; this opens the
                    // general METHOD behind the score, so the two are clearly separated, not conflated. It
                    // pushes within this sheet's own NavigationStack, so there is no second modal to manage.
                    NavigationLink {
                        ScoringGuideView(initialSection: .charge, onClose: { showChargeBreakdown = false })
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "function")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(StrandPalette.chargeColor)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("How Charge is calculated")
                                    .font(StrandFont.subhead).foregroundStyle(StrandPalette.textPrimary)
                                Text("The method behind the score, not today's values.")
                                    .font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(StrandPalette.textTertiary)
                        }
                        .padding(14)
                        .background(NoopPanelSurface(cornerRadius: 14))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("How Charge is calculated. The method behind the score.")
                }
                .padding(NoopMetrics.screenPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            #if os(iOS)
            // #697/#horizontal-swipe parity, see ScreenScaffold.
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            #endif
            .background(StrandPalette.surfaceBase.ignoresSafeArea())
            .navigationTitle("What shaped your Charge")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showChargeBreakdown = false }
                        .foregroundStyle(StrandPalette.accent)
                }
                #else
                ToolbarItem {
                    Button("Done") { showChargeBreakdown = false }
                        .foregroundStyle(StrandPalette.accent)
                }
                #endif
            }
        }
    }

    /// The honest fallback when the Charge ring is tapped but there is no value AND no running calibration
    /// (a navigated past day with no score, or a fresh strap with nothing banked), never a blank sheet.
    private var chargeBreakdownEmptyNote: some View {
        NoopCard(padding: 18, tint: StrandPalette.chargeColor) {
            VStack(alignment: .leading, spacing: NoopMetrics.space2) {
                Text("No Charge breakdown yet")
                    .font(StrandFont.headline)
                    .foregroundStyle(StrandPalette.textPrimary)
                Text(Self.needsStrapCaption)
                    .font(StrandFont.subhead)
                    .foregroundStyle(StrandPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// S4: the Readiness card folded into the breakdown sheet. Same content as the old standalone
    /// `readinessSection`, just hosted here behind the Charge-ring tap. Hidden when there isn't enough
    /// history (the `.insufficient` level), matching the old card's own hide.
    @ViewBuilder
    private var readinessSheetBody: some View {
        let r = readiness
        if r.level != .insufficient {
            readinessCard(r)
        }
    }

    /// Design Reset: the greeting + gold Synthesis read-out + vitals, lifted OUT of the hero so Today
    /// reads rings -> Heart rate -> Your cards (the flat mockup order). Same content + behaviour, it just
    /// sits below the HR card and the pinned cards now instead of crowding directly under the rings.
    @ViewBuilder
    private var synthesisSection: some View {
        let d = displayDay
        let score = d?.recovery
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(greetingWord)
                    .font(StrandFont.subhead)
                    .foregroundStyle(StrandPalette.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                // S4 (#205): the one-word readiness read kept on the hero now the full Readiness card folded
                // into the Charge-ring tap. Push / Maintain / Rest, derived from the existing Readiness
                // level; hidden when there isn't enough history (nil word). Sits beside the confidence pill.
                if let word = Self.readinessWord(readiness.level) {
                    readinessHeroPill(word)
                }
                recoveryStatePill(score: score)
                    .layoutPriority(1)
            }
            .accessibilityElement(children: .combine)

            // S4: the Synthesis card collapses to a single one-liner that EXPANDS on tap. Default collapsed
            // so the home screen stays tight; the live content (#506) is unchanged, only the chrome folds.
            // The headline (synthesisCardStatus / the calibration status / the DEBUG frame) stays visible in
            // both states, so a glance still reads today's verdict; the detail body reveals on tap.
            synthesisCollapsible(d: d, score: score)

            if let note = effortZeroNote {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.effortColor)
                    Text(note)
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 2)
                .accessibilityElement(children: .combine)
            }

        }
    }

    /// S4: the Synthesis card, collapsed to a one-liner that expands on tap. Collapsed: the category +
    /// status headline + a chevron. Expanded: the FULL `InsightCard` (status + detail), the existing locked
    /// component, unchanged. The headline is the SAME `synthesisCardStatus` / calibration / DEBUG-frame copy
    /// in both states (#506 content untouched), so only the chrome folds, never the read.
    /// Plain (non-ViewBuilder) resolver for the Synthesis headline + detail. Kept OUT of the @ViewBuilder
    /// body below because an if/else of assignments inside a ViewBuilder is read as a Void "view" and fails
    /// to compile. The copy is identical in the collapsed and expanded states (#506 content untouched).
    private func synthesisCopy(d: DailyMetric?, score: Double?) -> (status: LocalizedStringKey, detail: LocalizedStringKey) {
        #if DEBUG
        if let f = DemoDayHarness.active {
            return ("\(f.synthHeadline)", "\(f.synthBody)")
        }
        #endif
        return (calibrationStatus ?? "\(synthesisCardStatus(d, score: score))",
                calibrationDetail ?? "\(synthesisCardDetail(d, score: score))")
    }

    @ViewBuilder
    private func synthesisCollapsible(d: DailyMetric?, score: Double?) -> some View {
        // Resolve the headline + detail once so the collapsed line and the expanded card never disagree.
        let copy = synthesisCopy(d: d, score: score)
        let status = copy.status
        let detail = copy.detail

        if synthesisExpanded {
            // Expanded: the full locked InsightCard, then a tap target to collapse it again.
            Button {
                withAnimation(StrandMotion.interactive) { synthesisExpanded = false }
            } label: {
                InsightCard(
                    category: "Synthesis",
                    status: status,
                    detail: detail,
                    statusColor: StrandPalette.textPrimary,
                    tint: StrandPalette.chargeColor
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Synthesis. \(status)")
            .accessibilityHint("Collapse")
        } else {
            // Collapsed: a one-liner with the category overline, the status headline and a down-chevron.
            Button {
                withAnimation(StrandMotion.interactive) { synthesisExpanded = true }
            } label: {
                NoopCard(tint: StrandPalette.chargeColor) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Synthesis").strandOverline()
                            Text(status)
                                .font(StrandFont.headline)
                                .foregroundStyle(StrandPalette.textPrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(StrandPalette.textTertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Synthesis. \(status)")
            .accessibilityHint("Expand for the full read")
        }
    }

    /// S4 (#205): the one-word readiness pill on the hero (Push / Maintain / Rest). A small tinted capsule
    /// matching the score-pill chrome, coloured by the readiness level. Tapping it opens the Charge
    /// breakdown sheet, where the FULL Readiness card now lives, so the glanceable word still leads to the
    /// detail it summarises.
    private func readinessHeroPill(_ word: String) -> some View {
        Button {
            showChargeBreakdown = true
        } label: {
            Text(word)
                .font(StrandFont.overline)
                .tracking(StrandFont.overlineTracking)
                .foregroundStyle(readinessColor(readiness.level))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule(style: .continuous).fill(readinessColor(readiness.level).opacity(0.12)))
                .overlay(Capsule(style: .continuous).stroke(readinessColor(readiness.level).opacity(0.32), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Readiness: \(word)")
        .accessibilityHint("See your full readiness")
    }

    // MARK: - Your cards (#582 / Design Reset)

    /// The user-customisable "Your cards" dashboard (WHOOP "My Dashboard"). Surfaces a persisted, reorderable
    /// selection of metric cards on the home screen as flat WHOOP metric rows, each opens its detail screen,
    /// the original three (Stress / Fitness age / Vitality) keep their destinations. A blue "CUSTOMISE" link on
    /// the header opens a local toggle/reorder sheet. TODAY only. A card with no value yet renders ", " rather
    /// than vanishing, so the section is stable; it's hidden only when the user has no cards selected at all.
    @ViewBuilder
    private var yourCardsSection: some View {
        if selectedDayOffset == 0 && !enabledDashboardCards.isEmpty {
            VStack(alignment: .leading, spacing: NoopMetrics.gap) {
                // Section header: the "Your cards" label + a right-aligned BLUE "CUSTOMISE" action link (the
                // WHOOP "My Dashboard" ✎ affordance). Opens a local sheet, no new nav destination.
                HStack(alignment: .firstTextBaseline) {
                    Text("Your cards").strandOverline()
                    Spacer(minLength: 8)
                    Button {
                        customizationDestination = .yourCards
                    } label: {
                        Label(String(localized: "Edit").uppercased(), systemImage: "slider.horizontal.3")   // #492/#563: unified "EDIT"
                            .font(StrandFont.overline)
                            .tracking(StrandFont.overlineTracking)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(StrandPalette.accent)
                    .accessibilityLabel("Customise your cards")
                    .help("Choose which cards show and reorder them")
                }
                ForEach(enabledDashboardCards) { card in
                    dashboardCardRow(card)
                }
            }
        }
    }

    /// #today-hosted-cards: the Trends/Sleep cards the user hosted in Today, in arranged order. Each is the
    /// SAME view its home tab renders, carrying its own header, so this section adds none. Renders nothing
    /// until the user hosts a card (opt-in). TODAY only. Twin of the LiquidTodayView `hostedCardsSection`.
    @ViewBuilder
    private var hostedCardsSection: some View {
        let cards = HostedCardPrefs.decodeEnabled(hostedCardsRaw)
        if selectedDayOffset == 0 && !cards.isEmpty {
            VStack(alignment: .leading, spacing: NoopMetrics.sectionGap) {
                ForEach(cards) { card in
                    if let route = card.route {
                        NavigationLink(value: route) { hostedCard(for: card) }
                            .buttonStyle(.plain)
                    } else {
                        hostedCard(for: card)
                    }
                }
            }
        }
    }

    /// Dispatch a hosted card id to its native view (mirror, not a copy). P0 hosts only Sleep marks.
    @ViewBuilder
    private func hostedCard(for card: HostedCard) -> some View {
        switch card {
        case .sleepMarks: SleepMarkCard()
        case .trendHRV, .trendRestingHR, .trendEffort:
            // The Trends charts, drawn by the tab's own ChartCard + TrendChart from the SAME resolved
            // points. `HostedTrendData` walks the `days` already in hand, so unlike the sleep model and
            // the stress curve there is no read behind these and nothing to gate.
            HostedTrendCard(card: card, days: repo.days, effortScale: effortScale)
        case .stressToday:
            // READ-ONLY, like `stages`: the Stress tab keeps the interactive timeline and this mirrors
            // only the display. `DaytimeLoadLine` is the tab's OWN line, so the host cannot drift into
            // a second drawing of the same day.
            NoopCard(tint: StressRamp.calm) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Stress through the day").strandOverline()