# Privacy and durable data

For iOS, [apply the SDK declarations to your export preset](../addons/shardpilot/ios/Integration.md)
and verify the combined manifest in your archive.

The ShardPilot Godot SDK is **consent-first**: an undecided install transmits
nothing on the analytics plane, denial durably purges local analytics data,
and every durable record is small, bounded, and inventoried below.

Credentials are memory-only. The Mode A publishable key and the Mode B ingest
JWTs are never written to any durable record — not the identity record, not
the offline event spool, not the consent-receipt outbox, not the pending-crash
sidecar, not the remote-config cache.

All durable state lives under `user://shardpilot/`. The SDK uses JSON for
state records and binary files for verified Promotions media. The identity,
consent and event records are namespaced per configured app. Their names carry a sanitized
`app_key` slug plus a short hash of the raw `(workspace_key, app_key)` pair, so
two games on one device — or two raw ids that sanitize to the same slug —
never share an identity, a consent record, or a spool.

## The consent floor

`set_consent(decision, notice = null)` records an explicit decision — `true` (granted),
`false` (denied), or the string `"denied_forced_minor"` (an age-gate-forced
denial) — over the consent states {unknown, granted, denied,
denied_forced_minor}. Read the current value with `get_consent_state()`;
it returns `unknown` before initialization. Only a permitted explicit
**grant** opens the event pipeline.

The result distinguishes application from durability. `ok: false` and
`error` mean refusal without applying the requested change. An applied
decision has `ok: true`, an empty `error`, and, when needed, `warning`.
The single warning slot chooses the first applicable code in this order:
`spool_purge_failed`, `consent_persist_failed`,
`consent_outbox_persist_failed`, `consent_actor_invalid`, `consent_notice_invalid`. The normal retry
paths still owe failed storage work; success does not claim it is durable.
When a verified receipt write fails, its subject's deduplication state remains
owed until the receipt is durable. Recovery preserves that state across restart
without creating another receipt for the same decision. `persist()`,
`shutdown()` and `drain_persist()` retry the deferred identity write after
receipt recovery within the same call.

An empty or overlong current receipt actor permits local denial with
`consent_actor_invalid` as a warning and no newly created, queued or sent
receipt; a grant is refused with that error. Public identity setters already
reject invalid identifiers. Existing receipts keep their delivery lifecycle.

- **Unknown** (the initial state on a fresh install — and what an unreadable
  identity record resolves to) transmits **nothing**: `track`,
  `screen_view`, and `session_start` return
  `{ok: false, error: "consent_unknown"}` and the event is **dropped, not
  held** — nothing is queued, nothing is spooled, no batch publishes, no
  Mode B token is minted, and no consent receipt exists to send. Zero
  analytics wire traffic, no pre-consent data at rest; a storage failure
  that loses the consent record therefore **fails closed** into this state.
- **Granted** opens the pipeline for FUTURE events only — events refused
  while consent was unknown are gone by design.
- **Denied** (either flavor) refuses events with
  `{ok: false, error: "consent_denied"}`, clears the in-memory queue and the
  retained batch, purges the offline spool (the durable record too, even
  with spooling disabled), and clears any stale backpressure deferral. It also
  discards the current analytics session and its pending lifecycle state,
  without emitting an end. A later permitted re-grant cannot continue that session or
  reconstruct an end inside the denied interval. Client-source activity or
  resume after re-grant announces a fresh session; re-grant alone sends no
  analytics. Discarding the analytics session also clears its crash-correlation
  ID and resets the crash per-session cap window, while leaving the crash
  plane's independent enabled/disabled and suspended posture unchanged.
  Sentinel writes remain best effort: a failed arm can lose a crash report,
  and a failed update can leave the previous snapshot on disk. The frame pump
  does not retry those writes; durable correlation clearing needs a successful
  storage write.
