import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MomentsCore

/// What each documented failure of an AI service means. The statuses and
/// error bodies follow the providers' public error pages (OpenAI "Error
/// codes", DeepSeek "Error Codes", Anthropic "Errors"); the messages are
/// typical examples, the keys and accounts made up.
final class AIFailureTests: XCTestCase {
    private func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// OpenAI's shape, which DeepSeek and most other services copy.
    private func openAI(_ message: String, type: String? = nil, code: String? = nil) -> Data {
        var error: [String: Any] = ["message": message, "param": NSNull()]
        error["type"] = type ?? NSNull()
        error["code"] = code ?? NSNull()
        return json(["error": error])
    }

    private func anthropic(_ type: String, _ message: String, errorCode: String? = nil) -> Data {
        var error: [String: Any] = ["type": type, "message": message]
        if let errorCode { error["details"] = ["error_code": errorCode] }
        return json(["type": "error", "error": error, "request_id": "req_test"])
    }

    private func kind(_ status: Int, _ body: Data, headers: [String: String] = [:]) -> AIFailure.Kind {
        AIFailure.http(status: status, headers: headers, body: body).kind
    }

    func testOpenAIErrorsByWhatToDo() {
        XCTAssertEqual(kind(401, openAI("Incorrect API key provided: sk-test****0000.", type: "invalid_request_error", code: "invalid_api_key")), .badKey)
        XCTAssertEqual(kind(401, openAI("You must be a member of an organization to use the API.", type: "invalid_request_error", code: "no_organization")), .badKey)
        XCTAssertEqual(kind(403, openAI("Country, region, or territory not supported", type: "request_forbidden", code: "unsupported_country_region_territory")), .regionNotServed)
        XCTAssertEqual(kind(429, openAI("You exceeded your current quota, please check your plan and billing details.", type: "insufficient_quota", code: "insufficient_quota")), .quotaUsedUp)
        XCTAssertEqual(kind(429, openAI("Your organization has no prepaid credits remaining.", type: "insufficient_quota", code: "credit_balance_exhausted")), .quotaUsedUp)
        XCTAssertEqual(kind(429, openAI("Your organization has no prepaid credits remaining.", type: "billing_error", code: "credit_balance_exhausted")), .noBalance)
        XCTAssertEqual(kind(429, openAI("Project spend limit reached.", type: "insufficient_quota", code: "project_spend_limit_exceeded")), .quotaUsedUp)
        XCTAssertEqual(kind(429, openAI("API key spend limit reached.", type: "requests", code: "api_key_spend_limit_exceeded")), .quotaUsedUp)
        XCTAssertEqual(kind(429, openAI("Rate limit reached for gpt in organization org-test on requests per min (RPM): Limit 3, Used 3, Requested 1. Please try again in 20s.", type: "requests", code: "rate_limit_exceeded")), .rateLimited)
        XCTAssertEqual(kind(429, openAI("Your request rate increased too quickly.", type: "rate_limit_error", code: "slow_down")), .rateLimited)
        XCTAssertEqual(kind(500, openAI("The server had an error while processing your request. Sorry about that!", type: "server_error")), .serverError)
        XCTAssertEqual(kind(503, openAI("The server is overloaded or not ready yet.", type: "service_unavailable_error", code: "server_is_overloaded")), .overloaded)

        let missing = AIFailure.http(status: 404, body: openAI("The model `e404` does not exist or you do not have access to it.", type: "invalid_request_error", code: "model_not_found"), model: "e404")
        XCTAssertEqual(missing.kind, .modelNotFound)
        XCTAssertEqual(missing.model, "e404")
        XCTAssertEqual(missing.detail, "The model `e404` does not exist or you do not have access to it.")
        XCTAssertEqual(missing.status, 404)
    }

    func testDeepSeekErrorsByWhatToDo() {
        XCTAssertEqual(kind(400, openAI("Invalid request body format.", type: "invalid_request_error")), .badRequest)
        XCTAssertEqual(kind(401, openAI("Authentication Fails, Your api key is invalid", type: "authentication_error", code: "invalid_request_error")), .badKey)
        XCTAssertEqual(kind(402, openAI("Insufficient Balance", type: "unknown_error", code: "invalid_request_error")), .noBalance)
        XCTAssertEqual(kind(422, openAI("Invalid Parameters", type: "invalid_request_error")), .badRequest)
        // A body the service doesn't take at all (Unsupported Media Type).
        XCTAssertEqual(kind(415, Data("Unsupported Media Type".utf8)), .badRequest)
        XCTAssertEqual(kind(429, openAI("Rate Limit Reached", type: "rate_limit_error")), .rateLimited)
        XCTAssertEqual(kind(500, openAI("Server Error")), .serverError)
        XCTAssertEqual(kind(503, openAI("Server Overloaded")), .overloaded)
        XCTAssertEqual(kind(504, openAI("Gateway Timeout")), .serverError)
    }

