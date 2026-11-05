@tool
extends RefCounted
## godot_sync_files self test. Creates throwaway files under res://_selftest,
## opens them in the editor, changes them on disk behind the editor's back and
## checks that reload() picks the changes up, leaves untouched files alone and
## refuses to clobber unsaved editor changes unless forced.
##
## run() returns {completed: true, failures: [...]}; anything else (e.g. the
## test aborted on a script error) counts as a failure for the runner.

const DIR := "res://_selftest"
const SCRIPT_PATH := DIR + "/a.gd"
const SCENE_PATH := DIR + "/b.tscn"
const QUIET_SCRIPT_PATH := DIR + "/quiet.gd"
const GONE_SCRIPT_PATH := DIR + "/gone.gd"
const GONE_SCENE_PATH := DIR + "/gone.tscn"
const DIRTY_GONE_SCENE_PATH := DIR + "/dirty_gone.tscn"
const DIRTY_SCRIPT_PATH := DIR + "/dirty.gd"
const CLEAN_SCRIPT_PATH := DIR + "/clean.gd"
const AUTO_RELOAD_SETTING := "text_editor/behavior/files/auto_reload_scripts_on_external_change"
const SCENE_BASE := '[gd_scene format=3]\n\n[node name="B" type="Node2D"]\n'

var _failures: Array = []


