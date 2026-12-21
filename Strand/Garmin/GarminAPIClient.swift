import Foundation

/// Abstracts Garmin Connect REST calls so `GarminSyncCoordinator` is unit-testable without live network.
protocol GarminPageFetching: Sendable {
    func fetchDisplayName() async throws -> String
    func fetchDailySummary(displayName: String, day: String) async throws -> Data?
    func fetchDailySleep(displayName: String, day: String) async throws -> Data?
    func fetchDailyHeartRate(displayName: String, day: String) async throws -> Data?
    func fetchHRV(startDay: String, endDay: String) async throws -> Data?
    func fetchActivities(startDay: String, endDay: String, limit: Int) async throws -> Data?
}

/// Authenticated Garmin Connect REST client against `https://connectapi.garmin.com`.
final class GarminAPIClient: GarminPageFetching, @unchecked Sendable {
    private let tokenStore: GarminTokenStore
    private let sso: GarminSSOClient
    private let session: URLSession
    private static let apiBase = "https://connectapi.garmin.com"
    private static let userAgent = "GCM-iOS-5.7.2.1"

    init(tokenStore: GarminTokenStore, sso: GarminSSOClient) {
        self.tokenStore = tokenStore
        self.sso = sso
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: cfg)
    }

    func fetchDisplayName() async throws -> String {
        if let existing = tokenStore.load()?.displayName, !existing.isEmpty {
            return existing
        }
        guard let data = try await get("/userprofile-service/socialProfile"),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let name = (obj["displayName"] as? String) ?? (obj["userName"] as? String),
              !name.isEmpty else {
            throw GarminError.tokenExchangeFailed("Could not read Garmin profile displayName.")
        }
        if var toks = tokenStore.load() {
            toks.displayName = name
            try? tokenStore.save(toks)
        }
        return name
    }

    func fetchDailySummary(displayName: String, day: String) async throws -> Data? {
        let enc = GarminOAuth1Signer.rfc3986Encode(displayName)
        return try await get("/usersummary-service/usersummary/daily/\(enc)?calendarDate=\(day)")
    }

    func fetchDailySleep(displayName: String, day: String) async throws -> Data? {
        let enc = GarminOAuth1Signer.rfc3986Encode(displayName)
        return try await get("/wellness-service/wellness/dailySleepData/\(enc)?date=\(day)&nonSleepBufferMinutes=60")
    }

    func fetchDailyHeartRate(displayName: String, day: String) async throws -> Data? {
        let enc = GarminOAuth1Signer.rfc3986Encode(displayName)
        return try await get("/wellness-service/wellness/dailyHeartRate/\(enc)?date=\(day)")
    }

    func fetchHRV(startDay: String, endDay: String) async throws -> Data? {
        return try await get("/hrv-service/hrv/daily/\(startDay)/\(endDay)")
    }

    func fetchActivities(startDay: String, endDay: String, limit: Int) async throws -> Data? {
        return try await get("/activitylist-service/activities/search/activities?start=0&limit=\(limit)&startDate=\(startDay)&endDate=\(endDay)")
    }

    // MARK: - Authenticated GET with automatic OAuth2 refresh

    private func get(_ path: String, retrying: Bool = false) async throws -> Data? {
        guard var tokens = tokenStore.load() else { throw GarminError.notConnected }
        if tokens.isAccessTokenExpired {
            tokens = try await sso.refreshOAuth2(from: tokens)
            try tokenStore.save(tokens)
        }
        guard let url = URL(string: Self.apiBase + path) else {
            throw GarminError.network("Invalid Garmin API path")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw GarminError.network(error.localizedDescription)
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 && !retrying {
            let refreshed = try await sso.refreshOAuth2(from: tokens)
            try tokenStore.save(refreshed)
            return try await get(path, retrying: true)
        }
        // 204 / 404 simply means no data recorded for that day or endpoint.
        if code == 204 || code == 404 { return nil }
        guard (200..<300).contains(code) else {
            throw GarminError.http(code, "")
        }
        return data
    }
}
