@tool
extends RefCounted
## Runtime autoload override.cfg injection self test.
##
## - `project.godot` does not contain SimpleGodotMcpRuntime.
## - Running a scene from the editor injects `override.cfg` via `_build()`, the
##   game loads the runtime autoload and completes `game_hello` (runtime bridge
##   becomes ready), and `override.cfg` is removed automatically afterwards.
## - Existing user `override.cfg` contents are preserved byte-for-byte across
##   inject -> restore.
## - `cleanup_stale()` removes a crash-leftover autoload entry while preserving
##   any user settings in `override.cfg`.
##
## Run with:
##   SIMPLE_GODOT_MCP_SELFTEST=override godot --headless -e --path examples/dev-project

const RuntimeOverride := preload("res://addons/simple_godot_mcp/bridge/runtime_override.gd")
const ToolsRun := preload("res://addons/simple_godot_mcp/tools/tools_run.gd")

var _failures: Array = []


func run(host: Node, _sync) -> Dictionary:
	var proj_path := ProjectSettings.globalize_path("res://project.godot")
	var override_path := ProjectSettings.globalize_path("res://override.cfg")

	_check(not FileAccess.get_file_as_string(proj_path).contains("SimpleGodotMcpRuntime"),
		"project.godot should not contain SimpleGodotMcpRuntime")
	_check(not FileAccess.file_exists(override_path),
		"override.cfg should not exist at rest before running")

	# 1. Run main scene through the editor; verify runtime bridge becomes ready
	#    via override.cfg and override.cfg is cleaned up once game_hello arrives.
	var tools = ToolsRun.new(host._runtime, host._misc_ops, host._lsp)
	await tools._run({ "action": "run" })
	var deadline := Time.get_ticks_msec() + 15_000
	while not bool(host._runtime.bridge_ready) and Time.get_ticks_msec() < deadline:
		await host.get_tree().process_frame
	_check(bool(host._runtime.bridge_ready), "runtime bridge did not become ready via override.cfg")
	# Give one frame for the game_hello signal handler to restore override.cfg.
	await host.get_tree().process_frame
	_check(not FileAccess.file_exists(override_path), "override.cfg was not removed after game_hello")

	# Verify a real runtime call works while the game is running.
	var tree_reply: Dictionary = await host._runtime.call_game("runtime.inspect", { "depth": 2 })
	_check(bool(tree_reply.get("ok", false)), "runtime.inspect failed: " + str(tree_reply))

	await tools._run({ "action": "stop" })
	await host.get_tree().create_timer(0.5).timeout

	# 2. Existing user override.cfg is preserved byte-for-byte.
	var user_content := "; user comment\n[display]\nwindow/size/viewport_width=800\n"
	_write(override_path, user_content)
	var ov = RuntimeOverride.new(host.RUNTIME_AUTOLOAD_NAME, host.RUNTIME_AUTOLOAD_PATH)
	ov.inject()
	var injected_text := FileAccess.get_file_as_string(override_path)
	_check(injected_text.contains("SimpleGodotMcpRuntime"), "inject did not add autoload to existing override.cfg:\n" + injected_text)
	_check(injected_text.contains("viewport_width=800"), "inject dropped existing user key in override.cfg:\n" + injected_text)
	ov.restore()
	_check(FileAccess.get_file_as_string(override_path) == user_content,
		"restore did not preserve original user override.cfg byte-for-byte")

	# 3. cleanup_stale() removes only our key when other keys exist.
	var stale_with_user := ConfigFile.new()
	stale_with_user.set_value("display", "window/size/viewport_width", 800)
	stale_with_user.set_value("autoload", host.RUNTIME_AUTOLOAD_NAME, "*%s" % host.RUNTIME_AUTOLOAD_PATH)
	stale_with_user.save(override_path)
	ov.cleanup_stale()
	_check(FileAccess.file_exists(override_path), "cleanup_stale deleted override.cfg that had user keys")
	var after_text := FileAccess.get_file_as_string(override_path)
	_check(not after_text.contains("SimpleGodotMcpRuntime"), "cleanup_stale left SimpleGodotMcpRuntime behind")
	_check(after_text.contains("viewport_width=800"), "cleanup_stale dropped user key")

	# 4. cleanup_stale() deletes override.cfg when only our key existed.
	var stale_only_ours := ConfigFile.new()
	stale_only_ours.set_value("autoload", host.RUNTIME_AUTOLOAD_NAME, "*%s" % host.RUNTIME_AUTOLOAD_PATH)
	stale_only_ours.save(override_path)
	ov.cleanup_stale()
	_check(not FileAccess.file_exists(override_path), "cleanup_stale did not remove override.cfg when empty")

	# 5. Restart race: stale game_stopped from previous session before game_started
	#    must NOT delete the newly injected override.cfg.
	ov.inject()
	_check(FileAccess.file_exists(override_path), "inject did not create override.cfg for restart test")
	ov.on_game_stopped() # old session stopping
	_check(FileAccess.file_exists(override_path), "stale game_stopped prematurely removed override.cfg")
	ov.on_game_started() # new session starting
	ov.on_game_hello()   # new session ready
	_check(not FileAccess.file_exists(override_path), "on_game_hello did not restore override.cfg")

	# 6. Crash recovery from persistent backup preserves exact user comments & formatting.
	_write(override_path, user_content)
	var crashed_ov = RuntimeOverride.new(host.RUNTIME_AUTOLOAD_NAME, host.RUNTIME_AUTOLOAD_PATH)
	crashed_ov.inject()
	# Simulate editor crash by creating a fresh RuntimeOverride without calling restore().
	var recovered_ov = RuntimeOverride.new(host.RUNTIME_AUTOLOAD_NAME, host.RUNTIME_AUTOLOAD_PATH)
	recovered_ov.cleanup_stale()
	_check(FileAccess.get_file_as_string(override_path) == user_content,
		"crash recovery did not restore exact user override.cfg from backup")
	DirAccess.remove_absolute(override_path)

	_check(not FileAccess.get_file_as_string(proj_path).contains("SimpleGodotMcpRuntime"),
		"project.godot was modified with SimpleGodotMcpRuntime")

	return { "completed": true, "failures": _failures }


func _write(path: String, content: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(content)
	file.close()


func _check(condition: bool, message: String) -> void:
	if not condition:
		_failures.append(message)
