@tool
extends RefCounted
## Scene editing ops, executed in the editor process by the Simple Godot MCP plugin.
##
## Ops (all take JSON-safe Dictionary args, all return {ok, ...}):
##   scene.tree     — serialize a scene's node tree (+ focused node props)
##   scene.edit     — batch node ops, then auto-save
##   scene.preview  — offscreen-render a saved scene to a PNG in the temp dir
##   tilemap.edit   — TileMapLayer cell edits, then auto-save
##   anim.edit      — AnimationPlayer library edits, then auto-save
##
## Scene targets auto-open when they are not the currently edited scene
## (awaiting the asynchronous open), and every mutation batch auto-saves.
## When an EditorUndoRedoManager is supplied, node/tilemap/animation mutations
## in a batch are committed as one undoable action on the edited scene so the
## user can Ctrl+Z them in the editor. (`create_scene` creates the file on disk
## and is not itself undoable; subsequent ops in the same batch are.)
##
## Node/property handling distilled from godot-breakpoint-mcp's operations.gd
## and godot-mcp-bridge's tools/*.gd.

const ValueCoerce := preload("res://addons/simple_godot_mcp/bridge/value_coerce.gd")
const CaptureFiles := preload("res://addons/simple_godot_mcp/bridge/capture_files.gd")

# Wall-clock budget for the editor's asynchronous scene open — frame COUNTING
# here drifted with the editor's (uncapped) fps: 300 frames was ~50s at 60fps
# but only ~2s at 144fps, too short for heavy scenes.
const OPEN_TIMEOUT_MS := 10_000
const PREVIEW_FRAMES := 6
const MAX_TREE_NODES := 400
const MAX_SERIALIZED_PROPS := 40

var _undo_redo: EditorUndoRedoManager = null


func _init(undo_redo: EditorUndoRedoManager = null) -> void:
	_undo_redo = undo_redo


## Await one editor frame (used after asynchronous scene opens / previews).
func _next_frame() -> void:
	await Engine.get_main_loop().process_frame


# ---- Entry points ------------------------------------------------------------


func op_tree(args: Dictionary) -> Dictionary:
	var scene_arg := String(args.get("scene", ""))
	var res = await _resolve_scene_target(scene_arg)
	if res.has("error"):
		return res
	var root: Node = res["root"]
	var focus_path := String(args.get("node", ""))
	var depth := int(args.get("depth", 8))

	var out := {
		"ok": true,
		"scene": root.scene_file_path if not root.scene_file_path.is_empty() else "(unsaved)",
		"root": _node_summary(root),
	}
	if focus_path.is_empty() or focus_path == ".":
		var nodes: Array = []
		_serialize_tree(root, depth, 0, nodes)
		out["nodes"] = nodes
		out["selection"] = _selection_paths()
	else:
		var focus := _resolve_node(root, focus_path)
		if focus == null:
			return { "ok": false, "error": "node not found: %s" % focus_path }
		out["node"] = _node_summary(focus)
		out["properties"] = _node_properties(focus)
		var children: Array = []
		for child in focus.get_children():
			children.append(_node_summary(child))
		out["children"] = children
	return out


func op_edit(args: Dictionary) -> Dictionary:
	var ops: Array = args.get("ops", [])
	if ops.is_empty():
		return { "ok": false, "error": "ops array is empty" }
	var scene_arg := String(args.get("scene", ""))
	var creating := String(ops[0].get("op", "")) == "create_scene"

	var root: Node = null
	var target_path := ""

	if creating:
		if scene_arg.is_empty():
			return { "ok": false, "error": "create_scene requires scene: 'res://new.tscn'" }
		var created = await _create_scene(scene_arg, ops[0])
		if created.has("error"):
			return { "ok": false, "error": created["error"] }
		root = created["root"]
		target_path = created["path"]
		ops = ops.slice(1)
	else:
		var res = await _resolve_scene_target(scene_arg)
		if res.has("error"):
			return { "ok": false, "error": res["error"] }
		root = res["root"]
		target_path = root.scene_file_path

	var results: Array = []
	var undo_ctx := _begin_undo("MCP: edit scene", root)
	for op_variant in ops:
		var op: Dictionary = op_variant
		var applied := _apply_node_op(root, op, undo_ctx)
		results.append(applied)
		if not bool(applied.get("ok", false)):
			_end_undo(undo_ctx)
			var fail_save := _save_scene(root, target_path)
			return { "ok": false, "results": results, "saved": fail_save.get("saved", false),
				"error": "op %d (%s) failed: %s — batch stopped, earlier ops kept" % [
					results.size(), String(op.get("op", "?")), String(applied.get("error", ""))
				] }

	_end_undo(undo_ctx)
	var save_res := _save_scene(root, target_path)
	var nodes: Array = []
	_serialize_tree(root, 2, 0, nodes)
	return {
		"ok": true,
		"results": results,
		"saved": save_res.get("saved", false),
		"undoable": bool(undo_ctx["recorded"]),
		"scene": save_res.get("path", target_path),
		"tree": nodes,
	}


