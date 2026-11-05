@tool
extends RefCounted
## Scene editing tools (7): inspect trees, batch-edit nodes, offscreen
## previews, tilemaps, animations, resources, project settings. Thin wrappers
## over bridge/ops_scene.gd and bridge/ops_misc.gd; scene tools auto-open the
## target scene and auto-save after edits.

const S := preload("res://addons/simple_godot_mcp/tools/schema.gd")
const Result := preload("res://addons/simple_godot_mcp/mcp/result.gd")

const SCENE_DESC := "res:// path of the scene (e.g. 'res://levels/level_1.tscn'). Omit to use the scene currently open in the editor."

var _scene_ops
var _misc_ops
var _host: Node  # parent for offscreen preview viewports


func _init(scene_ops, misc_ops, host: Node) -> void:
	_scene_ops = scene_ops
	_misc_ops = misc_ops
	_host = host


func definitions() -> Array:
	return [
		{
			"name": "godot_scene_tree",
			"description": "Read a Godot scene's node tree: node paths, types, scripts, and optionally one node's properties. The target scene is opened in the editor automatically if not current. Use before editing to learn paths and after editing to verify.",
			"inputSchema": S.object({
				"scene": S.string(SCENE_DESC),
				"node": S.string("Focus node (path from scene root): returns its properties and subtree only"),
				"depth": S.number("Max tree depth. Default 8"),
			}),
			"handler": _scene_tree,
		},
		{
			"name": "godot_edit_scene",
			"description": "Apply a batch of node operations to a scene in one step, then save it. Ops run in order; the first failure stops the batch and reports which op failed (earlier ops stay applied). Use create_scene as the first op to start a brand-new scene (pass scene: 'res://new_path.tscn'). Create .gd scripts as plain files first, then attach_script.",
			"inputSchema": S.object({
				"scene": S.string(SCENE_DESC + " Required with create_scene."),
				"ops": S.array(_edit_op_schema(), "Operations applied in order", 1),
			}, ["ops"]),
			"handler": _edit_scene,
		},
		{
			"name": "godot_scene_preview",
			"description": "Render a scene offscreen and return the PNG — verify scene edits visually WITHOUT running the game. 2D scenes render their full rect; cameras apply.",
			"inputSchema": S.object({
				"scene": S.string(SCENE_DESC),
				"width": S.number("Viewport width. Default 1152"),
				"height": S.number("Viewport height. Default 648"),
			}),
			"handler": _scene_preview,
		},
		{
			"name": "godot_tilemap_edit",
			"description": "Edit TileMapLayer cells: set/erase single cells, fill rects, clear. First inspect the layer (godot_scene_tree) to learn its tileset sources; atlas coords pick the tile within a source.",
			"inputSchema": S.object({
				"node": S.string("TileMapLayer node path from scene root"),
				"ops": S.array(S.object({
					"op": S.choice(["set_cell", "fill_rect", "erase_cell", "erase_rect", "clear"]),
					"coords": S.vec(2, "[x, y] (set_cell, erase_cell)"),
					"from": S.vec(2, "[x, y] (fill_rect, erase_rect)"),
					"to": S.vec(2, "[x, y] (fill_rect, erase_rect)"),
					"source": S.number("TileSet source id (set_cell, fill_rect)"),
					"atlas": S.vec(2, "[x, y] atlas cell coords (set_cell, fill_rect)"),
				}, ["op"]), "", 1),
			}, ["node", "ops"]),
			"handler": _tilemap_edit,
		},
		{
			"name": "godot_anim_edit",
			"description": "Edit an AnimationPlayer's library: create/remove animations, add value tracks (property keyframes), set looping, set autoplay. Track path is 'NodePath:property' relative to the AnimationPlayer's root_node.",
			"inputSchema": S.object({
				"player": S.string("AnimationPlayer node path from scene root"),
				"ops": S.array(S.object({
					"op": S.choice(["create_animation", "remove_animation", "add_value_track", "set_loop", "set_autoplay"]),
					"name": S.string("create_animation: animation name"),
					"animation": S.string("remove_animation / add_value_track / set_loop / set_autoplay: animation name"),
					"length": S.number("create_animation: seconds. Default 1"),
					"loop": S.boolean("create_animation / set_loop"),
					"path": S.string("add_value_track: e.g. 'Sprite:position' or '.:modulate'"),
					"times": S.array(S.number(), "add_value_track: keyframe times"),
					"values": S.array(S.any(), "add_value_track: keyframe values"),
					"update_mode": S.string("add_value_track: 'discrete' | 'continuous' (default)"),
				}, ["op"]), "", 1),
			}, ["player", "ops"]),
			"handler": _anim_edit,
		},
		{
			"name": "godot_resource",
			"description": "Manage .tres/.res resources (materials, curves, shapes, gradients, custom resources): create with properties, load and inspect, update properties and save, duplicate. For scripts and scenes use plain file edits and godot_edit_scene.",
			"inputSchema": S.object({
				"action": S.choice(["create", "load", "set", "duplicate"]),
				"path": S.string("res:// resource path"),
				"type": S.string("Class for create, e.g. 'LabelSettings', 'RectangleShape2D'"),
				"properties": S.map(),
				"new_path": S.string("Destination for duplicate"),
			}, ["action", "path"]),
			"handler": _resource,
		},
		{
			"name": "godot_project_settings",
			"description": "Read/write project.godot settings and common conveniences: get/set arbitrary keys, set the main scene, add/remove autoloads, define input actions. Keys are 'category/name' (e.g. 'physics/common/physics_ticks_per_second').",
			"inputSchema": S.object({
				"action": S.choice(["get", "list", "set", "set_main_scene", "add_autoload", "remove_autoload", "set_input_action"]),
				"key": S.string(),
				"value": S.any(),
				"category": S.string("For list: 'input', 'physics', 'autoload'…"),
				"path": S.string("res:// path for set_main_scene / add_autoload"),
				"name": S.string("Autoload or input action name"),
				"events": S.array(S.object({
					"type": S.choice(["key"]),
					"key": S.string("e.g. 'space', 'up', 'W'"),
				}, ["type", "key"]), "For set_input_action"),
			}, ["action"]),
			"handler": _project_settings,
		},
	]


