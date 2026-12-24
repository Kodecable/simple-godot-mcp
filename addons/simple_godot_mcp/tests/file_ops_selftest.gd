@tool
extends RefCounted
## godot_file_ops move / delete self test.
##
## Covers:
## - move: dry_run, file move with .uid companion, res:// reference rewriting in
##   .tscn and .gd (with path-boundary protection), folder move + empty dir
##   cleanup, protected path refusal.
## - delete: refuses still-referenced files and reports references, dry_run,
##   deletes unreferenced file with its .uid companion and closes open tabs,
##   force=true deletes referenced file, refuses protected paths & directories.
##
## Run with:
##   SIMPLE_GODOT_MCP_SELFTEST=file_ops godot --headless -e --path examples/dev-project

const FileOps := preload("res://addons/simple_godot_mcp/bridge/file_ops.gd")
const DIR := "res://_selftest_file_ops"

var _failures: Array = []


func run(host: Node, sync) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(DIR + "/sub"))
	var script_a := DIR + "/sub/hero.gd"
	var script_b := DIR + "/sub/hero.gd2" # boundary check: must not be rewritten when hero.gd moves
	var scene_ref := DIR + "/level.tscn"
	var script_ref := DIR + "/loader.gd"
	var unused_script := DIR + "/unused.gd"

	_write(script_a, "extends Node\n")
	_write(script_b, "extends Node\n")
	_write(scene_ref, '[gd_scene format=3]\n\n[ext_resource type="Script" path="%s" id="1"]\n\n[node name="Level" type="Node"]\nscript = ExtResource("1")\n' % script_a)
	_write(script_ref, 'extends Node\nconst A := preload("%s")\nconst B := "%s"\n' % [script_a, script_b])
	_write(unused_script, "extends Node\n")

	var fs := EditorInterface.get_resource_filesystem()
	fs.scan()
	while fs.is_scanning():
		await host.get_tree().process_frame

	var ops = FileOps.new(sync)

	# 1. Protected path refusal (including traversal variants, parent dirs, and .git).
	for bad_src in ["res://project.godot", "res://./project.godot", "res://addons/./simple_godot_mcp/plugin.gd", "res://addons", "res://.git"]:
		var bad_move: Dictionary = ops.move([{ "from": bad_src, "to": DIR + "/stolen" }])
		_check(not bool(bad_move.get("ok", false)), "move of protected path '%s' should be refused" % bad_src)
	var bad_del: Dictionary = ops.delete(["res://./project.godot"], true, false, false)
	_check(not bool(bad_del.get("ok", false)), "delete of res://./project.godot should be refused")
	var bad_dir_del: Dictionary = ops.delete([DIR + "/sub"], true, false, false)
	_check(not bool(bad_dir_del.get("ok", false)), "delete of directory should be refused")

	# 2. Move dry_run changes nothing on disk.
	var moved_a := DIR + "/sub/player_renamed.gd"
	var dry_move: Dictionary = ops.move([{ "from": script_a, "to": moved_a }], false, true)
	_check(bool(dry_move.get("ok", false)) and bool(dry_move.get("dry_run", false)), "dry_run move failed: " + str(dry_move))
	_check(FileAccess.file_exists(script_a) and not FileAccess.file_exists(moved_a), "dry_run move touched disk")
	var dry_rewritten: Array = dry_move.get("rewritten_files", [])
	_check(dry_rewritten.has(scene_ref) and dry_rewritten.has(script_ref), "dry_run missed rewritten files: " + str(dry_rewritten))

	# 3. Real file move: carries .uid, rewrites res:// references, respects path boundary.
	var move_res: Dictionary = ops.move([{ "from": script_a, "to": moved_a }])
	_check(bool(move_res.get("ok", false)), "file move failed: " + str(move_res))
	_check(not FileAccess.file_exists(script_a) and FileAccess.file_exists(moved_a), "moved file missing at destination")
	_check(not FileAccess.file_exists(script_a + ".uid") and FileAccess.file_exists(moved_a + ".uid"), ".uid companion did not move")
	var scene_text := FileAccess.get_file_as_string(scene_ref)
	_check(scene_text.contains(moved_a) and not scene_text.contains(script_a), "scene reference not rewritten:\n" + scene_text)
	var loader_text := FileAccess.get_file_as_string(script_ref)
	_check(loader_text.contains('preload("%s")' % moved_a), "script preload reference not rewritten:\n" + loader_text)
	_check(loader_text.contains('"%s"' % script_b), "path-boundary check failed (hero.gd2 was corrupted):\n" + loader_text)

	# 4. Folder move: moves all files inside, rewrites references, cleans up empty source dir.
	var folder_res: Dictionary = ops.move([{ "from": DIR + "/sub", "to": DIR + "/actors" }])
	_check(bool(folder_res.get("ok", false)), "folder move failed: " + str(folder_res))
	var moved_in_folder := DIR + "/actors/player_renamed.gd"
	_check(FileAccess.file_exists(moved_in_folder), "file missing after folder move")
	_check(not DirAccess.dir_exists_absolute(ProjectSettings.globalize_path(DIR + "/sub")), "old empty folder was not removed")
	var scene_after_folder := FileAccess.get_file_as_string(scene_ref)
	_check(scene_after_folder.contains(moved_in_folder), "scene reference not rewritten after folder move:\n" + scene_after_folder)

	# 5. Delete refuses still-referenced file and reports references.
	var refused_del: Dictionary = ops.delete([moved_in_folder], false, false, false)
	_check(not bool(refused_del.get("ok", false)), "delete of referenced file should be refused")
	var refs: Dictionary = refused_del.get("references", {})
	_check(refs.has(moved_in_folder), "refused delete did not report references: " + str(refused_del))

	# 6. Delete unreferenced open script: closes tab, removes file + .uid.
	var unused_res := ResourceLoader.load(unused_script)
	if unused_res is Script:
		EditorInterface.edit_script(unused_res as Script, -1, 0, false)
	var del_ok: Dictionary = ops.delete([unused_script], false, false, false)
	_check(bool(del_ok.get("ok", false)), "delete of unreferenced file failed: " + str(del_ok))
	_check(not FileAccess.file_exists(unused_script), "deleted file still exists")
	_check(not FileAccess.file_exists(unused_script + ".uid"), "deleted file .uid companion still exists")
	_check(not sync.open_script_paths().has(unused_script), "deleted script tab remained open")

	# 7. Delete with force=true deletes even when referenced.
	var forced_del: Dictionary = ops.delete([moved_in_folder], true, false, false)
	_check(bool(forced_del.get("ok", false)), "forced delete failed: " + str(forced_del))
	_check(not FileAccess.file_exists(moved_in_folder), "forced-deleted file still exists")

	# 8. Move imported asset with .import companion: .import must move to the NEW
	#    path with updated source_file and NOT be recreated at the old path.
	var asset_old := DIR + "/tex.png"
	var asset_new := DIR + "/tex_moved.png"
	_write(asset_old, "fake-png")
	_write(asset_old + ".import", '[remap]\nimporter="texture"\n\n[deps]\nsource_file="%s"\n' % asset_old)
	var imp_move: Dictionary = ops.move([{ "from": asset_old, "to": asset_new }])
	_check(bool(imp_move.get("ok", false)), "move of imported asset failed: " + str(imp_move))
	_check(not FileAccess.file_exists(asset_old + ".import"), "old .import file was recreated at old path")
	_check(FileAccess.file_exists(asset_new + ".import"), "new .import file missing")
	var new_imp_text := FileAccess.get_file_as_string(asset_new + ".import")
	_check(new_imp_text.contains('source_file="%s"' % asset_new), "new .import still points to old source_file:\n" + new_imp_text)

	# 9. Move empty folder: destination folder must exist and source folder removed.
	var empty_src := DIR + "/empty_src"
	var empty_dst := DIR + "/empty_dst"
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(empty_src))
	var empty_move: Dictionary = ops.move([{ "from": empty_src, "to": empty_dst }])
	_check(bool(empty_move.get("ok", false)), "move of empty folder failed: " + str(empty_move))
	_check(DirAccess.dir_exists_absolute(ProjectSettings.globalize_path(empty_dst)), "empty folder destination was not created")
	_check(not DirAccess.dir_exists_absolute(ProjectSettings.globalize_path(empty_src)), "empty folder source was not removed")

	# 10. Unicode & preceding boundary checks.
	var bound_text := 'preload("res://a.gd") "myres://a.gd" "res://a.gd中文"'
	var bound_out := FileOps._replace_res_path(bound_text, "res://a.gd", "res://b.gd")
	_check(bound_out == 'preload("res://b.gd") "myres://a.gd" "res://a.gd中文"',
		"boundary replacement wrong: " + bound_out)

	_cleanup()
	return { "completed": true, "failures": _failures }


func _write(path: String, content: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(content)
	file.close()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)


func _cleanup() -> void:
	_rm_rf(ProjectSettings.globalize_path(DIR))
	EditorInterface.get_resource_filesystem().scan()


func _rm_rf(abs_dir: String) -> void:
	if not DirAccess.dir_exists_absolute(abs_dir):
		return
	var dir := DirAccess.open(abs_dir)
	if dir == null:
		return
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if entry != "." and entry != "..":
			var p := abs_dir.path_join(entry)
			if dir.current_is_dir():
				_rm_rf(p)
			else:
				DirAccess.remove_absolute(p)
		entry = dir.get_next()
	dir.list_dir_end()
	DirAccess.remove_absolute(abs_dir)
