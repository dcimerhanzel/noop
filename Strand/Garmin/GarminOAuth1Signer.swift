import Foundation
import CryptoKit

/// Pure-Swift OAuth 1.0a HMAC-SHA1 request signer for Garmin Connect's mobile OAuth1 → OAuth2 exchange.
enum GarminOAuth1Signer {

    struct Consumer: Codable, Equatable, Sendable {
        let consumer_key: String
        let consumer_secret: String
    }

    /// Build an `Authorization: OAuth ...` header for `method` and `url`.
    /// Any query items on `url` and any `bodyParams` (for `application/x-www-form-urlencoded`)
    /// are included in the RFC 5849 signature base string.
    static func authorizationHeader(
        method: String,
        url: URL,
        consumer: Consumer,
        token: String? = nil,
        tokenSecret: String? = nil,
        bodyParams: [String: String] = [:],
        timestamp: String? = nil,
        nonce: String? = nil
    ) -> String {
        let ts = timestamp ?? String(Int(Date().timeIntervalSince1970))
        let n = nonce ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")

        var oauthParams: [String: String] = [
            "oauth_consumer_key": consumer.consumer_key,
            "oauth_nonce": n,
            "oauth_signature_method": "HMAC-SHA1",
            "oauth_timestamp": ts,
            "oauth_version": "1.0",
        ]
        if let token { oauthParams["oauth_token"] = token }

        // Collect all signature parameters: OAuth + URL query + form body.
        var allParams: [(String, String)] = oauthParams.map { ($0.key, $0.value) }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = comps.queryItems {
            for item in items {
                allParams.append((item.name, item.value ?? ""))
            }
        }
        for (k, v) in bodyParams {
            allParams.append((k, v))
        }

        let encodedSorted = allParams
            .map { (rfc3986Encode($0.0), rfc3986Encode($0.1)) }
            .sorted { a, b in a.0 == b.0 ? a.1 < b.1 : a.0 < b.0 }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")

        let baseURL = stripQuery(url)
        let baseString = [
            method.uppercased(),
            rfc3986Encode(baseURL),
            rfc3986Encode(encodedSorted),
        ].joined(separator: "&")

        let signingKey = "\(rfc3986Encode(consumer.consumer_secret))&\(rfc3986Encode(tokenSecret ?? ""))"
        let key = SymmetricKey(data: Data(signingKey.utf8))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(baseString.utf8), using: key)
        let sig = Data(mac).base64EncodedString()

        oauthParams["oauth_signature"] = sig
        let headerBody = oauthParams.keys.sorted()
            .map { "\(rfc3986Encode($0))=\"\(rfc3986Encode(oauthParams[$0] ?? ""))\"" }
            .joined(separator: ", ")
        return "OAuth \(headerBody)"
    }

    static func rfc3986Encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private static func stripQuery(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        comps.query = nil
        comps.fragment = nil
        return comps.string ?? url.absoluteString
    }
}
