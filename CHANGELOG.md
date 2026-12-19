# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [4.2.2] - 2026-12-19

### Fixed

- **`auto` no longer cuts off large agentic requests with a client-side
  "provider rejected this request".** A gateway 400 wrapper such as
  `{"error":{"message":"Upstream model request failed (HTTP 400 ...)",
  "code":"upstream_failed"}}` was classified as a non-retryable `badRequest`,
  so `ChatProxyCore.chat` returned it straight to the client instead of trying
  the next candidate. Generic `upstream ... failed` / `upstream_error` wording
  is now `FailureKind.transient`, and for `auto` (or any chain with more than
  one candidate) *every* upstream error fails over to the next model; an
  explicit single-model 400 is still passed through untouched.
- **Prompt-size-aware candidate order.** `AutoChain.estimateRequestTokens`
  estimates the request size (system, messages, tool schemas) and
  `AutoChain.order(minContext: ...)` pushes models whose context window is
  smaller than the prompt to the end of the chain (last resort, never dropped),
  so a 100k-token request no longer starts on a small-context model.
- **Faster `auto` failover.** Streaming `auto` attempts are capped at 45 s each
  with a 150 s pre-content budget; `SseStreamGuard` honours the same
  `probeBudget`, and reasoning deltas (`reasoning`, `reasoning_content`,
  `thinking`) now commit the probe so reasoning models are not treated as
  stalled.
- **Clean analyzer run.** Cleared the remaining `flutter analyze`
  diagnostics (unused test import, wildcard parameter, `mounted` guard in the
  settings page, legacy window-manager call) so the *Build Windows* workflow
  no longer stops at its analyze step.

## [4.1.0] - 2026-12-15

### Added

- **Stream-only upstream toggle for custom providers.** The Custom Provider
  dialog gains a *"Stream-only upstream (force stream: true)"* switch
  (`ProviderConfig.forceStream`, persisted; legacy records default off) for
  gateways that reject non-streaming requests with e.g. *"Jarvis answers in
  streaming mode only; set stream to true"*. When on, `UpstreamClient.sendChat`
  turns every request into `stream: true` on **both** payloads — Chat
  Completions (`/chat/completions`) and Responses (`/responses`) — even when
  the client asked for a buffered JSON reply. The SSE answer is adapted
  (Responses/Anthropic → chat chunks) and aggregated back into a single JSON
  `chat.completion` (`aggregateChatSse`, including `tool_calls`/`usage`
  merging) so non-streaming clients and the failover core see no difference;
  streaming clients are piped through unchanged. An upstream that answers a
  forced stream with plain JSON is decoded back to a completion, and an
  in-stream error envelope becomes a JSON error body that the existing
  failover classification handles.
- Tests: force-stream aggregation for both Completions and Responses against
  a mock Jarvis-style gateway (400 unless `stream: true`), `forceStream`
  persistence/legacy-default round-trip, and the dialog toggle widget test.

### Verified

- `flutter test` — passing (including the new cases above).
- `flutter build windows --release` — successful; `cloudflared.exe` bundled
  next to `proxy_claude.exe`.

## [4.0.4] - 2026-12-13

### Fixed

- **Stale upstream sockets no longer surface as client errors.** A gateway that
  closes an idle keep-alive connection used to raise
  `ClientException: Connection closed before full header was received` before the
  request reached the upstream. `UpstreamClient.sendChat` now detects that exact
  failure and retries the *same* model on a fresh connection, so the client
  never sees a failed attempt and the model is not cooled down for a socket the
  gateway dropped.
- **Slow, overloaded gateways fail over immediately instead of burning three
  timeouts.** Retries are limited to failures faster than 3 s (an idle socket
  that was just reused). When an upstream stalls for many seconds and then
  drops the connection, the proxy switches to the next failover candidate at
  once — no more ~48 s pauses before Claude Code retries on its own.
- **Auto-chain ordering honour the injected clock.** `AutoChain.order` now
  accepts `now` and forwards it to the capability score, so recency ordering is
  deterministic and no longer depends on the wall clock at test time.

### Added

- `test/stale_connection_test.dart` — exercises both retry paths against a real
  local `ServerSocket`: an immediate disconnect is retried, a slow disconnect
  is not.
- `test/proxy_server_retry_test.dart` — end-to-end check through the real
  `/v1/chat/completions` shelf route with the exact exception seen in production.

### Verified

- `flutter test` — 201/201 passing.
- `flutter analyze` — no new issues.
- `flutter build windows --release` — successful.
- Windows release executable launched; `GET /health` returned HTTP 200.
- Two prompts sent from Claude Code Desktop through the proxy were answered
  successfully (`subq-savant-1.4` behind the Fable name), with clean proxy logs.

## [4.0.3] - 2026-12-12

- Version bump and model catalog sync.