- **`denied_forced_minor`** is the band-forced denial an age gate persists
  for under-threshold players. Every analytics gate treats it exactly like
  denied. An ordinary grant is refused with `consent_forced_minor`, even
  after purge recovery. Ordinary denial succeeds without replacing this
  state or producing a new receipt; the restriction and original receipt
  survive scoped storage reload. The no-op retries owed purge, receipt and
  identity writes without changing the original decision epoch. Its receipt carries
  `reason: "denied_forced_minor"` so the server-side per-actor gate can tell
  a band-forced denial from a chosen one. In a forced-minor session the
  **only** analytics-plane request that leaves the device is that receipt
  POST — a structural guarantee, tested as such. Feature-detect with
  `ShardPilot.supports("consent_state_denied_forced_minor")`.
- **Only a launch that starts with a persisted grant loads the offline
  spool.** Any other init — unknown, denied, an unreadable identity record,
  or spooling disabled — **purges** the spool record unconditionally: a
  record without an affirmative grant behind it cannot be proven to have
  been written under one. The purge runs even when the record cannot be
  read — a corrupt record is still cleared.
- **A failed purge fails closed.** If the durable purge itself fails, the
  spool goes fail-closed (nothing appended, loaded, or re-sent), the failure
  appears as warning `spool_purge_failed` after an applied denial, and the
  purge is retried at every later
  dispatch point and at the next launch. Revocation cleanup completes
  **before** a new grant takes effect: `set_consent(true)` retries an owed
  purge first and fails with error `spool_purge_failed` while it keeps failing — the persisted
  decision stays denied, so a relaunch can never replay pre-revocation
  events under a granted decision.
- **A denial whose durable write fails stays fail-closed across relaunch.**
  A denied-state identity write is marker-first: a tiny **consent denial
  marker** (content: the denial flavor) is written BEFORE the record write
  and removed only after the record durably holds the current state. If the
  record write fails, the applied call carries warning `consent_persist_failed` (the
  session itself is already denied in memory), the owed write retries at
  every dispatch point, and at the next launch a present marker **imposes
  its denial over whatever the restored record says** — a stale persisted
  grant can never resurrect past a revocation — after which the launch
  consolidates (rewrites the record, consumes the marker). The marker never
  manufactures a decision for an actor without a restorable record: a
  lost/corrupt record still degrades to `unknown` with a fresh identity
  (itself fail-closed — drop + purge). Should the marker write fail too, a
  pending **denial receipt** in the outbox newer than the record's decision
  stamp blocks the grant restore the same way (receipts are evidence only —
  their delivery is unchanged). The honest residual, stated plainly: if the
  marker, the record, AND the receipt outbox writes all fail, `shutdown()`
  tears down with `spool_persist_failed` and records the undurable loss.
  The next launch can restore the stale grant, since zero durable evidence of
  the revocation survived anywhere. A shutdown deadline cannot create durable
  evidence when every write fails.

## Notice provenance

The optional per-call `notice` Dictionary contains exactly three String keys:
`notice_version`, `notice_locale`, and `policy_version`, each with a String value.
It identifies text already presented by the host; the text itself is never
accepted or transmitted. There is no global notice configuration or notice-fetch
API. Omission and `null` preserve existing behavior; an explicit empty Dictionary,
extra key, missing field, non-String key/value or malformed ID is invalid.