func op_tilemap(args: Dictionary) -> Dictionary:
	var scene_arg := String(args.get("scene", ""))
	var res = await _resolve_scene_target(scene_arg)
	if res.has("error"):
		return res
	var root: Node = res["root"]
	var layer := _resolve_node(root, String(args.get("node", "")))
	if layer == null:
		return { "ok": false, "error": "TileMapLayer node not found: %s" % args.get("node", "") }
	if not layer is TileMapLayer:
		return { "ok": false, "error": "node is a %s, expected TileMapLayer" % layer.get_class() }

	var tile_layer := layer as TileMapLayer
	var before_data := tile_layer.tile_map_data.duplicate()
	var mutated := false
	var results: Array = []
	for op_variant in args.get("ops", []):
		var op: Dictionary = op_variant
		match String(op.get("op", "")):
			"set_cell":
				tile_layer.set_cell(_vec2i(op.get("coords")), int(op.get("source", 0)), _vec2i(op.get("atlas")))
				mutated = true
				results.append({ "op": "set_cell", "ok": true, "coords": op.get("coords") })
			"set_cells":
				var count := 0
				for coords in op.get("cells", []):
					tile_layer.set_cell(_vec2i(coords), int(op.get("source", 0)), _vec2i(op.get("atlas")))
					count += 1
				if count > 0:
					mutated = true
				results.append({ "op": "set_cells", "ok": true, "count": count })
			"fill_rect":
				var from := _vec2i(op.get("from"))
				var to := _vec2i(op.get("to"))
				var count := 0
				for y in range(mini(from.y, to.y), maxi(from.y, to.y) + 1):
					for x in range(mini(from.x, to.x), maxi(from.x, to.x) + 1):
						tile_layer.set_cell(Vector2i(x, y), int(op.get("source", 0)), _vec2i(op.get("atlas")))
						count += 1
				if count > 0:
					mutated = true
				results.append({ "op": "fill_rect", "ok": true, "count": count })
			"erase_cell":
				tile_layer.set_cell(_vec2i(op.get("coords")), -1)
				mutated = true
				results.append({ "op": "erase_cell", "ok": true })
			"erase_rect":
				var from := _vec2i(op.get("from"))
				var to := _vec2i(op.get("to"))
				var count := 0
				for y in range(mini(from.y, to.y), maxi(from.y, to.y) + 1):
					for x in range(mini(from.x, to.x), maxi(from.x, to.x) + 1):
						tile_layer.set_cell(Vector2i(x, y), -1)
						count += 1
				if count > 0:
					mutated = true
				results.append({ "op": "erase_rect", "ok": true, "count": count })
			"clear":
				tile_layer.clear()
				mutated = true
				results.append({ "op": "clear", "ok": true })
			_:
				results.append({ "op": op.get("op", "?"), "ok": false, "error": "unknown tilemap op" })
	var undoable := false
	if mutated and _undo_redo != null:
		var after_data := tile_layer.tile_map_data.duplicate()
		_undo_redo.create_action("MCP: edit tilemap", UndoRedo.MERGE_DISABLE, root)
		# TileMapLayer ignores an empty PackedByteArray on tile_map_data=, so
		# clear() first and only assign non-empty snapshots.
		_undo_redo.add_do_method(tile_layer, "clear")
		if not after_data.is_empty():
			_undo_redo.add_do_property(tile_layer, "tile_map_data", after_data)
		_undo_redo.add_undo_method(tile_layer, "clear")
		if not before_data.is_empty():
			_undo_redo.add_undo_property(tile_layer, "tile_map_data", before_data)
		_undo_redo.commit_action(false)
		undoable = true
	var save_res := _save_scene(root, root.scene_file_path)
	return { "ok": true, "results": results, "saved": save_res.get("saved", false), "undoable": undoable }


