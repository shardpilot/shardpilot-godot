# ShardPilot Godot SDK

Pure-GDScript SDK v0.12.1-alpha for consent-first analytics, remote config,
Promotions, and crash reporting. Requires **Godot 4.5** or later. See [version.gd](addons/shardpilot/version.gd)
for the SDK version and supported engine minors, and the [changelog](CHANGELOG.md)
for release notes.

**With an AI coding tool:** give Claude Code, Cursor or another one this link, and it does
all of the below: [`.claude/skills/connect-a-game/SKILL.md`](.claude/skills/connect-a-game/SKILL.md).

## Install

1. Download the
   [`v0.12.1-alpha` archive](https://github.com/shardpilot/shardpilot-godot/archive/refs/tags/v0.12.1-alpha.zip)
   and copy `addons/shardpilot/` into your project's `addons/` directory.
2. In **Project Settings → Plugins**, enable **ShardPilot**. This registers
   the `ShardPilot` autoload. Android exports also need the `INTERNET` permission.
   Without the editor, write into `project.godot` what it would write:

   ```ini
   [autoload]
   ShardPilot="*res://addons/shardpilot/shardpilot.gd"

   [editor_plugins]
   enabled=PackedStringArray("res://addons/shardpilot/plugin.cfg")
   ```

   and run `godot --headless --path . --import` once, so that the engine knows the
   names of the addon.

## Send your first event

Attach this script to a node of your first scene. The five values come from the setup of
your app in ShardPilot, with a key for each environment.

```gdscript
extends Node

## Show your own question now, both answers alike, and pass the player's choice to on_answer.
signal question_needed


func _ready() -> void:
    # The editor and debug exports are your tests, a release export is your players.
    var test := OS.is_debug_build()
    var started := ShardPilot.init({
        "ingest_url": "https://YOUR-INGEST-HOST",
        "workspace_key": "YOUR-WORKSPACE-KEY",
        "app_key": "YOUR-APP-KEY",
        "environment_key": "develop" if test else "production",
        "publishable_key": "YOUR-DEVELOP-KEY" if test else "YOUR-PRODUCTION-KEY",
        "app_version": "1.0.0",
    })
    if not started["ok"]:
        push_error("ShardPilot could not start: " + str(started["error"]))
    elif ShardPilot.get_consent_state() == "granted":
        ShardPilot.session_start()
    elif ShardPilot.get_consent_state() == "unknown":
        question_needed.emit()


func on_answer(allowed: bool) -> void:
    var answered := ShardPilot.set_consent(allowed)
    if not answered["ok"]:
        push_error("ShardPilot could not take the answer: " + str(answered["error"]))
    elif allowed:
        ShardPilot.session_start()
```

Nothing is sent before a yes, and the SDK keeps the answer: a player is asked once.
**`session_start()` is yours to call**, at every start that finds a yes and after a new
one. It sends `app.session_started`; without it a player who only opens the game is not
counted. A second call begins a second visit.

Run the scene and say yes. Open **Settings → Events → DebugView**, choose the same app
and environment, and look for `app.session_started`. If it is missing, print
`await ShardPilot.flush()`, which names what was refused, and `ShardPilot.snapshot()`,
which counts what was accepted.

## Report crashes

Add the crash address and its own key to `init`:

```
"crash_url": "https://YOUR-CRASH-HOST",
"crash_key": "YOUR-CRASH-KEY",
```

From then on script errors and crashes of the engine are reported. They do not wait for
the answer about analytics; without a yes they carry no player ID. To send them only after
a yes, call `ShardPilot.crash.set_enabled(ShardPilot.get_consent_state() == "granted")`
right after `init` and after every answer. For stacks in release exports turn on
`debug/settings/gdscript/always_track_call_stacks` in the Project Settings.
See [crash reporting](docs/crash.md).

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
