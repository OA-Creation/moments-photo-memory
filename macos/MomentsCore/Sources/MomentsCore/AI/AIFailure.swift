import Foundation

/// Why asking an AI service gave no answer, sorted by what the person can do
/// about it. Every caller (organizing a memory, judging a chapter, testing the
/// connection in Settings, choosing a chapter's cover) reads a failure the
/// same way: from the service's own status and words, as OpenAI, DeepSeek and
/// Anthropic document them, or from the system's network error.
public struct AIFailure: Error, Hashable, Sendable, Codable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// No key, address or model is set up.
        case notSetUp
        /// The on-device model can't run on this Mac now (`detail` says why).
        case unavailable
        /// 401: the key is wrong, revoked or expired.
        case badKey
        /// 402, or a 4xx about the balance: the account has no credit left.
        case noBalance
        /// A 429 (or 4xx) about the quota or a spend limit, not the pace.
        case quotaUsedUp
        /// A subscription plan's rolling window quota (e.g. 5-hour, daily or
        /// weekly) is used up: cool down and wait for reset instead of topping up.
        case periodQuotaExhausted
        /// 403 about where the request comes from: the service doesn't
        /// serve this country or region. A 403 that says nothing more is
        /// read this way too, as Anthropic's and OpenAI's region refusals do.
        case regionNotServed
        /// 403 about the key: it isn't allowed to use this service or model.
        case forbidden
        /// The service has no model by the name asked for.
        case modelNotFound
        /// A 404 or 405 that doesn't name a model: no AI service at that address.
        case addressNotFound
        /// 400, 413, 415 or 422: the service didn't accept the request as sent.
        case badRequest
        /// It answered, but not in the form asked for.
        case badAnswer
        /// The model declined to answer.
        case refused
        /// An http:// address to a domain, which macOS blocks (App Transport Security).
        case insecureAddress
        /// No service could be reached at the address.
        case cannotConnect
        /// This Mac has no network.
        case offline
        /// No answer in time.
        case timedOut
        /// 429 about the pace: too many requests too quickly.
        case rateLimited
        /// 5xx: the service's own trouble.
        case serverError
        /// 503, 529: the service is too busy.
        case overloaded
        /// Anything else; `detail` holds the words.
        case other
    }

    public var kind: Kind
    /// The service's HTTP status, when it answered.
    public var status: Int?
    /// The system's network error code (`NSURLErrorDomain`), when it didn't.
    public var networkCode: Int?
    /// How long the service asked to wait before the next try, in seconds.
    public var retryAfter: Double?
    /// The model the question named, for "no model called …".
    public var model: String?
    /// How long it waited for an answer before giving up, in seconds.
    public var waited: Double?
    /// The service's or the system's own words, short, for "Details".
    public var detail: String

    public init(
        _ kind: Kind,
        status: Int? = nil,
        networkCode: Int? = nil,
        retryAfter: Double? = nil,
        model: String? = nil,
        waited: Double? = nil,
        detail: String = ""
    ) {
        self.kind = kind
        self.status = status
        self.networkCode = networkCode
        self.retryAfter = retryAfter
        self.model = model
        self.waited = waited
        self.detail = detail
    }

    /// Comes right by itself (no network, no answer in time, too many
    /// requests, the service's own trouble), so trying again later is the
    /// fix. Every other kind needs the person to change something first: a
    /// key, a balance, a model, an address.
    public var fixesItself: Bool {
        switch kind {
        case .offline, .timedOut, .rateLimited, .periodQuotaExhausted, .serverError, .overloaded:
            return true
        case .notSetUp, .unavailable, .badKey, .noBalance, .quotaUsedUp, .regionNotServed, .forbidden,
             .modelNotFound, .addressNotFound, .badRequest, .badAnswer, .refused, .insecureAddress,
             .cannotConnect, .other:
            return false
        }
    }

    /// Whole seconds to wait before asking again: the wait the service asked
    /// for, or `usual` when it named none. Nil when only the person can fix
    /// it, when a rolling plan window is cooling down, or when the service
    /// asked for longer than `longest`, which is longer than anyone waits
    /// with a screen open.
    public func pauseBeforeAskingAgain(usual: Int = 20, longest: Double = 120) -> Int? {
        guard fixesItself, kind != .periodQuotaExhausted else { return nil }
        guard let retryAfter else { return usual }
        guard retryAfter <= longest else { return nil }
        return max(1, Int(retryAfter.rounded(.up)))
    }
}

