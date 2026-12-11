"""Unit and loopback tests for transient-failure retries in scripts/asc_testflight.mjs.

Verifies bounded exponential backoff + jitter recovery from real TCP socket
drops (`TypeError: fetch failed`), timeouts (`AbortError`/`TimeoutError`),
and transient HTTP 429/5xx responses without weakening any existing tests.
"""
from __future__ import annotations

import json
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ASC_SCRIPT = ROOT / "scripts" / "asc_testflight.mjs"


class AscTestFlightRetryTests(unittest.TestCase):
    def _run_node(self, script: str) -> subprocess.CompletedProcess[str]:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is not installed in this environment")
        result = subprocess.run(
            [node, "--input-type=module", "-e", script],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(
            result.returncode,
            0,
            f"Node test failed (rc={result.returncode}):\nSTDOUT:\n{result.stdout}\nSTDERR:\n{result.stderr}",
        )
        return result

    def test_retry_recovery_from_fetch_failed_timeouts_and_transient_http(self):
        test_js = f"""
import assert from "node:assert/strict";
import {{ generateKeyPairSync }} from "node:crypto";
import {{
  assignInternalGroup,
  createAscClient,
  isIdempotentRequest,
  isTransientNetworkError,
  parseRetryAfterMs,
}} from {json.dumps(ASC_SCRIPT.as_uri())};

const {{ privateKey }} = generateKeyPairSync("ec", {{ namedCurve: "P-256" }});
const baseCreds = {{
  keyId: "TESTKEY123",
  issuerId: "11111111-2222-3333-4444-555555555555",
  privateKeyPem: privateKey,
}};

function jsonResponse(status, body, headers = {{}}) {{
  return new Response(JSON.stringify(body), {{
    status,
    headers: {{ "content-type": "application/json", ...headers }},
  }});
}}

// 1. Helper classification checks.
assert.equal(isIdempotentRequest("GET", "/builds?filter[app]=1"), true);
assert.equal(isIdempotentRequest("POST", "/betaGroups/g-1/relationships/builds"), true);
assert.equal(
  isIdempotentRequest("POST", "https://api.appstoreconnect.apple.com/v1/betaGroups/g-1/relationships/builds"),
  true,
);
assert.equal(isIdempotentRequest("POST", "/bundleIds"), false);
assert.equal(isIdempotentRequest("POST", "/bundleIdCapabilities"), false);

assert.equal(isTransientNetworkError(new TypeError("fetch failed")), true);
assert.equal(
  isTransientNetworkError(
    Object.assign(new TypeError("fetch failed"), {{
      cause: Object.assign(new Error("read ECONNRESET"), {{ code: "ECONNRESET" }}),
    }}),
  ),
  true,
);
assert.equal(
  isTransientNetworkError(Object.assign(new Error("connect"), {{ code: "ETIMEDOUT" }})),
  true,
);
assert.equal(
  isTransientNetworkError(Object.assign(new Error("dns"), {{ code: "EAI_AGAIN" }})),
  true,
);
assert.equal(
  isTransientNetworkError(Object.assign(new Error("socket"), {{ code: "UND_ERR_SOCKET" }})),
  true,
);
assert.equal(
  isTransientNetworkError(Object.assign(new Error("aborted"), {{ name: "AbortError" }})),
  true,
);
assert.equal(isTransientNetworkError(new TypeError("Invalid URL")), false);
assert.equal(isTransientNetworkError(new Error("non-transient bug")), false);

assert.equal(parseRetryAfterMs("3"), 3000);
assert.equal(parseRetryAfterMs("0"), 0);
assert.equal(parseRetryAfterMs("not-a-date"), null);
assert.equal(
  parseRetryAfterMs("Wed, 21 Oct 2026 07:28:05 GMT", Date.parse("Wed, 21 Oct 2026 07:28:00 GMT")),
  5000,
);

// 2. GET recovers from TypeError: fetch failed with bounded exponential backoff + jitter & warning logs.
{{
  let calls = 0;
  const sleeps = [];
  const logs = [];
  const api = createAscClient({{
    ...baseCreds,
    maxAttempts: 4,
    baseDelayMs: 100,
    maxDelayMs: 5000,
    random: () => 0.5, // +12.5% jitter -> 113ms, 225ms
    sleep: async (ms) => sleeps.push(ms),
    log: (line) => logs.push(line),
    fetchImpl: async () => {{
      calls += 1;
      if (calls === 1) {{
        const err = new TypeError("fetch failed");
        err.cause = Object.assign(new Error("read ECONNRESET"), {{ code: "ECONNRESET" }});
        throw err;
      }}
      if (calls === 2) {{
        const err = new TypeError("fetch failed");
        err.cause = Object.assign(new Error("other side closed"), {{ code: "UND_ERR_SOCKET" }});
        throw err;
      }}
      return jsonResponse(200, {{ data: [{{ id: "b-1", attributes: {{ processingState: "VALID" }} }}] }});
    }},
  }});

  const res = await api("GET", "/builds?filter[version]=500");
  assert.equal(calls, 3);
  assert.deepEqual(sleeps, [113, 225]);
  assert.equal(res.data[0].id, "b-1");
  assert.equal(logs.length, 2);
  assert.match(logs[0], /^asc: transient error \\(GET \\/builds\\?filter\\[version\\]=500: fetch failed \\(ECONNRESET\\)\\), retrying attempt 2\\/4 in 113ms$/);
  assert.match(logs[1], /^asc: transient error \\(GET \\/builds\\?filter\\[version\\]=500: fetch failed \\(UND_ERR_SOCKET\\)\\), retrying attempt 3\\/4 in 225ms$/);
}}

// 3. GET recovers from HTTP 503 and 429 (respecting Retry-After and capping cleanly).
{{
  let calls = 0;
  const sleeps = [];
  const logs = [];
  const api = createAscClient({{
    ...baseCreds,
    maxAttempts: 4,
    baseDelayMs: 10,
    maxDelayMs: 1500,
    random: () => 0,
    sleep: async (ms) => sleeps.push(ms),
    log: (line) => logs.push(line),
    fetchImpl: async () => {{
      calls += 1;
      if (calls === 1) return jsonResponse(503, {{ errors: [{{ detail: "Service Unavailable" }}] }});
      if (calls === 2) return jsonResponse(429, {{ errors: [{{ detail: "Rate Limited" }}] }}, {{ "retry-after": "1" }});
      if (calls === 3) return jsonResponse(429, {{ errors: [{{ detail: "Rate Limited" }}] }}, {{ "retry-after": "3600" }});
      return jsonResponse(200, {{ data: [{{ id: "app-1" }}] }});
    }},
  }});

  const res = await api("GET", "/apps");
  assert.equal(calls, 4);
  assert.deepEqual(sleeps, [10, 1000, 1500]);
  assert.equal(res.data[0].id, "app-1");
  assert.equal(logs.length, 3);
  assert.match(logs[0], /HTTP 503\\), retrying attempt 2\\/4 in 10ms/);
  assert.match(logs[1], /HTTP 429, Retry-After=1\\), retrying attempt 3\\/4 in 1000ms/);
  assert.match(logs[2], /HTTP 429, Retry-After=3600\\), retrying attempt 4\\/4 in 1500ms/);
}}

// 4. Exhausted retries on persistent TypeError: fetch failed and persistent HTTP 503 throw cleanly.
{{
  let calls = 0;
  const sleeps = [];
  const api = createAscClient({{
    ...baseCreds,
    maxAttempts: 4,
    baseDelayMs: 10,
    maxDelayMs: 1000,
    random: () => 0,
    sleep: async (ms) => sleeps.push(ms),
    log: () => {{}},
    fetchImpl: async () => {{
      calls += 1;
      throw new TypeError("fetch failed");
    }},
  }});
  await assert.rejects(api("GET", "/builds"), /fetch failed/);
  assert.equal(calls, 4);
  assert.deepEqual(sleeps, [10, 20, 40]);
}}
{{
  let calls = 0;
  const sleeps = [];
  const api = createAscClient({{
    ...baseCreds,
    maxAttempts: 4,
    baseDelayMs: 5,
    random: () => 0,
    sleep: async (ms) => sleeps.push(ms),
    log: () => {{}},
    fetchImpl: async () => {{
      calls += 1;
      return jsonResponse(503, {{ errors: [{{ status: "503" }}] }});
    }},
  }});
  await assert.rejects(
    api("GET", "/builds"),
    (err) => err.status === 503,
  );
  assert.equal(calls, 4);
  assert.deepEqual(sleeps, [5, 10, 20]);
}}

// 5. Non-retryable HTTP statuses (400/401/403/404) and non-idempotent POST 503 fail fast without retry.
for (const status of [400, 401, 403, 404]) {{
  let calls = 0;
  const sleeps = [];
  const api = createAscClient({{
    ...baseCreds,
    baseDelayMs: 5,
    sleep: async (ms) => sleeps.push(ms),
    log: () => {{}},
    fetchImpl: async () => {{
      calls += 1;
      return jsonResponse(status, {{ errors: [{{ status: String(status) }}] }});
    }},
  }});
  await assert.rejects(api("GET", "/builds"), (err) => err.status === status);
  assert.equal(calls, 1, `HTTP ${{status}} must not be retried`);
  assert.deepEqual(sleeps, []);
}}
{{
  let calls = 0;
  const sleeps = [];
  const api = createAscClient({{
    ...baseCreds,
    baseDelayMs: 5,
    sleep: async (ms) => sleeps.push(ms),
    log: () => {{}},
    fetchImpl: async () => {{
      calls += 1;
      return jsonResponse(503, {{ errors: [{{ detail: "unavailable" }}] }});
    }},
  }});
  await assert.rejects(api("POST", "/bundleIds", {{ data: {{}} }}), (err) => err.status === 503);
  assert.equal(calls, 1, "Non-idempotent POST must not retry HTTP 503");
  assert.deepEqual(sleeps, []);
}}
{{
  // Non-idempotent POST DOES retry a pre-response network error before any response is received.
  let calls = 0;
  const sleeps = [];
  const api = createAscClient({{
    ...baseCreds,
    baseDelayMs: 5,
    random: () => 0,
    sleep: async (ms) => sleeps.push(ms),
    log: () => {{}},
    fetchImpl: async () => {{
      calls += 1;
      if (calls === 1) throw new TypeError("fetch failed");
      return jsonResponse(201, {{ data: {{ id: "bid-1" }} }});
    }},
  }});
  const created = await api("POST", "/bundleIds", {{ data: {{}} }});
  assert.equal(calls, 2);
  assert.deepEqual(sleeps, [5]);
  assert.equal(created.data.id, "bid-1");
}}

// 6. Request timeout (AbortSignal) triggers transient retry and recovers.
{{
  let calls = 0;
  const sleeps = [];
  const api = createAscClient({{
    ...baseCreds,
    maxAttempts: 3,
    baseDelayMs: 5,
    requestTimeoutMs: 25,
    random: () => 0,
    sleep: async (ms) => sleeps.push(ms),
    log: () => {{}},
    fetchImpl: async (_url, init) => {{
      calls += 1;
      if (calls === 1) {{
        return await new Promise((_resolve, reject) => {{
          init.signal.addEventListener("abort", () => reject(init.signal.reason), {{ once: true }});
        }});
      }}
      return jsonResponse(200, {{ data: [{{ id: "b-timeout-ok" }}] }});
    }},
  }});
  const res = await api("GET", "/builds");
  assert.equal(calls, 2);
  assert.deepEqual(sleeps, [5]);
  assert.equal(res.data[0].id, "b-timeout-ok");
}}

// 7. End-to-end assignInternalGroup survives NOT_LISTED_YET polling + fetch failed + HTTP 503 + relationship drop.
{{
  let buildCalls = 0;
  let attachCalls = 0;
  const logs = [];
  const api = createAscClient({{
    ...baseCreds,
    maxAttempts: 4,
    baseDelayMs: 1,
    random: () => 0,
    sleep: async () => {{}},
    log: (line) => logs.push(line),
    fetchImpl: async (url, init) => {{
      const parsed = new URL(url);
      if (init.method === "GET" && parsed.pathname.endsWith("/apps")) {{
        return jsonResponse(200, {{
          data: [{{ id: "app-1", attributes: {{ name: "Moments", bundleId: "com.momentsphotomemory.Moments" }} }}],
        }});
      }}
      if (init.method === "GET" && parsed.pathname.endsWith("/builds")) {{
        buildCalls += 1;
        if (buildCalls <= 3) return jsonResponse(200, {{ data: [] }});
        if (buildCalls === 4) throw new TypeError("fetch failed");
        if (buildCalls === 5) return jsonResponse(503, {{ errors: [{{ detail: "upstream timeout" }}] }});
        return jsonResponse(200, {{
          data: [{{ id: "b-540", attributes: {{ version: "540", processingState: "VALID" }} }}],
        }});
      }}
      if (init.method === "GET" && parsed.pathname.endsWith("/betaGroups")) {{
        return jsonResponse(200, {{
          data: [{{ id: "g-int", attributes: {{ name: "Moments Internal", isInternalGroup: true, hasAccessToAllBuilds: false }} }}],
        }});
      }}
      if (init.method === "POST" && parsed.pathname.endsWith("/betaGroups/g-int/relationships/builds")) {{
        attachCalls += 1;
        if (attachCalls === 1) throw new TypeError("fetch failed");
        if (attachCalls === 2) return jsonResponse(503, {{ errors: [{{ detail: "try again" }}] }});
        return new Response(null, {{ status: 204 }});
      }}
      throw new Error(`Unexpected request: ${{init.method}} ${{url}}`);
    }},
  }});

  const result = await assignInternalGroup({{
    api,
    buildNumber: "540",
    internalGroup: "Moments Internal",
    pollSeconds: 1,
    sleep: async () => {{}},
    log: (line) => logs.push(line),
    summaryPath: "",
  }});
  assert.deepEqual(result, {{ assigned: true, groupId: "g-int", buildId: "b-540" }});
  assert.equal(buildCalls, 6);
  assert.equal(attachCalls, 3);
  assert.equal(
    logs.some((line) => line.includes("asc: transient error") && line.includes("fetch failed")),
    true,
  );
  assert.equal(
    logs.some((line) => line.includes("asc: transient error") && line.includes("HTTP 503")),
    true,
  );
}}

console.log("ASC_RETRY_MOCK_TESTS_OK");
"""
        run = self._run_node(test_js)
        self.assertIn("ASC_RETRY_MOCK_TESTS_OK", run.stdout)

    def test_real_fetch_recovers_from_loopback_socket_reset_and_503(self):
        test_js = f"""
import assert from "node:assert/strict";
import {{ generateKeyPairSync }} from "node:crypto";
import {{ createServer }} from "node:http";
import {{ createAscClient }} from {json.dumps(ASC_SCRIPT.as_uri())};

const {{ privateKey }} = generateKeyPairSync("ec", {{ namedCurve: "P-256" }});

let attempt = 0;
const server = createServer((req, res) => {{
  attempt += 1;
  if (attempt === 1) {{
    // Abrupt TCP drop causes Node's native fetch to throw TypeError: fetch failed.
    req.socket.destroy();
    return;
  }}
  if (attempt === 2) {{
    res.writeHead(503, {{ "Content-Type": "application/json" }});
    res.end(JSON.stringify({{ errors: [{{ detail: "transient 503" }}] }}));
    return;
  }}
  res.writeHead(200, {{ "Content-Type": "application/json" }});
  res.end(JSON.stringify({{ data: [{{ id: "b-loopback", attributes: {{ processingState: "VALID" }} }}] }}));
}});

await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const {{ port }} = server.address();

try {{
  const logs = [];
  const api = createAscClient({{
    keyId: "TESTKEY123",
    issuerId: "11111111-2222-3333-4444-555555555555",
    privateKeyPem: privateKey,
    maxAttempts: 4,
    baseDelayMs: 5,
    maxDelayMs: 100,
    log: (line) => logs.push(line),
  }});

  const result = await api("GET", `http://127.0.0.1:${{port}}/v1/builds?filter[version]=999`);
  assert.equal(attempt, 3);
  assert.equal(result.data[0].id, "b-loopback");
  assert.equal(logs.length, 2);
  assert.match(logs[0], /asc: transient error \\(.*fetch failed.*\\), retrying attempt 2\\/4/);
  assert.match(logs[1], /asc: transient error \\(.*HTTP 503\\), retrying attempt 3\\/4/);
  console.log("ASC_RETRY_LOOPBACK_OK");
}} finally {{
  await new Promise((resolve) => server.close(resolve));
}}
"""
        run = self._run_node(test_js)
        self.assertIn("ASC_RETRY_LOOPBACK_OK", run.stdout)


if __name__ == "__main__":
    unittest.main()