func _edit_op_schema() -> Dictionary:
	return S.object({
		"op": S.choice(["create_scene", "add_node", "remove_node", "rename_node", "reparent_node", "move_child", "set_properties", "instance_scene", "attach_script", "connect_signal"]),
		"node": S.string("Target node path from scene root (remove/rename/reparent/move_child/set_properties/attach_script; emitter for connect_signal)"),
		"type": S.string("add_node: Godot class name, e.g. 'Sprite2D'"),
		"name": S.string("add_node / instance_scene: node name; create_scene: root name"),
		"root_type": S.string("create_scene: root node class. Default 'Node2D'"),
		"parent": S.string("add_node / reparent_node / instance_scene: parent path from scene root ('.' = root)"),
		"index": S.number("add_node / reparent_node / move_child: position among siblings"),
		"new_name": S.string("rename_node"),
		"keep_transform": S.boolean("reparent_node: preserve global transform. Default true"),
		"properties": S.map("add_node / instance_scene / set_properties: values are coerced to the property's type: [x,y]→Vector2, [x,y,z]→Vector3, '#rrggbb'→Color, numbers/strings/bools as-is. An unknown property fails the op (add_node / instance_scene then add nothing)"),
		"scene": S.string("instance_scene: res:// path of the scene to instance"),
		"script": S.string("attach_script / add_node: res:// path of an existing .gd file (add_node attaches it before applying properties, so script-defined properties can be set in the same op)"),
		"signal": S.string("connect_signal: signal name"),
		"method": S.string("connect_signal: handler method name"),
		"target": S.string("connect_signal: node holding the method. Default: the emitting node"),
		"binds": S.array(S.any(), "connect_signal: bound arguments"),
	}, ["op"])


func _scene_args(args: Dictionary, keys: Array) -> Dictionary:
	var out := {}
	for key in keys:
		if args.has(key) and args[key] != null:
			out[key] = args[key]
	return out


func _scene_tree(args: Dictionary) -> Dictionary:
	return Result.from_op(await _scene_ops.op_tree(_scene_args(args, ["scene", "node", "depth"])))


func _edit_scene(args: Dictionary) -> Dictionary:
	var reply: Dictionary = await _scene_ops.op_edit(_scene_args(args, ["scene", "ops"]))
	if not bool(reply.get("ok", false)):
		return Result.fail(str(reply.get("error", "scene.edit failed")))
	var results: Array = reply.get("results", [])
	var failed := 0
	for r in results:
		if typeof(r) == TYPE_DICTIONARY and (r as Dictionary).get("ok", true) == false:
			failed += 1
	var data := reply.duplicate()
	data.erase("ok")
	var summary := "Applied %d ops and saved" % results.size() if failed == 0 else "%d/%d ops failed" % [failed, results.size()]
	var out := Result.report(summary, data)
	out["isError"] = failed > 0
	return out


func _scene_preview(args: Dictionary) -> Dictionary:
	var reply: Dictionary = await _scene_ops.op_preview(_scene_args(args, ["scene", "width", "height"]), _host)
	if not bool(reply.get("ok", false)):
		return Result.fail(str(reply.get("error", "scene.preview failed")))
	return Result.image_from_file(str(reply.get("path", "")), "Preview %sx%s: %s" % [reply.get("width"), reply.get("height"), reply.get("path")])


func _tilemap_edit(args: Dictionary) -> Dictionary:
	return Result.from_op(await _scene_ops.op_tilemap(_scene_args(args, ["node", "ops"])))


func _anim_edit(args: Dictionary) -> Dictionary:
	return Result.from_op(await _scene_ops.op_anim(_scene_args(args, ["player", "ops"])))


func _resource(args: Dictionary) -> Dictionary:
	return Result.from_op(_misc_ops.op_resource(args))


func _project_settings(args: Dictionary) -> Dictionary:
	return Result.from_op(_misc_ops.op_project(args))
