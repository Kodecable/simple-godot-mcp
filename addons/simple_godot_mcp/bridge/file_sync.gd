@tool
extends RefCounted
## Keeps the editor consistent with files an agent edits directly on disk.
##
## For every scene / script open in the editor it remembers an MD5 of the file
## as the editor last saw it (taken when the file first shows up as open, and
## refreshed on editor saves, on save() and after a reload). reload() compares
## those against the files now on disk: changed open scenes are reloaded and
## changed open scripts are re-read into their editor tabs.
##
## Hashes, not modification times: mtime has one-second resolution, so an
## edit right after a snapshot would go unnoticed.
##
## Scripts are reloaded through the script editor's own mechanism
## (reload_open_files — the code that runs when the editor window regains
## focus), so the editor's per-tab "last modified" record is updated too.
## Setting that text into a tab by hand would leave the record stale, and the
## editor would pop its "files changed on disk" dialog at the next focus.

const AUTO_RELOAD_SETTING := "text_editor/behavior/files/auto_reload_scripts_on_external_change"

var _hashes: Dictionary = {}  # res path -> md5 of the file as the editor knows it


# ---- Snapshots -------------------------------------------------------------------


## Record any open scene/script that has no snapshot yet. Cheap enough to call
## once a second; existing entries are left alone.
func snapshot_missing() -> void:
	for path in _open_scene_paths() + _open_script_paths():
		if not _hashes.has(path):
			_hashes[path] = _file_hash(path)


func note_saved(path: String) -> void:
	if path.begins_with("res://") and FileAccess.file_exists(path):
		_hashes[path] = _file_hash(path)


# ---- Actions ---------------------------------------------------------------------


## Flush unsaved scenes and scripts to disk and re-snapshot them.
func save() -> Dictionary:
	EditorInterface.save_all_scenes()
	EditorInterface.get_script_editor().save_all_scripts()
	for path in _open_scene_paths() + _open_script_paths():
		note_saved(path)
	return { "saved": true }


