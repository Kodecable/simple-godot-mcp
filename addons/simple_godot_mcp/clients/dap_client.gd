@tool
extends "res://addons/simple_godot_mcp/clients/framed_client.gd"
## Minimal DAP client for Godot's built-in Debug Adapter.
##
## Runs the initialize → launch/attach → (breakpoints) → configurationDone
## handshake, tracks execution state from stopped/continued/terminated events,
## buffers breakpoints set before a session, and keeps persistent watch
## expressions that are re-evaluated at each stop.
##
## Semantics carried over from the Node client this replaces:
## - launch/attach is sent but NOT awaited inside the handshake (the adapter
##   resolves it only after configurationDone); a rejection is recorded.
## - resume-class commands snapshot the stop/terminated counters BEFORE
##   sending so a fast stop is never missed, then wait bounded for settle.
## - Godot advertises none of the breakpoint modifier capabilities and IGNORES
##   them (a "conditional" breakpoint halts unconditionally), so unsupported
##   modifiers are dropped at apply time and reported.

const REQUEST_TIMEOUT_MS := 20_000
const MODIFIER_CAPS := {
	"condition": "supportsConditionalBreakpoints",
	"hitCondition": "supportsHitConditionalBreakpoints",
	"logMessage": "supportsLogPoints",
}

var state := "disconnected"  # disconnected | initialized | running | stopped | terminated
var capabilities: Dictionary = {}
var last_stopped_thread := -1
var last_stopped_reason := ""

var _seq := 1
var _pending: Dictionary = {}  # seq -> {done, ok, body, error, command}
var _breakpoints: Dictionary = {}  # abs path -> {lines: Array, conditions: Array}
var _dropped_modifiers: Dictionary = {}
var _watches: Array = []
var _configured := false
var _session_started := false
var _last_start_mode := ""
var _last_start_args: Dictionary = {}
var _init_count := 0
var _stop_count := 0
var _term_count := 0


func _init() -> void:
	super()
	label = "DAP"
	unavailable_hint = "Is the editor's Debug Adapter enabled (Editor Settings → Network → Debug Adapter)?"
	message_received.connect(_on_message)
	connection_closed.connect(_on_closed)


func has_session() -> bool:
	return _session_started and state != "terminated" and state != "disconnected"


func is_stopped() -> bool:
	return state == "stopped"


func thread_id() -> int:
	return last_stopped_thread if last_stopped_thread >= 0 else 1


func dropped_modifiers() -> Array:
	return _dropped_modifiers.keys()


func list_watches() -> Array:
	return _watches.duplicate()


func add_watches(expressions: Array) -> void:
	for e in expressions:
		if str(e) != "" and not _watches.has(str(e)):
			_watches.append(str(e))


func remove_watches(expressions: Array) -> void:
	for e in expressions:
		_watches.erase(str(e))


# ---- Requests ------------------------------------------------------------------


## Send a request and wait for its response.
## Returns {ok: bool, body: Dictionary, error: String}.
func request(command: String, args: Dictionary = {}, timeout_ms: int = REQUEST_TIMEOUT_MS) -> Dictionary:
	var pending := await _send_request(command, args)
	return await _await_pending(pending, timeout_ms)


func _send_request(command: String, args: Dictionary) -> Dictionary:
	var pending := { "done": false, "ok": false, "body": {}, "error": "", "command": command }
	var err := await ensure_connected()
	if err != "":
		pending["done"] = true
		pending["error"] = err
		return pending
	var seq := _seq
	_seq += 1
	_pending[seq] = pending
	pending["seq"] = seq
	send_message({ "seq": seq, "type": "request", "command": command, "arguments": args })
	return pending


func _await_pending(pending: Dictionary, timeout_ms: int) -> Dictionary:
	var finished: bool = await wait_until(func() -> bool: return bool(pending["done"]), timeout_ms)
	if not finished:
		_pending.erase(pending.get("seq", -1))
		pending["done"] = true
		pending["error"] = "DAP '%s' timed out after %dms (no answer from the debug adapter)" % [pending["command"], timeout_ms]
	return pending


func _on_message(msg: Dictionary) -> void:
	var kind := str(msg.get("type", ""))
	if kind == "response":
		var req_seq := int(msg.get("request_seq", -1))
		if not _pending.has(req_seq):
			return
		var pending: Dictionary = _pending[req_seq]
		_pending.erase(req_seq)
		pending["done"] = true
		pending["ok"] = bool(msg.get("success", false))
		pending["body"] = msg.get("body", {}) if typeof(msg.get("body", {})) == TYPE_DICTIONARY else {}
		if not pending["ok"]:
			pending["error"] = str(msg.get("message", "DAP request failed"))
			# Godot puts the useful detail (e.g. clientPath/editorPath for
			# wrong_path) in body.error.variables.
			var detail: Variant = pending["body"].get("error", null)
			if typeof(detail) == TYPE_DICTIONARY and (detail as Dictionary).has("variables"):
				pending["error"] += " " + JSON.stringify((detail as Dictionary)["variables"])
	elif kind == "event":
		_on_event(str(msg.get("event", "")), msg.get("body", {}) if typeof(msg.get("body", {})) == TYPE_DICTIONARY else {})
	elif kind == "request":
		# Reverse request (e.g. runInTerminal): acknowledge so the adapter doesn't stall.
		send_message({ "seq": _seq, "type": "response", "request_seq": msg.get("seq"), "success": true, "command": msg.get("command") })
		_seq += 1


