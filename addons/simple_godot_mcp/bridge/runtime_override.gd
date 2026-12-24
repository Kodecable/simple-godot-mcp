@tool
extends RefCounted
## Temporarily injects the game-side runtime autoload via `res://override.cfg`
## right before the editor launches a game, and restores `override.cfg` as soon
## as the newly launched game connects (or stops / times out / editor exits).
##
## - A persistent backup in `.godot/simple_godot_mcp/override_backup.json`
##   preserves the user's exact `override.cfg` bytes (including comments and
##   formatting) even if the editor crashes while an injection is active.
## - Session-start gating ignores a `game_stopped` from a previous session
##   during DAP restart so the newly written `override.cfg` is not removed
##   before the restarted game reads it.

const STALE_TIMEOUT_MS := 30_000
const BACKUP_REL_PATH := ".godot/simple_godot_mcp/override_backup.json"

var _autoload_name: String
var _autoload_value: String
var _injected := false
var _injected_at_msec := 0
var _saw_start_for_inject := false
var _had_file := false
var _original_text := ""


func _init(autoload_name: String, autoload_path: String) -> void:
	_autoload_name = autoload_name
	_autoload_value = "*%s" % autoload_path


func _override_path() -> String:
	return ProjectSettings.globalize_path("res://").path_join("override.cfg")


func _backup_path() -> String:
	return ProjectSettings.globalize_path("res://").path_join(BACKUP_REL_PATH)


func is_injected() -> bool:
	return _injected


## Inject the runtime autoload into `override.cfg` unless the project already
## declares it in `project.godot`. Backs up any existing `override.cfg` to disk
## so even an editor crash restores it byte-for-byte on next startup.
func inject() -> void:
	if ProjectSettings.has_setting("autoload/%s" % _autoload_name):
		return
	var path := _override_path()
	if _injected:
		_injected_at_msec = Time.get_ticks_msec()
		_saw_start_for_inject = false
		return
	_had_file = FileAccess.file_exists(path)
	_original_text = FileAccess.get_file_as_string(path) if _had_file else ""
	var cfg := ConfigFile.new()
	if _had_file:
		var err := cfg.load(path)
		if err != OK:
			push_warning("[simple-godot-mcp] cannot parse existing override.cfg (%s); skipping runtime autoload injection" % error_string(err))
			return
	_write_backup(_had_file, _original_text)
	cfg.set_value("autoload", _autoload_name, _autoload_value)
	var save_err := cfg.save(path)
	if save_err != OK:
		_remove_backup()
		push_warning("[simple-godot-mcp] cannot write override.cfg (%s)" % error_string(save_err))
		return
	_injected = true
	_injected_at_msec = Time.get_ticks_msec()
	_saw_start_for_inject = false


## Called when DebuggerRelay sees `game_started` for a newly launched game.
func on_game_started() -> void:
	if _injected:
		_saw_start_for_inject = true


## Called when the newly launched game's runtime autoload sends `game_hello`.
func on_game_hello() -> void:
	if _injected:
		restore()


## Called when DebuggerRelay sees `game_stopped`. Only restores if the current
## injection already saw its own `game_started` — ignoring the old session's
## `game_stopped` during a DAP restart.
func on_game_stopped() -> void:
	if _injected and _saw_start_for_inject:
		restore()


## Restore `override.cfg` to its exact pre-inject state (or delete it if we
## created it). Safe to call repeatedly.
func restore() -> void:
	if not _injected:
		return
	_injected = false
	_injected_at_msec = 0
	_saw_start_for_inject = false
	_restore_from_state(_had_file, _original_text)
	_remove_backup()
	_had_file = false
	_original_text = ""


## Restore if an injection has lingered past STALE_TIMEOUT_MS (e.g. a launch
## failed or ran with --disable-debugger so game_hello never arrived).
func restore_if_expired() -> void:
	if _injected and Time.get_ticks_msec() - _injected_at_msec >= STALE_TIMEOUT_MS:
		restore()


## Recover from an earlier editor crash. If a persistent backup exists, restore
## the exact pre-inject `override.cfg` (or delete it if we created it);
## otherwise fall back to removing only our autoload key if present.
func cleanup_stale() -> void:
	var backup_path := _backup_path()
	if FileAccess.file_exists(backup_path):
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(backup_path))
		if typeof(parsed) == TYPE_DICTIONARY:
			var doc: Dictionary = parsed
			_restore_from_state(bool(doc.get("had_file", false)), str(doc.get("original_text", "")))
			_remove_backup()
			return
		_remove_backup()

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


func _restore_from_state(had_file: bool, original_text: String) -> void:
	var path := _override_path()
	if not had_file:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	else:
		var file := FileAccess.open(path, FileAccess.WRITE)
		if file != null:
			file.store_string(original_text)
			file.close()


func _write_backup(had_file: bool, original_text: String) -> void:
	var backup_path := _backup_path()
	DirAccess.make_dir_recursive_absolute(backup_path.get_base_dir())
	var file := FileAccess.open(backup_path, FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify({ "had_file": had_file, "original_text": original_text }))
		file.close()


func _remove_backup() -> void:
	var backup_path := _backup_path()
	if FileAccess.file_exists(backup_path):
		DirAccess.remove_absolute(backup_path)