## Rescan the filesystem, then reload open scenes and re-read open scripts.
## With `paths` (res:// or absolute), exactly those open files are reloaded;
## without, every open scene/script whose file differs from its snapshot is.
##
## - Scripts whose file was deleted have their tab closed.
## - Scenes whose file was deleted have their tab closed too. A tab left open
##   would be written back to disk by the editor's next save of all scenes
##   (godot_sync_files save, or running the game with "save before running").
##   One with unsaved changes is kept and reported under
##   `deleted_scenes_still_open`, unless `force` is true.
## - A file that changed on disk AND has unsaved changes in the editor is a
##   conflict: it is left alone and reported under `conflicts` (reloading would
##   throw away the human's edits), unless `force` is true.
func reload(paths: Array, force := false) -> Dictionary:
	var explicit := {}
	var project_root := ProjectSettings.globalize_path("res://")
	for path_variant in paths:
		var path := str(path_variant)
		var res_path := ProjectSettings.localize_path(path) if path.begins_with(project_root) else path
		if res_path.begins_with("res://"):
			explicit[res_path] = true

	var fs := EditorInterface.get_resource_filesystem()
	for res_path in explicit.keys():
		fs.update_file(res_path)
	fs.scan()

	var unsaved_scenes := _as_set(EditorInterface.get_unsaved_scenes())
	var unsaved_scripts := _as_set(EditorInterface.get_script_editor().get_unsaved_files())
	var reloaded_scenes: Array = []
	var missing_scenes: Array = []
	var closed_scenes: Array = []
	var closed_scripts: Array = []
	var conflicts: Array = []
	var to_reload: Array = []  # Scripts to re-read
	var unchanged := 0

	var current_scene := _current_scene_path()
	for path in _open_scene_paths():
		# A deleted scene counts on every call, not just the first: its hash
		# stays "" once noted, so the snapshot check alone would skip it.
		var gone: bool = String(path).begins_with("res://") and not FileAccess.file_exists(path)
		if not gone and not _needs_reload(path, explicit):
			unchanged += 1
		elif gone:
			# The editor itself ignores deleted scenes and keeps the tab.
			if (force or not unsaved_scenes.has(path)) and _close_scene_tab(path):
				_hashes.erase(path)
				closed_scenes.append(path)
			else:
				missing_scenes.append(path)
				_hashes[path] = ""
		elif unsaved_scenes.has(path) and not force:
			conflicts.append(path)
		else:
			EditorInterface.reload_scene_from_path(path)
			_hashes[path] = _file_hash(path)
			reloaded_scenes.append(path)
	# Closing a background tab means switching to it first: switch back.
	if not closed_scenes.is_empty() and not closed_scenes.has(current_scene) \
			and _open_scene_paths().has(current_scene) and _current_scene_path() != current_scene:
		EditorInterface.open_scene_from_path(current_scene)

	var script_conflict := false
	for script: Script in _open_scripts():
		var path: String = script.resource_path
		if not _needs_reload(path, explicit):
			unchanged += 1
		elif unsaved_scripts.has(path) and not force:
			conflicts.append(path)
			script_conflict = true
		elif not FileAccess.file_exists(path):
			EditorInterface.get_script_editor().close_file(path)
			_hashes.erase(path)
			closed_scripts.append(path)
		else:
			to_reload.append(script)

	var reloaded_scripts := _reload_scripts(to_reload, unsaved_scripts, script_conflict)

	# Other resources the editor holds (a theme, a material...): refresh the cached
	# instance in place, or the editor keeps the old data and writes it back on its
	# next save of that resource. Only for explicit paths: they are not tracked.
	var reloaded_resources: Array = []
	var open_paths := _as_set(PackedStringArray(_open_scene_paths() + _open_script_paths()))
	for res_path in explicit.keys():
		if open_paths.has(res_path) or not ResourceLoader.has_cached(res_path) or not FileAccess.file_exists(res_path):
			continue
		if ResourceLoader.load(res_path, "", ResourceLoader.CACHE_MODE_REPLACE) != null:
			reloaded_resources.append(res_path)

	var out := {
		"rescanned": true,
		"paths": explicit.keys(),
		"reloaded_scenes": reloaded_scenes,
		"reloaded_scripts": reloaded_scripts,
		"reloaded_resources": reloaded_resources,
		"closed_scenes": closed_scenes,
		"closed_scripts": closed_scripts,
		"open_files_unchanged": unchanged,
	}
	if not missing_scenes.is_empty():
		out["deleted_scenes_still_open"] = missing_scenes
		out["deleted_scenes_note"] = "deleted on disk but open with unsaved editor changes; tab kept. The editor writes it back to disk on its next save of all scenes (godot_sync_files save, or godot_run with 'save before running'). Call reload again with force=true to close it and discard the changes."
	if not conflicts.is_empty():
		out["conflicts"] = conflicts
		out["conflicts_note"] = "changed on disk AND have unsaved editor changes; not reloaded. Decide which side wins: save in the editor (godot_sync_files save would overwrite the disk version) or call reload again with force=true to discard the editor's changes."
	return out


func forget(path: String) -> void:
	_hashes.erase(path)


func unsaved_paths() -> Dictionary:
	var out := _as_set(EditorInterface.get_unsaved_scenes())
	for p in EditorInterface.get_script_editor().get_unsaved_files():
		out[p] = true
	return out


func close_scene_tab(path: String) -> bool:
	return _close_scene_tab(path)


func open_scene_paths() -> Array:
	return _open_scene_paths()


func open_script_paths() -> Array:
	return _open_script_paths()


## Live text of every open script that has unsaved editor changes ({res_path: text}).
func unsaved_script_texts() -> Dictionary:
	var unsaved := _as_set(EditorInterface.get_script_editor().get_unsaved_files())
	var out := {}
	for script: Script in _open_scripts():
		var path: String = script.resource_path
		if unsaved.has(path):
			var te := _tab_text_edit(script)
			out[path] = te.text if te != null else script.source_code
	return out


# ---- Internals --------------------------------------------------------------------


func _needs_reload(path: String, explicit: Dictionary) -> bool:
	if explicit.has(path):
		return true
	if not _hashes.has(path):
		# Never snapshotted: nothing to compare against. Remember it now.
		_hashes[path] = _file_hash(path)
		return false
	return _file_hash(path) != _hashes[path]


