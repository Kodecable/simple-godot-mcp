@tool
extends Node
## Minimal MCP server (Streamable HTTP, JSON responses only) on loopback TCP.
##
## One endpoint, POST /mcp, carrying JSON-RPC 2.0. Any number of agents may
## connect at once, but requests are executed strictly one at a time, in
## arrival order: a request is not started until the previous one has
## finished. (Handlers await editor frames / debugger replies; they never
## block the editor's main loop.)
##
## No sessions, no SSE: GET/DELETE answer 405. Only 127.0.0.1 is bound, and a
## browser Origin that is not loopback is rejected (DNS-rebinding guard).

signal log_line(message: String)

const Result := preload("res://addons/simple_godot_mcp/mcp/result.gd")

const ENDPOINT := "/mcp"
const SUPPORTED_PROTOCOLS: Array = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
const MAX_HEADER_BYTES := 64 * 1024
const MAX_BODY_BYTES := 32 * 1024 * 1024
const SERVER_NAME := "simple-godot-mcp"
const SERVER_VERSION := "0.2.0"

class Client:
	extends RefCounted
	var peer: StreamPeerTCP
	var buffer := PackedByteArray()
	var dead := false

var registry
var instructions := ""
var port := 0

var _server := TCPServer.new()
var _clients: Array = []
var _queue: Array = []
var _busy := false


func start(p_port: int) -> Error:
	port = p_port
	var err := _server.listen(port, "127.0.0.1")
	if err != OK:
		return err
	set_process(true)
	return OK


func stop() -> void:
	set_process(false)
	_server.stop()
	for client in _clients:
		client.peer.disconnect_from_host()
	_clients.clear()
	_queue.clear()


func is_listening() -> bool:
	return _server.is_listening()


func _process(_delta: float) -> void:
	while _server.is_connection_available():
		var client := Client.new()
		client.peer = _server.take_connection()
		client.peer.set_no_delay(true)
		_clients.append(client)
	var alive: Array = []
	for client in _clients:
		_poll_client(client)
		if client.dead:
			client.peer.disconnect_from_host()
		else:
			alive.append(client)
	_clients = alive


# ---- HTTP framing -------------------------------------------------------------


func _poll_client(client: Client) -> void:
	client.peer.poll()
	var status := client.peer.get_status()
	if status == StreamPeerTCP.STATUS_ERROR or status == StreamPeerTCP.STATUS_NONE:
		client.dead = true
		return
	if status == StreamPeerTCP.STATUS_CONNECTED:
		var available := client.peer.get_available_bytes()
		if available > 0:
			var chunk := client.peer.get_data(available)
			if chunk[0] == OK:
				client.buffer.append_array(chunk[1])
	else:
		return
	_parse_requests(client)
	_pump()


func _parse_requests(client: Client) -> void:
	while not client.dead:
		var header_end := _find_header_end(client.buffer)
		if header_end < 0:
			if client.buffer.size() > MAX_HEADER_BYTES:
				_write_now(client, 431, "request headers too large")
				client.dead = true
			return
		var head := client.buffer.slice(0, header_end).get_string_from_utf8()
		var lines := head.split("\r\n")
		var request_line := lines[0].split(" ")
		if request_line.size() < 2:
			_write_now(client, 400, "bad request line")
			client.dead = true
			return
		var headers := {}
		for i in range(1, lines.size()):
			var colon := lines[i].find(":")
			if colon > 0:
				headers[lines[i].substr(0, colon).strip_edges().to_lower()] = lines[i].substr(colon + 1).strip_edges()
		if headers.has("transfer-encoding"):
			_write_now(client, 411, "chunked request bodies are not supported; send Content-Length")
			client.dead = true
			return
		var content_length := int(headers.get("content-length", "0"))
		if content_length > MAX_BODY_BYTES:
			_write_now(client, 413, "request body too large")
			client.dead = true
			return
		var body_start := header_end + 4
		if client.buffer.size() < body_start + content_length:
			return
		var body := client.buffer.slice(body_start, body_start + content_length)
		client.buffer = client.buffer.slice(body_start + content_length)
		_queue.append({
			"client": client,
			"method": request_line[0].to_upper(),
			"path": request_line[1].split("?")[0],
			"headers": headers,
			"body": body.get_string_from_utf8(),
		})


func _find_header_end(buffer: PackedByteArray) -> int:
	var n := buffer.size()
	for i in range(0, n - 3):
		if buffer[i] == 13 and buffer[i + 1] == 10 and buffer[i + 2] == 13 and buffer[i + 3] == 10:
			return i
	return -1


