extends RefCounted
## Where captured images (game screenshots, scene previews) are written.
##
## Default: <project>/.godot/simple_godot_mcp/captures/. Inside the project,
## so a client whose shell has its own private /tmp (a sandbox) can still read
## the files, yet Godot neither imports nor lists anything under .godot/ and
## projects normally keep it out of version control. Only the newest KEEP
## files are kept there.
##
## Used by both the editor and the game (the runtime autoload), so: no editor
## API here.

const DEFAULT_DIR := "res://.godot/simple_godot_mcp/captures"
const KEEP := 50


## Absolute path for a new capture in the default dir, after pruning it.
static func default_path(name_hint: String) -> String:
	var dir := ProjectSettings.globalize_path(DEFAULT_DIR)
	DirAccess.make_dir_recursive_absolute(dir)
	_prune(dir, KEEP - 1)
	var base := name_hint.get_file().get_basename()
	if base.is_empty():
		base = "shot"
	return dir.path_join("%s_%d.png" % [base, int(Time.get_unix_time_from_system() * 1000.0)])


## Absolute path for a caller-chosen `path`: res://, absolute, or relative to
## the project root; must end in .png. Creates the parent directory.
## Returns { path } or { error }.
static func resolve(path: String) -> Dictionary:
	if path.get_extension().to_lower() != "png":
		return { "error": "path must end in .png: %s" % path }
	var abs_path := path
	if path.begins_with("res://"):
		abs_path = ProjectSettings.globalize_path(path)
	elif not path.is_absolute_path():
		abs_path = ProjectSettings.globalize_path("res://").path_join(path)
	abs_path = abs_path.simplify_path()
	var err := DirAccess.make_dir_recursive_absolute(abs_path.get_base_dir())
	if err != OK:
		return { "error": "cannot create directory %s (%s)" % [abs_path.get_base_dir(), error_string(err)] }
	return { "path": abs_path }


static func _prune(dir: String, keep: int) -> void:
	var files: Array = []
	for file_name in DirAccess.get_files_at(dir):
		if file_name.get_extension() == "png":
			var full := dir.path_join(file_name)
			files.append([FileAccess.get_modified_time(full), full])
	if files.size() <= keep:
		return
	files.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
	for i in range(files.size() - keep):
		DirAccess.remove_absolute(files[i][1])
