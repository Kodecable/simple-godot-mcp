@tool
extends RefCounted
## godot_edit_scene instance_scene self test. Creates a child scene whose root
## has non-default properties and a script, instances it into a parent scene
## and checks that the saved parent stores only a plain instance: none of the
## child root's own properties, and no extra script ext_resource.
##
## run() returns {completed: true, failures: [...]}; anything else (e.g. the
## test aborted on a script error) counts as a failure for the runner.

const Ops := preload("res://addons/simple_godot_mcp/bridge/ops_scene.gd")
const DIR := "res://_selftest_inst"
const SCRIPT_PATH := DIR + "/overlay.gd"
const CHILD_PATH := DIR + "/child.tscn"
const PARENT_PATH := DIR + "/parent.tscn"
## Set on the child root; none may reappear as an override in the parent.
const CHILD_ROOT_PROPS := ["visible", "anchor_right", "anchor_bottom", "focus_mode", "script"]

var _failures: Array = []


func run(host: Node, _sync) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(DIR))
	_write(SCRIPT_PATH, "extends Control\n")
	var fs := EditorInterface.get_resource_filesystem()
	fs.scan()
	while fs.is_scanning():
		await host.get_tree().process_frame

	var ops = Ops.new()
	var child = await ops.op_edit({ "scene": CHILD_PATH, "ops": [
		{ "op": "create_scene", "root_type": "Control", "name": "Overlay", "scene": CHILD_PATH },
		{ "op": "set_properties", "node": ".", "properties": {
			"visible": false, "anchor_right": 1.0, "anchor_bottom": 1.0, "focus_mode": 2 } },
		{ "op": "attach_script", "node": ".", "script": SCRIPT_PATH },
	] })
	_check(bool(child.get("ok", false)), "creating the child scene failed: " + str(child))

	var parent = await ops.op_edit({ "scene": PARENT_PATH, "ops": [
		{ "op": "create_scene", "root_type": "Control", "name": "Parent", "scene": PARENT_PATH },
		{ "op": "instance_scene", "parent": ".", "scene": CHILD_PATH, "name": "Overlay" },
	] })
	_check(bool(parent.get("ok", false)), "instancing into the parent failed: " + str(parent))

	var text := FileAccess.get_file_as_string(PARENT_PATH)
	_check(text.contains('instance=ExtResource('), "parent has no instanced node:\n" + text)
	_check(not text.contains('path="%s"' % SCRIPT_PATH), "parent got its own ext_resource for the child's script:\n" + text)
	var overrides := _instance_overrides(text, "Overlay")
	for prop in CHILD_ROOT_PROPS:
		_check(not overrides.has(prop), "parent overrides the child root's %s: %s" % [prop, str(overrides)])

	_cleanup()
	return { "completed": true, "failures": _failures }


## Property names written under the [node name="<node_name>" ...] section.
func _instance_overrides(text: String, node_name: String) -> Array:
	var out: Array = []
	var inside := false
	for line in text.split("\n"):
		if line.begins_with("["):
			inside = line.begins_with('[node name="%s"' % node_name)
		elif inside and line.contains(" = "):
			out.append(line.get_slice(" = ", 0))
	return out


func _write(path: String, content: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(content)
	file.close()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)


func _cleanup() -> void:
	# Close both test tabs first, or the editor saves them back into the
	# deleted files later (on run or at shutdown).
	for path in [PARENT_PATH, CHILD_PATH]:
		if EditorInterface.get_open_scenes().has(path):
			EditorInterface.open_scene_from_path(path)
			EditorInterface.close_scene()
	for file_name in DirAccess.get_files_at(DIR):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR.path_join(file_name)))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR))
	EditorInterface.get_resource_filesystem().scan()
