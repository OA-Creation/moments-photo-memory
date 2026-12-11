#!/usr/bin/env node
// Zero-dependency App Store Connect API helper for Moments iOS (MomentsPhone).
//
// Commands:
//   node scripts/asc_testflight.mjs ensure-bundle-id [--bundle-id ID] [--name NAME] [--platform UNIVERSAL|IOS|MAC_OS] [--dry-run]
//   node scripts/asc_testflight.mjs check-build --build-number N [--bundle-id ID] [--wait] [--timeout-minutes M] [--poll-seconds S]
//   node scripts/asc_testflight.mjs assign-internal-group --build-number N [--bundle-id ID] [--internal-group NAME] [--timeout-minutes M] [--poll-seconds S]
//
// Environment:
//   ASC_KEY_ID      App Store Connect API Key ID
//   ASC_ISSUER_ID   App Store Connect Issuer ID (UUID)
//   ASC_KEY_PATH    Absolute path to AuthKey_<ASC_KEY_ID>.p8
//
// Hard security boundaries:
//   - Internal TestFlight groups ONLY: strictly requires attributes.isInternalGroup === true.
//   - Never creates or targets external groups, never enables public links,
//     and never submits builds for external Beta App Review.
//   - When no internal group name is configured, leaves tester assignment untouched.

