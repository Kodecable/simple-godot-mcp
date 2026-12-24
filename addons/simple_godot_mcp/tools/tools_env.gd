@tool
extends RefCounted
## Environment tools (5): bridge/service health, engine class documentation,
## editor context (what the human just did, what's selected), file sync between
## the editor's buffers and disk, and safe move/delete with reference rewriting.

const S := preload("res://addons/simple_godot_mcp/tools/schema.gd")
const Result := preload("res://addons/simple_godot_mcp/mcp/result.gd")

var _runtime
var _misc_ops
var _dap
var _lsp
var _ports: Callable
var _file_sync
var _file_ops


## `ports` is a Callable returning {lsp, dap, mcp}.
func _init(runtime, misc_ops, dap, lsp, file_sync, file_ops, ports: Callable) -> void:
	_file_sync = file_sync
	_file_ops = file_ops
	_runtime = runtime
	_misc_ops = misc_ops
	_dap = dap
	_lsp = lsp
	_ports = ports


func definitions() -> Array:
	return [
		{
			"name": "godot_status",
			"description": "Health check: editor/project info, running-game state, runtime bridge, debug session, language server, ports. Call this first when something behaves unexpectedly — it names which link is down.",
			"inputSchema": S.object(),
			"handler": _status,
		},
		{
			"name": "godot_classdb",
			"description": "Query the engine's class database (live from the running editor, always version-matched): a class's methods/properties/signals/constants with signatures, one member in detail, or search classes by term. Use this instead of guessing engine APIs.",
			"inputSchema": S.object({
				"query": S.choice(["class", "member", "search"]),
				"class_name": S.string("Class for query=class/member, e.g. 'CharacterBody2D'"),
				"member": S.string("Method/property/signal/constant name for query=member"),
				"term": S.string("Substring for query=search, e.g. 'body' or 'tile'"),
			}, ["query"]),
			"handler": _classdb,
		},
		{
			"name": "godot_editor_info",
			"description": "What is happening in the editor: recent human activity (files edited, nodes selected, scenes saved — what the developer just did), current scene selection, or open scene tabs. Read before acting to avoid stepping on the human's work.",
			"inputSchema": S.object({
				"detail": S.choice(["activity", "selection", "scenes"], "activity = recent human actions; selection = selected nodes; scenes = open scene tabs + current"),
			}, ["detail"]),
			"handler": _editor_info,
		},
		{
			"name": "godot_sync_files",
			"description": "Keep the editor and files edited directly on disk consistent. action='save': flush the editor's unsaved scenes and scripts to disk — call BEFORE you edit project files by hand, so an unsaved editor buffer is not lost or overwritten. action='reload': rescan the filesystem, reload open scenes that changed on disk, re-read open scripts into their editor tabs and close the tabs of deleted scripts and scenes (a deleted scene left open is written back to disk by the editor's next save, e.g. before godot_run) — call AFTER you edit or delete files by hand, so the editor does not show its 'files changed on disk' dialog to the human. Without paths it detects what changed by itself (open scenes and scripts only); pass paths to force-reload specific files — other resources the editor holds (themes, materials, any .tres) are refreshed only when listed in paths, otherwise the editor keeps its old copy and writes it back on its next save. Files changed on disk that ALSO have unsaved editor changes are reported as conflicts and skipped unless force=true.",
			"inputSchema": S.object({
				"action": S.choice(["save", "reload"]),
				"paths": S.array(S.string(), "reload: res:// or absolute paths to force-reload. Omit to auto-detect what changed on disk"),
				"force": S.boolean("reload: also reload files that have unsaved editor changes, discarding those changes. Default false: such conflicts are reported and skipped"),
			}, ["action"]),
			"handler": _sync_files,
		},
		{
			"name": "godot_file_ops",
			"description": "Safely move/rename or delete project files inside the live editor, keeping references and companion files consistent.\n- action='move': move/rename files or folders (moves=[{from, to}]), carrying companion .uid/.import files, rewriting res:// references across project text files, updating ResourceUID and cached resources, and refreshing open tabs. Refuses when affected files have unsaved changes unless force=true. Relative preload paths and runtime-built paths are not rewritten.\n- action='delete': delete files (paths=[...]) with their companion .uid/.import files and close their open tabs. Refuses files still referenced elsewhere in the project (by res://, uid://, or binary dependencies) or with unsaved changes unless force=true. Sends to system trash by default (trash=false deletes permanently).",
			"inputSchema": S.object({
				"action": S.choice(["move", "delete"]),
				"moves": S.array(S.object({
					"from": S.string("Source res:// or absolute file/folder path"),
					"to": S.string("Destination res:// or absolute path (trailing '/' keeps the original name)"),
				}, ["from", "to"]), "move: list of {from, to} pairs"),
				"paths": S.array(S.string(), "delete: res:// or absolute file paths to delete"),
				"force": S.boolean("move: proceed despite unsaved affected files. delete: delete even if still referenced or unsaved. Default false"),
				"dry_run": S.boolean("Preview affected files and references without changing disk. Default false"),
				"trash": S.boolean("delete: send to system trash (default true) instead of permanent deletion"),
			}, ["action"]),
			"handler": _file_ops_handler,
		},
	]


func _status(_args: Dictionary) -> Dictionary:
	var out := {
		"editor": _misc_ops.op_env_status(),
		"runtime": _runtime.state,
		"runtime_bridge": "ready" if _runtime.bridge_ready else ("game running but autoload not ready yet (or launched without debugging)" if _runtime.state == "running" else "no game running"),
		"editor_breakpoints": _misc_ops.editor_breakpoints(),
		"debug": { "state": _dap.state, "session": _dap.has_session(), "connected": _dap.is_connected_to_service() },
		"language_server": { "connected": _lsp.is_connected_to_service() },
		"ports": _ports.call(),
	}
	return Result.json(out)


func _classdb(args: Dictionary) -> Dictionary:
	return Result.from_op(_misc_ops.op_classdb(args))


func _editor_info(args: Dictionary) -> Dictionary:
	return Result.from_op(_misc_ops.op_editor_info(args))


func _sync_files(args: Dictionary) -> Dictionary:
	var action := str(args.get("action", ""))
	match action:
		"save":
			return Result.json(_file_sync.save())
		"reload":
			return Result.json(_file_sync.reload(args.get("paths", []), bool(args.get("force", false))))
	return Result.fail("unknown action: %s" % action)


func _file_ops_handler(args: Dictionary) -> Dictionary:
	var action := str(args.get("action", ""))
	match action:
		"move":
			return Result.from_op(_file_ops.move(args.get("moves", []), bool(args.get("force", false)), bool(args.get("dry_run", false))))
		"delete":
			return Result.from_op(_file_ops.delete(args.get("paths", []), bool(args.get("force", false)), bool(args.get("dry_run", false)), bool(args.get("trash", true))))
	return Result.fail("unknown action: %s" % action)