func op_anim(args: Dictionary) -> Dictionary:
	var scene_arg := String(args.get("scene", ""))
	var res = await _resolve_scene_target(scene_arg)
	if res.has("error"):
		return res
	var root: Node = res["root"]
	var player := _resolve_node(root, String(args.get("player", "")))
	if player == null:
		return { "ok": false, "error": "AnimationPlayer node not found: %s" % args.get("player", "") }
	if not player is AnimationPlayer:
		return { "ok": false, "error": "node is a %s, expected AnimationPlayer" % player.get_class() }

	var anim_player := player as AnimationPlayer
	var lib := anim_player.get_animation_library("")
	var hist_err := _check_anim_history(root, anim_player, lib)
	if hist_err != "":
		return { "ok": false, "error": hist_err }
	var undo_ctx := _begin_undo("MCP: edit animation", root)
	if lib == null:
		# A freshly added AnimationPlayer has NO default library yet —
		# get_animation_library("") returns null and every op would null-ref.
		lib = AnimationLibrary.new()
		anim_player.add_animation_library("", lib)
		if _ensure_undo_open(undo_ctx):
			_undo_redo.add_do_method(anim_player, "add_animation_library", "", lib)
			_undo_redo.add_undo_method(anim_player, "remove_animation_library", "")
	var results: Array = []
	for op_variant in args.get("ops", []):
		var op: Dictionary = op_variant
		match String(op.get("op", "")):
			"create_animation":
				var anim_name := String(op.get("name", "NewAnim"))
				var old_anim: Animation = lib.get_animation(anim_name) if lib.has_animation(anim_name) else null
				var anim := Animation.new()
				anim.length = float(op.get("length", 1.0))
				if bool(op.get("loop", false)):
					anim.loop_mode = Animation.LOOP_LINEAR
				lib.add_animation(anim_name, anim)
				if _ensure_undo_open(undo_ctx):
					_undo_redo.add_do_method(lib, "add_animation", anim_name, anim)
					if old_anim != null:
						_undo_redo.add_undo_method(lib, "add_animation", anim_name, old_anim)
					else:
						_undo_redo.add_undo_method(lib, "remove_animation", anim_name)
				results.append({ "op": "create_animation", "ok": true, "name": op.get("name") })
			"remove_animation":
				var anim_name := String(op.get("animation", ""))
				if lib.has_animation(anim_name):
					var old_anim: Animation = lib.get_animation(anim_name)
					lib.remove_animation(anim_name)
					if _ensure_undo_open(undo_ctx):
						_undo_redo.add_do_method(lib, "remove_animation", anim_name)
						_undo_redo.add_undo_method(lib, "add_animation", anim_name, old_anim)
					results.append({ "op": "remove_animation", "ok": true })
				else:
					results.append({ "op": "remove_animation", "ok": false, "error": "no animation %s" % anim_name })
			"add_value_track":
				var name := String(op.get("animation", ""))
				if not lib.has_animation(name):
					results.append({ "op": "add_value_track", "ok": false, "error": "no animation %s" % name })
					continue
				var anim: Animation = lib.get_animation(name)
				var track_path_str := String(op.get("path", ""))
				var path_error := _check_track_path(anim_player, track_path_str)
				if path_error != "":
					results.append({ "op": "add_value_track", "ok": false, "error": path_error })
					continue
				var track := anim.add_track(Animation.TYPE_VALUE)
				anim.track_set_path(track, track_path_str)
				var times: Array = op.get("times", [])
				var values: Array = op.get("values", [])
				var continuous := String(op.get("update_mode", "continuous")) != "discrete"
				var update_mode := Animation.UPDATE_CONTINUOUS if continuous else Animation.UPDATE_DISCRETE
				anim.value_track_set_update_mode(track, update_mode)
				var key_count := mini(times.size(), values.size())
				var coerced_values: Array = []
				for i in range(key_count):
					var val: Variant = _json_to_variant(values[i])
					coerced_values.append(val)
					anim.track_insert_key(track, float(times[i]), val)
				if _ensure_undo_open(undo_ctx):
					_undo_redo.add_do_method(anim, "add_track", Animation.TYPE_VALUE, track)
					_undo_redo.add_do_method(anim, "track_set_path", track, track_path_str)
					_undo_redo.add_do_method(anim, "value_track_set_update_mode", track, update_mode)
					for i in range(key_count):
						_undo_redo.add_do_method(anim, "track_insert_key", track, float(times[i]), coerced_values[i])
					_undo_redo.add_undo_method(anim, "remove_track", track)
				results.append({ "op": "add_value_track", "ok": true, "path": op.get("path"), "keys": key_count })
			"set_loop":
				var name := String(op.get("animation", ""))
				if lib.has_animation(name):
					var anim: Animation = lib.get_animation(name)
					var old_mode := anim.loop_mode
					var new_mode := Animation.LOOP_LINEAR if bool(op.get("loop", true)) else Animation.LOOP_NONE
					anim.loop_mode = new_mode
					if _ensure_undo_open(undo_ctx):
						_undo_redo.add_do_property(anim, "loop_mode", new_mode)
						_undo_redo.add_undo_property(anim, "loop_mode", old_mode)
					results.append({ "op": "set_loop", "ok": true })
				else:
					results.append({ "op": "set_loop", "ok": false, "error": "no animation %s" % name })
			"set_autoplay":
				var name := String(op.get("animation", ""))
				if lib.has_animation(name):
					var old_autoplay := anim_player.autoplay
					anim_player.autoplay = name
					if _ensure_undo_open(undo_ctx):
						_undo_redo.add_do_property(anim_player, "autoplay", name)
						_undo_redo.add_undo_property(anim_player, "autoplay", old_autoplay)
					results.append({ "op": "set_autoplay", "ok": true, "autoplay": name })
				else:
					results.append({ "op": "set_autoplay", "ok": false, "error": "no animation %s" % name })
			_:
				results.append({ "op": op.get("op", "?"), "ok": false, "error": "unknown anim op" })
	_end_undo(undo_ctx)
	var save_res := _save_scene(root, root.scene_file_path)
	return { "ok": true, "results": results, "saved": save_res.get("saved", false), "undoable": bool(undo_ctx["recorded"]) }


## Validate a value-track path ('NodePath:property') against the live scene.
## Track paths resolve from the AnimationPlayer's root_node — NOT from the
## player itself (the default root_node is ".." , the player's parent).
## Returns "" when valid, else a message saying what is wrong.
func _check_track_path(player: AnimationPlayer, path: String) -> String:
	var track_path := NodePath(path)
	var property := String(track_path.get_concatenated_subnames())
	if property.is_empty():
		return "track path '%s' has no property part; use 'NodePath:property', e.g. 'Box:position' or '.:modulate'" % path
	var root := player.get_node_or_null(player.root_node)
	if root == null:
		return "the AnimationPlayer's root_node '%s' does not resolve to a node" % player.root_node
	var names := String(track_path.get_concatenated_names())
	var target := root.get_node_or_null(NodePath(names if not names.is_empty() else "."))
	if target == null:
		var children: Array = []
		for child in root.get_children():
			children.append(String(child.name))
		return "no node '%s' under the AnimationPlayer's root_node '%s' (%s). Track paths are relative to root_node, not to the player. Children of root_node: %s" % [names, player.root_node, root.name, ", ".join(PackedStringArray(children)) if not children.is_empty() else "(none)"]
	var first_property := property.get_slice(":", 0)
	if ValueCoerce.property_info(target, first_property).is_empty():
		return "%s '%s' has no property '%s'" % [target.get_class(), target.name, first_property]
	return ""