func _write_now(client: Client, status: int, body: String, content_type := "text/plain; charset=utf-8", extra := "") -> void:
	var payload := body.to_utf8_buffer()
	var reason := {
		200: "OK", 202: "Accepted", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
		405: "Method Not Allowed", 411: "Length Required", 413: "Payload Too Large",
		431: "Request Header Fields Too Large",
	}.get(status, "Error")
	var head := "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n%sConnection: keep-alive\r\n\r\n" % [
		status, reason, content_type, payload.size(), extra]
	if client.peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return
	client.peer.put_data(head.to_utf8_buffer())
	if payload.size() > 0:
		client.peer.put_data(payload)


# ---- Serialized execution -----------------------------------------------------


func _pump() -> void:
	if _busy:
		return
	_busy = true
	while not _queue.is_empty():
		var item: Dictionary = _queue.pop_front()
		await _handle(item)
	_busy = false


func _handle(item: Dictionary) -> void:
	var client: Client = item["client"]
	var method: String = item["method"]
	var headers: Dictionary = item["headers"]
	if item["path"] != ENDPOINT and item["path"] != "/":
		_write_now(client, 404, "not found; the MCP endpoint is %s" % ENDPOINT)
		return
	if headers.has("origin") and not _origin_is_loopback(str(headers["origin"])):
		_write_now(client, 403, "forbidden origin")
		return
	if method != "POST":
		_write_now(client, 405, "use POST", "text/plain; charset=utf-8", "Allow: POST\r\n")
		return
	var parsed: Variant = JSON.parse_string(item["body"])
	if parsed == null:
		_write_now(client, 200, JSON.stringify(_error_reply(null, -32700, "parse error")), "application/json")
		return
	var replies: Array = []
	var is_batch := typeof(parsed) == TYPE_ARRAY
	var messages: Array = parsed if is_batch else [parsed]
	for message in messages:
		var reply: Variant = await _dispatch(message)
		if reply != null:
			replies.append(reply)
	if replies.is_empty():
		_write_now(client, 202, "")
		return
	var out: Variant = replies if is_batch else replies[0]
	_write_now(client, 200, JSON.stringify(out), "application/json")


func _origin_is_loopback(origin: String) -> bool:
	var host := origin.get_slice("://", 1) if origin.contains("://") else origin
	host = host.get_slice("/", 0)
	if host.begins_with("["):
		host = host.get_slice("]", 0).trim_prefix("[")
	else:
		host = host.get_slice(":", 0)
	return host == "localhost" or host == "127.0.0.1" or host == "::1"


# ---- JSON-RPC -----------------------------------------------------------------


func _dispatch(message: Variant) -> Variant:
	if typeof(message) != TYPE_DICTIONARY:
		return _error_reply(null, -32600, "invalid request")
	var msg: Dictionary = message
	if not msg.has("method"):
		return null  # a response from the client; nothing to do
	var rpc_method := str(msg["method"])
	var has_id := msg.has("id")
	var id: Variant = msg.get("id")
	# JSON parsing yields floats; echo whole numbers back as integers.
	if typeof(id) == TYPE_FLOAT and is_equal_approx(id, roundf(id)):
		id = int(id)
	var params: Dictionary = msg.get("params", {}) if typeof(msg.get("params", {})) == TYPE_DICTIONARY else {}
	if not has_id:
		return null  # notification (notifications/initialized, cancelled, ...)
	match rpc_method:
		"initialize":
			var wanted := str(params.get("protocolVersion", ""))
			var version: String = wanted if SUPPORTED_PROTOCOLS.has(wanted) else SUPPORTED_PROTOCOLS[0]
			return _result_reply(id, {
				"protocolVersion": version,
				"capabilities": { "tools": { "listChanged": false } },
				"serverInfo": { "name": SERVER_NAME, "version": SERVER_VERSION },
				"instructions": instructions,
			})
		"ping":
			return _result_reply(id, {})
		"tools/list":
			return _result_reply(id, { "tools": registry.list() })
		"tools/call":
			var tool_name := str(params.get("name", ""))
			if not registry.has_tool(tool_name):
				return _error_reply(id, -32602, "unknown tool: %s" % tool_name)
			var args: Dictionary = params.get("arguments", {}) if typeof(params.get("arguments", {})) == TYPE_DICTIONARY else {}
			log_line.emit("tool %s" % tool_name)
			var tool_result: Dictionary = await registry.call_tool(tool_name, args)
			return _result_reply(id, tool_result)
		"resources/list":
			return _result_reply(id, { "resources": [] })
		"prompts/list":
			return _result_reply(id, { "prompts": [] })
	return _error_reply(id, -32601, "method not found: %s" % rpc_method)


func _result_reply(id: Variant, result: Dictionary) -> Dictionary:
	return { "jsonrpc": "2.0", "id": id, "result": result }


func _error_reply(id: Variant, code: int, message: String) -> Dictionary:
	return { "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } }
