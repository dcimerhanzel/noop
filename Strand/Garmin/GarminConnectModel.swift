import Foundation
import Combine
import WhoopStore
#if os(iOS)
import UIKit
#endif

/// ViewModel driving the Garmin Connect card on `DataSourcesView`.
/// User-initiated foreground sign-in & sync: pulls sleep, HRV, resting HR, all-day HR, steps,
/// SpO2, respiration, and workouts directly from Garmin Connect into `WhoopStore` under
/// `deviceId = "garmin-api"` so NOOP's Charge / Effort / Rest engine scores them on-device.
@MainActor
final class GarminConnectModel: ObservableObject {
    @Published var isConnected: Bool = false
    @Published var busy: Bool = false
    @Published var statusText: String?
    @Published var statusIsError: Bool = false
    @Published var progressText: String?
    @Published var daysToSync: Int = 30
    @Published var pendingMFA: Bool = false

    private let tokenStore = GarminTokenStore()
    private let sso = GarminSSOClient()
    private var mfaChallenge: GarminMFAChallenge?

    init() {
        self.isConnected = tokenStore.load() != nil
    }

    /// Sign in with Garmin Connect email & password, then immediately run a sync.
    func signInAndSync(email: String, password: String, repo: Repository) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else {
            fail("Enter your Garmin Connect email and password.")
            return
        }
        guard !busy else { return }
        setBusy(true)
        statusText = nil
        statusIsError = false
        progressText = "Signing in to Garmin Connect…"

        Task {
            do {
                switch try await sso.beginSignIn(email: trimmedEmail, password: password) {
                case .signedIn(let tokens):
                    try tokenStore.save(tokens)
                    isConnected = true
                    pendingMFA = false
                    mfaChallenge = nil
                    await runSync(repo: repo)
                case .mfaRequired(let challenge):
                    mfaChallenge = challenge
                    pendingMFA = true
                    progressText = nil
                    statusText = GarminError.mfaRequired.localizedDescription
                    statusIsError = false
                    setBusy(false)
                }
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    /// Finish a pending MFA sign-in with the verification code, then sync.
    func submitMFA(code: String, repo: Repository) {
        guard let challenge = mfaChallenge else { return }
        guard !busy else { return }
        setBusy(true)
        statusText = nil
        statusIsError = false
        progressText = "Verifying code…"

        Task {
            do {
                let tokens = try await sso.completeMFA(code: code, challenge: challenge)
                try tokenStore.save(tokens)
                isConnected = true
                pendingMFA = false
                mfaChallenge = nil
                await runSync(repo: repo)
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    /// Import a pasted `garth` OAuth1 token JSON bundle, then sync.
    func importTokenBundle(_ rawJSON: String, repo: Repository) {
        guard !busy else { return }
        setBusy(true)
        statusText = nil
        statusIsError = false
        progressText = "Validating Garmin token…"

        Task {
            do {
                let tokens = try await sso.importTokenJSON(rawJSON)
                try tokenStore.save(tokens)
                isConnected = true
                pendingMFA = false
                mfaChallenge = nil
                await runSync(repo: repo)
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    /// Trigger a foreground sync using the already-stored Garmin Connect tokens.
    func syncNow(repo: Repository) {
        guard isConnected, !busy else { return }
        setBusy(true)
        statusText = nil
        statusIsError = false
        Task { await runSync(repo: repo) }
    }

    /// Wipe stored Garmin Connect tokens and local `garmin-api` rows, and archive the device row.
    func disconnect(repo: Repository) {
        guard !busy else { return }
        setBusy(true)
        tokenStore.clear()
        mfaChallenge = nil
        pendingMFA = false

        Task {
            if let store = await repo.storeHandle() {
                do {
                    try await store.deleteAllData(deviceId: GarminSyncWriter.deviceId)
                    try DeviceRegistryStore(dbQueue: store.registryWriter).archive(GarminSyncWriter.deviceId)
                    statusText = "Disconnected from Garmin Connect."
                    statusIsError = false
                } catch {
                    statusText = "Disconnected, but couldn't clear all local Garmin data: \(error.localizedDescription)"
                    statusIsError = true
                }
                await repo.refresh()
            } else {
                statusText = "Disconnected from Garmin Connect."
                statusIsError = false
            }
            isConnected = false
            progressText = nil
            setBusy(false)
        }
    }

    // MARK: - Private

    private func runSync(repo: Repository) async {
        guard let store = await repo.storeHandle() else {
            fail("Could not open local store.")
            return
        }
        let client = GarminAPIClient(tokenStore: tokenStore, sso: sso)
        let coord = GarminSyncCoordinator(fetcher: client, store: store)
        do {
            let summary = try await coord.sync(daysBack: daysToSync) { [weak self] prog in
                Task { @MainActor in
                    self?.progressText = "Syncing Garmin (\(prog.completed)/\(prog.total)): \(prog.stage)"
                }
            }
            await repo.refresh()
            progressText = nil
            statusIsError = false
            statusText = "Synced \(summary.days) days, \(summary.sleeps) nights, \(summary.workouts) workouts, \(summary.hrSamples) HR samples."
            setBusy(false)
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func fail(_ message: String) {
        progressText = nil
        statusText = message
        statusIsError = true
        setBusy(false)
    }

    private func setBusy(_ b: Bool) {
        busy = b
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = b
        #endif
    }
}