func op_preview(args: Dictionary, parent: Node) -> Dictionary:
	var scene_arg := String(args.get("scene", ""))
	var res_path := _to_res_path(scene_arg)
	if res_path.is_empty():
		var root := EditorInterface.get_edited_scene_root()
		if root == null or root.scene_file_path.is_empty():
			return { "ok": false, "error": "no scene specified and the edited scene is unsaved — save it or pass a scene path" }
		res_path = root.scene_file_path
	if not ResourceLoader.exists(res_path):
		return { "ok": false, "error": "scene not found: %s (save it first)" % res_path }

	var packed: PackedScene = load(res_path)
	if packed == null:
		return { "ok": false, "error": "cannot load scene: %s" % res_path }
	var instance := packed.instantiate()
	if instance == null:
		return { "ok": false, "error": "cannot instantiate scene: %s" % res_path }

	var width := int(args.get("width", 1152))
	var height := int(args.get("height", 648))
	var viewport := SubViewport.new()
	viewport.size = Vector2i(width, height)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.transparent_bg = false
	parent.add_child(viewport)
	# The viewport lives inside the editor UI, so Controls would resolve the
	# editor theme instead of what the game uses. Wrap UI scenes in a full-rect
	# Control carrying the game's effective theme.
	if instance is Control:
		var wrapper := Control.new()
		wrapper.name = "PreviewThemeRoot"
		wrapper.theme = _game_theme()
		wrapper.mouse_filter = Control.MOUSE_FILTER_IGNORE
		wrapper.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		viewport.add_child(wrapper)
		wrapper.add_child(instance)
	else:
		viewport.add_child(instance)

	# A 3D scene with no camera renders nothing useful; add a fallback that at
	# least shows the scene's content from in front of the origin.
	var added_camera: Camera3D = null
	if instance is Node3D and _find_child_of_class(instance, "Camera3D") == null:
		added_camera = Camera3D.new()
		added_camera.position = Vector3(6, 5, 6)
		added_camera.look_at(Vector3.ZERO)
		instance.add_child(added_camera)

	for i in range(PREVIEW_FRAMES):
		await _next_frame()

	var image := viewport.get_texture().get_image()
	var path := CaptureFiles.default_path("preview")
	var err := image.save_png(path)

	viewport.queue_free()
	if added_camera != null:
		added_camera.queue_free()

	if err != OK:
		return { "ok": false, "error": "save_png failed (%d)" % err }
	return { "ok": true, "path": path, "width": width, "height": height, "scene": res_path }


# ---- Scene plumbing ------------------------------------------------------------


## Opens the target scene if needed and returns the edited root. Awaitable.
## The theme a running game resolves Controls against: the engine default theme
## overlaid with gui/theme/custom_font and gui/theme/custom. Complete on purpose:
## any item missing here would otherwise be looked up in the editor's theme.
func _game_theme() -> Theme:
	var theme := Theme.new()
	theme.merge_with(ThemeDB.get_default_theme())
	var font_path := String(ProjectSettings.get_setting("gui/theme/custom_font", ""))
	if not font_path.is_empty() and ResourceLoader.exists(font_path):
		var font := load(font_path) as Font
		if font != null:
			theme.default_font = font
	var theme_path := String(ProjectSettings.get_setting("gui/theme/custom", ""))
	if not theme_path.is_empty() and ResourceLoader.exists(theme_path):
		var project_theme := load(theme_path) as Theme
		if project_theme != null:
			theme.merge_with(project_theme)
	return theme


func _resolve_scene_target(scene_arg: String) -> Dictionary:
	var current := EditorInterface.get_edited_scene_root()
	if scene_arg.is_empty():
		if current == null:
			return { "error": "no scene open in the editor and no scene path given" }
		return { "root": current, "already_open": true }

	var res_path := _to_res_path(scene_arg)
	if res_path.is_empty():
		return { "error": "scene path must be res:// or absolute, got: %s" % scene_arg }
	if not ResourceLoader.exists(res_path):
		return { "error": "scene not found: %s" % res_path }

	if current != null and current.scene_file_path == res_path:
		return { "root": current, "already_open": true }

	EditorInterface.open_scene_from_path(res_path)
	var open_deadline := Time.get_ticks_msec() + OPEN_TIMEOUT_MS
	while Time.get_ticks_msec() < open_deadline:
		await Engine.get_main_loop().process_frame
		var root := EditorInterface.get_edited_scene_root()
		if root != null and root.scene_file_path == res_path:
			return { "root": root, "already_open": false }
	return { "error": "timed out opening scene %s" % res_path }


