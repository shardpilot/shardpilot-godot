# Security Policy

The ShardPilot Godot SDK is pre-1.0 software: the API is unstable and may
change before 1.0. Assess it against your own production-readiness bar
before using it with production secrets or production customer/player data.

## Reporting

Report suspected vulnerabilities privately through the repository security
advisory flow when available, or contact the maintainers through a private
project channel.

## Boundaries

- Client credentials are memory-only. The publishable API key, the
  `crash:write` key, and Mode B ingest JWTs are never written to any durable
  record.
- The in-memory event queue is bounded. A bounded, per-app offline event
  spool additionally persists undeliverable event envelopes across restarts;
  it is written only while analytics consent is currently granted, is loaded
  at launch only when a persisted grant is on record, and is purged
  fail-closed in every other state.
- Durable storage is limited to eight per-app records under
  `user://shardpilot/` (JSON via `FileAccess`, atomic temp-file-then-rename
  writes; per-write unique temp names, orphans swept at init), each bounded
  as noted, plus three tiny SDK-internal marker files (crash opt-out
  tombstone, consent denial marker, crash stamp): the identity record
  (anonymous id + consent decision + receipt re-key ledger; host-supplied
  identifiers are clamped to 512 bytes at acceptance — rejected, never
  truncated); the offline event spool (entry- and byte-budgeted, 384 KiB
  file ceiling); the consent-receipt outbox (32 entries, denial-preferring
  eviction, identifiers already clamped at acceptance); the last-known-good
  remote-config cache (one size-capped record, overwritten in place); the
  crash settings record (a single boolean); a TTL'd pending-crash sidecar
  with fixed entry, per-report, and total byte caps (8 / 64 KiB / 384 KiB),
  holding only already-encoded, size-bounded crash report bodies with no
  credentials (resent byte-identical, then cleared on acceptance or
  terminal rejection); the session sentinel (crash-plane
  abnormal-termination detection: session id + crash-time actor snapshot,
  cleared on clean exit); and the sentinel-carry record
  (abnormal-termination evidence awaiting a durable report — at most 8
  tiny entries, TTL'd, cleared by a crash opt-out or a disabled launch).
  No other file or browser/local-storage writes are made. The full
  inventory is in [docs/privacy.md](docs/privacy.md).
- Explicit remote-config fetches remain available without analytics consent.
  The route is `/config/v1/{workspace_key}/{environment_key}` in every consent
  state. Only a granted decision allows the `X-ShardPilot-Anonymous-Id` request
  header. No host user identifier or targeting attribute is attached. Queued requests recheck consent and denial history at dispatch.
  Identifier-free requests never reuse identified cache records or validators.
  Denial retains the cache file and the getters' last-served values; startup
  loads only a matching scope. Configuration must contain no secrets.
- The SDK must not log tokens or full event payloads.
- The SDK must not make provider, model, GitHub, billing, or
  account-management write calls.
- Do not send raw provider payloads, raw player/customer payloads, diffs,
  patches, code/file/archive content, prompts, completions, or unsanitized
  stack/backtrace payloads.
- Use HTTPS for hosted endpoints. The SDK permits plain HTTP for loopback hosts.