// MARK: - Reading a service's error

extension AIFailure {
    /// A service's answer that was not a success: its status, headers and
    /// body. `key` is taken out of the words if the service repeats it.
    public static func http(
        status: Int,
        headers: [String: String] = [:],
        body: Data = Data(),
        model: String? = nil,
        key: String? = nil,
        now: Date = Date()
    ) -> AIFailure {
        let words = ServiceErrorWords.read(body)
        var failure = AIFailure(kind(status: status, words: words), status: status, model: model, detail: words.detail(status: status, key: key))
        if failure.fixesItself {
            failure.retryAfter = retryAfter(headers: headers, message: words.message, now: now)
        }
        return failure
    }

    /// The service's status read with its words: the same status can mean a
    /// spent balance or a fast pace (429), a spent allowance or a region
    /// (403), a missing model or a wrong address (404), depending on what the
    /// service says. Its error code counts before its message.
    static func kind(status: Int, words: ServiceErrorWords) -> Kind {
        let said = words.signs
        switch status {
        case 300..<400:
            // Sent on to another address, which `DirectSession` never follows.
            return .cannotConnect
        case 401:
            // A gateway's spent key ("该令牌额度已用尽") and OpenAI's key without
            // the scope ("insufficient permissions") come as 401 too.
            if said.reason == .periodQuota { return .periodQuotaExhausted }
            if said.reason == .quota { return .quotaUsedUp }
            if said.reason == .balance { return .noBalance }
            return said.permission ? .forbidden : .badKey
        case 402:
            return .noBalance
        case 400:
            if said.reason == .periodQuota { return .periodQuotaExhausted }
            if said.reason == .quota { return .quotaUsedUp }
            if said.reason == .balance { return .noBalance }
            if said.reason == .pace { return .rateLimited }
            if said.key { return .badKey }
            if said.modelMissing { return .modelNotFound }
            return .badRequest
        case 403:
            // new-api and one-api gateways answer a spent allowance with 403.
            if said.reason == .periodQuota { return .periodQuotaExhausted }
            if said.reason == .quota { return .quotaUsedUp }
            if said.reason == .balance { return .noBalance }
            if said.permission { return .forbidden }
            if said.modelMissing { return .modelNotFound }
            return .regionNotServed
        case 404:
            return said.modelMissing || said.namesModel ? .modelNotFound : .addressNotFound
        case 405:
            return .addressNotFound
        case 408:
            return .timedOut
        case 409:
            return .serverError
        case 413, 415, 422:
            return .badRequest
        case 429:
            if said.reason == .periodQuota { return .periodQuotaExhausted }
            if said.reason == .quota { return .quotaUsedUp }
            if said.reason == .balance { return .noBalance }
            return .rateLimited
        case 503, 529:
            // A gateway with no route for the model says so with 503.
            return said.modelMissing ? .modelNotFound : .overloaded
        case 500...599:
            return said.modelMissing ? .modelNotFound : .serverError
        default:
            return .other
        }
    }