func run(host: Node, sync) -> Dictionary:
	# Auto reload OFF is the editor default and the case where the editor asks
	# before reloading, so that is what must never happen. Restored at the end.
	var settings := EditorInterface.get_editor_settings()
	var original_auto_reload: Variant = settings.get_setting(AUTO_RELOAD_SETTING)
	settings.set_setting(AUTO_RELOAD_SETTING, false)

	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(DIR))
	_write(SCRIPT_PATH, "extends Node\nvar v := 1\n")
	_write(QUIET_SCRIPT_PATH, "extends Node\nvar quiet := true\n")
	_write(SCENE_PATH, SCENE_BASE)
	var fs := EditorInterface.get_resource_filesystem()
	fs.scan()
	while fs.is_scanning():
		await host.get_tree().process_frame

	EditorInterface.open_scene_from_path(SCENE_PATH)
	EditorInterface.edit_script(load(SCRIPT_PATH))
	EditorInterface.edit_script(load(QUIET_SCRIPT_PATH))
	await _frames(host, 20)
	sync.snapshot_missing()

	# 1. Nothing changed: reload() with no paths must touch nothing.
	var idle: Dictionary = sync.reload([])
	_check(idle["reloaded_scenes"].is_empty(), "idle reload touched scenes: %s" % str(idle["reloaded_scenes"]))
	_check(idle["reloaded_scripts"].is_empty(), "idle reload touched scripts: %s" % str(idle["reloaded_scripts"]))
	_check(not idle.has("conflicts"), "idle reload reported conflicts")

	# 2. Change a scene and a script on disk. Wait out the one-second mtime
	#    resolution first so the editor's own check sees the change too (the
	#    official reload route); step 8 covers the same-second case.
	await host.get_tree().create_timer(1.2).timeout
	_write(SCRIPT_PATH, "extends Node\nvar v := 2\n")
	_write(SCENE_PATH, SCENE_BASE + '\n[node name="C" type="Node2D" parent="."]\n')
	var changed: Dictionary = sync.reload([])
	_check(changed["reloaded_scenes"] == [SCENE_PATH], "scene not reloaded: %s" % str(changed["reloaded_scenes"]))
	_check(changed["reloaded_scripts"] == [SCRIPT_PATH], "script not reloaded (or the untouched one was): %s" % str(changed["reloaded_scripts"]))
	await _frames(host, 10)
	var root := EditorInterface.get_edited_scene_root()
	_check(root != null and root.scene_file_path == SCENE_PATH, "edited scene is not b.tscn")
	_check(root != null and root.has_node("C"), "reloaded scene has no node C")
	_check((load(SCRIPT_PATH) as Script).source_code.contains("var v := 2"), "script resource still has the old source")
	_check(_tab_text_containing("var quiet").length() > 0, "untouched script tab went missing")
	_check(_tab_text_containing("var v := 2").length() > 0, "no editor tab shows the new script text")
	_check(_tab_text_containing("var v := 1").is_empty(), "an editor tab still shows the old script text")
	_check(settings.get_setting(AUTO_RELOAD_SETTING) == false, "the auto-reload editor setting was not restored")
	# What the editor does when its window regains focus: with a correct
	# "last modified" record per tab, it finds nothing to ask about.
	EditorInterface.get_script_editor().reload_open_files()
	await _frames(host, 5)
	_check(not _disk_dialog_visible(), "the editor's 'files changed on disk' dialog appeared after reload")

	# 3. Second reload: everything is in sync again.
	var again: Dictionary = sync.reload([])
	_check(again["reloaded_scenes"].is_empty() and again["reloaded_scripts"].is_empty(), "second reload still found changes: " + str(again))

	# 4. Explicit paths force a reload even when nothing changed.
	var forced: Dictionary = sync.reload([QUIET_SCRIPT_PATH])
	_check(forced["reloaded_scripts"] == [QUIET_SCRIPT_PATH], "explicit path not reloaded: %s" % str(forced["reloaded_scripts"]))

	# 5. save() snapshots, so a following reload() sees no changes.
	sync.save()
	var after_save: Dictionary = sync.reload([])
	_check(after_save["reloaded_scenes"].is_empty() and after_save["reloaded_scripts"].is_empty(), "reload after save found changes: " + str(after_save))

	# 6. Conflict, scene: unsaved editor changes + a different change on disk.
	EditorInterface.mark_scene_as_unsaved()
	_check(EditorInterface.get_unsaved_scenes().has(SCENE_PATH), "scene was not marked unsaved")
	_write(SCENE_PATH, SCENE_BASE + '\n[node name="D" type="Node2D" parent="."]\n')
	var scene_conflict: Dictionary = sync.reload([])
	_check(scene_conflict.get("conflicts", []) == [SCENE_PATH], "scene conflict not reported: " + str(scene_conflict))
	_check(scene_conflict["reloaded_scenes"].is_empty(), "conflicting scene was reloaded anyway")
	_check(not EditorInterface.get_edited_scene_root().has_node("D"), "conflicting scene picked up disk changes")
	var scene_forced: Dictionary = sync.reload([], true)
	await _frames(host, 10)
	_check(scene_forced["reloaded_scenes"] == [SCENE_PATH], "force did not reload the conflicting scene: " + str(scene_forced))
	_check(EditorInterface.get_edited_scene_root().has_node("D"), "forced reload did not load the disk version")

	# 7. Conflict, script: unsaved tab text + a different change on disk.
	var text_edit := _tab_text_edit_containing("var v := 2")
	_check(text_edit != null, "cannot find the a.gd tab")
	if text_edit != null:
		text_edit.insert_text_at_caret("# unsaved\n")
		await _frames(host, 5)
		_check(EditorInterface.get_script_editor().get_unsaved_files().has(SCRIPT_PATH), "script was not reported unsaved: " + str(EditorInterface.get_script_editor().get_unsaved_files()))
		_write(SCRIPT_PATH, "extends Node\nvar v := 3\n")
		var script_conflict: Dictionary = sync.reload([])
		_check(script_conflict.get("conflicts", []) == [SCRIPT_PATH], "script conflict not reported: " + str(script_conflict))
		_check(_tab_text_containing("# unsaved").length() > 0, "conflicting script tab lost its unsaved text")
		var script_forced: Dictionary = sync.reload([], true)
		_check(script_forced["reloaded_scripts"] == [SCRIPT_PATH], "force did not reload the conflicting script: " + str(script_forced))
		_check(_tab_text_containing("var v := 3").length() > 0 and _tab_text_containing("# unsaved").is_empty(), "forced reload did not replace the tab text")

	# 8. A deleted script: its tab is closed, and the editor has nothing to ask.
	_write(GONE_SCRIPT_PATH, "extends Node\nvar gone := true\n")
	fs.scan()
	while fs.is_scanning():
		await host.get_tree().process_frame
	EditorInterface.edit_script(load(GONE_SCRIPT_PATH))
	await _frames(host, 10)
	sync.snapshot_missing()
	_check(_tab_text_containing("var gone").length() > 0, "gone.gd was not opened")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(GONE_SCRIPT_PATH))
	var deleted: Dictionary = sync.reload([])
	await _frames(host, 5)
	_check(deleted.get("closed_scripts", []) == [GONE_SCRIPT_PATH], "deleted script not reported closed: " + str(deleted))
	_check(_tab_text_containing("var gone").is_empty(), "the deleted script's tab is still open")
	EditorInterface.get_script_editor().reload_open_files()
	await _frames(host, 5)
	_check(not _disk_dialog_visible(), "the editor's dialog appeared after a script was deleted")

	# 9. Mixed: one conflicting script (unsaved + changed on disk) and one clean
	#    changed script. The clean one is reloaded, the conflict is left alone.
	_write(DIRTY_SCRIPT_PATH, "extends Node\nvar dirty := 1\n")
	_write(CLEAN_SCRIPT_PATH, "extends Node\nvar clean := 1\n")
	fs.scan()
	while fs.is_scanning():
		await host.get_tree().process_frame
	EditorInterface.edit_script(load(DIRTY_SCRIPT_PATH))
	EditorInterface.edit_script(load(CLEAN_SCRIPT_PATH))
	await _frames(host, 10)
	sync.snapshot_missing()
	var dirty_edit := _tab_text_edit_containing("var dirty := 1")
	_check(dirty_edit != null, "cannot find the dirty.gd tab")
	if dirty_edit != null:
		dirty_edit.insert_text_at_caret("# mine\n")
		await _frames(host, 5)
		_write(DIRTY_SCRIPT_PATH, "extends Node\nvar dirty := 2\n")
		_write(CLEAN_SCRIPT_PATH, "extends Node\nvar clean := 2\n")
		var mixed: Dictionary = sync.reload([])
		await _frames(host, 5)
		_check(mixed.get("conflicts", []) == [DIRTY_SCRIPT_PATH], "mixed: conflict not reported: " + str(mixed))
		_check(mixed["reloaded_scripts"] == [CLEAN_SCRIPT_PATH], "mixed: clean script not reloaded: " + str(mixed["reloaded_scripts"]))
		_check(_tab_text_containing("var clean := 2").length() > 0, "mixed: the clean tab does not show the new text")
		_check(_tab_text_containing("# mine").length() > 0, "mixed: the conflicting tab lost its unsaved text")
	_check(settings.get_setting(AUTO_RELOAD_SETTING) == false, "the auto-reload setting was not restored after the mixed case")

	# 10. Deleted scenes. A clean background tab is closed (the current scene
	#     stays current) and a later save of all scenes does not write it back.
	#     One with unsaved changes is kept and reported, until force=true.
	_write(GONE_SCENE_PATH, SCENE_BASE)
	_write(DIRTY_GONE_SCENE_PATH, SCENE_BASE)
	fs.scan()
	while fs.is_scanning():
		await host.get_tree().process_frame
	EditorInterface.open_scene_from_path(GONE_SCENE_PATH)
	EditorInterface.open_scene_from_path(SCENE_PATH)
	await _frames(host, 10)
	sync.snapshot_missing()
	_check(EditorInterface.get_open_scenes().has(GONE_SCENE_PATH), "gone.tscn was not opened")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(GONE_SCENE_PATH))
	var gone_scene: Dictionary = sync.reload([])
	await _frames(host, 5)
	_check(gone_scene.get("closed_scenes", []) == [GONE_SCENE_PATH], "deleted scene not reported closed: " + str(gone_scene))
	_check(not gone_scene.has("deleted_scenes_still_open"), "clean deleted scene reported as still open: " + str(gone_scene))
	_check(not EditorInterface.get_open_scenes().has(GONE_SCENE_PATH), "the deleted scene's tab is still open")
	_check(EditorInterface.get_edited_scene_root() != null and EditorInterface.get_edited_scene_root().scene_file_path == SCENE_PATH,
		"closing a background tab changed the current scene")
	EditorInterface.save_all_scenes()
	await _frames(host, 5)
	_check(not FileAccess.file_exists(GONE_SCENE_PATH), "saving all scenes wrote the deleted scene back to disk")

	EditorInterface.open_scene_from_path(DIRTY_GONE_SCENE_PATH)
	await _frames(host, 10)
	sync.snapshot_missing()
	EditorInterface.mark_scene_as_unsaved()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(DIRTY_GONE_SCENE_PATH))
	var dirty_gone: Dictionary = sync.reload([])
	await _frames(host, 5)
	_check(dirty_gone.get("deleted_scenes_still_open", []) == [DIRTY_GONE_SCENE_PATH], "unsaved deleted scene not reported: " + str(dirty_gone))
	_check(dirty_gone.get("closed_scenes", []).is_empty(), "unsaved deleted scene was closed without force: " + str(dirty_gone))
	_check(EditorInterface.get_open_scenes().has(DIRTY_GONE_SCENE_PATH), "unsaved deleted scene's tab was closed without force")
	var dirty_forced: Dictionary = sync.reload([], true)
	await _frames(host, 5)
	_check(dirty_forced.get("closed_scenes", []) == [DIRTY_GONE_SCENE_PATH], "force did not close the unsaved deleted scene: " + str(dirty_forced))
	_check(not EditorInterface.get_open_scenes().has(DIRTY_GONE_SCENE_PATH), "the unsaved deleted scene's tab is still open after force")
	EditorInterface.open_scene_from_path(SCENE_PATH)  # _cleanup closes the current scene
	await _frames(host, 5)

	settings.set_setting(AUTO_RELOAD_SETTING, original_auto_reload)
	_cleanup()
	return { "completed": true, "failures": _failures }


