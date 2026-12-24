@tool
extends RefCounted
## Debugging tools (4), talking DAP to the editor's built-in Debug Adapter.
##
## Typical loop: godot_debug_set (breakpoints + launch) → game stops →
## godot_debug_state (stack/variables) → godot_debug_eval →
## godot_debug_control (step/continue) → repeat. The game must be launched
## THROUGH godot_debug_set ("launch"); a game started by godot_run is not
## attached.

const S := preload("res://addons/simple_godot_mcp/tools/schema.gd")
const Result := preload("res://addons/simple_godot_mcp/mcp/result.gd")

const NO_SESSION := "no debug session and no game running — start one with godot_debug_set action='launch' (or godot_run, then godot_debug_set action='attach')"

var _dap
var _runtime
var _misc_ops
var _before_launch: Callable


func _init(dap, runtime, misc_ops, before_launch: Callable = Callable()) -> void:
	_dap = dap
	_runtime = runtime
	_misc_ops = misc_ops
	_before_launch = before_launch


func definitions() -> Array:
	return [
		{
			"name": "godot_debug_set",
			"description": "Configure and start debugging: set breakpoints (buffered before launch, applied during handshake) and/or launch the game under the debug adapter. 'attach' connects the debugger to a game that is ALREADY running (started by godot_run or by the human) so continue/step/state/eval work on it. 'clear' removes every breakpoint, including ones the editor kept from earlier sessions — breakpoints persist in the editor after a session ends and pause any game started from it. Breakpoints replace previous ones for the same file. 'status' also lists the editor's breakpoints.",
			"inputSchema": S.object({
				"action": S.choice(["launch", "attach", "set", "clear", "restart", "stop", "status"]),
				"breakpoints": S.array(S.object({
					"file": S.string("res:// or absolute .gd path"),
					"line": S.number("1-based line"),
					"condition": S.string("GDScript condition — Godot ignores it and halts always (unsupported capability), reported if used"),
				}, ["file", "line"])),
				"clear_existing": S.boolean("Drop all previous breakpoints first. Default false"),
				"scene": S.string("res:// scene to launch (launch only). Omit = main scene"),
				"stop_on_entry": S.boolean("Pause immediately at start (launch only)"),
			}, ["action"]),
			"handler": _debug_set,
		},
		{
			"name": "godot_debug_control",
			"description": "Control execution of a debugged game: continue, pause, step over/into/out, restart, or stop. Waits for the program to settle (next stop or termination) before answering. IMPORTANT — how pause works: a manual pause freezes the engine loop wherever it happens to be executing, which is almost always inside engine C++ code, so while manually paused the GDScript call stack is usually EMPTY — godot_debug_state/eval have no frames or locals to read until you continue. To inspect frames/locals, stop with BREAKPOINTS (godot_debug_set) instead; pause is for freezing the game to read live state via godot_runtime_inspect (which still works while paused).",
			"inputSchema": S.object({
				"action": S.choice(["continue", "pause", "step_over", "step_in", "step_out", "restart", "stop"]),
				"wait_ms": S.number("Settle timeout. Default 15000"),
			}, ["action"]),
			"handler": _debug_control,
		},
		{
			"name": "godot_debug_state",
			"description": "Read where the debugged game stopped and what everything holds: call stack, the selected frame's scopes and variables, and persistent watch expressions (evaluated fresh at every call, they survive stepping). Add/remove watches here too.",
			"inputSchema": S.object({
				"frame": S.number("Stack frame index. Default 0 (innermost)"),
				"watch_add": S.array(S.string()),
				"watch_remove": S.array(S.string()),
				"include": S.array(S.choice(["stack", "variables", "watches"]), "Default: all three"),
			}),
			"handler": _debug_state,
		},
		{
			"name": "godot_debug_eval",
			"description": "Evaluate a GDScript expression in the context of the current stopped frame (locals, members, singletons all visible). Adapter quirks to code around: '$Node' shorthand is NOT supported — use get_node(\"Node\"); Array/NodePath/StringName results render as <null> — wrap them in str(...) to read the value. For repeated checks across steps add a watch via godot_debug_state instead.",
			"inputSchema": S.object({
				"expression": S.string(),
				"frame": S.number("Stack frame index. Default 0"),
			}, ["expression"]),
			"handler": _debug_eval,
		},
	]