    func testAnthropicErrorsByWhatToDo() {
        XCTAssertEqual(kind(400, anthropic("invalid_request_error", "Your credit balance is too low to access the Anthropic API. Please go to Plans & Billing to upgrade or purchase credits.")), .noBalance)
        XCTAssertEqual(kind(400, anthropic("invalid_request_error", "max_tokens: Field required")), .badRequest)
        XCTAssertEqual(kind(401, anthropic("authentication_error", "invalid x-api-key")), .badKey)
        XCTAssertEqual(kind(402, anthropic("billing_error", "There's an issue with your billing or payment information.")), .noBalance)
        XCTAssertEqual(kind(403, anthropic("permission_error", "Your API key does not have permission to use the specified resource.")), .forbidden)
        XCTAssertEqual(kind(403, anthropic("forbidden", "Request not allowed")), .regionNotServed)
        XCTAssertEqual(kind(404, anthropic("not_found_error", "model: claude-nonexistent")), .modelNotFound)
        XCTAssertEqual(kind(413, anthropic("request_too_large", "Request exceeds the maximum allowed number of bytes.")), .badRequest)
        XCTAssertEqual(kind(429, anthropic("rate_limit_error", "Number of request tokens has exceeded your per-minute rate limit.")), .rateLimited)
        XCTAssertEqual(kind(429, anthropic("rate_limit_error", "You have reached your API usage limits.", errorCode: "enforced_spend_limit_reached")), .quotaUsedUp)
        XCTAssertEqual(kind(500, anthropic("api_error", "Internal server error")), .serverError)
        XCTAssertEqual(kind(504, anthropic("timeout_error", "The request timed out while processing.")), .serverError)
        XCTAssertEqual(kind(529, anthropic("overloaded_error", "Overloaded")), .overloaded)
    }

    func testOtherServicesShapes() {
        // A gateway's web page: its title is the detail.
        let page = Data("<html>\r\n<head><title>502 Bad Gateway</title></head>\r\n<body><center><h1>502 Bad Gateway</h1></center><hr><center>nginx</center></body></html>".utf8)
        let gateway = AIFailure.http(status: 502, body: page)
        XCTAssertEqual(gateway.kind, .serverError)
        XCTAssertEqual(gateway.detail, "502 Bad Gateway")
        // A wrong path: a 404 that names no model is no service at the address.
        XCTAssertEqual(kind(404, Data("404 page not found".utf8)), .addressNotFound)
        XCTAssertEqual(kind(405, Data()), .addressNotFound)
        // A local model server that names the model in a plain error string.
        XCTAssertEqual(kind(404, json(["error": "model \"llama9\" not found, try pulling it first"])), .modelNotFound)
        // An error wrapped in a list, a bad key answered with 400.
        let listed = json([["error": ["code": 400, "message": "API key not valid. Please pass a valid API key.", "status": "INVALID_ARGUMENT"]]])
        XCTAssertEqual(kind(400, listed), .badKey)
        // A Chinese balance message.
        XCTAssertEqual(kind(403, openAI("账户余额不足，请充值后再试")), .noBalance)
        // Unknown statuses keep the service's words.
        let teapot = AIFailure.http(status: 418, body: openAI("I'm a teapot"))
        XCTAssertEqual(teapot.kind, .other)
        XCTAssertEqual(teapot.detail, "I'm a teapot")
        XCTAssertEqual(AIFailure.http(status: 500, body: Data()).detail, "HTTP 500")
        XCTAssertEqual(AIFailure.http(status: 409, body: openAI("Conflict")).kind, .serverError)
        XCTAssertEqual(AIFailure.http(status: 408, body: Data()).kind, .timedOut)
    }