    /// Seconds to wait, the longest the service names, at most a day:
    /// `retry-after-ms`, `Retry-After` (seconds or a date), the words
    /// ("Please try again in 20s."), and for a limit used up (none
    /// remaining) the time until it is whole again: OpenAI's
    /// `x-ratelimit-reset-*` ("1s", "6m0s") and Anthropic's
    /// `anthropic-ratelimit-*-reset` (a time). A limit with some left is
    /// not waited for.
    static func retryAfter(headers: [String: String], message: String?, now: Date) -> Double? {
        var lowered: [String: String] = [:]
        for (name, value) in headers { lowered[name.lowercased()] = value.trimmingCharacters(in: .whitespaces) }
        var waits: [Double] = []
        if let milliseconds = lowered["retry-after-ms"].flatMap(Double.init) { waits.append(milliseconds / 1000) }
        if let value = lowered["retry-after"], !value.isEmpty {
            if let seconds = Double(value) {
                waits.append(seconds)
            } else if let date = httpDate(value) {
                waits.append(date.timeIntervalSince(now))
            }
        }
        if let message, let seconds = secondsToWait(in: message) { waits.append(seconds) }
        func usedUp(_ remaining: String) -> Bool { lowered[remaining].flatMap(Double.init) == 0 }
        for (name, value) in lowered {
            if name.hasPrefix("x-ratelimit-reset-") {
                let limit = name.dropFirst("x-ratelimit-reset-".count)
                if usedUp("x-ratelimit-remaining-\(limit)"), let seconds = duration(value) { waits.append(seconds) }
            } else if name.hasPrefix("anthropic-ratelimit-"), name.hasSuffix("-reset") {
                let limit = name.dropFirst("anthropic-ratelimit-".count).dropLast("-reset".count)
                if usedUp("anthropic-ratelimit-\(limit)-remaining"), let date = internetDate(value) {
                    waits.append(date.timeIntervalSince(now))
                }
            }
        }
        return waits.max().map { min(max($0, 0), 86_400) }
    }

    /// A time span as OpenAI writes it: "1s", "6m0s", "1h2m3.5s", "20ms".
    static func duration(_ text: String) -> Double? {
        var rest = Substring(text)
        var total = 0.0
        let units: [(String, Double)] = [("ms", 0.001), ("us", 0.000_001), ("µs", 0.000_001), ("ns", 0.000_000_001), ("h", 3600), ("m", 60), ("s", 1)]
        guard !rest.isEmpty else { return nil }
        while !rest.isEmpty {
            let number = rest.prefix { $0.isNumber || $0 == "." }
            guard !number.isEmpty, let amount = Double(number) else { return nil }
            rest = rest.dropFirst(number.count)
            guard let unit = units.first(where: { rest.hasPrefix($0.0) }) else { return nil }
            rest = rest.dropFirst(unit.0.count)
            total += amount * unit.1
        }
        return total
    }

    /// A time as Anthropic writes it (RFC 3339), with or without fractions
    /// of a second.
    static func internetDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    /// "try again in 20s", "in 1.5s", "in 300ms", "in 1m30s", "retry in 36s",
    /// "retry after 20 seconds".
    static func secondsToWait(in message: String) -> Double? {
        let patterns = [
            #"(?:try again|retry) in\s+(?:(\d+)m)?(\d+(?:\.\d+)?)(ms|s)\b"#,
            #"retry after\s+()(\d+(?:\.\d+)?)\s*(seconds?|s)\b"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(message.startIndex..., in: message)
            guard let match = regex.firstMatch(in: message, range: range) else { continue }
            func group(_ index: Int) -> String? {
                guard let part = Range(match.range(at: index), in: message) else { return nil }
                return String(message[part])
            }
            guard let amount = group(2).flatMap(Double.init) else { continue }
            let minutes = group(1).flatMap(Double.init) ?? 0
            let seconds = group(3)?.lowercased() == "ms" ? amount / 1000 : amount
            return minutes * 60 + seconds
        }
        return nil
    }

    static func httpDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }
}

extension AIFailure {
    /// An answer that came back but can't be used: `why`, and the start of
    /// what came back, for "Details".
    public static func badAnswer(_ why: String, answer: String, status: Int? = nil, model: String? = nil) -> AIFailure {
        let said = ServiceErrorWords.plainText(answer) ?? ""
        let start = said.count <= 200 ? said : String(said.prefix(199)) + "…"
        return AIFailure(.badAnswer, status: status, model: model, detail: start.isEmpty ? why : "\(why): “\(start)”")
    }

    static func badAnswer(_ why: String, answer: Data, status: Int? = nil, model: String? = nil) -> AIFailure {
        badAnswer(why, answer: String(decoding: answer.prefix(8_192), as: UTF8.self), status: status, model: model)
    }
}

// MARK: - Reading the system's network error

