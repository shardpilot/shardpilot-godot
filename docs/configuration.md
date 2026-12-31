# Configuration

Supply the workspace, app, and environment keys shown in ShardPilot.

`ShardPilot.init(config)` takes one Dictionary. Initialization is explicit —
enabling the plugin starts no traffic and no IO — and validation-first: an
invalid config fails init with a distinct error code and leaves the SDK
uninitialized (a previously initialized client keeps running). **Unknown keys
fail init** with `unknown_config_key`, including keys whose
value is `null` and keys that are not strings. Invalid **types** on known keys
also fail init. Configuration keys are case-sensitive; use only the keys below.

```gdscript
var result := ShardPilot.init({
    "ingest_url": "https://YOUR-INGEST-HOST",
    "workspace_key": "YOUR-WORKSPACE-KEY",
    "app_key": "YOUR-APP-KEY",
    "environment_key": "YOUR-ENVIRONMENT-KEY",
    "publishable_key": "YOUR-PUBLISHABLE-KEY",  # Mode A (see Authentication modes)
    "app_version": "1.0.0",
    "app_build": "100",

    # Crash reporting (recommended) — separate service, separate static key:
    "crash_url": "https://YOUR-CRASH-INGEST-HOST",
    "crash_key": "YOUR-CRASH-WRITE-KEY",

    # Remote config (optional) — separate service, publishable-key auth:
    "remote_config_enabled": true,
    "app_url": "https://YOUR-REMOTE-CONFIG-HOST",

    "diagnostics": func(issue: Dictionary) -> void: pass,
})
# result: {ok: bool, error: String} — error "" on success.
```

## Required keys

| Key | Meaning |
|---|---|
| `workspace_key` | Workspace scope (non-empty String). |
| `app_key` | App scope (non-empty String). |
| `environment_key` | Environment scope (non-empty String). |
| `ingest_url` | Analytics ingest **base** URL. Base-URL shape rule for every URL key: `http(s)`, no query/fragment/userinfo, no path (the SDK appends routes); plain `http` only for loopback hosts. |

Plus exactly one ingest credential — see Authentication modes.

Missing required keys fail with `<key>_required`; wrong types with
`invalid_<key>`; a non-Dictionary config with `config_required`. A `null`
value on a known key reads as the key being **absent** — required keys refuse
with their `_required` code, optional keys apply their documented defaults
(so a JSON-derived config like `{"platform": null, "spool_enabled": null}`
behaves exactly as if the keys were omitted; reference-SDK parity — Lua
cannot even represent a present-but-nil key).

Argument validation is universal across the public surface: every call
accepts loosely-typed (e.g. JSON-decoded) values and answers a wrong-typed
argument with its documented refusal — never an engine script error at the
call boundary. State-changing calls return their documented error codes
(`invalid_user_id`, `event_name_required`, …); never-fail getters return
their defaults — the `default` arguments of the typed remote-config getters
included: on a missing key or type mismatch the caller's default rides back
**verbatim** (so `null` is a valid absent-sentinel default), while a stored
value of the getter's type always wins over it; non-Dictionary
`props`/`context` are treated as absent (reference-SDK parity) — absent
props ride the wire as the empty object `{}` (the envelope always emits
`props` and the ingest contract types it `object`; never `null`), while an
absent context is omitted from the envelope entirely. The `shutdown` argument is
a finite nonnegative timeout; there is no reason alias. The end uses
`"app_final"` unless an expired pause resolves first as `"idle_timeout"`.

## Authentication modes

The events/consent ingest endpoint accepts two credential kinds. Configure
**exactly one**:

- **Mode A — `publishable_key`** (publishable key). The non-secret publishable ingest
  key (an `sp_ingest_`-prefixed value from the console), sent verbatim as the
  `Bearer` credential. Designed to be client-embeddable; it is still a
  credential — keep real values out of source control.
- **Mode B — `token_provider`** (per-tenant ingest JWT). A Callable the SDK
  invokes as `token_provider.call(callback)` on the **main thread**; your
  game fetches a short-lived ingest JWT from **your own backend** and calls
  `callback.call(token: String, expires_at_unix_ms: int, error: Variant)`.
  The SDK caches the token in memory only, refreshes it 60 s before expiry,
  and re-mints immediately on a 401. On the threaded runtime minting is
  always asynchronous. Inside the refresh lead the still-valid token keeps
  publishing while the refresh runs; a token past actual expiry is never
  sent — the publish waits for the fresh mint instead of collecting a
  guaranteed `401`. `identify()` to a new subject drops the cached token
  (and discards any mint still in flight for the previous identity), so
  verified-actor work always rides a token minted for the current subject.

Host callbacks must return without blocking the game thread. A provider
attempt expires after 30 monotonic seconds without a completion answer.
A new attempt gets its own identity fence; late or repeated callbacks cannot
replace a token or clear the new attempt. The main loop must keep advancing.

Without either ingest credential, init returns `auth_required`. Supplying
both returns `auth_mode_conflict` unless remote config, client Promotions or native client checkout
is enabled. In that case the token provider authenticates analytics ingest.
Other endpoints use their own credentials.

