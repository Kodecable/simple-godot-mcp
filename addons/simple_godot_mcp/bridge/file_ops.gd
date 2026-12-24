@tool
extends RefCounted
## Safe project file move/rename and delete inside the live Godot editor.
##
## Godot's FileSystemDock keeps its move/delete logic private in C++ (with modal
## dialogs), so this module implements the same essentials directly on top of
## the public editor APIs:
##   - Companion `.uid` and `.import` files move/delete alongside the main file.
##   - `res://` path references across project text files are rewritten with
##     path-boundary matching; `ResourceUID` and cached resources follow the new
##     path; `FileSystemDock` signals and `EditorFileSystem` are notified.
##   - `delete` refuses files still referenced elsewhere (by `res://`, `uid://`,
##     or binary `.scn`/`.res` dependencies) unless `force=true`, and sends
##     deleted files to the system trash by default (`trash=true`).
##   - Open scenes/scripts with unsaved editor changes are protected unless
##     `force=true`; affected open tabs are closed/reopened/reloaded cleanly.
##
## Limits: relative paths (`preload("foo.gd")`) and paths built at runtime
## cannot be rewritten statically.

const TEXT_EXTENSIONS := [
	"tscn", "tres", "gd", "gdshader", "gdshaderinc",
	"cfg", "import", "cs", "json", "godot",
]
const BINARY_EXTENSIONS := ["scn", "res"]
const PROTECTED_FILES := ["res://project.godot"]
const PROTECTED_PREFIXES := ["res://.godot", "res://addons/simple_godot_mcp"]

var _file_sync


func _init(file_sync) -> void:
	_file_sync = file_sync


# ---- Move / Rename ----------------------------------------------------------------