static func _to_abs(path: String) -> String:
	if path.begins_with("res://"):
		return ProjectSettings.globalize_path(path)
	return path


## The editor's "res://file.gd:12" breakpoint entries as {absolute path: [lines]}.
func _editor_breakpoint_lines(entries: Array) -> Dictionary:
	var by_file := {}
	for entry in entries:
		var text := str(entry)
		var split := text.rfind(":")
		if split <= text.find("://") + 2:
			continue
		var abs_path := _to_abs(text.substr(0, split))
		if not by_file.has(abs_path):
			by_file[abs_path] = []
		by_file[abs_path].append(int(text.substr(split + 1)))
	return by_file


## Make sure the debugger is attached to something. A game started by
## godot_run / F5 has no session of ours but may well be stopped at a
## breakpoint, so attach to it. Returns {} when a session exists afterwards,
## else an error result.
func _ensure_session(no_session_message: String) -> Dictionary:
	if _dap.has_session():
		return {}
	if _runtime.state == "stopped":
		return Result.fail(no_session_message)
	# Attaching re-initializes the adapter, which wipes the editor's
	# breakpoints: adopt them first so they survive.
	_dap.adopt_editor_breakpoints(_editor_breakpoint_lines(_misc_ops.editor_breakpoints()))
	var attached: Dictionary = await _dap.attach_session(_runtime.state == "paused")
	if not bool(attached.get("ok", false)):
		return _fail_reply(attached)
	return {}


## Attach the debugger to the game the editor is running.
func _attach(result: Dictionary) -> Dictionary:
	if _runtime.state == "stopped":
		return Result.fail("no game is running — start one with godot_run, or use action='launch'")
	_dap.adopt_editor_breakpoints(_editor_breakpoint_lines(_misc_ops.editor_breakpoints()))
	var attached: Dictionary = await _dap.attach_session(_runtime.state == "paused")
	if not bool(attached.get("ok", false)):
		return _fail_reply(attached)
	result["attached"] = true
	result["state"] = _dap.state
	return Result.report("debugger attached (%s)" % _dap.state, result)


func _fail_reply(reply: Dictionary) -> Dictionary:
	return Result.fail(str(reply.get("error", "debug request failed")))


func _debug_set(args: Dictionary) -> Dictionary:
	var action := str(args.get("action", ""))
	var result := {}
	if action == "status":
		return Result.json({
			"dap_session": _dap.has_session(),
			"dap_state": _dap.state,
			"watches": _dap.list_watches(),
			"editor_breakpoints": _misc_ops.editor_breakpoints(),
		})
	if bool(args.get("clear_existing", false)) or action == "clear":
		var before: Array = _misc_ops.editor_breakpoints()
		await _dap.clear_all_breakpoints(_editor_breakpoint_lines(before))
		var remaining: Array = _misc_ops.editor_breakpoints()
		result["cleared"] = before.size() - remaining.size() if remaining.size() <= before.size() else before.size()
		if not remaining.is_empty():
			result["still_set"] = remaining
		if action == "clear":
			return Result.json(result)
	if action == "attach":
		return await _attach(result)
	if action == "launch" and not bool(args.get("clear_existing", false)):
		# The adapter wipes the editor's breakpoints when a session starts;
		# keep the ones that exist (launch's own list below replaces a file's).
		_dap.adopt_editor_breakpoints(_editor_breakpoint_lines(_misc_ops.editor_breakpoints()))
	var breakpoints: Array = args.get("breakpoints", [])
	if not breakpoints.is_empty():
		# Group by file: DAP setBreakpoints replaces the whole file list.
		var by_file := {}
		for bp in breakpoints:
			var abs_path := _to_abs(str(bp["file"]))
			if not by_file.has(abs_path):
				by_file[abs_path] = { "lines": [], "conditions": [] }
			by_file[abs_path]["lines"].append(int(bp["line"]))
			by_file[abs_path]["conditions"].append(bp.get("condition", null))
		var set_results := {}
		for abs_path in by_file.keys():
			var entry: Dictionary = by_file[abs_path]
			var reply: Dictionary = await _dap.set_breakpoints(abs_path, entry["lines"], entry["conditions"])
			if not bool(reply.get("ok", false)):
				return _fail_reply(reply)
			set_results[abs_path] = reply.get("body", {})
		result["breakpoints"] = set_results
	match action:
		"set":
			var dropped: Array = _dap.dropped_modifiers()
			var summary := "breakpoints set"
			if not dropped.is_empty():
				summary += "; adapter dropped modifiers: %s" % ", ".join(PackedStringArray(dropped))
			return Result.report(summary, result)
		"launch":
			if _before_launch.is_valid():
				_before_launch.call()
			var launch_args := { "project": ProjectSettings.globalize_path("res://").trim_suffix("/") }
			if str(args.get("scene", "")) != "":
				launch_args["scene"] = args["scene"]
			var started: Dictionary = await _dap.start_session("launch", launch_args, 10_000 if bool(args.get("stop_on_entry", false)) else 0)
			if not bool(started.get("ok", false)):
				return _fail_reply(started)
			result["launch"] = { "initialized_seen": started["initialized_seen"], "entry_stop_seen": started["entry_stop_seen"], "state": _dap.state }
			var dropped: Array = _dap.dropped_modifiers()
			if not dropped.is_empty():
				result["dropped_modifiers"] = dropped
			if not bool(started["initialized_seen"]):
				result["warning"] = "adapter did not emit initialized; breakpoints may not bind"
			return Result.report("debug session %s" % _dap.state, result)
		"restart":
			if _before_launch.is_valid():
				_before_launch.call()
			var restarted: Dictionary = await _dap.restart_session(15_000)
			if not bool(restarted.get("ok", false)):
				return _fail_reply(restarted)
			return Result.json(restarted.merged(result))
		"stop":
			await _dap.terminate_session()
			return Result.report("debug session terminated", result)
	return Result.fail("unknown action: %s" % action)


func _debug_control(args: Dictionary) -> Dictionary:
	var missing: Dictionary = await _ensure_session(NO_SESSION)
	if not missing.is_empty():
		return missing
	var wait_ms := int(args.get("wait_ms", 15_000))
	var action := str(args.get("action", ""))
	var reply: Dictionary
	match action:
		"continue":
			reply = await _dap.resume("continue", wait_ms)
		"pause":
			reply = await _dap.resume("pause", wait_ms)
		"step_over":
			reply = await _dap.resume("next", wait_ms)
		"step_in":
			reply = await _dap.resume("stepIn", wait_ms)
		"step_out":
			reply = await _dap.resume("stepOut", wait_ms)
			if bool(reply.get("ok", false)) and reply.get("state") == "running":
				return Result.fail("step_out did not settle — the calling frame is engine C++ (e.g. stepping out of _physics_process into the frame loop): there is no outer GDScript frame to stop in. Use step_over instead.")
		"restart":
			if _before_launch.is_valid():
				_before_launch.call()
			reply = await _dap.restart_session(wait_ms)
		"stop":
			await _dap.terminate_session()
			return Result.json({ "state": "terminated" })
		_:
			return Result.fail("unknown action: %s" % action)
	if not bool(reply.get("ok", false)):
		return _fail_reply(reply)
	var data := reply.duplicate()
	data.erase("ok")
	return Result.json(data)


func _debug_state(args: Dictionary) -> Dictionary:
	var missing: Dictionary = await _ensure_session(NO_SESSION)
	if not missing.is_empty():
		return missing
	if not _dap.is_stopped():
		return Result.json({ "state": _dap.state, "note": "program is not stopped — no frame to inspect; use godot_debug_control to pause or step" })
	_dap.add_watches(args.get("watch_add", []))
	_dap.remove_watches(args.get("watch_remove", []))
	var include: Array = args.get("include", ["stack", "variables", "watches"])
	var out := { "state": _dap.state, "reason": _dap.last_stopped_reason }

	var stack_reply: Dictionary = await _dap.request("stackTrace", { "threadId": _dap.thread_id(), "startFrame": 0, "levels": 20 })
	if not bool(stack_reply["ok"]):
		return _fail_reply(stack_reply)
	var frames: Array = stack_reply["body"].get("stackFrames", [])
	if include.has("stack"):
		var stack: Array = []
		for f in frames:
			stack.append({
				"id": f.get("id"),
				"function": f.get("name"),
				"line": f.get("line"),
				"file": (f.get("source", {}) as Dictionary).get("path") if typeof(f.get("source")) == TYPE_DICTIONARY else null,
			})
		out["stack"] = stack
	if frames.is_empty():
		out["note"] = "empty stack: the game stopped outside GDScript code — expected after a manual pause (the engine loop freezes wherever it is, usually in C++). To inspect frames/locals, stop with breakpoints (godot_debug_set) instead."
	var frame_index := clampi(int(args.get("frame", 0)), 0, maxi(frames.size() - 1, 0))
	var frame_id := -1
	if not frames.is_empty():
		var frame: Dictionary = frames[frame_index]
		frame_id = int(frame.get("id", -1))
		if include.has("variables"):
			var scopes_reply: Dictionary = await _dap.request("scopes", { "frameId": frame_id })
			var scopes := {}
			if bool(scopes_reply["ok"]):
				var scope_list: Array = scopes_reply["body"].get("scopes", [])
				for scope in scope_list.slice(0, 5):
					scopes[str(scope.get("name", "?"))] = await _scope_variables(int(scope.get("variablesReference", 0)), 40)
			out["frame"] = { "function": frame.get("name"), "line": frame.get("line") }
			out["scopes"] = scopes
	if include.has("watches"):
		out["watches"] = await _dap.evaluate_watches(frame_id)
	return Result.json(out)


func _scope_variables(reference: int, max_count: int) -> Variant:
	var reply: Dictionary = await _dap.request("variables", { "variablesReference": reference, "start": 0, "count": max_count })
	if not bool(reply["ok"]):
		return "unavailable: %s" % reply["error"]
	var vars: Array = []
	for v in (reply["body"].get("variables", []) as Array).slice(0, max_count):
		var value := str(v.get("value", ""))
		vars.append({
			"name": v.get("name"),
			"value": value.substr(0, 200) + ("…" if value.length() > 200 else ""),
			"type": v.get("type", ""),
		})
	return vars


func _debug_eval(args: Dictionary) -> Dictionary:
	var missing: Dictionary = await _ensure_session(NO_SESSION)
	if not missing.is_empty():
		return missing
	if not _dap.is_stopped():
		return Result.fail("program is not stopped — nothing to evaluate against")
	var stack_reply: Dictionary = await _dap.request("stackTrace", {
		"threadId": _dap.thread_id(),
		"startFrame": int(args.get("frame", 0)),
		"levels": 1,
	})
	if not bool(stack_reply["ok"]):
		return _fail_reply(stack_reply)
	var frames: Array = stack_reply["body"].get("stackFrames", [])
	var eval_args := { "expression": str(args.get("expression", "")), "context": "repl" }
	if not frames.is_empty():
		eval_args["frameId"] = frames[0].get("id")
	var reply: Dictionary = await _dap.request("evaluate", eval_args)
	if not bool(reply["ok"]):
		return _fail_reply(reply)
	return Result.json({ "value": reply["body"].get("result"), "type": reply["body"].get("type") })