func _create_scene(scene_arg: String, op: Dictionary) -> Dictionary:
	var res_path := _to_res_path(scene_arg)
	if res_path.is_empty():
		return { "error": "invalid scene path: %s" % scene_arg }
	var root_type := String(op.get("root_type", "Node2D"))
	if not ClassDB.can_instantiate(root_type):
		return { "error": "cannot instantiate class: %s" % root_type }
	var root: Node = ClassDB.instantiate(root_type)
	root.name = String(op.get("name", root_type))
	var packed := PackedScene.new()
	var pack_err := packed.pack(root)
	root.free()
	if pack_err != OK:
		return { "error": "PackedScene.pack() failed (%d)" % pack_err }
	var save_err := ResourceSaver.save(packed, res_path)
	if save_err != OK:
		return { "error": "saving new scene failed (%d): %s" % [save_err, res_path] }
	EditorInterface.open_scene_from_path(res_path)
	var open_deadline := Time.get_ticks_msec() + OPEN_TIMEOUT_MS
	while Time.get_ticks_msec() < open_deadline:
		await Engine.get_main_loop().process_frame
		var opened := EditorInterface.get_edited_scene_root()
		if opened != null and opened.scene_file_path == res_path:
			return { "root": opened, "path": res_path }
	return { "error": "created %s but timed out waiting for the editor to open it" % res_path }


func _save_scene(root: Node, target_path: String) -> Dictionary:
	if not target_path.is_empty():
		if root.scene_file_path == target_path:
			var err := EditorInterface.save_scene()
			if err != OK:
				return { "error": "save_scene() returned %d" % err }
			return { "saved": true, "path": target_path }
		EditorInterface.save_scene_as(target_path)
		return { "saved": true, "path": target_path }
	if not root.scene_file_path.is_empty():
		var err := EditorInterface.save_scene()
		if err != OK:
			return { "error": "save_scene() returned %d" % err }
		return { "saved": true, "path": root.scene_file_path }
	return { "saved": false, "error": "scene was never saved to a path and no target path given" }


# ---- Undo/Redo helpers ---------------------------------------------------------


func _begin_undo(name: String, context: Object) -> Dictionary:
	return { "name": name, "context": context, "open": false, "recorded": false }


## Lazily opens the EditorUndoRedoManager action on the first actual mutation so
## no-op or immediately-failing batches never leave an empty entry in history.
## Uses backward_undo_ops = true so multi-op batches unwind in exact reverse.
func _ensure_undo_open(ctx: Dictionary) -> bool:
	if _undo_redo == null:
		return false
	if not bool(ctx["open"]):
		_undo_redo.create_action(String(ctx["name"]), UndoRedo.MERGE_DISABLE, ctx["context"], true)
		ctx["open"] = true
	ctx["recorded"] = true
	return true


func _end_undo(ctx: Dictionary) -> void:
	if bool(ctx["open"]) and _undo_redo != null:
		# Ops were already applied live so later ops in the batch could resolve them.
		_undo_redo.commit_action(false)
		ctx["open"] = false


## Collect every node in `subtree` that has a non-null owner (including
## `subtree`), preserving each node's original owner so undo restores both
## scene-root-owned nodes and any nested/instanced owners accurately.
func _collect_owners(subtree: Node) -> Array:
	var out: Array = []
	if subtree.owner != null:
		out.append({ "node": subtree, "owner": subtree.owner })
	for child in subtree.get_children():
		out.append_array(_collect_owners(child))
	return out


## Detect cross-scene UndoRedo history mismatch before mutating an
## AnimationPlayer's library/animations (e.g. a shared embedded resource owned
## by another open scene). Returns "" when safe, else an error message.
func _check_anim_history(root: Node, anim_player: AnimationPlayer, lib: AnimationLibrary) -> String:
	if _undo_redo == null:
		return ""
	var root_hist := _undo_redo.get_object_history_id(root)
	if lib != null:
		var lib_hist := _undo_redo.get_object_history_id(lib)
		if lib_hist > 0 and lib_hist != root_hist:
			return "AnimationLibrary belongs to another open scene's undo history; edit it in its owning scene"
		for anim_name in lib.get_animation_list():
			var anim: Animation = lib.get_animation(anim_name)
			if anim != null:
				var anim_hist := _undo_redo.get_object_history_id(anim)
				if anim_hist > 0 and anim_hist != root_hist:
					return "Animation '%s' belongs to another open scene's undo history; edit it in its owning scene" % anim_name
	return ""


# ---- Node ops ------------------------------------------------------------------