func move(moves: Array, force := false, dry_run := false) -> Dictionary:
	if moves.is_empty():
		return { "ok": false, "error": "moves array is empty" }

	var file_pairs: Array = []   # [{from, to}]
	var folder_pairs: Array = [] # [{from, to}]
	var seen_from := {}
	var seen_to := {}

	for entry_variant in moves:
		if typeof(entry_variant) != TYPE_DICTIONARY:
			return { "ok": false, "error": "each move entry must be an object {from, to}" }
		var entry: Dictionary = entry_variant
		var raw_from := str(entry.get("from", ""))
		var raw_to := str(entry.get("to", ""))
		var from_path := _to_res_path(raw_from)
		if from_path.is_empty():
			return { "ok": false, "error": "invalid source path: %s" % raw_from }
		var keep_name := raw_to.strip_edges().ends_with("/")
		var to_path := _to_res_path(raw_to)
		if to_path.is_empty():
			return { "ok": false, "error": "invalid destination path: %s" % raw_to }
		if keep_name:
			to_path = to_path.path_join(from_path.get_file())

		var err := _check_protected(from_path)
		if err != "":
			return { "ok": false, "error": err }
		err = _check_protected(to_path)
		if err != "":
			return { "ok": false, "error": err }
		if from_path == to_path:
			return { "ok": false, "error": "source and destination are the same: %s" % from_path }
		if _is_companion_with_main(from_path):
			return { "ok": false, "error": "cannot move companion file directly (%s); move the main file instead" % from_path }
		if _is_companion(to_path):
			return { "ok": false, "error": "destination cannot be a .uid/.import companion file: %s" % to_path }
		var dest_name := to_path.get_file()
		if dest_name.is_empty() or not dest_name.is_valid_filename():
			return { "ok": false, "error": "invalid destination filename: %s" % to_path }

		var abs_from := ProjectSettings.globalize_path(from_path)
		var abs_to := ProjectSettings.globalize_path(to_path)
		var is_dir := DirAccess.dir_exists_absolute(abs_from)
		var is_file := FileAccess.file_exists(abs_from)
		if not is_dir and not is_file:
			return { "ok": false, "error": "source not found: %s" % from_path }

		if is_dir:
			if to_path.begins_with(from_path + "/"):
				return { "ok": false, "error": "cannot move folder into itself: %s -> %s" % [from_path, to_path] }
			if FileAccess.file_exists(abs_to):
				return { "ok": false, "error": "destination already exists as a file: %s" % to_path }
			folder_pairs.append({ "from": from_path, "to": to_path })
			for sub_file: String in _walk_dir(from_path):
				if _is_companion_with_main(sub_file):
					continue
				var rel := sub_file.substr(from_path.length())
				var sub_to := to_path + rel
				var sub_abs_to := ProjectSettings.globalize_path(sub_to)
				if FileAccess.file_exists(sub_abs_to) or DirAccess.dir_exists_absolute(sub_abs_to):
					return { "ok": false, "error": "destination already exists: %s" % sub_to }
				if seen_from.has(sub_file) or seen_to.has(sub_to):
					return { "ok": false, "error": "overlapping move: %s -> %s" % [sub_file, sub_to] }
				seen_from[sub_file] = true
				seen_to[sub_to] = true
				file_pairs.append({ "from": sub_file, "to": sub_to })
		else:
			if FileAccess.file_exists(abs_to) or DirAccess.dir_exists_absolute(abs_to):
				return { "ok": false, "error": "destination already exists: %s" % to_path }
			if seen_from.has(from_path) or seen_to.has(to_path):
				return { "ok": false, "error": "overlapping move: %s -> %s" % [from_path, to_path] }
			seen_from[from_path] = true
			seen_to[to_path] = true
			file_pairs.append({ "from": from_path, "to": to_path })

	var path_map := {}
	for pair in file_pairs:
		path_map[pair["from"]] = pair["to"]

	# Pre-scan text files that will have res:// references rewritten, and binary
	# resources that depend on any moved file.
	var rewrite_plan: Dictionary = {} # current_res_path -> new_text
	var binary_refs: Array = []
	var all_files := _walk_dir("res://")
	var sorted_olds := path_map.keys()
	sorted_olds.sort_custom(func(a: String, b: String) -> bool: return a.length() > b.length())

	for file_path: String in all_files:
		var ext := file_path.get_extension().to_lower()
		if ext in TEXT_EXTENSIONS:
			var original := FileAccess.get_file_as_string(file_path)
			var updated := original
			for old_path in sorted_olds:
				if updated.contains(old_path):
					updated = _replace_res_path(updated, old_path, path_map[old_path])
			if updated != original:
				rewrite_plan[file_path] = updated
		elif ext in BINARY_EXTENSIONS and not path_map.has(file_path):
			for dep in ResourceLoader.get_dependencies(file_path):
				var dep_path := _dep_res_path(dep)
				if path_map.has(dep_path):
					binary_refs.append({ "file": file_path, "references": dep_path })
					break

	# Protect unsaved editor buffers (moved files AND files whose text will be rewritten).
	var unsaved: Dictionary = _file_sync.unsaved_paths()
	var unsaved_affected: Array = []
	for path in path_map.keys():
		if unsaved.has(path) and not unsaved_affected.has(path):
			unsaved_affected.append(path)
	for path in rewrite_plan.keys():
		if unsaved.has(path) and not unsaved_affected.has(path):
			unsaved_affected.append(path)
	if not unsaved_affected.is_empty() and not force:
		return {
			"ok": false,
			"error": "affected files have unsaved editor changes; call godot_sync_files(save) first or pass force=true",
			"unsaved": unsaved_affected,
		}

	var rewritten_out: Array = []
	for old_file in rewrite_plan.keys():
		rewritten_out.append(path_map.get(old_file, old_file))

	if dry_run:
		return {
			"ok": true,
			"dry_run": true,
			"moves": file_pairs,
			"folders": folder_pairs,
			"rewritten_files": rewritten_out,
			"binary_references": binary_refs,
		}

	# Remember open tabs that are being moved so we can reopen them at their new paths.
	var open_scenes: Array = _file_sync.open_scene_paths()
	var open_scripts: Array = _file_sync.open_script_paths()
	var active_scene := _current_scene_path()
	var reopen_scenes: Array = []
	var reopen_scripts: Array = []
	for pair in file_pairs:
		var old_path: String = pair["from"]
		var new_path: String = pair["to"]
		if open_scenes.has(old_path):
			reopen_scenes.append(new_path)
			_file_sync.close_scene_tab(old_path)
			_file_sync.forget(old_path)
		if open_scripts.has(old_path):
			reopen_scripts.append(new_path)
			EditorInterface.get_script_editor().close_file(old_path)
			_file_sync.forget(old_path)

	# Capture UIDs and cached resources before moving on disk.
	var uid_updates: Array = [] # [{id, new_path}]
	var cached_resources: Array = [] # [{res, new_path}]
	for pair in file_pairs:
		var old_path: String = pair["from"]
		var new_path: String = pair["to"]
		var uid_text := ResourceUID.path_to_uid(old_path)
		if uid_text.begins_with("uid://"):
			var uid_id := ResourceUID.text_to_id(uid_text)
			if uid_id != ResourceUID.INVALID_ID and ResourceUID.has_id(uid_id):
				uid_updates.append({ "id": uid_id, "new_path": new_path })
		if ResourceLoader.has_cached(old_path):
			var cached := ResourceLoader.load(old_path)
			if cached != null:
				cached_resources.append({ "res": cached, "new_path": new_path })

	# Move files + companions on disk.
	var companions_moved: Array = []
	for pair in file_pairs:
		var old_path: String = pair["from"]
		var new_path: String = pair["to"]
		var abs_old := ProjectSettings.globalize_path(old_path)
		var abs_new := ProjectSettings.globalize_path(new_path)
		DirAccess.make_dir_recursive_absolute(abs_new.get_base_dir())
		var err := DirAccess.rename_absolute(abs_old, abs_new)
		if err != OK:
			return { "ok": false, "error": "failed to move %s -> %s (%s)" % [old_path, new_path, error_string(err)] }
		for suffix in [".uid", ".import"]:
			if FileAccess.file_exists(abs_old + suffix):
				DirAccess.rename_absolute(abs_old + suffix, abs_new + suffix)
				companions_moved.append({ "from": old_path + suffix, "to": new_path + suffix })

	# Clean up emptied source folders.
	for fp in folder_pairs:
		_remove_empty_dirs(ProjectSettings.globalize_path(fp["from"]))

	# Apply text reference rewrites (writing to new_path if the file itself moved).
	var project_godot_rewritten := false
	for orig_path in rewrite_plan.keys():
		var dest_path: String = path_map.get(orig_path, orig_path)
		var file := FileAccess.open(dest_path, FileAccess.WRITE)
		if file != null:
			file.store_string(rewrite_plan[orig_path])
			file.close()
			if dest_path == "res://project.godot":
				project_godot_rewritten = true

	# Update UID registry and cached Resource paths in memory.
	for item in uid_updates:
		ResourceUID.set_id(int(item["id"]), String(item["new_path"]))
	for item in cached_resources:
		(item["res"] as Resource).take_over_path(String(item["new_path"]))

	# Keep in-memory ProjectSettings in sync when project.godot was rewritten.
	if project_godot_rewritten:
		_sync_project_settings_paths(path_map)

	# Notify EditorFileSystem and FileSystemDock.
	var fs := EditorInterface.get_resource_filesystem()
	for pair in file_pairs:
		fs.update_file(pair["from"])
		fs.update_file(pair["to"])
	for path in rewritten_out:
		fs.update_file(path)
	fs.scan()

	var dock := EditorInterface.get_file_system_dock()
	if dock != null:
		for pair in file_pairs:
			dock.files_moved.emit(pair["from"], pair["to"])
		for fp in folder_pairs:
			dock.folder_moved.emit(fp["from"], fp["to"])

	# Reopen moved tabs at their new paths and reload rewritten open tabs.
	for new_scene in reopen_scenes:
		EditorInterface.open_scene_from_path(new_scene)
		_file_sync.note_saved(new_scene)
	var target_active: String = path_map.get(active_scene, active_scene)
	if not target_active.is_empty() and _file_sync.open_scene_paths().has(target_active) and _current_scene_path() != target_active:
		EditorInterface.open_scene_from_path(target_active)
	for new_script in reopen_scripts:
		var res := ResourceLoader.load(new_script)
		if res is Script:
			EditorInterface.edit_script(res as Script, -1, 0, false)
			_file_sync.note_saved(new_script)

	var reload_targets: Array = []
	for path in rewritten_out:
		if not reopen_scenes.has(path) and not reopen_scripts.has(path):
			reload_targets.append(path)
	var reload_res := {}
	if not reload_targets.is_empty():
		reload_res = _file_sync.reload(reload_targets, force)

	return {
		"ok": true,
		"moved": file_pairs,
		"companions_moved": companions_moved,
		"rewritten_files": rewritten_out,
		"binary_references": binary_refs,
		"reopened_scenes": reopen_scenes,
		"reopened_scripts": reopen_scripts,
		"reloaded": reload_res,
	}