func _on_event(event: String, body: Dictionary) -> void:
	match event:
		"initialized":
			_init_count += 1
		"stopped":
			state = "stopped"
			last_stopped_thread = int(body.get("threadId", last_stopped_thread if last_stopped_thread >= 0 else 1))
			last_stopped_reason = str(body.get("reason", ""))
			_stop_count += 1
		"continued":
			state = "running"
		"terminated", "exited":
			state = "terminated"
			_term_count += 1


func _on_closed() -> void:
	state = "terminated"
	_configured = false
	_session_started = false
	_term_count += 1
	for seq in _pending.keys():
		var pending: Dictionary = _pending[seq]
		pending["done"] = true
		pending["error"] = "DAP connection closed. %s" % unavailable_hint
	_pending.clear()


# ---- Breakpoints ---------------------------------------------------------------


## Store breakpoints for a file; apply now when a session is configured,
## else buffer until the handshake.
func set_breakpoints(path: String, lines: Array, conditions: Array) -> Dictionary:
	_breakpoints[path] = { "lines": lines, "conditions": conditions }
	if _configured:
		return await _apply_breakpoints(path)
	return { "ok": true, "body": { "buffered": true, "path": path, "lines": lines } }


## Godot's adapter wipes the EDITOR's breakpoints on every `initialize`
## (unless the editor setting network/debug_adapter/sync_breakpoints is on).
## To keep breakpoints that exist in the editor across a launch/attach, adopt
## them into this client's list — they are re-applied right after initialize.
## `editor_lines` is {absolute path: [lines]}; files already in the list win.
func adopt_editor_breakpoints(editor_lines: Dictionary) -> void:
	for path in editor_lines.keys():
		if _breakpoints.has(path):
			continue
		var conditions: Array = []
		for _line in editor_lines[path]:
			conditions.append(null)
		_breakpoints[path] = { "lines": editor_lines[path], "conditions": conditions }


## Forget every breakpoint: the ones this client buffered AND any the editor
## still holds from earlier sessions (`editor_lines`: absolute path → lines).
##
## Breakpoints outlive debug sessions inside the editor, and the adapter can
## only remove breakpoints it knows about — its own list is reset when a
## session ends. So for editor-held ones we first (re-)set them through the
## adapter, which registers them, and then set the file's list to empty.
func clear_all_breakpoints(editor_lines: Dictionary = {}) -> void:
	var known := _breakpoints.keys()
	_breakpoints.clear()
	if known.is_empty() and editor_lines.is_empty():
		return
	if not has_session():
		# Needed before the adapter accepts breakpoint requests. As a side
		# effect it wipes the editor's breakpoints (see adopt_editor_breakpoints),
		# which is exactly what clearing wants; the set-then-empty pass below
		# covers editors where sync_breakpoints keeps them.
		var init_reply := await request("initialize", {
			"clientID": "simple-godot-mcp", "clientName": "simple-godot-mcp", "adapterID": "godot",
			"pathFormat": "path", "linesStartAt1": true, "columnsStartAt1": true,
		})
		if bool(init_reply["ok"]):
			capabilities = init_reply["body"]
	for path in editor_lines.keys():
		var entries: Array = []
		for line in editor_lines[path]:
			entries.append({ "line": int(line) })
		await request("setBreakpoints", { "source": { "path": path }, "breakpoints": entries })
	var paths := {}
	for path in known:
		paths[path] = true
	for path in editor_lines.keys():
		paths[path] = true
	for path in paths.keys():
		await request("setBreakpoints", { "source": { "path": path }, "breakpoints": [] })


func _apply_breakpoints(path: String) -> Dictionary:
	if not _breakpoints.has(path):
		return { "ok": true, "body": {} }
	var bp: Dictionary = _breakpoints[path]
	var conditions: Array = bp["conditions"]
	var has_condition := false
	for c in conditions:
		if c != null and str(c) != "":
			has_condition = true
	var drop_condition := false
	if has_condition and capabilities.get(MODIFIER_CAPS["condition"], false) != true:
		drop_condition = true
		_dropped_modifiers["condition"] = true
	var entries: Array = []
	var lines: Array = bp["lines"]
	for i in range(lines.size()):
		var entry := { "line": int(lines[i]) }
		if not drop_condition and i < conditions.size() and conditions[i] != null and str(conditions[i]) != "":
			entry["condition"] = str(conditions[i])
		entries.append(entry)
	return await request("setBreakpoints", { "source": { "path": path }, "breakpoints": entries })


# ---- Watches -------------------------------------------------------------------


