class_name GSLeaderboardReporter
extends RefCounted

## Sends entries and statistics to the TMC backbone, in batches, without losing them.
##
## [b]GameSpice Auth is not a dependency and [code]GSBackboneClient[/code] is not named.[/b]
## The family rule — a script that mentions an absent [code]class_name[/code] fails to
## parse. The client is assigned as an [Object] and its
## [code]post_integration(path, body)[/code] is called by name, which is the generic
## hook GameSpice Auth already exposes for exactly this: it stamps [code]ts[/code] and
## [code]nonce[/code], adds the bearer header, and rate-limits locally. Everything
## about authenticating to the backbone therefore lives in one place and this class
## does not know the token exists.
##
## [b]Batched, queued and retried, because a leaderboard report is the least urgent
## and most losable thing a server sends.[/b] Three properties this has to have:
##
## - **Nothing is sent per event.** Twenty players finishing a round is twenty POSTs
##   to the same endpoint, which is both rude and the reason integration rate limits
##   exist.
## - **A failed flush does not lose the queue.** The backbone being down for a minute
##   must cost a minute of latency, not a round of results.
## - **The queue is bounded.** A backbone that is down for a day must not grow the
##   server's memory until it is killed — so the queue has a cap and drops the
##   OLDEST, because on a leaderboard the newest results are the ones somebody is
##   waiting to see.

## The flush in flight has its answer.
signal flush_ended(result: GSResult)

const CHANNEL := "leaderboard.report"

## GSSpool, loaded by path: an older GameSpice Core without it only means nothing is saved.
const SPOOL := "res://addons/gs_core/core/gs_spool.gd"

## The integration endpoint entries go to, relative to `/api/integration/v1/`.
const SUBMIT_PATH := "leaderboard/submit"

## The endpoint a board's definition is declared at.
const DEFINE_PATH := "leaderboard/define"

## The scope an integration needs to submit. Named so a 403 can say which box to tick.
const SCOPE_WRITE := "LEADERBOARD_WRITE"

## Longest player name the site takes, in UTF-16 units.
const NAME_LIMIT := 64

## The backbone client. Any object with `post_integration(String, Dictionary)`.
var client: Object = null

## Boards the backbone has been told about this run, by full key.
var _declared: Dictionary[String, bool] = {}

## Boards asked about in the current pass, by full key.
var _asked: Dictionary[String, bool] = {}

## The client a flush is in flight with, or null. A client freed mid-request never answers,
## so it does not count as busy.
var _posting: Object = null

## Entries queued but not yet sent.
var _queue: Array[Dictionary] = []

## Entries at the front of the queue to send one per request, because the batch holding them was refused.
var _solo: int = 0

var _spool: RefCounted = null
var _spool_checked: bool = false
var _save_due: bool = false

## Most entries held before the oldest are dropped.
##
## Two hundred is several rounds' worth on a full server and a few tens of kilobytes.
var queue_limit: int = 200

## Most entries in one request.
##
## Matched to what the backbone's schema caps a submission at. Sending more means a
## 400 for the whole batch, which loses results that were individually fine.
var batch_limit: int = 50

## Diagnostics.
var sent: int = 0
var dropped: int = 0
var failures: int = 0
var refused: int = 0
var last_error: String = ""


static func with_client(p_client: Object) -> GSLeaderboardReporter:
	var reporter := GSLeaderboardReporter.new()
	reporter.client = p_client
	return reporter


func is_available() -> bool:
	return client != null and client.has_method("post_integration")