## Re-read `scripts` from disk into their editor tabs. Returns their paths.
##
## Normal route: the script editor's own reload_open_files(), with the
## "auto reload on external change" editor setting switched on just for the
## call (so it never asks) and restored right after — the user's global
## setting is left as it was. That route would also prompt for any OTHER tab
## that is both changed and unsaved, so when such a conflict exists the
## scripts are re-opened instead (close + open again), which gives the tab a
## fresh "last modified" record without involving the dialog.
func _reload_scripts(scripts: Array, unsaved: Dictionary, other_conflict: bool) -> Array:
	var reloaded: Array = []
	if scripts.is_empty():
		return reloaded
	var script_editor := EditorInterface.get_script_editor()

	# Forced reloads discard unsaved edits: make those tabs clean first, or the
	# editor would ask about them.
	for script: Script in scripts:
		if unsaved.has(script.resource_path):
			var text_edit := _tab_text_edit(script)
			if text_edit != null:
				text_edit.tag_saved_version()

	if not other_conflict:
		var settings := EditorInterface.get_editor_settings()
		var previous: Variant = settings.get_setting(AUTO_RELOAD_SETTING)
		settings.set_setting(AUTO_RELOAD_SETTING, true)
		script_editor.reload_open_files()
		settings.set_setting(AUTO_RELOAD_SETTING, previous)

	for script: Script in scripts:
		var path: String = script.resource_path
		# The editor skips a file whose modified time did not change (one-second
		# resolution), so verify the result and fall back to re-opening.
		var disk_text := FileAccess.get_file_as_string(path)
		if other_conflict or script.source_code != disk_text:
			_reopen_script(script)
		_hashes[path] = _file_hash(path)
		reloaded.append(path)
	return reloaded


## Close a script's tab and open it again with the file's current content,
## keeping the caret. The SAME Script resource is updated (not a freshly
## loaded copy): nodes with that script attached share it.
func _reopen_script(script: Script) -> void:
	var path := script.resource_path
	var text_edit := _tab_text_edit(script)
	var line := text_edit.get_caret_line() if text_edit != null else 0
	var column := text_edit.get_caret_column() if text_edit != null else 0
	EditorInterface.get_script_editor().close_file(path)
	script.source_code = FileAccess.get_file_as_string(path)
	script.reload(true)
	EditorInterface.edit_script(script, -1, 0, false)
	var reopened := _tab_text_edit(script)
	if reopened != null:
		line = mini(line, reopened.get_line_count() - 1)
		reopened.set_caret_line(line)
		reopened.set_caret_column(mini(column, reopened.get_line(line).length()))


## The text editor of the tab showing `script`. The script editor API exposes
## no tab→resource link, so: parallel `get_open_scripts()` / tab lists when
## their sizes agree, else the tab whose text equals the script's source.
func _tab_text_edit(script: Script) -> TextEdit:
	var script_editor := EditorInterface.get_script_editor()
	var scripts := script_editor.get_open_scripts()
	var tabs := script_editor.get_open_script_editors()
	var index := scripts.find(script)
	if index >= 0 and scripts.size() == tabs.size():
		return tabs[index].get_base_editor() as TextEdit
	for tab in tabs:
		var text_edit := tab.get_base_editor() as TextEdit
		if text_edit != null and text_edit.text == script.source_code:
			return text_edit
	return null


static func _as_set(values: PackedStringArray) -> Dictionary:
	var out := {}
	for value in values:
		out[value] = true
	return out


func _current_scene_path() -> String:
	var root := EditorInterface.get_edited_scene_root()
	return root.scene_file_path if root != null else ""


## Close the editor tab of an open scene. EditorInterface can only close the
## current scene, so switch to the tab first (for a scene that is already open
## this only selects its tab: nothing is read from disk). Returns false, closing
## nothing, if the switch did not happen.
func _close_scene_tab(path: String) -> bool:
	EditorInterface.open_scene_from_path(path)
	if _current_scene_path() != path:
		return false
	EditorInterface.close_scene()
	return not _open_scene_paths().has(path)


func _open_scene_paths() -> Array:
	var out: Array = []
	for path in EditorInterface.get_open_scenes():
		out.append(str(path))
	return out


func _open_scripts() -> Array:
	var out: Array = []
	for script in EditorInterface.get_script_editor().get_open_scripts():
		# Built-in scripts live inside a scene ("res://x.tscn::GDScript_1"); the
		# scene reload covers them.
		if script.resource_path.begins_with("res://") and not script.resource_path.contains("::"):
			out.append(script)
	return out


func _open_script_paths() -> Array:
	var out: Array = []
	for script in _open_scripts():
		out.append(script.resource_path)
	return out


static func _file_hash(path: String) -> String:
	return FileAccess.get_md5(path) if FileAccess.file_exists(path) else ""
