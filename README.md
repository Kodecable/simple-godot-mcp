# simple-godot-mcp

A Godot 4 editor plugin that exposes the live editor to coding agents (Claude Code, or any MCP client) over a local **MCP HTTP port**. No chat UI and no agent loop of its own: the agent runs elsewhere (a terminal), and this plugin gives it hands inside Godot — scene editing, running the game, screenshots and input injection, the debugger, the language server.

Written in pure GDScript. No Node process, no extra dependencies.

```
Claude Code / other MCP client ──HTTP POST /mcp──►  Godot editor (this plugin)
                                                      ├─ scene / resource / project ops   (editor APIs)
                                                      ├─ game runtime ops                 (editor↔game debugger channel → autoload in the game)
                                                      ├─ debugging                        (DAP client → editor's Debug Adapter)
                                                      └─ script diagnostics               (LSP client → editor's language server)
```

## Setup

1. Make `addons/simple_godot_mcp` available in your project (copy or symlink) and enable **Simple Godot MCP** in Project Settings → Plugins.
2. Set the project setting **`simple_godot_mcp/mcp/port`** to a port number (0 / unset = off). The plugin binds `127.0.0.1:<port>` exactly as configured: if the port is taken it reports the error and does not pick another one. Changing the setting while the editor runs restarts the listener.
3. Tell your agent about the server. `Project → Tools → Simple Godot MCP: Write .mcp.json` adds a `godot` entry to the project's `.mcp.json`:

   ```json
   { "mcpServers": { "godot": { "type": "http", "url": "http://127.0.0.1:8765/mcp" } } }
   ```

   Claude Code started in the project directory loads it (interactive sessions ask for approval once; `claude -p` loads it without asking).

