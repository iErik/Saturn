// Package protocol defines the saturnctl wire protocol: newline-delimited JSON
// requests, responses and events over a Unix socket. See
// docs/saturnctl-protocol.md for the specification.
package protocol

import "core:encoding/json"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

import "../jsonx"

NAME             :: "saturnctl"
VERSION          :: "0.1.0"
PROTOCOL_VERSION :: 1

// Longest request line the daemon accepts, in bytes.
MAX_LINE :: 1 << 20

Error_Code :: enum {
	Parse_Error,
	Invalid_Request,
	Unknown_Method,
	Invalid_Params,
	No_Compositor,
	Not_Supported,
	Compositor_Error,
	Internal_Error,
}

Error :: struct {
	code:    Error_Code,
	message: string,
}

error_code_string :: proc(code: Error_Code) -> string {
	switch code {
	case .Parse_Error:      return "parse_error"
	case .Invalid_Request:  return "invalid_request"
	case .Unknown_Method:   return "unknown_method"
	case .Invalid_Params:   return "invalid_params"
	case .No_Compositor:    return "no_compositor"
	case .Not_Supported:    return "not_supported"
	case .Compositor_Error: return "compositor_error"
	case .Internal_Error:   return "internal_error"
	}
	return "internal_error"
}

make_error :: proc(code: Error_Code, message: string) -> Error {
	return Error{code = code, message = message}
}

Request :: struct {
	// The request id, echoed back in the response. nil when the client sent none.
	id:     json.Value,
	method: string,
	// nil when the client sent no params.
	params: json.Object,
}

// parse_request parses one request line. On failure, the returned Request
// still carries the id when it could be read, so the error can be answered.
parse_request :: proc(line: string, allocator := context.allocator) -> (req: Request, err: Maybe(Error)) {
	root, perr := jsonx.parse(line, allocator)
	if perr != nil {
		return {}, make_error(.Parse_Error, "request is not valid JSON")
	}
	obj, is_obj := root.(json.Object)
	if !is_obj {
		return {}, make_error(.Invalid_Request, "request must be a JSON object")
	}
	req.id = obj["id"]
	method, has_method := obj["method"].(json.String)
	if !has_method || method == "" {
		return req, make_error(.Invalid_Request, "request needs a string \"method\"")
	}
	req.method = method
	if params, has_params := obj["params"]; has_params {
		#partial switch p in params {
		case json.Object:
			req.params = p
		case json.Null:
		case:
			return req, make_error(.Invalid_Request, "\"params\" must be an object")
		}
	}
	return req, nil
}

// write_result appends `{"id":<id>,"result":<result_json>}\n`.
// result_json must already be valid JSON.
write_result :: proc(b: ^strings.Builder, id: json.Value, result_json: string) {
	strings.write_string(b, `{"id":`)
	write_id(b, id)
	strings.write_string(b, `,"result":`)
	strings.write_string(b, result_json)
	strings.write_string(b, "}\n")
}

// write_error appends `{"id":<id>,"error":{"code":...,"message":...}}\n`.
write_error :: proc(b: ^strings.Builder, id: json.Value, err: Error) {
	strings.write_string(b, `{"id":`)
	write_id(b, id)
	strings.write_string(b, `,"error":{"code":`)
	jsonx.write_string_literal(b, error_code_string(err.code))
	strings.write_string(b, `,"message":`)
	jsonx.write_string_literal(b, err.message)
	strings.write_string(b, "}}\n")
}

// write_event appends `{"event":<name>,"data":<data_json>}\n`.
write_event :: proc(b: ^strings.Builder, name: string, data_json: string) {
	strings.write_string(b, `{"event":`)
	jsonx.write_string_literal(b, name)
	strings.write_string(b, `,"data":`)
	strings.write_string(b, data_json)
	strings.write_string(b, "}\n")
}

@(private)
write_id :: proc(b: ^strings.Builder, id: json.Value) {
	switch v in id {
	case nil, json.Null:
		strings.write_string(b, "null")
	case json.Integer:
		buf: [32]u8
		strings.write_string(b, strconv.write_int(buf[:], v, 10))
	case json.Float, json.Boolean, json.String, json.Array, json.Object:
		if !jsonx.write_value(b, id) {
			strings.write_string(b, "null")
		}
	}
}

// resolve_socket_path picks the daemon socket path: an explicit override, then
// $XDG_RUNTIME_DIR/saturnctl.sock, then /tmp/saturnctl-<uid>.sock.
resolve_socket_path :: proc(override, runtime_dir: string, uid: u32, allocator := context.allocator) -> string {
	if override != "" {
		return strings.clone(override, allocator)
	}
	if runtime_dir != "" {
		return strings.concatenate({strings.trim_right(runtime_dir, "/"), "/saturnctl.sock"}, allocator)
	}
	buf: [16]u8
	return strings.concatenate({"/tmp/saturnctl-", strconv.write_uint(buf[:], u64(uid), 10), ".sock"}, allocator)
}

// socket_path resolves the daemon socket path for this process: the --socket
// flag if given, then $SATURNCTL_SOCKET, then the defaults of
// resolve_socket_path.
socket_path :: proc(flag: string, allocator := context.allocator) -> string {
	override := flag
	if override == "" {
		override = os.get_env("SATURNCTL_SOCKET", context.temp_allocator)
	}
	runtime_dir := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	return resolve_socket_path(override, runtime_dir, u32(linux.getuid()), allocator)
}