# ---- Delete -----------------------------------------------------------------------


func delete(paths: Array, force := false, dry_run := false, trash := true) -> Dictionary:
	if paths.is_empty():
		return { "ok": false, "error": "paths array is empty" }

	var targets: Array = []
	var target_set := {}
	for raw in paths:
		var res_path := _to_res_path(str(raw))
		if res_path.is_empty():
			return { "ok": false, "error": "invalid path: %s" % str(raw) }
		var err := _check_protected(res_path)
		if err != "":
			return { "ok": false, "error": err }
		if _is_companion_with_main(res_path):
			return { "ok": false, "error": "cannot delete companion file directly (%s); delete the main file instead" % res_path }
		var abs_path := ProjectSettings.globalize_path(res_path)
		if DirAccess.dir_exists_absolute(abs_path):
			return { "ok": false, "error": "refusing to delete directory (%s); pass individual file paths" % res_path }
		if not FileAccess.file_exists(abs_path):
			return { "ok": false, "error": "file not found: %s" % res_path }
		if not target_set.has(res_path):
			target_set[res_path] = true
			targets.append(res_path)

	# Protect unsaved editor buffers.
	var unsaved: Dictionary = _file_sync.unsaved_paths()
	var unsaved_targets: Array = []
	for path in targets:
		if unsaved.has(path):
			unsaved_targets.append(path)
	if not unsaved_targets.is_empty() and not force:
		return {
			"ok": false,
			"error": "files have unsaved editor changes; save them or pass force=true",
			"unsaved": unsaved_targets,
		}

	# Check references across the rest of the project.
	var references := _find_references(targets)
	if not references.is_empty() and not force:
		return {
			"ok": false,
			"error": "files are still referenced by other project files (pass force=true to delete anyway)",
			"references": references,
		}

	var companions: Array = []
	for path in targets:
		var abs_path := ProjectSettings.globalize_path(path)
		for suffix in [".uid", ".import"]:
			if FileAccess.file_exists(abs_path + suffix):
				companions.append(path + suffix)

	if dry_run:
		return {
			"ok": true,
			"dry_run": true,
			"would_delete": targets,
			"companions": companions,
			"references": references,
		}

	# Close open tabs first so the editor does not write deleted scenes back on save.
	var open_scenes: Array = _file_sync.open_scene_paths()
	var open_scripts: Array = _file_sync.open_script_paths()
	var active_scene := _current_scene_path()
	var closed_scenes: Array = []
	var closed_scripts: Array = []
	for path in targets:
		if open_scenes.has(path) and _file_sync.close_scene_tab(path):
			closed_scenes.append(path)
		if open_scripts.has(path):
			EditorInterface.get_script_editor().close_file(path)
			closed_scripts.append(path)
		_file_sync.forget(path)
	if not closed_scenes.is_empty() and not closed_scenes.has(active_scene) \
			and _file_sync.open_scene_paths().has(active_scene) and _current_scene_path() != active_scene:
		EditorInterface.open_scene_from_path(active_scene)

	# Remove files + companions on disk and drop UIDs.
	var uid_ids: Array = []
	for path in targets:
		var uid_text := ResourceUID.path_to_uid(path)
		if uid_text.begins_with("uid://"):
			var uid_id := ResourceUID.text_to_id(uid_text)
			if uid_id != ResourceUID.INVALID_ID and ResourceUID.has_id(uid_id):
				uid_ids.append(uid_id)

	var deleted: Array = []
	var companions_deleted: Array = []
	for path in targets:
		var abs_path := ProjectSettings.globalize_path(path)
		var err := _remove_file(abs_path, trash)
		if err != OK:
			return { "ok": false, "error": "failed to delete %s (%s)" % [path, error_string(err)], "deleted": deleted }
		deleted.append(path)
		for suffix in [".uid", ".import"]:
			if FileAccess.file_exists(abs_path + suffix):
				if _remove_file(abs_path + suffix, trash) == OK:
					companions_deleted.append(path + suffix)

	for uid_id in uid_ids:
		if ResourceUID.has_id(int(uid_id)):
			ResourceUID.remove_id(int(uid_id))

	var fs := EditorInterface.get_resource_filesystem()
	var dock := EditorInterface.get_file_system_dock()
	for path in deleted:
		fs.update_file(path)
		if dock != null:
			dock.file_removed.emit(path)
	fs.scan()

	return {
		"ok": true,
		"deleted": deleted,
		"companions_deleted": companions_deleted,
		"closed_scenes": closed_scenes,
		"closed_scripts": closed_scripts,
		"trash": trash,
		"references": references,
	}


