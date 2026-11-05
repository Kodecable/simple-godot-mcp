@tool
extends RefCounted
## JSON → Godot value conversion for property writes.
##
## JSON has no Vector2/Color/NodePath/Resource, so a value arriving as
## [32, 32] or "#ff0000" must be converted to the type the target property
## actually has before `set()` — assigning the raw Array to a Vector2 property
## is silently ignored by the engine.


## Assign `value` to `target.prop`, converting it to the property's type, and
## verify by reading it back. Returns {ok, applied?, warning?, error?}.
static func assign(target: Object, prop: String, value: Variant) -> Dictionary:
	var info := property_info(target, prop)
	if info.is_empty():
		return { "ok": false, "error": "no property '%s' on %s" % [prop, target.get_class()] }
	var coerced: Variant = coerce(info, target.get(prop), value)
	target.set(prop, coerced)
	var after: Variant = target.get(prop)
	if not same_value(after, coerced):
		return {
			"ok": true,
			"applied": str(after),
			"warning": "'%s': wrote %s but it reads back as %s (expected type %s)" % [prop, str(coerced), str(after), type_string(int(info.get("type", TYPE_NIL)))],
		}
	return { "ok": true }


## Read-back comparison. Text types compare by content (a property declared as
## String may read back as StringName, e.g. Control.theme_type_variation), and
## int/float compare numerically; any other type mismatch is a real difference.
static func same_value(a: Variant, b: Variant) -> bool:
	var ta := typeof(a)
	var tb := typeof(b)
	if ta == tb:
		return a == b
	var text := [TYPE_STRING, TYPE_STRING_NAME, TYPE_NODE_PATH]
	if ta in text and tb in text:
		return str(a) == str(b)
	var number := [TYPE_INT, TYPE_FLOAT]
	if ta in number and tb in number:
		return is_equal_approx(float(a), float(b))
	return false


static func property_info(target: Object, prop: String) -> Dictionary:
	for info in target.get_property_list():
		if info.get("name", "") == prop:
			return info
	if target is Theme:
		return theme_item_info(prop)
	return {}


## A Theme only lists the items it already has; new ones are addressed as
## "<type>/<data type>/<name>" (or "<type>/base_type") and get their type from the
## data type, so set() creates them.
static func theme_item_info(prop: String) -> Dictionary:
	var parts := prop.split("/")
	if parts.size() == 2 and parts[1] == "base_type" and parts[0] != "":
		return { "name": prop, "type": TYPE_STRING_NAME }
	if parts.size() != 3 or parts[0] == "" or parts[2] == "":
		return {}
	match parts[1]:
		"colors":
			return { "name": prop, "type": TYPE_COLOR }
		"constants", "font_sizes":
			return { "name": prop, "type": TYPE_INT }
		"fonts", "icons", "styles":
			return { "name": prop, "type": TYPE_OBJECT }
	return {}


## Convert a JSON value to the type of the property described by `info`
## (a get_property_list() entry); `current` is the property's present value.
static func coerce(info: Dictionary, current: Variant, value: Variant) -> Variant:
	var type := int(info.get("type", TYPE_NIL))
	if type == TYPE_NIL:
		type = typeof(current)
	match type:
		TYPE_VECTOR2:
			if value is Array and value.size() >= 2:
				return Vector2(value[0], value[1])
		TYPE_VECTOR2I:
			if value is Array and value.size() >= 2:
				return Vector2i(int(value[0]), int(value[1]))
		TYPE_VECTOR3:
			if value is Array and value.size() >= 3:
				return Vector3(value[0], value[1], value[2])
		TYPE_VECTOR3I:
			if value is Array and value.size() >= 3:
				return Vector3i(int(value[0]), int(value[1]), int(value[2]))
		TYPE_VECTOR4:
			if value is Array and value.size() >= 4:
				return Vector4(value[0], value[1], value[2], value[3])
		TYPE_RECT2:
			if value is Array and value.size() >= 4:
				return Rect2(value[0], value[1], value[2], value[3])
		TYPE_RECT2I:
			if value is Array and value.size() >= 4:
				return Rect2i(int(value[0]), int(value[1]), int(value[2]), int(value[3]))
		TYPE_COLOR:
			if value is String:
				return Color.html(value)
			if value is Array and value.size() >= 3:
				return Color(float(value[0]), float(value[1]), float(value[2]), float(value[3]) if value.size() > 3 else 1.0)
		TYPE_NODE_PATH:
			if value is String:
				return NodePath(value)
		TYPE_STRING_NAME:
			if value is String:
				return StringName(value)
		TYPE_PACKED_VECTOR2_ARRAY:
			if value is Array:
				var points := PackedVector2Array()
				for item in value:
					if item is Array and item.size() >= 2:
						points.append(Vector2(item[0], item[1]))
				return points
		TYPE_PACKED_FLOAT32_ARRAY:
			if value is Array:
				return PackedFloat32Array(value)
		TYPE_PACKED_INT32_ARRAY:
			if value is Array:
				var ints := PackedInt32Array()
				for item in value:
					ints.append(int(item))
				return ints
		TYPE_PACKED_STRING_ARRAY:
			if value is Array:
				return PackedStringArray(value)
		TYPE_OBJECT:
			if value is String and String(value).begins_with("res://"):
				return load(String(value))
			if value is Dictionary and value.has("$resource"):
				return load(String(value["$resource"]))
		TYPE_INT:
			if value is float or value is bool:
				return int(value)
		TYPE_FLOAT:
			if value is int:
				return float(value)
		TYPE_BOOL:
			if value is String:
				return String(value).to_lower() == "true"
		TYPE_STRING:
			if value is float or value is int or value is bool:
				return str(value)
	return value