- **Remote config** authenticates with the publishable key only — a Mode B
  ingest JWT cannot authenticate it. With `remote_config_enabled: true`, a
  `publishable_key` is required even in Mode B (`remote_config_publishable_key_required`
  otherwise), and configuring both credentials becomes valid: the
  `token_provider` keeps the ingest Bearer. The `publishable_key` authenticates
  remote config, Promotions lineup and purchase reference requests. Configure `workspace_key` and `environment_key` using
  workspace/environment keys. The route is always
  `/config/v1/{workspace_key}/{environment_key}`; only Granted sends the SDK
  anonymous ID in `X-ShardPilot-Anonymous-Id`.
  No host user identifier or targeting attribute is attached. Queued requests
  drop identity after any intervening denial; a late grant cannot add it.
  Validators and response caches follow that dispatch selection. Denial retains
  the cache file and getters' last-served values, while startup and fetches only
  reuse matching scopes.
- **Client Promotions** requires a publishable key, including in Mode B
  (`promotions_publishable_key_required`). Only the lineup request carries
  this key. Creative downloads carry no authorization header.
- **Crash ingest** authenticates with a **static `crash:write` key** only —
  no token-provider mode on that plane. With `crash_url` set,
  `crash_key` is required (`crash_key_required` otherwise).

## Optional keys