# ---- Reference scanning & path rewriting ------------------------------------------


func _find_references(targets: Array) -> Dictionary:
	var target_info := {} # res_path -> uid_str (or "")
	var skip_set := {}
	for path in targets:
		var uid := ResourceUID.path_to_uid(path)
		target_info[path] = uid if uid.begins_with("uid://") else ""
		skip_set[path] = true
		skip_set[path + ".uid"] = true
		skip_set[path + ".import"] = true

	var refs: Dictionary = {} # target_path -> [{file, via}]
	for file_path: String in _walk_dir("res://"):
		if skip_set.has(file_path):
			continue
		var ext := file_path.get_extension().to_lower()
		if ext in TEXT_EXTENSIONS:
			var text := FileAccess.get_file_as_string(file_path)
			for target in target_info.keys():
				var uid: String = target_info[target]
				var hit_via := ""
				if _contains_res_path(text, target):
					hit_via = "path"
				elif not uid.is_empty() and _contains_uid(text, uid):
					hit_via = "uid"
				if hit_via != "":
					if not refs.has(target):
						refs[target] = []
					refs[target].append({ "file": file_path, "via": hit_via })
		elif ext in BINARY_EXTENSIONS:
			var deps := ResourceLoader.get_dependencies(file_path)
			for dep in deps:
				var dep_path := _dep_res_path(dep)
				var dep_uid := _dep_uid(dep)
				for target in target_info.keys():
					var uid: String = target_info[target]
					if dep_path == target or (not uid.is_empty() and dep_uid == uid):
						if not refs.has(target):
							refs[target] = []
						refs[target].append({ "file": file_path, "via": "dependency" })
	return refs


