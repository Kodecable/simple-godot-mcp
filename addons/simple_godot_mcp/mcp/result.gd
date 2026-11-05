@tool
extends RefCounted
## MCP tool-result builders. Every tool handler returns one of these
## dictionaries: {content: [...], isError: bool}.

const PNG_MIME := "image/png"


static func text(message: String) -> Dictionary:
	return { "content": [{ "type": "text", "text": message }], "isError": false }


static func fail(message: String) -> Dictionary:
	return { "content": [{ "type": "text", "text": message }], "isError": true }


## Pretty JSON text for a data payload.
static func json(data: Variant) -> Dictionary:
	return text(JSON.stringify(_tidy(data), " "))


## Short summary line followed by the JSON payload.
static func report(summary: String, data: Variant) -> Dictionary:
	return text("%s\n%s" % [summary, JSON.stringify(_tidy(data), " ")])


## JSON parsing turns every number into a float, so counts and line numbers
## print as "14.0". Convert whole-number floats back to ints for display.
static func _tidy(value: Variant) -> Variant:
	match typeof(value):
		TYPE_FLOAT:
			var f: float = value
			if is_finite(f) and absf(f) < 1e15 and f == roundf(f):
				return int(f)
			return value
		TYPE_DICTIONARY:
			var out := {}
			for key in (value as Dictionary).keys():
				out[key] = _tidy(value[key])
			return out
		TYPE_ARRAY:
			var arr: Array = []
			for item in value:
				arr.append(_tidy(item))
			return arr
	return value


## Convert an editor-op reply ({ok, ...}) into a tool result: errors become
## isError results, success drops the `ok` flag and returns the rest as JSON.
static func from_op(reply: Dictionary) -> Dictionary:
	if not bool(reply.get("ok", false)):
		return fail(str(reply.get("error", "operation failed")))
	var data := reply.duplicate()
	data.erase("ok")
	return json(data)


## Read a PNG written by the editor/game and return it as image content.
static func image_from_file(path: String, caption: String) -> Dictionary:
	if path.is_empty():
		return fail("image path missing from the reply — no file was produced")
	var bytes := FileAccess.get_file_as_bytes(path)
	if bytes.is_empty():
		return fail("cannot read image file: %s" % path)
	return {
		"content": [
			{ "type": "image", "data": Marshalls.raw_to_base64(bytes), "mimeType": PNG_MIME },
			{ "type": "text", "text": caption },
		],
		"isError": false,
	}