## Queues an entry for the next flush.
##
## [b]Queued rather than sent, always.[/b] Even when the backbone is reachable and the
## queue is empty: a caller that sometimes blocks on a round trip and sometimes does
## not is one whose timing depends on the network, and the place this is called from
## is the end of a run.
# hot-script: rules runs on a stored record: load, save or query. Per-tick work here: WRITE IT IN RUST.
func queue_entry(
	board: GSLeaderboardDef, entry: GSLeaderboardEntry
) -> void:
	if board == null or entry == null:
		return

	if not board.publish:
		# Publishing sends player names and scores off the server, so it is opt-in
		# per board. Silently dropping here rather than refusing: a board that is not
		# published is a normal configuration, not a mistake.
		return

	_attach_spool()

	# The backbone's shape, field for field — `LeaderboardSubmitInput` in
	# website-city's src/types/integration/leaderboard.ts. The kind travels as the
	# enum's NAME, because an integer means nothing to a site that has its own
	# enum, and the timestamp is camel-cased because that contract is. This once
	# sent `set_at` and an integer kind, and no test could see it: the two ends
	# had never met.
	_queue.append({
		"board": String(board.id),
		"scope": board.scope.duplicate(true),
		"kind": GSLeaderboardDef.kind_name(board.kind),
		"player": String(entry.player_id),
		"name": wire_name(entry.player_name),
		"value": entry.value,
		"meta": entry.meta,
		"setAt": entry.set_at,
		# Not a wire field: which request this entry must travel in. See flush().
		"_overwrite": board.running_total,
		# Not a wire field either: what flush() declares before the first entry.
		"_board": board,
	})

	_trim()
	_save_soon()


func _trim() -> void:
	while _queue.size() > queue_limit:
		# The OLDEST goes. On a leaderboard the newest results are the ones somebody
		# is waiting to see, and a queue that dropped the newest would report a
		# backlog nobody remembers while discarding the record just set.
		_pop(1)
		dropped += 1

		if dropped == 1 or dropped % 100 == 0:
			GSLog.warn(CHANNEL, "the report queue is full; dropping oldest", {  # perf-lint: allow alloc once per hundred lost
				"dropped": dropped, "limit": queue_limit
			})


func queued() -> int:
	_attach_spool()
	return _queue.size()


## Saves the entries not yet accepted, for the next start to send if this process is killed. It runs by itself
## after every change; call it when the process is about to end.
func save_pending() -> void:
	_save_due = false
	_attach_spool()
	if _spool == null:
		return
	var rows: Array[Dictionary] = []
	for held in _queue:
		var row := held.duplicate()
		row["_board"] = (held["_board"] as GSLeaderboardDef).to_dictionary()
		row.erase("_retried")
		rows.append(row)
	_spool.call("save", {} if rows.is_empty() else {"entries": rows})


## One save for all the changes of a frame.
func _save_soon() -> void:
	if _spool != null and not _save_due:
		_save_due = true
		save_pending.call_deferred()


## Takes over what killed processes left, the first time there is a client, which names whose it is. They go in
## front, being older. Resending is safe: the site keeps the best value, or sets the running total.
func _attach_spool() -> void:
	if _spool_checked or not is_available():
		return
	_spool_checked = true
	if not ResourceLoader.exists(SPOOL):
		return
	_spool = (load(SPOOL) as GDScript).call("for_client", "leaderboard", client)
	while _spool != null:
		var state: Dictionary = _spool.call("recover")  # perf-lint: allow untyped_array a decoded file
		if state.is_empty():
			return
		var left: Array[Dictionary] = []
		for row: Dictionary in state.get("entries", []):
			row["_board"] = GSLeaderboardDef.from_dictionary(row["_board"])
			left.append(row)
		GSLog.info(CHANNEL, "sending entries an ended process had not reported", {"entries": left.size()})
		_queue = left + _queue
		_trim()
		save_pending()