## Replace exact occurrences of `old_path` with `new_path`, ensuring the next
## character is not a path continuation character (so res://a.gd never matches
## res://a.gd.uid or res://a.gd2).
static func _replace_res_path(text: String, old_path: String, new_path: String) -> String:
	var out := ""
	var pos := 0
	var old_len := old_path.length()
	var text_len := text.length()
	while true:
		var idx := text.find(old_path, pos)
		if idx < 0:
			out += text.substr(pos)
			break
		var end := idx + old_len
		if end >= text_len or not _is_path_char(text.unicode_at(end)):
			out += text.substr(pos, idx - pos) + new_path
			pos = end
		else:
			out += text.substr(pos, end - pos)
			pos = end
	return out


static func _contains_res_path(text: String, path: String) -> bool:
	var pos := 0
	var path_len := path.length()
	var text_len := text.length()
	while true:
		var idx := text.find(path, pos)
		if idx < 0:
			return false
		var end := idx + path_len
		if end >= text_len or not _is_path_char(text.unicode_at(end)):
			return true
		pos = end
	return false


static func _contains_uid(text: String, uid: String) -> bool:
	var pos := 0
	var uid_len := uid.length()
	var text_len := text.length()
	while true:
		var idx := text.find(uid, pos)
		if idx < 0:
			return false
		var end := idx + uid_len
		if end >= text_len or not _is_uid_char(text.unicode_at(end)):
			return true
		pos = end
	return false


