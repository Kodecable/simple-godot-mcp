@tool
extends EditorPlugin
## Simple Godot MCP: exposes the editor (scenes, game runtime, debugger, language
## server) to coding agents over a local MCP HTTP port.
##
## Inert until the project setting `simple_godot_mcp/mcp/port` is set to a port
## number (0 / unset = off). The port is bound exactly as configured on
## 127.0.0.1; if it is taken the error is reported, no other port is tried.
## The server follows changes to the setting while the editor runs.

const McpServer := preload("res://addons/simple_godot_mcp/mcp/mcp_server.gd")
const ToolRegistry := preload("res://addons/simple_godot_mcp/mcp/tool_registry.gd")
const DapClient := preload("res://addons/simple_godot_mcp/clients/dap_client.gd")
const LspClient := preload("res://addons/simple_godot_mcp/clients/lsp_client.gd")
const RuntimeBridge := preload("res://addons/simple_godot_mcp/bridge/runtime_bridge.gd")
const DebuggerRelay := preload("res://addons/simple_godot_mcp/bridge/debugger_relay.gd")
const OpsScene := preload("res://addons/simple_godot_mcp/bridge/ops_scene.gd")
const OpsMisc := preload("res://addons/simple_godot_mcp/bridge/ops_misc.gd")
const FileSync := preload("res://addons/simple_godot_mcp/bridge/file_sync.gd")
const FileOps := preload("res://addons/simple_godot_mcp/bridge/file_ops.gd")
const ExportAutoloadStrip := preload("res://addons/simple_godot_mcp/bridge/export_autoload_strip.gd")
const RuntimeOverride := preload("res://addons/simple_godot_mcp/bridge/runtime_override.gd")
const ToolsScene := preload("res://addons/simple_godot_mcp/tools/tools_scene.gd")
const ToolsRun := preload("res://addons/simple_godot_mcp/tools/tools_run.gd")
const ToolsDebug := preload("res://addons/simple_godot_mcp/tools/tools_debug.gd")
const ToolsEnv := preload("res://addons/simple_godot_mcp/tools/tools_env.gd")

const SETTING_PORT := "simple_godot_mcp/mcp/port"
const RUNTIME_AUTOLOAD_NAME := "SimpleGodotMcpRuntime"
const RUNTIME_AUTOLOAD_PATH := "res://addons/simple_godot_mcp/bridge/runtime_autoload.gd"
const MENU_WRITE_MCP := "Simple Godot MCP: Write .mcp.json"
const WATCH_INTERVAL_SEC := 1.0

const INSTRUCTIONS := """Tools for the live Godot editor and the game it runs. Requests are executed one at a time.
- Scripts and plain files: edit them directly on disk. Call godot_sync_files(save) BEFORE editing project files so unsaved editor buffers are not lost, and godot_sync_files(reload) AFTER, then godot_validate the scripts. Use godot_file_ops(move/delete) to rename or delete project files so references and .uid/.import companions stay consistent.
- Scenes: use godot_scene_tree / godot_edit_scene (auto-opens, auto-saves) rather than hand-editing .tscn files.
- Run and look: godot_run, godot_logs, godot_screenshot, godot_input_send, godot_runtime_inspect.
- Debug: launch through godot_debug_set (not godot_run) so breakpoints hit; then godot_debug_state / godot_debug_eval / godot_debug_control.
- Something off: call godot_status first."""

var _server
var _registry
var _runtime
var _dap
var _lsp
var _relay
var _scene_ops
var _misc_ops
var _file_sync
var _file_ops
var _export_strip
var _runtime_override

var _attempted_port := 0
var _watch_elapsed := 0.0
var _ports := { "lsp": 6005, "dap": 6006 }


