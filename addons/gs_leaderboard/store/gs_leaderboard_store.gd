class_name GSLeaderboardStore
extends RefCounted

## Where entries and statistics live. Subclass to put them somewhere else.
##
## Same shape and the same reasoning as [code]GSTimerStore[/code]: everything returns
## a [GSResult] and everything is a coroutine in shape even where it does not need to
## be, because an interface written against the in-memory case has to be rewritten the
## first time somebody points it at a database.
##
## [b]A store never decides whether an entry is allowed.[/b] It writes what it is
## given. Whether a value is plausible, whether the player is banned, whether the run
## was clean — all of that is the game's, upstream, where the context to judge it
## exists. A check inside the store would have to be repeated in every implementation
## and would be missing from somebody's.

## Files an entry. Returns the player's previous entry on that board, or null.
##
## The previous one rather than a bool, because every caller needs it: "you improved
## by 0.4 seconds" is the message, and re-reading it is a second round trip in the
## store that just wrote it.
func put(_entry: GSLeaderboardEntry) -> GSResult:
	return GSResult.fail(
		GSError.CODE_UNSUPPORTED, "GSLeaderboardStore.put() was not overridden."
	)


## A page of a board, best first. Returns an [code]Array[GSLeaderboardEntry][/code].
# hot-script: rules runs on a stored record: load, save or query. Per-tick work here: WRITE IT IN RUST.
func page(
	_board: GSLeaderboardDef, _offset: int = 0, _limit: int = 25
) -> GSResult:
	return GSResult.fail(
		GSError.CODE_UNSUPPORTED, "GSLeaderboardStore.page() was not overridden."
	)


## One player's entry, or a success carrying null.
##
## Absent is not an error: a player who has never played is the normal case, and
## making it a failure means every caller has to tell "no entry" from "the database is
## down" by inspecting an error code — which somebody will not do.
# hot-script: rules runs on a stored record: load, save or query. Per-tick work here: WRITE IT IN RUST.
func entry_for(
	_board: GSLeaderboardDef, _player_id: StringName
) -> GSResult:
	return GSResult.fail(
		GSError.CODE_UNSUPPORTED,
		"GSLeaderboardStore.entry_for() was not overridden."
	)


## How many players are on a board.
func count_on(_board: GSLeaderboardDef) -> GSResult:
	return GSResult.fail(
		GSError.CODE_UNSUPPORTED,
		"GSLeaderboardStore.count_on() was not overridden."
	)


## Removes a player's entry. For moderation.
# hot-script: rules runs on a stored record: load, save or query. Per-tick work here: WRITE IT IN RUST.
func remove(
	_board: GSLeaderboardDef, _player_id: StringName
) -> GSResult:
	return GSResult.fail(
		GSError.CODE_UNSUPPORTED, "GSLeaderboardStore.remove() was not overridden."
	)


## Adds counters into a player's stats, and returns the totals.
func add_stats(_player_id: StringName, _stats: GSStatSet) -> GSResult:
	return GSResult.fail(
		GSError.CODE_UNSUPPORTED,
		"GSLeaderboardStore.add_stats() was not overridden."
	)


## A player's accumulated statistics. Never null on success — an empty set, so a
## caller reading a counter does not have to check twice.
func stats_for(_player_id: StringName) -> GSResult:
	return GSResult.fail(
		GSError.CODE_UNSUPPORTED,
		"GSLeaderboardStore.stats_for() was not overridden."
	)


## Whether every method here answers without suspending.
##
## [b]True by default, and only a store that reaches a database says otherwise.[/b]
## [GSLeaderboardManager]'s [code]submit[/code], [code]page[/code] and
## [code]entry_for[/code] are synchronous — two games call them without [code]await[/code],
## and making them coroutines is a parse error in both — so they call the store without
## awaiting it. A store that suspends under a call nobody awaited aborts that function with
## "Trying to call an async function without await" and hands the caller null. So the
## synchronous forms ask this first and refuse a store that says false, naming the
## [code]_async[/code] form that works with every store. Default true so a game's own
## in-memory store keeps working without overriding anything.
func is_synchronous() -> bool:
	return true


func describe() -> Dictionary:
	return {
		"implementation": (
			get_script().get_global_name() if get_script() != null else "?"
		),
	}