func _tab_text_edit_containing(needle: String) -> TextEdit:
	for tab in EditorInterface.get_script_editor().get_open_script_editors():
		var text_edit := tab.get_base_editor() as TextEdit
		if text_edit != null and text_edit.text.contains(needle):
			return text_edit
	return null


func _tab_text_containing(needle: String) -> String:
	var text_edit := _tab_text_edit_containing(needle)
	return text_edit.text if text_edit != null else ""


## Is any confirmation dialog of the script editor showing? (Its "files are
## newer on disk" prompt is one.)
func _disk_dialog_visible() -> bool:
	for node in EditorInterface.get_script_editor().find_children("*", "ConfirmationDialog", true, false):
		if (node as Window).visible:
			return true
	return false


func _write(path: String, content: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(content)
	file.close()


func _frames(host: Node, count: int) -> void:
	for i in range(count):
		await host.get_tree().process_frame


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)


func _cleanup() -> void:
	EditorInterface.close_scene()
	# Close the test tabs first (discarding the deliberately unsaved text),
	# or the editor tries to save them into the deleted files at shutdown.
	for path in [SCRIPT_PATH, QUIET_SCRIPT_PATH, GONE_SCRIPT_PATH, DIRTY_SCRIPT_PATH, CLEAN_SCRIPT_PATH]:
		EditorInterface.get_script_editor().close_file(path)
	# Everything in the throwaway dir, including the .uid files Godot generates.
	for file_name in DirAccess.get_files_at(DIR):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR.path_join(file_name)))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR))
	EditorInterface.get_resource_filesystem().scan()