import { createPrivateKey, sign } from "node:crypto";
import { appendFileSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const ASC_API_BASE = "https://api.appstoreconnect.apple.com/v1";
export const DEFAULT_BUNDLE_ID = "com.momentsphotomemory.Moments";
export const DEFAULT_APP_NAME = "Moments";
export const NO_INTERNAL_GROUP_MESSAGE =
  "IPA 已上传内部 TestFlight，当前未指定内部测试组，不会自动分发给任何测试员";

const b64url = (value) => Buffer.from(value).toString("base64url");

export function createAscJwt({
  keyId,
  issuerId,
  privateKeyPem,
  nowSeconds = Math.floor(Date.now() / 1000),
  ttlSeconds = 15 * 60,
}) {
  if (!keyId) throw new Error("ASC_KEY_ID is required");
  if (!issuerId) throw new Error("ASC_ISSUER_ID is required");
  if (!privateKeyPem) throw new Error("ASC private key is required");

  const key =
    typeof privateKeyPem === "string" || Buffer.isBuffer(privateKeyPem)
      ? createPrivateKey(privateKeyPem)
      : privateKeyPem;
  const header = b64url(JSON.stringify({ alg: "ES256", kid: keyId, typ: "JWT" }));
  const payload = b64url(
    JSON.stringify({
      iss: issuerId,
      iat: nowSeconds,
      exp: nowSeconds + ttlSeconds,
      aud: "appstoreconnect-v1",
    }),
  );
  const signature = sign("sha256", Buffer.from(`${header}.${payload}`), {
    key,
    dsaEncoding: "ieee-p1363",
  });
  return `${header}.${payload}.${b64url(signature)}`;
}

export function assertInternalBetaGroup(groups, groupName) {
  const exactMatches = (groups ?? []).filter((g) => g?.attributes?.name === groupName);
  if (exactMatches.length === 0) {
    throw new Error(
      `No internal TestFlight group named "${groupName}" found. Create it as an Internal group in App Store Connect first.`,
    );
  }
  const nonInternal = exactMatches.find((g) => g?.attributes?.isInternalGroup !== true);
  if (nonInternal) {
    throw new Error(
      `Refusing non-internal TestFlight group "${groupName}" (id=${nonInternal.id ?? "unknown"}, isInternalGroup=${String(nonInternal?.attributes?.isInternalGroup)}): only internal groups (isInternalGroup === true) are permitted.`,
    );
  }
  return exactMatches[0];
}

export function buildCapabilityPayload(bundleIdResourceId, capabilityType) {
  if (!bundleIdResourceId) {
    throw new Error("bundleIdResourceId is required");
  }
  const attributes = { capabilityType };
  if (capabilityType === "ICLOUD") {
    attributes.settings = [
      {
        key: "ICLOUD_VERSION",
        options: [{ key: "XCODE_6", enabled: true }],
      },
    ];
  } else if (capabilityType !== "PUSH_NOTIFICATIONS") {
    throw new Error(`Unsupported capabilityType "${capabilityType}"`);
  }
  return {
    data: {
      type: "bundleIdCapabilities",
      attributes,
      relationships: {
        bundleId: {
          data: {
            type: "bundleIds",
            id: bundleIdResourceId,
          },
        },
      },
    },
  };
}

export const RETRYABLE_HTTP_STATUSES = new Set([429, 500, 502, 503, 504]);
export const DEFAULT_MAX_ATTEMPTS = 4;
export const DEFAULT_BASE_DELAY_MS = 1_000;
export const DEFAULT_MAX_DELAY_MS = 30_000;
export const DEFAULT_REQUEST_TIMEOUT_MS = 30_000;

const TRANSIENT_ERROR_CODES = new Set([
  "ECONNRESET",
  "ETIMEDOUT",
  "EAI_AGAIN",
  "ECONNREFUSED",
  "ECONNABORTED",
  "EPIPE",
  "ENOTFOUND",
  "EHOSTUNREACH",
  "ENETUNREACH",
  "ERR_SOCKET_TIMEOUT",
]);

const TRANSIENT_ERROR_MESSAGE_RE =
  /fetch failed|ECONNRESET|ETIMEDOUT|EAI_AGAIN|UND_ERR_[A-Z0-9_]+|socket hang up|network error|other side closed|timed out|timeout/i;

const IDEMPOTENT_POST_PATH_RE = /(?:^|\/v1)\/betaGroups\/[^/]+\/relationships\/builds$/;

const defaultSleep = (ms) => new Promise((resolveTimer) => setTimeout(resolveTimer, ms));

export function isIdempotentRequest(method, path) {
  const upper = String(method ?? "").toUpperCase();
  if (
    upper === "GET" ||
    upper === "HEAD" ||
    upper === "OPTIONS" ||
    upper === "PUT" ||
    upper === "DELETE"
  ) {
    return true;
  }
  if (upper !== "POST") return false;
  let pathname = String(path ?? "");
  if (pathname.startsWith("http://") || pathname.startsWith("https://")) {
    try {
      pathname = new URL(pathname).pathname;
    } catch {
      // Keep raw pathname when URL parsing fails.
    }
  } else {
    const queryIndex = pathname.indexOf("?");
    if (queryIndex !== -1) pathname = pathname.slice(0, queryIndex);
  }
  return IDEMPOTENT_POST_PATH_RE.test(pathname);
}

export function isTransientNetworkError(err) {
  let current = err;
  for (let depth = 0; current && depth < 6; depth++) {
    if (current.name === "AbortError" || current.name === "TimeoutError") {
      return true;
    }
    const code = String(current.code ?? "");
    if (TRANSIENT_ERROR_CODES.has(code) || code.startsWith("UND_ERR_")) {
      return true;
    }
    const message = String(current.message ?? "");
    if (TRANSIENT_ERROR_MESSAGE_RE.test(message)) {
      return true;
    }
    current = current.cause;
  }
  return false;
}

export function parseRetryAfterMs(headerValue, nowMs = Date.now()) {
  if (headerValue == null) return null;
  const trimmed = String(headerValue).trim();
  if (!trimmed) return null;
  if (/^\d+(?:\.\d+)?$/.test(trimmed)) {
    return Math.max(0, Math.round(Number(trimmed) * 1000));
  }
  const parsedMs = Date.parse(trimmed);
  if (Number.isFinite(parsedMs)) {
    return Math.max(0, parsedMs - nowMs);
  }
  return null;
}

function getHeader(headers, name) {
  if (!headers) return null;
  if (typeof headers.get === "function") return headers.get(name);
  const lower = name.toLowerCase();
  for (const [key, value] of Object.entries(headers)) {
    if (key.toLowerCase() === lower) return value;
  }
  return null;
}

function describeNetworkError(err) {
  const message = String(err?.message ?? err?.name ?? err ?? "unknown network error");
  const code = err?.cause?.code ?? err?.code;
  if (code && !message.includes(String(code))) {
    return `${message} (${code})`;
  }
  return message;
}

function computeRetryDelayMs({
  attempt,
  baseDelayMs,
  maxDelayMs,
  retryAfterMs = null,
  random = Math.random,
}) {
  const exponentialMs = baseDelayMs * 2 ** (attempt - 1);
  const rand = Number(random());
  const clampedRand = Number.isFinite(rand) ? Math.min(1, Math.max(0, rand)) : 0;
  const jitteredMs = Math.round(exponentialMs * (1 + 0.25 * clampedRand));
  const targetMs = retryAfterMs === null ? jitteredMs : Math.max(jitteredMs, retryAfterMs);
  return Math.max(0, Math.min(maxDelayMs, targetMs));
}

export function createAscClient({
  keyId,
  issuerId,
  privateKeyPem,
  fetchImpl = fetch,
  maxAttempts = DEFAULT_MAX_ATTEMPTS,
  baseDelayMs = DEFAULT_BASE_DELAY_MS,
  maxDelayMs = DEFAULT_MAX_DELAY_MS,
  requestTimeoutMs = DEFAULT_REQUEST_TIMEOUT_MS,
  sleep = defaultSleep,
  random = Math.random,
  log = console.log,
}) {
  const key =
    typeof privateKeyPem === "string" || Buffer.isBuffer(privateKeyPem)
      ? createPrivateKey(privateKeyPem)
      : privateKeyPem;
  const totalAttempts = Math.max(1, Math.floor(maxAttempts));

  return async function api(method, path, body) {
    const url = path.startsWith("http") ? path : `${ASC_API_BASE}${path}`;
    const idempotent = isIdempotentRequest(method, path);
    const payload = body === undefined ? undefined : JSON.stringify(body);

    for (let attempt = 1; attempt <= totalAttempts; attempt++) {
      const jwt = createAscJwt({ keyId, issuerId, privateKeyPem: key });
      let responseReceived = false;
      let timer = null;
      let signal;
      if (requestTimeoutMs > 0 && typeof AbortController === "function") {
        const controller = new AbortController();
        signal = controller.signal;
        timer = setTimeout(() => {
          const timeoutError =
            typeof DOMException === "function"
              ? new DOMException(`Request timed out after ${requestTimeoutMs}ms`, "TimeoutError")
              : Object.assign(new Error(`Request timed out after ${requestTimeoutMs}ms`), {
                  name: "TimeoutError",
                });
          controller.abort(timeoutError);
        }, requestTimeoutMs);
      }

      let response;
      let text;
      try {
        const init = {
          method,
          headers: {
            Authorization: `Bearer ${jwt}`,
            "Content-Type": "application/json",
          },
          body: payload,
        };
        if (signal) init.signal = signal;
        response = await fetchImpl(url, init);
        responseReceived = true;
        text = await response.text();
      } catch (err) {
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
        const canRetry =
          attempt < totalAttempts &&
          isTransientNetworkError(err) &&
          (!responseReceived || idempotent);
        if (!canRetry) throw err;

        const delayMs = computeRetryDelayMs({
          attempt,
          baseDelayMs,
          maxDelayMs,
          random,
        });
        log(
          `asc: transient error (${method} ${path}: ${describeNetworkError(err)}), retrying attempt ${attempt + 1}/${totalAttempts} in ${delayMs}ms`,
        );
        await sleep(delayMs);
        continue;
      } finally {
        if (timer) clearTimeout(timer);
      }

      let json = {};
      if (text) {
        try {
          json = JSON.parse(text);
        } catch {
          json = { raw: text };
        }
      }

      if (!response.ok) {
        const isTransientHttp = RETRYABLE_HTTP_STATUSES.has(response.status);
        if (attempt < totalAttempts && isTransientHttp && idempotent) {
          const retryAfterHeader = getHeader(response.headers, "retry-after");
          const retryAfterMs = parseRetryAfterMs(retryAfterHeader);
          const delayMs = computeRetryDelayMs({
            attempt,
            baseDelayMs,
            maxDelayMs,
            retryAfterMs,
            random,
          });
          const retryAfterNote = retryAfterHeader ? `, Retry-After=${retryAfterHeader}` : "";
          log(
            `asc: transient error (${method} ${path}: HTTP ${response.status}${retryAfterNote}), retrying attempt ${attempt + 1}/${totalAttempts} in ${delayMs}ms`,
          );
          await sleep(delayMs);
          continue;
        }

        const error = new Error(
          `${method} ${path} -> ${response.status}: ${JSON.stringify(json.errors ?? json)}`,
        );
        error.status = response.status;
        error.body = json;
        throw error;
      }
      return json;
    }
  };
}

export async function ensureBundleId({
  api,
  bundleId = DEFAULT_BUNDLE_ID,
  name = DEFAULT_APP_NAME,
  platform = "UNIVERSAL",
  dryRun = false,
  log = console.log,
}) {
  const listed = await api(
    "GET",
    `/bundleIds?filter[identifier]=${encodeURIComponent(bundleId)}&limit=200`,
  );
  let record = (listed.data ?? []).find((item) => item?.attributes?.identifier === bundleId) ?? null;

  if (!record) {
    if (dryRun) {
      log(`asc: [dry-run] bundleId ${bundleId} not found; would POST /v1/bundleIds (platform=${platform})`);
      return { bundleId, created: false, capabilitiesEnabled: [], appExists: false };
    }
    const created = await api("POST", "/bundleIds", {
      data: {
        type: "bundleIds",
        attributes: {
          identifier: bundleId,
          name,
          platform,
        },
      },
    });
    record = created.data;
    log(`asc: registered bundleId ${bundleId} (id=${record.id}, platform=${record.attributes?.platform ?? platform})`);
  } else {
    log(`asc: bundleId ${bundleId} already exists (id=${record.id}, platform=${record.attributes?.platform ?? "unknown"})`);
  }

  const caps = await api("GET", `/bundleIds/${record.id}/bundleIdCapabilities?limit=200`);
  const existingTypes = new Set(
    (caps.data ?? []).map((item) => item?.attributes?.capabilityType).filter(Boolean),
  );
  const capabilitiesEnabled = [];

  for (const capType of ["ICLOUD", "PUSH_NOTIFICATIONS"]) {
    if (existingTypes.has(capType)) {
      log(`asc: capability ${capType} already enabled on ${bundleId}`);
      continue;
    }
    if (dryRun) {
      log(`asc: [dry-run] would enable capability ${capType} on ${bundleId}`);
      continue;
    }
    await api("POST", "/bundleIdCapabilities", buildCapabilityPayload(record.id, capType));
    capabilitiesEnabled.push(capType);
    log(`asc: enabled capability ${capType} on ${bundleId}`);
  }

  // Read-only check whether the App Store Connect App record exists.
  const apps = await api(
    "GET",
    `/apps?filter[bundleId]=${encodeURIComponent(bundleId)}&fields[apps]=name,bundleId`,
  );
  const app = (apps.data ?? []).find((a) => a?.attributes?.bundleId === bundleId) ?? apps.data?.[0] ?? null;
  if (app) {
    log(`asc: App Store Connect app exists: "${app.attributes?.name ?? name}" (id=${app.id})`);
  } else {
    log(`asc: App Store Connect app for ${bundleId} does NOT exist yet (create once in App Store Connect -> Apps -> + -> New App).`);
  }

  log(
    "asc: note: public App Store Connect API v1 toggles ICLOUD (XCODE_6) and PUSH_NOTIFICATIONS, but cannot bind a specific CloudKit container ID; confirm iCloud.com.momentsphotomemory.Moments is linked in Apple Developer Portal or via xcodebuild -allowProvisioningUpdates.",
  );

  return {
    bundleId,
    resourceId: record.id,
    platform: record.attributes?.platform ?? platform,
    existingCapabilities: [...existingTypes],
    capabilitiesEnabled,
    appExists: Boolean(app),
    appId: app?.id ?? null,
  };
}

export async function findApp({ api, bundleId = DEFAULT_BUNDLE_ID }) {
  const apps = await api(
    "GET",
    `/apps?filter[bundleId]=${encodeURIComponent(bundleId)}&fields[apps]=name,bundleId`,
  );
  const app = (apps.data ?? []).find((a) => a?.attributes?.bundleId === bundleId) ?? apps.data?.[0] ?? null;
  if (!app) {
    throw new Error(
      `No App Store Connect app found for ${bundleId}. Create it once under App Store Connect -> Apps -> + -> New App.`,
    );
  }
  return app;
}

export async function waitForBuild({
  api,
  appId,
  buildNumber,
  wait = true,
  timeoutMinutes = 60,
  pollSeconds = 30,
  sleep = defaultSleep,
  log = console.log,
}) {
  const deadline = Date.now() + timeoutMinutes * 60 * 1000;
  for (;;) {
    const found = await api(
      "GET",
      `/builds?filter[app]=${encodeURIComponent(appId)}&filter[version]=${encodeURIComponent(String(buildNumber))}&fields[builds]=version,processingState,expired`,
    );
    const build = found.data?.[0] ?? null;
    const state = build?.attributes?.processingState ?? "NOT_LISTED_YET";
    if (!wait) {
      log(`asc: build ${buildNumber} processingState=${state}${build ? ` (id=${build.id})` : ""}`);
      return { build, state };
    }
    if (state === "VALID") {
      log(`asc: build ${buildNumber} (id=${build.id}) is VALID`);
      return { build, state };
    }
    if (state === "FAILED" || state === "INVALID") {
      throw new Error(`Build ${buildNumber} failed processing in App Store Connect (state=${state}).`);
    }
    if (Date.now() > deadline) {
      throw new Error(`Build ${buildNumber} is still ${state} after ${timeoutMinutes} minutes.`);
    }
    log(`asc: build ${buildNumber}: ${state}, waiting ${pollSeconds}s`);
    await sleep(pollSeconds * 1000);
  }
}

export async function assignInternalGroup({
  api,
  bundleId = DEFAULT_BUNDLE_ID,
  buildNumber,
  internalGroup = "",
  timeoutMinutes = 60,
  pollSeconds = 30,
  retryDelayMs = 30_000,
  maxAttachAttempts = 10,
  sleep = defaultSleep,
  log = console.log,
  summaryPath = process.env.GITHUB_STEP_SUMMARY,
}) {
  const targetGroup = (internalGroup ?? "").trim();
  if (!targetGroup) {
    log(NO_INTERNAL_GROUP_MESSAGE);
    let buildState = "UPLOADED_NOT_ASSIGNED";
    if (api) {
      try {
        const app = await findApp({ api, bundleId });
        const result = await waitForBuild({
          api,
          appId: app.id,
          buildNumber,
          wait: false,
          log,
        });
        buildState = result.state;
      } catch (err) {
        log(`asc: read-only build status lookup skipped (${err.message})`);
      }
    }
    if (summaryPath) {
      appendFileSync(
        summaryPath,
        `### MomentsPhone TestFlight (Internal Only)\n\n- Build: ${buildNumber}\n- Internal group: none (upload only; no testers assigned)\n- Build state: ${buildState}\n`,
      );
    }
    return { assigned: false, reason: "no-internal-group", buildState };
  }

  const app = await findApp({ api, bundleId });
  log(`asc: app "${app.attributes?.name ?? bundleId}" (id=${app.id})`);

  const { build } = await waitForBuild({
    api,
    appId: app.id,
    buildNumber,
    wait: true,
    timeoutMinutes,
    pollSeconds,
    sleep,
    log,
  });

  const groups = await api(
    "GET",
    `/betaGroups?filter[app]=${encodeURIComponent(app.id)}&filter[name]=${encodeURIComponent(targetGroup)}&limit=200`,
  );
  const group = assertInternalBetaGroup(groups.data, targetGroup);

  if (group.attributes?.hasAccessToAllBuilds === true) {
    log(`asc: internal group "${targetGroup}" (id=${group.id}) already receives all builds automatically.`);
  } else {
    for (let attempt = 1; ; attempt++) {
      try {
        await api("POST", `/betaGroups/${group.id}/relationships/builds`, {
          data: [{ type: "builds", id: build.id }],
        });
        break;
      } catch (err) {
        if (err.status !== 404 || attempt >= maxAttachAttempts) throw err;
        log(`asc: attaching build ${buildNumber} to "${targetGroup}" got 404 (attempt ${attempt}); retrying`);
        await sleep(retryDelayMs);
      }
    }
    log(`asc: build ${buildNumber} assigned to internal group "${targetGroup}" (id=${group.id})`);
  }

  if (summaryPath) {
    appendFileSync(
      summaryPath,
      `### MomentsPhone TestFlight (Internal Only)\n\n- Build: ${buildNumber}\n- Internal group: ${targetGroup} (isInternalGroup=true)\n- External distribution / Beta App Review: disabled\n`,
    );
  }
  return { assigned: true, groupId: group.id, buildId: build.id };
}

function parseArgs(argv) {
  const command = argv[0];
  const flags = {};
  for (let i = 1; i < argv.length; i++) {
    const arg = argv[i];
    if (!arg.startsWith("--")) {
      throw new Error(`Unexpected positional argument: ${arg}`);
    }
    const eq = arg.indexOf("=");
    if (eq !== -1) {
      flags[arg.slice(2, eq)] = arg.slice(eq + 1);
    } else if (i + 1 < argv.length && !argv[i + 1].startsWith("--")) {
      flags[arg.slice(2)] = argv[++i];
    } else {
      flags[arg.slice(2)] = "true";
    }
  }
  return { command, flags };
}

function requiredEnv(name) {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is not set`);
  return value;
}

async function main(argv = process.argv.slice(2)) {
  const { command, flags } = parseArgs(argv);
  if (!command || command === "--help" || command === "-h") {
    console.log(
      "Usage: node scripts/asc_testflight.mjs <ensure-bundle-id|check-build|assign-internal-group> [options]",
    );
    return;
  }

  const bundleId = flags["bundle-id"] ?? process.env.BUNDLE_ID ?? DEFAULT_BUNDLE_ID;
  const keyId = requiredEnv("ASC_KEY_ID");
  const issuerId = requiredEnv("ASC_ISSUER_ID");
  const keyPath = requiredEnv("ASC_KEY_PATH");
  const privateKeyPem = readFileSync(keyPath, "utf8");
  const api = createAscClient({ keyId, issuerId, privateKeyPem });

  if (command === "ensure-bundle-id") {
    await ensureBundleId({
      api,
      bundleId,
      name: flags.name ?? DEFAULT_APP_NAME,
      platform: flags.platform ?? "UNIVERSAL",
      dryRun: flags["dry-run"] === "true",
    });
    return;
  }

  if (command === "check-build") {
    const buildNumber = flags["build-number"] ?? process.env.BUILD_NUMBER;
    if (!buildNumber) throw new Error("--build-number is required");
    const app = await findApp({ api, bundleId });
    await waitForBuild({
      api,
      appId: app.id,
      buildNumber,
      wait: flags.wait === "true",
      timeoutMinutes: Number(flags["timeout-minutes"] ?? 30),
      pollSeconds: Number(flags["poll-seconds"] ?? 30),
    });
    return;
  }

  if (command === "assign-internal-group") {
    const buildNumber = flags["build-number"] ?? process.env.BUILD_NUMBER;
    if (!buildNumber) throw new Error("--build-number is required");
    const internalGroup = flags["internal-group"] ?? process.env.INTERNAL_GROUP ?? "";
    await assignInternalGroup({
      api,
      bundleId,
      buildNumber,
      internalGroup,
      timeoutMinutes: Number(flags["timeout-minutes"] ?? 60),
      pollSeconds: Number(flags["poll-seconds"] ?? 30),
    });
    return;
  }

  throw new Error(`Unknown command: ${command}`);
}

const isDirectExecution =
  process.argv[1] && resolve(fileURLToPath(import.meta.url)) === resolve(process.argv[1]);

if (isDirectExecution) {
  main().catch((err) => {
    const causeDetail = err?.cause
      ? ` (cause: ${err.cause.code ?? err.cause.message ?? String(err.cause)})`
      : "";
    console.error(`asc_testflight error: ${err.message}${causeDetail}`);
    process.exit(1);
  });
}