func _enter_tree() -> void:
	_register_setting()

	_relay = DebuggerRelay.new()
	add_debugger_plugin(_relay)

	_export_strip = ExportAutoloadStrip.new(RUNTIME_AUTOLOAD_NAME)
	add_export_plugin(_export_strip)

	_runtime_override = RuntimeOverride.new(RUNTIME_AUTOLOAD_NAME, RUNTIME_AUTOLOAD_PATH)
	_runtime_override.cleanup_stale()
	_relay.game_event.connect(_on_relay_game_event)

	_runtime = RuntimeBridge.new()
	_runtime.name = "RuntimeBridge"
	add_child(_runtime)
	_runtime.attach(_relay)

	_dap = DapClient.new()
	_dap.name = "DapClient"
	add_child(_dap)
	_lsp = LspClient.new()
	_lsp.name = "LspClient"
	add_child(_lsp)

	_scene_ops = OpsScene.new(get_undo_redo())
	_misc_ops = OpsMisc.new()
	_misc_ops.setup_activity()
	_file_sync = FileSync.new()
	_file_ops = FileOps.new(_file_sync)
	scene_saved.connect(func(path: String) -> void:
		_misc_ops.record_human_event("scene_saved", { "path": path })
		_file_sync.note_saved(path))
	resource_saved.connect(func(res: Resource) -> void:
		_misc_ops.record_human_event("resource_saved", { "path": res.resource_path })
		_file_sync.note_saved(res.resource_path))

	_registry = ToolRegistry.new()
	_registry.add_group(ToolsScene.new(_scene_ops, _misc_ops, self))
	_registry.add_group(ToolsRun.new(_runtime, _misc_ops, _lsp))
	_registry.add_group(ToolsDebug.new(_dap, _runtime, _misc_ops, Callable(self, "_prepare_runtime_launch")))
	_registry.add_group(ToolsEnv.new(_runtime, _misc_ops, _dap, _lsp, _file_sync, _file_ops, Callable(self, "_port_report")))

	_server = McpServer.new()
	_server.name = "McpServer"
	_server.registry = _registry
	_server.instructions = INSTRUCTIONS
	_server.log_line.connect(func(line: String) -> void: print("[simple-godot-mcp] ", line))
	add_child(_server)

	add_tool_menu_item(MENU_WRITE_MCP, Callable(self, "_write_mcp_json"))
	_refresh_service_ports()
	_apply_port_setting()
	if OS.get_environment("SIMPLE_GODOT_MCP_SELFTEST") != "":
		_run_selftest.call_deferred(OS.get_environment("SIMPLE_GODOT_MCP_SELFTEST"))


func _exit_tree() -> void:
	remove_tool_menu_item(MENU_WRITE_MCP)
	if _server != null:
		_server.stop()
		_server.queue_free()
		_server = null
	for node in [_dap, _lsp, _runtime]:
		if node != null:
			node.queue_free()
	_dap = null
	_lsp = null
	_runtime = null
	if _relay != null:
		remove_debugger_plugin(_relay)
		_relay = null
	if _export_strip != null:
		remove_export_plugin(_export_strip)
		_export_strip = null
	if _runtime_override != null:
		_runtime_override.restore()
		_runtime_override = null


func _build() -> bool:
	_prepare_runtime_launch()
	return true


func _process(delta: float) -> void:
	_watch_elapsed += delta
	if _watch_elapsed < WATCH_INTERVAL_SEC:
		return
	_watch_elapsed = 0.0
	_refresh_service_ports()
	_apply_port_setting()
	_file_sync.snapshot_missing()
	if _runtime_override != null:
		_runtime_override.restore_if_expired()


# ---- Port setting ---------------------------------------------------------------


func _register_setting() -> void:
	if not ProjectSettings.has_setting(SETTING_PORT):
		ProjectSettings.set_setting(SETTING_PORT, 0)
	ProjectSettings.set_initial_value(SETTING_PORT, 0)
	ProjectSettings.add_property_info({
		"name": SETTING_PORT,
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_RANGE,
		"hint_string": "0,65535,1",
	})


func _configured_port() -> int:
	return int(ProjectSettings.get_setting(SETTING_PORT, 0))


## Start/stop/restart the server so it matches the project setting.
func _apply_port_setting() -> void:
	var wanted := _configured_port()
	# One attempt per distinct value: a failed bind is reported once and only
	# retried after the setting changes.
	if wanted == _attempted_port:
		return
	_server.stop()
	_attempted_port = wanted
	if wanted <= 0:
		return
	var err: Error = _server.start(wanted)
	if err != OK:
		push_error("[simple-godot-mcp] cannot listen on 127.0.0.1:%d (%s). Free the port or change %s." % [wanted, error_string(err), SETTING_PORT])
		return
	print("[simple-godot-mcp] MCP server listening on http://127.0.0.1:%d/mcp" % wanted)


func _port_report() -> Dictionary:
	return { "mcp": _attempted_port if _server != null and _server.is_listening() else 0, "lsp": _ports["lsp"], "dap": _ports["dap"] }


func _prepare_runtime_launch() -> void:
	if _runtime_override != null and _configured_port() > 0:
		_runtime_override.inject()


func _on_relay_game_event(event: String, _data: Dictionary) -> void:
	if _runtime_override == null:
		return
	match event:
		"game_started":
			_runtime_override.on_game_started()
		"game_hello":
			_runtime_override.on_game_hello()
		"game_stopped":
			_runtime_override.on_game_stopped()


# ---- LSP / DAP ports ---------------------------------------------------------------
# Actual ports: --lsp-port / --dap-port command-line overrides win, else the
# editor settings values. The editor restarts both services when the setting
# changes, so we re-resolve periodically and drop stale connections.