static func _is_path_char(c: int) -> bool:
	return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) \
		or c == 95 or c == 45 or c == 46 or c == 47 # _ - . /


static func _is_uid_char(c: int) -> bool:
	return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95


static func _dep_res_path(dep: String) -> String:
	var parts := dep.split("::")
	return parts[parts.size() - 1] if not parts.is_empty() else dep


static func _dep_uid(dep: String) -> String:
	var parts := dep.split("::")
	return parts[0] if parts.size() >= 2 and parts[0].begins_with("uid://") else ""


# ---- Filesystem & validation helpers ----------------------------------------------


func _sync_project_settings_paths(path_map: Dictionary) -> void:
	for info in ProjectSettings.get_property_list():
		var name := str(info.get("name", ""))
		if name.is_empty() or not ProjectSettings.has_setting(name):
			continue
		var val: Variant = ProjectSettings.get_setting(name)
		if typeof(val) != TYPE_STRING:
			continue
		var text: String = val
		for old_path in path_map.keys():
			if text == old_path:
				ProjectSettings.set_setting(name, path_map[old_path])
				break
			if text == "*" + old_path:
				ProjectSettings.set_setting(name, "*" + String(path_map[old_path]))
				break


func _remove_file(abs_path: String, trash: bool) -> Error:
	if trash:
		return OS.move_to_trash(abs_path)
	return DirAccess.remove_absolute(abs_path)


func _walk_dir(res_dir: String) -> Array[String]:
	var out: Array[String] = []
	var dir := DirAccess.open(res_dir)
	if dir == null:
		return out
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if entry != "." and entry != "..":
			var child := res_dir.path_join(entry)
			if dir.current_is_dir():
				if not entry.begins_with("."):
					out.append_array(_walk_dir(child))
			else:
				out.append(child)
		entry = dir.get_next()
	dir.list_dir_end()
	return out


func _remove_empty_dirs(abs_dir: String) -> void:
	if not DirAccess.dir_exists_absolute(abs_dir):
		return
	var dir := DirAccess.open(abs_dir)
	if dir == null:
		return
	dir.list_dir_begin()
	var entry := dir.get_next()
	var subdirs: Array = []
	while entry != "":
		if entry != "." and entry != ".." and dir.current_is_dir():
			subdirs.append(abs_dir.path_join(entry))
		entry = dir.get_next()
	dir.list_dir_end()
	for sub in subdirs:
		_remove_empty_dirs(sub)
	DirAccess.remove_absolute(abs_dir)


func _to_res_path(raw: String) -> String:
	var p := raw.strip_edges()
	if p.is_empty() or p.begins_with("user://") or p.begins_with("uid://"):
		return ""
	if p.contains(".."):
		return ""
	var res := ""
	if p.begins_with("res://"):
		res = p
	else:
		var root := ProjectSettings.globalize_path("res://")
		if p.begins_with(root):
			res = ProjectSettings.localize_path(p)
		else:
			return ""
	while res.length() > 6 and res.ends_with("/"):
		res = res.substr(0, res.length() - 1)
	return res


func _check_protected(res_path: String) -> String:
	if res_path == "res://":
		return "cannot operate on project root res://"
	if res_path in PROTECTED_FILES:
		return "refusing to modify protected file: %s" % res_path
	for prefix in PROTECTED_PREFIXES:
		if res_path == prefix or res_path.begins_with(prefix + "/"):
			return "refusing to modify protected path: %s" % res_path
	return ""


static func _is_companion(res_path: String) -> bool:
	return res_path.ends_with(".uid") or res_path.ends_with(".import")


func _is_companion_with_main(res_path: String) -> bool:
	for suffix in [".uid", ".import"]:
		if res_path.ends_with(suffix):
			var main := res_path.substr(0, res_path.length() - suffix.length())
			if FileAccess.file_exists(ProjectSettings.globalize_path(main)):
				return true
	return false


func _current_scene_path() -> String:
	var root := EditorInterface.get_edited_scene_root()
	return root.scene_file_path if root != null else ""