extension AIFailure {
    /// The system's network error, by its code in `NSURLErrorDomain`.
    /// `waited` is how long the request was given, for a time-out.
    public static func network(code: Int, description: String = "", waited: Double? = nil) -> AIFailure {
        let detail = ServiceErrorWords.shortened(description)
        switch code {
        case -1005 where (waited ?? 0) >= 60:
            // Dropped after a minute or more of waiting: a busy service's
            // queue closing the question, not this Mac's network.
            return AIFailure(.overloaded, networkCode: code, waited: waited, detail: detail)
        case -1009, -1005, -1020, -1018, -1019:
            // Not connected, connection lost, data not allowed, roaming off, a call.
            return AIFailure(.offline, networkCode: code, detail: detail)
        case -1001:
            return AIFailure(.timedOut, networkCode: code, waited: waited, detail: detail)
        case -1022:
            // App Transport Security: http:// to anything but this Mac.
            return AIFailure(.insecureAddress, networkCode: code, detail: detail)
        case -1011:
            return AIFailure(.serverError, networkCode: code, detail: detail)
        case -1015, -1016, -1017, -1103:
            // Can't decode or parse the answer, or it's too long.
            return AIFailure(.badAnswer, networkCode: code, detail: detail)
        default:
            // No such host, refused, bad address, TLS and certificate trouble,
            // and a login the system was asked for (a proxy's, too): the
            // service's own verdict on the key comes as a status instead.
            return AIFailure(.cannotConnect, networkCode: code, detail: detail)
        }
    }

    /// Any error from a request: a failure already read, or the system's
    /// network error. Cancellation is not a failure and is thrown on as is.
    public static func reading(_ error: any Error, waited: Double? = nil) throws -> AIFailure {
        if let failure = error as? AIFailure { return failure }
        if error is CancellationError { throw error }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            if nsError.code == -999 { throw CancellationError() }
            return network(code: nsError.code, description: nsError.localizedDescription, waited: waited)
        }
        return AIFailure(.other, detail: ServiceErrorWords.shortened(nsError.localizedDescription))
    }
}

// MARK: - For logs

extension AIFailure: CustomNSError {
    /// "AI/401", "AI/-1009": the status or network code, never the words,
    /// which can hold part of a key or an account name.
    public static var errorDomain: String { "AI" }
    public var errorCode: Int { status ?? networkCode ?? 0 }
}

// MARK: - For the diagnostics file

extension AIFailure {
    /// What the service said, for the diagnostics file: the words under
    /// "Details", keeping only plain words and small numbers
    /// (`ServiceErrorWords.plainWords`). A model's own words never go: a
    /// refusal is left out, and an answer in the wrong form keeps only why
    /// it can't be used. The system's network errors add nothing to their
    /// code and can name the host: left out. `nil` when nothing is left.
    ///
    /// Only for a question that carried nothing of the person's (the
    /// connection test's fixed sample): a service can quote back what it was
    /// sent, in pieces too small to find.
    public func diagnosticWords() -> String? {
        guard networkCode == nil else { return nil }
        var words = detail
        switch kind {
        case .refused:
            return nil
        case .badAnswer:
            // `badAnswer` writes "why: “the start of the answer”".
            if let quote = words.range(of: ": “") { words = String(words[..<quote.lowerBound]) }
        default:
            break
        }
        return ServiceErrorWords.plainWords(ServiceErrorWords.shortened(words))
    }
}

/// What a service said about an error: its message, type and code, from the
/// error shapes in use (OpenAI and the services that copy it, Anthropic, a
/// gateway's web page, plain text).
struct ServiceErrorWords: Equatable {
    var message: String?
    var type: String?
    var code: String?

