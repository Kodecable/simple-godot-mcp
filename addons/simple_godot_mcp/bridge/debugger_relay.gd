extends EditorDebuggerPlugin
## Editor-side relay between the MCP tools and the running game
## (via the debugger connection the editor already owns).
##
## - Answers `_has_capture("godotmcp")` so the editor routes `godotmcp:*`
##   messages from the game to us.
## - `send_to_game()` relays a command through the active debugger session.
## - Emits game lifecycle events (started/stopped/paused/crashed) and captured
##   console lines for the runtime bridge to buffer.
##
## Lifecycle signals pattern lifted from godot-mcp-bridge's debugger_watch.gd.

signal reply_received(payload: Dictionary)
signal game_event(event: String, data: Dictionary)
signal game_log(level: String, message: String)

const CAPTURE_PREFIX := "godotmcp"

var _session_ids: Array = []
var _active_session_id := -1
var _relay_seq := 0
## True once the game's runtime autoload announced itself with godotmcp:hello.
## The debugger session itself connects EARLY in game boot — before autoloads
## register their capture — so a command sent on `game_started` alone is
## silently dropped by the game ("Unknown message..."). Only hello proves the
## capture is live and commands will be received.
var runtime_ready := false


func _has_capture(prefix: String) -> bool:
	return prefix == CAPTURE_PREFIX


func _capture(message: String, data: Array, session_id: int) -> bool:
	# The editor passes the FULL message including the "godotmcp:" prefix (the
	# game side strips it, the editor side does not — EditorDebuggerNode::
	# plugins_capture calls capture() with the raw string).
	if message.begins_with(CAPTURE_PREFIX + ":"):
		message = message.substr(CAPTURE_PREFIX.length() + 1)
	if message == "reply":
		var parsed = _parse_first(data)
		if typeof(parsed) == TYPE_DICTIONARY:
			reply_received.emit(parsed)
			return true
		return false
	if message == "log":
		var log_payload = _parse_first(data)
		if typeof(log_payload) == TYPE_DICTIONARY:
			game_log.emit(String(log_payload.get("level", "info")), String(log_payload.get("message", "")))
			return true
		return false
	if message == "hello":
		var hello_payload = _parse_first(data)
		if typeof(hello_payload) == TYPE_DICTIONARY:
			runtime_ready = true
			game_event.emit("game_hello", hello_payload)
			return true
		return false
	return false


func _setup_session(session_id: int) -> void:
	_session_ids.append(session_id)
	var session := get_session(session_id)
	if session == null:
		return
	session.started.connect(func() -> void:
		_active_session_id = session_id
		game_event.emit("game_started", {})
	)
	session.stopped.connect(func() -> void:
		if _active_session_id == session_id:
			_active_session_id = -1
		runtime_ready = false
		game_event.emit("game_stopped", {})
	)
	session.breaked.connect(func(can_debug: bool) -> void:
		game_event.emit("game_paused" if can_debug else "game_crashed", { "can_debug": can_debug })
	)
	session.continued.connect(func() -> void:
		game_event.emit("game_resumed", {})
	)


func _breakpoints_cleared_in_tree() -> void:
	pass


## Send a command to the running game. Returns {ok, relay_id} — the game's
## reply arrives as `reply_received` carrying the same id, or false on no session.
func send_to_game(op: String, args: Dictionary) -> Dictionary:
	if _active_session_id < 0:
		return { "ok": false, "error": "no running game with an active debugger session" }
	var session := get_session(_active_session_id)
	if session == null:
		return { "ok": false, "error": "debugger session lost" }
	_relay_seq += 1
	var payload := { "id": _relay_seq, "op": op, "args": args }
	session.send_message("%s:cmd" % CAPTURE_PREFIX, [JSON.stringify(payload)])
	return { "ok": true, "relay_id": _relay_seq }


static func _parse_first(data: Array):
	if data.is_empty():
		return null
	return JSON.parse_string(String(data[0]))
