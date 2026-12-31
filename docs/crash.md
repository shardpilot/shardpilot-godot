# Crash reporting — posture and boundaries

The ShardPilot Godot SDK reports crashes to a **dedicated crash ingest
endpoint**, separate from analytics events. A crash report is never wrapped
as an analytics event — it is a crash-report JSON body, sent to:

```
POST {crash_url}/api/v1/crashes/ingest
Authorization: Bearer <crash:write API key>
Content-Type: application/json
```

The crash plane is configured through `ShardPilot.init(...)` (`crash_url`
plus `crash_key` — the crash endpoint authenticates with a static
`crash:write` key only, never with the analytics token provider) and driven
through the `ShardPilot.crash` facade. Without `crash_url` every crash
call is a safe refusal (`crash_not_configured`).

## Capability boundary (exact)

These three lines state what this SDK does and does not do. They are the
binding boundary language for any feature matrix describing this SDK:

- "Captures GDScript/engine script errors with full backtraces — fatal reports are never
  sampled; non-fatal script-error reporting is volume-limited (per-session cap, per-site
  dedupe, sampled emission). In release exports, backtraces require the game to enable
  `always_track_call_stacks`."
- "Native crashes: next-launch abnormal-termination detection only. No in-process native
  crash capture in release exports (Godot compiles its crash handler only into editor/debug
  builds, desktop only). No minidumps, no native symbolication."
- "Variable/locals capture: opt-in, default off (SDK config knob; release exports
  additionally require the game to enable `always_track_local_variables`)."

## Build-flavor primer (engine facts)

Godot compiles its crash machinery differently per build flavor, and the
SDK's posture is honest about it:

| Build flavor | Engine crash handler | Script backtraces |
|---|---|---|
| Editor build | present (desktop) | always tracked |
| Debug-template export | present (desktop) | always tracked |
| Release-template export | **compiled out** | tracked only if the project enables `always_track_call_stacks` |

The engine's OS crash handler exists only in editor/debug builds and only on
desktop platforms — not Android, not iOS, not Web. GDScript call stacks in
release exports exist only when the project enables
`debug/settings/gdscript/always_track_call_stacks` (default `false`; no
effect on editor/debug builds, where stacks are tracked regardless).

## Tier 1 — script errors: full capture

Script errors are the dominant failure mode for a GDScript game, and GDScript
has no exceptions: a runtime error in a release build logs and execution
continues. Capturing the engine's error log stream therefore **is**
unhandled-error capture for a GDScript game.

**Mechanism:** the SDK registers a custom `Logger` subclass with
`OS.add_logger()` at `ShardPilot.init(...)` time (never at plugin enable) and
removes it at `shutdown()`/teardown. The sink receives every engine and
script error — GDScript runtime errors (`ERROR_TYPE_SCRIPT`), `push_error`
calls, engine-internal errors, and shader errors — with engine-captured
`ScriptBacktrace` objects attached.

- **Capture-path discipline.** Logger callbacks may arrive on any thread,
  concurrently, and must not log or re-enter the engine. The sink's intake is
  a mutex-guarded bounded ring; primitive frame data
  (function/file/line/language) is extracted through `ScriptBacktrace`'s
  structural getters **inside the callback**, and a live `ScriptBacktrace` is
  never retained or enqueued. Overflow drops the oldest entry and counts the
  drop; errors inside the capture path go to an internal counter surfaced via
  `ShardPilot.snapshot()`, never printed (recursion is unsupported). The
  SDK's own transport log lines are tagged and filtered out so the sink can
  never feed on itself.
- **Release exports need `always_track_call_stacks`.** At init the SDK reads
  the setting; when it is disabled the SDK emits a **one-time local warning**
  (local log only, no wire traffic) and still sends reports — degraded
  honestly, with `backtrace_available: "false"` in the report context. The
  error site itself (function, file, line — arguments of the logger callback)
  is always present even without a stack. The install instruction is: enable
  `debug/settings/gdscript/always_track_call_stacks` in your project
  settings before shipping a release export.
- **Locals capture is opt-in and OFF by default.** With `crash_locals_enabled: true`
  the SDK calls `Engine.capture_script_backtraces(true)` inside the sink and
  serializes a bounded snapshot of local variables per frame
  (serialize-then-drop, inside the callback); release exports additionally
  require the project setting `always_track_local_variables`. The default
  stays off for the PII surface, the per-local memory cost, and the
  object-retention hazard. Serialized locals ride a **non-contract frame
  field** — the crash-ingest contract pins frames as function/file/line;
  unknown fields pass through the ingest service's tolerant decoding. This
  is stated here rather than silently relied on.
- **Volume control.** Per-site dedupe for sink captures (keyed on
  `file:line` + error code — one report per error site per launch; a site is
  marked seen at its FIRST occurrence, sampled out or not, so it is a single
  sampling candidate and repeats never advance the sampler or consume the
  cap), deterministic sampling for non-fatal reports (`crash_sample_every`,
  default `1` = every non-fatal is sent; with `N` above 1 every Nth is sent,
  and the counter is per client instance, so the first `N - 1` non-fatal
  candidates of a session are sampled out), and a per-session cap
  (`crash_session_max_reports`, default 100 — the counter resets when the analytics
  session rotates, so each session gets its own budget). A sampled-out
  `emit` returns `{ok: true}` — it looks like a sent report at the call
  site by design.
  `emit_fatal` bypasses sampling, dedupe, and the cap: **a fatal report is
  never sampled.**
- **Manual reports.** `ShardPilot.crash.emit(error_data)` (non-fatal,
  volume-limited) and `ShardPilot.crash.emit_fatal(error_data)` (always
  sent) accept `{type: String, reason: String, context: Dictionary}`; the
  context is snapshotted as a flat string map and never overrides the SDK's
  runtime-identity keys. Weird **values** inside the Dictionary never
  reject a report, but a non-Dictionary `error_data` as a whole refuses
  with `invalid_event` — there are no fields to build a report from.
  Host-emitted reports carry `backtrace_available: "false"` — no stack is
  fabricated for them.
- **Breadcrumbs.** `ShardPilot.crash.record_breadcrumb(category, message)`
  keeps a bounded ring of the 50 most recent breadcrumbs (category ≤ 64
  chars, message ≤ 256 chars) attached to later reports as
  `{name, message, timestamp}`. The ring is cleared on opt-out;
  `record_breadcrumb` refuses entries while the plane is disabled, and
  empty, oversized, or non-String parts refuse with `invalid_breadcrumb`.

## Counting annotations

Newly captured reports carry SDK-stamped counting annotations: `fatal: true`
for `emit_fatal` and next-launch abnormal termination; `fatal: false` for
handled `emit` and Logger-sink reports. Report kind does not determine fatality:
host `emit_fatal` also builds a `script_error` report. Caller fields cannot
override these annotations.

An admitted non-fatal report also carries `non_fatal_sample_one_in`, the
configured integer N (`crash_sample_every`; `3` means every third report),
when N is in the receiver's range 1..1,000,000. Outside that range the annotation
is omitted as unknown; the sampler is not changed or clamped. Fatal reports
carry no rate. The annotations are serialized before write-ahead persistence,
and replays retain their capture-time bytes. An absent rate means unknown,
never a default rate of 1. Per-site dedupe and
the session cap also drop reports, so this rate cannot account for all drops.
The sampling default remains unchanged.

## Tier 2 — native crashes: sentinel only

**Stated flat: in a release-template export there is no in-process
native-crash capture.** The engine crash handler and `NOTIFICATION_CRASH`
exist only in editor/debug builds, desktop only. The SDK does not pretend
otherwise. The posture is a **session sentinel → next-launch
abnormal-termination report**:

- At init, **if and only if** the crash plane is enabled for this launch (not
  disabled by a persisted opt-out, a pending opt-out tombstone marker, a
  `settings_read_failed` fail-closed state, an owed opt-out re-persist, or
  the Web host-assert rule below), the SDK writes a session sentinel file
  under `user://shardpilot/`. A clean shutdown or actual tree-exit teardown
  clears it. Close and Android-back requests leave it armed until the host
  commits to exit, including when the host cancels the request. A disabled
  launch arms nothing.
- Mobile false-positive control: `NOTIFICATION_APPLICATION_PAUSED` marks the
  session cleanly-suspended — mobile OSes kill suspended apps without any
  quit signal, and a kill-while-suspended is **not** an abnormal
  termination; `NOTIFICATION_APPLICATION_RESUMED` re-arms the sentinel (only
  while the plane is enabled).
- A refused re-initialization preserves a responsive old client's crash
  posture: a paused session stays suspended, and an active session stays
  armed. Refusal is not a resume. If the old worker misses its bounded drain
  deadline, the existing fence/abandon rule applies instead; the SDK becomes
  uninitialized and the host must initialize again.
- On the next launch, a surviving sentinel produces an
  **`abnormal_termination`** report — previous launch id, the previous
  session id (in the contract's `session_id` field, hashed at ingest), an
  upper duration bound, platform/engine metadata, and
  `confirmed_crash: "false"` unless the opportunistic crash stamp landed —
  with **no native stack** (none exists; none is fabricated), no `threads`,
  and no misattributed breadcrumbs. The report kind (`metadata.kind`) is
  structurally distinct from `script_error`. Next-launch reporting checks enablement too: a
  surviving sentinel found while the plane is disabled THIS launch is
  cleared silently, never reported.
- **The evidence outlives a failed persist.** Consuming the sentinel moves
  its evidence into a small durable **sentinel-carry** record (at most 8
  entries, ~7-day retention) stamped with a `crash_id` minted exactly once;
  the entry is discharged only when the rebuilt report reaches the durable
  sidecar or settles on the wire (accepted or terminal). If the sidecar
  refuses the write and the app dies before the memory copy delivers, the
  NEXT launch rebuilds the report from the carried evidence — under the
  SAME `crash_id`, so the ingest service de-duplicates the rare
  delivered-but-unacknowledged overlap, and an evidence entry whose
  `crash_id` already sits in the pending sidecar is never rebuilt at all.
  A crash opt-out clears the carry with the rest of the collection state,
  and a disabled launch clears it silently — a re-enable never resurrects
  pre-disable evidence.
- **Actor attribution.** The sentinel records the analytics decision and
  refreshes it when consent or the anonymous ID changes. A granted decision
  permits the current anonymous ID and session ID. Before a decision or
  after denial it records no IDs. The next launch uses only this snapshot.
  A missing decision in an older snapshot leaves both the actor and the
  reason absent. A later grant cannot supply either field for an old crash.
- **Optional log-tail attachment** (`crash_log_tail_enabled`, default OFF): when the
  knob is on and Godot's rotated file logging is enabled, the
  abnormal-termination report attaches a bounded tail (16 KiB) of
  `user://logs/godot.log`. Honesty notes: a native backtrace appears in that
  log only for editor/debug-template runs (a release-export crash leaves no
  backtrace in the log), even debug-template C++ frames may be symbol-poor
  because official templates are stripped, and the log contains arbitrary
  game prints — which is why the knob defaults off.
- **`NOTIFICATION_CRASH` is opportunistic only, never relied on.** Where it
  exists (desktop editor/debug builds), the SDK stamps a minimal
  pre-arranged marker on the dying thread — no allocation-heavy work, no
  network — which upgrades the next launch's report to
  `confirmed_crash: "true"`. The posture is fully correct without this ever
  firing.
- **Hybrid seam, nothing shipped:** the crash client probes for an optional
  native sidecar (`ShardPilotCrashSidecar`) at init. v1 ships **no**
  sidecar, no minidumps, no native symbolication; the probe is the entire
  seam.

### Sentinel transition model

The storage owner (poll caller or SDK worker) serializes these transitions. The
latest **desired snapshot** is distinct from the **last successful write**.
Equal snapshots mean durable/current; unequal snapshots mean a write is owed.
A null desired snapshot means disarmed. A **pending deletion** distinguishes
failed removal from an already deleted sentinel: successful removal discharges
it, and later pumps perform no sentinel IO. A successful new arm also supersedes
that pending sentinel clear. Three cleanup obligations remain independent:

- **Evidence purge:** condemned sentinel, raw stamp and carry must each be observed
  deleted under a durable guard. No desired arm or replacement discharges this debt.
- **Guard release:** after purge and any explicit decision commit, remove the
  temporary tombstone. A refused removal stays owed after purge completion and is
  retried without replaying a completed decision; a new arm waits for release.
- **Old-stamp cleanup:** a refused raw-stamp removal stays owed independently of
  sentinel deletion. All arm/update paths wait for its removal, including after a
  failed carry rewrite. An old stamp cannot confirm a different launch. A stamp
  written for the armed current launch still confirms that launch.

| Transition | Desired state | Durable work and retry |
| --- | --- | --- |
| Enabled boot / explicit enable | Current launch, actor, analytics session and pause posture | Arm only after the old purge and decision persistence finish. Failed arm remains owed. |
| Session/actor change, pause/resume | Replace the corresponding snapshot fields | One writer persists the latest whole snapshot; failed updates coalesce until the next crash-plane dispatch/pump. |
| Opt-out | Disarmed immediately; stop collection/egress before IO | Marker first, then settings. Before any purge deletion, persist the marker or a false-setting fallback. Retain the guard until settings and purge both finish. |
| Disabled boot | Disarmed; discard prior evidence | A tombstone or durable false setting guards the discard across restart. An unfinished discard stays owed until actual deletion. |
| Re-enable with purge owed | New desired snapshot; old evidence still condemned | Finish deletion before saving enabled settings, removing the tombstone, or arming. Never infer deletion from a desired snapshot. |
| Nonterminal quit drain that remains pumpable | Disarmed; cancel pending arm/update | Remove sentinel/stamp; a subsequent pump retries only a failed removal, never a completed removal or the canceled write. Carry reports retain their existing settlement rules. |
| Terminal shutdown | Disarmed; cancel pending arm/update | Attempt sentinel/stamp deletion once. Shutdown returns ok even if deletion is refused (after its other completion gates pass); the client no longer pumps, so the next launch may build one abnormal report. |

No sentinel write occurs while collection is disabled, including preflight,
neutralization, and retry. Only the tombstone/settings and deletions can persist
that decision. Every purge caller uses the same entry guard, including clean exit
while a condemned purge is owed. A refused tombstone falls back to a durable false
setting; if neither write succeeds, no deletion begins and collection stays off
until the guard and purge can recover. Re-enable cannot commit true or remove the
guard before disposal. The fallback, or a disabled-boot discard interrupted after
its tombstone, conservatively becomes a persisted opt-out on restart; explicit
enable is then required. Runtime pause/resume posture is remembered across consent flips,
without collecting a sentinel while disabled.

A requested purge is distinct from an observed failed purge. The diagnostics
hook reports `evidence_purge_failed` once per unresolved failure episode, including
a new episode after successful recovery; repeated failed pumps do not repeat it.

An arm/update failure sets `snapshot().crash.last_error` to
`sentinel_persist_failed`; the desired snapshot stays in memory for retry.
Successful `set_enabled(true)` establishes the durable decision, **not** a
successful arm. Until storage recovers, a crash can still lose a report or use
the last durable snapshot. If neither tombstone nor false-setting persistence works,
collection stops in memory and `set_enabled(false)` returns
`crash_persist_failed`, but a later process cannot reconstruct an unrecorded
opt-out: old evidence and the old/default enablement may survive. This is an
explicit storage-failure limit, not a guarantee of physical-media durability.

## Symbols lane: N/A for v1

Script frames are already symbolic (function/file/line from
`ScriptBacktrace`); v1 produces no minidumps and no native frames needing
symbolication, so there is no symbol-upload step and no symbols CI lane.

## Session reporting status

The SDK stamps `props.crash_reporting` on the existing session-start event.
It reports `off` when crash reporting is unconfigured or disabled, including
when the Web host assertion is missing. Otherwise the field is omitted until
the SDK has a result. A session never waits for the check.

The check runs on a separate asynchronous connection. It sends
`GET /api/v1/crashes/ready?app_key=…` with the configured crash bearer,
without player identifiers or a report body. A 204 response or accepted
upload confirms `on`. A permanent refusal of the app, address or key sets
`failed`. A temporary error leaves the result unknown until the next launch
or a conclusive upload. A late check cannot replace an upload result.

Results expire after seven days. The app's cache contains the status, time
and a digest that changes with the endpoint, key or app version. It contains
no bearer or player information. The SDK never revises a queued session.

## Opting out

Crash reporting runs under a **legitimate-interest posture**, separate from
analytics consent: ON by default on desktop and mobile with no first-run
decision, with a persisted per-app opt-out.

```gdscript
ShardPilot.crash.set_enabled(false)   # persists the opt-out (per app)
var state := ShardPilot.crash.is_enabled()  # {enabled: bool, reason: String}
ShardPilot.crash.set_enabled(true)    # back to the default
```

`set_enabled` takes a real bool: any other value refuses with
`invalid_enabled` and changes nothing (a truthiness coercion could flip
data collection on a typo).

- **Disabling stops collection, not just sending.** The in-memory disable
  applies immediately — before any IO: capture stops, egress stops, the
  breadcrumb ring is cleared, the armed sentinel is cleared as part of the
  opt-out's durable steps.
- **Queued sends are recalled.** A crash POST already handed to the
  transport but not yet started by the network driver is canceled at
  disable, and its write-ahead copy is removed — kept, it would re-send at
  the next re-enable, which is the same egress the opt-out stopped. A send
  the driver already STARTED settles on its own merits with unchanged
  retention semantics (an accepted response clears its copy; a transient
  failure retains it under the normal TTL/retry rules). If the copy's
  removal write fails, the removal stays owed — retried at every
  crash-plane dispatch point and excluded from resend passes until it
  lands.
- **Marker-first tombstone.** An opt-out uses an existing tombstone or
  attempts to write one before saving the disabled setting. Evidence removal
  requires a durable tombstone or a successful write of the disabled setting.
  If both fail, collection stays off and deletion waits for recovery.
  A tombstone found at launch disables collection. The opt-out
  is consolidated without enabling collection. Release the marker only after the setting
  is durable and the pending launch evidence has been removed.
  A refused marker write still returns
  `{ok: false, error: "crash_persist_failed"}` even when the fallback
  setting succeeds. Once that setting and cleanup are complete, subsequent
  dispatches leave them alone. A failed marker release retries separately.
  Re-enable cannot bypass an unfinished purge. The storage-failure
  limit and interrupted-discard behavior are stated in the transition model
  above; an unpersisted decision cannot be recovered from memory after exit.
- **Reads fail closed.** An absent record on a fresh install applies the
  default (enabled, desktop/mobile). A record that cannot be read, or that
  carries a malformed non-boolean value, disables the plane —
  `is_enabled()` returns `{enabled: false, reason: "settings_read_failed"}`
  — until an explicit `set_enabled` persists a readable decision again.
- **Web exception.** On Web exports `user://` is evictable browser storage,
  so **absence never means ON**: the crash plane starts disabled on every
  Web launch unless the host asserts `web_crash_host_assert_enabled: true` in
  `init()` for that launch (`is_enabled()` reason `host_assert_absent`
  otherwise). A readable persisted opt-out always wins over the host
  assertion; eviction of the record never re-enables anything.
- `is_enabled()` reasons: `""` (enabled), `opt_out`, `settings_read_failed`,
  `host_assert_absent` (Web), plus the facade-level `not_initialized`
  (before `ShardPilot.init`) and `crash_not_configured` (no
  `crash_url`).
- A disabled client still runs the pending-sidecar retention prune (below),
  so an opted-out install keeps no crash bodies past the retention window.

## Durability: the pending-report sidecar

Every report that reaches dispatch is persisted **write-ahead** to a bounded
per-app sidecar under `user://shardpilot/` before its first send attempt —
for a fatal report "later" does not exist. What is stored is the exact
encoded wire body, so a later resend is **byte-identical** and the ingest
service de-duplicates on the embedded `crash_id` (a UUIDv7).

- **Settlement.** An entry is removed when its send is accepted (2xx) or
  terminally rejected. The crash-plane classifier: **401 AND 403 are
  terminal**. Network failures, 429/5xx and 400/404 carrying the exact error
  code `kind_not_enabled` retain the report and retry. HTTP refusals in this
  set honor `Retry-After`; absent a valid delay, the existing jittered backoff
  applies. A bare 404 or another validation error remains permanent.
- **Resend: serial, oldest first.** The pass runs at init (the
  `capture_previous()` step, auto-run) and on `resend_pending()`; one report
  at a time, so server backpressure stops the whole pass. A `Retry-After` is
  persisted with the sidecar (clamped to one day) so the window survives a
  relaunch; an accepted send clears it. A retryable failure **without** a
  header arms the plane's own in-memory full-jitter backoff (the shared
  base-1 s/cap-60 s shape; the first consecutive failure retries on the next
  dispatch point) — an in-force window defers the pass and any live
  handled-error dispatch, while a **fatal** report always fires immediately.
  A 429 with the error code `crash_monthly_quota_fatal_reserve` (the rest of
  the monthly quota is kept for fatal reports) holds only handled-error
  reports for its `Retry-After`: the pass skips them and still sends fatal
  ones, and an accepted fatal send does not end that window.
  `shutdown()` never waits on an in-flight crash POST — the write-ahead copy
  makes teardown loss-free and the next launch re-sends.
