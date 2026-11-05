@tool
extends RefCounted
## Non-scene ops, executed in the editor process by the Simple Godot MCP plugin.
##
##   resource.manage   — create/load/set/duplicate .tres resources
##   project.settings  — get/list/set keys, main scene, autoloads, input map
##   game.run/stop/status — editor play controls (F5/F6/stop)
##   env.status        — editor/project/game snapshot
##   env.classdb       — engine class/method/property/signal queries + search
##   env.editor_info   — recent human activity / selection / open scenes
##
## The activity ring mirrors godot-mcp-bridge's activity feed, trimmed to the
## events that tell an agent what the human just did.

const ValueCoerce := preload("res://addons/simple_godot_mcp/bridge/value_coerce.gd")

const MAX_ACTIVITY := 120

var _activity: Array = []


func setup_activity() -> void:
	# Wired by the plugin at startup (signals on EditorInterface/plug).
	EditorInterface.get_resource_filesystem().filesystem_changed.connect(
		func() -> void: _record("filesystem_changed", {}))
	var selection := EditorInterface.get_selection()
	if selection != null:
		selection.selection_changed.connect(func() -> void:
			var nodes: Array = selection.get_selected_nodes()
			if nodes.is_empty():
				return
			_record("selection_changed", { "nodes": nodes.map(func(n: Node): return String(n.name)) }))


func record_human_event(kind: String, detail: Dictionary) -> void:
	_record(kind, detail)


func _record(kind: String, detail: Dictionary) -> void:
	_activity.append({
		"time": Time.get_ticks_msec(),
		"kind": kind,
		"detail": detail,
	})
	if _activity.size() > MAX_ACTIVITY:
		_activity.pop_front()


# ---- Resources ---------------------------------------------------------------


func op_resource(args: Dictionary) -> Dictionary:
	var action := String(args.get("action", ""))
	var path := String(args.get("path", ""))
	if path.is_empty() or not path.begins_with("res://"):
		return { "ok": false, "error": "path must be res://, got: %s" % path }

	match action:
		"create":
			var type := String(args.get("type", ""))
			if not ClassDB.can_instantiate(type):
				return { "ok": false, "error": "cannot instantiate class: %s" % type }
			var res: Resource = ClassDB.instantiate(type)
			var applied := _apply_resource_properties(res, args.get("properties", {}))
			if applied.has("unknown_properties"):
				return { "ok": false, "error": "unknown properties on %s; nothing was saved" % type }.merged(applied)
			DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir()))
			var err := ResourceSaver.save(res, path)
			if err != OK:
				return { "ok": false, "error": "ResourceSaver.save failed (%d)" % err }
			return { "ok": true, "created": path, "type": type }.merged(applied)
		"load":
			if not ResourceLoader.exists(path):
				return { "ok": false, "error": "resource not found: %s" % path }
			var res: Resource = load(path)
			return { "ok": true, "path": path, "type": res.get_class(), "properties": _resource_properties(res) }
		"set":
			if not ResourceLoader.exists(path):
				return { "ok": false, "error": "resource not found: %s" % path }
			var res: Resource = load(path)
			# Check every name first: a partial write must not be saved (it would also
			# write back whatever else the editor holds for this resource).
			var unknown: Array = []
			for prop_name in args.get("properties", {}).keys():
				if ValueCoerce.property_info(res, String(prop_name)).is_empty():
					unknown.append(String(prop_name))
			if not unknown.is_empty():
				return { "ok": false, "error": "unknown properties on %s; nothing was changed" % res.get_class(), "unknown_properties": unknown }
			var applied := _apply_resource_properties(res, args.get("properties", {}))
			var err := ResourceSaver.save(res, path)
			if err != OK:
				return { "ok": false, "error": "ResourceSaver.save failed (%d)" % err }
			return { "ok": true, "saved": path }.merged(applied)
		"duplicate":
			var new_path := String(args.get("new_path", ""))
			if new_path.is_empty() or not new_path.begins_with("res://"):
				return { "ok": false, "error": "duplicate requires new_path (res://)" }
			if not ResourceLoader.exists(path):
				return { "ok": false, "error": "resource not found: %s" % path }
			var res: Resource = load(path)
			var copy: Resource = res.duplicate(true)
			var err := ResourceSaver.save(copy, new_path)
			if err != OK:
				return { "ok": false, "error": "ResourceSaver.save failed (%d)" % err }
			return { "ok": true, "duplicated": path, "to": new_path }
	return { "ok": false, "error": "unknown action: %s" % action }


