extends RefCounted
## Exact custom-event name normalization and reserved producer names.

const _RESERVED_CUSTOM_EVENT_NAMES: Array[String] = [
	"experiment_exposure",
	"experiment_outcome",
	"governed_action_result",
	"app_runtime_ping",
	"monitor_evaluation_recorded",
	"llm_usage",
	"support_assistant_feedback",
	"ad_impression_revenue",
	"promotion_shown",
	"promotion_clicked",
	"promotion_closed",
	"promotion_reward_given",
	"promotion_install_matched",
	"session_started",
	"session_ended",
]


static func normalize(event_name: String) -> String:
	var first := 0
	var last := event_name.length()
	while first < last and event_name.unicode_at(first) in [9, 10, 11, 12, 13, 32]:
		first += 1
	while last > first and event_name.unicode_at(last - 1) in [9, 10, 11, 12, 13, 32]:
		last -= 1
	return event_name.substr(first, last - first)


static func is_reserved(event_name: String) -> bool:
	var canonical := event_name
	if canonical.begins_with("app."):
		canonical = canonical.substr(4)
	return canonical in _RESERVED_CUSTOM_EVENT_NAMES
