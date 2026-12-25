extends RefCounted
## INTERNAL — not public API (SemVer excluded).
##
## Durable-record IO under user://shardpilot/: JSON records via FileAccess.
##
## Write discipline: critical writes use the temp-file-then-rename pattern
## (open tmp, store_string, flush, close, DirAccess.rename_absolute) so a
## torn write degrades to "record unreadable" — and EVERY reader treats an
## unreadable record fail-closed (identity -> consent unknown; spool ->
## salvageable subset or empty). The CONSENT OUTBOX is the exception this
## sentence used to get wrong: degrading it to "empty" is not fail-closed at
## all. That outbox is an accepted DENIAL WITNESS, so an empty list is not a
## missing answer but the CLAIM that nothing was ever refused — a claim an
## unreadable read cannot support. It therefore reports its own
## unreadability (load_consent_outbox returns `unreadable`) and the client
## withholds a granted restore for the session. The spool keeps degrading to
## empty deliberately: losing a cached event costs an event, losing a denial
## costs a refusal the user made. Single-owner IO discipline: exactly one
## owner holds the durable-record handles (the worker thread where Thread
## exists, the main thread on single-threaded Web); once an owner claims this
## instance, every IO call asserts the caller in debug builds.
##
## In-process shadows: each record keeps an in-memory copy that is updated
## ONLY after a successful durable write, and answers a load ONLY when the
## durable read fails. A record whose write failed therefore never
## masquerades as persisted — a same-process re-read degrades to
## stale-or-absent, which every reader treats fail-closed (stricter than the
## defold reference's identity shadow; uniform with its crash-settings rule).
##
## Records are namespaced per configured scope: sanitized app_id slug plus a
## short hash of the raw "(workspace_id NUL app_id)" pair, so two raw ids
## that sanitize to one slug still get distinct files.

const ConsentNotice := preload("res://addons/shardpilot/internal/consent_notice.gd")
const BASE_DIR := "user://shardpilot"

const RECORD_IDENTITY := "identity"
const RECORD_SPOOL := "spool"
const RECORD_CONSENT_OUTBOX := "consent-outbox"
const RECORD_REMOTE_CONFIG := "remote-config"

## Consent denial fail-closed marker (the analytics twin
## of the crash plane's tombstone): written marker-FIRST by every
## denied-state identity persist, removed only after the identity record
## durably holds the current state. While present, a restored record's
## consent decision reads as the marker's denial — a stale persisted GRANT
## can never resurrect past a denial whose record write failed. Content is
## the denial flavor ("denied" / "denied_forced_minor"); an unreadable or
## foreign content fails closed to the generic "denied".
const CONSENT_DENIAL_MARKER_SUFFIX := "consent-denial.marker"

## Crash-plane records. The crash client owns their write lifecycles
## (settings persist, marker-first tombstone ordering, consolidation); the
## consent plane reads them for the diagnostics-posture category snapshot.
const RECORD_CRASH_SETTINGS := "crash-settings"
const CRASH_OPTOUT_MARKER_SUFFIX := "crash-optout.marker"

## Session sentinel record: written by the crash client at init
## while the plane is enabled for the launch; cleared on clean exit; a
## surviving record is next launch's abnormal-termination signal. Stored via
## the generic record helpers. The crash stamp is a sibling raw file the
## opportunistic NOTIFICATION_CRASH handler touches (pre-arranged path,
## minimal write, outside the owner-thread discipline by necessity).
const RECORD_SENTINEL := "session-sentinel"
const CRASH_STAMP_SUFFIX := "crash-stamp"
const RECORD_PENDING_CRASHES := "pending-crashes"

## Sentinel-carry record: abnormal-termination evidence
## consumed from the session sentinel but not yet DISCHARGED — the report
## built from it has neither reached the durable pending sidecar nor
## settled on the wire. Owned by the crash client; a small bounded Array of
## evidence dictionaries stored via the generic record helpers.
const RECORD_SENTINEL_CARRY := "sentinel-carry"

## Pending crash-report sidecar bounds (defold budgets, deliberate fleet
## parity — NOT engine constraints): entry count, per-record encoded-body
## bytes, and the total-bytes budget across all pending bodies.
const MAX_PENDING_CRASH_RECORDS := 8
const MAX_PENDING_CRASH_BODY_BYTES := 65536
const MAX_PENDING_CRASH_TOTAL_BYTES := 393216

## Retention TTL for pending crash reports: a report that has failed to send
## for a week is a stale retry, discarded on read — this bounds how long a
## crash body lingers on the device (a local retention limit that runs even
## while the plane is disabled). Clamp for the stored resend-backpressure
## deadline: one day, matching the analytics publish deferral.
const PENDING_CRASH_TTL_MS := 604800000
const PENDING_CRASH_RETRY_AFTER_CLAMP_MS := 86400000
const GRANT_RETRY_MAX_WAIT_MS := 86400000

## Consent-receipt outbox cap (FIFO, deliberately NO TTL: an undelivered
## receipt is retried until acknowledged; retention is storage-bounded, never
## time-bounded). Over-cap eviction prefers evicting grants oldest-first
## before any denial-carrying receipt — see save_consent_outbox.
const MAX_CONSENT_OUTBOX_ENTRIES := 32

## Shared byte budget for host-supplied identifiers (user_id / anonymous_id
## and therefore every receipt's actor_identifier and anonymous_id snapshot).
## Oversized identifiers are rejected at acceptance (client.gd) and dropped
## by the outbox-load sanitizer here, never truncated — truncation could
## collide distinct identities. Defined once, next to the other persistence
## budgets.
const MAX_IDENTIFIER_BYTES := 512

## Hard spool file budget the configured byte bound is clamped to. This is a
## deliberate fleet-parity bound shared with the other ShardPilot SDKs
## (defold derives it from a Defold 512 KB save cap) — NOT a Godot engine
## constraint; FileAccess has no such cap.
const MAX_SPOOL_FILE_BYTES := 393216

## Spool bound defaults applied when the caller passes no explicit bounds.
const SPOOL_DEFAULT_MAX_EVENTS := 500
const SPOOL_DEFAULT_MAX_BYTES := 262144

## Line-oriented spool format. A header line, then one record per line:
## an ENTRY ({"raw": <envelope>}) or a recorded eviction ({"drop": "<id>"}).
##
## ⚠ THE EVICTION IS RECORDED, NOT RE-DERIVED. The obvious reading of logical
## eviction is that the reader re-trims to the caps and dead records are "by
## construction the oldest", so a reload reproduces the writing run's cut.
## That is false: it makes the loader a SECOND IMPLEMENTATION of eviction,
## obliged to reach the writer's decisions from strictly less information than
## the writer had. Such a loader gets the byte cap wrong by de-duplicating
## first, mis-positions a re-appended id, cannot see batch members evicted on
## arrival, and costs O(n^2) to run. Each fix teaches the copy one more thing
## the original already knew, and none makes the next disagreement less
## likely.
##
## So the writer writes the decision down and the reader applies it. This
## file's reader consults no caps and decides nothing.
const SPOOL_FORMAT_VERSION_LINES := 2

## The wire-name epoch a record was WRITTEN under, stamped into the header.
## A document whose epoch differs from this writer's is never extended in
## place: the load marks it unappendable, so it is rewritten under this epoch
## first, or held whole when it comes from a NEWER writer. A header with no
## stamp reads as epoch 0.
const SPOOL_WIRE_NAME_EPOCH := 1

## The file budget includes live-record framing plus this multiple of the
## envelope byte budget (expressed halved, so 3 == 1.5x). The
## loader's own limit is derived from the SAME slack — deriving them
## independently is what let a self-written file exceed the bound its own
## loader enforced.
const SPOOL_COMPACTION_SLACK := 3

## Fixed allowance for the header line and the terminators.
const SPOOL_HEADER_ALLOWANCE := 1024

## Conservative floor for one entry record on the wire — an envelope that
## carries a usable event_id cannot be smaller than this. Used only to bound
## the read limit's per-entry term by what the byte cap can actually hold.
const MIN_SPOOL_RECORD_BYTES := 48

## Remote-config cache body clamp — equal to the remote-config classifier's
## Acceptance cap (1 MiB), so every body the fetch classifier
## accepts can persist as the durable last-known-good (a smaller durable
## bound would leave accepted bodies unpersistable and tombstone the
## previous cache on install). defold's tighter 384 KiB bound derives from
## the Defold engine's sys.save file cap — an engine constraint that does
## not transfer to Godot's FileAccess. The value is pinned equal to
## RemoteConfig.BODY_CAP_BYTES by the constants test (no preload here:
## remote_config.gd already preloads this script).
const MAX_REMOTE_CONFIG_BODY_BYTES := 1048576

## Filesystem file-name bound for the sanitized app slug; the raw-scope hash
## keeps two truncated slugs distinct.
const _SLUG_MAX_CHARS := 64

var _identity_shadow: Dictionary = {}
var _spool_shadow: Dictionary = {}

## What THIS instance believes it wrote, per namespace: a size that disagrees
## with the file on disk is somebody else's write and sends the next append
## back to the rewrite (where the cross-process merge lives).
var _spool_file_bytes: Dictionary = {}
var _spool_appendable: Dictionary = {}
## Whether the document accepts TOMBSTONE-only appends: well-formed, at any
## epoch. See the assignment for why the epoch gate does not apply to drops.
var _spool_drop_appendable: Dictionary = {}
var _outbox_shadow: Dictionary = {}
var _remote_config_shadow: Dictionary = {}
var _pending_crash_shadow: Dictionary = {}

## Per-instance temp-file counter (unique per-write temp names — see
## _temp_path_for).
var _tmp_seq := 0

## Pending-crash token minting state: a per-process counter plus a random
## suffix (the counter and launch second repeat across a same-second
## relaunch; the suffix keeps a fresh token from colliding with an entry a
## previous launch persisted — a collision would let remove delete the
## wrong, still-pending report).
var _pending_token_seq := 0
var _pending_token_rng: RandomNumberGenerator = null

## Single-owner discipline: -1 = unclaimed (no assertion). The runtime phase
## claims ownership for the worker thread (or the main thread on
## single-threaded Web) so every durable-record access is owner-checked in
## debug builds.
var _owner_thread_id := -1

## One-way write-revocation latch (drain handoff x re-init):
## when a re-init supersedes a client whose drain missed its deadline, the
## client's supersession latch extends down to THIS instance — the storage
## choke point — so a worker that was blocked INSIDE one job when the fence
## dropped cannot land further same-scope writes after the replacement
## boots (drain_persist and pump honor the latch at their boundaries, but a
## wedged non-drain job resumes MID-slice past those checks). Every
## mutating entry point refuses once revoked; reads keep serving (they
## cannot corrupt, and the abandoned client's failure handling is the
## ordinary IO-failure handling). Per-client instances make the instance
## revoke equivalent to a scope-generation bump: the replacement owns a
## FRESH instance over the same files. One write already inside the OS call
## when the latch drops completes and stands (the documented mid-slice
## tolerance); a write that reaches its entry check after the drop refuses
## — strictly fewer stale bytes. The teardown-backstop abandonment (no
## successor) never revokes: with no concurrent writer, late writes
## standing IS the design ("whatever it still persists stands"). The raw
## NOTIFICATION_CRASH stamp file stays outside this latch like it stays
## outside the owner discipline; the abandoned worker cannot reach its
## writer, and its sibling raw remove sits behind the latch-gated sentinel
## step or a revoke-short-circuited chain.
var _revoked := false
var _revoke_mutex := Mutex.new()


## Claim this storage instance for the calling thread; later IO from any
## other thread trips the debug assert.
func claim_owner_thread() -> void:
	_owner_thread_id = OS.get_thread_caller_id()


func release_owner_thread() -> void:
	_owner_thread_id = -1


## Drop the write fence. Called from the FACADE's main thread while the
## owning worker may be blocked inside a write — the one sanctioned
## cross-thread touch on this instance (mutex-guarded, no IO, no owner
## assert), mirroring the client's supersession latch it extends.
func revoke_writes() -> void:
	_revoke_mutex.lock()
	_revoked = true
	_revoke_mutex.unlock()


func _writes_revoked() -> bool:
	_revoke_mutex.lock()
	var revoked := _revoked
	_revoke_mutex.unlock()
	return revoked


# ── namespacing ─────────────────────────────────────────────────────────────


## Stable per-scope file-name prefix: sanitized app_id slug + 8-hex-char
## polynomial hash of the raw "(workspace_id NUL app_id)" byte pair (the NUL
## separator joins at the byte level — GDScript Strings cannot carry NUL).
static func scope_namespace(scope: Dictionary) -> String:
	var app := str(scope.get("app_id", ""))
	var workspace := str(scope.get("workspace_id", ""))
	var slug := _sanitize_segment(app)
	var fingerprint := app.to_utf8_buffer()
	if workspace != "":
		fingerprint = workspace.to_utf8_buffer()
		fingerprint.append(0)
		fingerprint.append_array(app.to_utf8_buffer())
	return slug + "." + _short_hash(fingerprint)


static func _sanitize_segment(value: String) -> String:
	if value == "":
		return "default"
	var sanitizer := RegEx.create_from_string("[^A-Za-z0-9_-]")
	var slug := sanitizer.sub(value, "_", true)
	return slug.substr(0, _SLUG_MAX_CHARS)


## 32-bit polynomial rolling hash as lowercase hex (defold storage.lua
## short_hash parity: hash = hash * 131 + byte, folded modulo 2^32).
static func _short_hash(value: PackedByteArray) -> String:
	var hash := 2166136261
	for byte in value:
		hash = (hash * 131 + byte) % 4294967296
	return "%08x" % hash


func record_path(scope: Dictionary, record_name: String) -> String:
	return "%s/%s.%s.json" % [BASE_DIR, scope_namespace(scope), record_name]


# ── generic JSON record IO ──────────────────────────────────────────────────


## Parse a durable JSON record; null when missing, unreadable, or malformed
## (fail-closed: a torn write lands here). No shadow — the record-specific
## loaders below layer their shadows on top.
func read_record(scope: Dictionary, record_name: String, max_bytes := 0) -> Variant:
	_assert_owner()
	var path := record_path(scope, record_name)
	if max_bytes <= 0:
		return _parse_json(_read_text(path))
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return null
	var data := (
		file.get_buffer(file.get_length()) if file.get_length() <= max_bytes else PackedByteArray()
	)
	file.close()
	return _parse_json(data.get_string_from_utf8())


## Durably write a JSON record via temp-file-then-rename. `critical` forces
## FileAccess.flush() before the rename (consent decision, outbox, sentinel
## class of writes). Returns false when any step fails; the previous record
## file is left in place on failure.
func write_record(
	scope: Dictionary, record_name: String, data: Variant, critical: bool = true
) -> bool:
	_assert_owner()
	return _write_text(record_path(scope, record_name), JSON.stringify(data), critical)


func remove_record(scope: Dictionary, record_name: String) -> bool:
	_assert_owner()
	if _writes_revoked():
		return false
	var path := record_path(scope, record_name)
	if not FileAccess.file_exists(path):
		return true
	return DirAccess.remove_absolute(path) == OK


## Whether the record FILE exists — distinguishes a cleanly-absent record
## from an unreadable/malformed one (both read as null): absent means
## fresh-install semantics where a record has them, unreadable fails closed.
func record_file_exists(scope: Dictionary, record_name: String) -> bool:
	_assert_owner()
	return FileAccess.file_exists(record_path(scope, record_name))


## Binary cache entries use the same supersession fence and atomic publication as JSON records.
func store_cache_bytes(path: String, data: PackedByteArray) -> bool:
	_assert_owner()
	if _writes_revoked() or DirAccess.make_dir_recursive_absolute(BASE_DIR) != OK:
		return false
	var tmp := _temp_path_for(path)
	var file := FileAccess.open(tmp, FileAccess.WRITE)
	if file == null:
		return false
	file.store_buffer(data)
	var error := file.get_error()
	file.close()
	if error != OK:
		DirAccess.remove_absolute(tmp)
		return false
	return _publish_temp(tmp, path)


func remove_cache_file(path: String) -> bool:
	_assert_owner()
	return not _writes_revoked() and DirAccess.remove_absolute(path) == OK


## Crash opt-out tombstone marker (fixed content "optout"; written
## marker-first by the crash phase's opt-out path). Presence alone is the
## launch-rule signal, so the read side is a bare existence check.
func crash_optout_marker_path(scope: Dictionary) -> String:
	return "%s/%s.%s" % [BASE_DIR, scope_namespace(scope), CRASH_OPTOUT_MARKER_SUFFIX]


func crash_optout_marker_present(scope: Dictionary) -> bool:
	_assert_owner()
	return FileAccess.file_exists(crash_optout_marker_path(scope))


## Write the opt-out tombstone marker (step 1 — BEFORE the settings
## update). Tiny fixed content, flushed: the marker is the fail-closed
## cross-launch guard while the settings write is still owed.
func write_crash_optout_marker(scope: Dictionary, content: String) -> bool:
	_assert_owner()
	return _write_text(crash_optout_marker_path(scope), content, true)


## Remove the tombstone marker — only called AFTER the settings record
## durably holds the opt-out (consolidation). Missing marker reads as done.
func remove_crash_optout_marker(scope: Dictionary) -> bool:
	_assert_owner()
	if _writes_revoked():
		return false
	var path := crash_optout_marker_path(scope)
	if not FileAccess.file_exists(path):
		return true
	return DirAccess.remove_absolute(path) == OK


## Pre-arranged crash-stamp path for the opportunistic NOTIFICATION_CRASH
## write (static: computed once at init, then written raw from the dying
## main thread without touching this instance).
static func crash_stamp_path(scope: Dictionary) -> String:
	return "%s/%s.%s" % [BASE_DIR, scope_namespace(scope), CRASH_STAMP_SUFFIX]


## Consent denial fail-closed marker — the analytics
## plane's marker-first tombstone. Same discipline as the crash marker:
## written FIRST (before the identity-record write of a denied state),
## removed only after the record durably holds the current state, presence
## at boot imposes the denial over a restored record.
func consent_denial_marker_path(scope: Dictionary) -> String:
	return "%s/%s.%s" % [BASE_DIR, scope_namespace(scope), CONSENT_DENIAL_MARKER_SUFFIX]


func consent_denial_marker_present(scope: Dictionary) -> bool:
	_assert_owner()
	return FileAccess.file_exists(consent_denial_marker_path(scope))


## Write the denial marker (flavor as content), flushed: it is the
## fail-closed cross-launch guard while the identity write is owed.
func write_consent_denial_marker(scope: Dictionary, flavor: String) -> bool:
	_assert_owner()
	return _write_text(consent_denial_marker_path(scope), flavor, true)


## The marker's denial flavor: "" when the marker is ABSENT; the stored
## flavor when it parses; the generic "denied" when the marker exists but
## its content is unreadable or foreign (torn-write pin: unreadable fails
## closed, and for a denial marker fail-closed IS the denial).
func load_consent_denial_marker(scope: Dictionary) -> String:
	_assert_owner()
	var path := consent_denial_marker_path(scope)
	if not FileAccess.file_exists(path):
		return ""
	var content: Variant = _read_text(path)
	if content == "denied" or content == "denied_forced_minor":
		return content
	return "denied"


## Remove the denial marker — only called AFTER the identity record durably
## holds the current state (consolidation). Missing marker reads as done.
func remove_consent_denial_marker(scope: Dictionary) -> bool:
	_assert_owner()
	if _writes_revoked():
		return false
	var path := consent_denial_marker_path(scope)
	if not FileAccess.file_exists(path):
		return true
	return DirAccess.remove_absolute(path) == OK


## Remove every durable file of this scope (tests / explicit cleanup).
func remove_scope_records(scope: Dictionary) -> void:
	_assert_owner()
	if _writes_revoked():
		return
	var prefix := scope_namespace(scope) + "."
	var dir := DirAccess.open(BASE_DIR)
	if dir == null:
		return
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if not dir.current_is_dir() and entry.begins_with(prefix):
			dir.remove(entry)
		entry = dir.get_next()
	dir.list_dir_end()


## True when durable persistence works on this runtime right now (probe
## write + read + remove). Callers that promise durability (shutdown's
## consent-outbox contract) check this rather than trusting shadow state.
func durable_backend_available() -> bool:
	_assert_owner()
	var path := BASE_DIR + "/backend.probe"
	if not _write_text(path, "probe", false):
		return false
	var read_back: Variant = _read_text(path)
	DirAccess.remove_absolute(path)
	return read_back == "probe"


# ── identity/state record ───────────────────────────────────────────────────


## Load the identity/state record (anonymous_id, persisted consent decision,
## re-key ledger), or null when absent/unreadable. An unreadable identity
## resolves to consent "unknown" in the client — which transmits nothing and
## purges the offline spool — so a swallowed read failure fails closed end
## to end.
func load_identity(scope: Dictionary) -> Variant:
	_assert_owner()
	var ns := scope_namespace(scope)
	var record: Variant = read_record(scope, RECORD_IDENTITY)
	if record is Dictionary:
		return record
	if _identity_shadow.has(ns):
		return (_identity_shadow[ns] as Dictionary).duplicate(true)
	return null


func save_identity(scope: Dictionary, record: Dictionary) -> bool:
	_assert_owner()
	if not write_record(scope, RECORD_IDENTITY, record, true):
		return false
	_identity_shadow[scope_namespace(scope)] = record.duplicate(true)
	return true


# ── offline event spool ─────────────────────────────────────────────────────
#
# Durable storage for analytics event envelopes the client could not deliver.
# The record is a flat FIFO list of envelopes (oldest first) plus an optional
# server-requested backpressure deadline (`retry_after_until_ms`, epoch ms)
# so a relaunch inside the window keeps waiting it out. Envelopes are re-sent
# verbatim on a later launch; the stable event_id de-duplicates a re-send
# that raced an original delivery.


## Load the spooled envelopes plus the stored deadline. A failed or garbled
## read degrades to the salvageable subset — or a clean empty spool — and
## never errors into game code. Returns {events: Array,
## retry_after_until_ms: int} with -1 for "no deadline".
func load_spool(scope: Dictionary) -> Dictionary:
	_assert_owner()
	var ns := scope_namespace(scope)
	var doc := _parse_spool_document(_read_text(record_path(scope, RECORD_SPOOL)))
	if not doc["ok"]:
		# ⚠ A FAILED PARSE INVALIDATES WHAT WE BELIEVED ABOUT THE FILE. Leaving
		# the previous appendable flag and byte count in place lets a malformed
		# replacement of the SAME LENGTH pass the size check, after which the
		# client extends a document the loader cannot read — and the appended
		# events vanish with it at the next launch.
		_spool_appendable[ns] = false
		_spool_drop_appendable[ns] = false
		_spool_file_bytes.erase(ns)
		if _spool_shadow.has(ns):
			var shadow := (_spool_shadow[ns] as Dictionary).duplicate(true)
			return {
				# Metadata-only writes can preserve a newer document's epoch.
				"events": _sanitize_spool_events(shadow.get("events")),
				"delivery": shadow.get("delivery", {}),
				"epoch": int(shadow.get("epoch", SPOOL_WIRE_NAME_EPOCH)),
				"retry_after_until_ms": _sanitize_deadline(shadow.get("retry_after_until_ms")),
				"retry_after_set_at_ms": _sanitize_deadline(shadow.get("retry_after_set_at_ms")),
			}
		return {
			"events": [],
			"retry_after_until_ms": -1,
			"retry_after_set_at_ms": -1,
			"epoch": SPOOL_WIRE_NAME_EPOCH,
		}
	# A torn tail owes a rewrite before anything extends it: appending onto
	# torn bytes would fuse the new record to a half-written one and the NEXT
	# launch would read the pair as damage, discarding the whole backlog for
	# one torn record.
	# EQUALITY, not ">=". A document written by a NEWER SDK carries a higher
	# epoch; appending to it under this writer's obsolete names would hide those
	# events behind a header the newer loader trusts, so it skips exactly the
	# migrations they need. A rollback must rewrite the header under its own
	# epoch first.
	var well_formed: bool = not doc["torn_tail"]
	_spool_appendable[ns] = (well_formed and int(doc["wire_names"]) == SPOOL_WIRE_NAME_EPOCH)
	# ⚠ TOMBSTONES ARE ALLOWED WHERE FRESH EVENTS ARE NOT. The reason the epoch
	# blocks an append is that it would file THIS writer's obsolete names behind
	# a header the newer loader trusts. A `drop` record carries no event and no
	# name -- only an id already in the document -- and it does not touch the
	# header, so neither half of that argument reaches it. Without this, a
	# future-epoch spool spanning several batches cannot persist the ids of a
	# batch that settled while another is still in flight: the settlement lives
	# in memory, and an exit before the rest settle re-sends an acknowledged
	# batch and re-fails a terminally rejected one on the next launch.
	_spool_drop_appendable[ns] = well_formed
	_spool_file_bytes[ns] = _spool_file_size(scope)
	var delivery := {}
	var events := _sanitize_spool_events(_spool_live(doc["records"], delivery))
	return {
		"events": events,
		"delivery": _spool_delivery_for(events, delivery),
		"epoch": int(doc["wire_names"]),
		"retry_after_until_ms": doc["retry_after_until_ms"],
		"retry_after_set_at_ms": doc["retry_after_set_at_ms"],
	}


func _spool_file_size(scope: Dictionary) -> int:
	var file := FileAccess.open(record_path(scope, RECORD_SPOOL), FileAccess.READ)
	if file == null:
		return 0
	var size := int(file.get_length())
	file.close()
	return size


## Drop settled records from a document, preserving its header and epoch.
##
## ⚠ THE ESCAPE FROM A FULL FOREIGN DOCUMENT. A tombstone append needs capacity,
## and a document already at or over this client's read limit -- a rollback with
## lower caps reaches that immediately -- rejects every append on size, forever.
## Reloading restores the latch and changes nothing about the bytes.
##
## Compaction is safe here for the same reason a tombstone is: it REMOVES
## records and rewrites no name and no epoch. The surviving envelopes are copied
## verbatim from the file rather than re-serialised, so nothing is restamped.
func compact_spool_dropping(scope: Dictionary, drop_ids: Array) -> bool:
	_assert_owner()
	if drop_ids.is_empty():
		return false
	var path := record_path(scope, RECORD_SPOOL)
	var text := FileAccess.get_file_as_string(path)
	var nl := text.find("\n")
	if text == "" or nl < 0:
		return false
	var drop := {}
	for d in drop_ids:
		drop[d] = true
	var body := text.substr(nl + 1).split("\n")
	# The source's last RECORD, which is not its last LINE: a terminated
	# document splits to a trailing empty element, and a blank line is not a
	# record either.
	var last := -1
	for i in range(body.size()):
		if body[i].strip_edges() != "":
			last = i
	var kept := PackedStringArray([text.substr(0, nl)])
	var removed := 0
	var last_kept := false
	for i in range(body.size()):
		var line := body[i]
		if line.strip_edges() == "":
			continue
		var parsed: Variant = JSON.parse_string(line)
		if parsed is Dictionary:
			var raw: Variant = (parsed as Dictionary).get("raw")
			if raw is Dictionary and drop.has((raw as Dictionary).get("event_id")):
				removed += 1
				continue
			var d: Variant = (parsed as Dictionary).get("drop")
			if d != null and drop.has(d):
				removed += 1
				continue
		kept.append(line)
		last_kept = i == last
	if removed == 0:
		return false
	# ⚠ ONE ANSWER, FOR THE BYTES AND FOR THE LATCH. Whether the compacted
	# document still ends in a terminator is asked once here and used twice. The
	# two were decided separately and disagreed: the bytes preserved a torn tail
	# -- correctly -- while the latch declared the document appendable anyway, so
	# the next settlement appended its tombstone straight onto the unterminated
	# line. That append reports success, so the id stops being owed, and
	# `load_spool` then discards the fused pair as damage: the settled event is
	# replayed after relaunch and the tombstone is gone.
	#
	# ⚠ AND IT IS THE LAST KEPT RECORD THAT DECIDES, not the source's last byte.
	# Compaction can REMOVE the torn record: a `drop` line whose own append was
	# interrupted after the record but before its terminator is both torn and
	# still owed, so the retry that reaches here matches it and drops it. The
	# record before it -- complete, and terminated on disk -- would then inherit
	# the missing terminator and be discarded as torn at the next load. That is
	# the same defect as fusing, one line earlier, and reading `text` instead of
	# what survived cannot see it.
	#
	# A complete but unterminated tail that SURVIVES is still never terminated
	# here: `load_spool` excludes it deliberately, and adding a newline would
	# make the next load treat a never-indexed event as committed.
	var terminated: bool = text.ends_with("\n") or not last_kept
	var joined := "\n".join(kept) + ("\n" if terminated else "")
	if not _write_text(path, joined, true):
		return false
	var ns := scope_namespace(scope)
	_spool_file_bytes[ns] = joined.to_utf8_buffer().size()
	_spool_drop_appendable[ns] = terminated
	return true


## Rewrite ONLY the header's deadline, preserving the document's own
## `wire_names` epoch and every record byte-for-byte.
##
## ⚠ EXISTS FOR THE HELD CASE. A `Retry-After` deferral has to be durable, and
## the ordinary rewrite is refused while a future-epoch document is held --
## correctly, because that rewrite restamps the envelopes. This one does not
## touch them: it reads the document, replaces the header line, and writes the
## same records back under the SAME epoch it found.
func rewrite_spool_deadline(scope: Dictionary, deadline_ms: int, set_at_ms: int = -1) -> bool:
	_assert_owner()
	var path := record_path(scope, RECORD_SPOOL)
	var text := FileAccess.get_file_as_string(path)
	if text == "":
		return false
	# ⚠ EVERYTHING AFTER THE HEADER IS COPIED BYTE-FOR-BYTE, INCLUDING A TORN
	# TAIL. Splitting and rejoining terminates an unterminated last record --
	# and `load_spool` deliberately discards that tail as torn. Terminating it
	# here would make the NEXT load treat it as committed, resurrecting an event
	# the client never indexed or applying a drop that was never confirmed. A
	# metadata update must not decide the fate of a record.
	var nl := text.find("\n")
	if nl < 0:
		# Header only, and unterminated: nothing to update safely.
		return false
	var header: Variant = JSON.parse_string(text.substr(0, nl))
	if not (header is Dictionary):
		return false
	var doc: Dictionary = header
	doc["retry_after_until_ms"] = deadline_ms if deadline_ms > 0 else -1
	if deadline_ms > 0 and set_at_ms > 0:
		doc["retry_after_set_at_ms"] = set_at_ms
	else:
		doc.erase("retry_after_set_at_ms")
	var joined := JSON.stringify(doc) + text.substr(nl)
	# ⚠ THROUGH THE GUARDED ATOMIC WRITER, not a bare open/write. A direct
	# `FileAccess.WRITE` truncates first, so a process stopping mid-write loses
	# the whole durable backlog for a metadata-only update -- and it skips
	# `_writes_revoked()`, so a worker resuming after a threaded re-init revoked
	# this client's storage would overwrite the SUCCESSOR client's spool.
	if not _write_text(path, joined, true):
		return false
	var ns := scope_namespace(scope)
	_spool_file_bytes[ns] = joined.to_utf8_buffer().size()
	return true


## Extend the spool file in place with `fresh` entries and `drop_ids`
## recorded evictions, without rewriting what is already there.
##
## Returns false when the caller must fall back to the rewrite — which is
## where the foreign-writer merge, the torn-tail reconcile and the format
## upgrade all live, so a refusal is never a loss.
##
## ⚠ THE REFUSAL IS ALSO WHAT RECLAIMS. There is no separate compaction
## trigger, such as a rewrite owed at three quarters of the read limit, and
## none is needed: an append that would cross the limit is refused, the caller
## rewrites, and the rewrite drops every dead record and resets the file to
## the live set, after which thousands of appends fit again. Measured across
## 6000 appends at the default caps, with such a trigger and without: 4
## rewrites versus 3.
## Two mechanisms for one job, and no test could tell them apart — so the
## one that must exist for CORRECTNESS (a file past the bound is
## unloadable) is the only one left.
func append_spool(
	scope: Dictionary,
	fresh: Array,
	drop_ids: Array,
	max_events: int,
	max_bytes: int,
	delivery: Dictionary = {}
) -> bool:
	_assert_owner()
	var ns := scope_namespace(scope)
	var believed := int(_spool_file_bytes.get(ns, -1))
	var appended := false
	var blocked: bool = (
		_writes_revoked()
		or not (
			_spool_appendable.get(ns, false)
			if not fresh.is_empty()
			else _spool_drop_appendable.get(ns, false)
		)
		or believed < 0
		or (fresh.is_empty() and drop_ids.is_empty())
	)
	# ⚠ A SIZE THAT DISAGREES MEANS THE FILE IS NOT WHAT THIS INSTANCE WROTE,
	# and the append refuses because it cannot apply the caps to a combined
	# view it has not read.
	#
	# What happens NEXT is worth stating exactly, because the reassuring
	# reading is wrong: the rewrite's merge is not a safety net. There is no
	# merge. save_spool
	# replaces the file wholesale, here and before this change, so the
	# fallback rewrite publishes this instance's view over whatever is there.
	# A concurrent writer's unacknowledged records are lost — which was true
	# of every write this SDK has ever made, and is neither introduced nor
	# fixed by the append path.
	#
	# Reloading and merging is the remedy, and it is deliberately NOT done
	# here: adopting envelopes this client never built means adopting their
	# identity and consent provenance too, which is a consent-plane decision
	# and not one an append-only format change should make. Supporting
	# concurrent writers remains a separate consent-plane design decision.
	if not blocked and _spool_file_size(scope) != believed:
		_spool_appendable[ns] = false
		_spool_drop_appendable[ns] = false
		blocked = true
	if not blocked:
		var payload := _render_spool_append(fresh, drop_ids, delivery)
		var payload_bytes := payload.to_utf8_buffer().size()
		# ⚠ THE READ BOUND IS CHECKED BEFORE THE WRITE, NOT AFTER IT.
		# Compacting afterwards cannot help a batch big enough to cross the
		# bound in one append: the bytes are already on disk, and a kill in
		# that window leaves a file the next launch reads as oversized and
		# removes. A batch that would cross it is not appended at all — it
		# goes to the rewrite, whose size is bounded by the live set.
		var limit := _spool_read_limit(max_events, max_bytes)
		if payload_bytes > 0 and believed + payload_bytes <= limit:
			if _append_spool_bytes(scope, payload):
				_spool_file_bytes[ns] = believed + payload_bytes
				_adopt_spool_shadow(ns, fresh, drop_ids, delivery)
				appended = true
			else:
				# A partial write leaves a torn tail THIS process put there;
				# it owes the same reconcile a crash-torn tail does.
				_spool_appendable[ns] = false
				_spool_drop_appendable[ns] = false
	return appended


static func _spool_record_with_delivery(entry: Variant, delivery: Dictionary) -> Dictionary:
	var record := {"raw": entry}
	if entry is Dictionary and delivery.has(entry.get("event_id")):
		record["delivery"] = delivery[entry["event_id"]]
	return record


static func _spool_delivery_for(events: Array, delivery: Dictionary) -> Dictionary:
	var kept := {}
	for entry: Variant in events:
		if entry is Dictionary and delivery.has(entry.get("event_id")):
			kept[entry["event_id"]] = delivery[entry["event_id"]]
	return kept.duplicate(true)


static func _render_spool_append(
	fresh: Array, drop_ids: Array, delivery: Dictionary = {}
) -> String:
	var lines := PackedStringArray()
	for entry: Variant in fresh:
		lines.append(JSON.stringify(_spool_record_with_delivery(entry, delivery)))
	# The drops follow the entries they may refer to, so a batch member
	# evicted on arrival is written and then dropped: the log states what
	# happened rather than requiring the reader to work out that it must have.
	for id: Variant in drop_ids:
		if id is String and (id as String) != "":
			lines.append(JSON.stringify({"drop": id}))
	if lines.is_empty():
		return ""
	return "\n".join(lines) + "\n"


func _append_spool_bytes(scope: Dictionary, payload: String) -> bool:
	var file := FileAccess.open(record_path(scope, RECORD_SPOOL), FileAccess.READ_WRITE)
	if file == null:
		return false
	# ⚠ RE-CHECK THE LATCH WITH THE HANDLE OPEN. mark_superseded() revokes
	# this storage before a replacement client boots, and the check at the
	# top of append_spool can be arbitrarily stale by the time the bytes go
	# out: a stalled old worker resuming here would append its previous
	# session's events into the successor's file — including after a
	# non-granted purge. _write_text guards the equivalent race at publish
	# time; this in-place path needs its own, and there is no rename to hang
	# it on.
	if _writes_revoked():
		file.close()
		return false
	file.seek_end()
	file.store_string(payload)
	# Durability is reported only after the bytes are pushed: the rewrite
	# this replaces flushed before its rename, so an append that merely
	# buffered would trade a guarantee for latency while claiming it had not.
	file.flush()
	var err := file.get_error()
	file.close()
	return err == OK


## Apply an append to the in-memory shadow, so the fallback load_spool uses
## when the file cannot be read still describes what the file holds.
##
## ⚠ THE SHADOW IS A SECOND COPY OF THE SAME STATE, and an append that
## updates only the byte count leaves it describing the last full rewrite.
## A later unreadable or unparseable read then falls back to a shadow that
## omits the appended envelopes AND resurrects the ones the drops removed —
## and a rewrite from that view loses the first and re-sends the second.
func _adopt_spool_shadow(
	ns: String, fresh: Array, drop_ids: Array, delivery: Dictionary = {}
) -> void:
	# ⚠ SEEDED WHEN ABSENT, NOT ONLY UPDATED WHEN PRESENT. A well-formed EMPTY
	# spool creates no shadow at load and needs no rewrite at boot, so the
	# first append would leave it absent — and a later failed read would then
	# report an empty backlog and the next rewrite would overwrite the
	# still-durable appended event. The earlier regression test happened to
	# seed one through boot's clear, which is exactly why this needed saying.
	if not _spool_shadow.has(ns):
		_spool_shadow[ns] = {
			"events": [], "retry_after_until_ms": null, "retry_after_set_at_ms": null
		}
	var record := _spool_shadow[ns] as Dictionary
	var events: Array = record.get("events", []) if record.get("events") is Array else []
	var clocks: Dictionary = record.get("delivery", {})
	# Appends put all drops last. Walk backwards so a drop or the last
	# occurrence of an id wins, even when the rewrite contained duplicates.
	# The clock keys double as the set of ids already resolved.
	var next_clocks := {}
	for id: Variant in drop_ids:
		if id is String and id != "":
			next_clocks[id] = null
	var live: Array = []
	var incoming := _sanitize_spool_events(fresh).duplicate(true)
	var source := _spool_delivery_for(incoming, delivery)
	for batch: Array in [incoming, events]:
		for i in range(batch.size() - 1, -1, -1):
			var entry: Variant = batch[i]
			if not (entry is Dictionary):
				continue
			var id: Variant = entry.get("event_id")
			if not (id is String) or id == "" or next_clocks.has(id):
				continue
			live.append(entry)
			next_clocks[id] = source[id] if source.has(id) else {}
		# Retained events and clocks are already private to this shadow.
		source = clocks
	for id: Variant in drop_ids:
		if id is String and id != "":
			next_clocks.erase(id)
	live.reverse()
	record["events"] = live
	record["delivery"] = next_clocks
	_spool_shadow[ns] = record


## The largest file the loader will still read, derived from the SAME slack
## the writer is allowed. Deriving the two independently is what let a
## self-written file exceed the bound its own loader enforced.
static func _spool_read_limit(max_events: int, max_bytes: int) -> int:
	var limit_events := max_events if max_events > 0 else SPOOL_DEFAULT_MAX_EVENTS
	var limit_bytes := max_bytes if max_bytes > 0 else SPOOL_DEFAULT_MAX_BYTES
	limit_bytes = mini(limit_bytes, MAX_SPOOL_FILE_BYTES)
	# ⚠ THE ENTRY TERM IS BOUNDED BY WHAT THE BYTE CAP CAN ACTUALLY HOLD.
	# spool_max_events has no configured ceiling, so using it directly made
	# the physical limit arbitrarily large while the live content stayed
	# capped: spool_max_events = 1_000_000 with the default byte cap allowed
	# roughly 60 MiB of dead records for ~256 KiB of live envelopes, and a
	# relaunch had to parse all of it.
	@warning_ignore("integer_division")
	var holdable := limit_bytes / MIN_SPOOL_RECORD_BYTES
	# The outer record carries two int64 clocks (at most 104 framing bytes).
	# Dead-record slack scales with the envelope budget, not this allowance.
	var live := limit_bytes + 104 * mini(limit_events, holdable)
	@warning_ignore("integer_division")
	var dead_slack := limit_bytes * (SPOOL_COMPACTION_SLACK - 2) / 2
	return live + dead_slack + SPOOL_HEADER_ALLOWANCE


## Replace the persisted spool with `events` (oldest first), enforcing the
## count cap and the approximate-bytes budget by evicting the OLDEST entries
## first; the byte budget is clamped to MAX_SPOOL_FILE_BYTES (fleet-parity
## bound, see the constant). A write that the disk refuses evicts the oldest
## and tries again until the record fits, and then the whole record once more: a
## file that was only locked takes it now. With `whole` it evicts nothing: the file
## holds all of `events` already, and a smaller record would only lose some of them.
## Returns the Array actually persisted (possibly shorter after eviction), or null
## when the durable write failed outright.
func save_spool(
	scope: Dictionary,
	events: Array,
	max_events: int = SPOOL_DEFAULT_MAX_EVENTS,
	max_bytes: int = SPOOL_DEFAULT_MAX_BYTES,
	retry_after_until_ms: int = -1,
	delivery: Dictionary = {},
	retry_after_set_at_ms: int = -1,
	whole: bool = false
) -> Variant:
	_assert_owner()
	var state := {"live": [], "sizes": [], "total": 0}
	spool_admit(state, events, max_events, max_bytes)
	var kept: Array = state["live"]
	# The estimate ignores serialization overhead. A refused write probes with
	# growing drops until the record fits (so a full disk costs O(log N) tries),
	# re-checks the whole record in case the file was only locked, then narrows
	# to the exact smallest drop so no more events are evicted than needed.
	var all := kept
	if _write_spool(scope, all, retry_after_until_ms, delivery, retry_after_set_at_ms):
		return all
	if whole or all.is_empty():
		return null
	var failed := 0
	var evict := 1
	var total := all.size()
	while failed < total:
		var step := mini(evict, ceili((total - failed) / 2.0))
		var drop := failed + step
		if _write_spool(
			scope, all.slice(drop), retry_after_until_ms, delivery, retry_after_set_at_ms
		):
			if _write_spool(scope, all, retry_after_until_ms, delivery, retry_after_set_at_ms):
				return all
			return _narrow_spool_fit(
				scope, all, failed, drop, retry_after_until_ms, delivery, retry_after_set_at_ms
			)
		failed = drop
		evict *= 2
	return null


func _narrow_spool_fit(
	scope: Dictionary,
	all: Array,
	failed: int,
	fits: int,
	retry_after_until_ms: int,
	delivery: Dictionary,
	retry_after_set_at_ms: int
) -> Array:
	while failed + 1 < fits:
		@warning_ignore("integer_division")
		var mid := (failed + fits) / 2
		if _write_spool(
			scope, all.slice(mid), retry_after_until_ms, delivery, retry_after_set_at_ms
		):
			fits = mid
		else:
			failed = mid
	return all.slice(fits)


