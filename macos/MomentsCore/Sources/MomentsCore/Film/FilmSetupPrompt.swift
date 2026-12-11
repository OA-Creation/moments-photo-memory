import Foundation

/// Builds a self-contained, privacy-clean deployment prompt that a person can
/// copy with one click and paste straight into Claude or Claude Code to stand
/// up their own HTTPS Moments Chapter-Film Relay and receive a ready-to-paste
/// connection code.
public enum FilmSetupPrompt {
    public enum Language: String, CaseIterable, Sendable {
        case zh
        case en
        case de
    }

    /// Resolves the best prompt language from BCP-47 preferred language tags.
    public static func language(for preferredLanguages: [String] = Locale.preferredLanguages) -> Language {
        for tag in preferredLanguages {
            let lowered = tag.lowercased()
            if lowered.hasPrefix("zh") { return .zh }
            if lowered.hasPrefix("de") { return .de }
            if lowered.hasPrefix("en") { return .en }
        }
        return .en
    }

    /// Returns the complete, ready-to-paste Claude / Claude Code setup prompt.
    /// Uses only the placeholder domain `https://film.example.org` and contains
    /// zero personal paths, domains, or credentials.
    public static func claudeSetupPrompt(language: Language? = nil) -> String {
        switch language ?? Self.language() {
        case .zh:
            return chineseBilingualPrompt
        case .de:
            return germanPrompt
        case .en:
            return englishPrompt
        }
    }

