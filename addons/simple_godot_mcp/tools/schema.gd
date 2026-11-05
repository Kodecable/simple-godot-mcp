@tool
extends RefCounted
## Tiny JSON-Schema builders so tool definitions stay readable.


static func object(properties: Dictionary = {}, required: Array = [], desc := "") -> Dictionary:
	var schema := { "type": "object", "properties": properties }
	if not required.is_empty():
		schema["required"] = required
	if desc != "":
		schema["description"] = desc
	return schema


static func string(desc := "") -> Dictionary:
	return _typed("string", desc)


static func number(desc := "") -> Dictionary:
	return _typed("number", desc)


static func boolean(desc := "") -> Dictionary:
	return _typed("boolean", desc)


static func any(desc := "") -> Dictionary:
	return { "description": desc } if desc != "" else {}


static func array(items: Dictionary, desc := "", min_items := 0) -> Dictionary:
	var schema := { "type": "array", "items": items }
	if desc != "":
		schema["description"] = desc
	if min_items > 0:
		schema["minItems"] = min_items
	return schema


## [x, y]-style fixed-length number pair/triple.
static func vec(length: int, desc := "") -> Dictionary:
	var schema := { "type": "array", "items": { "type": "number" }, "minItems": length, "maxItems": length }
	if desc != "":
		schema["description"] = desc
	return schema


static func choice(values: Array, desc := "") -> Dictionary:
	var schema := { "type": "string", "enum": values }
	if desc != "":
		schema["description"] = desc
	return schema


## Free-form object (map of name → value).
static func map(desc := "") -> Dictionary:
	return _typed("object", desc)


static func _typed(type_name: String, desc: String) -> Dictionary:
	var schema := { "type": type_name }
	if desc != "":
		schema["description"] = desc
	return schema