## Drop the whole spool — envelopes and any stored deadline. The purge is a
## WRITE of an empty record (never a file delete), so it can fail — and a
## failed purge is the client's owed-wipe obligation.
func clear_spool(scope: Dictionary) -> bool:
	_assert_owner()
	return _write_spool(scope, [], -1)


func _write_spool(
	scope: Dictionary,
	events: Array,
	retry_after_until_ms: int,
	delivery: Dictionary = {},
	retry_after_set_at_ms: int = -1
) -> bool:
	var text := _render_spool_document(
		events, retry_after_until_ms, delivery, retry_after_set_at_ms
	)
	if not _write_text(record_path(scope, RECORD_SPOOL), text, true):
		return false
	var deadline: Variant = retry_after_until_ms if retry_after_until_ms > 0 else null
	var set_at: Variant = (
		retry_after_set_at_ms if retry_after_until_ms > 0 and retry_after_set_at_ms > 0 else null
	)
	_spool_shadow[scope_namespace(scope)] = (
		{
			"events": events,
			"retry_after_until_ms": deadline,
			"retry_after_set_at_ms": set_at,
			"delivery": _spool_delivery_for(events, delivery),
			"epoch": SPOOL_WIRE_NAME_EPOCH
		}
		. duplicate(true)
	)
	_spool_file_bytes[scope_namespace(scope)] = text.to_utf8_buffer().size()
	_spool_appendable[scope_namespace(scope)] = true
	# A purge replaces the file with an empty CURRENT-epoch document, so both
	# forms of append are available again -- including on a namespace whose
	# previous document was foreign.
	_spool_drop_appendable[scope_namespace(scope)] = true
	return true


## The line-oriented document: header, then one record per line.
static func _render_spool_document(
	events: Array,
	retry_after_until_ms: int,
	delivery: Dictionary = {},
	retry_after_set_at_ms: int = -1
) -> String:
	var deadline: Variant = retry_after_until_ms if retry_after_until_ms > 0 else null
	var lines := PackedStringArray()
	var header := {
		"version": SPOOL_FORMAT_VERSION_LINES,
		"retry_after_until_ms": deadline,
		"wire_names": SPOOL_WIRE_NAME_EPOCH,
	}
	if deadline != null and retry_after_set_at_ms > 0:
		header["retry_after_set_at_ms"] = retry_after_set_at_ms
	lines.append(JSON.stringify(header))
	for entry: Variant in events:
		lines.append(JSON.stringify(_spool_record_with_delivery(entry, delivery)))
	# Trailing terminator: a file that ends without one is a TORN TAIL, and
	# the parser must be able to tell the two apart.
	return "\n".join(lines) + "\n"


## Parse the line format. Returns {ok, records, retry_after_until_ms,
## retry_after_set_at_ms, torn_tail, wire_names}; `records` keeps EVERY line in
## order and interprets none of them — an entry and a drop are both just what
## the writer put there. Any other content, including a header naming another
## format version, is not ok.
static func _parse_spool_document(text: Variant) -> Dictionary:
	var out := {
		"ok": false,
		"records": [],
		"retry_after_until_ms": -1,
		"retry_after_set_at_ms": -1,
		"torn_tail": false,
		"wire_names": 0,
	}
	if not (text is String) or (text as String) == "":
		return out
	var body := text as String

	var lines := body.split("\n", true)
	if lines.size() > 0 and lines[lines.size() - 1] == "":
		lines.remove_at(lines.size() - 1)
	elif lines.size() > 1:
		# The final line carries no terminator: its bytes are still on disk
		# and anything that extends the file must rewrite it first.
		out["torn_tail"] = true
		lines.remove_at(lines.size() - 1)
	else:
		# A single unterminated line is a header that never completed.
		return out
	if lines.size() == 0:
		return out

	var header: Variant = _quiet_json(lines[0])
	if (
		not (header is Dictionary)
		or (header as Dictionary).get("version") != SPOOL_FORMAT_VERSION_LINES
	):
		return out
	out["ok"] = true
	var stamped: Variant = (header as Dictionary).get("wire_names")
	out["wire_names"] = int(stamped) if stamped is float or stamped is int else 0
	out["retry_after_until_ms"] = _sanitize_deadline(
		(header as Dictionary).get("retry_after_until_ms")
	)
	out["retry_after_set_at_ms"] = _sanitize_deadline(
		(header as Dictionary).get("retry_after_set_at_ms")
	)
	for i in range(1, lines.size()):
		var line := lines[i].strip_edges()
		if line == "":
			continue
		var parsed: Variant = _quiet_json(line)
		if not (parsed is Dictionary):
			# Damage in the MIDDLE of the file, not a tear at its end:
			# skipping it keeps every other record.
			continue
		var dict := parsed as Dictionary
		var drop: Variant = dict.get("drop")
		if drop is String and (drop as String) != "":
			out["records"].append({"entry": null, "drop": drop})
			continue
		if not dict.has("raw"):
			continue
		out["records"].append(
			{"entry": dict["raw"], "drop": "", "delivery": dict.get("delivery", {}), "line": i}
		)
	return out


## Parse without logging: a damaged record must not print an engine error
## every time it is read.
static func _quiet_json(text: String) -> Variant:
	var parser := JSON.new()
	if parser.parse(text) != OK:
		return null
	# Godot parses every JSON number as binary64: int(value) would restore
	# the type but cannot recover an int64 already rounded by that parse.
	# Protect integer TOKENS before the second engine parse. Strings and
	# decimal/exponent numbers stay untouched; the engine still owns JSON
	# validation and unescaping. This covers envelope.gd:build's integer
	# schema_version/session_sequence and arbitrary integers in props/context.
	var prefix := "__spool_i64__:"
	var decoded_strings := JSON.stringify(parser.data)
	while decoded_strings.contains(prefix):
		prefix += "_"
	var tokens := RegEx.create_from_string(
		'"(?:\\\\.|[^"\\\\])*"|-?(?:0|[1-9][0-9]*)(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?'
	)
	var integers := {}
	var parts := PackedStringArray()
	var offset := 0
	for token_match in tokens.search_all(text):
		var token: String = token_match.get_string()
		if not token.is_valid_int():
			continue
		var integer := token.to_int()
		# Do not clamp/truncate a foreign number outside signed int64.
		if str(integer) != token:
			continue
		var marker := prefix + str(integers.size())
		integers[marker] = integer
		parts.append(text.substr(offset, token_match.get_start() - offset))
		parts.append(JSON.stringify(marker))
		offset = token_match.get_end()
	if integers.is_empty():
		return parser.data
	parts.append(text.substr(offset))
	if parser.parse("".join(parts)) != OK:
		return null
	return _restore_spool_integer_tokens(parser.data, integers)


static func _restore_spool_integer_tokens(value: Variant, integers: Dictionary) -> Variant:
	if value is Dictionary:
		for key: Variant in value:
			value[key] = _restore_spool_integer_tokens(value[key], integers)
	elif value is Array:
		for index in range(value.size()):
			value[index] = _restore_spool_integer_tokens(value[index], integers)
	elif value is String and integers.has(value):
		return integers[value]
	return value


## The backlog the writing run held: the log's records applied in order.
## Consults no caps and decides nothing — a drop removes the generation that
## is live at that point, and a later re-append is a new one.
static func _spool_live(records: Array, delivery: Dictionary = {}) -> Array:
	delivery.clear()
	var ordered: Array = []
	# ⚠ LIVENESS IS TRACKED SEPARATELY, not signalled by a blank id: an
	# entry that never carried an id is data the LOAD must still see.
	var alive: Array[bool] = []
	var at := {}
	for record: Dictionary in records:
		var drop: String = record["drop"]
		if drop != "":
			delivery.erase(drop)
			if at.has(drop) and int(at[drop]) >= 0:
				alive[int(at[drop])] = false
				at[drop] = -1
			continue
		var entry: Variant = record["entry"]
		var event_id := ""
		if entry is Dictionary and (entry as Dictionary).get("event_id") is String:
			event_id = (entry as Dictionary)["event_id"]
		if event_id != "":
			delivery[event_id] = record.get("delivery", {})
			if at.has(event_id) and int(at[event_id]) >= 0:
				alive[int(at[event_id])] = false
			at[event_id] = ordered.size()
		ordered.append(entry)
		alive.append(true)
	var live: Array = []
	for i in range(ordered.size()):
		if alive[i]:
			live.append(ordered[i])
	return live


## Shape only: an entry without a usable event_id cannot be resent or evicted by
## id, so it is not an envelope. EVERY caller reaches this — the load paths and
## the append/admit paths alike.
static func _sanitize_spool_events(events: Variant) -> Array:
	var out: Array = []
	if not (events is Array):
		return out
	for entry: Variant in events:
		if entry is Dictionary:
			var event_id: Variant = (entry as Dictionary).get("event_id")
			if event_id is String and event_id != "":
				out.append(entry)
	return out


## Admit `fresh` into a running spool `state` under the caps, evicting
## oldest-first, and return the event_ids evicted.
##
## `state` is {live: Array, sizes: Array[int], total: int} and is MUTATED in
## place. Costs O(added + evicted), never O(backlog) — which is the whole
## point: a cap check that re-measures every entry on every append puts the
## O(spool) cost straight back after the file write has shed it, and reads
## as a fix because the FILE stopped being rewritten.
##
## ⚠ ONE IMPLEMENTATION, CALLED FROM BOTH SIDES. The append path needs to
## know WHICH ids were evicted so it can record the drops; the rewrite path
## needs the survivors. Deriving those separately would put two copies of
## the eviction rule in the SDK — the defect this format exists to remove,
## one level up.
static func spool_admit(state: Dictionary, fresh: Array, max_events: int, max_bytes: int) -> Array:
	var limit_events := max_events if max_events > 0 else SPOOL_DEFAULT_MAX_EVENTS
	var limit_bytes := max_bytes if max_bytes > 0 else SPOOL_DEFAULT_MAX_BYTES
	limit_bytes = mini(limit_bytes, MAX_SPOOL_FILE_BYTES)
	var live: Array = state["live"]
	var sizes: Array = state["sizes"]
	for entry: Variant in _sanitize_spool_events(fresh):
		live.append(entry)
		sizes.append(_approx_envelope_bytes(entry))
		state["total"] = int(state["total"]) + int(sizes[sizes.size() - 1])
	var dropped: Array = []
	var head := 0
	while (
		head < live.size()
		and (live.size() - head > limit_events or int(state["total"]) + 2 > limit_bytes)
	):
		dropped.append((live[head] as Dictionary)["event_id"])
		state["total"] = int(state["total"]) - int(sizes[head])
		head += 1
	if head > 0:
		state["live"] = live.slice(head)
		state["sizes"] = sizes.slice(head)
	return dropped