- **Bounds.** At most 8 reports, 64 KiB per encoded body, 384 KiB total.
  Over-bounds, the oldest **non-fatal** entries are evicted first; fatal
  entries shield against a non-fatal newcomer (the newcomer is the one
  dropped). Entries older than about seven days are discarded on read — a
  prune that runs even while the opt-out holds. The caps are enforced on
  every write; a load drops malformed entries but does not re-apply them.
- **Oversized reports are bounded, never left unpersisted.** A report whose
  encoded body would exceed the 64 KiB per-entry cap (deep backtraces,
  locals capture, attachments) sheds weight in a fixed order — frame
  locals, the log tail, breadcrumbs, threads beyond the first, the frame
  tail (innermost frames kept), host-supplied context/metadata values —
  until it fits, and lists what was shed in `context.truncated` (also
  counted in the `truncated` snapshot counter). The error site, exception,
  and report identity always survive, so the write-ahead guarantee holds
  for every report whatever its raw size.
- **Memory fallback is a degradation, not durability.** When the durable
  write fails, the report is retained in memory for the session (same
  bounds) and surfaced via `snapshot()`; it does not survive a restart.
- **A non-fatal report both tiers refuse is dropped, never fired blind.**
  When the sidecar write fails AND the memory fallback cannot admit the
  report (it is full of fatal entries a non-fatal newcomer may not evict),
  `emit()` returns `{ok: false, error: "crash_persist_failed"}`, counts the
  drop, and surfaces it through the diagnostics hook — it is NOT sent
  fire-and-forget, which would bypass the write-ahead guarantee and the
  backpressure windows. Only a **fatal** report pierces storage refusal:
  the process may be dying and the immediate send is its only chance.

