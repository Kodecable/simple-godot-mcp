@tool
extends EditorExportPlugin
## Keeps the runtime autoload out of exported games so the whole addon can be
## excluded with one filter (`addons/simple_godot_mcp/*`).
##
## The exported project.binary is written from the editor's in-memory project
## settings between _export_begin and _export_end, so the autoload is removed
## from memory for the duration of the export and restored afterwards, at its
## original position. project.godot on disk is never touched.

const ADDON_FILTER := "addons/simple_godot_mcp/*"
const PROBE_PATH := "res://addons/simple_godot_mcp/plugin.gd"

var _key: String
var _depth := 0 # exports can nest (a platform export saving a pack)
var _saved_value: Variant = null
var _saved_order := -1


func _init(autoload_name: String) -> void:
	_key = "autoload/%s" % autoload_name


func _get_name() -> String:
	return "SimpleGodotMcpAutoloadStrip"


func _export_begin(_features: PackedStringArray, _is_debug: bool, _path: String, _flags: int) -> void:
	_depth += 1
	if _depth == 1:
		_warn_if_addon_exported()
	if not ProjectSettings.has_setting(_key):
		return
	_saved_value = ProjectSettings.get_setting(_key)
	_saved_order = ProjectSettings.get_order(_key)
	ProjectSettings.set_setting(_key, null)


func _export_end() -> void:
	_depth = maxi(_depth - 1, 0)
	if _depth > 0 or _saved_value == null:
		return
	ProjectSettings.set_setting(_key, _saved_value)
	ProjectSettings.set_order(_key, _saved_order)
	_saved_value = null


## Only "Export all resources" pulls the addon in regardless of the autoload;
## the selection-based modes no longer reach it once the autoload is gone.
func _warn_if_addon_exported() -> void:
	var preset := get_export_preset()
	if preset == null or preset.get_export_filter() != EditorExportPreset.EXPORT_ALL_RESOURCES:
		return
	for filter in preset.get_exclude_filter().split(","):
		filter = filter.strip_edges()
		if filter != "" and (PROBE_PATH.matchn(filter) or PROBE_PATH.trim_prefix("res://").matchn(filter)):
			return
	push_warning("[simple-godot-mcp] export preset '%s' includes the editor addon. It never runs in a game; add \"%s\" to Resources → Filters to exclude files to leave it out." % [preset.get_preset_name(), ADDON_FILTER])
