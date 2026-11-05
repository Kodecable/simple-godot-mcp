extends Node
## Game-side runtime bridge (autoload "SimpleGodotMcpRuntime").
##
## Runs INSIDE the game process when the game is launched from the editor.
## Rides the debugger connection the editor already opened with the game:
##  - receives commands as `godotmcp:cmd` messages (registered EngineDebugger
##    capture; no sockets, no ports)
##  - answers with `godotmcp:reply` messages
##  - pushes captured console output as `godotmcp:log` messages
## Large payloads (screenshots) are written to a file (capture_files.gd: under
## the project's .godot/ by default); only the path travels over the debugger
## connection.
##
## Dismantled and rewritten from godot-breakpoint-mcp's runtime_bridge.gd
## (socket transport → debugger-channel relay, log capture via the same
## runtime-compiled Logger subclass pattern, Godot 4.5+).

signal command_received(payload: Dictionary)

const CaptureFiles := preload("res://addons/simple_godot_mcp/bridge/capture_files.gd")
const CAPTURE_PREFIX := "godotmcp"
const MAX_LOG_LINES := 800

## Runtime-compiled Logger subclass source (Godot 4.5+). Kept as a string so
## `extends Logger` is only ever compiled where the class exists.
const _LOG_CAPTURE_SRC := """extends Logger
var sink: Callable
func _log_message(message: String, error: bool) -> void:
	if sink.is_valid():
		sink.call("error" if error else "info", message)
func _log_error(_function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, _script_backtraces: Array) -> void:
	if sink.is_valid():
		var lvl := "warning" if error_type == 1 else "error"
		var detail := rationale if rationale != "" else code
		sink.call(lvl, "%s (%s:%d)" % [detail, file, line])
"""

var _log_capture = null
var _in_capture := false
var logs: Array = []
var _cmd_seq := 0


func _ready() -> void:
	if not EngineDebugger.is_active():
		# Launched without debugging (e.g. --disable-debugger or exported
		# build): no channel, stay inert. godot_status reports this.
		return
	EngineDebugger.register_message_capture(CAPTURE_PREFIX, Callable(self, "_on_debugger_message"))
	_install_log_capture()
	_send_raw("hello", { "version": Engine.get_version_info().get("string", "") })


func _exit_tree() -> void:
	if EngineDebugger.is_active():
		EngineDebugger.unregister_message_capture(CAPTURE_PREFIX)
	if _log_capture != null and OS.has_method("remove_logger"):
		OS.call("remove_logger", _log_capture)
		_log_capture = null


# ---- Channel ----------------------------------------------------------------


func _on_debugger_message(message: String, data: Array) -> bool:
	if message != "cmd":
		return false
	var parsed = JSON.parse_string(String(data[0]) if data.size() > 0 else "")
	if typeof(parsed) != TYPE_DICTIONARY:
		_reply(-1, false, { "error": "invalid command payload" })
		return true
	command_received.emit(parsed)
	var payload: Dictionary = parsed
	var op := String(payload.get("op", ""))
	var args: Dictionary = payload.get("args", {})
	var id := int(payload.get("id", -1))
	match op:
		"runtime.screenshot":
			_run_screenshot(id, args)
		"runtime.input":
			_run_input(id, args)
		"runtime.inspect":
			_run_inspect(id, args)
		_:
			_reply(id, false, { "error": "unknown op: %s" % op })
	return true


func _send_raw(kind: String, payload: Dictionary) -> void:
	if not EngineDebugger.is_active():
		return
	EngineDebugger.send_message("%s:%s" % [CAPTURE_PREFIX, kind], [JSON.stringify(_sanitize(payload))])


func _reply(id: int, ok: bool, result: Dictionary) -> void:
	_send_raw("reply", { "id": id, "ok": ok, "result": result })