func _apply_node_op(root: Node, op: Dictionary, undo_ctx: Dictionary) -> Dictionary:
	match String(op.get("op", "")):
		"add_node":
			var parent := _resolve_node(root, String(op.get("parent", ".")))
			if parent == null:
				return { "op": "add_node", "ok": false, "error": "parent not found: %s" % op.get("parent", ".") }
			var type := String(op.get("type", "Node"))
			if not ClassDB.can_instantiate(type):
				return { "op": "add_node", "ok": false, "error": "cannot instantiate class: %s" % type }
			var script: Script = null
			if String(op.get("script", "")) != "":
				var script_path := _to_res_path(String(op.get("script", "")))
				if script_path.is_empty() or not ResourceLoader.exists(script_path):
					return { "op": "add_node", "ok": false, "error": "script not found: %s" % op.get("script", "") }
				script = load(script_path)
			var node: Node = ClassDB.instantiate(type)
			node.name = _unique_child_name(parent, String(op.get("name", type)))
			# Attach before properties so script-defined (@export) properties exist.
			if script != null:
				node.set_script(script)
			parent.add_child(node)
			node.owner = root
			var props: Dictionary = op.get("properties", {})
			var prop_res := _apply_properties(node, props)
			if not prop_res["unknown"].is_empty():
				# All or nothing: drop the node rather than keep it half-configured.
				parent.remove_child(node)
				node.free()
				return { "op": "add_node", "ok": false, "error": _unknown_error(_node_label(type, script), script != null, prop_res["unknown"]) }
			var target_index := int(op.get("index", -1))
			if target_index >= 0:
				parent.move_child(node, target_index)
			if _ensure_undo_open(undo_ctx):
				_undo_redo.add_do_method(parent, "add_child", node)
				_undo_redo.add_do_property(node, "owner", root)
				if target_index >= 0:
					_undo_redo.add_do_method(parent, "move_child", node, target_index)
				_undo_redo.add_do_reference(node)
				_undo_redo.add_undo_method(parent, "remove_child", node)
			return { "op": "add_node", "ok": true, "path": _path_from_root(root, node),
				"warnings": prop_res.get("warnings", []) }
		"remove_node":
			var node := _resolve_node(root, String(op.get("node", "")))
			if node == null:
				return { "op": "remove_node", "ok": false, "error": "node not found: %s" % op.get("node", "") }
			if node == root:
				return { "op": "remove_node", "ok": false, "error": "cannot remove the scene root" }
			var path := String(op.get("node", ""))
			var parent := node.get_parent()
			var old_index := node.get_index()
			var owners := _collect_owners(node)
			parent.remove_child(node)
			if _ensure_undo_open(undo_ctx):
				_undo_redo.add_do_method(parent, "remove_child", node)
				_undo_redo.add_undo_reference(node)
				# backward_undo_ops = true runs undo steps in reverse:
				# add_child -> move_child -> restore original owners.
				for entry in owners:
					_undo_redo.add_undo_property(entry["node"], "owner", entry["owner"])
				_undo_redo.add_undo_method(parent, "move_child", node, old_index)
				_undo_redo.add_undo_method(parent, "add_child", node)
			else:
				node.queue_free()
			return { "op": "remove_node", "ok": true, "path": path }
		"rename_node":
			var node := _resolve_node(root, String(op.get("node", "")))
			if node == null:
				return { "op": "rename_node", "ok": false, "error": "node not found: %s" % op.get("node", "") }
			var new_name := String(op.get("new_name", ""))
			if new_name.is_empty() or not new_name.is_valid_filename():
				return { "op": "rename_node", "ok": false, "error": "invalid node name: %s" % new_name }
			var old_name := node.name
			node.name = new_name
			var actual_name := node.name
			if _ensure_undo_open(undo_ctx):
				_undo_redo.add_do_property(node, "name", actual_name)
				_undo_redo.add_undo_property(node, "name", old_name)
			return { "op": "rename_node", "ok": true, "path": _path_from_root(root, node) }
		"reparent_node":
			var node := _resolve_node(root, String(op.get("node", "")))
			if node == null:
				return { "op": "reparent_node", "ok": false, "error": "node not found: %s" % op.get("node", "") }
			var new_parent := _resolve_node(root, String(op.get("parent", "")))
			if new_parent == null:
				return { "op": "reparent_node", "ok": false, "error": "new parent not found: %s" % op.get("parent", "") }
			if node == root:
				return { "op": "reparent_node", "ok": false, "error": "cannot reparent the scene root" }
			var old_parent := node.get_parent()
			var old_index := node.get_index()
			var keep_transform := bool(op.get("keep_transform", true))
			var target_index := int(op.get("index", -1))
			var owners := _collect_owners(node)
			node.reparent(new_parent, keep_transform)
			if target_index >= 0:
				new_parent.move_child(node, target_index)
			for entry in owners:
				(entry["node"] as Node).owner = entry["owner"]
			if _ensure_undo_open(undo_ctx):
				_undo_redo.add_do_method(node, "reparent", new_parent, keep_transform)
				if target_index >= 0:
					_undo_redo.add_do_method(new_parent, "move_child", node, target_index)
				for entry in owners:
					_undo_redo.add_do_property(entry["node"], "owner", entry["owner"])
				# backward_undo_ops = true runs undo steps in reverse:
				# reparent back -> restore old index -> restore original owners.
				for entry in owners:
					_undo_redo.add_undo_property(entry["node"], "owner", entry["owner"])
				_undo_redo.add_undo_method(old_parent, "move_child", node, old_index)
				_undo_redo.add_undo_method(node, "reparent", old_parent, keep_transform)
			return { "op": "reparent_node", "ok": true, "path": _path_from_root(root, node) }
		"move_child":
			var node := _resolve_node(root, String(op.get("node", "")))
			if node == null or node.get_parent() == null:
				return { "op": "move_child", "ok": false, "error": "node (or its parent) not found: %s" % op.get("node", "") }
			var parent := node.get_parent()
			var old_index := node.get_index()
			var new_index := int(op.get("index", 0))
			parent.move_child(node, new_index)
			if _ensure_undo_open(undo_ctx):
				_undo_redo.add_do_method(parent, "move_child", node, new_index)
				_undo_redo.add_undo_method(parent, "move_child", node, old_index)
			return { "op": "move_child", "ok": true }
		"set_properties":
			var node := _resolve_node(root, String(op.get("node", "")))
			if node == null:
				return { "op": "set_properties", "ok": false, "error": "node not found: %s" % op.get("node", "") }
			var res := _apply_properties(node, op.get("properties", {}))
			var changes: Array = res.get("changes", [])
			if not changes.is_empty() and _ensure_undo_open(undo_ctx):
				for change in changes:
					_undo_redo.add_do_property(node, change["prop"], change["new"])
					_undo_redo.add_undo_property(node, change["prop"], change["old"])
			var out := { "op": "set_properties", "ok": res.get("unknown", []).is_empty(),
				"path": String(op.get("node", "")) }
			if not res.get("unknown", []).is_empty():
				out["error"] = _unknown_error(_node_label(node.get_class(), node.get_script()), node.get_script() != null, res["unknown"])
			if not res.get("warnings", []).is_empty():
				out["warnings"] = res["warnings"]
			return out
		"instance_scene":
			var parent := _resolve_node(root, String(op.get("parent", ".")))
			if parent == null:
				return { "op": "instance_scene", "ok": false, "error": "parent not found: %s" % op.get("parent", ".") }
			var inst_path := _to_res_path(String(op.get("scene", "")))
			if inst_path.is_empty() or not ResourceLoader.exists(inst_path):
				return { "op": "instance_scene", "ok": false, "error": "scene not found: %s" % op.get("scene", "") }
			var packed: PackedScene = load(inst_path)
			# Edit state, as the editor's own "Instantiate Child Scene" does: without
			# it the instance has no base state to diff against, so saving writes
			# every root property (script included) as an override in the parent.
			var instance := packed.instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE)
			if op.has("name"):
				instance.name = _unique_child_name(parent, String(op.get("name", "")))
			parent.add_child(instance)
			instance.owner = root
			var prop_res := _apply_properties(instance, op.get("properties", {}))
			if not prop_res["unknown"].is_empty():
				var error := _unknown_error(inst_path, instance.get_script() != null, prop_res["unknown"])
				parent.remove_child(instance)
				instance.free()
				return { "op": "instance_scene", "ok": false, "error": error }
			if _ensure_undo_open(undo_ctx):
				_undo_redo.add_do_method(parent, "add_child", instance)
				_undo_redo.add_do_property(instance, "owner", root)
				_undo_redo.add_do_reference(instance)
				_undo_redo.add_undo_method(parent, "remove_child", instance)
			return { "op": "instance_scene", "ok": true, "path": _path_from_root(root, instance),
				"warnings": prop_res.get("warnings", []) }
		"attach_script":
			var node := _resolve_node(root, String(op.get("node", "")))
			if node == null:
				return { "op": "attach_script", "ok": false, "error": "node not found: %s" % op.get("node", "") }
			var script_path := _to_res_path(String(op.get("script", "")))
			if script_path.is_empty() or not ResourceLoader.exists(script_path):
				return { "op": "attach_script", "ok": false,
					"error": "script not found: %s (create it with the write tool first)" % op.get("script", "") }
			var script: Script = load(script_path)
			var old_script: Variant = node.get_script()
			node.set_script(script)
			if _ensure_undo_open(undo_ctx):
				_undo_redo.add_do_method(node, "set_script", script)
				_undo_redo.add_undo_method(node, "set_script", old_script)
			return { "op": "attach_script", "ok": true, "script": script_path }
		"connect_signal":
			var source := _resolve_node(root, String(op.get("node", "")))
			if source == null:
				return { "op": "connect_signal", "ok": false, "error": "node not found: %s" % op.get("node", "") }
			var signal_name := String(op.get("signal", ""))
			if not source.has_signal(signal_name):
				return { "op": "connect_signal", "ok": false, "error": "%s has no signal '%s'" % [source.name, signal_name] }
			var target := source
			if op.has("target") and String(op.get("target", "")) != "":
				target = _resolve_node(root, String(op.get("target", "")))
				if target == null:
					return { "op": "connect_signal", "ok": false, "error": "target not found: %s" % op.get("target", "") }
			var method := String(op.get("method", ""))
			var binds: Array = op.get("binds", [])
			var callable := Callable(target, method) if binds.is_empty() else Callable(target, method).bind(binds)
			var was_connected := source.is_connected(signal_name, callable)
			source.connect(signal_name, callable)
			if not was_connected and _ensure_undo_open(undo_ctx):
				_undo_redo.add_do_method(source, "connect", signal_name, callable)
				_undo_redo.add_undo_method(source, "disconnect", signal_name, callable)
			return { "op": "connect_signal", "ok": true,
				"connection": "%s:%s -> %s:%s" % [source.name, signal_name, target.name, method] }
	return { "op": op.get("op", "?"), "ok": false, "error": "unknown node op: %s" % op.get("op", "?") }