    func testTheErrorCodeCountsBeforeTheWords() {
        // OpenAI's free tier: a pace limit whose message also says "billing".
        let freeTier = openAI(
            "Rate limit reached for gpt-test in organization org-test on requests per min (RPM): Limit 3, Used 3, Requested 1. Please try again in 20s. Visit https://platform.openai.com/account/rate-limits to learn more. You can increase your rate limit by adding a payment method to your account at https://platform.openai.com/account/billing.",
            type: "requests",
            code: "rate_limit_exceeded"
        )
        let paced = AIFailure.http(status: 429, body: freeTier)
        XCTAssertEqual(paced.kind, .rateLimited)
        XCTAssertEqual(paced.retryAfter, 20)
        // Anthropic: a ramp limit is a pace; the spend cap shares its type but not its code.
        XCTAssertEqual(kind(429, anthropic("rate_limit_error", "Your organization's usage increased too quickly.", errorCode: "ramp_limit_exceeded")), .rateLimited)
        XCTAssertEqual(kind(429, anthropic("rate_limit_error", "You have reached your API usage limits: your organization has crossed its monthly API usage threshold.", errorCode: "enforced_spend_limit_reached")), .quotaUsedUp)
        // Anthropic: a spend limit the person set comes as a 400.
        XCTAssertEqual(kind(400, anthropic("invalid_request_error", "You have reached your specified API usage limits. You will regain access on 2026-12-31 at 00:00 UTC.")), .quotaUsedUp)
        // OpenAI: a key without the scope for the request.
        XCTAssertEqual(kind(401, openAI("You have insufficient permissions for this operation. Missing scopes: model.request.", type: "invalid_request_error")), .forbidden)
        // No code: a pace message counts before a quota one, since a wrong
        // guess of pace costs one more try and a wrong guess of quota stops
        // the work until the person acts.
        XCTAssertEqual(kind(429, openAI("Too many requests, please slow down")), .rateLimited)
        XCTAssertEqual(kind(429, openAI("You exceeded your current quota, please check your plan and billing details.")), .quotaUsedUp)
        let perMinute = json([["error": ["code": 429, "message": "You exceeded your current quota. Please retry in 36s.", "status": "RESOURCE_EXHAUSTED"]]])
        let gemini = AIFailure.http(status: 429, body: perMinute)
        XCTAssertEqual(gemini.kind, .rateLimited)
        XCTAssertEqual(gemini.retryAfter, 36)
    }

    func testGatewaysByWhatToDo() {
        // new-api and one-api answer a spent allowance with 403, a spent key with 401.
        XCTAssertEqual(kind(403, openAI("用户额度不足, 剩余额度: ＄0.000000", type: "new_api_error", code: "insufficient_user_quota")), .quotaUsedUp)
        XCTAssertEqual(kind(403, openAI("预扣费额度失败", type: "new_api_error", code: "pre_consume_token_quota_failed")), .quotaUsedUp)
        XCTAssertEqual(kind(401, openAI("该令牌额度已用尽", type: "one_api_error")), .quotaUsedUp)
        XCTAssertEqual(kind(401, openAI("无效的令牌", type: "one_api_error")), .badKey)
        // No route for the model: a 503 that names it.
        XCTAssertEqual(kind(503, openAI("当前分组 default 下对于模型 test-model 无可用渠道", type: "new_api_error", code: "model_not_found")), .modelNotFound)
        XCTAssertEqual(kind(503, openAI("当前分组上游负载已饱和，请稍后再试", type: "new_api_error")), .overloaded)
        // A gateway's own pace limit, in Chinese.
        XCTAssertEqual(kind(429, openAI("您已达到请求数限制：1分钟内最多请求60次")), .rateLimited)
        // A key the gateway doesn't let use the model is not a region.
        XCTAssertEqual(kind(403, openAI("该令牌无权使用模型：test-model", type: "one_api_error")), .forbidden)
    }

    func testDetailNeverHoldsTheKey() {
        // OpenAI quotes a half-hidden key; another service may repeat it whole.
        let quoted = AIFailure.http(status: 401, body: openAI("Incorrect API key provided: sk-revie************0000. You can find your API key at https://platform.openai.com/account/api-keys."))
        XCTAssertEqual(quoted.detail, "Incorrect API key provided: sk-•••. You can find your API key at https://platform.openai.com/account/api-keys.")
        let masked = AIFailure.http(status: 401, body: openAI("Invalid key ab12********yz89 for this project"))
        XCTAssertEqual(masked.detail, "Invalid key ••• for this project")
        let repeated = AIFailure.http(status: 401, body: openAI("Key test-key-123456 is not valid"), key: "test-key-123456")
        XCTAssertEqual(repeated.detail, "Key ••• is not valid")
        XCTAssertFalse(AIFailure.network(code: -1009, description: "offline sk-abcdefghij").detail.contains("abcdefghij"))
    }

    func testA403SaysWhetherItIsTheRegionOrTheKey() {
        XCTAssertEqual(kind(403, openAI("Country, region, or territory not supported")), .regionNotServed)
        XCTAssertEqual(kind(403, Data()), .regionNotServed)
        XCTAssertEqual(kind(403, openAI("You are not allowed to use this model with this key")), .forbidden)
        XCTAssertEqual(kind(403, openAI("Project does not have access to model gpt-x")), .forbidden)
        XCTAssertFalse(AIFailure(.regionNotServed).fixesItself)
        XCTAssertFalse(AIFailure(.forbidden).fixesItself)
    }

