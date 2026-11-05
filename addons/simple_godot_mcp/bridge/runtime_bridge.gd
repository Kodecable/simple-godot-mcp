@tool
extends Node
## Editor-side view of the running game: lifecycle state, captured console
## output, and request/reply relay to the game's runtime autoload over the
## editor↔game debugger connection (see debugger_relay.gd).

const MAX_LOG_LINES := 1000
const READY_TIMEOUT_MS := 15_000
const REPLY_TIMEOUT_MS := 25_000

var relay: EditorDebuggerPlugin
var state := "stopped"  # stopped | running | paused | crashed
var bridge_ready := false
var logs: Array = []  # {level, message, time}

var _replies: Dictionary = {}


func attach(p_relay: EditorDebuggerPlugin) -> void:
	relay = p_relay
	relay.reply_received.connect(_on_reply)
	relay.game_event.connect(_on_game_event)
	relay.game_log.connect(_on_game_log)


func _on_reply(payload: Dictionary) -> void:
	_replies[int(payload.get("id", -1))] = {
		"ok": bool(payload.get("ok", false)),
		"result": payload.get("result", {}),
	}


func _on_game_event(event: String, _data: Dictionary) -> void:
	match event:
		"game_started":
			state = "running"
			# A fresh run invalidates the previous run's buffer.
			logs.clear()
		"game_hello":
			bridge_ready = true
		"game_stopped":
			state = "stopped"
			bridge_ready = false
		"game_paused":
			state = "paused"
		"game_resumed":
			state = "running"
		"game_crashed":
			state = "crashed"


func _on_game_log(level: String, message: String) -> void:
	logs.append({ "level": level, "message": message, "time": Time.get_unix_time_from_system() })
	if logs.size() > MAX_LOG_LINES:
		logs = logs.slice(logs.size() - MAX_LOG_LINES)


## Lines from `since_line` on (at most `tail`), each with its absolute index.
func log_slice(since_line: int, tail: int) -> Dictionary:
	var start := maxi(since_line, logs.size() - tail)
	var lines: Array = []
	for i in range(maxi(start, 0), logs.size()):
		lines.append({ "line": i, "entry": logs[i] })
	return { "lines": lines, "total": logs.size() }


## Wait (bounded) until the game is in one of `states`; returns the final state.
func wait_for_state(states: Array, timeout_ms: int) -> String:
	var deadline := Time.get_ticks_msec() + timeout_ms
	while not states.has(state) and Time.get_ticks_msec() < deadline:
		await get_tree().process_frame
	return state


## Run a runtime.* op in the game. Returns {ok, ...result fields | error}.
func call_game(op: String, args: Dictionary) -> Dictionary:
	if relay == null:
		return { "ok": false, "error": "runtime bridge unavailable (debugger relay not attached)" }
	# Input injection and screenshots need a RUNNING game: while paused at a
	# breakpoint the engine's main loop is halted, so these would hang.
	# Inspect still works — the debugger's break loop keeps polling captures.
	if (op == "runtime.input" or op == "runtime.screenshot") and state == "paused":
		return { "ok": false, "error": "game is paused at a breakpoint — input injection and screenshots need it running; use godot_debug_control continue first (godot_runtime_inspect still works while paused)" }
	# The debugger session connects early in game boot, BEFORE autoloads
	# register the godotmcp capture; a command sent too early is dropped by the
	# game. Wait (bounded) for the autoload's hello announcing readiness.
	var ready_deadline := Time.get_ticks_msec() + READY_TIMEOUT_MS
	while not bool(relay.runtime_ready):
		if relay._active_session_id < 0:
			return { "ok": false, "error": "game stopped before the runtime bridge was ready (or no game is running)" }
		if Time.get_ticks_msec() > ready_deadline:
			return { "ok": false, "error": "game's runtime bridge never became ready (autoload SimpleGodotMcpRuntime missing, or the game was launched without debugging)" }
		await get_tree().process_frame
	var sent: Dictionary = relay.send_to_game(op, args)
	if not bool(sent.get("ok", false)):
		return sent
	var relay_id := int(sent.get("relay_id", -1))
	var deadline := Time.get_ticks_msec() + REPLY_TIMEOUT_MS
	while Time.get_ticks_msec() < deadline:
		if _replies.has(relay_id):
			var payload: Dictionary = _replies[relay_id]
			_replies.erase(relay_id)
			var inner: Dictionary = payload.get("result", {})
			return { "ok": bool(payload.get("ok", false)) }.merged(inner)
		await get_tree().process_frame
	return { "ok": false, "error": "runtime reply timed out (is the game still running?)" }