    static func read(_ body: Data) -> ServiceErrorWords {
        guard !body.isEmpty else { return ServiceErrorWords() }
        var json = try? JSONSerialization.jsonObject(with: body)
        // Some services wrap the error in a list.
        if let list = json as? [Any] { json = list.first }
        guard let object = json as? [String: Any] else {
            return ServiceErrorWords(message: plainText(String(decoding: body.prefix(8_192), as: UTF8.self)))
        }
        var words = ServiceErrorWords()
        if let error = object["error"] as? [String: Any] {
            words.message = string(error["message"]) ?? string(error["msg"])
            words.type = string(error["type"]) ?? string(error["status"])
            words.code = string(error["code"]) ?? string((error["details"] as? [String: Any])?["error_code"])
        } else if let error = string(object["error"]) {
            words.message = error
        }
        if words.message == nil {
            words.message = string(object["message"]) ?? string(object["msg"]) ?? string(object["detail"]) ?? string(object["error_msg"])
        }
        if words.code == nil { words.code = string(object["code"]) ?? string(object["error_code"]) }
        if words.type == nil, let type = string(object["type"]), type != "error" { words.type = type }
        // MiniMax native error envelope: `{"base_resp": {"status_code": 2056, "status_msg": "..."}}`.
        if let baseResp = object["base_resp"] as? [String: Any] {
            if words.code == nil, let statusCode = string(baseResp["status_code"]), statusCode != "0" {
                words.code = statusCode
            }
            if words.message == nil {
                words.message = string(baseResp["status_msg"])
            }
        }
        return words
    }

    /// The words to show under "Details": the message, or the type and code,
    /// or the status alone, without the key.
    func detail(status: Int, key: String? = nil) -> String {
        if let message, !message.isEmpty { return Self.shortened(message, key: key) }
        let parts = [type, code].compactMap { $0 }
        return parts.isEmpty ? "HTTP \(status)" : "HTTP \(status): " + parts.joined(separator: ", ")
    }

    /// What the words say about the error, apart from the status.
    struct Signs: Equatable {
        enum Reason: Equatable {
            /// A subscription plan's rolling window quota (5h / daily / weekly) is used up.
            case periodQuota
            /// The allowance, a spend limit or a gateway's quota is used up.
            case quota
            /// The account has no credit or no way to pay.
            case balance
            /// Too many requests or tokens too quickly.
            case pace
        }

        var reason: Reason?
        var key = false
        var permission = false
        var modelMissing = false
        var namesModel = false
    }

    /// Read from the error's code and type first, as each service documents
    /// them, and from its message only when the code says nothing: OpenAI's
    /// free-tier pace message also says "billing", Anthropic's spend cap
    /// comes as a `rate_limit_error`, and gateways copy messages loosely.
    var signs: Signs {
        let code = [type, code].compactMap { $0 }.joined(separator: " ").lowercased()
        let codeTokens = Set(code.split { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }.map(String.init))
        let message = (message ?? "").lowercased()
        func says(_ words: [String], _ text: String) -> Bool { words.contains { text.contains($0) } }
        let text = code + " " + message
        let looksLikeAuthFailure = says([
            "invalid_api_key", "invalidapikey", "api key", "api_key", "apikey", "invalid key",
            "authentication", "unauthorized", "invalid token", "expired token", "token expired",
            "token已过期", "token无效", "无效的令牌", "令牌已过期", "令牌无效", "认证", "鉴权",
        ], text)
        var signs = Signs()
        let isSpendCapCode = says(["spend_limit", "billing_hard_limit", "freetieronly", "free_tier_only"], code)
        if codeTokens.contains("1002") && looksLikeAuthFailure {
            // Zhipu code 1002 is auth/token failure; MiniMax 1002 without auth wording is rate limit.
            signs.key = true
        } else if isSpendCapCode {
            signs.reason = .quota
        } else if !codeTokens.isDisjoint(with: Self.periodQuotaExactCodes) || says(Self.periodQuotaCodes, code) {
            signs.reason = .periodQuota
        } else if !codeTokens.isDisjoint(with: Self.balanceExactCodes) {
            signs.reason = .balance
        } else if !codeTokens.isDisjoint(with: Self.paceExactCodes) {
            signs.reason = .pace
        } else if says(Self.quotaCodes, code) {
            signs.reason = says(Self.periodQuotaPhrases, message) ? .periodQuota : .quota
        } else if says(Self.balanceCodes, code) {
            signs.reason = .balance
        } else if says(Self.paceCodes, code) || type?.lowercased() == "requests" || type?.lowercased() == "tokens" {
            signs.reason = says(Self.periodQuotaPhrases, message) ? .periodQuota : .pace
        } else if says(Self.periodQuotaPhrases, message) {
            signs.reason = .periodQuota
        } else if says(Self.pacePhrases, message) {
            signs.reason = .pace
        } else if says(Self.quotaPhrases, message) {
            signs.reason = .quota
        } else if says(Self.balancePhrases, message) {
            signs.reason = .balance
        }
        signs.key = signs.key
            || !codeTokens.isDisjoint(with: Self.keyExactCodes)
            || says(["invalid_api_key", "invalidapikey", "api key", "api_key", "apikey", "invalid key", "authentication", "unauthorized", "无效的令牌", "令牌已过期"], text)
        // A gateway's "该令牌无权使用模型" too.
        signs.permission = says(["permission", "not have access", "access to this model", "not allowed to use", "missing scopes", "无权", "权限"], text)
        signs.namesModel = text.contains("model") || text.contains("模型")
        signs.modelMissing = code.contains("model_not_found")
            || code.contains("model.notfound")
            || code.contains("invalidendpointormodel.notfound")
            || (signs.namesModel && says(["not found", "not exist", "no such", "unknown model", "invalid model", "无可用渠道", "不存在"], message))
        return signs
    }

