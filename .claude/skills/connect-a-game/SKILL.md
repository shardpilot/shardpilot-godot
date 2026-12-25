---
name: connect-a-game
description: Connect a Godot game to ShardPilot and check that it is right. Use it when a game gets analytics, before you send or name an event, and before a release.
---

# Connect a game to ShardPilot: Godot

You are done when the check in step 6 leaves nothing to do.

## 1. Look at the game first

Write down what it has: levels, matches or runs; a tutorial; screens; features such as a daily
bonus; coins, energy or lives; ads; purchases; accounts. For each, find where it begins, ends or
changes. Search for calls that send events already.

Ask the person only what the code cannot tell: the SDK's addresses and keys, an analytics read key
for step 6, and whether the game has a server.

## 2. Start the SDK

Follow the README of the SDK (https://github.com/shardpilot/shardpilot-godot). Send your tests to the Development environment.

Crash reports start with `crash_url` and `crash_key` in `init`. If the game asks for an age, start the SDK after it, and leave both out for a child or an unknown age. For a test report call `push_error("test")`.

**Leave consent and age alone.** The game's question, its words, moment and default stay as they
are. If it asks nothing, stop and tell the person: never write a yes yourself. Pass each answer on once with `ShardPilot.set_consent`, an older one too, but not at every start: the SDK keeps it. No event goes out before it: do not work around that.

## 3. Send what every game sends

For these things use these calls:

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

- A progression is a level, a match, a run, a quest: from about ten seconds on. A spin or a hit is
  none.
- Its first word is the type: `a` to `z` and `_`, no digit. The second is its name in the game's
  content, the same in every language.
- Finish it on every way out: won, lost, left. "Ended" is for a run that nobody can win. A game
  that closes inside one sends no end.
- Keep the object while it runs. The SDK measures the time.
- Send a step of the tutorial when the player has done it.
- Either the game or its server reports a type, never both.
- Only a server sends a purchase. Without one, leave it out and tell the person to connect the
  store.
- Call each one once, where the thing happens, never in an update loop.

**Never send one of these things under a name of your own**, such as `level_started` or
`coins_spent`. Replace one that you find.

## 4. Add the game's own events

Only for a question that the calls above do not answer. Say what happened in small letters:
`boss_met`. What varies is a property: `boss_met` with `boss`, never `boss_dragon_met`.

Tell the person each new name and its use: it waits in the Console under **Events → New**.

## 5. Keep out of every event

Names, e-mail addresses, phone numbers, messages and any typed text, the exact place, passwords,
keys and tokens. No property begins with `sp_`. A server token never goes into the game.

## 6. Check it

Run a development build and answer the question with yes. Do everything once: win a level, lose one, leave one, finish the tutorial, open the screens, earn and spend, watch an ad, cause the test report of step 2. Log what each call returns: the check sees names, not results. Close the game normally and start it again for half a minute: what was left goes out then.

Now ask, and name in `none` what the game does not have (`progressions`, `tutorial`, `features`,
`resources`, `ads`, `purchases`, `accounts`):

- Command line, with an analytics read key in `SHARDPILOT_ANALYTICS_KEY`:
  `shardpilot check --workspace <key> --app <key> --environment <key> --none purchases,accounts`
- ShardPilot MCP server: the tool `get_game_standard`.
- Neither: the person reads you the list under **Settings → SDK**.

It says:

- **missing**: name it in `none`, or find out why: the call is not reached, returns a refusal, or the
  log of the SDK names one.
- **refused because of a field**: repair the field and keep the name of the event.
- **an end, a start or a step has not arrived**: one way through the game does not call it.
- **looks like this**: if it is the same thing, replace your own name with the call of step 3.

## 7. Say what you did

Name what arrives, what the game does not have, your own events and why, and what you did not
test: a release build, a real ad, a phone. Claim only what you have seen arrive.
