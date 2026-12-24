@tool
extends RefCounted
## Temporarily injects the game-side runtime autoload via `res://override.cfg`
## right before the editor launches a game, and restores `override.cfg` as soon
## as the game connects (or stops / times out / editor exits).
##
## This keeps `project.godot` untouched: teammates without the plugin never hit
## missing-autoload errors, and git diffs stay clean. Godot's editor itself does
## not load `override.cfg` into ProjectSettings, so saving project settings can
## never leak the autoload back into `project.godot`.

const STALE_TIMEOUT_MS := 15_000

var _autoload_name: String
var _autoload_value: String
var _injected := false
var _injected_at_msec := 0
var _had_file := false
var _original_text := ""


func _init(autoload_name: String, autoload_path: String) -> void:
	_autoload_name = autoload_name
	_autoload_value = "*%s" % autoload_path


func _override_path() -> String:
	return ProjectSettings.globalize_path("res://").path_join("override.cfg")


func is_injected() -> bool:
	return _injected


## Inject the runtime autoload into `override.cfg` unless the project already
## declares it in `project.godot`. Preserves any existing `override.cfg` text.
func inject() -> void:
	if ProjectSettings.has_setting("autoload/%s" % _autoload_name):
		return
	var path := _override_path()
	if _injected:
		_injected_at_msec = Time.get_ticks_msec()
		return
	_had_file = FileAccess.file_exists(path)
	_original_text = FileAccess.get_file_as_string(path) if _had_file else ""
	var cfg := ConfigFile.new()
	if _had_file:
		var err := cfg.load(path)
		if err != OK:
			push_warning("[simple-godot-mcp] cannot parse existing override.cfg (%s); skipping runtime autoload injection" % error_string(err))
			return
	cfg.set_value("autoload", _autoload_name, _autoload_value)
	var save_err := cfg.save(path)
	if save_err != OK:
		push_warning("[simple-godot-mcp] cannot write override.cfg (%s)" % error_string(save_err))
		return
	_injected = true
	_injected_at_msec = Time.get_ticks_msec()


## Restore `override.cfg` to its exact pre-inject state (or delete it if we
## created it). Safe to call repeatedly.
func restore() -> void:
	if not _injected:
		return
	_injected = false
	_injected_at_msec = 0
	var path := _override_path()
	if not _had_file:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	else:
		var file := FileAccess.open(path, FileAccess.WRITE)
		if file != null:
			file.store_string(_original_text)
			file.close()
	_had_file = false
	_original_text = ""


## Restore if an injection has lingered past STALE_TIMEOUT_MS (e.g. a launch
## failed or ran with --disable-debugger so game_hello never arrived).
func restore_if_expired() -> void:
	if _injected and Time.get_ticks_msec() - _injected_at_msec >= STALE_TIMEOUT_MS:
		restore()


## Remove a leftover entry from an earlier editor crash without disturbing any
## user-authored settings in `override.cfg`.
func cleanup_stale() -> void:
	var path := _override_path()
	if not FileAccess.file_exists(path):
		return
	var cfg := ConfigFile.new()
	if cfg.load(path) != OK:
		return
	if not cfg.has_section_key("autoload", _autoload_name):
		return
	if str(cfg.get_value("autoload", _autoload_name, "")) != _autoload_value:
		return
	cfg.erase_section_key("autoload", _autoload_name)
	var has_other_keys := false
	for section in cfg.get_sections():
		if not cfg.get_section_keys(section).is_empty():
			has_other_keys = true
			break
	if has_other_keys:
		cfg.save(path)
	else:
		DirAccess.remove_absolute(path)