## Sends up to [member batch_limit] queued entries.
##
## [b]The batch is removed from the queue only after the request succeeds.[/b] Taken
## first and re-queued on failure is the obvious shape and is wrong under a second
## flush arriving while the first is in flight — the re-queue puts them back behind
## entries that are newer, and the ordering the backbone sees stops being the ordering
## they happened in.
##
## One request at a time: a call made while another is in flight waits for that one and
## returns its answer. Two at once would send the same entries and remove twice as many.
func flush() -> GSResult:
	if _posting != null and is_instance_valid(_posting):
		return await flush_ended

	_attach_spool()
	if _queue.is_empty():
		return GSResult.success(0)

	if not is_available():
		return GSResult.fail(
			GSError.CODE_STATE,
			"No backbone client; leaderboard reporting is off.",
			"assign GSLeaderboardReporter.client from gs-auth's GSBackboneClient"
		)

	# The site's `overwrite` is per request, so a batch is the run of queued entries
	# that agree about it, from the front. Taking the run rather than sorting the queue
	# keeps entries in the order they happened.
	var overwrite := bool(_queue[0].get("_overwrite", false))
	var count := 0
	var batch: Array = []

	var most := 1 if _solo > 0 else mini(_queue.size(), batch_limit)
	while count < most and bool(_queue[count].get("_overwrite", false)) == overwrite:
		var wire: Dictionary = (_queue[count] as Dictionary).duplicate()
		wire.erase("_overwrite")
		wire.erase("_board")
		wire.erase("_retried")
		batch.append(wire)
		count += 1

	var before := dropped
	_posting = client
	var result: Variant = await _declare(count, before)

	if (result as GSResult).ok:
		result = await client.call(
			"post_integration", SUBMIT_PATH, {"entries": batch, "overwrite": overwrite}
		)

	if not (result is GSResult):
		failures += 1
		last_error = "the backbone client returned something unexpected"
		return _ended(GSResult.fail(GSError.CODE_INTERNAL, last_error, str(result)))

	var typed: GSResult = result

	if not typed.ok:
		failures += 1
		last_error = typed.error.message

		if is_refusal(typed.error):
			return _ended(_refuse_batch(typed, count - (dropped - before)))

		# A 403 will not fix itself, so say which scope is missing rather than
		# retrying it every thirty seconds for ever.
		if typed.error.http_status == 403:
			GSLog.warn(
				CHANNEL,
				"the backbone refused the report; the integration may lack a scope",
				{"need": SCOPE_WRITE}
			)
		else:
			GSLog.debug(CHANNEL, "report failed; keeping the queue", {
				"why": last_error, "queued": _queue.size()
			})

		return _ended(typed)

	if _retries_unknown_board(typed.value, count - (dropped - before)):
		return _ended(GSResult.success(0))

	# A full queue may have dropped some of these meanwhile; the rest are still its front.
	_pop(count - (dropped - before))

	sent += count
	last_error = ""

	return _ended(GSResult.success(count))


## Removes the first [param count] queued entries.
func _pop(count: int) -> void:
	for _i in count:
		_queue.pop_front()
	_solo = maxi(_solo - maxi(count, 0), 0)
	_save_soon()


## The site refused a whole request over something in it, and would again. Its first [param held]
## entries go one at a time from here, so only the one at fault is lost.
func _refuse_batch(answer: GSResult, held: int) -> GSResult:
	if held > 1:
		_solo = held
		return GSResult.success(0)
	if held == 1:
		GSLog.error(CHANNEL, "the backbone refused an entry as invalid; dropping it", {  # perf-lint: allow alloc only when an entry is refused
			"board": _queue[0]["board"], "player": _queue[0]["player"], "why": answer.error.detail
		})
		_pop(1)
		dropped += 1
	return answer


## Whether the site judged the request itself wrong, so the same body fails for ever. A wrong clock
## or a reused nonce is also a 400, whose body says only "Unauthorized."; that one passes.
static func is_refusal(error: GSError) -> bool:
	if error.http_status == 400:
		return not error.detail.contains("Unauthorized.")
	return error.http_status == 413 or error.http_status == 422


## A name the site takes: trimmed, at most [constant NAME_LIMIT] long, never empty (which would refuse the whole batch).
static func wire_name(text: String) -> String:
	var out := text.strip_edges().left(NAME_LIMIT)
	while out.to_utf16_buffer().size() > NAME_LIMIT * 2:
		out = out.left(-1)
	out = out.strip_edges()
	return out if out != "" else "Player"


## True when a submit answer refused an entry because its board was never declared.
static func unknown_board(reply: Variant) -> bool:
	for why in refusals(reply):
		if why.contains("no such board"):
			return true
	return false


## What an answer says the site would not take, or nothing.
static func refusals(reply: Variant) -> PackedStringArray:
	if reply is Dictionary and reply.has("refused"):
		return PackedStringArray(reply["refused"])
	return PackedStringArray()


## Marks the first [param count] queued entries as retried. False if one already was:
## a board the site will not create must not hold the queue for ever.
func _retry_batch(count: int) -> bool:
	for i in count:
		if _queue[i].has("_retried"):
			return false
	for i in count:
		_queue[i]["_retried"] = true
	return count > 0


