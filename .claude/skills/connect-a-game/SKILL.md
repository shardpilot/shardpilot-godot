---
name: connect-a-game
description: Connect a Godot game to ShardPilot and check it. Use it for analytics, a new event and before a release.
---

# Connect a game to ShardPilot: Godot

You are done when step 6 leaves nothing.

## 1. Look, then ask once

Find levels, matches or runs, the tutorial, screens, features, coins, lives, ads, purchases,
accounts: where each begins, ends or changes, and what already sends events.

Then ask in **one** message:

- **Consent.** The game's own question stays: words, moment, default. If it has none, propose
  one and build it when they agree: before the first event, two equal buttons, Yes and No, changeable later.
  An example, the studio decides about its own words: "May we record how you play and when the game crashes, such as levels, scores and time, and your device type, under a random ID, to improve the game?"
- **Crash reports.** Named in the question, they wait for the yes. Or leave "and when the game crashes"
  out: they go out from the first start, also after a no, without a player ID, and the studio's own notice says so.
- **Children.** Is the game made for them? Does it ask for an age?
- Whether the game has a server.

- **The check.** They add the MCP server `https://app.shardpilot.com/api/analytics/v1/mcp` and sign in. A running
  session may not see its tools.
- Missing addresses and keys.

## 2. Start the SDK

Follow its README (https://github.com/shardpilot/shardpilot-godot).

- **Keys.** Test keys in development builds, the players' in all others:
  `OS.is_debug_build()`.
- **Consent.** Pass each answer on once with `ShardPilot.set_consent`: the SDK keeps it. If the game keeps it too, compare with `ShardPilot.get_consent_state` right after every start. No event leaves before a yes. Never ship a yes in the code.
- **The visit.** Call `ShardPilot.session_start()` at every start that finds a yes, and after a new yes. A second call
  begins a second visit.
- **Crash reports.** `crash_url` and `crash_key` in `init` start them. If the question names them, call `ShardPilot.crash.set_enabled(ShardPilot.get_consent_state() == "granted")`
  right after every start and answer, before the visit. None for children or an unknown age: with
  an age question, start the SDK after it.

## 3. Send what every game sends

```gdscript
# Progressions
var level := ShardPilotGameplay.start_progression("level", "level_12")
# ... the player plays ...
level.finish("success") # or "failure", "draw", "abandoned", "ended"

# The player goes on after a loss: level.reopen(), then finish again.
# After a restart of the app: ShardPilotGameplay.restore_progression(saved_id, "level", "level_12")

# Tutorial
var steps := ShardPilot.start_tutorial("first_steps")
steps.step("move", 1)
steps.step("attack", 2)
steps.complete() # or steps.skip()

# Screens
ShardPilot.screen_view("shop")

# Features
ShardPilot.feature_used("daily_bonus")

# Resources
ShardPilotGameplay.earn("coins", 50, "level_reward")
ShardPilotGameplay.spend("coins", 30, "booster")

# Ads
# impression, network, millionths (4200 is 0.0042), currency
ShardPilot.track_ad_impression_revenue("imp-91", "admob", 4200, "USD")

# Your own events
ShardPilot.track("boss_met", {"boss": "dragon"})
```

- A progression is a level, match, run or quest, not a spin or a hit. Back at its start is a new one.
- First its type: `a` to `z` and `_`, no digit. Then its name in the game's content, never translated.
- Finish it on every way out: won, lost, left. "Ended" is for a run that nobody can win. When
  the game closes inside one, send nothing.
- Keep the object: it measures the time.
- Every game has screens: the title, the game, the result.
- Send a tutorial step when the player has done it.
- With a server: each type from one side only, purchases from the server. Without one the person
  connects the store.
- Call each where it happens, not every frame. Earned and spent sums go out every minute.

**Never send one of these under your own name** (`level_started`): replace it.

## 4. Add the game's own events

Only what step 3 misses, in small letters. What varies is a property: `boss_met` with `boss`, never
`boss_dragon_met`. A new name waits in the Console under **Events → New**.

## 5. Keep out of every event

Names, e-mail addresses, phone numbers, messages and any typed text, the exact place, passwords,
keys and tokens. No property begins with `sp_`. A server token never goes into the game.

## 6. Try it and check it

Run a development build. Press yes there yourself, by its button or a test driver that never ships. Do everything once: win, lose and leave a level, finish the tutorial, open the screens,
earn and spend, watch an ad, call `push_error("test")`. A call that returns true is only queued: `await ShardPilot.flush()`, then `ShardPilot.snapshot()`, says what
the server took. Close the game normally and start it again for half a minute for the rest.

Then check, and name in `none` what the game does not have (`progressions`, `tutorial`,
`features`, `resources`, `ads`, `purchases`, `accounts`):

`is_it_connected({"game":"tiles","environment":"develop","none":"purchases,accounts"})`

`tiles` is your app key. Without the tool the person calls it, or reads you **Settings → SDK**.
Refused: repair the field, keep the name. No end or start: one way through the game does not call it.

## 7. Describe it

For ShardPilot's own AI; keep what is right.

`describe_game({"game":"tiles","says":"Match tiles. A move is one swap."})`
`describe_events({"game":"tiles","events":[{"event":"boss_met","says":"The player meets a boss."}]})`

## 8. Report

What arrives, what is missing and why, what you did not test: release build, phone.
