# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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
