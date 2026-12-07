package protocol

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
test_parse_request_valid :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	req, err := parse_request(`{"id":7,"method":"windows.focus","params":{"id":"42"}}`)
	testing.expect(t, err == nil)
	testing.expect_value(t, req.method, "windows.focus")
	testing.expect_value(t, req.id.(json.Integer), 7)
	testing.expect_value(t, req.params["id"].(json.String), "42")
}

@(test)
test_parse_request_without_params :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	req, err := parse_request(`{"id":"a","method":"daemon.info"}`)
	testing.expect(t, err == nil)
	testing.expect(t, req.params == nil)
	testing.expect_value(t, req.id.(json.String), "a")
}

@(test)
test_parse_request_errors :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	Case :: struct {
		line: string,
		code: Error_Code,
	}
	cases := []Case{
		{`not json`, .Parse_Error},
		{`[1,2]`, .Invalid_Request},
		{`{"id":1}`, .Invalid_Request},
		{`{"id":1,"method":""}`, .Invalid_Request},
		{`{"id":1,"method":"x","params":[1]}`, .Invalid_Request},
		// JSON5 extensions are rejected: the protocol is strict JSON.
		{`{id:1,method:"x"}`, .Parse_Error},
	}
	for c in cases {
		_, err := parse_request(c.line)
		e, failed := err.?
		testing.expectf(t, failed, "expected %q to fail", c.line)
		if failed {
			testing.expectf(t, e.code == c.code, "%q: got %v, want %v", c.line, e.code, c.code)
		}
	}
}

@(test)
test_error_keeps_id :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	req, err := parse_request(`{"id":3,"method":5}`)
	testing.expect(t, err != nil)
	testing.expect_value(t, req.id.(json.Integer), 3)
}

@(test)
test_write_messages :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	defer free_all(context.temp_allocator)

	write_result(&b, json.Integer(1), `{"ok":true}`)
	testing.expect_value(t, strings.to_string(b), "{\"id\":1,\"result\":{\"ok\":true}}\n")

	strings.builder_reset(&b)
	write_error(&b, nil, make_error(.Unknown_Method, `no "x"`))
	testing.expect_value(t, strings.to_string(b), "{\"id\":null,\"error\":{\"code\":\"unknown_method\",\"message\":\"no \\\"x\\\"\"}}\n")

	strings.builder_reset(&b)
	write_result(&b, json.String("req-1"), "null")
	testing.expect_value(t, strings.to_string(b), "{\"id\":\"req-1\",\"result\":null}\n")

	strings.builder_reset(&b)
	write_event(&b, "focus.changed", "null")
	testing.expect_value(t, strings.to_string(b), "{\"event\":\"focus.changed\",\"data\":null}\n")
}

@(test)
test_resolve_socket_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := context.temp_allocator

	testing.expect_value(t, resolve_socket_path("/x/y.sock", "/run/user/1000", 1000, a), "/x/y.sock")
	testing.expect_value(t, resolve_socket_path("", "/run/user/1000", 1000, a), "/run/user/1000/saturnctl.sock")
	testing.expect_value(t, resolve_socket_path("", "/run/user/1000/", 1000, a), "/run/user/1000/saturnctl.sock")
	testing.expect_value(t, resolve_socket_path("", "", 1000, a), "/tmp/saturnctl-1000.sock")
}