Version IDs contain 1–64 ASCII bytes from `[A-Za-z0-9._+/-]`. Locale IDs contain
2–35 ASCII bytes conforming to [RFC 5646 syntax](https://www.rfc-editor.org/rfc/rfc5646.html#section-2.1),
with case-insensitive duplicate variants and extension singletons rejected.
Registry membership and other semantic validity remain server concerns. Original
case and spelling are preserved; no notice value is inferred or substituted.

A permitted decision snapshots all three values synchronously. Its receipt,
durable outbox, retries, restart reload and later verified-identity re-key retain
that decision's tuple. Host mutation and subsequent decisions cannot replace an
older receipt's values. A later omitted notice does not inherit the prior tuple.

A malformed notice refuses a grant with `error: "consent_notice_invalid"` and
leaves state and receipts unchanged. A denial still applies and sends none of the
three fields; `warning: "consent_notice_invalid"` appears unless a higher-priority
warning above applies. Recovery of that failure exposes the notice warning on a
new malformed-notice denial. Existing shutdown/actor/durability refusals retain
their precedence. Ordinary denial under forced-minor remains a no-op, preserving
its original state, receipt and tuple even when another notice is supplied.

## Consent receipts

Explicit decisions are reported to `POST {ingest_url}/v1/consent` and never
ride the event envelope. Apart from the forced-minor ordinary-denial no-op
and invalid-actor denial described above, each applied decision creates one receipt —
workspace/app/environment scope, the actor identifier and its kind, the
category map, a client-stamped `decided_at` (dated strictly after any previous
decision on the device, `max(now, previous + 1 s)`), a UUIDv7 `idempotency_key`, and
(forced-minor only) the `reason` — retained in the durable consent-receipt
outbox until the server acknowledges it.

**Receipt delivery is consent-plane traffic, not analytics.** A receipt is
sent — and a retained receipt keeps retrying — even while analytics consent
is denied (either flavor) or unknown: the receipt documents the decision
itself, which is its legal purpose — it is what drives server-side per-actor
suppression and erasure consent rows, so a denial that never reached the
server would be a denial the backend could not honor. This is the one
deliberate exception to "a non-granted state produces zero wire traffic", it
carries no event payload, and an install with no explicit decision (an empty
outbox) still transmits nothing.

The outbox:

- is **bounded** (32 receipts, no TTL) with **denial-preferring eviction**:
  over the cap, grants are evicted oldest-first before any denial; a denial
  is evicted (oldest first) only when the outbox holds nothing but denials.
  A withdrawal is the record the trail can least afford to lose.
- delivers **serially, in decision order per actor**, one receipt in flight;
  transient failures keep the head and retry with `Retry-After`/backoff on
  the consent plane's own deferral; permanent rejections are dropped and
  surfaced through the `diagnostics` hook so they cannot wedge the trail.
- is **keyed to the canonical actor** (kind-carrying): with no verified
  session the actor is the SDK-managed `anonymous_id` (`kind: "anon"`);
  under a verified Mode B session (token provider + `identify()` with the
  token's subject) the actor is the verified `user_id`
  (`kind: "user_verified"`), and such receipts dispatch only under the
  Mode B JWT. A Mode A self-asserted `user_id` is never the receipt actor,
  and no unverified user kind is ever sent.
- **re-keys on identity attach**: when a verified identity becomes available
  and a persisted explicit decision exists, the SDK enqueues one re-keyed
  receipt of the CURRENT decision under the verified subject (fresh
  idempotency key, re-key-time `decided_at`; denials re-key too; `unknown`
  re-keys nothing). A persisted ledger keeps re-keying to one receipt per
  (subject, decision instance), so relaunches never duplicate the trail.
- **parks verified receipts across logged-out launches**: a
  `user_verified`-keyed receipt pending at a launch that cannot present that
  identity is retained (it may be the only record of a withdrawal) and
  parked — dispatch skips it while deliverable receipts behind it deliver.
  It unparks when a matching Mode B session authenticates, or when the host
  explicitly calls
  `ShardPilot.discard_parked_consent_receipts(actor_identifier)` (an
  explicit, diagnosed decision — never automatic).
- carries **retention-only metadata that never reaches the wire** (the
  decision-time anonymous-id snapshot, the actor kind at decision, the park
  state) — the wire payload is the contract fields only.
  Its scope members are `workspace_key`, `app_key` and `environment_key`,
  copied literally from the configured public keys, even when a value looks
  like an ID. The retired `workspace_id`, `app_id` and `environment_id`
  members are absent from the JSON body. Stored receipts keep their private
  scope fields; a fresh launch serializes a retained receipt with the same
  key-named wire members, actor, decision stamp and idempotency key.
- **surfaces a failed durable append** as `consent_outbox_persist_failed`
  (the decision itself applies and delivery still proceeds); the write is
  retried at every consent dispatch point, and — unlike the spool — a
  failed outbox write never evicts anything. Awaited `shutdown()` still tears
  down at its deadline and returns `spool_persist_failed` when an owed receipt
  write cannot land; the diagnostic retains `consent_outbox_persist_failed`.
  Repeats return that first result.
- orders **receipts before events**: within a dispatch cycle, receipts hand
  to the transport before the event batch, and while a grant receipt is
  retained but not yet dispatched the event-batch leg of `flush()` is gated
  (`grant_receipt_pending_dispatch`) — released on dispatch, never on
  acknowledgment.

**Publishable-key receipts.** Denials apply within the key's scope. The service
can also accept anonymous grants when enabled. If it requires verification,
an HTTP 403 with `error.code` equal to `forbidden` and the single detail
`categories` / `consent_grant_requires_verified_credential` can defer the
current installation's durable analytics grant. The SDK preserves the original
receipt for a later launch with bounded backoff and respects `Retry-After`
up to 24 hours. A newer decision supersedes it. A local grant alone cannot
establish server consent or authorize a purchase reference.

**Category snapshots.** Under the default legitimate-interest posture a
receipt's category map is exactly `{analytics: <bool>}`. When the host
declares `crash_consent_posture: "diagnostics_category"`, receipts carry the
actor's complete known state — `analytics` plus `diagnostics` (the crash
plane's persisted opt-out state at receipt build). On a publishable-key
dispatch of such a receipt the wire map is bounded to the known-false
categories so the denial can be recorded even when grants require verification.
The stored entry keeps the full snapshot. A pure all-true grant is sent
complete. A crash-plane opt-out flip does **not** itself enqueue
a receipt.

## Crash reporting

Crash reporting is **separate from analytics consent**, under a
legitimate-interest posture: ON by default on desktop and mobile with no
first-run decision, with a persisted per-app opt-out
(`ShardPilot.crash.set_enabled(false)`) that stops **collection**, not just
sending. Reads fail closed: an unreadable or malformed settings record
disables the plane; the opt-out uses a marker-first tombstone so a failed
settings write still lands fail-closed across relaunch. On **Web** exports,
`user://` is evictable browser storage, so absence never means ON: the plane
starts disabled every Web launch unless the host asserts
`web_crash_host_assert_enabled: true` for that launch, and a readable persisted
opt-out always wins over the assertion. A disabled client still prunes
expired pending reports so an opted-out install keeps no crash bodies past
the ~7-day window. Full posture and boundaries: [crash.md](crash.md).

Crash reports captured with a granted analytics consent carry the SDK
`anonymous_id` as the crash actor, and an abnormal termination also the
session id of the affected session — both hashed at ingest server-side,
never stored raw by the service; they key diagnostics-consent suppression
and erasure. Without a grant a report carries neither. Report content is bounded at capture (capped key counts,
truncated text); the host controls what its own error strings contain.

## Remote config

Remote config remains available in every consent state. All requests use
`GET {app_url}/config/v1/{workspace_key}/{environment_key}`. Only Granted sends
`X-ShardPilot-Anonymous-Id` with the SDK-managed anonymous ID; Unknown, denied
and forced-minor requests omit that header. Configure the two keys through
`workspace_key` and `environment_key`. No host user identifier, targeting
attribute or analytics payload is attached. Authentication remains the
publishable-key Bearer.
Anonymous-ID configuration and replacement refuse ASCII control bytes and
leading/trailing SP or HTAB. Header construction also drops unsafe values
defensively; no trimming creates a different identity. Interior spaces remain.

Queued requests recheck consent and denial history immediately before transport
dispatch. A denial retires a queued identity even after regrant, and a later grant
cannot add identity to a request queued without it. The selected identity header, ETag and
response-cache scope stay together through completion.

The durable cache separates identified and identifier-free scopes. Startup loads
only the scope matching current consent, and identifier-free fetches cannot send
an identified ETag or serve that record. Denial does not erase the file or clear
the getters' last-served snapshot. Configuration is client-public; do not place
secrets in it. A `401`/`403` fails closed for that fetch without serving a cache;
the file and getter snapshot remain untouched.

## Promotions

Promotions starts disabled. When enabled, the lineup request supplies the app
scope, store, app version, optional placement filter, publishable key and SDK
name. Creative downloads use verified HTTPS delivery bases and carry no
credentials. Age, child status, language, orientation and the host's
presentation decision are evaluated on the device.

Showing, clicking or closing a card produces an analytics event only when
analytics consent allows it. Durable frequency counters require separate
consent through `set_promotions_counters_consent(granted, child)`. A withdrawal
or child decision clears the counter record and failed cleanup is retried.
The withdrawal call is available even when Promotions is disabled. Without
counter consent the SDK applies an in-memory limit of one interstitial per
session. See the [integration guide](configuration.md#promotions).

## Durable record inventory

Analytics, consent, remote config and crash reporting use eight bounded
records and three internal markers under `user://shardpilot/`.

1. **Identity/state record** — the generated UUIDv7 `anonymous_id`, the
   persisted consent decision and its `decided_at` stamp, its optional three
   notice IDs, and the receipt re-key ledger. Host-supplied identifiers are clamped to 512 bytes at
   acceptance (rejected, never truncated), keeping the record small.
2. **Offline event spool** — only event envelopes that were already bound
   for the wire (never tokens), plus at most one server-requested
   backpressure deadline. Bounded by `spool_max_events` (default 500) and
   `spool_max_bytes` (default 256 KiB, file budget capped at 384 KiB),
   oldest-first eviction; grant-gated as described above; disabling the
   spool also deletes the record at the next init.
3. **Consent-receipt outbox** — consent receipts only, as described above;
   32-entry cap; malformed or oversized entries are dropped by the load-time
   sanitizer.
4. **Crash settings record** — the boolean `crash_enabled` opt-out decision,
   nothing else.
5. **Pending-crash sidecar** — already-encoded crash report bodies awaiting
   delivery (the exact wire bytes, no credentials), at most 8 entries /
   64 KiB each / 384 KiB total, discarded after ~7 days, removed on
   acceptance or terminal rejection.
6. **Remote-config cache** — the last served configuration body, its ETag,
   the scope it was fetched for, and a fetched-at stamp; one record,
   overwritten in place, size-capped. Its client component is empty for an
   identifier-free request. Denial retains this file; startup and fetches
   require a matching scope before using it.
7. **Session sentinel** — crash-plane abnormal-termination detection: the
   session id and the crash-time actor snapshot, written while a session
   is live and cleared on clean exit.
8. **Sentinel-carry record** — abnormal-termination evidence awaiting a
   durable next-launch report — at most 8 tiny entries, discarded after
   ~7 days, cleared by a crash opt-out or a disabled launch.

SDK-internal marker files alongside: the **crash opt-out tombstone marker**
(fixed content, exists only around an explicit opt-out), the **consent
denial marker** (the denial flavor, exists only while a denial's identity
write is owed — see the consent floor above), and the **crash stamp** (the
opportunistic `NOTIFICATION_CRASH` marker, desktop editor/debug only).

Promotions can also write a verified lineup (up to 64 KiB of wire content),
its strong ETag, a scope fingerprint and a validation timestamp. The shared
creative cache stores files by SHA-256 and keeps a bounded access-order index.
It holds up to 256 files, at most 2 MiB each and 29,868,500 bytes of media in
total. Consented frequency counters keep up to 1,024 hashed placement or
promotion entries scoped to the configured host and app.

Record writes use unique temporary files followed by atomic rename. Startup
sweeps orphaned temporary files. The SDK uses no cookies or separate browser
tracking storage.

## Web durability caveat

On Web exports `user://` is backed by IndexedDB, which the browser may evict:
every durable record above is **best-effort** there. The floor degrades SAFE
by construction — a lost identity record resolves to `unknown`, which drops
events and purges the spool at the next init; a lost crash-settings record
never re-enables the crash plane (see the Web rule above). Web transport as
a whole is additionally conditional on the platform edge's CORS gate — an
external dependency. See [Web exports](../README.md#web-exports).
