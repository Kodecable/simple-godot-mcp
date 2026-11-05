@tool
extends "res://addons/simple_godot_mcp/clients/framed_client.gd"
## Minimal JSON-RPC 2.0 client for Godot's built-in GDScript language server.
##
## Only what godot_validate needs: initialize handshake, didOpen/didChange
## with full-content sync, and publishDiagnostics collection. Godot publishes
## diagnostics only for documents the client has opened.

const REQUEST_TIMEOUT_MS := 15_000

var _next_id := 1
var _pending: Dictionary = {}  # id -> {done, ok, result, error}
var _initialized := false
var _diagnostics: Dictionary = {}  # uri -> Array
var _documents: Dictionary = {}  # uri -> {version, text}


func _init() -> void:
	super()
	label = "LSP"
	unavailable_hint = "Check Editor Settings → Network → Language Server is enabled."
	message_received.connect(_on_message)
	connection_closed.connect(_on_closed)


func _on_message(msg: Dictionary) -> void:
	if msg.has("id") and (msg.has("result") or msg.has("error")):
		var id := int(msg["id"])
		if not _pending.has(id):
			return
		var pending: Dictionary = _pending[id]
		_pending.erase(id)
		pending["done"] = true
		if msg.has("error"):
			pending["error"] = str((msg["error"] as Dictionary).get("message", "request failed")) if typeof(msg["error"]) == TYPE_DICTIONARY else "request failed"
		else:
			pending["ok"] = true
			pending["result"] = msg.get("result")
		return
	if str(msg.get("method", "")) == "textDocument/publishDiagnostics":
		var params: Dictionary = msg.get("params", {})
		var uri := str(params.get("uri", ""))
		if uri != "":
			_diagnostics[uri] = params.get("diagnostics", [])


func _on_closed() -> void:
	_initialized = false
	_documents.clear()
	for id in _pending.keys():
		var pending: Dictionary = _pending[id]
		pending["done"] = true
		pending["error"] = "language server connection closed. %s" % unavailable_hint
	_pending.clear()


func _request(method: String, params: Dictionary, timeout_ms: int = REQUEST_TIMEOUT_MS) -> Dictionary:
	var pending := { "done": false, "ok": false, "result": null, "error": "" }
	var err := await ensure_connected()
	if err != "":
		return { "ok": false, "error": err }
	var id := _next_id
	_next_id += 1
	_pending[id] = pending
	send_message({ "jsonrpc": "2.0", "id": id, "method": method, "params": params })
	var finished: bool = await wait_until(func() -> bool: return bool(pending["done"]), timeout_ms)
	if not finished:
		_pending.erase(id)
		return { "ok": false, "error": "LSP '%s' timed out after %dms" % [method, timeout_ms] }
	return pending


func _notify(method: String, params: Dictionary) -> void:
	send_message({ "jsonrpc": "2.0", "method": method, "params": params })


## initialize → initialized (idempotent). Returns "" or an error message.
func ensure_initialized(project_path: String) -> String:
	if _initialized and is_connected_to_service():
		return ""
	var reply := await _request("initialize", {
		"processId": null,
		"rootUri": path_to_uri(project_path),
		"capabilities": { "textDocument": { "synchronization": { "didSave": true }, "publishDiagnostics": {} } },
	})
	if not bool(reply["ok"]):
		return str(reply["error"])
	_notify("initialized", {})
	_initialized = true
	return ""


## Register a document (didOpen, or full-sync didChange when its text changed).
func open_document(uri: String, text: String) -> void:
	if _documents.has(uri):
		var known: Dictionary = _documents[uri]
		if known["text"] == text:
			return
		var version := int(known["version"]) + 1
		_notify("textDocument/didChange", {
			"textDocument": { "uri": uri, "version": version },
			"contentChanges": [{ "text": text }],
		})
		_documents[uri] = { "version": version, "text": text }
		_diagnostics.erase(uri)
		return
	_notify("textDocument/didOpen", {
		"textDocument": { "uri": uri, "languageId": "gdscript", "version": 1, "text": text },
	})
	_documents[uri] = { "version": 1, "text": text }


## Wait bounded for diagnostics (they arrive unsolicited after didOpen).
func wait_for_diagnostics(uri: String, wait_ms: int) -> Array:
	await wait_until(func() -> bool: return _diagnostics.has(uri), wait_ms)
	return _diagnostics.get(uri, [])


func reset() -> void:
	close_connection()
	_initialized = false
	_documents.clear()
	_diagnostics.clear()


## Absolute path → percent-encoded file:// URI (the form Godot's LSP matches).
static func path_to_uri(absolute_path: String) -> String:
	var p := absolute_path.replace("\\", "/")
	if not p.begins_with("/"):
		p = "/" + p
	var segments := p.split("/")
	var encoded: PackedStringArray = []
	for segment in segments:
		encoded.append(segment.uri_encode())
	return "file://" + "/".join(encoded)