## EngineDebugger messages serialize Variants; drop anything non-JSONable.
func _sanitize(value: Variant) -> Variant:
	match typeof(value):
		TYPE_DICTIONARY:
			var dict: Dictionary = value
			var out := {}
			for key in dict.keys():
				out[key] = _sanitize(dict[key])
			return out
		TYPE_ARRAY:
			var arr: Array = value
			var out_arr := []
			for item in arr:
				out_arr.append(_sanitize(item))
			return out_arr
		TYPE_VECTOR2, TYPE_VECTOR2I, TYPE_RECT2, TYPE_RECT2I:
			var v2: Variant = value
			return [v2.x, v2.y]
		TYPE_VECTOR3, TYPE_VECTOR3I:
			var v3: Variant = value
			return [v3.x, v3.y, v3.z]
		TYPE_VECTOR4:
			var v4: Variant = value
			return [v4.x, v4.y, v4.z, v4.w]
		TYPE_COLOR:
			var c: Color = value
			return "#%02x%02x%02x%02x" % [int(c.r8), int(c.g8), int(c.b8), int(c.a8)]
		TYPE_NODE_PATH, TYPE_STRING_NAME:
			return String(value)
		TYPE_OBJECT:
			var obj: Object = value
			if obj is Resource:
				var res: Resource = obj
				return res.resource_path if not res.resource_path.is_empty() else str(res)
			if obj is Node:
				var n: Node = obj
				return str(n)
			return null
		TYPE_FLOAT, TYPE_INT, TYPE_STRING, TYPE_BOOL, TYPE_NIL:
			return value
		_:
			return str(value)


# ---- Log capture ------------------------------------------------------------


func _install_log_capture() -> void:
	if _log_capture != null:
		return
	if not ClassDB.class_exists("Logger") or not ClassDB.class_has_method("OS", "add_logger"):
		return
	var src := GDScript.new()
	src.source_code = _LOG_CAPTURE_SRC
	if src.reload() != OK:
		return
	var inst = src.new()
	inst.set("sink", Callable(self, "_on_captured_log"))
	OS.call("add_logger", inst)
	_log_capture = inst


func _on_captured_log(level: String, message: String) -> void:
	if _in_capture:
		return
	_in_capture = true
	var line := message.strip_edges()
	logs.append({ "level": level, "message": line })
	if logs.size() > MAX_LOG_LINES:
		logs.pop_front()
	if not line.is_empty():
		_send_raw("log", { "level": level, "message": line })
	_in_capture = false


# ---- Ops ----------------------------------------------------------------------


func _run_screenshot(id: int, args: Dictionary) -> void:
	var path := ""
	var wanted := String(args.get("path", ""))
	if wanted.is_empty():
		path = CaptureFiles.default_path(String(args.get("name", "")))
	else:
		var resolved := CaptureFiles.resolve(wanted)
		if resolved.has("error"):
			_reply(id, false, resolved)
			return
		path = resolved["path"]
	await RenderingServer.frame_post_draw
	var image := get_viewport().get_texture().get_image()
	var err := image.save_png(path)
	if err != OK:
		_reply(id, false, { "error": "save_png failed (%d)" % err })
		return
	_reply(id, true, { "path": path, "size": image.get_size() })


func _run_input(id: int, args: Dictionary) -> void:
	var events: Array = args.get("events", [])
	for event_variant in events:
		var event: Dictionary = event_variant
		if String(event.get("type", "")) == "text":
			# Typed text: one press/release pair per character, carrying `unicode`.
			# Text controls (LineEdit/TextEdit) insert from `unicode`, not keycode.
			for ch in String(event.get("text", "")):
				for pressed in [true, false]:
					var key := InputEventKey.new()
					key.unicode = ch.unicode_at(0)
					key.pressed = pressed
					Input.parse_input_event(key)
				await get_tree().process_frame
			continue
		var parsed := _parse_input_event(event)
		if parsed != null:
			Input.parse_input_event(parsed)
			await get_tree().process_frame
	var frames := maxi(1, int(args.get("frames_after", 1)))
	for i in range(frames):
		await get_tree().process_frame
	_reply(id, true, { "applied": events.size() })


