@tool
extends RefCounted
## godot_run args + capture file locations self test.
##
## - godot_run with args: the game gets them from OS.get_cmdline_user_args(),
##   and the project's "Main Run Args" setting is back to its old value
##   afterwards. Bad args are refused without touching the setting.
## - capture_files.gd: path resolution (res://, relative, absolute, non-.png)
##   and pruning of the default directory.
##
## run() returns {completed: true, failures: [...]}; anything else (e.g. the
## test aborted on a script error) counts as a failure for the runner.

const ToolsRun := preload("res://addons/simple_godot_mcp/tools/tools_run.gd")
const CaptureFiles := preload("res://addons/simple_godot_mcp/bridge/capture_files.gd")
const DIR := "res://_selftest_run"
const PROBE_SCRIPT := DIR + "/probe.gd"
const PROBE_SCENE := DIR + "/probe.tscn"
const PROBE_OUT := DIR + "/probe_out.txt"
const RUN_ARGS_SETTING := "editor/run/main_run_args"

var _failures: Array = []


func run(host: Node, _sync) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(DIR))
	# The probe writes what it got, then quits on its own.
	_write(PROBE_SCRIPT, 'extends Node\nfunc _ready() -> void:\n\tvar f := FileAccess.open("%s", FileAccess.WRITE)\n\tf.store_string(JSON.stringify(OS.get_cmdline_user_args()))\n\tf.close()\n\tget_tree().quit()\n' % PROBE_OUT)
	_write(PROBE_SCENE, '[gd_scene format=3]\n\n[ext_resource type="Script" path="%s" id="1"]\n\n[node name="Probe" type="Node"]\nscript = ExtResource("1")\n' % PROBE_SCRIPT)
	var fs := EditorInterface.get_resource_filesystem()
	fs.scan()
	while fs.is_scanning():
		await host.get_tree().process_frame

	var tools = ToolsRun.new(host._runtime, host._misc_ops, host._lsp)
	var before: Variant = ProjectSettings.get_setting(RUN_ARGS_SETTING, "")

	# 1. Args reach the game; the setting is restored.
	await tools._run({ "action": "run_scene", "scene": PROBE_SCENE, "args": ["--story", "--new-save"] })
	_check(ProjectSettings.get_setting(RUN_ARGS_SETTING, "") == before,
		"run args setting not restored: %s" % str(ProjectSettings.get_setting(RUN_ARGS_SETTING, "")))
	var got: Variant = await _probe_output(host)
	_check(got == ["--story", "--new-save"], "game got the wrong user args: %s" % str(got))
	await _stop(host, tools)

	# 2. Without args the game gets none (nothing left over from run 1).
	await tools._run({ "action": "run_scene", "scene": PROBE_SCENE })
	got = await _probe_output(host)
	_check(got == [], "a run without args still got: %s" % str(got))
	await _stop(host, tools)

	# 3. Bad args are refused and leave the setting alone.
	for bad in [["two words"], ['"quoted"'], [""], [3]]:
		var refused: Dictionary = await tools._run({ "action": "run_scene", "scene": PROBE_SCENE, "args": bad })
		_check(bool(refused.get("isError", false)), "bad args accepted: %s" % str(bad))
		_check(not EditorInterface.is_playing_scene(), "bad args still started the game: %s" % str(bad))
	_check(ProjectSettings.get_setting(RUN_ARGS_SETTING, "") == before, "refused args changed the setting")

	# 4. Capture paths.
	var root := ProjectSettings.globalize_path("res://")
	_check(CaptureFiles.resolve("res://shots/a.png").get("path", "") == root.path_join("shots/a.png"), "res:// path not resolved")
	_check(CaptureFiles.resolve("shots/b.png").get("path", "") == root.path_join("shots/b.png"), "relative path not resolved against the project root")
	var abs_dir := ProjectSettings.globalize_path(DIR).path_join("abs")
	_check(CaptureFiles.resolve(abs_dir.path_join("c.png")).get("path", "") == abs_dir.path_join("c.png"), "absolute path changed")
	_check(DirAccess.dir_exists_absolute(abs_dir), "parent directory not created")
	_check(CaptureFiles.resolve("shots/d.jpg").has("error"), "non-.png path accepted")
	DirAccess.remove_absolute(ProjectSettings.globalize_path("res://shots"))

	var default_dir := ProjectSettings.globalize_path(CaptureFiles.DEFAULT_DIR)
	var first := CaptureFiles.default_path("probe")
	_check(first.begins_with(default_dir + "/") and first.get_file().begins_with("probe_") and first.ends_with(".png"),
		"unexpected default path: %s" % first)
	var made: Array = []
	for i in range(CaptureFiles.KEEP + 5):
		var p := default_dir.path_join("zz_selftest_%03d.png" % i)
		_write(p, "x")
		made.append(p)
	CaptureFiles.default_path("probe")  # prunes to KEEP - 1, making room for the new file
	var pngs := Array(DirAccess.get_files_at(default_dir)).filter(func(f): return f.ends_with(".png"))
	_check(pngs.size() <= CaptureFiles.KEEP - 1, "default dir not pruned: %d files" % pngs.size())
	_check(FileAccess.file_exists(made[-1]), "pruning removed the newest file")
	for p in made:
		if FileAccess.file_exists(p):
			DirAccess.remove_absolute(p)

	_cleanup(abs_dir)
	return { "completed": true, "failures": _failures }


## The probe's JSON output, or null if it never wrote it.
func _probe_output(host: Node) -> Variant:
	var waited := 0.0
	while not FileAccess.file_exists(PROBE_OUT) and waited < 20.0:
		await host.get_tree().create_timer(0.25).timeout
		waited += 0.25
	if not FileAccess.file_exists(PROBE_OUT):
		return null
	await host.get_tree().create_timer(0.25).timeout
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(PROBE_OUT))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(PROBE_OUT))
	return parsed


func _stop(host: Node, tools) -> void:
	if EditorInterface.is_playing_scene():
		await tools._run({ "action": "stop" })
	await host.get_tree().create_timer(0.5).timeout


func _write(path: String, content: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(content)
	file.close()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)


func _cleanup(abs_dir: String) -> void:
	DirAccess.remove_absolute(abs_dir)
	for file_name in DirAccess.get_files_at(DIR):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR.path_join(file_name)))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR))
	EditorInterface.get_resource_filesystem().scan()