## "unknown properties" error; without a script attached, points out that
## script-defined properties only exist after the script is attached.
func _unknown_error(what: String, has_script: bool, unknown: Array) -> String:
	var msg := "unknown properties on %s: %s" % [what, ", ".join(PackedStringArray(unknown))]
	if not has_script:
		msg += " (properties a script defines exist only once it is attached: pass 'script' on add_node, or attach_script before set_properties)"
	return msg


func _node_label(type: String, script: Variant) -> String:
	if script is Script and not (script as Script).resource_path.is_empty():
		return "%s (%s)" % [type, (script as Script).resource_path]
	return type


func _apply_properties(node: Object, props: Dictionary) -> Dictionary:
	var warnings: Array = []
	var unknown: Array = []
	var changes: Array = []
	for prop_name in props.keys():
		var prop := String(prop_name)
		var info: Dictionary = ValueCoerce.property_info(node, prop)
		if info.is_empty():
			unknown.append(prop)
			continue
		var old_val: Variant = node.get(prop)
		var coerced: Variant = ValueCoerce.coerce(info, old_val, props[prop_name])
		var result: Dictionary = ValueCoerce.assign(node, prop, props[prop_name])
		if not bool(result.get("ok", false)):
			unknown.append(prop)
		else:
			changes.append({ "prop": prop, "old": old_val, "new": coerced })
			if result.has("warning"):
				warnings.append(result["warning"])
	return { "warnings": warnings, "unknown": unknown, "changes": changes }


