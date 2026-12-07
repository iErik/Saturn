package jsonx

import "core:encoding/json"
import "core:math"
import "core:testing"

@(test)
test_to_json_floats :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := context.temp_allocator

	S :: struct {
		load:  [3]f64,
		scale: f64,
		rate:  f64,
		nan:   f64,
	}
	got := to_json(S{load = {2.14, 1.81, 0}, scale = 1, rate = 143.998, nan = math.nan_f64()}, a)
	testing.expect_value(t, got, `{"load":[2.14,1.81,0],"scale":1,"rate":143.998,"nan":null}`)
}

@(test)
test_to_json_empty_slice :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	empty: []int
	testing.expect_value(t, to_json(empty, context.temp_allocator), "[]")
}

@(test)
test_getters :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	v, err := parse(`{"s":"x","i":3,"f":1.5,"b":true,"n":1,"z":null,"id":42,"sid":"0xab"}`)
	testing.expect(t, err == nil)
	testing.expect_value(t, get_string(v, "s"), "x")
	testing.expect_value(t, get_string(v, "z", "default"), "default")
	testing.expect_value(t, get_int(v, "i"), 3)
	testing.expect_value(t, get_int(v, "f"), 1)
	testing.expect_value(t, get_f64(v, "i"), 3)
	testing.expect_value(t, get_bool(v, "b"), true)
	testing.expect_value(t, get_bool(v, "n"), true)
	testing.expect_value(t, get_bool(v, "missing", true), true)

	id, ok := get_id(v, "id")
	testing.expect(t, ok)
	testing.expect_value(t, id, "42")
	sid, sok := get_id(v, "sid")
	testing.expect(t, sok)
	testing.expect_value(t, sid, "0xab")
	_, zok := get_id(v, "z")
	testing.expect(t, !zok)

	_, is_obj := v.(json.Object)
	testing.expect(t, is_obj)
}
