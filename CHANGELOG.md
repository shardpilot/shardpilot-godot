# Changelog

## v0.12.1-alpha

- Keep an open `ShardPilotPromotionShelf` on screen for up to one minute past
  the 5-minute lineup freshness window while revalidation is in flight, so a
  `304 Not Modified` renewal keeps the shelf open without counting a second
  impression. An `off`, empty, or changed lineup without the card removes the
  shelf immediately, and no answer after that extra minute dismisses it.
- On shelf cards with a playable demo, show **Play** as the first filled button
  beside **Open**, and tapping the card opens the demo while online and fresh
  (falling back to the store link when offline).

## v0.12.0-alpha

- Promotions lineups now pass over unknown JSON members at every level instead
  of rejecting the whole lineup, and validate optional entry `demo.url` links.
- Added playable demo support for Promotions: `ShardPilot.has_promotion_demo`
  and `ShardPilot.open_promotion_demo`, plus a **Play** button on
  `ShardPilotPromotionShelf` when online and within the lineup freshness
  window.
- Updated `.claude/skills/connect-a-game/SKILL.md`, clarified crash-report
  identity rules in `docs/privacy.md`, and documented headless `project.godot`
  setup in `README.md`.

## v0.11.3-alpha

- A game that runs without a window, such as a test run, is no longer taken for
  a minimized one. Its levels, matches and tutorials now have their length.
- With crash reports or Remote Config switched on, the engine no longer warns
  about leaked objects when the game ends.
- The README begins with one whole script: test keys and the keys of your
  players' builds apart, the player's answer kept, and `session_start()`, which
  the game calls itself.
- The README shows how crash reports start and how to send them only after a yes.
- The page for AI coding tools asks everything it needs in one message.

## v0.11.2-alpha

- Crash reports use the existing installation ID with analytics consent.
  Before a choice or after denial, the report explains why identity was
  omitted. A later launch cannot supply a new identity for an old report.
- Crash reports use the system version only. Session starts can include
  normalized device details when permitted.

## v0.11.1-alpha

- Session starts now include `props.crash_reporting` when the SDK knows
  whether crash reports can arrive. An asynchronous check runs separately
  from uploads and respects the existing opt-out and Web host settings.
  While a result is unknown the field is omitted. Confirmed results last
  up to seven days.

## v0.11.0-alpha

- Added core `screen_view()` (with automatic `previous_screen_name`),
  `feature_used()`, `start_tutorial()`, and the optional `ShardPilotGameplay`
  layer (`start_progression()`, `restore_progression()`, `current_progression()`,
  `finish()`, `reopen()`, `earn()`, and `spend()`).
- Fixed first-visit session splitting: `session_start()` now announces a
  session already opened by a tutorial, progression, resource call, or
  promotion instead of ending it and starting a second visit, and background
  gameplay calls stay in the paused session with their own call time.
- Fixed orphaned `progression_end` events around consent: reopening a round
  finished before consent, or restoring a progression started before consent
  after a restart, now sends a late `progression_start` before the end while
  prior-granted restores send no duplicate start.
- Fixed offline event loss on locked or nearly full disks: launch rewrites that
  add no events leave the file untouched and retry later, temporary file locks
  retry the whole record before evicting, and tight disks drop only the minimum
  number of oldest events needed to fit.
- Added diagnostic and warning log reporting when waiting starts are dropped at
  the waiting-starts capacity limit, and let `shutdown()` keep draining later
  batches after a permanent server refusal when unsent events cannot be saved.

## v0.10.2-alpha

- Saved retry waits across relaunches (analytics spool `Retry-After`, pending
  crash `Retry-After` and fatal-reserve windows, and deferred anonymous consent
  grant retries) record when they were set and finish immediately if the device
  clock moved earlier.
- Each new consent decision is dated at least one second after the previous
  decision on the device so a backward clock jump cannot make a newer answer
  look older to the service.

## v0.10.1-alpha

- Keep an analytics event deliverable for the full seven days from local intake
  even after a try without an answer, repeating it under its `event_id` so each
  event counts once instead of expiring after 15 minutes.
- Sending analytics batches no longer waits for a local disk write, so a device
  without free storage continues to deliver events.

## v0.10.0-alpha

- Raise the default `http_timeout_seconds` from `2.0` to `15.0` across all HTTP planes.
- Align Mode B token expiry, HTTP-date `Retry-After` delays, and Promotions
  holdout `resume_at` checks with the server clock learned from HTTP API `Date`
  headers; freshly minted Mode B tokens go on the wire at least once before
  local expiry checks apply.
- Run in-launch retry and backoff waits on a monotonic clock, drop persisted
  waits longer than 24 hours on relaunch, clamp Promotions `Retry-After`
  cooldowns to 24 hours, preserve saved analytics events across backward clock
  jumps, and order stored consent decisions by monotonic sequence first.

## v0.9.0-alpha

- Send the first admitted event in a client session on the next pump.
  After a pause snapshot, attempt the pending queue immediately with
  existing consent and retry rules. Record active seconds on the
  background event unless the game already reported the transition.
- Include an iOS privacy manifest contribution for export presets.
- Keep saved event values stable when callers edit nested properties.

## v0.8.0-alpha

- Native clients can request an optional purchase reference for App Store or
  Google Play checkout after the installation's analytics grant is recorded.
- A durable anonymous grant refused because a verified credential is required
  can retry on a later launch. A newer decision supersedes the pending grant.
- Promotion clicks remain retryable after a failed counter write. Interstitial
  timeouts now include time spent asleep.
- Event batches, crash reports and consent receipts retry after an HTTP 404
  or 421 without a ShardPilot error code, preserving delivery IDs and age limits.

## v0.7.0-alpha

- Added store-specific Promotions lineup revalidation and a bounded cache of
  verified local creatives.
- Added eligible card handles, More Games shelves and store listing navigation.
  The host supplies presentation permission, age and language locally.
- Added separately consented frequency counters and analytics-consented shown,
  clicked and closed events. Query `supports("promotions_shelf")` before init
  to discover the capability.

## v0.6.1-alpha

- Supports Godot 4.5 and later. Install the GDScript addon as a project
  plugin with no third-party dependencies.
- Consent-first event collection includes sessions, batch verdicts, and an
  offline spool. Authenticate with a publishable key or a supplied client token.
- Fetch remote config after initialization and read the latest cached values.
- Report handled errors and abnormal termination, with a persistent crash
  opt-out. A reserved fatal-report quota defers handled reports while fatal
  reports continue to send.