    /// Exact numeric vendor codes for rolling-window / period quota exhaustion:
    /// Zhipu 1304 (daily call limit), MiniMax 2056–2062 (M Plan window quota),
    /// Baidu Qianfan 17 (daily request limit).
    static let periodQuotaExactCodes: Set<String> = [
        "1304", "2056", "2057", "2058", "2059", "2060", "2061", "2062", "17",
    ]
    /// Exact numeric vendor codes for short rate / concurrency limits:
    /// Zhipu 1302/1303/1305, MiniMax 1002 (non-auth) / 2045, Baidu Qianfan 18/19/336501/336502.
    static let paceExactCodes: Set<String> = [
        "1302", "1303", "1305", "1002", "2045", "18", "19", "336501", "336502",
    ]
    /// Exact numeric vendor codes for insufficient balance / arrears:
    /// Zhipu 1113, MiniMax 1008.
    static let balanceExactCodes: Set<String> = ["1113", "1008"]
    /// Exact numeric vendor codes for invalid or expired API keys:
    /// Zhipu 1000/1001/1003/1004 (1002 handled with auth wording above),
    /// MiniMax 1004/2049, Baidu Qianfan 110/111.
    static let keyExactCodes: Set<String> = ["1000", "1001", "1003", "1004", "2049", "110", "111"]
    static let periodQuotaCodes = [
        "period_quota", "window_quota", "rolling_quota", "daily_quota", "weekly_quota",
        "monthly_quota", "plan_quota", "throttling.allocationquota",
    ]
    /// Codes for a used-up allowance: OpenAI's, Anthropic's spend cap
    /// (`enforced_spend_limit_reached`), Bailian `AllocationQuota.FreeTierOnly`,
    /// new-api and one-api gateways'.
    static let quotaCodes = [
        "insufficient_quota", "insufficient_user_quota", "pre_consume_token_quota_failed", "quota_exceeded",
        "exceeded_current_quota_error", "billing_hard_limit", "spend_limit", "usage_limit",
        "freetieronly", "free_tier_only",
    ]
    static let balanceCodes = [
        "insufficient_balance", "credit_balance", "insufficient_funds", "billing_not_active",
        "payment_required", "arrearage", "accountoverdue",
    ]
    /// OpenAI's `rate_limit_exceeded`, Anthropic's `rate_limit_error` and
    /// `ramp_limit_exceeded`, Google's `RESOURCE_EXHAUSTED` (which also
    /// stands for a day's allowance; a wait longer than two minutes is never
    /// counted down, so that reads as "tries again later").
    static let paceCodes = [
        "rate_limit", "ramp_limit", "slow_down", "too_many_requests", "resource_exhausted",
        "throttling", "limitrequests", "requestlimitexceeded", "ratelimitexceeded", "setlimitexceeded",
    ]
    static let periodQuotaPhrases = [
        "5-hour", "5 hour", "5小时", "5 小时",
        "weekly quota", "weekly limit", "daily quota", "daily limit",
        "rolling window", "period quota", "plan quota", "quota window", "usage window",
        "周配额", "本周额度", "本周配额", "今日额度", "今日配额", "今日调用次数",
        "每日额度", "每日配额", "周期额度", "周期配额", "周期上限",
        "套餐额度已用完", "套餐配额", "当前周期", "重置后再试", "额度重置",
    ]
    static let pacePhrases = [
        "rate limit", "rate-limit", "ratelimit", "too many requests", "requests per", "tokens per", "per minute", "slow down",
        "请求过于频繁", "请求数限制", "限流", "频率", "并发数过高",
    ]
    static let quotaPhrases = [
        "exceeded your current quota", "quota exceeded", "insufficient quota", "quota is not enough", "quota not enough",
        "spend limit", "usage limit", "额度不足", "额度已用尽", "额度用尽", "额度已用完", "配额",
    ]
    static let balancePhrases = [
        "insufficient balance", "credit balance", "insufficient credit", "insufficient funds", "out of credits",
        "payment required", "billing", "余额", "欠费", "充值",
    ]

