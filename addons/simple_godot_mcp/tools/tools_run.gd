@tool
extends RefCounted
## Run-time tools (6): run/stop the game, read logs, screenshots, input
## injection, runtime inspection, script validation.
##
## - godot_run goes through the editor (like F5/F6) so its debugger
##   connection exists.
## - runtime.* ops are relayed through the editor↔game debugger connection to
##   the game's runtime autoload; large payloads (screenshots) come back as
##   file paths (under the project's .godot/ unless a path is given).
## - godot_validate talks LSP to the editor's built-in language server.

const S := preload("res://addons/simple_godot_mcp/tools/schema.gd")
const Result := preload("res://addons/simple_godot_mcp/mcp/result.gd")
const LspClient := preload("res://addons/simple_godot_mcp/clients/lsp_client.gd")

var _runtime  # runtime_bridge.gd
var _misc_ops
var _lsp


func _init(runtime, misc_ops, lsp) -> void:
	_runtime = runtime
	_misc_ops = misc_ops
	_lsp = lsp


func definitions() -> Array:
	var xy := S.vec(2, "[x, y]")
	return [
		{
			"name": "godot_run",
			"description": "Run or stop the game through the editor (like F5/F6) and report the resulting state. 'run' plays the main scene; 'run_scene' plays a specific/current scene. The game's stdout/errors arrive via godot_logs. To debug with breakpoints use godot_debug_set instead.",
			"inputSchema": S.object({
				"action": S.choice(["run", "run_scene", "stop", "status"]),
				"scene": S.string("res:// scene for run_scene"),
				"args": S.array(S.string(), "run / run_scene: command-line arguments for this run only, e.g. ['--story', '--new-save']. Passed after '--': the game reads them with OS.get_cmdline_user_args(). Replaces the project's 'Main Run Args' for this run only; no spaces or quotes inside an argument."),
			}, ["action"]),
			"handler": _run,
		},
		{
			"name": "godot_logs",
			"description": "Read the running game's output: print(), push_error/warning, and script errors, captured live while the game runs. Pass since_line to read only new lines (each result reports the total, i.e. the next line number).",
			"inputSchema": S.object({
				"since_line": S.number("Only lines after this index (from a previous call)"),
				"level": S.choice(["all", "warnings", "errors"], "Default 'all'"),
				"tail": S.number("Max lines returned. Default 100"),
			}),
			"handler": _logs,
		},
		{
			"name": "godot_screenshot",
			"description": "Capture the running game's viewport as PNG and see it. Use after input injection or scene changes to verify what the game actually shows.",
			"inputSchema": S.object({
				"name_hint": S.string("Optional filename hint (default location only)"),
				"path": S.string("Optional .png to write: res://, absolute, or relative to the project root; parent directories are created. Default: <project>/.godot/simple_godot_mcp/captures/ (newest 50 kept)"),
			}),
			"handler": _screenshot,
		},
		{
			"name": "godot_input_send",
			"description": "Inject input into the RUNNING game: key presses/releases, typed text (into the focused LineEdit/TextEdit; bypasses IME composition), mouse motion/clicks at viewport coordinates, and InputMap action strength. Combine with godot_screenshot to drive and verify gameplay.",
			"inputSchema": S.object({
				"events": S.array(S.object({
					"type": S.choice(["key", "text", "mouse_motion", "mouse_button", "action"]),
					"key": S.string("key: e.g. 'space', 'up', 'W'"),
					"text": S.string("text: characters to type, one frame per character (any Unicode, e.g. CJK)"),
					"pressed": S.boolean("key / mouse_button. Default true"),
					"position": xy,
					"button": S.string("mouse_button: 'left' | 'right' | 'middle'"),
					"double_click": S.boolean("mouse_button"),
					"action": S.string("action: InputMap action name"),
					"strength": S.number("action"),
				}, ["type"]), "Events injected in order, one per frame", 1),
				"frames_after": S.number("Frames to wait after the last event. Default 1"),
			}, ["events"]),
			"handler": _input,
		},
		{
			"name": "godot_runtime_inspect",
			"description": "Inspect the RUNNING game's scene tree and node properties (live values, not the saved scene). Read a subtree, specific properties of one node, or search nodes by name.",
			"inputSchema": S.object({
				"node": S.string("Node path from root. Default: root (whole tree, depth-limited)"),
				"depth": S.number("Default 4"),
				"properties": S.array(S.string(), "Property names to read from the target node"),
				"find": S.string("Substring: return matching node paths instead of a subtree"),
			}),
			"handler": _inspect,
		},
		{
			"name": "godot_validate",
			"description": "Check GDScript files for errors/warnings via the editor's language server. Validate after editing scripts. Returns parse errors, unknown symbols, and type issues with line numbers (1-based).",
			"inputSchema": S.object({
				"paths": S.array(S.string(), "res:// (or absolute) .gd paths to validate", 1),
			}, ["paths"]),
			"handler": _validate,
		},
	]