    func testDetailIsOneShortLine() {
        let long = String(repeating: "word ", count: 200) + "\n\n  end"
        let failure = AIFailure.http(status: 500, body: openAI(long))
        XCTAssertLessThanOrEqual(failure.detail.count, 300)
        XCTAssertFalse(failure.detail.contains("\n"))
        XCTAssertTrue(failure.detail.hasSuffix("…"))
    }

    func testWaitComesFromTheHeaderOrTheWords() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func wait(_ headers: [String: String], _ message: String = "Too fast") -> Double? {
            AIFailure.http(status: 429, headers: headers, body: openAI(message, code: "rate_limit_exceeded"), now: now).retryAfter
        }
        XCTAssertEqual(wait(["Retry-After": "20"]), 20)
        XCTAssertEqual(wait(["retry-after": " 7 "]), 7)
        XCTAssertEqual(wait(["retry-after-ms": "1500"]), 1.5)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        XCTAssertEqual(wait(["Retry-After": formatter.string(from: now.addingTimeInterval(45))]), 45)
        XCTAssertEqual(wait([:], "Please try again in 20s."), 20)
        XCTAssertEqual(wait([:], "Please try again in 1.5s."), 1.5)
        XCTAssertEqual(wait([:], "Please try again in 300ms."), 0.3)
        XCTAssertEqual(wait([:], "Please try again in 1m30s."), 90)
        XCTAssertEqual(wait([:], "Please retry after 12 seconds"), 12)
        XCTAssertNil(wait([:]))
        XCTAssertEqual(wait(["Retry-After": "999999"]), 86_400, "At most a day")
        // Only failures that come right by themselves wait.
        XCTAssertNil(AIFailure.http(status: 401, headers: ["Retry-After": "20"], body: Data()).retryAfter)
        XCTAssertEqual(AIFailure.http(status: 503, headers: ["Retry-After": "5"], body: Data()).retryAfter, 5)
    }

    /// The throttling plan: the longest wait the service names, and for a
    /// limit used up, the time until it is whole again (OpenAI's and
    /// Anthropic's rate-limit headers, as their rate-limit pages give them).
    func testTheWaitIsTheLongestTheServiceNames() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func wait(_ headers: [String: String], _ message: String = "Too fast") -> Double? {
            AIFailure.http(status: 429, headers: headers, body: openAI(message, code: "rate_limit_exceeded"), now: now).retryAfter
        }
        XCTAssertEqual(wait(["Retry-After": "5"], "Please try again in 20s."), 20)
        XCTAssertEqual(wait(["retry-after-ms": "1500", "Retry-After": "2"]), 2)
        // OpenAI: a limit used up is whole again after its reset; one with some left is not waited for.
        let openAIHeaders = [
            "x-ratelimit-remaining-requests": "0", "x-ratelimit-reset-requests": "1s",
            "x-ratelimit-remaining-tokens": "149984", "x-ratelimit-reset-tokens": "6m0s",
        ]
        XCTAssertEqual(wait(openAIHeaders), 1)
        XCTAssertEqual(wait(["x-ratelimit-remaining-tokens": "0", "x-ratelimit-reset-tokens": "6m0s", "Retry-After": "20"]), 360)
        XCTAssertEqual(wait(["x-ratelimit-remaining-project-tokens": "0", "x-ratelimit-reset-project-tokens": "3s"]), 3)
        XCTAssertNil(wait(["x-ratelimit-reset-requests": "1s"]), "no word of what is left: not waited for")
        // Anthropic: the time a limit used up is whole again.
        let plain = ISO8601DateFormatter()
        let fractions = ISO8601DateFormatter()
        fractions.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let requestsUsedUp = [
            "retry-after": "4", "anthropic-ratelimit-requests-remaining": "0",
            "anthropic-ratelimit-requests-reset": plain.string(from: now.addingTimeInterval(45)),
        ]
        XCTAssertEqual(wait(requestsUsedUp), 45)
        let tokensLeft = [
            "retry-after": "4", "anthropic-ratelimit-tokens-remaining": "3000",
            "anthropic-ratelimit-tokens-reset": plain.string(from: now.addingTimeInterval(45)),
        ]
        XCTAssertEqual(wait(tokensLeft), 4)
        let inputUsedUp = [
            "anthropic-ratelimit-input-tokens-remaining": "0",
            "anthropic-ratelimit-input-tokens-reset": fractions.string(from: now.addingTimeInterval(12.5)),
        ]
        XCTAssertEqual(wait(inputUsedUp) ?? 0, 12.5, accuracy: 0.001)
        let past = ["anthropic-ratelimit-requests-remaining": "0", "anthropic-ratelimit-requests-reset": plain.string(from: now.addingTimeInterval(-30))]
        XCTAssertEqual(wait(past), 0, "a time gone by: no wait")
        // OpenAI's spans.
        XCTAssertEqual(AIFailure.duration("1h2m3.5s") ?? 0, 3723.5, accuracy: 0.000_1)
        XCTAssertEqual(AIFailure.duration("20ms") ?? 0, 0.02, accuracy: 0.000_1)
        XCTAssertEqual(AIFailure.duration("6m"), 360)
        XCTAssertNil(AIFailure.duration("soon"))
        XCTAssertNil(AIFailure.duration("5"))
        XCTAssertNil(AIFailure.duration(""))
    }

    func testNetworkErrorsByWhatToDo() {
        XCTAssertEqual(AIFailure.network(code: -1009).kind, .offline)
        XCTAssertEqual(AIFailure.network(code: -1005).kind, .offline)
        XCTAssertEqual(AIFailure.network(code: -1020).kind, .offline)
        let slow = AIFailure.network(code: -1001, description: "The request timed out.", waited: 30)
        XCTAssertEqual(slow.kind, .timedOut)
        XCTAssertEqual(slow.waited, 30)
        XCTAssertEqual(slow.detail, "The request timed out.")
        XCTAssertEqual(AIFailure.network(code: -1022).kind, .insecureAddress)
        XCTAssertEqual(AIFailure.network(code: -1003).kind, .cannotConnect)
        XCTAssertEqual(AIFailure.network(code: -1004).kind, .cannotConnect)
        XCTAssertEqual(AIFailure.network(code: -1200).kind, .cannotConnect)
        XCTAssertEqual(AIFailure.network(code: -1202).kind, .cannotConnect)
        XCTAssertEqual(AIFailure.network(code: -1011).kind, .serverError)
        XCTAssertEqual(AIFailure.network(code: -1017).kind, .badAnswer)
        // A connection dropped after a long wait is a busy service's queue closing.
        XCTAssertEqual(AIFailure.network(code: -1005, waited: 600).kind, .overloaded)
        XCTAssertEqual(AIFailure.network(code: -1005, waited: 3).kind, .offline)
        // A login the system was asked for (a proxy's too) says nothing about the key.
        XCTAssertEqual(AIFailure.network(code: -1012).kind, .cannotConnect)
        XCTAssertEqual(AIFailure.network(code: -1013).kind, .cannotConnect)
        XCTAssertEqual(AIFailure.network(code: -1009).networkCode, -1009)
    }

    func testReadingAnyErrorKeepsCancellationApart() throws {
        XCTAssertEqual(try AIFailure.reading(URLError(.notConnectedToInternet)).kind, .offline)
        XCTAssertEqual(try AIFailure.reading(URLError(.timedOut), waited: 12).waited, 12)
        XCTAssertEqual(try AIFailure.reading(NSError(domain: NSURLErrorDomain, code: -1022)).kind, .insecureAddress)
        let already = AIFailure(.badKey, status: 401)
        XCTAssertEqual(try AIFailure.reading(already), already)
        XCTAssertThrowsError(try AIFailure.reading(URLError(.cancelled))) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertThrowsError(try AIFailure.reading(CancellationError())) { error in
            XCTAssertTrue(error is CancellationError)
        }
        struct Odd: Error {}
        XCTAssertEqual(try AIFailure.reading(Odd()).kind, .other)
    }

    func testWhichFailuresComeRightByThemselves() {
        let byThemselves: Set<AIFailure.Kind> = [
            .offline, .timedOut, .rateLimited, .periodQuotaExhausted, .serverError, .overloaded,
        ]
        for kind in AIFailure.Kind.allCases {
            XCTAssertEqual(AIFailure(kind).fixesItself, byThemselves.contains(kind), "\(kind)")
        }
    }

    func testThePauseBeforeAskingAgain() {
        XCTAssertEqual(AIFailure(.rateLimited, retryAfter: 20).pauseBeforeAskingAgain(), 20)
        XCTAssertEqual(AIFailure(.rateLimited, retryAfter: 0.3).pauseBeforeAskingAgain(), 1)
        XCTAssertEqual(AIFailure(.rateLimited, retryAfter: 1.5).pauseBeforeAskingAgain(), 2)
        XCTAssertEqual(AIFailure(.serverError).pauseBeforeAskingAgain(), 20, "No wait named: the usual one")
        XCTAssertEqual(AIFailure(.offline).pauseBeforeAskingAgain(usual: 5), 5)
        XCTAssertNil(AIFailure(.rateLimited, retryAfter: 3_600).pauseBeforeAskingAgain(), "Longer than anyone waits with a screen open")
        XCTAssertEqual(AIFailure(.rateLimited, retryAfter: 3_600).pauseBeforeAskingAgain(longest: 86_400), 3_600)
        XCTAssertNil(AIFailure(.badKey).pauseBeforeAskingAgain())
        XCTAssertNil(AIFailure(.quotaUsedUp, retryAfter: 20).pauseBeforeAskingAgain(), "Only the person can fix it")
        XCTAssertNil(AIFailure(.periodQuotaExhausted, retryAfter: 20).pauseBeforeAskingAgain(), "Rolling plan quota cools down instead of short countdown")
    }

    func testDomesticVendorCodesAndPeriodQuotaClassification() {
        // Zhipu GLM error codes: 1302/1303/1305 short rate limit, 1304 daily quota, 1113 arrears, 1001 auth.
        XCTAssertEqual(kind(429, openAI("并发数过高，请降低并发", code: "1302")), .rateLimited)
        XCTAssertEqual(kind(429, openAI("请求过多，请稍后重试", code: "1305")), .rateLimited)
        XCTAssertEqual(kind(429, openAI("该API已达今日调用次数限额", code: "1304")), .periodQuotaExhausted)
        XCTAssertEqual(kind(400, openAI("您的账户已欠费，请充值后重试", code: "1113")), .noBalance)
        XCTAssertEqual(kind(401, openAI("Token已过期", code: "1001")), .badKey)

        // MiniMax native base_resp envelope: 2045 rate limit, 2056–2062 period window quota, 2049 auth, 1008 balance.
        let miniMaxRate = json(["base_resp": ["status_code": 2045, "status_msg": "rate limit exceeded"]])
        XCTAssertEqual(kind(429, miniMaxRate), .rateLimited)
        for code in [2056, 2058, 2060, 2062] {
            let body = json(["base_resp": ["status_code": code, "status_msg": "M Plan 5-hour quota window exhausted"]])
            XCTAssertEqual(kind(429, body), .periodQuotaExhausted, "MiniMax code \(code)")
        }
        let miniMaxAuth = json(["base_resp": ["status_code": 2049, "status_msg": "invalid api key"]])
        XCTAssertEqual(kind(401, miniMaxAuth), .badKey)
        let miniMaxBalance = json(["base_resp": ["status_code": 1008, "status_msg": "insufficient balance"]])
        XCTAssertEqual(kind(400, miniMaxBalance), .noBalance)

        // MiniMax HTTP 200 carrying base_resp error (no choices) is classified cleanly by AIService.text.
        let endpoint = AIEndpoint(
            style: .openAICompatible,
            url: URL(string: "https://api.minimaxi.com/v1/chat/completions")!,
            apiKey: "sk-cp-test",
            model: "MiniMax-M1"
        )
        let http200Window = json(["base_resp": ["status_code": 2056, "status_msg": "5-hour usage window exhausted"]])
        XCTAssertThrowsError(try AIService.text(status: 200, body: http200Window, endpoint: endpoint)) { error in
            XCTAssertEqual((error as? AIFailure)?.kind, .periodQuotaExhausted)
        }

        // Baidu Qianfan: 17 daily limit -> periodQuotaExhausted; 18/336501 -> rateLimited; 110 -> badKey.
        XCTAssertEqual(kind(429, json(["error_code": 17, "error_msg": "Open api daily request limit reached"])), .periodQuotaExhausted)
        XCTAssertEqual(kind(429, json(["error_code": 18, "error_msg": "Open api qps request limit reached"])), .rateLimited)
        XCTAssertEqual(kind(401, json(["error_code": 110, "error_msg": "Access token invalid"])), .badKey)

        // Exact numeric code matching must not false-match substrings like "1700".
        XCTAssertEqual(kind(400, openAI("Invalid parameter", code: "1700")), .badRequest)

        // Alibaba Bailian / Coding Plan rolling window phrases vs FreeTierOnly vs short 429 vs invalid key.
        XCTAssertEqual(kind(429, openAI("已达每 5 小时调用上限，请等额度重置后再试", code: "Throttling.AllocationQuota")), .periodQuotaExhausted)
        XCTAssertEqual(kind(403, openAI("The free tier of the model has been exhausted.", code: "AllocationQuota.FreeTierOnly")), .quotaUsedUp)
        XCTAssertEqual(kind(429, openAI("Requests rate limit exceeded", code: "Throttling.RateQuota")), .rateLimited)
        XCTAssertEqual(kind(429, openAI("You have reached your weekly quota limit. Please wait for reset.")), .periodQuotaExhausted)
        XCTAssertEqual(kind(401, openAI("Invalid API-key provided.", code: "InvalidApiKey")), .badKey)

        // Code 1002: Zhipu HTTP 400 auth failure -> .badKey; MiniMax rate limit (including TPM "tokens") -> .rateLimited.
        XCTAssertEqual(kind(400, openAI("认证失败，无效的令牌", code: "1002")), .badKey)
        XCTAssertEqual(kind(401, openAI("Token expired", code: "1002")), .badKey)
        XCTAssertEqual(kind(429, json(["base_resp": ["status_code": 1002, "status_msg": "rate limit exceeded"]])), .rateLimited)
        XCTAssertEqual(kind(429, json(["base_resp": ["status_code": 1002, "status_msg": "too many tokens per minute"]])), .rateLimited)

        // Plan & vendor key prefixes (`tp-`, `bce-v3/`, `AIza`) are redacted from error details.
        let tpRedacted = AIFailure.http(status: 401, body: openAI("Invalid key tp-abcdef123456"))
        XCTAssertFalse(tpRedacted.detail.contains("abcdef123456"))
        let bceRedacted = AIFailure.http(status: 401, body: openAI("Invalid key bce-v3/ALTAK-123456/secret"))
        XCTAssertFalse(bceRedacted.detail.contains("ALTAK-123456"))
        let geminiRedacted = AIFailure.http(status: 400, body: openAI("API key not valid: AIzaSyTestKey123456"))
        XCTAssertFalse(geminiRedacted.detail.contains("TestKey123456"))
        XCTAssertTrue(geminiRedacted.detail.contains("AIza•••"))
    }

    func testLogsCarryOnlyTheCode() {
        let key = AIFailure.http(status: 401, body: openAI("Incorrect API key provided: sk-test****0000."))
        XCTAssertEqual((key as NSError).domain, "AI")
        XCTAssertEqual((key as NSError).code, 401)
        XCTAssertEqual((AIFailure.network(code: -1009) as NSError).code, -1009)
        let event = DiagnosticEvent(.ai, "ai-request-failed", error: key)
        XCTAssertEqual(event.errorText, "AI/401")
        XCTAssertFalse(event.line.contains("sk-"))
        XCTAssertNil(event.said, "Only an AI failure's own event carries words")
    }

    func testDiagnosticsGetOnlyThePlainWordsOfWhatTheServiceSaid() {
        // OpenAI's wrong key: no part of the key and no address stays.
        let key = AIFailure.http(status: 401, body: openAI(
            "Incorrect API key provided: sk-test****0000. You can find your API key at https://platform.openai.com/account/api-keys.",
            type: "invalid_request_error", code: "invalid_api_key"
        ))
        XCTAssertEqual(key.diagnosticWords(), "Incorrect API key provided: … You can find your API key at …")
        // The key itself when a service repeats it whole (its mask stays), and short masks.
        let repeated = AIFailure.http(status: 401, body: openAI("Invalid key test-key-0000 (xa***cd) for this account"), key: "test-key-0000")
        XCTAssertEqual(repeated.diagnosticWords(), "Invalid key ••• (…) for this account")
        // A gateway's code and Chinese words stay; its key in brackets doesn't.
        let gateway = AIFailure(.quotaUsedUp, status: 403, detail: "该令牌额度已用尽 TokenStatusExhausted[sk-abc***xyz]")
        XCTAssertEqual(gateway.diagnosticWords(), "该令牌额度已用尽 TokenStatusExhausted[…]")
        let wait = AIFailure(.rateLimited, status: 429, detail: "请求过于频繁，请60秒后再试 (rate_limit_exceeded, 20s)")
        XCTAssertEqual(wait.diagnosticWords(), "请求过于频繁，请60秒后再试 (rate_limit_exceeded, 20s)")

        // Account IDs, project numbers, addresses and hosts.
        let account = AIFailure(.forbidden, status: 403, detail: "Blocked for org-AbCdEf123456 (someone@example.com, 203.0.113.7, fe80::1).")
        XCTAssertEqual(account.diagnosticWords(), "Blocked for … (…).")
        let project = AIFailure(.forbidden, status: 403, detail: "Consumer project 123456789012 has been suspended, see https://console.example.com/apis?project=123456789012")
        XCTAssertEqual(project.diagnosticWords(), "Consumer project … has been suspended, see …?project=…")
        let model = AIFailure(.modelNotFound, status: 404, detail: "The model ft:gpt-4o-mini:synthetic-studio::abc123 does not exist")
        XCTAssertEqual(model.diagnosticWords(), "The model … does not exist")
        let page = AIFailure.http(status: 502, body: Data("<html><title>relay.example.dev | 502: Bad gateway</title></html>".utf8))
        XCTAssertEqual(page.diagnosticWords(), "… | 502: Bad gateway")
        // The system's network words name the host and add nothing to the code.
        let certificate = AIFailure.network(code: -1202, description: "The certificate for this server is invalid. You might be connecting to a server that is pretending to be “relay.example.dev”.")
        XCTAssertNil(certificate.diagnosticWords())

        // Quoted names, values after "=", account numbers, control characters.
        let quoted = AIFailure(.cannotConnect, status: 502, detail: "Host 'synthetic-mac-mini' not found, see `relay-box` or “home server”")
        XCTAssertEqual(quoted.diagnosticWords(), "Host '…' not found, see `…` or “…”")
        let apostrophes = AIFailure(.cannotConnect, status: 502, detail: "Host 'Synthetic's Mac' or ‘Synthetic’s MacBook Pro’ not found, and it isn't 'up'")
        XCTAssertEqual(apostrophes.diagnosticWords(), "Host '…' or ‘…’ not found, and it isn't '…'")
        let budget = AIFailure(.quotaUsedUp, status: 400, detail: "Budget has been exceeded! User=synthetic Current cost: 1.2, Max budget: 1.0, key_alias = Synthetic")
        XCTAssertEqual(budget.diagnosticWords(), "Budget has been exceeded! User=… Current cost: 1.2, Max budget: 1.0, key_alias =…")
        let numbers = AIFailure(.quotaUsedUp, status: 403, detail: "Request for user 123456 refused (account: 42, user_id: 4242, userId 4243, org 4245); 用户 77 额度不足")
        XCTAssertEqual(numbers.diagnosticWords(), "Request for user … refused (account: …, user_id: …, userId …, org …); 用户 … 额度不足")
        let controls = AIFailure(.badRequest, status: 400, detail: "Bad \u{202E} request \u{1B}[x \u{200B}here")
        XCTAssertEqual(controls.diagnosticWords(), "Bad request [x here")
        // A long sentence in Chinese is a run of letters and stays, Latin words in it too.
        let long = "您的账户余额不足请先充值后再试如有疑问请联系管理员或者查看帮助文档了解更多关于额度和计费的说明"
        XCTAssertEqual(AIFailure(.noBalance, status: 402, detail: long).diagnosticWords(), long)
        let mixed = "您的API密钥无效请到控制台重新生成一个新的密钥然后在设置里粘贴进去再试一次如果还是不行请联系我们"
        XCTAssertEqual(AIFailure(.badKey, status: 401, detail: mixed).diagnosticWords(), mixed)
        let joined = AIFailure(.noBalance, status: 402, detail: "Error: 余额不足.请充值后重试 剩余额度:＄0.000000")
        XCTAssertEqual(joined.diagnosticWords(), "Error: 余额不足.请充值后重试 剩余额度:＄0.000000")
        // Accented Latin letters are Latin: mixed with digits, the word goes.
        XCTAssertEqual(AIFailure(.forbidden, status: 403, detail: "Denied for Zoë2024 and José123").diagnosticWords(), "Denied for … and …")
        // An address's path is not a disk's: the words after it stay.
        let route = AIFailure(.addressNotFound, status: 404, detail: "Invalid URL (POST /v1/chat/completions). Please check your base URL.")
        XCTAssertEqual(route.diagnosticWords(), "Invalid URL (POST …). Please check your base URL.")

        // A path goes whole: spaces, apostrophes and brackets in folder names.
        let path = AIFailure(.other, detail: "Couldn't write /Volumes/Synthetic/Anna's Drive/My Library (2)/ZZSECRET.log")
        XCTAssertEqual(path.diagnosticWords(), "Couldn't write …")
        let windows = AIFailure(.other, detail: #"Couldn't open "C:\Synthetic\ZZSECRET.txt" or D:/Synthetic Files/x or \\nas\share\x"#)
        XCTAssertEqual(windows.diagnosticWords(), #"Couldn't open "…" or …"#)
        let linux = AIFailure(.other, detail: "Couldn't read /mnt/Synthetic Disk/ZZSECRET or ~/Synthetic Notes/x")
        XCTAssertEqual(linux.diagnosticWords(), "Couldn't read …")

        // A model's own words never go.
        XCTAssertNil(AIFailure(.refused, status: 200, detail: "I can't help with that").diagnosticWords())
        XCTAssertEqual(
            AIFailure.badAnswer("The answer has no JSON object with the note's fields", answer: "Sure! Here you go").diagnosticWords(),
            "The answer has no JSON object with the note's fields"
        )
        // Nothing left to say.
        XCTAssertNil(AIFailure(.notSetUp).diagnosticWords())
        XCTAssertNil(AIFailure(.other, detail: "/Volumes/Synthetic/ZZSECRET").diagnosticWords())
        XCTAssertNil(AIFailure(.other, detail: "kQzVxwPd 20251205123456789").diagnosticWords())
    }

    func testAFailureIsKeptAndReadBack() throws {
        let failure = AIFailure(.rateLimited, status: 429, retryAfter: 20, model: "m", detail: "Too fast")
        let data = try JSONEncoder().encode(failure)
        XCTAssertEqual(try JSONDecoder().decode(AIFailure.self, from: data), failure)
    }
}