func _parse_input_event(event: Dictionary) -> InputEvent:
	match String(event.get("type", "")):
		"key":
			var key := InputEventKey.new()
			var code := _key_code(String(event.get("key", "")))
			# Set BOTH: actions bound by keycode (e.g. ui_accept via KEY_SPACE)
			# only fire on `keycode`, while gameplay code often checks
			# physical_keycode. One field alone silently breaks the other style.
			key.keycode = code
			key.physical_keycode = code
			key.pressed = bool(event.get("pressed", true))
			return key
		"mouse_motion":
			var motion := InputEventMouseMotion.new()
			var pos: Array = event.get("position", [0, 0])
			motion.position = Vector2(float(pos[0]), float(pos[1]))
			return motion
		"mouse_button":
			var click := InputEventMouseButton.new()
			var idx := _mouse_button_index(String(event.get("button", "left")))
			click.button_index = idx
			click.pressed = bool(event.get("pressed", true))
			click.double_click = bool(event.get("double_click", false))
			if event.has("position"):
				var pos: Array = event.get("position", [0, 0])
				click.position = Vector2(float(pos[0]), float(pos[1]))
			return click
		"action":
			var action := InputEventAction.new()
			action.action = String(event.get("action", ""))
			action.strength = float(event.get("strength", 1.0)) if event.get("pressed", true) else 0.0
			action.pressed = bool(event.get("pressed", true))
			return action
	return null


func _key_code(key_name: String) -> Key:
	var code := OS.find_keycode_from_string(key_name.strip_edges().to_lower())
	return code if code != 0 else KEY_UNKNOWN


func _mouse_button_index(name: String) -> MouseButton:
	match name.strip_edges().to_lower():
		"left":
			return MOUSE_BUTTON_LEFT
		"right":
			return MOUSE_BUTTON_RIGHT
		"middle":
			return MOUSE_BUTTON_MIDDLE
	return MOUSE_BUTTON_LEFT


func _run_inspect(id: int, args: Dictionary) -> void:
	# get_tree().root is TYPED Window in Godot 4 — `:=` would infer Window and
	# then assigning any other node to `target` is a runtime type error that
	# pauses the game under the debugger. Anchor both to Node explicitly.
	var root: Node = get_tree().root
	if args.has("find"):
		var matches: Array = []
		_find_nodes(root, String(args.get("find", "")), matches, 200)
		_reply(id, true, { "matches": matches })
		return
	var target: Node = root
	var path := String(args.get("node", ""))
	if not path.is_empty() and path != ".":
		target = root.get_node_or_null(path)
		if target == null:
			_reply(id, false, { "error": "node not found: %s" % path })
			return
	var depth := int(args.get("depth", 4))
	if args.has("properties"):
		var names: Array = args.get("properties", [])
		var values := {}
		for prop_name in names:
			values[String(prop_name)] = _sanitize(target.get(String(prop_name)))
		_reply(id, true, { "node": path, "properties": values })
		return
	_reply(id, true, {
		"node": path,
		"tree": _serialize_runtime_tree(target, depth),
	})


func _find_nodes(node: Node, term: String, out: Array, cap: int) -> void:
	if out.size() >= cap:
		return
	if node.name.to_lower().contains(term.to_lower()):
		out.append({ "path": str(node.get_path()), "type": node.get_class() })
	for child in node.get_children():
		_find_nodes(child, term, out, cap)


func _serialize_runtime_tree(node: Node, depth: int) -> Dictionary:
	var out := {
		"name": node.name,
		"type": node.get_class(),
		"script": _script_name(node),
	}
	if depth <= 0:
		out["children"] = node.get_child_count()
		return out
	var children: Array = []
	for child in node.get_children():
		children.append(_serialize_runtime_tree(child, depth - 1))
	out["children"] = children
	return out


func _script_name(node: Node) -> String:
	var script = node.get_script()
	if script is GDScript:
		return script.resource_path if not script.resource_path.is_empty() else "inline_script"
	return ""


