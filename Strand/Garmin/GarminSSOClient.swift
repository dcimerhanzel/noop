import Foundation

/// Pending MFA challenge state returned by `GarminSSOClient.beginSignIn`.
struct GarminMFAChallenge: Sendable {
    let csrfToken: String
    let signinParams: String
}

/// Outcome of `GarminSSOClient.beginSignIn`.
enum GarminSignInOutcome: Sendable {
    case signedIn(GarminTokens)
    case mfaRequired(GarminMFAChallenge)
}

/// Implements Garmin Connect's SSO + OAuth1 + OAuth2 mobile token exchange (the standard open-source
/// `garth` flow), plus OAuth1 → OAuth2 refresh and manual token JSON import.
final class GarminSSOClient: @unchecked Sendable {
    private let session: URLSession
    private var cachedConsumer: GarminOAuth1Signer.Consumer?

    private static let ssoBase = "https://sso.garmin.com/sso"
    private static let embedURL = "https://sso.garmin.com/sso/embed"
    private static let oauthPreauthURL = "https://connectapi.garmin.com/oauth-service/oauth/preauthorized"
    private static let oauthExchangeURL = "https://connectapi.garmin.com/oauth-service/oauth/exchange/user/2.0"
    private static let consumerURL = "https://thegarth.s3.amazonaws.com/oauth_consumer.json"
    private static let mobileUserAgent = "com.garmin.android.apps.connectmobile"

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.httpCookieStorage = HTTPCookieStorage()
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
    }

    /// Start Garmin Connect sign-in with email & password. Returns either `GarminTokens` or an
    /// `mfaRequired` challenge to complete with `completeMFA(code:challenge:)`.
    func beginSignIn(email: String, password: String) async throws -> GarminSignInOutcome {
        let embedQuery = "id=gauth-widget&embedWidget=true&gauthHost=\(Self.ssoBase)"
        let signinParams = embedQuery + "&service=\(Self.embedURL)&source=\(Self.embedURL)&redirectAfterAccountLoginUrl=\(Self.embedURL)&redirectAfterAccountCreationUrl=\(Self.embedURL)"

        // 1. Prime SSO cookies.
        _ = try await request(url: "\(Self.embedURL)?\(embedQuery)", method: "GET", referer: nil, formBody: nil)

        // 2. Fetch sign-in page and extract CSRF token.
        let signinURL = "\(Self.ssoBase)/signin?\(signinParams)"
        let pageHTML = try await request(url: signinURL, method: "GET", referer: Self.embedURL, formBody: nil)
        guard let csrf = extractCSRF(from: pageHTML) else { throw GarminError.csrfMissing }

        // 3. Submit credentials.
        let respHTML = try await request(
            url: signinURL, method: "POST", referer: signinURL,
            formBody: [
                "username": email,
                "password": password,
                "embed": "true",
                "_csrf": csrf,
            ]
        )

        return try await handleSSOResponse(respHTML, signinParams: signinParams)
    }

    /// Complete a pending MFA challenge with the 6-digit verification code.
    func completeMFA(code: String, challenge: GarminMFAChallenge) async throws -> GarminTokens {
        let mfaURL = "\(Self.ssoBase)/verifyMFA/loginEnterMfaCode?\(challenge.signinParams)"
        let respHTML = try await request(
            url: mfaURL, method: "POST", referer: mfaURL,
            formBody: [
                "mfa-code": code.trimmingCharacters(in: .whitespacesAndNewlines),
                "embed": "true",
                "_csrf": challenge.csrfToken,
                "fromPage": "setupEnterMfaCode",
            ]
        )
        switch try await handleSSOResponse(respHTML, signinParams: challenge.signinParams) {
        case .signedIn(let tokens): return tokens
        case .mfaRequired: throw GarminError.invalidCredentials
        }
    }

    /// Refresh an expired OAuth2 Bearer token using the long-lived OAuth1 token + secret.
    func refreshOAuth2(from tokens: GarminTokens) async throws -> GarminTokens {
        let consumer = try await loadConsumer()
        let (access, expiresIn) = try await exchangeOAuth1ForOAuth2(
            consumer: consumer,
            oauth1Token: tokens.oauth1Token,
            oauth1Secret: tokens.oauth1Secret
        )
        return GarminTokens(
            oauth1Token: tokens.oauth1Token,
            oauth1Secret: tokens.oauth1Secret,
            accessToken: access,
            expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn)),
            displayName: tokens.displayName
        )
    }

    /// Parse a pasted JSON token bundle (e.g. from `garth`'s `oauth1_token.json` or combined JSON)
    /// and immediately exchange OAuth1 → fresh OAuth2 Bearer token.
    func importTokenJSON(_ rawJSON: String) async throws -> GarminTokens {
        guard let data = rawJSON.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw GarminError.invalidTokenImport("Expected a JSON object.")
        }
        guard let o1Token = (obj["oauth_token"] as? String) ?? (obj["oauth1_token"] as? String),
              let o1Secret = (obj["oauth_token_secret"] as? String) ?? (obj["oauth1_token_secret"] as? String),
              !o1Token.isEmpty, !o1Secret.isEmpty else {
            throw GarminError.invalidTokenImport("Missing oauth_token / oauth_token_secret.")
        }
        let seed = GarminTokens(
            oauth1Token: o1Token,
            oauth1Secret: o1Secret,
            accessToken: (obj["access_token"] as? String) ?? "",
            expiresAt: .distantPast,
            displayName: obj["display_name"] as? String
        )
        return try await refreshOAuth2(from: seed)
    }

    // MARK: - Private SSO + OAuth exchange

    private func handleSSOResponse(_ html: String, signinParams: String) async throws -> GarminSignInOutcome {
        let title = extractTitle(from: html) ?? ""
        if title.localizedCaseInsensitiveContains("MFA") {
            guard let csrf = extractCSRF(from: html) else { throw GarminError.csrfMissing }
            return .mfaRequired(GarminMFAChallenge(csrfToken: csrf, signinParams: signinParams))
        }
        if let ticket = extractTicket(from: html) {
            let consumer = try await loadConsumer()
            let (o1Token, o1Secret) = try await exchangeTicketForOAuth1(consumer: consumer, ticket: ticket)
            let (access, expiresIn) = try await exchangeOAuth1ForOAuth2(
                consumer: consumer, oauth1Token: o1Token, oauth1Secret: o1Secret
            )
            let tokens = GarminTokens(
                oauth1Token: o1Token,
                oauth1Secret: o1Secret,
                accessToken: access,
                expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn)),
                displayName: nil
            )
            return .signedIn(tokens)
        }
        if html.localizedCaseInsensitiveContains("locked") || html.localizedCaseInsensitiveContains("invalid") || title.localizedCaseInsensitiveContains("Sign In") {
            throw GarminError.invalidCredentials
        }
        throw GarminError.ticketMissing
    }

    private func loadConsumer() async throws -> GarminOAuth1Signer.Consumer {
        if let cached = cachedConsumer { return cached }
        guard let url = URL(string: Self.consumerURL) else {
            throw GarminError.tokenExchangeFailed("Bad consumer URL")
        }
        let (data, resp) = try await session.data(from: url)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw GarminError.tokenExchangeFailed("Consumer fetch HTTP \(code)")
        }
        let consumer = try JSONDecoder().decode(GarminOAuth1Signer.Consumer.self, from: data)
        cachedConsumer = consumer
        return consumer
    }

    private func exchangeTicketForOAuth1(consumer: GarminOAuth1Signer.Consumer, ticket: String)
        async throws -> (String, String)
    {
        var comps = URLComponents(string: Self.oauthPreauthURL)!
        comps.queryItems = [
            URLQueryItem(name: "ticket", value: ticket),
            URLQueryItem(name: "login-url", value: Self.embedURL),
            URLQueryItem(name: "accepts-mfa-tokens", value: "true"),
        ]
        guard let url = comps.url else { throw GarminError.tokenExchangeFailed("Bad preauth URL") }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(Self.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(GarminOAuth1Signer.authorizationHeader(method: "GET", url: url, consumer: consumer),
                     forHTTPHeaderField: "Authorization")

        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(data: data, encoding: .utf8) ?? ""
        guard code == 200 else {
            throw GarminError.tokenExchangeFailed("OAuth1 HTTP \(code)")
        }
        let parsed = parseFormPairs(body)
        guard let tok = parsed["oauth_token"], let sec = parsed["oauth_token_secret"] else {
            throw GarminError.tokenExchangeFailed("Missing oauth_token in preauthorized response")
        }
        return (tok, sec)
    }

    private func exchangeOAuth1ForOAuth2(
        consumer: GarminOAuth1Signer.Consumer,
        oauth1Token: String,
        oauth1Secret: String
    ) async throws -> (String, Int) {
        guard let url = URL(string: Self.oauthExchangeURL) else {
            throw GarminError.tokenExchangeFailed("Bad exchange URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(Self.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(
            GarminOAuth1Signer.authorizationHeader(
                method: "POST", url: url, consumer: consumer,
                token: oauth1Token, tokenSecret: oauth1Secret
            ),
            forHTTPHeaderField: "Authorization"
        )

        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw GarminError.tokenExchangeFailed("OAuth2 HTTP \(code)")
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String else {
            throw GarminError.tokenExchangeFailed("Missing access_token in OAuth2 response")
        }
        let expiresIn = (obj["expires_in"] as? Int) ?? 3600
        return (access, expiresIn)
    }

    private func request(url urlStr: String, method: String, referer: String?, formBody: [String: String]?)
        async throws -> String
    {
        guard let url = URL(string: urlStr) else { throw GarminError.network("Bad URL") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(Self.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        if let formBody {
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let encoded = formBody.map {
                "\(GarminOAuth1Signer.rfc3986Encode($0.key))=\(GarminOAuth1Signer.rfc3986Encode($0.value))"
            }.joined(separator: "&")
            req.httpBody = Data(encoded.utf8)
        }
        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw GarminError.network(error.localizedDescription)
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw GarminError.invalidCredentials }
        guard (200..<400).contains(code) else {
            throw GarminError.http(code, "")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - HTML scraping helpers

    private func extractCSRF(from html: String) -> String? {
        firstCapture(in: html, pattern: #"name="_csrf"s+value="([^"]+)""#)
            ?? firstCapture(in: html, pattern: #"value="([^"]+)"s+name="_csrf""#)
    }

    private func extractTicket(from html: String) -> String? {
        firstCapture(in: html, pattern: #"ticket=([A-Za-z0-9._-]+)"#)
    }

    private func extractTitle(from html: String) -> String? {
        firstCapture(in: html, pattern: #"<title[^>]*>([^<]+)</title>"#)
    }

    private func firstCapture(in text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private func parseFormPairs(_ body: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let k = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let v = String(parts[1]).removingPercentEncoding ?? String(parts[1])
            out[k] = v
        }
        return out
    }
}