| Key | Default | Meaning |
|---|---|---|
| `app_url` | absent | Application base URL for remote config and Promotions. Promotions requires an HTTPS origin. Enable each feature explicitly. |
| `promotions_enabled` | `false` | Enable store lineup and creative fetches on a client. Requires `app_url`, `app_version` and the publishable key for a supported store. |
| `purchase_reference_enabled` | `false` | Allow explicit [purchase reference](#purchase-references) requests from a native client with a publishable key. |
| `promotions_store` | platform | Defaults to `app_store` on iOS or `google_play` on Android. Set one of these explicitly for another platform. |
| `promotions_placements` | `[]` | Request up to 20 distinct placement keys. An empty array sends no placement filter. |
| `remote_config_enabled` | `false` | Enable remote-config fetches and typed getters. Requires `app_url` and `publishable_key`; no fallback to `ingest_url`. |
| `crash_url` | absent (disabled) | Crash ingest **base** URL (separate service; base-URL shape rule). Enables the `ShardPilot.crash` plane. Requires `crash_key`. |
| `crash_key` | absent | The `crash:write` API key for the crash plane. |
| `source` | `"client"` | Envelope source enum: `"client"`, `"server"`, or `"backend"` (`invalid_source` otherwise). |
| `platform` | auto | Defaults from `OS.get_name()`. Analytics and crash reports fold known aliases into `web`, `windows`, `macos`, `linux`, `ios`, `android`, `tvos`, `ps4`, `ps5`, `xbox`, `switch`, or `other`; unknown and empty values use explicit `other`. OS name metadata remains the engine's original string. |
| `app_version` | absent | Sent **verbatim** on every event — the SDK never normalizes it (normalization is server-side; a non-conforming string is invisible to release detection). |
| `app_build` | absent | Build identifier on the envelope. |
| `anonymous_id` | absent | Identity override. Must pass the identifier rule below or init fails with `invalid_anonymous_id` — rejected, never truncated, never silently replaced. An override differing from the persisted identity record reads as a **fresh identity** — consent returns to unknown and the offline spool purges (see Identifiers). |
| `batch_size` | `25` | Events per batch publish (1–100). |
| `flush_interval_seconds` | `15.0` | Idle flush cadence: how long queued events may wait before the per-frame pump publishes them without an explicit `flush()` (number > 0). The deadline is armed only while something is queued, so an idle game issues no requests at any value. **Retry pacing does not lengthen with it** — a retained batch and a retained consent receipt keep their own deferral windows. There is no "off": before this knob existed, never publishing without an explicit `flush()` was the behaviour, and queued events were dropped at the 1000-event queue cap when none came. **Range: greater than 0 and at most 86400 (24 h)** — the same ceiling the SDK clamps a server `Retry-After` to. Set a long interval, up to that ceiling, for near-manual batching. |
| `session_timeout_seconds` | `30.0` | Background session timeout for client-source analytics: finite number greater than 0 and at most 86400; fractional milliseconds round upward. See automatic session lifecycle below. |
| `http_timeout_seconds` | `15.0` | Per-request transport timeout (number greater than 0 and at most 86400). Shares the cadence/session-timeout 24 h ceiling: these are seconds-valued knobs turned into millisecond integers, and a value beyond that overflows rather than meaning anything. |
| `request_compression_enabled` | `true` | gzip-compress analytics batch bodies over 1 KiB (`Content-Encoding: gzip`). Sub-threshold bodies go uncompressed — gzip's 18 bytes of framing make a single-event batch bigger, not smaller. **The ingest body cap applies to the UNCOMPRESSED body**, so compression buys throughput and not headroom: `batch_size` still governs how large a body gets. See Request compression below. |
| `spool_enabled` | `true` | Durable offline event spool. Disabling also deletes any previously persisted spool record at the next init. |
| `consent_kind_emission_enabled` | `true` | Emit the `kind` field (`anon` / `user_verified`) on consent-receipt wire payloads (default-ON fleet-wide). The escape hatch strips `kind` from the wire only; the stored receipt always keeps it — kind drives credential selection and verified-receipt parking regardless. |
| `device_details_enabled` | `true` | Set to `false` to omit normalized `os_name`, `os_version`, and mobile `device_model` fields from admitted `app.session_started` events. |
| `spool_max_events` | `500` | Spool entry cap (≥ 1); oldest evicted first. |
| `spool_max_bytes` | `262144` | Approximate spool byte budget (1024–393216). The 384 KiB ceiling is a deliberate fleet-parity file budget, not an engine constraint. |
| `rejection_capacity` | `64` | Retained per-event rejections, oldest evicted first; positive integer or whole-number float. Non-finite, fractional, and other values fail with `invalid_rejection_capacity`. |
| `diagnostics` | absent | A Callable receiving one Dictionary per non-accepted outcome (below). Delivered on the main thread. |
| `log_level` | `"warn"` | Platform log threshold: `debug`, `info`, `warn`, `error`, or `off`; invalid values return `invalid_log_level`. `off` preserves the structured hook and signals. |
| `quit_flush_enabled` | `false` | Desktop-only: the SDK takes over quit handling (`auto_accept_quit = false`), runs a bounded network flush (hard deadline ~500 ms) on the close request, then quits. Must not be combined with the host's own quit interception. Off by default: the default quit path is a disk-only persist — undelivered events ride the spool. |
| `focus_persist_enabled` | `false` | Opportunistic disk-only persist on `NOTIFICATION_APPLICATION_FOCUS_OUT`. |
| `crash_consent_posture` | `"legitimate_interest"` | `"diagnostics_category"` opts the workspace into diagnostics-category consent receipts (see [privacy.md](privacy.md)). |
| `web_crash_host_assert_enabled` | `false` | Web-only per-launch crash-plane assertion (see [crash.md](crash.md) — on Web, absence of a stored decision never means ON). |
| `crash_sample_every` | `1` | Deterministic non-fatal sampling: every Nth report, where N is a non-negative integer (whole-number JSON floats accepted). `0` sends none, `1` sends all. Fatal reports bypass sampling. |
| `crash_session_max_reports` | `100` | Per-session cap on non-fatal crash reports (int ≥ 1). |
| `crash_locals_enabled` | `false` | Opt-in locals capture on crash backtraces (release exports additionally need the `always_track_local_variables` project setting). See [crash.md](crash.md). |
| `crash_log_tail_enabled` | `false` | Attach a bounded `user://logs/godot.log` tail to abnormal-termination reports. See [crash.md](crash.md). |

## Purchase references

With analytics consent for this installation, call `ShardPilot.fetch_purchase_reference(callback)` before checkout. The Dictionary reports admission. The callback receives `ok`, `reference` and `error`, including immediate refusals.
On success, pass the UUID unchanged as App Store `appAccountToken` or Google Play `obfuscatedAccountId`. Clear any previous store value before a new checkout. A reference cannot prove payment.

`ShardPilot.get_purchase_reference()` returns the current in-memory value or `""`. An `offline` failure preserves the previous value. A new consent decision, identity change, shutdown or other failure clears it.
Requests never retry automatically. If `consent_required` is returned, check that the installation's grant was recorded before requesting again. A refused grant can remain in the consent queue. Other errors are `disabled`, `not_initialized` and `unavailable` (including Web exports and token-only clients).

## Promotions

Set the Promotions options on your normal init configuration. Use the placement
key configured for the app. The following example uses a Google Play shelf.

```gdscript
config["promotions_enabled"] = true
config["promotions_store"] = "google_play"
config["promotions_placements"] = ["more_games"]
config["app_url"] = "https://YOUR-APPLICATION-HOST"
# config also supplies app_version and your publishable_key.
var initialized := ShardPilot.init(config)
if initialized.ok:
    ShardPilot.refresh_promotions(func(result: Dictionary) -> void:
        if result.ok and result.delivery == "ready":
            $ShelfHost.show()
    )
```

The refresh callback runs on the game thread and reports the delivery state
(`ready`, `off`, or `holdout`) and whether the SDK used its cache. Creative
downloads can finish after the callback. When the user opens the shelf, pass
the host's current presentation and age decisions. A shelf needs a visible
`Control` parent and at least one eligible card with verified media.

```gdscript
var shelf: ShardPilotPromotionShelf

func open_more_games(allowed: bool, age: int, child: bool, offline: bool) -> void:
    var context := {
        "presentation_allowed": allowed, "age": age, "child": child, "offline": offline,
        "language": TranslationServer.get_locale().replace("_", "-"), "orientation": "portrait",
    }
    shelf = ShardPilot.show_more_games_shelf("google_play", "more_games", context, $ShelfHost)

func on_presentation_changed(context: Dictionary) -> void:
    if is_instance_valid(shelf):
        shelf.update_context(context)
```

Call `dismiss()` when the host closes a shelf. The shelf reports its own
interactions. For custom UI, check `is_promotion_ready(store, placement, context)`,
then obtain card handles from `promotion_lineup(store, placement, context)`.
Report a visible card with `report_promotion_shown(card, context)`. Use
`open_promotion_store(card, context)` for the SDK-built listing URL and click
report, or `report_promotion_clicked(card, context)` for a host-handled click.
Call `report_promotion_closed(card)` when that display closes.

If the SDK cannot save a required frequency counter, both click methods
return `false` before reporting the click or opening a store. Keep the
displayed card to retry after storage recovers. A successful retry starts
the configured rest period. A host-handled click still records rest for the
displayed card after the lineup needs refreshing. Store navigation requires
a current match. For an interstitial, time spent asleep counts
toward the session timeout even when analytics consent is absent. A shorter
interruption keeps the current session cap.

The SDK revalidates the lineup after five minutes in the foreground, honors
server retry delays, and uses verified data only through its offline limit.
The separate `set_promotions_counters_consent(granted, child)` decision
controls durable frequency caps. Analytics consent controls interaction
events. See [Promotions data](privacy.md#promotions).

## Analytics retry age

Delivery is best effort. Events keep their original `event_id` and wire envelope
bytes while eligible: seven days from local SDK intake. A try without an answer
sets no shorter limit; the event is repeated under the same `event_id` until it
is seven days old, and counts once by it.

The SDK stores the local intake time outside the wire envelope and never waits
for a local disk write before sending a batch. A device without free storage can
still send events and retry them in memory. Consent receipts, crash reports and
remote config keep their own existing retry policies.

Missing or invalid local intake times expire conservatively, including records
written before this metadata existed. An intake time ahead of the device clock
(after the clock is set back) starts again instead of expiring saved events, and
older records carrying extra delivery fields stay eligible while their intake
time is valid. Host `event_ts` values never refresh local intake age. Each
expired event increments `spool_expired` and `dropped` once per client instance
and produces an event diagnostic with its original ID. Eligible batch members
continue independently.

## Identifiers

Anonymous IDs additionally refuse ASCII control bytes `0x00`–`0x1F`,
`0x7F`, and leading/trailing SP or HTAB at configuration and
`set_anonymous_id()`, with
`invalid_anonymous_id`. No character is stripped or replaced by the SDK.
Remote-config header construction defensively omits an unsafe identity.
Interior spaces remain literal; an identity made only of SP/HTAB is refused.

Identifiers (`user_id` and `anonymous_id`, however supplied) must be
non-empty Strings of at most **512 bytes**. Oversized values are rejected
exactly like empty ones — never truncated, since truncation could collide
distinct identities: `identify` returns `invalid_user_id`,
`set_anonymous_id` returns `invalid_anonymous_id`, each keeping the previous
identity, and an out-of-bounds config `anonymous_id` fails init. The bound
is a persistence budget: identifiers are persisted verbatim in the identity
record and in every retained consent receipt, and the clamp keeps those
records small at the outbox's 32-receipt worst case while staying generous
for legitimate identifiers. A persisted identity record whose
`anonymous_id` is missing, empty or oversized is treated as malformed at
load. Consent receipts are built only from accepted identifiers, so their
load-time check requires a non-empty String.

A UUIDv7 anonymous id is generated and persisted automatically when none is
configured. `get_anonymous_id()` returns the current value (`""` when unset)
so a host can hand it to its own backend at token-mint time; the SDK sends
on the wire the same anonymous id it returns. `identify(user_id)` attaches a
user identity; under Mode B the token subject must match for the identity to
count as verified (see [privacy.md](privacy.md) on receipt keying).

A configured `anonymous_id` override that **differs from the persisted
identity record** is an identity change at init and reads as a fresh
identity: the consent decision on record belongs to the previous actor, so
consent returns to **unknown** (ask again), the previous actor's spooled
events purge, and the override persists without the old decision. A host
that manages its own ids and passes the same value every launch is
unaffected — a matching override restores the persisted decision exactly as
before. To rotate the pseudonym of the SAME player mid-session, use
`set_anonymous_id()` (which carries the decision across the rotation under
its pending-work and persist guards) rather than changing the configured
override between launches.

`set_anonymous_id()` switches the identity only together with its durable
record: when the identity write fails, the rotation returns `{ok: false,
error: "identity_persist_failed"}` and the previous id keeps ruling — memory
and disk never disagree, so no event can be tracked under an id the next
launch would not recognize (under Mode B the offline spool is filtered by
the persisted id at load, and a half-switched rotation would silently lose
every event tracked after it). Retry the rotation once storage recovers.

Under Mode B, changing the subject with `identify()` is **refused** with
`{ok: false, error: "events_pending"}` while queued, retained, or spooled
events still carry a different previous `user_id` — the same code the
`set_anonymous_id()` rotation guard uses, and the fleet-wide shape: a
credential's lifetime never straddles subjects, because the ingest service
hard-rejects an envelope whose `user_id` differs from the token subject.
Call `flush()` first — the previous subject's work delivers under the
bearer that still vouches for it (or settles terminally), which clears the
pending set — then call `identify()` again. Events tracked with no
identity attached (before any `identify()`) never block an identity
change, and Mode A is unaffected entirely.

`set_anonymous_id()` has one further refusal, and it does **not** clear by
flushing: `{ok: false, error: "consent_evidence_unreadable"}`. It means the
retained consent-receipt trail on disk exists and could not be read, so the
SDK is withholding a stored grant for this session. That trail may hold a
refusal by the CURRENT anonymous id, and rotating would carry the withheld
grant onto a new one — where a healed trail's old-id receipts are classified
as another actor's and dropped, reopening analytics against a refusal that was
never resolved.

Recovery is a **fresh decision**, not a retry: call `set_consent()` with the
choice the user makes now. That supersedes whatever could not be read, ends
the withholding, and releases the rotation. Retrying the rotation, flushing,
or waiting will not clear it — there is nothing pending to drain. Re-asserting
the id already in force is a no-op and is never refused. The condition is also
surfaced as a `consent` diagnostic with code `consent_outbox_unreadable` at
init, so a host can detect it without waiting for a refused call.

## Schema compatibility

Each event envelope carries a `schema_version`. The default is version 1.
Use the schema registered for the event in the app’s tracking plan.

## Diagnostics hook and snapshot counters

Per-event `rejected` outcomes are retained without an opt-in hook.
`ShardPilot.get_rejections()` returns oldest-first copies of their `event_id`,
`status`, `code`, and `message`. The configurable ring defaults to 64 entries;
it belongs to one client instance, is neither persisted nor retried, and
clears on shutdown or reinitialization. `snapshot().rejected` stays cumulative.
Without a valid `diagnostics` hook the default engine channel emits bounded
warnings; the hook replaces that channel without changing retention.

The awaited `flush(timeout_seconds = 10.0)` result adds `rejected` and `rejections` to `ok` and
`error`: totals and retained records since the previous successful flush.
Pending calls do not consume that window; automatic delayed responses are
included when the next explicit flush completes. Empty later flushes report
zero new rejections while the ring remains readable. See
[Batch verdicts](../README.md#batch-verdicts) for the shared contract and warning
limits. Successful transport completion can contain rejected events.
Exits without a returned core verdict, including validation failures and
interrupted waits, still include `rejected: 0` and `rejections: []`; these exits
do not consume the history.

The `diagnostic(issue: Dictionary)` signal accompanies each hook delivery,
including when no hook is configured. Hook and signal receive independent
redacted copies, on the main thread, with ownership checked between deliveries.
Platform logging runs through the same boundary after the core operation finishes.
A custom Godot Logger that replaces the client suppresses its outgoing hook and
signal. This diagnostic deferral preserves synchronous token-provider completion.
The `consent_changed(state: String)` signal runs after an applied decision;
refusals and the forced-minor ordinary-denial no-op emit nothing. If a diagnostic
callback applies a newer decision before notification, the superseded decision
is not emitted afterward, even if the newer decision returns to the same state.
A hook that reinitializes the SDK prevents the outgoing client's signal from reaching the
replacement. Configured and current provider credentials, plus rotated tokens
still owned by queued, active or delivering requests, are removed from diagnostic
fields, rejection history and SDK-owned platform output. Completed request tokens
retire at the next provider rotation; retention does not grow with client age.
Deferred logs hold already formatted, redacted text, not credential history.

The optional `diagnostics` Callable receives one Dictionary per non-accepted
outcome, on the main thread. `scope` distinguishes the plane: `"event"`
(per-event non-accepted statuses parsed from a 202 batch response, with the
server code, and local `spool_expired` drops with the original `event_id`), `"batch"` (non-2xx batch outcomes, such as the `ingest_paused`
kill switch), `"spool"` (entries dropped
from the offline spool, with a count: terminally rejected batches,
load-time identity mismatches, and `spool_overflow` cap evictions),
`"consent"` (dropped receipts:
permanent rejections, `outbox_overflow` evictions with a count,
explicitly discarded parked receipts), `"crash"` (crash-plane delivery
failures), and `"config"` (a value supplied to `init` that the SDK could not
use, reported once at initialization rather than per event).

The one `"config"` diagnostic today is `platform_unmapped`:

```gdscript
{ "scope": "config", "status": "ignored", "code": "platform_unmapped",
  "platform": "FreeBSD" }
```

It fires once when the `platform` you supplied has no known mapping, including
an explicitly blank string.
Analytics and crash reports then carry `other`. The diagnostic returns your
original value verbatim so a typo remains visible; its existing `ignored`
status describes that original spelling, not a dropped event or field.

Case and surrounding whitespace are ignored, and known aliases are
canonicalized: `Web`, `OSX`, `browser`, `win32`, and `steamdeck` still reach
the wire without a warning. All twelve canonical values listed above,
including explicit `other`, are recognized and produce no warning.

Omitted or null platform settings use automatic detection without a warning;
an unrecognized engine target sends `other` on analytics and
crash reports. Supply a recognized canonical value explicitly to name such a
target more precisely.

`ShardPilot.snapshot()` returns a copy of the counters: the events plane
(`enqueued`, `dropped`, `published`, `failed_batches`, `accepted`,
`rejected`, `duplicates`, `observed`, `suppressed`), the consent plane
(`consent_recorded`, `consent_failed`, `consent_persist_failed`,
`consent_outbox_evicted`, `consent_outbox_persist_failed`,
`consent_parked_discarded`, `consent_rekeyed`), the spool (`spooled`,
`spool_resent`, `spool_evicted`, `spool_expired`, `spool_persist_failed`), the latches
(`last_error`, `last_consent_error`, `last_event_issue` — the most recent
refusal/failure codes, not health flags), and — when the crash plane is
configured — a `crash` sub-dictionary with that plane's counters (including
the capture path's internal error counter, which is never printed).

The three `track_level_*` verbs and `track_ad_impression_revenue` count each
validation or `source_not_client` refusal in `dropped` and set `last_error`
to the returned code. A refusal delegated to `track()` keeps that path's
existing accounting and is not counted again. A `track()` call refused with
`schema_version_invalid` (its per-event `options`) also counts one drop and sets
`last_error`, without queuing or opening a session. Accepted calls add no drop;
before initialization there is no client counter. This does not redefine
unsuccessful session, configuration or crash operations as dropped events.

`suppressed` counts the defined per-event statuses `suppressed_no_consent`
and `suppressed_ad_revenue_consent`, once per returned event and across
batches. An aggregate suppression count is not added a second time, and an
unknown `suppressed_*` status is not treated as a defined suppression.
The existing aggregate-only response fallback is unchanged. Consent diagnostics
and a publish's current refusal reason do not borrow an earlier analytics
validation error from the diagnostic history.

## Pacing and retries (fixed behavior, no knobs)

A server `Retry-After` (on `429` **and** `5xx`) defers the next publish on
that plane, clamped to 24 h. The header accepts delta seconds or an HTTP-date
in UTC (IMF-fixdate, RFC 850, or asctime). Positive date remainders round up
to whole seconds; expired dates add no remaining server delay. Without a
valid header, retries back off with full jitter (base 1 s, cap 60 s). The
events plane, the consent plane, and the crash plane keep independent
deferral state. The remote-config client adds a
`429 Retry-After` cooldown of its own (floor 1 s, clamp 24 h, in-memory
only, scoped to the identity whose fetch was backpressured — rotating the
anonymous id neither inherits nor forgets another scope's window). Deferrals
pace retained work: a stored events-plane deadline reloaded at launch is
honored only while envelopes it paced actually re-send. Retries advance on
the SDK's frame pump; fresh events also publish at the configured idle cadence.
`await flush(timeout_seconds = 10.0)` waits for captured work; later intake does
not extend its fence. Local denial purge or retry-age expiry completes a fence
successfully with loss counters/diagnostics, not a delivery guarantee. Undelivered
captured items that cannot be persisted return `spool_persist_failed`.
A disk without room for new events gives up the oldest saved ones for them, twice as
many each time, until the record fits. The whole record is then tried once more,
because the file may only have been locked for a moment. Every other write of the
spool, such as the one at launch, leaves the saved file as it is when the disk refuses
it, and is repeated later: the file holds all of those events already.
`await shutdown(timeout_seconds = 10.0)` ends once and waits for its final flush,
then tears down even when persistence fails. At a full queue the final session
end can ride the durable spool. Network timeout with durable retention returns
`pending`; undurable event/receipt loss returns `spool_persist_failed`. Concurrent/repeated shutdowns retain the first
result until valid reinitialization. No shutdown reason alias remains.
Timeouts are finite nonnegative seconds, including zero; other values refuse
with `invalid_timeout_seconds`. The bound includes a final slice reserved for
worker finalization: one quarter of the timeout, at most 250 ms (50 ms of a
200 ms timeout, 250 ms of a timeout of 1 s or more). A blocked
worker is abandoned rather than joined; incomplete finalization reports a
persistence failure instead of claiming durable retention.


## Request compression

Analytics batch bodies over 1 KiB go out with `Content-Encoding: gzip`. A batch
body is the same envelope keys repeated per event — close to the best case
deflate has — so a full batch comes down to a few percent of its size (measured
in the suite: 6497 plain bytes to 829 on the wire, 12.8%). Smaller bodies are
sent as they are: gzip costs 18 bytes of framing before deflate's own block
overhead, so a single-event batch comes out larger, and the CPU is spent either
way.

The batch route only. The consent write is a single decision that sits under
the threshold anyway, the remote-config fetch has no body, and the crash upload
goes to a different service.

**A deployment that cannot read the coding never costs you events.** It answers
`400` with detail code `unsupported_content_encoding` (it predates gzip
acceptance) or `invalid_content_encoding` (the bytes arrived unreadable). That
arrives as an ordinary permanent 4xx, which this client drops the batch on —
correct for a validation failure, wrong here, because the next attempt sends
*different bytes*. So an encoding refusal both latches compression off for the
session **and retains** the batch, which then goes again uncompressed.

Two things guard that, and each has a test:

- The match is on those **detail codes**, never the bare `400`. A status-only
  match would switch your transport off in response to an unrelated defect
  **and** start retaining batches the server rejected permanently, so they
  would be re-sent and re-rejected on every later launch.
- The latch is gated on what the driver **actually sent**. A request that was
  never compressed cannot have been refused for its coding, so a
  refusal-shaped response after an uncompressed publish changes nothing.

Set `request_compression_enabled = false` to opt out.


## Automatic session lifecycle

The SDK owns the optional [crash reporting status](crash.md#session-reporting-status)
on session starts. Continue to use the existing crash settings and opt-out.

For `source: "client"`, an active session times out after 30 seconds in the
background (`session_timeout_seconds` overrides it). Android/iOS use application
pause and focus notifications; Web uses focus notifications. On desktop only
minimization counts: ordinary alt-tab and focus changes do not. The autoload
observes the main window's mode on its always-processing frame callback;
pausing the SceneTree alone does not count as backgrounding. Detection uses the
engine platform, independent of the caller's event `platform` metadata.

A shorter stay keeps the session. At or beyond the deadline, foregrounding or
the next valid host event enqueues `app.session_ended` with reason `idle_timeout`,
then immediately `app.session_started` with a new ID and sequence 1, before
that host event. A gameplay or tutorial call in the background is not such an event:
it stays in the paused session, see
[When gameplay calls go out](#when-gameplay-calls-go-out). The end is stamped at
`max(latest accepted event, min(pause + timeout, now))`: a backward wall-clock
correction cannot put the deadline beyond now, except when preserving the
accepted-event lower bound requires it. A session opened while still in the
background starts its own timeout at its start, including an explicit
`session_start()` replacement; later activity does not extend that pause.
Duplicate pause/resume signals do not create extra boundaries. Foreground
silence never ends a session. Startup foreground signals create no session.
`session_end(reason = "session_end")` ends an active session without opening a
replacement. It returns success without an event when no session is active; a
non-string reason is refused as `invalid_reason`. Explicit `session_start()`
ends an active session first with reason `session_start`, unless a tutorial, a
progression, a resource call or a promotion opened that session by itself: then it is
the same visit, and the start is announced in it. Both verbs preserve an
already expired background deadline as `idle_timeout`. If the old end cannot be
queued or durably captured, the call refuses and retains the old session for
retry. A replacement start can itself be refused after the old end was accepted;
retrying then creates only the new start.

Close and Android-back notifications are cancellable requests: they do not end
the session or disarm the crash sentinel. The opt-in SDK-owned quit path performs
its bounded network window and requests engine quit; terminal effects still
belong to actual tree exit.
`shutdown()` and the actual tree-exit quit drain close
an active session once, without opening a replacement. The end uses `app_final`
unless the background deadline has expired, when it keeps `idle_timeout` and
the deadline timestamp. Quit drains remain disk-only and bounded on the worker;
when the queue is full, its activity and end are captured together in order. As with
other quit persistence, a missed drain deadline or unavailable/full storage cannot
guarantee that the event survives exit. The persisted remnant keeps activity
before its terminal end, including repeated drains after cap eviction. A
terminal end clears the session ID for all sources; later non-client activity
uses its normal fresh/lazy session policy. Quit classification and timestamps
use the notification-time clock sample, bounded below by accepted activity.
Replacement initialization validates the new client before draining the old
one. Valid replacement finalization is a bounded best-effort drain before the
new client's boot reads the spool or crash sentinel. Successful `init()` does
not guarantee that the old session's terminal event was accepted or persisted;
it is lost when the queue is full and the spool is disabled or unavailable.
Failed replacement validation leaves the old client, session, pause and pending
work untouched, with no drain or persistence attempt. Only a valid replacement
can fence and abandon a worker that misses its drain bound.

A refused end retains its pending boundary and refuses dependent host events.
If the end fits but the replacement start does not, subsequent foreground or
host activity retries the owed start without duplicating the end. Denial or
revocation immediately clears the session ID, sequence, pause, timestamp
high-water and owed start, without emitting an end. After re-grant, the next
client-source foreground signal or valid host activity announces a fresh
session; the grant itself emits no analytics. No old end is reconstructed
inside the denied interval. Repeating a grant keeps the current session.
The observed background/foreground mode survives denial without retaining any
session identity or timestamps, so a fresh session accepted before resume owns
its own timeout from that fresh start. A resume marks foreground even when queue
pressure leaves a prior boundary or replacement start waiting for retry.
Application mode belongs to the autoload: pause/focus/minimization observations
before initialization or between clients carry into the next client without
retaining a previous session. Observing mode before initialization performs no
storage or network work. Successful reinitialization while backgrounded gives
the new client's first accepted session its own pause at its start.
Server/backend sources retain explicit lifecycle behavior and also discard
their session on denial. Existing pause persistence stays disk-only and bounded on the worker;
recording the notification's clock sample does not wait for that worker.

This boundary is process-local, not persisted: a process killed while paused
cannot synthesize that analytics end on the next launch. Monotonic elapsed time
prevents backward wall-clock corrections from extending a running deadline; wall elapsed time also covers
suspension when the platform's monotonic clock stops. A backward wall correction
during such suspension cannot be reconstructed. A forward wall-clock jump can
make the wall-time fallback expire early. Physical mobile/Web suspension
and desktop window-manager notification delivery require device/export evidence;
headless notification scenes establish the SDK's handling, not those signals.

## When gameplay calls go out

This is about `ShardPilot.start_tutorial()` and `ShardPilotGameplay`. Their calls
answer at once, and some of their events go out later. `ok: true` means that the
event will be sent, unless the player says no before that. A refusal changes nothing:
the object stays as it was, and the game can make the call again.

**A full queue** answers `queue_full` to `finish()`, `step()`, `complete()` and
`skip()`. A start that meets one gives an object that works. Its start goes out by
itself when there is room, once, with the properties and the time of the call. As
many starts wait as the queue holds events (1,000); one more gives an object that
refuses. What waits leaves a tenth of the queue to new calls.

**Sums.** `earn()` and `spend()` without own `props` add up. A sum goes out a minute
after its first call and carries the time of its last one. At most 64 sums wait.
While the queue is full, a call that would open one more answers `queue_full`;
while it has room, the oldest goes out early.

**Size.** Every text of these calls has at most 128 characters. An event has at most
2,048 bytes, counted in the finished UTF-8 JSON, so four texts of 128 Japanese
letters are too large together. A call whose event would not fit is refused with
`event_too_large`, also when that event would go out later.

**Player, session and time.** Each event belongs to the player and the session of its
call. Sums and waiting starts therefore enter the queue before the session ends, at a
pause, at `persist()`, at `shutdown()` and when the scene tree exits, even when the
queue is full. Sums also do so before `identify()` and `set_anonymous_id()` take
effect. A start that still waits then is dropped and counted in `dropped`, and so it
is by a new consent answer: its call was refused, so it is never sent as something
else.

**In the background** a call belongs to the session that was paused, however long the
pause lasts, so a minimised game that plays on makes no visits. Its event carries the
time of the call, at the latest the end of that session: `session_timeout_seconds`
after the pause. `track()`, `screen_view()` and `feature_used()` begin a new session
after that, as ever. From the moment the system pauses the application, the offline
spool also stores every accepted event at once, because the system may end the process
without another word.

**Consent.** A tutorial or a progression that begins before the answer works, and
nothing is sent. If it is still open when the player says yes, its start goes out
with `late: true`. That opens the session, and the `session_start()` of the game that
follows is the start of the same visit. A denial ends everything that is open for
good: such an object answers `consent_denied` also after a later yes, and so does an
`earn()`, a `spend()` or a new progression that names it.

**Shutdown** sends all that waits before the end of the session. A delivery that fails
for a passing reason is repeated until the deadline. After a batch that the server
refuses for good the rest still goes out, and the result carries that error. With the
offline spool the rest is saved instead, for the next launch.

**Without a client**, before `init()` and after `shutdown()`, these calls and
`feature_used()` answer `client_not_initialized`. An object lives as long as its
client: when that is closed, the object answers `shutdown`. The other calls of
`ShardPilot` answer `not_initialized`.

**What a progression shows.** `id`, `kind`, `name` and what its start was given:

| Member | Given as | Rule | When not given |
| --- | --- | --- | --- |
| `index` | `"index"` | a whole number from 0 to 4,294,967,295 | `null` |
| `attempt` | `"attempt"` | a whole number from 1 to 4,294,967,295 | `null` |
| `mode` | `"mode"` | at most 128 characters | `""` |
| `parent_id` | `"parent"` | another progression, or its ID | `""` |

`late` is `true` when it began before the consent answer; its start and its end then
carry `late: true`. `elapsed_ms`, `continues` and `ended` change while it runs. An
object that refuses has `refused` set and says why in `error`; it shows none of the
members above. The start and the end of a progression send the same values.

## Per-decision notice IDs

Consent provenance is a per-call argument to `set_consent(decision, notice = null)`,
not an initialization setting. Supply exactly `notice_version`, `notice_locale`
and `policy_version` as String keys/values for the text the host actually showed.
See [notice provenance](privacy.md#notice-provenance) for validation, snapshot
ownership and the denial-warning versus grant-refusal result.

## Remote-config terminal answers

Terminal `3xx`/`4xx` answers (except valid `304`, `408` and `429`) close the
request scope. All getters return their host defaults/null and subsequent
transient, malformed and cooldown outcomes cannot serve its retained cache.
A successful explicit `200` or `304` reopens it. Closure is process-local:
ordinary durable records are retained and preload in the next session.

Only the exact typed `error.code` `remote_config_not_published` on an unambiguous
`404` error envelope additionally clears the captured in-process/durable cache.
Messages, malformed/truncated bodies, different cases/statuses and duplicate
members do not authorize clearing. Newer or foreign same-app records are kept.
If storage refuses the clear, diagnostics report `cache_clear_failed` once for
that owed operation and a later fetch retries it. Valid recovery or a fresher
sibling record cancels obsolete clear work. If the process exits before storage
recovers, the next session can preload the old record until its next terminal
fetch. Cache deletion is not claimed to have landed when the store refused it.
