extends RefCounted
## Request-body gzip for the analytics batch route.
##
## Scoped to the batch publish on purpose. That is where the bytes are — a
## batch body is the same envelope keys repeated per event, close to the best
## case deflate has — while the other routes are a remote-config GET (no
## body), a single consent decision (a few hundred bytes, under the threshold
## anyway) and the crash upload (a different service). Compressing those would
## add risk for no measurable bytes.

## Body size below which a publish is sent uncompressed.
##
## gzip costs 18 bytes of framing (10-byte header, 8-byte trailer) before
## deflate's own block overhead, so a small body can come out LARGER
## compressed — and the CPU is spent either way. A single-event batch is a few
## hundred bytes; a full batch is tens of kilobytes. The threshold sits
## between them.
const MINIMUM_BYTES := 1024

## The coding this SDK sends, and the one the ingest server prefers.
const CODING := "gzip"

const HEADER := "Content-Encoding"

## Ingest detail codes meaning "this server cannot read the coding you sent".
##
## Matched instead of the bare 400: a status-only match would let an ordinary
## validation failure — a bad event name, a scope mismatch — silently switch
## compression off for the rest of the session, a transport change nobody
## asked for made in response to an unrelated defect, hiding the real one
## behind it.
const UNSUPPORTED_CODING_DETAIL := "unsupported_content_encoding"
const INVALID_CODING_DETAIL := "invalid_content_encoding"


## Compresses `body` and returns the gzip bytes, or an EMPTY PackedByteArray
## when the caller should send the body as it is.
##
## Empty is returned when the body is under the threshold, when compression
## fails, or when the result is not actually smaller. The last case is not
## theoretical: a high-entropy body comes back larger, and sending it would
## spend CPU to make the request worse.
static func compress(body: String) -> PackedByteArray:
	var raw := body.to_utf8_buffer()
	if raw.size() < MINIMUM_BYTES:
		return PackedByteArray()
	var compressed := raw.compress(FileAccess.COMPRESSION_GZIP)
	if compressed.is_empty() or compressed.size() >= raw.size():
		return PackedByteArray()
	return compressed


## Whether a failed publish carried the server saying it could not read the
## request's content coding. `detail_codes` is the transport's parsed list.
static func is_encoding_refusal(detail_codes: Variant) -> bool:
	if not (detail_codes is Array):
		return false
	for code: Variant in detail_codes:
		if code == UNSUPPORTED_CODING_DETAIL or code == INVALID_CODING_DETAIL:
			return true
	return false