# ---- Serialization ---------------------------------------------------------------


func _serialize_tree(node: Node, depth: int, count: int, out: Array) -> void:
	if out.size() >= MAX_TREE_NODES:
		return
	out.append(_node_summary(node))
	if depth <= 0:
		return
	for child in node.get_children():
		_serialize_tree(child, depth - 1, count, out)


func _node_summary(node: Node) -> Dictionary:
	var out := {
		"path": _path_from_root(EditorInterface.get_edited_scene_root(), node),
		"name": String(node.name),
		"type": node.get_class(),
	}
	var script = node.get_script()
	if script != null and script is Script:
		out["script"] = script.resource_path
	if node.get_child_count() > 0:
		out["children"] = node.get_child_count()
	return out


func _node_properties(node: Node) -> Dictionary:
	var out := {}
	for prop in node.get_property_list():
		var usage: int = int(prop.get("usage", 0))
		if usage & PROPERTY_USAGE_CATEGORY or usage & PROPERTY_USAGE_GROUP or usage & PROPERTY_USAGE_SUBGROUP:
			continue
		if not (usage & PROPERTY_USAGE_STORAGE or usage & PROPERTY_USAGE_EDITOR):
			continue
		var name := String(prop.get("name", ""))
		if name.begins_with("_") or name.begins_with("metadata/"):
			continue
		out[name] = _variant_to_json(node.get(name))
		if out.size() >= MAX_SERIALIZED_PROPS:
			out["…"] = "(truncated at %d properties)" % MAX_SERIALIZED_PROPS
			break
	return out


func _variant_to_json(value: Variant) -> Variant:
	match typeof(value):
		TYPE_VECTOR2, TYPE_VECTOR2I:
			var v: Variant = value
			return [v.x, v.y]
		TYPE_VECTOR3, TYPE_VECTOR3I:
			var v: Variant = value
			return [v.x, v.y, v.z]
		TYPE_VECTOR4:
			var v: Variant = value
			return [v.x, v.y, v.z, v.w]
		TYPE_RECT2:
			var r: Rect2 = value
			return [r.position.x, r.position.y, r.size.x, r.size.y]
		TYPE_COLOR:
			var c: Color = value
			return "#%02x%02x%02x%02x" % [c.r8, c.g8, c.b8, c.a8]
		TYPE_NODE_PATH, TYPE_STRING_NAME:
			return String(value)
		TYPE_OBJECT:
			var obj: Object = value
			if obj is Resource:
				var res: Resource = obj
				return res.resource_path if not res.resource_path.is_empty() else "<%s>" % res.get_class()
			if obj is Node:
				return _path_from_root(EditorInterface.get_edited_scene_root(), obj)
			return null
		TYPE_CALLABLE, TYPE_SIGNAL:
			return null
		TYPE_DICTIONARY, TYPE_ARRAY:
			return value
		_:
			return value


func _json_to_variant(value: Variant) -> Variant:
	if value is Array:
		var arr: Array = value
		if arr.size() == 2:
			var all_numeric := true
			for item in arr:
				var t := typeof(item)
				if t != TYPE_FLOAT and t != TYPE_INT:
					all_numeric = false
					break
			if all_numeric:
				return Vector2(arr[0], arr[1])
	return value


# ---- Small helpers ------------------------------------------------------------------


func _resolve_node(root: Node, path: String) -> Node:
	if path.is_empty() or path == ".":
		return root
	return root.get_node_or_null(path)


func _path_from_root(root: Node, node: Node) -> String:
	if root == null:
		return str(node.get_path())
	if node == root:
		return "."
	var rel := root.get_path_to(node)
	return String(rel)


func _unique_child_name(parent: Node, desired: String) -> String:
	if desired.is_empty():
		desired = "Node"
	if parent.get_node_or_null(desired) == null:
		return desired
	var i := 2
	while parent.get_node_or_null("%s%d" % [desired, i]) != null:
		i += 1
	return "%s%d" % [desired, i]


func _selection_paths() -> Array:
	var out: Array = []
	var selection := EditorInterface.get_selection()
	if selection == null:
		return out
	var root := EditorInterface.get_edited_scene_root()
	for node in selection.get_selected_nodes():
		out.append(_path_from_root(root, node))
	return out


func _find_child_of_class(node: Node, cls: String) -> Node:
	if node.get_class() == cls:
		return node
	for child in node.get_children():
		var found := _find_child_of_class(child, cls)
		if found != null:
			return found
	return null


func _vec2i(value: Variant) -> Vector2i:
	if value is Array and (value as Array).size() >= 2:
		return Vector2i(int((value as Array)[0]), int((value as Array)[1]))
	return Vector2i.ZERO


func _to_res_path(path: String) -> String:
	var p := path.strip_edges()
	if p.is_empty():
		return ""
	if p.begins_with("res://"):
		return p
	var root := ProjectSettings.globalize_path("res://")
	if p.begins_with(root):
		return ProjectSettings.localize_path(p)
	return ""