Before launching the game from the editor, the plugin temporarily injects the `SimpleGodotMcpRuntime` autoload through `override.cfg` (preserving any existing user entries) and restores it as soon as the game connects — so `project.godot` is never modified and exports stay clean; see [Exporting](#exporting).

## Behavior

- **Several agents can connect at once** (HTTP, stateless). Requests are executed **strictly one at a time, in arrival order**: a request starts only after the previous one finished. Handlers await editor frames and debugger replies; they never block the editor.
- Everything is shared editor state: one open scene, one game process, one debug session. Two agents editing or debugging at the same time still affect each other; the serialization only prevents interleaved calls.
- Only loopback is bound, and requests with a non-loopback `Origin` header are rejected.
- Transport is Streamable HTTP, JSON responses only: no sessions, no SSE (`GET` answers 405).

## Tools (22)

| Group | Tool | What it does |
|---|---|---|
| Scene | `godot_scene_tree` | Node tree / node properties (target scene auto-opens) |
| | `godot_edit_scene` | Batch node ops (create_scene, add/remove/rename/reparent/move, set_properties, instance, attach_script, connect_signal), then save |
| | `godot_scene_preview` | Offscreen-render a scene to PNG, without running the game |
| | `godot_tilemap_edit` | TileMapLayer set/fill/erase/clear |
| | `godot_anim_edit` | AnimationPlayer animations, value tracks, loop, autoplay |
| | `godot_resource` | .tres create / load / set / duplicate |
| | `godot_project_settings` | Settings, main scene, autoloads, input map |
| Run | `godot_run` | Run / stop the game from the editor (F5/F6), optionally with command-line `args` |
| | `godot_logs` | The running game's print / error output |
| | `godot_screenshot` | Game viewport PNG, optionally saved to a given `path` |
| | `godot_input_send` | Inject key / typed text / mouse / action input |
| | `godot_runtime_inspect` | Live node tree and properties of the running game |
| | `godot_validate` | GDScript diagnostics from the language server |
| Debug | `godot_debug_set` | Breakpoints + launch under the debugger |
| | `godot_debug_control` | continue / pause / step / restart / stop |
| | `godot_debug_state` | Stack, variables, persistent watches |
| | `godot_debug_eval` | Evaluate an expression in the stopped frame |
| Env | `godot_status` | Health of every link (call first when something is off) |
| | `godot_classdb` | Live engine class API lookup |
| | `godot_editor_info` | Recent human activity, selection, open scenes |
| | `godot_sync_files` | `save` before the agent edits files on disk, `reload` after |
| | `godot_file_ops` | Safely `move` / `delete` project files with `.uid`/`.import` and `res://` reference rewriting |

Scripts and other plain files are edited by the agent directly on disk (its own file tools); `godot_sync_files` keeps the editor consistent with that, and `godot_file_ops` handles renames/moves/deletes safely:

- `godot_sync_files` `save` — flush unsaved scenes and scripts to disk (call before editing files by hand).
- `godot_sync_files` `reload` — rescan the filesystem, reload open scenes that changed on disk, re-read open scripts into their editor tabs and close the tabs of deleted scripts and scenes. A deleted scene left open would be written back to disk by the editor's next save of all scenes (`save`, or running the game with "save before running"); one with unsaved changes is kept and reported under `deleted_scenes_still_open` until `force: true`. Changes are detected by file hash against what the editor last saw, so no paths are needed; pass `paths` to force specific files. Scripts go through the script editor's own reload (the code that runs when the window regains focus), so the editor's per-tab record stays correct and its "files changed on disk" dialog does not appear afterwards; the user's `auto_reload_scripts_on_external_change` setting is switched on only for that call and restored.
- `godot_file_ops` `move` — move or rename files and folders (`moves: [{from, to}]`), carrying companion `.uid`/`.import` files, rewriting `res://` references across project text files, updating `ResourceUID` and cached resources, and refreshing open tabs. Refuses when affected files have unsaved changes unless `force: true`; supports `dry_run: true`. Relative `preload("x.gd")` paths and runtime-constructed paths are not rewritten.
- `godot_file_ops` `delete` — delete files (`paths: [...]`) with their companion `.uid`/`.import` files and close their open tabs. Refuses files still referenced elsewhere in the project (by `res://`, `uid://`, or binary dependencies) or with unsaved changes unless `force: true`. Sends to the system trash by default (`trash: false` deletes permanently); supports `dry_run: true`.
- A file that changed on disk **and** has unsaved editor changes is reported under `conflicts` and left alone. `force: true` reloads it anyway, discarding the editor's changes.
- Other resources the editor has loaded (a theme, a material, any `.tres`) are not tracked: list them in `paths` and the cached instance is refreshed in place (`reloaded_resources`). Otherwise the editor keeps its old copy and writes it back the next time it saves that resource, undoing the edit on disk.
- `godot_resource` `set` checks every property name first and saves nothing when one is unknown. Theme items that do not exist yet are addressed as `<type>/<colors|constants|font_sizes|fonts|icons|styles>/<name>` or `<type>/base_type`.

## Notes and limits

- Conditional breakpoints: Godot's debug adapter does not support them and halts unconditionally; `godot_debug_set` reports the dropped modifier.
- Launch the game through `godot_debug_set` for breakpoints to hit; a game started by `godot_run` is not attached to the debugger.
- A manual pause freezes the engine loop in C++, so the GDScript stack is empty until you continue; stop with breakpoints to inspect locals.
- Games started without a debugger connection (`--disable-debugger`, exported builds) cannot answer runtime tools; `godot_status` reports this.
- `godot_run` `args` reach the game after `--` (read them with `OS.get_cmdline_user_args()`). They replace the project's "Main Run Args" for that run only: the setting is swapped in memory and restored right after launch, never saved. The editor splits run args on spaces, so an argument cannot contain spaces or quotes.
- Screenshots and scene previews are written to `<project>/.godot/simple_godot_mcp/captures/` (newest 50 kept): inside the project, so a client whose shell has its own `/tmp` can read them, but never imported or listed by Godot. `godot_screenshot` takes a `path` (res://, absolute, or relative to the project root) to save elsewhere; those files are not pruned.
- `godot_scene_preview` and thumbnails need a real renderer: they do not work in a `--headless` editor.
- Editor LSP / DAP ports are read from Editor Settings → Network (or `--lsp-port` / `--dap-port`).

## Tests

Self tests run inside a real editor and exit with PASS/FAIL:

```bash
SIMPLE_GODOT_MCP_SELFTEST=sync godot --headless -e --path examples/dev-project
```

`run` covers `godot_run` `args` (the game receives them, the setting is restored, bad args are refused) and capture path resolution and pruning.

`inst` checks that `godot_edit_scene`'s `instance_scene` saves a plain instance, without copying the child scene root's properties or script into the parent as overrides.

`sync` covers `godot_sync_files` (change detection, untouched files, explicit paths, conflicts, `force`, deleted scripts and scenes, and that the editor's "changed on disk" dialog does not appear).

`file_ops` covers `godot_file_ops` (companion `.uid` handling, `res://` reference rewriting with path-boundary checks, folder moves, reference refusal on delete, open tab cleanup, `dry_run`, `force`, and protected paths).

`undo` checks that `godot_edit_scene`, `godot_tilemap_edit`, and `godot_anim_edit` batches register with `EditorUndoRedoManager` so editor Undo / Redo reverts and re-applies them cleanly.

`override` checks that `SimpleGodotMcpRuntime` is injected via `override.cfg` without touching `project.godot`, connects the runtime bridge, cleans up afterwards, and preserves user-authored `override.cfg` entries.

## Layout

```
addons/simple_godot_mcp/
├─ plugin.gd              # setting → server lifecycle, .mcp.json writer
├─ mcp/                   # HTTP server + JSON-RPC, tool registry, result builders
├─ tools/                 # tool definitions (scene, run, debug, env)
├─ clients/               # framed TCP client, DAP client, LSP client
├─ bridge/                # editor ops, file sync, debugger relay, runtime bridge, game-side autoload, export strip
└─ tests/                 # in-editor self tests (SIMPLE_GODOT_MCP_SELFTEST)
examples/dev-project/     # sample project (addon symlinked), .mcp.json included
```

## Credits

DAP/LSP client behavior, the runtime-bridge pattern and the activity feed come from [godot-breakpoint-mcp](https://github.com/mikmuellerdev/breakpoint-mcp) and [godot-mcp-bridge](https://github.com/Coding-Solo/godot-mcp-bridge); node and scene operations started from the AgentGodette fork.

## Exporting

The addon never runs in an exported game. The runtime autoload is injected only through a temporary `override.cfg` during editor runs and never written to `project.godot` (for projects that still have `SimpleGodotMcpRuntime` in `project.godot` from an older version, the export plugin also strips it in memory during export and restores it afterwards).

Exports still include the addon's files by default. To leave them all out, add this to the export preset's **Resources → Filters to exclude files**:

```
addons/simple_godot_mcp/*
```

The addon can't set this filter itself, because export plugins have no API for editing presets, and `skip()` never applies to scripts since Godot's built-in GDScript exporter consumes `.gd` files first. When a preset uses "Export all resources" without the filter, the export prints a warning.
