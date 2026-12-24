@tool
extends RefCounted
## EditorUndoRedoManager self test for ops_scene (op_edit, op_anim).
## Runs batches through OpsScene with the editor's undo manager, then invokes
## Undo / Redo on the scene's history and verifies the live tree reverts and
## re-applies cleanly.
##
## Run with:
##   SIMPLE_GODOT_MCP_SELFTEST=undo godot --headless -e --path examples/dev-project

const Ops := preload("res://addons/simple_godot_mcp/bridge/ops_scene.gd")
const DIR := "res://_selftest_undo"
const SCENE_PATH := DIR + "/undo_scene.tscn"

var _failures: Array = []


func run(host: Node, _sync) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(DIR))
	var fs := EditorInterface.get_resource_filesystem()
	fs.scan()
	while fs.is_scanning():
		await host.get_tree().process_frame

	var ur: EditorUndoRedoManager = (host as EditorPlugin).get_undo_redo()
	var ops = Ops.new(ur)

	# 1. Create base scene with an existing child to test rename/remove/reparent.
	var created = await ops.op_edit({ "scene": SCENE_PATH, "ops": [
		{ "op": "create_scene", "root_type": "Node2D", "name": "Root", "scene": SCENE_PATH },
		{ "op": "add_node", "parent": ".", "type": "Node2D", "name": "Keep", "properties": { "position": [10, 20] } },
		{ "op": "add_node", "parent": ".", "type": "Node2D", "name": "Holder" },
		{ "op": "add_node", "parent": ".", "type": "Node2D", "name": "Victim" },
	] })
	_check(bool(created.get("ok", false)), "base scene creation failed: " + str(created))
	_check(bool(created.get("undoable", false)), "base scene batch should be undoable")

	var root := EditorInterface.get_edited_scene_root()
	var history: UndoRedo = ur.get_history_undo_redo(ur.get_object_history_id(root))

	# 2. Run a multi-op edit batch and verify Undo -> Redo.
	var edited = await ops.op_edit({ "scene": SCENE_PATH, "ops": [
		{ "op": "add_node", "parent": ".", "type": "Sprite2D", "name": "Added", "properties": { "visible": false } },
		{ "op": "set_properties", "node": "Keep", "properties": { "position": [99, 88] } },
		{ "op": "rename_node", "node": "Keep", "new_name": "Renamed" },
		{ "op": "reparent_node", "node": "Renamed", "parent": "Holder", "keep_transform": false },
		{ "op": "remove_node", "node": "Victim" },
	] })
	_check(bool(edited.get("ok", false)), "edit batch failed: " + str(edited))
	_check(bool(edited.get("undoable", false)), "edit batch should be undoable")
	_check(root.get_node_or_null("Added") != null, "Added should exist after edit")
	_check(root.get_node_or_null("Holder/Renamed") != null, "Holder/Renamed should exist after edit")
	_check(root.get_node_or_null("Victim") == null, "Victim should be removed after edit")

	_check(history.undo(), "undo of edit batch returned false")
	_check(root.get_node_or_null("Added") == null, "Added should be gone after undo")
	var keep := root.get_node_or_null("Keep") as Node2D
	_check(keep != null, "Keep should be restored at root after undo")
	if keep != null:
		_check(keep.position == Vector2(10, 20), "Keep.position should revert to (10, 20), got %s" % str(keep.position))
		_check(keep.owner == root, "Keep.owner should remain root after undo")
	var victim := root.get_node_or_null("Victim")
	_check(victim != null, "Victim should be restored after undo")
	if victim != null:
		_check(victim.owner == root, "Victim.owner should be restored to root after undo")

	_check(history.redo(), "redo of edit batch returned false")
	_check(root.get_node_or_null("Added") != null, "Added should return after redo")
	var renamed := root.get_node_or_null("Holder/Renamed") as Node2D
	_check(renamed != null, "Holder/Renamed should return after redo")
	if renamed != null:
		_check(renamed.position == Vector2(99, 88), "Renamed.position should be (99, 88) after redo, got %s" % str(renamed.position))
	_check(root.get_node_or_null("Victim") == null, "Victim should be removed again after redo")

	# 3. Verify op_anim Undo -> Redo.
	var add_ap = await ops.op_edit({ "scene": SCENE_PATH, "ops": [
		{ "op": "add_node", "parent": ".", "type": "AnimationPlayer", "name": "Anim" },
	] })
	_check(bool(add_ap.get("ok", false)), "adding AnimationPlayer failed: " + str(add_ap))

	var anim_res = await ops.op_anim({ "scene": SCENE_PATH, "player": "Anim", "ops": [
		{ "op": "create_animation", "name": "fade", "length": 0.5, "loop": true },
		{ "op": "add_value_track", "animation": "fade", "path": "Added:visible", "times": [0.0, 0.5], "values": [true, false] },
		{ "op": "set_autoplay", "animation": "fade" },
	] })
	_check(bool(anim_res.get("ok", false)), "op_anim failed: " + str(anim_res))
	_check(bool(anim_res.get("undoable", false)), "op_anim should be undoable")

	var ap := root.get_node("Anim") as AnimationPlayer
	_check(ap.has_animation("fade"), "fade animation should exist after op_anim")
	_check(ap.autoplay == "fade", "autoplay should be fade after op_anim")

	_check(history.undo(), "undo of op_anim returned false")
	_check(not ap.has_animation("fade"), "fade animation should be gone after undo")
	_check(ap.autoplay == "", "autoplay should be cleared after undo")

	_check(history.redo(), "redo of op_anim returned false")
	_check(ap.has_animation("fade"), "fade animation should return after redo")
	_check(ap.autoplay == "fade", "autoplay should be fade again after redo")

	# 4. Verify op_tilemap Undo -> Redo (both empty->non-empty and non-empty->modified).
	var add_tm = await ops.op_edit({ "scene": SCENE_PATH, "ops": [
		{ "op": "add_node", "parent": ".", "type": "TileMapLayer", "name": "Map" },
	] })
	_check(bool(add_tm.get("ok", false)), "adding TileMapLayer failed: " + str(add_tm))
	var map := root.get_node("Map") as TileMapLayer
	var tm_res = await ops.op_tilemap({ "scene": SCENE_PATH, "node": "Map", "ops": [
		{ "op": "set_cell", "coords": [1, 2], "source": 0, "atlas": [0, 0] },
		{ "op": "fill_rect", "from": [0, 0], "to": [1, 1], "source": 0, "atlas": [0, 0] },
	] })
	_check(bool(tm_res.get("ok", false)), "op_tilemap failed: " + str(tm_res))
	_check(bool(tm_res.get("undoable", false)), "op_tilemap should be undoable")
	_check(map.get_used_cells().size() == 5, "op_tilemap expected 5 cells, got %d" % map.get_used_cells().size())

	_check(history.undo(), "undo of op_tilemap returned false")
	_check(map.get_used_cells().is_empty(), "op_tilemap undo did not clear cells: %s" % str(map.get_used_cells()))
	_check(history.redo(), "redo of op_tilemap returned false")
	_check(map.get_used_cells().size() == 5, "op_tilemap redo expected 5 cells, got %d" % map.get_used_cells().size())

	var tm_res2 = await ops.op_tilemap({ "scene": SCENE_PATH, "node": "Map", "ops": [
		{ "op": "erase_cell", "coords": [1, 2] },
	] })
	_check(bool(tm_res2.get("ok", false)), "op_tilemap erase failed: " + str(tm_res2))
	_check(map.get_used_cells().size() == 4, "op_tilemap erase expected 4 cells, got %d" % map.get_used_cells().size())
	_check(history.undo(), "undo of op_tilemap erase returned false")
	_check(map.get_used_cells().size() == 5, "op_tilemap erase undo expected 5 cells, got %d" % map.get_used_cells().size())

	_cleanup()
	return { "completed": true, "failures": _failures }


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)


func _cleanup() -> void:
	if EditorInterface.get_open_scenes().has(SCENE_PATH):
		EditorInterface.open_scene_from_path(SCENE_PATH)
		EditorInterface.close_scene()
	for file_name in DirAccess.get_files_at(DIR):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR.path_join(file_name)))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR))
	EditorInterface.get_resource_filesystem().scan()