    private static let wireProtocolSpec = #"""
## Moments Film Relay Wire Protocol (Exact `FilmRelayClient` Compatibility)

- Runtime: Node.js 22+ with zero external npm dependencies (use built-in `node:http`/`node:https`, `node:crypto`, `node:fs`).
- Public base URL: HTTPS (`https://film.example.org` as example; never hardcode secrets or personal domains in repo files).
- **1. Unsigned Join (`POST /v1/join`)**:
  - Request JSON: `{"code":"<one-time-invite-code>","name":"<device-name>","publicKey":"<base64 of 32 raw Ed25519 bytes>"}`
  - Node 22 Ed25519 verification tip: wrap the 32 raw public key bytes with the 12-byte ASN.1 SPKI DER prefix `Buffer.from("302a300506032b6570032100", "hex")` so `crypto.createPublicKey({ key: spkiDer, format: "der", type: "spki" })` works with `crypto.verify(null, message, publicKey, sig)`.
  - Response JSON: `{"deviceId":"<id>","owner":true}` (or `false` for invited partner devices). Reject used/expired codes with `403 {"error":"bad-invite"}`.
- **2. Signed Device Requests (all other `/v1/*` endpoints)**:
  - Headers: `X-Device` (deviceId), `X-Time` (strictly increasing epoch milliseconds per device; reject replays or >5 min clock skew with `401 {"error":"clock"}`), `X-Sig` (base64 64-byte Ed25519 signature).
  - Signed message (UTF-8): `METHOD\nPATH\nTIME\nsha256Hex(body)` where `PATH` is the full request path (for example `/v1/me`) and `sha256Hex(body)` is lowercase hex SHA-256 of raw request bytes (empty body = `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`).
  - Unknown device returns `401 {"error":"unknown-device"}`.
- **3. Device & Relay Endpoints**:
  - `GET /v1/me` -> `{"device":{"id":"...","name":"...","owner":true},"models":[{"id":"claude","label":"Claude"}],"defaultModel":"claude","paused":null}` (when paused, owner gets `{"reason":"too-many-wakes"|"repeated-failures"|"admin","since":<epochMs>}`).
  - `POST /v1/invites` (owner only, body `{"autoConfirm":false}`) -> `{"relay":"https://film.example.org","code":"<one-time-code>","expires":<epochMs>}` (24h single-use partner invite).
  - `GET /v1/devices` (owner only) -> `{"devices":[{"id":"...","name":"...","owner":true,"added":<epochMs>,"autoConfirm":false}]}`.
  - `PATCH /v1/devices/:id` (owner only, body `{"autoConfirm":true|false}`).
  - `DELETE /v1/devices/:id` (owner only).
  - `POST /v1/resume` (owner only; clears self-pause, returns `409 {"error":"paused-by-admin"}` if admin-paused).
  - `POST /v1/jobs` (body `{"kind":"character"|"sample"|"script"|"draw"|"revise","title":"...","style":"...","note":"...","model":"...","chapter":"...","share":true|false}`) -> job JSON.
  - `PUT /v1/jobs/:id/package` (`application/octet-stream` chapter zip; wakes the cloud Routine or sets `status: "waiting"` for a non-autoConfirm partner job).
  - `PUT /v1/jobs/:id/files/:name` (`application/octet-stream` clearer photo answering a worker request).
  - `GET /v1/jobs` -> `{"jobs":[...]}` (each job includes `id`, `kind`, `status`, `step`, `text`, `outputs`, `requests`, `createdAt`, `finishedAt`, `error`, `by`, `title`, `style`, `model`, `chapter`, `autoConfirmed`, `mine`, `share`).
  - `GET /v1/jobs/:id` -> single job JSON.
  - `POST /v1/jobs/:id/confirm` & `POST /v1/jobs/:id/decline` (owner only).
  - `GET /v1/jobs/:id/out/:name` -> binary output (`character.json`, `script.json`, `film.mp4`, `poster.jpg`, `source.zip`, `style.js`, `style.json`).
  - `DELETE /v1/jobs/:id` -> deletes when collected (shared jobs stay until both sides collect or 7 days).
- **4. Worker Endpoints (`/w/:job/*`)**:
  - Authenticated with a per-job bearer token passed to the `claude.ai/code` Routine task: download `/w/:job/package`, post progress `/w/:job/progress`, request a clearer photo `/w/:job/request`, upload `/w/:job/out/:name`, and complete via `/w/:job/done` or `/w/:job/fail`.
"""#

    private static let chineseBilingualPrompt = """
请帮我部署一台轻量、零第三方依赖（Node.js 22+）的 Moments 篇章动画中转站（Moments Chapter-Film Relay），并把最终可直接粘贴进 Moments 设置里的连接码输出给我。

## 第一步：检查现有代码或从零搭建
1. 先检查我当前环境或服务器里是否已有 `moments-film-studio/relay` 仓库：
   - 如果已有：配置 HTTPS 公网访问（示例域名 `https://film.example.org`），向我索要我的 `claude.ai/code` Routine 任务令牌并运行：
     - `node admin.js set-model claude "Claude" <routineId>`
     - 启动持久化 HTTPS 服务（例如 systemd / launchd / 反向代理）
     - 运行 `node admin.js invite --owner` 生成一次性主人连接码
   - 如果还没有：请按照下方精确协议，用 Node.js 22 原生模块从零编写并部署一个完全兼容的 HTTPS 中转站服务，并支持通过环境变量配置我的 `claude.ai/code` Routine 任务令牌。

\(wireProtocolSpec)

## 第二步：健康验证
- 确认公网 HTTPS 证书有效且服务常驻运行（例如用 `curl -sS -X POST https://film.example.org/v1/join -H "Content-Type: application/json" -d '{"code":"check"}'` 应返回 `403 {"error":"bad-invite"}`）。
- 切勿把密钥或个人域名提交到公开仓库。

## 第三步：输出连接码（最后一步，请严格按此格式）
部署验证通过后，请在回复末尾单独输出一个可直接复制粘贴的 JSON 代码块，让我直接贴进 Moments → 设置 → AI 与电影 → 做动画：

```json
{"type":"moments-film-invite","relay":"https://film.example.org","code":"<one-time-owner-code>","expires":"2026-12-12T00:00:00Z"}
```
"""

    private static let englishPrompt = """
Please help me deploy a lightweight, zero-dependency (Node.js 22+) Moments Chapter-Film Relay over HTTPS and give me the ready-to-paste connection code for Moments Settings.

## Step 1: Reuse Existing Relay or Stand Up a New One
1. Check whether `moments-film-studio/relay` is already available on my machine or server:
   - If it is present: configure public HTTPS (for example `https://film.example.org`), ask me for my `claude.ai/code` Routine task token, run:
     - `node admin.js set-model claude "Claude" <routineId>`
     - start the HTTPS relay persistently (e.g. systemd / launchd / reverse proxy)
     - run `node admin.js invite --owner` to mint a one-time owner invite code
   - If it is not present: build and deploy a minimal, zero-dependency Node.js 22 HTTPS relay matching the exact Moments wire protocol below and wired to my `claude.ai/code` Routine task token via environment variables.

\(wireProtocolSpec)

## Step 2: Verify HTTPS Health
- Verify TLS and reachability (for example `curl -sS -X POST https://film.example.org/v1/join -H "Content-Type: application/json" -d '{"code":"check"}'` should return `403 {"error":"bad-invite"}`).
- Never commit secrets or personal domains into any public repository.

## Step 3: Output the Ready-to-Paste Connection Code
Once healthy, end your reply with a single clean JSON block I can paste straight into Moments → Settings → AI & Films → Chapter Films:

```json
{"type":"moments-film-invite","relay":"https://film.example.org","code":"<one-time-owner-code>","expires":"2026-12-12T00:00:00Z"}
```
"""

    private static let germanPrompt = """
Bitte hilf mir, einen schlanken, abhängigkeitsfreien Moments Chapter-Film Relay (Node.js 22+) über HTTPS bereitzustellen und mir am Ende den einfügbaren Verbindungscode für die Moments-Einstellungen auszugeben.

## Schritt 1: Vorhandenes Repo nutzen oder neu aufsetzen
1. Prüfe zuerst, ob `moments-film-studio/relay` bereits auf meinem Rechner oder Server liegt:
   - Falls vorhanden: Richte öffentliches HTTPS ein (Beispiel `https://film.example.org`), frage mich nach meinem `claude.ai/code`-Routine-Token, führe aus:
     - `node admin.js set-model claude "Claude" <routineId>`
     - starte den HTTPS-Dienst dauerhaft (z. B. systemd / launchd / Reverse Proxy)
     - führe `node admin.js invite --owner` aus, um einen einmaligen Einladungscode zu erzeugen
   - Falls nicht vorhanden: Erstelle und starte einen minimalen Node.js-22-HTTPS-Relay ohne externe Abhängigkeiten exakt nach dem Protokoll unten.

\(wireProtocolSpec)

## Schritt 2: HTTPS prüfen
- Prüfe TLS und Erreichbarkeit (z. B. liefert `curl -sS -X POST https://film.example.org/v1/join -H "Content-Type: application/json" -d '{"code":"check"}'` ein `403 {"error":"bad-invite"}`).
- Committe niemals Geheimnisse oder persönliche Domains in ein öffentliches Repository.

## Schritt 3: Verbindungscode ausgeben
Schließe deine Antwort mit einem einzelnen sauberen JSON-Block ab, den ich direkt in Moments → Einstellungen → KI & Filme → Kapitel-Filme einfügen kann:

```json
{"type":"moments-film-invite","relay":"https://film.example.org","code":"<one-time-owner-code>","expires":"2026-12-12T00:00:00Z"}
```
"""
}
