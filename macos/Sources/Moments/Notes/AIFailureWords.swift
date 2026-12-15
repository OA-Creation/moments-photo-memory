import Foundation
import MomentsCore

/// What a failure to get an answer from the AI says to the person: what
/// went wrong and what they need to do, or that Moments tries again by
/// itself. The service's or the system's own words go under "Details".
extension AIFailure {
    /// One line in the app's language.
    var message: String {
        switch kind {
        case .notSetUp:
            return String(localized: "Fill in the address, model name and API key.")
        case .unavailable:
            return detail.isEmpty ? String(localized: "Not available on this Mac right now. Use a cloud model for now.") : detail
        case .badKey:
            return String(localized: "The API key is wrong or no longer valid. Copy it again from the service's website.")
        case .noBalance:
            return String(localized: "This account is out of credit. Moments carries on by itself after you top it up.")
        case .quotaUsedUp:
            return String(localized: "This account's quota is used up. Moments carries on by itself after you top it up or use another key.")
        case .periodQuotaExhausted:
            return String(localized: "This plan's quota for the current window is used up. Wait for it to reset, and Moments will try again later.")
        case .regionNotServed:
            return String(localized: "The service doesn't accept requests from this network (a regional limit). Turn on a proxy or use another service.")
        case .forbidden:
            return String(localized: "This key isn't allowed to use this model. Check the key's permissions on the service's website.")
        case .modelNotFound:
            let name = model ?? ""
            return String(localized: "This service has no model called “\(name)”. Check the model name.")
        case .addressNotFound:
            return String(localized: "There's no AI service at this address. Check the address.")
        case .badRequest:
            return String(localized: "The service didn't accept the request. Check the address and the model name.")
        case .badAnswer:
            return String(localized: "The model answered, but not in the form needed. Try another model.")
        case .refused:
            return String(localized: "The model declined to answer.")
        case .insecureAddress:
            return String(localized: "Use an address that starts with https:// (macOS allows http:// only to this Mac).")
        case .cannotConnect:
            return String(localized: "Can't reach this address. Check the address and the network.")
        case .offline:
            return String(localized: "This Mac is offline. Moments carries on by itself once it's back online.")
        case .timedOut:
            guard let waited, waited >= 1 else {
                return String(localized: "The service took too long to answer. Moments tries again later.")
            }
            let seconds = Int(waited.rounded())
            return String(localized: "No answer from the service after \(seconds) seconds; it may be stuck. Moments tries again later.")
        case .rateLimited:
            guard let wait = secondsToWait else {
                return String(localized: "Too many requests too quickly. Moments tries again later.")
            }
            return String(localized: "Too many requests too quickly. Trying again in \(wait) seconds.")
        case .serverError:
            return String(localized: "Something went wrong at the service's end. Moments tries again later.")
        case .overloaded:
            return String(localized: "The service is too busy right now. Moments tries again later.")
        case .other:
            return String(localized: "The model couldn't answer. What it said is under Details.")
        }
    }

    /// The wait the service asked for, in whole seconds, when it is short
    /// enough to wait for here (two minutes at most).
    var secondsToWait: Int? {
        retryAfter == nil ? nil : pauseBeforeAskingAgain()
    }

    /// The service's or the system's own words, with its status or error
    /// code, as they came, for "Details". Never logged: they can name an
    /// account.
    var details: String {
        var parts: [String] = []
        if let status, !detail.hasPrefix("HTTP \(status)") { parts.append("HTTP \(status)") }
        if let networkCode { parts.append("NSURLErrorDomain \(networkCode)") }
        if !detail.isEmpty { parts.append(detail) }
        return parts.joined(separator: " · ")
    }
}