## Wire body (contract facts)

Report bodies conform to the public ShardPilot crash-ingest contract
(`crash-ingest.v1`):

- Report kinds: `script_error` (Tier 1, sampled unless fatal) and
  `abnormal_termination` (Tier 2 sentinel; never carries a fabricated
  stack). The kind rides `metadata.kind` and the grouping components. The
  body has **no top-level `kind`**: that field is the contract's own
  event-kind enum (`crash`, `anr`, `hang`; absent means `crash`), and both
  SDK kinds are ordinary crashes there.
- `context` and `metadata` are **flat string maps**. SDK-stamped context
  keys include `runtime` (`"godot"`), `runtime_version` (the engine version
  string), `sdk_version`, `error_type`/error-site keys on Tier-1 reports,
  `backtrace_available`, and — on abnormal-termination reports —
  `previous_launch_id`, `session_started_at`, `detected_at`,
  `duration_upper_bound_ms`, `confirmed_crash`.
- `breadcrumbs` entries are `{name, message, timestamp}` (name = the
  `record_breadcrumb` category argument). Thread ids are strings.
- Reports captured with analytics consent use the SDK's existing
  `anonymous_id`. An abnormal termination can also carry the captured
  `session_id`. Without a grant, new reports omit both fields and carry
  `"identity_withheld":"no_analytics_consent"`. A script error uses the
  decision when it entered the logger, even if the next pump runs later.
  Crash collection still follows its independent opt-out.
- Bodies are bounded at capture: context keys are capped in count and
  length (the count caps **supplied** entries — distinct keys colliding
  onto one truncated name cannot extend the walk; a `<trimmed>` key
  records how many entries went unvisited), free text is truncated, and
  the encoded body must fit the sidecar budgets above. Container values inside `error_data.context` are copied
  through a bounded snapshot — depth ≤ 4, at most 32 entries per
  Dictionary/Array level (the tail is never walked; a `<trimmed:N>` array
  element or `<trimmed>` dictionary key records the remainder), cycles
  refused with a `<cycle>` marker, nested strings clamped to 512
  characters — before being flattened into the context string map.
  Config-derived report fields (`app.key`, `app.version`, `app.build_id`,
  `platform`) clamp to the same 512-character budget at report build, so
  an oversized config string can never hold a report over the write-ahead
  cap (the events envelope is unaffected — `app_version` stays verbatim
  there).

Configuration knobs for this plane are listed in
[configuration.md](configuration.md); the privacy inventory of everything
the crash plane persists is in [privacy.md](privacy.md).