func _refresh_service_ports() -> void:
	var ports := { "lsp": 6005, "dap": 6006 }
	var es := EditorInterface.get_editor_settings()
	if es != null:
		if es.has_setting("network/language_server/remote_port"):
			ports["lsp"] = int(es.get_setting("network/language_server/remote_port"))
		if es.has_setting("network/debug_adapter/remote_port"):
			ports["dap"] = int(es.get_setting("network/debug_adapter/remote_port"))
	var args := _engine_cmdline()
	for i in range(args.size()):
		var arg := args[i]
		if arg.begins_with("--lsp-port="):
			ports["lsp"] = int(arg.get_slice("=", 1))
		elif arg.begins_with("--dap-port="):
			ports["dap"] = int(arg.get_slice("=", 1))
		elif arg == "--lsp-port" and i + 1 < args.size():
			ports["lsp"] = int(args[i + 1])
		elif arg == "--dap-port" and i + 1 < args.size():
			ports["dap"] = int(args[i + 1])
	if ports["lsp"] != _ports["lsp"]:
		_lsp.reset()
	if ports["dap"] != _ports["dap"]:
		_dap.reset()
	_ports = ports
	_lsp.port = ports["lsp"]
	_dap.port = ports["dap"]


## The editor's full command line. OS.get_cmdline_args() omits the arguments
## the engine itself consumed — including --lsp-port / --dap-port, the ones we
## need — so on Linux the real command line is read from /proc. Elsewhere
## those overrides cannot be detected from GDScript; the editor settings
## values are used.
func _engine_cmdline() -> PackedStringArray:
	var args := OS.get_cmdline_args()
	if not FileAccess.file_exists("/proc/self/cmdline"):
		return args
	var file := FileAccess.open("/proc/self/cmdline", FileAccess.READ)
	if file == null:
		return args
	var raw := PackedByteArray()
	while not file.eof_reached():
		var chunk := file.get_buffer(4096)
		if chunk.is_empty():
			break
		raw.append_array(chunk)
	# Arguments are NUL-separated; split on the byte (a String cannot hold NUL).
	var full := PackedStringArray()
	var start := 0
	for i in range(raw.size()):
		if raw[i] == 0:
			if i > start:
				full.append(raw.slice(start, i).get_string_from_utf8())
			start = i + 1
	if start < raw.size():
		full.append(raw.slice(start).get_string_from_utf8())
	return full if not full.is_empty() else args


# ---- .mcp.json -----------------------------------------------------------------------


## Add/refresh the "godot" server entry in the project's .mcp.json so Claude
## Code (and other MCP clients) pick the server up when started in this
## project. Other servers in the file are preserved.
func _write_mcp_json() -> void:
	var port := _configured_port()
	if port <= 0:
		push_error("[simple-godot-mcp] set the project setting %s first (Project Settings → General → Simple Godot MCP → Mcp → Port)." % SETTING_PORT)
		return
	var path := ProjectSettings.globalize_path("res://").path_join(".mcp.json")
	var doc := {}
	if FileAccess.file_exists(path):
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		if typeof(parsed) != TYPE_DICTIONARY:
			push_error("[simple-godot-mcp] %s exists but is not a JSON object; not overwriting it." % path)
			return
		doc = parsed
	var servers: Dictionary = doc.get("mcpServers", {}) if typeof(doc.get("mcpServers", {})) == TYPE_DICTIONARY else {}
	servers["godot"] = { "type": "http", "url": "http://127.0.0.1:%d/mcp" % port }
	doc["mcpServers"] = servers
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("[simple-godot-mcp] cannot write %s (error %d)" % [path, FileAccess.get_open_error()])
		return
	file.store_string(JSON.stringify(doc, "  ") + "\n")
	print("[simple-godot-mcp] wrote %s" % path)


# ---- Self tests ------------------------------------------------------------------------
# SIMPLE_GODOT_MCP_SELFTEST=<name> runs a test inside the editor once it is up, prints
# "SELFTEST <name> PASS|FAIL" and quits with a matching exit code. Used with:
#   SIMPLE_GODOT_MCP_SELFTEST=sync godot --headless -e --path examples/dev-project


func _run_selftest(test_name: String) -> void:
	for i in range(60):
		await get_tree().process_frame
	var runner: Variant = load("res://addons/simple_godot_mcp/tests/%s_selftest.gd" % test_name)
	if runner == null:
		print("SELFTEST %s FAIL: no such test" % test_name)
		get_tree().quit(2)
		return
	var result: Variant = await runner.new().run(self, _file_sync)
	if typeof(result) != TYPE_DICTIONARY or not bool((result as Dictionary).get("completed", false)):
		print("SELFTEST %s FAIL: the test aborted before finishing (script error above?)" % test_name)
		get_tree().quit(1)
		return
	var failures: Array = result["failures"]
	for failure in failures:
		print("SELFTEST %s check failed: %s" % [test_name, failure])
	print("SELFTEST %s %s" % [test_name, "PASS" if failures.is_empty() else "FAIL"])
	get_tree().quit(0 if failures.is_empty() else 1)
