# ShardPilot Godot SDK

Pure-GDScript SDK v0.11.2-alpha for consent-first analytics, remote config,
Promotions, and crash reporting. Requires **Godot 4.5** or later. See [version.gd](addons/shardpilot/version.gd)
for the SDK version and supported engine minors, and the [changelog](CHANGELOG.md)
for release notes.

## Install

1. Download the
   [`v0.11.2-alpha` archive](https://github.com/shardpilot/shardpilot-godot/archive/refs/tags/v0.11.2-alpha.zip)
   and copy `addons/shardpilot/` into your project's `addons/` directory.
2. In **Project Settings → Plugins**, enable **ShardPilot**. This registers
   the `ShardPilot` autoload. Android exports also need the `INTERNET` permission.

## Send your first event

Use a test app and environment. In ShardPilot, register `quickstart.completed`
with no required event properties in the app's tracking plan. Get the ingest
URL, workspace key, app key, environment key, and publishable key from your
workspace. If your workspace requires verified consent grants, configure
the token provider in the [configuration guide](docs/configuration.md).

Attach this script to a node in your test scene. Connect your consent UI's
affirmative action to `_on_analytics_allowed`. Connect the decline action to
`_on_analytics_declined`.

```gdscript
extends Node

func _ready() -> void:
    var result := ShardPilot.init({
        "ingest_url": "https://YOUR-INGEST-HOST",
        "workspace_key": "YOUR-WORKSPACE-KEY",
        "app_key": "YOUR-APP-KEY",
        "environment_key": "YOUR-ENVIRONMENT-KEY",
        "publishable_key": "YOUR-PUBLISHABLE-KEY",
        "app_version": "1.0.0",
    })
    if not result["ok"]:
        push_error("ShardPilot initialization failed: " + str(result["error"]))

func _on_analytics_allowed() -> void:
    var consent := ShardPilot.set_consent(true)
    if not consent["ok"]:
        push_error("Could not set consent: " + str(consent["error"]))
        return

    var event := ShardPilot.track("quickstart.completed")
    if not event["ok"]:
        push_error("Event could not be queued: " + str(event["error"]))
        return

    var verdict := await ShardPilot.flush()
    if not verdict["ok"] or verdict["rejected"] > 0:
        push_warning("Check the flush result and event verdict in DebugView.")

func _on_analytics_declined() -> void:
    ShardPilot.set_consent(false)
```

Run the scene and choose **Allow**. Open **Settings → Events → DebugView** and select the
same app and environment. Find `quickstart.completed` and check for an accepted
verdict.

## Connect a game with an AI coding tool

Point Claude Code, Cursor or another tool at
[`.claude/skills/connect-a-game/SKILL.md`](.claude/skills/connect-a-game/SKILL.md).
It is one page: what every game sends, with the calls, and the check that all of
it has arrived. The archive that you install holds the addon only, so give the
tool the link to the page.

## Attach a purchase reference

With a publishable key and `purchase_reference_enabled` set to `true`, call
`ShardPilot.fetch_purchase_reference(callback)` before native checkout.
Pass the returned UUID to App Store `appAccountToken` or Google Play
`obfuscatedAccountId`. If you receive `consent_required`, check the
installation's recorded analytics grant. See [purchase references](docs/configuration.md#purchase-references)
and [consent delivery](docs/privacy.md).

## Follow a level and its rewards

After the player has allowed analytics, `ShardPilotGameplay` follows what begins
and ends in your game, and what the player earns and spends:

```gdscript
var level := ShardPilotGameplay.start_progression("level", "forest_1", {"index": 1, "attempt": 1})
ShardPilotGameplay.earn("coins", 50, "level_reward", {"balance_after": 350, "progression": level})
level.finish("success", {"score": 1250})
```

The kind is your own word for it, such as `level`, `match` or `quest`. The result has
no default: `success`, `failure`, `draw`, `abandoned` or `ended`. For the first steps
of a new player call `ShardPilot.start_tutorial("first_steps")`, also before the player
has answered about analytics. `ShardPilot.screen_view()` and `ShardPilot.feature_used()`
serve every app. See [when gameplay calls go out](docs/configuration.md#when-gameplay-calls-go-out).

## Show promotions

Enable `promotions_enabled` and supply the application HTTPS origin, app version,
and publishable key. The SDK caches verified creatives for the selected store.
Pass your local presentation decision to `show_more_games_shelf` to attach a
More Games shelf to a visible Control. Custom placements can request issued
card handles with `promotion_lineup`. Shown, clicked, and closed events require
analytics consent. Durable frequency caps have a separate consent switch.
See [Promotions](docs/configuration.md#promotions).

## Session delivery

The first admitted event in each client session is due on the next
pump. Later events follow the normal batch interval. On pause the SDK
records `app.backgrounded` if the game has not already reported it.
The SDK event includes integer `props.active_seconds` for the session
excluding time spent paused. The SDK saves eligible events, then attempts
delivery subject to consent, retry deadlines and OS suspension. Replay
uses the same event IDs. A pause does not end or start a session.

## Batch verdicts

`track()` confirms local queue admission. Check `rejected` and `rejections`
on the completed `await ShardPilot.flush()` result for server rejections.
`ShardPilot.get_rejections()` retains recent per-event verdict details.
See the [configuration guide](docs/configuration.md#diagnostics-hook-and-snapshot-counters).

## Web exports

Browser delivery requires the ingest endpoint to allow the game's origin
through CORS. Browser storage can be evicted. See the
[Web durability caveat](docs/privacy.md#web-durability-caveat).

## Further reading

- [Configuration](docs/configuration.md)
- [Privacy and consent](docs/privacy.md)
- [Crash reporting](docs/crash.md)
- [Security reporting](SECURITY.md)

Released under Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
