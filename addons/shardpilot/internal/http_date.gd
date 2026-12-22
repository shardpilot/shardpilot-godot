extends RefCounted
## INTERNAL — UTC HTTP-date parsing for response backpressure (RFC 9110 §5.6.7).

const MONTHS := ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
const SHORT_DAY := "(?:Sun|Mon|Tue|Wed|Thu|Fri|Sat)"
const LONG_DAY := "(?:Sunday|Monday|Tuesday|Wednesday|Thursday|Friday|Saturday)"
const MONTH := "(?<month>Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)"
const CLOCK := "(?<hour>[0-9]{2}):(?<minute>[0-9]{2}):(?<second>[0-9]{2})"
const FORMATS := [
	SHORT_DAY + ", (?<day>[0-9]{2}) " + MONTH + " (?<year>[0-9]{4}) " + CLOCK + " GMT",
	LONG_DAY + ", (?<day>[0-9]{2})-" + MONTH + "-(?<year>[0-9]{2}) " + CLOCK + " GMT",
	SHORT_DAY + " " + MONTH + " (?<day>[0-9]{2}| [0-9]) " + CLOCK + " (?<year>[0-9]{4})",
]


## Parse an HTTP-date (IMF-fixdate, RFC 850, or asctime) into UTC Unix seconds,
## or -1 when invalid. `now` anchors RFC 850 two-digit year expansion.
static func parse_epoch_seconds(text: String, now: float) -> int:
	if not is_finite(now):
		return -1
	for format: String in FORMATS:
		var expression := RegEx.new()
		expression.compile("\\A" + format + "\\z")
		var matched := expression.search(text)
		if matched != null:
			return _epoch_from_match(matched, now)
	return -1


## A date is an absolute instant, not a duration. Round a positive remainder
## up so the whole-second deferral never precedes the server's instant.
static func delay_seconds(text: String, now: float) -> int:
	var epoch := parse_epoch_seconds(text, now)
	if epoch < 0:
		return -1
	return maxi(0, ceili(float(epoch) - now))


static func _epoch_from_match(matched: RegExMatch, now: float) -> int:
	var fields := {
		"year": matched.get_string("year").to_int(),
		"month": MONTHS.find(matched.get_string("month")) + 1,
		"day": matched.get_string("day").to_int(),
		"hour": matched.get_string("hour").to_int(),
		"minute": matched.get_string("minute").to_int(),
		"second": matched.get_string("second").to_int(),
	}
	if matched.get_string("year").length() == 2:
		fields.year = _expand_year(fields, now)
	if not _valid_fields(fields):
		return -1
	# Unix time has no leap-second label. Map :60 to the following instant,
	# after validating the date and the rest of the time without normalization.
	var leap_second: bool = fields.second == 60
	fields.second = mini(fields.second, 59)
	return Time.get_unix_time_from_datetime_dict(fields) + int(leap_second)


static func _expand_year(fields: Dictionary, now: float) -> int:
	var horizon := Time.get_datetime_dict_from_unix_time(int(floor(now)))
	horizon.year += 50
	@warning_ignore("integer_division")
	var year: int = (horizon.year / 100) * 100 + fields.year
	var candidate := fields.duplicate()
	candidate.year = year
	# Compare the complete timestamp at the fifty-year boundary, not only
	# its year. RFC 850 dates beyond it denote the most recent matching past year.
	for key: String in ["year", "month", "day", "hour", "minute", "second"]:
		if candidate[key] == horizon[key]:
			continue
		if candidate[key] > horizon[key]:
			year -= 100
		break
	return year


static func _valid_fields(fields: Dictionary) -> bool:
	if fields.year < 1 or fields.year > 9999 or fields.hour > 23 or fields.minute > 59:
		return false
	if fields.second > 60 or (fields.second == 60 and (fields.hour != 23 or fields.minute != 59)):
		return false
	var days := [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
	if fields.year % 4 == 0 and (fields.year % 100 != 0 or fields.year % 400 == 0):
		days[1] = 29
	return fields.day >= 1 and fields.day <= days[fields.month - 1]