func _run(args: Dictionary) -> Dictionary:
	var action := str(args.get("action", ""))
	match action:
		"status":
			return Result.json({ "editor": _misc_ops.game_status(), "runtime": _runtime.state })
		"stop":
			_misc_ops.op_game({ "action": "stop" })
			var state: String = await _runtime.wait_for_state(["stopped", "crashed"], 10_000)
			return Result.report("stop requested; runtime=%s" % state, { "runtime": state })
		"run", "run_scene":
			var run_args: Array = args.get("args", [])
			var pushed := {}
			if not run_args.is_empty():
				pushed = _misc_ops.push_run_args(run_args)
				if pushed.has("error"):
					return Result.fail(str(pushed["error"]))
				# The editor's run dialog refreshes its copy on the deferred
				# settings_changed signal: playing in the same frame ignores the args.
				for i in range(2):
					await Engine.get_main_loop().process_frame
			var reply: Dictionary = _misc_ops.op_game({
				"action": "run",
				"mode": "scene" if action == "run_scene" else "main",
				"scene": args.get("scene", ""),
			})
			# The editor has built the command line by now: put the setting back.
			if pushed.has("previous"):
				_misc_ops.restore_run_args(pushed["previous"])
			if not bool(reply.get("ok", false)):
				return Result.fail(str(reply.get("error", "run failed")))
			var state: String = await _runtime.wait_for_state(["running", "paused", "crashed"], 15_000)
			var data := { "launched": true, "runtime": state }
			if not run_args.is_empty():
				data["args"] = run_args
			if state == "stopped":
				data["note"] = "game exited immediately — check godot_logs for errors"
			var breakpoints: Array = _misc_ops.editor_breakpoints()
			if not breakpoints.is_empty():
				data["editor_breakpoints"] = breakpoints
				data["note"] = "the editor holds breakpoints (left from earlier debug sessions or set by the human); the game %s. To resume: godot_debug_control continue (attaches the debugger automatically). To remove them: godot_debug_set action='clear'." % ("is paused at one now" if state == "paused" else "will pause when one is hit")
			return Result.json(data)
	return Result.fail("unknown action: %s" % action)


func _logs(args: Dictionary) -> Dictionary:
	var slice: Dictionary = _runtime.log_slice(int(args.get("since_line", 0)), int(args.get("tail", 100)))
	var wanted := str(args.get("level", "all"))
	var lines: Array = []
	for item in slice["lines"]:
		var entry: Dictionary = item["entry"]
		var level := str(entry["level"])
		if wanted == "errors" and level != "error":
			continue
		if wanted == "warnings" and level != "error" and level != "warning":
			continue
		lines.append("%d: [%s] %s" % [item["line"], level, entry["message"]])
	var data := { "lines": lines, "total": slice["total"] }
	if lines.is_empty() and _runtime.state == "stopped":
		data["note"] = "game is not running"
	return Result.json(data)


func _screenshot(args: Dictionary) -> Dictionary:
	var reply: Dictionary = await _runtime.call_game("runtime.screenshot", {
		"name": str(args.get("name_hint", "")),
		"path": str(args.get("path", "")),
	})
	if not bool(reply.get("ok", false)):
		return Result.fail(str(reply.get("error", "screenshot failed")))
	return Result.image_from_file(str(reply.get("path", "")), "Game screenshot: %s" % reply.get("path", ""))


func _input(args: Dictionary) -> Dictionary:
	return Result.from_op(await _runtime.call_game("runtime.input", {
		"events": args.get("events", []),
		"frames_after": args.get("frames_after", 1),
	}))


func _inspect(args: Dictionary) -> Dictionary:
	var payload := {}
	for key in ["node", "depth", "properties", "find"]:
		if args.has(key):
			payload[key] = args[key]
	return Result.from_op(await _runtime.call_game("runtime.inspect", payload))


func _validate(args: Dictionary) -> Dictionary:
	var project_root := ProjectSettings.globalize_path("res://").trim_suffix("/")
	var init_error: String = await _lsp.ensure_initialized(project_root)
	if init_error != "":
		return Result.fail("language server unreachable: %s" % init_error)
	var out := {}
	var error_count := 0
	for raw_path in args.get("paths", []):
		var abs_path := _to_abs(str(raw_path))
		if not FileAccess.file_exists(abs_path):
			out[raw_path] = [{ "severity": "error", "line": 0, "message": "cannot read %s" % abs_path }]
			error_count += 1
			continue
		var source := FileAccess.get_file_as_string(abs_path)
		var uri: String = LspClient.path_to_uri(abs_path)
		_lsp.open_document(uri, source)
		var diags: Array = await _lsp.wait_for_diagnostics(uri, 2_500)
		var entries: Array = []
		for d in diags:
			var severity := int(d.get("severity", 3))
			entries.append({
				"severity": "error" if severity == 1 else ("warning" if severity == 2 else "info"),
				"line": int(d["range"]["start"]["line"]) + 1,
				"message": str(d.get("message", "")).split("\n")[0],
			})
			if severity == 1:
				error_count += 1
		out[raw_path] = entries
	var summary := "%d file(s) checked" % out.size() if error_count == 0 else "%d error(s) in %d file(s)" % [error_count, out.size()]
	return Result.report(summary, out)


static func _to_abs(path: String) -> String:
	if path.begins_with("res://"):
		return ProjectSettings.globalize_path(path)
	return path
