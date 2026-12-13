// Package jsonx holds small helpers for reading parsed JSON values and writing
// JSON text, shared by the protocol, the Compositor Backends and the daemon.
package jsonx

import "base:runtime"
import "core:encoding/json"
import "core:io"
import "core:math"
import "core:strconv"
import "core:strings"

@(private)
user_marshalers: map[typeid]json.User_Marshaler

// core:encoding/json writes every f64 with 16 decimals (2.14 becomes
// 2.1400000000000001). This marshaler writes the shortest text that reads
// back as the same number instead, and null for NaN and infinities, which
// JSON cannot represent.
@(init, private)
init_marshalers :: proc "contextless" () {
	context = runtime.default_context()
	json.set_user_marshalers(&user_marshalers)
	json.register_user_marshaler(typeid_of(f64), marshal_f64)
}

@(private)
marshal_f64 :: proc(w: io.Writer, v: any, _: ^json.Marshal_Options) -> json.Marshal_Error {
	f := (^f64)(v.data)^
	if math.is_nan(f) || math.is_inf(f) {
		_, err := io.write_string(w, "null")
		return err
	}
	buf: [64]u8
	s := strconv.write_float(buf[:], f, 'g', -1, 64)
	if len(s) > 0 && s[0] == '+' {
		s = s[1:]
	}
	_, err := io.write_string(w, s)
	return err
}

// parse parses strict JSON, keeping integers as json.Integer.
parse :: proc(text: string, allocator := context.allocator) -> (json.Value, json.Error) {
	return json.parse_string(text, json.Specification.JSON, true, allocator)
}

get :: proc(v: json.Value, key: string) -> (json.Value, bool) {
	obj, is_obj := v.(json.Object)
	if !is_obj {
		return nil, false
	}
	return obj[key]
}

get_object :: proc(v: json.Value, key: string) -> (obj: json.Object, ok: bool) {
	r := get(v, key) or_return
	obj, ok = r.(json.Object)
	return
}

get_array :: proc(v: json.Value, key: string) -> (arr: json.Array, ok: bool) {
	r := get(v, key) or_return
	arr, ok = r.(json.Array)
	return
}

get_string :: proc(v: json.Value, key: string, default := "") -> string {
	r, found := get(v, key)
	if !found {
		return default
	}
	s, ok := r.(json.String)
	return s if ok else default
}

get_int :: proc(v: json.Value, key: string, default: i64 = 0) -> i64 {
	r, found := get(v, key)
	if !found {
		return default
	}
	n, ok := as_int(r)
	return n if ok else default
}

get_f64 :: proc(v: json.Value, key: string, default: f64 = 0) -> f64 {
	r, found := get(v, key)
	if !found {
		return default
	}
	#partial switch x in r {
	case json.Float:
		return x
	case json.Integer:
		return f64(x)
	}
	return default
}

// get_bool also accepts integers (non-zero is true), because some compositors
// report flags such as fullscreen state as numbers.
get_bool :: proc(v: json.Value, key: string, default := false) -> bool {
	r, found := get(v, key)
	if !found {
		return default
	}
	#partial switch x in r {
	case json.Boolean:
		return x
	case json.Integer:
		return x != 0
	}
	return default
}

as_int :: proc(v: json.Value) -> (i64, bool) {
	#partial switch x in v {
	case json.Integer:
		return x, true
	case json.Float:
		return i64(x), true
	}
	return 0, false
}

// id_string renders an identifier that may be sent as a JSON string or number
// as a string. Null and missing values give ok = false.
id_string :: proc(v: json.Value, allocator := context.allocator) -> (s: string, ok: bool) {
	#partial switch x in v {
	case json.String:
		return strings.clone(x, allocator), true
	case json.Integer:
		buf: [32]u8
		return strings.clone(strconv.write_int(buf[:], x, 10), allocator), true
	}
	return "", false
}

// get_id reads v[key] with id_string.
get_id :: proc(v: json.Value, key: string, allocator := context.allocator) -> (id: string, ok: bool) {
	r := get(v, key) or_return
	return id_string(r, allocator)
}

// write_value appends v as compact JSON. Any Odin value json.marshal accepts
// works, including json.Value.
write_value :: proc(b: ^strings.Builder, v: any) -> bool {
	opt := json.Marshal_Options{}
	return json.marshal_to_builder(b, v, opt) == nil
}

// write_string_literal appends s as a quoted, escaped JSON string.
write_string_literal :: proc(b: ^strings.Builder, s: string) {
	str := s
	write_value(b, str)
}

// to_json marshals v to a compact JSON string. A nil or empty slice becomes
// "[]" rather than "null", so lists always serialize as arrays.
to_json :: proc(v: any, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	if !write_value(&b, v) {
		strings.builder_destroy(&b)
		return "null"
	}
	s := strings.to_string(b)
	if s == "null" && is_slice_type(v.id) {
		strings.builder_reset(&b)
		strings.write_string(&b, "[]")
		return strings.to_string(b)
	}
	return s
}

@(private)
is_slice_type :: proc(id: typeid) -> bool {
	ti := runtime.type_info_base(type_info_of(id))
	#partial switch _ in ti.variant {
	case ^runtime.Type_Info_Slice, ^runtime.Type_Info_Dynamic_Array:
		return true
	}
	return false
}