    /// One line of at most 300 characters, with anything that looks like a
    /// key taken out: the key itself when a service repeats it, and the
    /// half-hidden form some services quote ("sk-abcd****wxyz").
    static func shortened(_ text: String, key: String? = nil) -> String {
        var text = text
        if let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), key.count >= 6 {
            text = text.replacingOccurrences(of: key, with: "•••")
        }
        let keyShapes: [(pattern: String, replacement: String)] = [
            (#"\bsk-[A-Za-z0-9_*\-]{3,}"#, "sk-•••"),
            (#"\bAIza[A-Za-z0-9_\-]{10,}"#, "AIza•••"),
            (#"\b(?:tp-|bce-v3/)[A-Za-z0-9_*/\-]{6,}"#, "•••"),
            (#"[A-Za-z0-9_\-]*\*{4,}[A-Za-z0-9_\-]*"#, "•••"),
        ]
        for shape in keyShapes {
            text = text.replacingOccurrences(of: shape.pattern, with: shape.replacement, options: .regularExpression)
        }
        let line = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return line.count <= 300 ? line : String(line.prefix(299)) + "…"
    }

    /// Only the plain words and small numbers of `text`, everything else
    /// "…": a word is letters only (any script, joined by `-`, `_` or an
    /// apostrophe, not mixed up and down like a key), a number has at most
    /// six digits (with a decimal part, a currency sign, `%` or a unit such
    /// as `s`). So anything mixing letters with digits, dots, `@`, `/` or
    /// `*` goes: a key or a masked part of one, an email or IP address, a
    /// dotted host name, an ID, most model names. An absolute path goes
    /// whole (up to the next double quote, since a folder's name can hold
    /// spaces), and so do anything in quotes or backticks, the value after
    /// `=`, the number after "user", "account" or "id", and control and
    /// format characters (which could turn the text around). What stays
    /// can still be a plain word a service writes out, such as an account's
    /// name: the person sees the whole file before it is sent. `nil` when no
    /// word is left.
    static func plainWords(_ text: String) -> String? {
        var text = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
        }))
        for (pattern, replacement) in hiddenSpans {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        var kept = ""
        var word = ""
        var anyWord = false
        func endWord() {
            guard !word.isEmpty else { return }
            if !word.contains(where: { $0.isLetter || $0.isNumber }) {
                kept += word // "-", "…", "•••": nothing in it to carry anything
            } else if isPlainWord(word) {
                kept += word
                anyWord = true
            } else {
                kept += "…"
            }
            word = ""
        }
        for character in text {
            if character.isWhitespace || wordBreaks.contains(character) {
                endWord()
                kept.append(character)
                continue
            }
            // "您的API密钥无效", "请60秒后再试", "余额不足.请充值": Chinese,
            // Japanese or Korean, and Latin letters, digits or marks, are
            // separate words ("José12" stays one word).
            if let last = word.last, isUncasedLetter(last) && character.isASCII || last.isASCII && isUncasedLetter(character) {
                endWord()
            }
            word.append(character)
        }
        endWord()
        guard anyWord else { return nil }
        let joined = kept.replacingOccurrences(of: #"…(?:[\s,;:.|/\-]*…)+"#, with: "…", options: .regularExpression)
        return joined.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// What goes whole before the words are read: a path on a disk
    /// (`/Users/`, `/Volumes/`, `~/`, `file://`, `C:\`, `D:/`, `\\server`…) up
    /// to the next double quote; what is in quotes or backticks (an
    /// apostrophe inside a word is not a quote: 'Anna's Mac' goes whole);
    /// the value after `=`; the number after a word such as "user",
    /// "user_id", "account" or "org", or after 用户, 账号, 账户.
    static let hiddenSpans: [(pattern: String, replacement: String)] = [
        (
            #"(?:file://|~/|(?<![\w.\-])/(?:Users|Volumes|private|var|tmp|Library|System|Applications|home|root|mnt|media|opt|etc|srv|data|run|net|Network|cores|usr)/|\b[A-Za-z]:[\\/]|\\\\[A-Za-z0-9])[^"“”]*"#,
            "…"
        ),
        (#"(?<![\p{L}\p{N}])'(?:[^']|'(?=\p{L}))*'(?![\p{L}\p{N}])"#, "'…'"),
        (#"(?<![\p{L}\p{N}])‘(?:[^’]|’(?=\p{L}))*’(?![\p{L}\p{N}])"#, "‘…’"),
        (#""[^"]*""#, "\"…\""),
        ("“[^”]*”", "“…”"),
        ("„[^“”]*[“”]", "„…“"),
        ("«[^»]*»", "«…»"),
        ("「[^」]*」", "「…」"),
        ("『[^』]*』", "『…』"),
        ("`[^`]*`", "`…`"),
        (#"=\s*[^\s,;)\]}&]*"#, "=…"),
        (#"(?i)\b(\w*(?:id|user|account|org|tenant))([\s:=#]+)\d+"#, "$1$2…"),
        (#"(用户|账号|账户)(\s*)\d+"#, "$1$2…"),
    ]
    static let wordBreaks: Set<Character> = [
        ",", ";", "!", "?", "(", ")", "[", "]", "{", "}", "<", ">", "\"", "“", "”", "|", "=", "&",
        "（", "）", "，", "。", "：", "；", "！", "？", "、", "「", "」", "【", "】", "《", "》",
    ]

    static func isPlainWord(_ raw: String) -> Bool {
        var word = Substring(raw)
        while let last = word.last, ".:'‘’".contains(last) { word = word.dropLast() }
        while let first = word.first, ".:'‘’".contains(first) { word = word.dropFirst() }
        // A long run of Chinese is a sentence; a long Latin one may be a key.
        guard !word.isEmpty, word.count <= 40 || !word.contains(where: \.isASCII) else { return false }
        let text = String(word)
        if text.range(of: #"^[$＄¥€£]?\d{1,6}(?:[.,]\d{1,6})?(?:%|s|ms|m|h|k|rpm|tpm|rpd)?$"#, options: .regularExpression) != nil {
            return true
        }
        guard text.range(of: #"^\p{L}+(?:[-_'’]\p{L}+)*$"#, options: .regularExpression) != nil else { return false }
        // "TokenStatusExhausted" or "OpenAI", not "kQzVxwPd".
        var turns = 0
        var previous: Character?
        for character in text {
            if let previous, previous.isASCII, previous.isLowercase, character.isASCII, character.isUppercase { turns += 1 }
            previous = character
        }
        return turns <= 2
    }

    /// A letter of a script without capitals, such as Chinese.
    private static func isUncasedLetter(_ character: Character) -> Bool {
        character.isLetter && !character.isCased
    }

    /// A web page's title, or its text without tags.
    static func plainText(_ text: String) -> String? {
        if let start = text.range(of: "<title>", options: .caseInsensitive),
           let end = text.range(of: "</title>", options: .caseInsensitive, range: start.upperBound..<text.endIndex) {
            let title = shortened(String(text[start.upperBound..<end.lowerBound]))
            if !title.isEmpty { return title }
        }
        let stripped = text.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
        let line = shortened(stripped)
        return line.isEmpty ? nil : line
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}