## The site does not have a board this run declared (the declaration was refused, or the
## board is gone there): keeps the first [param count] queued entries so the next flush
## declares again and resends them. Resubmitting is safe, the site keeps the best value or
## sets the running total. Otherwise counts what it refused: nothing here can mend that, so
## those leave the queue, but never silently.
func _retries_unknown_board(reply: Variant, count: int) -> bool:
	if unknown_board(reply) and _retry_batch(count):
		_declared.clear()
		GSLog.warn(CHANNEL, "the backbone lacks a board; declaring again", reply)
		return true

	var list := refusals(reply)
	if not list.is_empty():
		refused += list.size()
		GSLog.warn(CHANNEL, "the backbone refused entries", reply)
	return false


func _ended(result: GSResult) -> GSResult:
	_posting = null
	flush_ended.emit(result)
	return result


## Declares the boards of the first [param count] queued entries the backbone has not heard of.
## [param before] is [member dropped] as it was when they were counted.
##
## A scoped board is its own board there, and an entry for one it was never told about is
## refused. Scopes exist only once something is submitted, so no game can declare them at boot.
func _declare(count: int, before: int) -> GSResult:
	var answer := GSResult.success(null)
	# A refused board stays undeclared; this keeps it to one request per pass.
	_asked.clear()
	for i in count:
		# The queue may have lost its front while a request was in flight.
		var at := i - (dropped - before)
		if at < 0:
			continue
		var board: GSLeaderboardDef = _queue[at]["_board"]
		if answer.ok and not _declared.has(board.key()) and not _asked.has(board.key()):
			_asked[board.key()] = true
			answer = await define(board)
	return answer


## Sends every queued entry, a batch at a time.
##
## Cannot spin: a pass removes an entry, or marks a batch to be sent again once. An entry the
## site refuses for good is dropped and the rest still go; any other failure stops.
func flush_all() -> GSResult:
	var total := 0
	var lost: GSResult = null

	_attach_spool()
	while not _queue.is_empty():
		var flushed := await flush()

		if not flushed.ok:
			if not is_refusal(flushed.error):
				return flushed
			lost = flushed
			continue

		total += int(flushed.value)

	return lost if lost != null else GSResult.success(total)


## Declares a board to the backbone, so a site can render it before anybody has
## scored.
##
## [b]Separate from submitting, and worth the extra call.[/b] A board's name,
## ordering and units are editorial and change without any entry changing; deriving
## them from the first submission means a site cannot show an empty board at all, and
## renaming one means waiting for somebody to play.
func define(board: GSLeaderboardDef) -> GSResult:
	if not is_available():
		return GSResult.fail(
			GSError.CODE_STATE, "No backbone client."
		)

	if not board.publish:
		return GSResult.fail(
			GSError.CODE_FORBIDDEN,
			"That board is not published.",
			String(board.id)
		)

	var result: Variant = await client.call(
		"post_integration", DEFINE_PATH, {"boards": [wire_definition(board)]}
	)

	# A 200 can still refuse the board (the game's board ceiling); ask again next time.
	if result is GSResult and (result as GSResult).ok and refusals((result as GSResult).value).is_empty():
		_declared[board.key()] = true

	return result if result is GSResult else GSResult.fail(
		GSError.CODE_INTERNAL,
		"The backbone client returned something unexpected.",
		str(result)
	)


func describe() -> Dictionary:
	return {
		"available": is_available(),
		"queued": _queue.size(),
		"sent": sent,
		"dropped": dropped,
		"failures": failures,
		"refused": refused,
		"last_error": last_error,
	}


## A board as the backbone's `LeaderboardDefineInput` names it: `key`, not `id`,
## and the kind by name. `to_dictionary()` is this addon's own file format and is
## not the wire.
static func wire_definition(board: GSLeaderboardDef) -> Dictionary:
	return {
		"key": String(board.id),
		"scope": board.scope.duplicate(true),
		"name": board.display_name,
		"description": board.description,
		"kind": GSLeaderboardDef.kind_name(board.kind),
		"decimals": board.decimals,
		"unit": board.unit,
		"visible": board.visible,
	}
