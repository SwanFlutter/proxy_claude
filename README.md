# LLM Proxy Hub (`proxy_claude`)


<img width="1164" height="756" alt="203" src="https://github.com/user-attachments/assets/350a704f-0d8c-4c4b-a36b-db673b4fca16" />


A production-ready **Windows desktop app (Flutter)** that runs a **local LLM proxy & model manager**:

- Embedded **REST proxy** (OpenAI-compatible) built with `shelf`/`shelf_router` — no sidecar process, single `.exe`.
- Aggregates **OpenRouter, Groq, Google Gemini, NVIDIA (free tiers)** and **any custom provider** (Base URL + API Key + custom headers).
- Custom providers can use **OpenAI Compatible**, **OpenAI Responses**, or **Anthropic Messages** APIs; requests, responses, streaming, and authentication are adapted to the proxy's common chat format.
- Fetches `/models` from every provider, **detects free models** (`:free` ids, zero pricing, provider free-tier flags) and exposes a merged OpenAI-style `/v1/models`. **Known providers register free models only** — their paid catalogue never enters the pool. A **custom** provider is yours: it registers what it returns or what you declare, free *or* paid (e.g. a gateway with a $5/day credit) — unless you tick the **Free** switch in its dialog: then only the models it currently prices at zero are registered (the table instantly shows just those, e.g. 43 of 676), and new free models keep arriving with every sync while paid ones are skipped, exactly like the built-in presets. Tick **“Use only the models listed above”** to freeze a custom provider to your hand-written list (`/models` is then never called).
- **Cloudflare Tunnel** integration: auto-downloads `cloudflared.exe`, runs token-based tunnels (your domain) or quick tunnels (`trycloudflare.com`), shows the public URL — **always `https://`** (SSL is terminated at Cloudflare's edge, the local proxy stays plain HTTP). Optional *Connect the tunnel automatically on launch*.
- **API-key security** on the local proxy (`Authorization: Bearer <key>` or `X-API-Key`) so the tunnel URL is useless without credentials. Use **your own key** (Settings → *Proxy API key* → *Use this key*) or the generated one — that is the bearer token / `X-API-Key` value you hand to clients and Claude Code. The backend starts together with the app (*Start proxy automatically on launch*, on by default) and keeps serving while the window sits in the tray.
- **Auto-sync + failover**: re-fetches model lists every N minutes (presets up to *Daily*), removes deleted models, adds new free models, and on `401/403/404/408/429/5xx/timeout/network` errors retries the next sibling model → other providers → configured default model. The same happens **after HTTP 200 while streaming**: an error object inside the stream, a cut connection or a stalled upstream *before the first content token* is retried on the next model transparently — the client never notices. Once content is flowing the model cannot be swapped any more; a break is then reported as a real error event (never a fake `message_stop`), the model is put on cooldown, and the client's retry lands on the next one. A dead key / deactivated token / exhausted account blocks that provider for the request instead of being blamed on its models, and the `auto` chain always keeps one model of every enabled provider so there is something to switch to.
- **Self-cleaning model pool**: a model that answers *payment required*, *no longer free*, *no endpoints found / deprecated* — during a real request or during the automatic **health probe** — is **retired**: it leaves routing and `/v1/models` immediately and is held back from the next sync for 24 h (then re-admitted and probed again, so a model that comes back returns on its own). Rate limits / timeouts / 5xx only put a model on a 10-minute cooldown. New models are probed the moment they are discovered, the rest once a day. Account-level errors (quota, billing, bad key) are reported as provider problems and never blamed on the models. Retired models are listed (and restorable) on the Models page.
- **One virtual model — `auto`**: every model of every connected provider behind a single model id, so no client ever has to choose. By default `auto` **always offers the newest and strongest models first** and walks down to weaker ones only on failure (release date from the provider, else "first seen here", breaks ties between equally strong models). *Smart task routing* is optional (`auto` then starts small for trivial prompts). `auto:strong` / `auto:fast` pin the tier; `<provider>/auto` restricts it to one provider. `/v1/models` is listed in the same order, so a client that just takes the first entry gets the newest strong model.
- Material 3 UI (dark/light), dashboard, provider manager, model explorer, live logs, system-tray background running.

### Why an embedded Dart (shelf) backend?

| Option | Packaging | Streaming SSE | Testability | Verdict |
|---|---|---|---|---|
| **Embedded `shelf` + `shelf_router`** | one `.exe`, no runtime | native Dart `Stream` piping | same VM as app, `MockClient` | ✅ **chosen** |
| `dart:io HttpServer` raw | same | manual header/chunk handling | same | shelf adds auth/CORS middleware for free |
| Go/Node sidecar | second binary + IPC plumbing | good | separate toolchain | heavy for this use case |

## Project layout

```
lib/
  main.dart                 bootstrap (settings, cache, providers)
  app.dart                  window + tray management, proxy/tunnel auto-start
  core/                     utils, free-model filter, model_router (auto routing),
                            failure_classifier (why an upstream refused → retire?)
  models/                   ProviderConfig, ModelInfo, AppSettings, LogEntry
  services/
    settings_service.dart   prefs + secure storage (keys never in prefs)
    upstream_client.dart    OpenAI-compatible client (list models / chat)
    upstream_http.dart      outbound HTTP client for the selected route (direct / Windows proxy / SOCKS5)
    connectivity_check.dart probes every provider endpoint through that route (Settings → Test connection)
    model_registry.dart     routing cache, sync diff, retired list, cooldown, persistence
    health_service.dart     one-token probe per model → retire what no longer works for free
    chat_proxy_core.dart    auto + failover chain builder, chat executor (pure, tested)
    stream_guard.dart       reads an upstream SSE stream up to its first content event, so a dead / erroring stream fails over before the client sees anything
    proxy_server.dart       shelf routes: /health, /v1/models, /v1/chat/completions, /v1/messages
    tunnel_manager.dart     cloudflared locate/download/spawn/health (https URLs)
  state/controllers.dart    Riverpod notifiers (proxy/tunnel/sync/health/settings/Claude Code)
  ui/                       app shell, dashboard, providers, models (+ retired), logs, settings
test/
  free_model_filter_test.dart   free detection + model parsing
  failover_test.dart            failover chain + retry behaviour (MockClient)
  stream_failover_test.dart     streaming failover: in-stream errors / cut / stalled streams, gateway error events, cut-token classification
  upstream_http_test.dart       proxy URL / Windows proxy parsing, route environment, settings round trip, connectivity check
  auto_router_test.dart         capability tiers, cost order, task routing, `auto`
  health_retire_test.dart       failure classification, retire/restore/cooldown, probe, "newest first"
  widget_test.dart              dashboard state widget tests
build_windows.bat              release build + cloudflared bundling
```

## Setup

### 1. Build / run

```bash
flutter pub get
flutter run -d windows          # debug
build_windows.bat               # release + bundled cloudflared.exe
```

### 2. Configure providers (Providers tab)

The Providers tab is a **catalog**: pick a provider → *Connect* → paste the key → *Connect*.
Connected presets switch to *Manage* (same dialog: test connection, advanced base URL /
paths / headers, remove). All presets are OpenAI-compatible and work with the proxy core
unchanged:

| Provider | Base URL (preset) | API key from |
|---|---|---|
| OpenRouter | `https://openrouter.ai/api/v1` | openrouter.ai/settings/keys |
| Google Gemini | `…/v1beta/openai` (free tier) | aistudio.google.com/apikey |
| Groq | `https://api.groq.com/openai/v1` (free tier) | console.groq.com/keys |
| OpenAI | `https://api.openai.com/v1` | platform.openai.com/api-keys |
| Anthropic | `https://api.anthropic.com/v1/openai` | console.anthropic.com |
| DeepSeek | `https://api.deepseek.com/v1` | platform.deepseek.com |
| Mistral | `https://api.mistral.ai/v1` | console.mistral.ai |
| Together AI | `https://api.together.xyz/v1` | api.together.xyz |
| Cerebras | `https://api.cerebras.ai/v1` | cloud.cerebras.ai |
| xAI (Grok) | `https://api.x.ai/v1` | console.x.ai |
| Hugging Face | `https://router.huggingface.co/v1` | huggingface.co/settings/tokens |
| NVIDIA | `https://integrate.api.nvidia.com/v1` (free tier) | build.nvidia.com |
| Custom | your URL + headers | your service |

**Secret storage:** API keys, the tunnel token and the local proxy key are kept in
SharedPreferences with base64 obfuscation (never serialized into the settings JSON nor
committed anywhere). The project constraint allows "SharedPreferences *or*
flutter_secure_storage"; the secure-storage plugin was dropped because its Windows
implementation requires the Visual Studio "C++ ATL for v143" component. To harden later:
install that component in VS Installer, add `flutter_secure_storage` back, and swap the
secret read/write calls in `lib/services/settings_service.dart` (they are isolated there
for exactly this purpose).

### 3. Cloudflare Tunnel

**Quick tunnel (zero config, random URL):** Settings → Tunnel mode `Quick` → Connect. The app shows the `https://xxxx.trycloudflare.com` URL.

**Your own domain (recommended):**
1. Create a tunnel in the Cloudflare Zero Trust dashboard and copy its **token**.
2. Settings → Tunnel mode `Token` → paste token → Save.
3. In the Cloudflare dashboard, map your public hostname (e.g. `llm-proxy.yourdomain.com`) to the tunnel (service type `HTTP`, URL `localhost:8080`).
4. Type that hostname into *Public hostname* so the app can display it.
5. Connect. `cloudflared` runs with the token in the **environment** (`TUNNEL_TOKEN`), not argv, so it isn't visible in the process list. SSL is terminated by Cloudflare.

If `cloudflared.exe` is missing, the app auto-downloads the official binary into the app-data `bin/` folder (or use *Download cloudflared*). You can also pre-bundle it next to the app exe via `build_windows.bat`.

The link shown in the app (Dashboard → *Public*, Settings → *URL*) is always `https://…` — Cloudflare issues and renews the certificate, nothing to configure locally. Tick *Connect the tunnel automatically on launch* to get the SSL link every time the app starts; with *Keep settings.json in sync* on, Claude Code is repointed at the new host automatically.

### 3b. Keep the pool clean (model health)

Settings → **Model Health** → *Retire models that stop working for free* (on by default):

| Upstream answer | What happens |
|---|---|
| `402`, "no longer free", "payment required", `404 No endpoints found / deprecated`, `410` | model **retired** — gone from routing & `/v1/models`; listed under *Retired models* on the Models page; re-admitted + re-probed after 24 h, or *Restore* now |
| `429`, `408`, `5xx`, timeout, network error | model stays; after 2 in a row it is skipped for 10 min (orange in the Models page) |
| `401`, `403` (key), quota / credits / billing | provider-level warning in the logs, no model touched |
| other `400` / `422` | passed through to the client (malformed request) |

The probe is a one-token `ping` per model: every model that was never probed, and everything else once a day, right after each sync. If **every** model of a provider answers with the same status, that is treated as a provider/account problem and nothing is retired — check the key / plan / base URL instead.

Sync interval presets: 15 min · 30 min · 1 h · 6 h · 12 h · **Daily**. The first sync runs at launch.

### 3c. Upstream connection (filtered providers)

The app talks to OpenRouter, Groq, Gemini, … with Dart's own `HttpClient`, and
**Dart never reads the proxy configured in Windows** — only `HTTP_PROXY` /
`HTTPS_PROXY` environment variables. A VPN tool working in *"system proxy"* mode
therefore unblocks the browser but **not** this app, which keeps connecting
directly and fails wherever that route is filtered (the model sync then reports
"Timed out" / "connection failed" for exactly those providers).

Settings → **Upstream Connection** fixes that:

| Route | Meaning |
|---|---|
| *Direct connection* | plain internet (default; a VPN in **TUN mode** or on the router already covers this) |
| *Windows system proxy* | use whatever Windows is configured with (Settings → Network → Proxy), read from the registry |
| *Custom proxy* | `http://127.0.0.1:10809`, `http://user:pass@host:port` or `socks5://127.0.0.1:10808` |

The route applies to everything the app sends out: model sync, chat
requests, health probes, the cloudflared download and the `HTTPS_PROXY`
environment of the cloudflared process. Switching it re-wires the running
proxy in place — the server is not restarted. **Test connection** probes every
provider's `/models` endpoint through the selected route and lists ✓/✗ with
latency, so you can see in one glance which providers your route lets through.
An invalid proxy never falls back to a direct connection silently (that would
leak traffic around the tunnel you chose): requests fail with a clear message instead.

Note that a provider can also refuse an exit country by its own policy
("unsupported country / region", HTTP 403) — that is not a local filter; the
failover chain blocks that provider for the request and moves on to the next one.

### 4. Use the proxy

```bash
KEY=<your local proxy key from Dashboard/Settings>

# list models — `auto` is always first; ?all=true adds the raw upstream ids
curl http://127.0.0.1:8080/v1/models -H "Authorization: Bearer $KEY"

# chat (OpenAI-compatible, streaming works) — one model name for everything
curl http://127.0.0.1:8080/v1/chat/completions \
  -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d '{"model":"auto","stream":true,
       "messages":[{"role":"user","content":"hi"}]}'
```

Point any OpenAI SDK at `base_url=http://127.0.0.1:8080/v1`. Model routing:
- **`auto` (recommended)** → every model of every enabled provider, ranked by
  capability; the request is classified so trivial prompts run on a small model
  and complex ones start on the strongest one;
- exact model id → its owning provider;
- `providerId/modelId` → force a provider;
- unknown / stale model names → the `auto` chain (after the configured default model);
- on failure → next candidate in the chain (upwards first) → other providers → default model.

### The `auto` model

| Name | Meaning |
|---|---|
| `auto` | **newest + strongest models first**, walking down to weaker ones only on failure (default). With *Smart task routing* switched on: classify the request, start at the matching tier |
| `auto:strong` (or `strong`, `best`) | always start at the strongest tier |
| `auto:fast` (or `fast`, `cheap`) | always start at the lightest tier |
| `coarena/auto`, `openrouter/auto`, … | auto routing restricted to one provider |

Candidate order inside `auto`:

1. **tier** — closest tier to the target; equidistant candidates are ordered
   strong→weak, so failures escalate instead of degrading;
2. **cost class** — free ▸ hand-declared gateway model ▸ known-paid. Known-paid
   models of *public* providers are only appended as a final safety net
   (`AutoChain.maxPaidCandidates = 2`) so a huge paid catalogue can never crowd
   out the models that actually answer. Models belonging to a **custom provider
   are treated as consented** — you added them and you pay for them, so they
   compete by capability with no cap;
3. **estimated capability score** — parameter size (`235b`, `8b`), family
   generation (`gpt-6` > `gpt-4`, `kimi-k3` > `kimi-k2`), flagship tokens
   (`max`, `pro`, `opus`, `r1`) vs. cheap tokens (`flash`, `lite`, `mini`,
   `haiku`), context length, **plus a newness bonus** (provider release date
   `created`, else the day the model first appeared in the cache). Strength
   dominates; newness decides between equals, so the newest generation of a
   family is tried before its predecessor. A `-flash` variant of a new
   generation is never treated as the strongest tier.

Models in cooldown (repeated rate limits) are skipped by `auto` and by the
fallback chain; an explicitly requested model id is still honoured.

Every request logs the decision (`auto · task=complex tier=strong (…)` on the
Logs page) and replies with `x-proxy-auto-tier` / `x-proxy-auto-task` headers, so
a wrong guess is easy to spot and the chain repairs it automatically.

Settings → **Model Routing**:
- *Serve the virtual `auto` model* — advertise it in `/v1/models`;
- *Smart task routing* — off (default) ⇒ `auto` always starts with the newest / strongest models; on ⇒ trivial prompts start on a light model. (Settings written by an older build are migrated to the new default once — flip the switch if you prefer the old behaviour.)
- *Advertise only `auto`* — hide upstream ids from model discovery entirely
  (explicit real ids keep working, they are simply not listed).

### 5. Use with Claude Code (Windows)

The proxy speaks the **Anthropic Messages API** on the same port (`POST /v1/messages`,
including tool_use ⇄ tool_calls translation and SSE streaming), so Claude Code can use
it directly.

Point Claude Code at the proxy in `%USERPROFILE%\.claude\settings.json`:

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "http://127.0.0.1:8080",
    "ANTHROPIC_AUTH_TOKEN": "<your local proxy key from the app>",
    "ANTHROPIC_MODEL": "auto",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "auto:strong",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "auto",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "auto:fast"
  },
  "CLAUDE_CODE_MAX_CONTEXT_TOKENS": 1000000
}
```

That is the whole setup: **`auto` is the only model name you configure**, and the
proxy decides per request which provider/model actually serves it. Use
`auto:strong` for the heavy tiers and `auto:fast` for background/small calls, or
set all four variables to plain `auto` and let the classifier do everything.

- Unknown Claude model names (`claude-sonnet-4-…`) automatically fall back to the
  `auto` chain; a `[1m]` context suffix on model names is stripped.
- `claude_proxy_env.bat` shows the environment-variable route for a single shell.
- Context-overflow 400s (small free models vs Claude Code's big system prompt) are
  treated as model-specific and retried on the next failover candidate.
- A model that dies **mid-answer** (cut token, reset connection, quota error
  delivered inside the stream) does not end the session: before the first
  token the proxy silently switches to the next model; after the first token
  Claude Code receives a retryable `overloaded_error`, the broken model is put
  on cooldown, and the automatic retry is routed to the next one.

### 6. Security notes

- The proxy binds `127.0.0.1` by default; enable *Bind 0.0.0.0* only on trusted LANs.
- Keep *Require API key* ON — the tunnel makes the port world-reachable. Paste
  **your own key** (≥ 8 chars) under *Proxy API key* → *Use this key*, or keep
  the generated one; either way it is the credential clients send with every request.
- `GET /health` is the only unauthenticated route (for probes).

## Tests & build

```bash
flutter test                    # filter + failover + health/retire + widget tests
build_windows.bat               # → build\windows\x64\runner\Release\proxy_claude.exe
```
