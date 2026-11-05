@tool
extends Node
## Raw-TCP client with LSP/DAP `Content-Length` framing:
##
##   Content-Length: <n>\r\n\r\n<n bytes of UTF-8 JSON>
##
## Godot serves both its GDScript language server (LSP) and its Debug Adapter
## (DAP) this way over loopback, so DapClient and LspClient both extend this.
## Everything is non-blocking: callers `await` and the editor loop keeps
## running (the servers live in this same process and are polled by it).

signal message_received(msg: Dictionary)
signal connection_closed

var label := "service"
var host := "127.0.0.1"
var port := 0
var unavailable_hint := ""

var _peer := StreamPeerTCP.new()
var _buffer := PackedByteArray()
var _was_connected := false


func _init() -> void:
	set_process(false)


func is_connected_to_service() -> bool:
	return _peer.get_status() == StreamPeerTCP.STATUS_CONNECTED


## Connect (idempotent). Returns "" on success, else an error message.
func ensure_connected(timeout_ms: int = 3000) -> String:
	if is_connected_to_service():
		return ""
	if port <= 0:
		return "%s port unknown" % label
	_peer = StreamPeerTCP.new()
	_buffer = PackedByteArray()
	var err := _peer.connect_to_host(host, port)
	if err != OK:
		return "%s unavailable at %s:%d (connect error %d). %s" % [label, host, port, err, unavailable_hint]
	var deadline := Time.get_ticks_msec() + timeout_ms
	while true:
		_peer.poll()
		var status := _peer.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED:
			break
		if status == StreamPeerTCP.STATUS_ERROR or status == StreamPeerTCP.STATUS_NONE:
			return "%s unavailable at %s:%d. %s" % [label, host, port, unavailable_hint]
		if Time.get_ticks_msec() > deadline:
			_peer.disconnect_from_host()
			return "%s connection to %s:%d timed out. %s" % [label, host, port, unavailable_hint]
		await get_tree().process_frame
	_peer.set_no_delay(true)
	_was_connected = true
	set_process(true)
	return ""


func send_message(msg: Dictionary) -> void:
	var body := JSON.stringify(msg).to_utf8_buffer()
	_peer.put_data(("Content-Length: %d\r\n\r\n" % body.size()).to_utf8_buffer())
	_peer.put_data(body)


func close_connection() -> void:
	_peer.disconnect_from_host()
	_buffer = PackedByteArray()
	set_process(false)
	if _was_connected:
		_was_connected = false
		connection_closed.emit()


## Await until `cond` returns true. False on timeout.
func wait_until(cond: Callable, timeout_ms: int) -> bool:
	var deadline := Time.get_ticks_msec() + timeout_ms
	while not cond.call():
		if Time.get_ticks_msec() > deadline:
			return false
		await get_tree().process_frame
	return true


func _process(_delta: float) -> void:
	_peer.poll()
	var status := _peer.get_status()
	if status == StreamPeerTCP.STATUS_CONNECTED:
		var available := _peer.get_available_bytes()
		if available > 0:
			var chunk := _peer.get_data(available)
			if chunk[0] == OK:
				_buffer.append_array(chunk[1])
				_decode_frames()
	elif _was_connected:
		close_connection()


func _decode_frames() -> void:
	while true:
		var header_end := -1
		for i in range(0, _buffer.size() - 3):
			if _buffer[i] == 13 and _buffer[i + 1] == 10 and _buffer[i + 2] == 13 and _buffer[i + 3] == 10:
				header_end = i
				break
		if header_end < 0:
			return
		var header := _buffer.slice(0, header_end).get_string_from_ascii()
		var length := -1
		for line in header.split("\r\n"):
			if line.to_lower().begins_with("content-length:"):
				length = int(line.get_slice(":", 1).strip_edges())
		var body_start := header_end + 4
		if length < 0:
			_buffer = _buffer.slice(body_start)  # malformed header block: resync
			continue
		if _buffer.size() < body_start + length:
			return
		var body := _buffer.slice(body_start, body_start + length).get_string_from_utf8()
		_buffer = _buffer.slice(body_start + length)
		var parsed: Variant = JSON.parse_string(body)
		if typeof(parsed) == TYPE_DICTIONARY:
			message_received.emit(parsed)