## Write properties with JSON→type conversion. Returns only the problems:
## unknown_properties and warnings (a value that reads back differently).
func _apply_resource_properties(res: Resource, props: Dictionary) -> Dictionary:
	var unknown: Array = []
	var warnings: Array = []
	for prop_name in props.keys():
		var result: Dictionary = ValueCoerce.assign(res, String(prop_name), props[prop_name])
		if not bool(result.get("ok", false)):
			unknown.append(String(prop_name))
		elif result.has("warning"):
			warnings.append(result["warning"])
	var out := {}
	if not unknown.is_empty():
		out["unknown_properties"] = unknown
	if not warnings.is_empty():
		out["warnings"] = warnings
	return out


func _resource_properties(res: Resource) -> Dictionary:
	var out := {}
	for prop in res.get_property_list():
		var usage: int = int(prop.get("usage", 0))
		if not (usage & PROPERTY_USAGE_STORAGE or usage & PROPERTY_USAGE_EDITOR):
			continue
		var name := String(prop.get("name", ""))
		if name.begins_with("_") or name.begins_with("resource_") or name.begins_with("script"):
			continue
		var value = res.get(name)
		match typeof(value):
			TYPE_VECTOR2, TYPE_VECTOR2I:
				out[name] = [value.x, value.y]
			TYPE_VECTOR3, TYPE_VECTOR3I:
				out[name] = [value.x, value.y, value.z]
			TYPE_VECTOR4:
				out[name] = [value.x, value.y, value.z, value.w]
			TYPE_COLOR:
				out[name] = "#%02x%02x%02x%02x" % [value.r8, value.g8, value.b8, value.a8]
			TYPE_OBJECT:
				if value is Resource:
					out[name] = (value as Resource).resource_path
				else:
					out[name] = null
			TYPE_NIL:
				out[name] = null
			_:
				out[name] = value
		if out.size() >= 40:
			break
	return out


# ---- Project settings -----------------------------------------------------------


func op_project(args: Dictionary) -> Dictionary:
	var action := String(args.get("action", ""))
	match action:
		"get":
			var key := String(args.get("key", ""))
			if key.is_empty():
				return { "ok": false, "error": "get requires key" }
			if not ProjectSettings.has_setting(key):
				return { "ok": false, "error": "no setting: %s" % key }
			return { "ok": true, "key": key, "value": _jsonable(ProjectSettings.get_setting(key)) }
		"list":
			var category := String(args.get("category", ""))
			var out: Array = []
			for key in ProjectSettings.get_property_list():
				var name := String(key.get("name", ""))
				if name.begins_with("res://") or name.contains("/_"):
					continue
				if not category.is_empty() and not name.begins_with(category):
					continue
				out.append(name)
				if out.size() >= 300:
					break
			return { "ok": true, "count": out.size(), "keys": out }
		"set":
			var key := String(args.get("key", ""))
			if key.is_empty():
				return { "ok": false, "error": "set requires key and value" }
			var current: Variant = ProjectSettings.get_setting(key) if ProjectSettings.has_setting(key) else null
			ProjectSettings.set_setting(key, ValueCoerce.coerce({}, current, args.get("value")))
			var err := ProjectSettings.save()
			if err != OK:
				return { "ok": false, "error": "ProjectSettings.save failed (%d)" % err }
			return { "ok": true, "set": key }
		"set_main_scene":
			var path := String(args.get("path", ""))
			if not path.begins_with("res://"):
				return { "ok": false, "error": "path must be res://" }
			ProjectSettings.set_setting("application/run/main_scene", path)
			ProjectSettings.save()
			return { "ok": true, "main_scene": path }
		"add_autoload":
			var name := String(args.get("name", ""))
			var path := String(args.get("path", ""))
			if name.is_empty() or not path.begins_with("res://"):
				return { "ok": false, "error": "add_autoload requires name and res:// path" }
			ProjectSettings.set_setting("autoload/%s" % name, "*%s" % path)
			ProjectSettings.save()
			return { "ok": true, "autoload": name }
		"remove_autoload":
			var name := String(args.get("name", ""))
			var key := "autoload/%s" % name
			if not ProjectSettings.has_setting(key):
				return { "ok": false, "error": "no autoload named %s" % name }
			ProjectSettings.set_setting(key, null)
			ProjectSettings.save()
			return { "ok": true, "removed": name }
		"set_input_action":
			var name := String(args.get("name", ""))
			if name.is_empty():
				return { "ok": false, "error": "set_input_action requires name" }
			var events: Array = []
			for event_variant in args.get("events", []):
				var event: Dictionary = event_variant
				if String(event.get("type", "")) != "key":
					continue
				var key_event := InputEventKey.new()
				key_event.physical_keycode = _key_from_name(String(event.get("key", "")))
				events.append(key_event)
			if events.is_empty():
				return { "ok": false, "error": "no key events given" }
			ProjectSettings.set_setting("input/%s" % name, { "deadzone": 0.2, "events": events })
			ProjectSettings.save()
			return { "ok": true, "action": name, "events": events.size() }
	return { "ok": false, "error": "unknown action: %s" % action }


func _key_from_name(key_name: String) -> Key:
	var code := OS.find_keycode_from_string(key_name.strip_edges().to_lower())
	return code if code != 0 else KEY_UNKNOWN


func _jsonable(value: Variant) -> Variant:
	match typeof(value):
		TYPE_OBJECT, TYPE_CALLABLE, TYPE_SIGNAL:
			return str(value)
		_:
			return value


# ---- Game control ----------------------------------------------------------------


func op_game(args: Dictionary) -> Dictionary:
	var action := String(args.get("action", ""))
	match action:
		"run":
			var mode := String(args.get("mode", "main"))
			if mode == "scene":
				var scene := String(args.get("scene", ""))
				if scene.is_empty():
					EditorInterface.play_current_scene()
				else:
					if not ResourceLoader.exists(scene):
						return { "ok": false, "error": "scene not found: %s" % scene }
					EditorInterface.play_custom_scene(scene)
			else:
				EditorInterface.play_main_scene()
			return { "ok": true, "launched": action }
		"stop":
			EditorInterface.stop_playing_scene()
			return { "ok": true }
		"status":
			return game_status()
	return { "ok": false, "error": "unknown action: %s" % action }


## Command-line arguments for the next run go through the project setting the
## editor's run dialog reads ("Main Run Args"), set in memory only: push them,
## wait for the editor to pick the change up (its run dialog refreshes on the
## deferred settings_changed signal), play, then restore the previous value.
## The arguments follow "--", so the game reads them with
## OS.get_cmdline_user_args().
const RUN_ARGS_SETTING := "editor/run/main_run_args"


## Validates `args` and swaps them in. Returns { previous } or { error }.
func push_run_args(args: Array) -> Dictionary:
	var parts: Array = ["--"]
	for arg in args:
		if typeof(arg) != TYPE_STRING:
			return { "error": "args must be strings, got %s" % type_string(typeof(arg)) }
		var text := String(arg)
		if text.is_empty() or text.contains(" ") or text.contains("\t") or text.contains("\"") or text.contains("'"):
			return { "error": "each arg must be non-empty, without spaces or quotes (the editor splits run args on spaces): %s" % JSON.stringify(text) }
		parts.append(text)
	var previous: Variant = ProjectSettings.get_setting(RUN_ARGS_SETTING, "")
	ProjectSettings.set_setting(RUN_ARGS_SETTING, " ".join(PackedStringArray(parts)))
	return { "previous": previous }


func restore_run_args(previous: Variant) -> void:
	ProjectSettings.set_setting(RUN_ARGS_SETTING, previous)


func game_status() -> Dictionary:
	var root := EditorInterface.get_edited_scene_root()
	return {
		"ok": true,
		"playing": EditorInterface.is_playing_scene(),
		"current_scene": root.scene_file_path if root != null else "",
		"main_scene": str(ProjectSettings.get_setting("application/run/main_scene", "")),
	}


# ---- Environment -------------------------------------------------------------------


## Breakpoints the EDITOR holds ("res://file.gd:12" entries). They are active
## for ANY game started from the editor, not only debug-adapter sessions.
func editor_breakpoints() -> Array:
	return Array(EditorInterface.get_script_editor().get_breakpoints())


func op_env_status() -> Dictionary:
	var version := Engine.get_version_info()
	var root := EditorInterface.get_edited_scene_root()
	var open_scenes: Array = EditorInterface.get_open_scenes()
	return {
		"ok": true,
		"godot_version": String(version.get("string", "")),
		"project_name": str(ProjectSettings.get_setting("application/config/name", "")),
		"project_root": ProjectSettings.globalize_path("res://"),
		"current_scene": root.scene_file_path if root != null else "",
		"open_scenes": open_scenes,
		"playing": EditorInterface.is_playing_scene(),
	}


func op_classdb(args: Dictionary) -> Dictionary:
	var query := String(args.get("query", ""))
	var cls := String(args.get("class_name", ""))
	match query:
		"class":
			if not ClassDB.class_exists(cls):
				return { "ok": false, "error": "no class: %s" % cls }
			var methods: Array = []
			for m in ClassDB.class_get_method_list(cls, true):
				var args_str: Array = []
				for a in m.get("args", []):
					args_str.append("%s: %s" % [a.get("name", "?"), a.get("type", 0)])
				methods.append("%s(%s)" % [m.get("name", "?"), ", ".join(PackedStringArray(args_str))])
				if methods.size() >= 120:
					methods.append("…")
					break
			var props: Array = []
			for p in ClassDB.class_get_property_list(cls, true):
				props.append(String(p.get("name", "")))
				if props.size() >= 80:
					break
			var signals: Array = []
			for s in ClassDB.class_get_signal_list(cls, true):
				signals.append(String(s.get("name", "")))
			var constants: Array = []
			for c in ClassDB.class_get_integer_constant_list(cls):
				constants.append(c)
				if constants.size() >= 80:
					break
			var inherits := ClassDB.get_parent_class(cls)
			return {
				"ok": true,
				"class": cls,
				"inherits": inherits if not String(inherits).is_empty() else "",
				"methods": methods,
				"properties": props,
				"signals": signals,
				"constants": constants,
			}
		"member":
			var member := String(args.get("member", ""))
			for m in ClassDB.class_get_method_list(cls, true):
				if String(m.get("name", "")) != member:
					continue
				var details: Array = []
				for a in m.get("args", []):
					details.append({
						"name": a.get("name", "?"),
						"type": type_string(int(a.get("type", 0))),
					})
				return { "ok": true, "kind": "method", "class": cls, "name": member,
					"args": details, "returns": type_string(int(m.get("return_type", 0))),
					"default_args": m.get("default_args", []) }
			for p in ClassDB.class_get_property_list(cls, true):
				if String(p.get("name", "")) == member:
					return { "ok": true, "kind": "property", "class": cls, "name": member,
						"type": type_string(int(p.get("type", 0))),
						"hint": String(p.get("hint_string", "")) }
			for s in ClassDB.class_get_signal_list(cls, true):
				if String(s.get("name", "")) == member:
					var sargs: Array = []
					for a in s.get("args", []):
						sargs.append({ "name": a.get("name", "?"), "type": type_string(int(a.get("type", 0))) })
					return { "ok": true, "kind": "signal", "class": cls, "name": member, "args": sargs }
			if ClassDB.class_has_integer_constant(cls, member):
				return { "ok": true, "kind": "constant", "class": cls, "name": member,
					"value": ClassDB.class_get_integer_constant(cls, member) }
			return { "ok": false, "error": "no member '%s' on %s" % [member, cls] }
		"search":
			var term := String(args.get("term", "")).to_lower()
			if term.is_empty():
				return { "ok": false, "error": "search requires term" }
			var matches: Array = []
			for candidate in ClassDB.get_class_list():
				var c := String(candidate)
				if c.to_lower().contains(term):
					matches.append(c)
					if matches.size() >= 40:
						break
			return { "ok": true, "term": term, "classes": matches }
	return { "ok": false, "error": "unknown query: %s (use class|member|search)" % query }


func op_editor_info(args: Dictionary) -> Dictionary:
	var detail := String(args.get("detail", "activity"))
	match detail:
		"activity":
			var recent := _activity.slice(maxi(0, _activity.size() - 30), _activity.size())
			return { "ok": true, "activity": recent }
		"selection":
			var out: Array = []
			var selection := EditorInterface.get_selection()
			var root := EditorInterface.get_edited_scene_root()
			if selection != null and root != null:
				for node in selection.get_selected_nodes():
					out.append({
						"path": String(root.get_path_to(node)),
						"type": node.get_class(),
					})
			return { "ok": true, "selection": out }
		"scenes":
			var roots := EditorInterface.get_open_scene_roots()
			var current := EditorInterface.get_edited_scene_root()
			var scenes: Array = []
			for root in roots:
				scenes.append({
					"path": root.scene_file_path,
					"root_type": root.get_class(),
					"current": root == current,
				})
			return { "ok": true, "scenes": scenes }
	return { "ok": false, "error": "unknown detail: %s" % detail }
