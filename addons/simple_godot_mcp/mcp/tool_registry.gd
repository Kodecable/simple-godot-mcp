@tool
extends RefCounted
## Name → tool definition table. A definition is
## {name, description, inputSchema, handler: Callable}; the handler takes the
## arguments Dictionary and returns an MCP result Dictionary (see result.gd),
## possibly after awaiting.

const Result := preload("res://addons/simple_godot_mcp/mcp/result.gd")

var _tools: Dictionary = {}
var _order: Array = []
var _groups: Array = []  # keeps handler-owning objects alive


## Register every definition of a tool group (an object with `definitions()`),
## and keep the group alive: handlers are Callables bound to it.
func add_group(group) -> void:
	_groups.append(group)
	for def in group.definitions():
		register(def)


func register(def: Dictionary) -> void:
	var tool_name := str(def["name"])
	if not _tools.has(tool_name):
		_order.append(tool_name)
	_tools[tool_name] = def


func list() -> Array:
	var out: Array = []
	for tool_name in _order:
		var def: Dictionary = _tools[tool_name]
		out.append({
			"name": tool_name,
			"description": def["description"],
			"inputSchema": def["inputSchema"],
		})
	return out


func has_tool(tool_name: String) -> bool:
	return _tools.has(tool_name)


func call_tool(tool_name: String, args: Dictionary) -> Dictionary:
	var def: Dictionary = _tools[tool_name]
	var handler: Callable = def["handler"]
	var reply: Variant = await handler.call(args)
	if typeof(reply) != TYPE_DICTIONARY or not (reply as Dictionary).has("content"):
		return Result.fail("tool '%s' returned an invalid result" % tool_name)
	return reply