## A fresh admission state seeded from `events` — O(n) once, at load or
## rewrite, never per append.
##
## ⚠ SEEDING APPLIES NO CAPS. It reproduces the mirror as it stands; deciding
## what fits is the next spool_admit's job, and only that call records the
## drops. Seeding through spool_admit with max_events -1 does not mean "no
## limit": -1 is not positive, so the helper reads it as the DEFAULT 500. With
## spool_max_events configured higher (this repository exercises 1200) such a
## reseed would silently trim the backlog to the newest 500 and record no
## drops for the rest, and the next acknowledgement rewrite would delete those
## still-unacknowledged envelopes from disk.
static func spool_state_for(events: Array) -> Dictionary:
	var state := {"live": [], "sizes": [], "total": 0}
	for entry: Variant in _sanitize_spool_events(events):
		state["live"].append(entry)
		state["sizes"].append(_approx_envelope_bytes(entry))
		state["total"] = int(state["total"]) + int(state["sizes"][-1])
	return state


static func _sanitize_deadline(value: Variant) -> int:
	if (value is int or value is float) and is_finite(float(value)) and float(value) > 0.0:
		return int(value)
	return -1


## Approximate serialized size of one envelope: the JSON-encoded byte length
## plus one (list separator allowance). Steers FIFO eviction only; the byte
## budget is clamped well under the file budget so it need not be exact.
static func _approx_envelope_bytes(envelope: Variant) -> int:
	return JSON.stringify(envelope).to_utf8_buffer().size() + 1


# ── consent-receipt outbox ──────────────────────────────────────────────────
#
# Durable retention for consent receipts — the exact POST /v1/consent payload
# snapshot (plus retention-only metadata) built for every explicit
# set_consent decision — until the server acknowledges them. CONSENT-PLANE
# ONLY: never event envelopes, never consent-purged; receipts are retained
# and delivered under denied/unknown states alike (the record documents the
# decision itself).


## Load the retained receipts (oldest first, possibly empty). Never throws.
##
## Returns {receipts: Array, unreadable: bool} — the load_spool shape, and
## three-valued for the reason the denial marker is: this outbox is an
## accepted denial witness, so "empty" carries the claim that nothing was
## ever refused. `unreadable` is true when the record EXISTS and could not
## be understood — the file is there but did not parse, with no in-process
## shadow to answer instead, or it parsed while holding a receipt this build
## refuses. The receipts returned are the salvageable subset and stay
## usable; what the caller must not do is read the list as complete.
##
## The marker's trick does not transfer. There, fail-closed IS the denial,
## so an unreadable marker can simply return "denied". This record holds
## grants AND denials and is also a delivery queue, so the restrictive
## answer is not a value of the type — inventing a denial receipt would be
## fabricating evidence. It needs a real signal instead.
func load_consent_outbox(scope: Dictionary) -> Dictionary:
	_assert_owner()
	var ns := scope_namespace(scope)
	var existed := FileAccess.file_exists(record_path(scope, RECORD_CONSENT_OUTBOX))
	var record: Variant = read_record(scope, RECORD_CONSENT_OUTBOX)
	var unreadable := existed and not (record is Dictionary)
	if not (record is Dictionary) and _outbox_shadow.has(ns):
		# A shadow written by a successful save THIS session answers for the
		# trail: the process knows what it wrote even when the file will not
		# read back.
		record = {"receipts": (_outbox_shadow[ns] as Array).duplicate(true)}
		unreadable = false
	if not (record is Dictionary):
		return {"receipts": [], "unreadable": unreadable}
	var raw: Variant = (record as Dictionary).get("receipts")
	var receipts := sanitize_outbox_entries(raw)
	# Counted here rather than inside the shared sanitizer, which the SAVE
	# path also calls with entries it just built. Absent receipts key: what
	# an empty record looks like, nothing lost. Present and not an Array, or
	# an Array the sanitizer shortened: at least one receipt is unaccounted
	# for, and every rejection there is a SHAPE failure. The could-never-send
	# drop is not here — it lives in the client, on a receipt this store
	# understood perfectly — so this never conflates policy with corruption.
	if existed and not (raw is Array):
		# Every production writer emits {"receipts": Array}, always. An EXISTING
		# record that parsed but carries no array -- `{}` or `{"receipts":
		# null}` -- is a truncated or foreign envelope, not an empty trail, and
		# what it held may have been a denial. Only a file that is not there at
		# all is honestly empty.
		unreadable = true
	elif raw is Array and receipts.size() != (raw as Array).size():
		unreadable = true
	return {"receipts": receipts, "unreadable": unreadable}


## Replace the persisted outbox (oldest first), enforcing the fixed entry
## cap with DENIAL-PREFERRING eviction: over cap, grants are
## evicted oldest-first before any denial-carrying receipt; a denial is
## evicted (oldest first) only when the outbox holds nothing but denials
## over cap. A recorded denial is the compliance-critical write — losing one
## fail-opens the actor server-side — while a lost grant only delays
## pipeline opening and is re-writable.
##
## Returns the Array actually persisted (shorter than the input only after
## cap eviction), or null when the durable write failed. Unlike the spool, a
## FAILED WRITE never evicts: at 32 small fixed-shape entries a failing
## write means the backend is unavailable, not that the record is too big —
## evict-and-retry could turn a transient fail into a durably written EMPTY
## record, silently dropping receipts while reporting success. The caller
## keeps its mirror, marks the write owed, and retries at every dispatch
## point.
func save_consent_outbox(scope: Dictionary, receipts: Array) -> Variant:
	_assert_owner()
	var kept := sanitize_outbox_entries(receipts)
	while kept.size() > MAX_CONSENT_OUTBOX_ENTRIES:
		var evict_index := 0
		for i in range(kept.size()):
			if receipt_is_pure_grant(kept[i]):
				evict_index = i
				break
		kept.remove_at(evict_index)
	if not write_record(scope, RECORD_CONSENT_OUTBOX, {"receipts": kept}, true):
		return null
	_outbox_shadow[scope_namespace(scope)] = kept.duplicate(true)
	return kept


## A receipt "grant" for eviction purposes carries NO known-false category —
## any false value makes it denial-carrying and eviction-protected (under
## the default LI posture this is exactly analytics true/false; under the
## diagnostics posture a mixed snapshot with any false is protected too).
## Public: the client's grant-append refusal gate (a grant is
## never traded for a retained denial) shares this exact predicate.
static func receipt_is_pure_grant(receipt: Dictionary) -> bool:
	var categories: Dictionary = receipt.get("categories", {})
	for key: Variant in categories:
		if categories[key] != true:
			return false
	return true


## Keep only entries that are complete, well-formed receipts, copied down to
## the known fields — the wire fields plus the retention-only metadata
## (anonymous_id snapshot, actor_kind_at_decision, park state). Anything
## else — a corrupt file, a truncated entry, a garbled field — is dropped
## rather than sent or crashed on: one bad record on disk must never block
## the deliverable rest.
static func sanitize_outbox_entries(entries: Variant) -> Array:
	var out: Array = []
	if not (entries is Array):
		return out
	for entry: Variant in entries:
		if not (entry is Dictionary):
			continue
		var receipt := entry as Dictionary
		if not (
			_valid_receipt_field(receipt.get("idempotency_key"))
			and _valid_receipt_field(receipt.get("workspace_id"))
			and _valid_receipt_field(receipt.get("app_id"))
			and _valid_receipt_field(receipt.get("environment_id"))
			and _valid_receipt_field(receipt.get("actor_identifier"))
			and receipt.get("kind") in ["anon", "user_verified"]
			and _valid_receipt_field(receipt.get("decided_at"))
			and _valid_categories(receipt.get("categories"))
		):
			continue
		if receipt.get("reason") != null and not _valid_receipt_field(receipt.get("reason")):
			continue
		if (
			receipt.get("anonymous_id") != null
			and not _valid_receipt_field(receipt.get("anonymous_id"))
		):
			continue
		if receipt.has("superseded") and not (receipt["superseded"] is bool):
			continue
		if not _valid_grant_retry(receipt):
			continue
		var categories := receipt.get("categories") as Dictionary
		var kind: String = receipt["kind"]
		var copied := {
			"idempotency_key": receipt["idempotency_key"],
			"workspace_id": receipt["workspace_id"],
			"app_id": receipt["app_id"],
			"environment_id": receipt["environment_id"],
			"actor_identifier": receipt["actor_identifier"],
			"kind": kind,
			"decided_at": receipt["decided_at"],
			"categories": _copy_categories(categories),
			"actor_kind_at_decision":
			(
				receipt["actor_kind_at_decision"]
				if _valid_receipt_field(receipt.get("actor_kind_at_decision"))
				else kind
			),
			"parked": receipt.get("parked") == true,
			# Retention-only decision-instance seq: the
			# boot belt's same-second tie-break. Legacy/garbled entries
			# backfill 0 — "no tie-break evidence", never dropped.
			"decided_seq": _receipt_seq(receipt.get("decided_seq")),
		}
		if receipt.get("reason") != null:
			copied["reason"] = receipt["reason"]
		if receipt.get("anonymous_id") != null:
			copied["anonymous_id"] = receipt["anonymous_id"]
		if receipt.get("superseded") == true:
			copied["superseded"] = true
		if receipt.get("grant_retry_at_ms") != null:
			copied["grant_retry_at_ms"] = int(receipt["grant_retry_at_ms"])
			copied["grant_retry_attempt"] = int(receipt["grant_retry_attempt"])
			copied["grant_emitted_kind"] = receipt["grant_emitted_kind"] == true
			if receipt.get("grant_retry_set_at_ms") != null:
				copied["grant_retry_set_at_ms"] = int(receipt["grant_retry_set_at_ms"])
		copied.merge(ConsentNotice.fields(receipt))
		out.append(copied)
	return out


static func _valid_grant_retry(receipt: Dictionary) -> bool:
	var has_at := receipt.has("grant_retry_at_ms")
	var has_attempt := receipt.has("grant_retry_attempt")
	var has_emitted := receipt.has("grant_emitted_kind")
	if not has_at and not has_attempt and not has_emitted:
		return receipt.get("superseded") != true and not receipt.has("grant_retry_set_at_ms")
	if not (has_at and has_attempt and has_emitted):
		return false
	var at: Variant = receipt["grant_retry_at_ms"]
	var attempt: Variant = receipt["grant_retry_attempt"]
	var emitted: Variant = receipt["grant_emitted_kind"]
	if receipt.get("kind") != "anon" or not receipt_is_pure_grant(receipt):
		return false
	if not (at is int or at is float) or not is_finite(float(at)):
		return false
	if float(at) <= 0.0 or float(at) != floor(float(at)):
		return false
	if receipt.has("grant_retry_set_at_ms"):
		var set_at: Variant = receipt["grant_retry_set_at_ms"]
		if (
			not (set_at is int or set_at is float)
			or not is_finite(float(set_at))
			or float(set_at) <= 0.0
			or float(set_at) != floor(float(set_at))
		):
			return false
	if not (attempt is int or attempt is float) or not is_finite(float(attempt)):
		return false
	var attempt_f := float(attempt)
	if attempt_f < 1.0 or attempt_f > 6.0 or attempt_f != floor(attempt_f):
		return false
	return emitted is bool


static func grant_retry_parked(
	receipt: Dictionary, anonymous_id: String, has_publishable_key: bool
) -> bool:
	if receipt.get("superseded") == true:
		return true
	if not receipt.has("grant_retry_at_ms"):
		return false
	return (
		receipt["actor_identifier"] != anonymous_id
		or receipt["kind"] != "anon"
		or not has_publishable_key
	)


static func grant_retry_skipped(
	receipt: Dictionary, held: Dictionary, eligible: bool, now_ms: int
) -> bool:
	if not receipt.has("grant_retry_at_ms"):
		return false
	var retry_at := int(receipt["grant_retry_at_ms"])
	var set_at := int(receipt.get("grant_retry_set_at_ms", -1))
	var moved_back := set_at > 0 and now_ms < set_at
	return (
		not eligible
		or held.has(receipt["idempotency_key"])
		or (not moved_back and retry_at > now_ms and retry_at <= now_ms + GRANT_RETRY_MAX_WAIT_MS)
	)


static func receipt_emits_kind(receipt: Dictionary, config_enabled: bool) -> bool:
	if receipt.has("grant_retry_at_ms"):
		return receipt["grant_emitted_kind"] == true
	return config_enabled


static func supersede_deferred_grants(entries: Array) -> Array:
	var out: Array = []
	for existing: Dictionary in entries:
		if not existing.has("grant_retry_at_ms"):
			out.append(existing)
	return out


static func outbox_has_unsettled(entries: Array) -> bool:
	for entry: Dictionary in entries:
		if entry.get("superseded") != true:
			return true
	return false


static func defer_current_grant_entry(
	entries: Array, receipt: Dictionary, emit_kind: bool, now_ms: int, hint: int, jitter: float
) -> Array:
	if receipt["kind"] != "anon" or not receipt_is_pure_grant(receipt) or entries.is_empty():
		return []
	var idx := entries.size() - 1
	var current: Dictionary = entries[idx]
	if (
		current["idempotency_key"] != receipt["idempotency_key"]
		or current.get("superseded") == true
	):
		return []
	var attempt := int(current.get("grant_retry_attempt", 0))
	var seconds := minf(3600.0, 60.0 * pow(2.0, attempt) * (1.0 + jitter))
	if hint > 0:
		seconds = maxf(seconds, minf(86400.0, float(hint)))
	var updated := entries.duplicate()
	var copy := current.duplicate()
	copy["grant_retry_at_ms"] = now_ms + int(floor(seconds * 1000.0))
	copy["grant_retry_set_at_ms"] = now_ms
	copy["grant_retry_attempt"] = mini(6, attempt + 1)
	copy["grant_emitted_kind"] = receipt_emits_kind(current, emit_kind)
	updated[idx] = copy
	return updated


static func _receipt_seq(value: Variant) -> int:
	if (value is int or value is float) and int(value) > 0:
		return int(value)
	return 0


static func _valid_receipt_field(value: Variant) -> bool:
	return value is String and value != ""


static func _valid_categories(value: Variant) -> bool:
	if not (value is Dictionary):
		return false
	return (value as Dictionary).get("analytics") is bool


## Copy down the known category keys only: analytics (required bool) plus
## diagnostics when present as a bool (the diagnostics-posture
## category); unknown keys are dropped.
static func _copy_categories(categories: Dictionary) -> Dictionary:
	var out := {"analytics": categories["analytics"]}
	if categories.get("diagnostics") is bool:
		out["diagnostics"] = categories["diagnostics"]
	return out


# ── pending crash-report sidecar ────────────────────────────────────────────
#
# Write-ahead retention for crash reports: every report the crash client
# dispatches is persisted here BEFORE its first send attempt, as the exact
# ENCODED wire body — a resend is byte-identical to the original attempt and
# the crash ingest service de-duplicates on the stable crash_id embedded in
# the body. Record shape: { "items": [{token, body, crash_id, fatal,
# created_at}], "retry_after_until_ms": <epoch-ms|null>, and, only while a
# fatal-reserve window holds handled reports, "reserve_until_ms" }. Bounded by count,
# per-record bytes, and total bytes; entries older than the retention TTL are
# pruned on read (the prune runs even for a disabled crash client, so an
# opted-out install keeps no crash bodies past the window).


## Load the pending entries (oldest first) plus the stored backpressure
## deadline. The read normalizes: malformed entries and entries older than
## the TTL are dropped, a spent/absurd deadline reads as none — and a changed
## list is written back (best-effort) so the pruned state sticks. Returns
## {items: Array, retry_after_until_ms: int, reserve_until_ms: int} with
## -1 for "no deadline".
func load_pending_entries(scope: Dictionary, now_ms: int) -> Dictionary:
	_assert_owner()
	var state := _read_pending_state(scope, now_ms)
	if state["changed"]:
		_write_pending(
			scope,
			state["items"],
			state["retry_after_until_ms"],
			state["reserve_until_ms"],
			state["retry_after_set_at_ms"],
			state["reserve_set_at_ms"]
		)
	var out: Array = []
	for entry: Dictionary in state["items"]:
		out.append(entry.duplicate(true))
	state["items"] = out
	state.erase("changed")
	return state


## Persist one crash report write-ahead. `entry` carries the exact encoded
## wire body ({body, crash_id, fatal}); `created_at` defaults to now (the TTL
## anchor). Returns a stable token addressing the stored entry, or null when
## the entry is unusable, its body alone exceeds the per-record cap (an
## oversized report is refused up front, without evicting anything), or the
## write could not land. Over the caps, entries are evicted oldest-non-fatal
## first — the just-added report never, and a FATAL entry is evicted only to
## admit another fatal one (a burst of handled errors can never displace a
## pending fatal; a non-fatal newcomer that only fatals could make room for
## is itself the report dropped). A write that still fails evicts one more
## entry under the same policy and retries until success or nothing evictable
## remains.
func save_pending_crash(scope: Dictionary, entry: Dictionary, now_ms: int) -> Variant:
	_assert_owner()
	if not (entry.get("body") is String) or entry["body"] == "":
		return null
	if (entry["body"] as String).to_utf8_buffer().size() > MAX_PENDING_CRASH_BODY_BYTES:
		return null
	var state := _read_pending_state(scope, now_ms)
	var items: Array = state["items"]
	var stored := {
		"token": _mint_pending_token(items, now_ms),
		"body": entry["body"],
		"crash_id": entry["crash_id"] if entry.get("crash_id") is String else "",
		"fatal": entry.get("fatal") == true,
		"created_at":
		(
			int(entry["created_at"])
			if entry.get("created_at") is int or entry.get("created_at") is float
			else now_ms
		),
	}
	items.append(stored)
	var protected: String = stored["token"]
	var protected_fatal: bool = stored["fatal"]
	while (
		(
			items.size() > MAX_PENDING_CRASH_RECORDS
			or _pending_total_bytes(items) > MAX_PENDING_CRASH_TOTAL_BYTES
		)
		and _evict_one_pending(items, protected, protected_fatal)
	):
		pass
	if (
		items.size() > MAX_PENDING_CRASH_RECORDS
		or _pending_total_bytes(items) > MAX_PENDING_CRASH_TOTAL_BYTES
	):
		# Nothing evictable remains (only fatal entries shield a non-fatal
		# newcomer): the newcomer — the lowest-value report present — is the
		# one dropped; the durable record is left untouched.
		return null
	while true:
		if _write_pending(
			scope,
			items,
			state["retry_after_until_ms"],
			state["reserve_until_ms"],
			state["retry_after_set_at_ms"],
			state["reserve_set_at_ms"]
		):
			return protected
		if not _evict_one_pending(items, protected, protected_fatal):
			return null
	return null


## Remove one entry by token (once its send is accepted or terminally
## rejected). `clear_retry_after` drops the stored backpressure deadline in
## the same write — an accepted send proves the endpoint is taking traffic
## again (a terminal reject preserves it).
func remove_pending_crash(
	scope: Dictionary, token: String, clear_retry_after: bool, now_ms: int
) -> bool:
	_assert_owner()
	var state := _read_pending_state(scope, now_ms)
	var kept: Array = []
	for entry: Dictionary in state["items"]:
		if entry["token"] != token:
			kept.append(entry)
	var deadline: int = state["retry_after_until_ms"]
	var deadline_set_at: int = state["retry_after_set_at_ms"]
	if clear_retry_after:
		deadline = -1
		deadline_set_at = -1
	return _write_pending(
		scope,
		kept,
		deadline,
		state["reserve_until_ms"],
		deadline_set_at,
		state["reserve_set_at_ms"]
	)


## Persist (positive seconds) or clear (non-positive) the resend-backpressure
## deadline stored with the record, clamped to at most one day ahead — a
## corrupt or absurd stored deadline must never park crash resend forever.
## `fatal_reserve` sets the handled-only window instead; each keeps the other.
func set_pending_crash_retry_after(
	scope: Dictionary, seconds: int, now_ms: int, fatal_reserve: bool = false
) -> bool:
	_assert_owner()
	var state := _read_pending_state(scope, now_ms)
	var deadline := -1
	var set_at := -1
	if seconds > 0:
		var delay_ms := mini(seconds * 1000, PENDING_CRASH_RETRY_AFTER_CLAMP_MS)
		deadline = now_ms + delay_ms
		set_at = now_ms
	if fatal_reserve:
		return _write_pending(
			scope,
			state["items"],
			state["retry_after_until_ms"],
			deadline,
			state["retry_after_set_at_ms"],
			set_at
		)
	return _write_pending(
		scope,
		state["items"],
		deadline,
		state["reserve_until_ms"],
		set_at,
		state["reserve_set_at_ms"]
	)


func _read_pending_state(scope: Dictionary, now_ms: int) -> Dictionary:
	var ns := scope_namespace(scope)
	var record: Variant = read_record(scope, RECORD_PENDING_CRASHES)
	if not (record is Dictionary) and _pending_crash_shadow.has(ns):
		record = (_pending_crash_shadow[ns] as Dictionary).duplicate(true)
	var items: Array = []
	var changed := false
	var raw_items: Variant = (record as Dictionary).get("items") if record is Dictionary else null
	if raw_items is Array:
		for entry: Variant in raw_items:
			var kept := _sanitize_pending_entry(entry, now_ms)
			if kept == null:
				changed = true
			else:
				items.append(kept)
	var raw_deadline: Variant = (
		(record as Dictionary).get("retry_after_until_ms") if record is Dictionary else null
	)
	var deadline_set_at := _sanitize_deadline(
		(record as Dictionary).get("retry_after_set_at_ms") if record is Dictionary else null
	)
	var deadline := -1
	if raw_deadline is int or raw_deadline is float:
		var value := int(raw_deadline)
		var moved_back := deadline_set_at > 0 and now_ms < deadline_set_at
		if (
			not moved_back
			and value > now_ms
			and value <= now_ms + PENDING_CRASH_RETRY_AFTER_CLAMP_MS
		):
			deadline = value
		else:
			# A spent, backward-clock, or absurd stored deadline self-cleans.
			deadline_set_at = -1
			changed = true
	elif deadline_set_at > 0:
		deadline_set_at = -1
		changed = true
	# A spent or backward-clock fatal-reserve deadline reads as none; the next write drops it.
	var raw_reserve: Variant = (
		(record as Dictionary).get("reserve_until_ms", -1) if record is Dictionary else -1
	)
	var reserve_set_at := _sanitize_deadline(
		(record as Dictionary).get("reserve_set_at_ms") if record is Dictionary else null
	)
	var reserve := int(raw_reserve) if raw_reserve is int or raw_reserve is float else -1
	var reserve_moved_back := reserve_set_at > 0 and now_ms < reserve_set_at
	if (
		reserve_moved_back
		or reserve <= now_ms
		or reserve > now_ms + PENDING_CRASH_RETRY_AFTER_CLAMP_MS
	):
		if reserve > 0 or reserve_set_at > 0:
			changed = true
		reserve = -1
		reserve_set_at = -1
	return {
		"items": items,
		"retry_after_until_ms": deadline,
		"retry_after_set_at_ms": deadline_set_at,
		"reserve_until_ms": reserve,
		"reserve_set_at_ms": reserve_set_at,
		"changed": changed,
	}


## Keep only well-formed, in-TTL entries: {token, body, crash_id?, fatal,
## created_at}. Null for anything dropped.
func _sanitize_pending_entry(entry: Variant, now_ms: int) -> Variant:
	if not (entry is Dictionary):
		return null
	var dict := entry as Dictionary
	if not (dict.get("token") is String) or dict["token"] == "":
		return null
	var body: Variant = dict.get("body")
	if not (body is String) or body == "":
		return null
	var created: Variant = dict.get("created_at")
	if not (created is int or created is float):
		return null
	if now_ms - int(created) > PENDING_CRASH_TTL_MS:
		# Stale retry past the retention TTL: discarded on read.
		return null
	return {
		"token": dict["token"],
		"body": dict["body"],
		"crash_id": dict["crash_id"] if dict.get("crash_id") is String else "",
		"fatal": dict.get("fatal") == true,
		"created_at": int(created),
	}


func _write_pending(
	scope: Dictionary,
	items: Array,
	retry_after_until_ms: int,
	reserve_until_ms: int,
	retry_after_set_at_ms: int = -1,
	reserve_set_at_ms: int = -1
) -> bool:
	var deadline: Variant = retry_after_until_ms if retry_after_until_ms > 0 else null
	var record := {"items": items, "retry_after_until_ms": deadline}
	if retry_after_until_ms > 0 and retry_after_set_at_ms > 0:
		record["retry_after_set_at_ms"] = retry_after_set_at_ms
	if reserve_until_ms > 0:
		record["reserve_until_ms"] = reserve_until_ms
		if reserve_set_at_ms > 0:
			record["reserve_set_at_ms"] = reserve_set_at_ms
	if not write_record(scope, RECORD_PENDING_CRASHES, record, true):
		return false
	_pending_crash_shadow[scope_namespace(scope)] = record.duplicate(true)
	return true


## Evict ONE entry toward the caps, never the entry carrying
## `protected_token` (the report being saved right now — the write-ahead
## contract must not lose it). Non-fatal first, oldest first; a fatal entry
## only to admit another fatal.
static func _evict_one_pending(
	items: Array, protected_token: String, protected_fatal: bool
) -> bool:
	for i in range(items.size()):
		if items[i]["token"] != protected_token and items[i]["fatal"] != true:
			items.remove_at(i)
			return true
	if not protected_fatal:
		return false
	for i in range(items.size()):
		if items[i]["token"] != protected_token:
			items.remove_at(i)
			return true
	return false


static func _pending_total_bytes(items: Array) -> int:
	var total := 0
	for entry: Dictionary in items:
		total += (entry["body"] as String).to_utf8_buffer().size()
	return total


func _mint_pending_token(existing: Array, now_ms: int) -> String:
	if _pending_token_rng == null:
		_pending_token_rng = RandomNumberGenerator.new()
		_pending_token_rng.randomize()
	while true:
		_pending_token_seq += 1
		var token := (
			"p%d-%d-%06x" % [_pending_token_seq, now_ms, _pending_token_rng.randi() & 0xFFFFFF]
		)
		var clash := false
		for entry: Dictionary in existing:
			if entry["token"] == token:
				clash = true
				break
		if not clash:
			return token
	return ""


# ── remote-config cache ─────────────────────────────────────────────────────
#
# Durable last-known-good remote-config record: { scope, etag, body,
# fetched_at_ms }. The `scope` field is the (workspace, environment,
# client_id, base URL) scope STRING the remote-config client stamps — the
# scope check itself lives there; this store only persists and validates the
# record shape. Best-effort: a failed write costs only offline serving, never
# the fetched values (the client keeps its in-process record).


## Load the cached remote-config record, or null when absent or unusable. A
## record without a scope stamp cannot be attributed to any scope, and one
## without a body has nothing to serve — both read as no cache. Never throws.
func load_remote_config(scope: Dictionary) -> Variant:
	_assert_owner()
	var ns := scope_namespace(scope)
	var record: Variant = read_record(scope, RECORD_REMOTE_CONFIG)
	if not (record is Dictionary) and _remote_config_shadow.has(ns):
		record = (_remote_config_shadow[ns] as Dictionary).duplicate(true)
	if not (record is Dictionary):
		return null
	var dict := record as Dictionary
	if not (dict.get("scope") is String) or dict["scope"] == "":
		return null
	if not (dict.get("body") is String) or dict["body"] == "":
		return null
	return {
		"scope": dict["scope"],
		"etag": dict["etag"] if dict.get("etag") is String else "",
		"body": dict["body"],
		"fetched_at_ms":
		(
			int(dict["fetched_at_ms"])
			if dict.get("fetched_at_ms") is float or dict.get("fetched_at_ms") is int
			else 0
		),
	}


## Replace the cached remote-config record ({scope, etag, body,
## fetched_at_ms}). Returns true when durably stored; an oversized body (over
## the fleet-parity clamp) or a malformed record is refused up front so the
## previously cached record stays untouched.
func save_remote_config(scope: Dictionary, record: Dictionary) -> bool:
	_assert_owner()
	if not (record.get("scope") is String) or record["scope"] == "":
		return false
	if not (record.get("body") is String) or record["body"] == "":
		return false
	if (record["body"] as String).to_utf8_buffer().size() > MAX_REMOTE_CONFIG_BODY_BYTES:
		return false
	var stored := {
		"scope": record["scope"],
		"etag": record["etag"] if record.get("etag") is String else "",
		"body": record["body"],
		"fetched_at_ms":
		(
			int(record["fetched_at_ms"])
			if record.get("fetched_at_ms") is float or record.get("fetched_at_ms") is int
			else 0
		),
	}
	if not write_record(scope, RECORD_REMOTE_CONFIG, stored, false):
		return false
	_remote_config_shadow[scope_namespace(scope)] = stored.duplicate(true)
	return true


## Drop the cached remote-config record: an empty record is written in its
## place (which loads as "no cache") and the shadow is cleared. Used when a
## newer configuration was served but could not overwrite the record — the
## stale copy must not be revived by a later launch. Returns true when the
## clear landed.
func clear_remote_config(scope: Dictionary) -> bool:
	_assert_owner()
	if not write_record(scope, RECORD_REMOTE_CONFIG, {}, false):
		return false
	_remote_config_shadow.erase(scope_namespace(scope))
	return true


# ── test support ────────────────────────────────────────────────────────────


## Clears the in-process shadows only (never touches disk); intended for
## tests.
func reset_memory() -> void:
	_identity_shadow = {}
	_spool_shadow = {}
	_outbox_shadow = {}
	_remote_config_shadow = {}
	_pending_crash_shadow = {}


# ── low-level IO ────────────────────────────────────────────────────────────


func _assert_owner() -> void:
	if _owner_thread_id >= 0:
		assert(
			OS.get_thread_caller_id() == _owner_thread_id,
			"shardpilot storage IO from a non-owner thread"
		)


## Read a whole file as text; null when missing or unreadable.
func _read_text(path: String) -> Variant:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return null
	var text := file.get_as_text()
	var err := file.get_error()
	file.close()
	if err != OK and err != ERR_FILE_EOF:
		return null
	return text


## Temp-file-then-rename write (every record write and the availability
## probe funnel through here — the revoke latch's single file-creation
## choke point; the removal paths carry their own entry checks). `critical`
## adds FileAccess.flush() before
## close so the bytes reach the OS before the rename publishes them.
func _write_text(path: String, text: String, critical: bool) -> bool:
	if _writes_revoked():
		return false
	var dir_err := DirAccess.make_dir_recursive_absolute(BASE_DIR)
	if dir_err != OK and dir_err != ERR_ALREADY_EXISTS:
		return false
	var tmp_path := _temp_path_for(path)
	var file := FileAccess.open(tmp_path, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(text)
	if critical:
		file.flush()
	var err := file.get_error()
	file.close()
	if err != OK:
		DirAccess.remove_absolute(tmp_path)
		return false
	return _publish_temp(tmp_path, path)


## Per-write unique temp path: the fixed
## `path + ".tmp"` name let a superseded worker still inside _write_text
## truncate, steal, or delete the replacement client's temp file (a
## missed-drain re-init runs both writers against the same record). Process
## id + thread id + a per-instance counter keep concurrent writers' temp
## files disjoint — across processes too while both live; the boot sweep
## reclaims whatever a crashed or superseded writer left behind.
func _temp_path_for(path: String) -> String:
	_tmp_seq += 1
	return "%s.tmp.%d-%d-%d" % [path, OS.get_process_id(), OS.get_thread_caller_id(), _tmp_seq]


## Rename-time publish with the revoke latch re-checked at the choke
## point: a writer that passed _write_text's entry check before the
## supersession fence dropped must not publish stale bytes over the
## replacement's record. The residual is the OS-level instant between this
## check and the rename — strictly narrower than the whole write body it
## used to be; a refused or failed publish reclaims its temp file.
func _publish_temp(tmp_path: String, path: String) -> bool:
	if _writes_revoked():
		DirAccess.remove_absolute(tmp_path)
		return false
	if DirAccess.rename_absolute(tmp_path, path) != OK:
		DirAccess.remove_absolute(tmp_path)
		return false
	return true


## Reclaim orphaned temp files left by crashed or superseded writers.
## Runs at client boot on the owner thread — the single-owner model means
## no legitimate writer of THIS lineage can be mid-publish at init, so any
## surviving `.tmp.<suffix>` entry is a write that never published
## and never will (deleting a still-live foreign writer's temp only fails
## that write into its ordinary owed-retry handling — the protective
## direction for a superseded writer's stale bytes).
func sweep_temp_files() -> void:
	_assert_owner()
	var dir := DirAccess.open(BASE_DIR)
	if dir == null:
		return
	for name: String in dir.get_files():
		if name.contains(".tmp."):
			DirAccess.remove_absolute(BASE_DIR + "/" + name)


## Quiet JSON parse (no engine error spam on corrupt records): parsed data
## or null.
static func _parse_json(text: Variant) -> Variant:
	if not (text is String) or text == "":
		return null
	var json := JSON.new()
	if json.parse(text) != OK:
		return null
	return json.data
