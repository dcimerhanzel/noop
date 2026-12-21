import Foundation

/// Errors surfaced by the Garmin Connect sign-in and sync pipeline.
enum GarminError: Error, LocalizedError, Equatable {
    case notConnected
    case invalidCredentials
    case mfaRequired
    case csrfMissing
    case ticketMissing
    case tokenExchangeFailed(String)
    case http(Int, String)
    case network(String)
    case invalidTokenImport(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Garmin Connect is not signed in."
        case .invalidCredentials:
            return "Garmin Connect rejected that email or password."
        case .mfaRequired:
            return "Enter the verification code Garmin sent to finish signing in."
        case .csrfMissing:
            return "Could not start Garmin sign-in (missing CSRF token). Try again or paste a token bundle."
        case .ticketMissing:
            return "Garmin sign-in did not return a ticket. Check your credentials or try a token bundle."
        case .tokenExchangeFailed(let detail):
            return "Garmin token exchange failed: \(detail)"
        case .http(let code, let detail):
            return "Garmin Connect returned HTTP \(code)\(detail.isEmpty ? "" : ": \(detail)")."
        case .network(let detail):
            return "Network error talking to Garmin Connect: \(detail)"
        case .invalidTokenImport(let detail):
            return "Could not read Garmin token JSON: \(detail)"
        }
    }
}