## Evaluate every watch against a stopped frame; errors are per-entry.
func evaluate_watches(frame_id: int) -> Array:
	var results: Array = []
	for expression in _watches:
		var args := { "expression": expression, "context": "watch" }
		if frame_id >= 0:
			args["frameId"] = frame_id
		var reply := await request("evaluate", args, 10_000)
		if bool(reply["ok"]):
			results.append({
				"expression": expression,
				"value": str(reply["body"].get("result", "")),
				"type": str(reply["body"].get("type", "")),
				"error": null,
			})
		else:
			results.append({ "expression": expression, "value": "", "type": "", "error": reply["error"] })
	return results


# ---- Session lifecycle -----------------------------------------------------------


## Full handshake. Returns {ok, error?, initialized_seen, entry_stop_seen}.
func start_session(mode: String, args: Dictionary, entry_stop_wait_ms: int = 0) -> Dictionary:
	_last_start_mode = mode
	_last_start_args = args
	_session_started = false
	_dropped_modifiers.clear()

	var init_before := _init_count
	var stop_before := _stop_count
	var init_reply := await request("initialize", {
		"clientID": "simple-godot-mcp",
		"clientName": "simple-godot-mcp",
		"adapterID": "godot",
		"pathFormat": "path",
		"linesStartAt1": true,
		"columnsStartAt1": true,
		"supportsRunInTerminalRequest": false,
	})
	if not bool(init_reply["ok"]):
		return { "ok": false, "error": init_reply["error"] }
	capabilities = init_reply["body"]
	state = "initialized"

	# Send launch/attach but do not await it inside the handshake.
	var start_pending := await _send_request(mode, args)

	var initialized_seen: bool = await wait_until(func() -> bool: return _init_count > init_before, REQUEST_TIMEOUT_MS)
	for path in _breakpoints.keys():
		await _apply_breakpoints(path)
	await request("configurationDone", {})
	if bool(start_pending["done"]) and not bool(start_pending["ok"]):
		_session_started = false
		if state != "stopped":
			state = "terminated"
		return { "ok": false, "error": start_pending["error"] }
	_configured = true
	_session_started = true
	if state == "initialized":
		state = "running"
	if entry_stop_wait_ms > 0:
		await wait_until(func() -> bool: return _stop_count > stop_before, entry_stop_wait_ms)
	return { "ok": true, "initialized_seen": initialized_seen, "entry_stop_seen": state == "stopped" }


## Attach to the game the editor is already running (started by F5 / godot_run
## rather than launched through this client), so continue/step/stack/eval
## work on it. `paused` says the game is currently stopped at a breakpoint.
## Returns {ok, error?}.
func attach_session(paused: bool) -> Dictionary:
	var init_reply := await request("initialize", {
		"clientID": "simple-godot-mcp",
		"clientName": "simple-godot-mcp",
		"adapterID": "godot",
		"pathFormat": "path",
		"linesStartAt1": true,
		"columnsStartAt1": true,
		"supportsRunInTerminalRequest": false,
	})
	if not bool(init_reply["ok"]):
		return { "ok": false, "error": init_reply["error"] }
	capabilities = init_reply["body"]
	var reply := await request("attach", {})
	if not bool(reply["ok"]):
		return { "ok": false, "error": reply["error"] }
	for path in _breakpoints.keys():
		await _apply_breakpoints(path)
	await request("configurationDone", {})
	_last_start_mode = "attach"
	_last_start_args = {}
	_configured = true
	_session_started = true
	state = "stopped" if paused else "running"
	last_stopped_reason = "breakpoint" if paused else ""
	return { "ok": true }


## continue / next / stepIn / stepOut / pause, then wait bounded for the
## program to settle (stopped or terminated). Returns {ok, state, reason, error?}.
func resume(command: String, wait_ms: int) -> Dictionary:
	var stop_before := _stop_count
	var term_before := _term_count
	state = "running"
	var reply := await request(command, { "threadId": thread_id() })
	if not bool(reply["ok"]):
		return { "ok": false, "error": reply["error"], "state": state }
	await wait_until(func() -> bool: return _stop_count > stop_before or _term_count > term_before, wait_ms)
	return { "ok": true, "state": state, "reason": last_stopped_reason if state == "stopped" else "" }


func terminate_session() -> void:
	await request("terminate", {})


## Single DAP restart when supported, else terminate + relaunch.
func restart_session(wait_ms: int) -> Dictionary:
	if _last_start_mode == "":
		return { "ok": false, "error": "no debug session to restart; launch one first" }
	if capabilities.get("supportsRestartRequest", false) == true:
		var stop_before := _stop_count
		var term_before := _term_count
		state = "running"
		var reply := await request("restart", { "arguments": _last_start_args })
		if not bool(reply["ok"]):
			return { "ok": false, "error": reply["error"] }
		await wait_until(func() -> bool: return _stop_count > stop_before or _term_count > term_before, wait_ms)
		return { "ok": true, "method": "restart", "state": state, "reason": last_stopped_reason }
	await request("terminate", {})
	var started := await start_session(_last_start_mode, _last_start_args)
	if not bool(started["ok"]):
		return started
	return { "ok": true, "method": "relaunch", "state": state, "reason": last_stopped_reason }


func reset() -> void:
	close_connection()
	state = "disconnected"
	_configured = false
	_session_started = false
