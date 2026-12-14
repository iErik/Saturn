// Package client is saturnctl's command-line client: each subcommand sends one
// request to the daemon and prints the result as JSON on stdout.
package client

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

import "../jsonx"
import "../protocol"
import "../unixsock"

// Command maps a CLI subcommand to a protocol method.
Command :: struct {
	name:    string,
	method:  string,
	takes:   string, // name of the single required argument, "" for none
	summary: string,
}

COMMANDS := []Command{
	{"info",               "daemon.info",         "",   "daemon name, version and protocol version"},
	{"session",            "session.info",        "",   "the detected Compositor and Session"},
	{"outputs",            "outputs.list",        "",   "list Outputs"},
	{"workspaces",         "workspaces.list",     "",   "list Workspaces"},
	{"windows",            "windows.list",        "",   "list Windows"},
	{"focused-window",     "windows.focused",     "",   "the Focused Window, or null"},
	{"focus-window",       "windows.focus",       "id", "focus a Window"},
	{"close-window",       "windows.close",       "id", "close a Window"},
	{"activate-workspace", "workspaces.activate", "id", "switch to a Workspace"},
	{"host",               "system.host",         "",   "hostname, kernel and OS"},
	{"system",             "system.stats",        "",   "uptime, load, CPU and memory"},
	{"files-status",       "files.status",        "",   "file index status and stats"},
	{"reindex-files",      "files.reindex",       "",   "trigger a background file reindex"},
}

// run executes one client subcommand and returns the exit code.
run :: proc(args: []string, socket_flag: string) -> int {
	if len(args) == 0 {
		print_usage()
		return 2
	}
	path := protocol.socket_path(socket_flag, context.temp_allocator)
	name, rest := args[0], args[1:]

	switch name {
	case "subscribe":
		return subscribe(path, rest)
	case "search-files":
		return search_files(path, rest)
	case "call":
		if len(rest) < 1 || len(rest) > 2 {
			fail("usage: saturnctl call <method> [params-json]")
			return 2
		}
		params := rest[1] if len(rest) == 2 else "{}"
		v, err := jsonx.parse(params, context.temp_allocator)
		if _, is_obj := v.(json.Object); err != nil || !is_obj {
			fail("params must be a JSON object")
			return 2
		}
		return request(path, rest[0], params)
	}

	for cmd in COMMANDS {
		if cmd.name != name {
			continue
		}
		if cmd.takes == "" {
			if len(rest) != 0 {
				fail(fmt.tprintf("usage: saturnctl %s", cmd.name))
				return 2
			}
			return request(path, cmd.method, "{}")
		}
		if len(rest) != 1 {
			fail(fmt.tprintf("usage: saturnctl %s <%s>", cmd.name, cmd.takes))
			return 2
		}
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"`)
		strings.write_string(&b, cmd.takes)
		strings.write_string(&b, `":`)
		jsonx.write_string_literal(&b, rest[0])
		strings.write_string(&b, "}")
		return request(path, cmd.method, strings.to_string(b))
	}

	fail(fmt.tprintf("unknown command %q (see saturnctl --help)", name))
	return 2
}

print_usage :: proc() {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `usage: saturnctl [--socket PATH] <command> [args]

Daemon:
  daemon [--compositor niri|hyprland|none] [--no-files] [--files-root PATH] [--debug]
                        run the daemon in the foreground

Commands:
`)
	for cmd in COMMANDS {
		label := cmd.name if cmd.takes == "" else fmt.tprintf("%s <%s>", cmd.name, cmd.takes)
		fmt.sbprintf(&b, "  %-22s%s\n", label, cmd.summary)
	}
	strings.write_string(&b, `  search-files [query] [--limit N] [--dirs]
                        search indexed files under $HOME
  subscribe [topic...]  stream events; topics: compositor, system (default: all)
  call <method> [json]  send any protocol method with optional params

The socket is --socket, else $SATURNCTL_SOCKET, else $XDG_RUNTIME_DIR/saturnctl.sock.
`)
	os.write_string(os.stdout, strings.to_string(b))
}

REQUEST_ID :: 1

@(private)
search_files :: proc(path: string, args: []string) -> int {
	query := ""
	has_query := false
	limit := 0
	dirs_only := false
	end_flags := false
	for i := 0; i < len(args); i += 1 {
		if !end_flags {
			switch args[i] {
			case "--":
				end_flags = true
				continue
			case "--limit", "-n":
				if i + 1 >= len(args) {
					fail("usage: saturnctl search-files [query] [--limit N] [--dirs]")
					return 2
				}
				i += 1
				n, ok := strconv.parse_int(args[i])
				if !ok || n < 1 || n > 100 {
					fail("--limit must be an integer between 1 and 100")
					return 2
				}
				limit = n
				continue
			case "--dirs":
				dirs_only = true
				continue
			}
		}
		if has_query {
			fail("usage: saturnctl search-files [query] [--limit N] [--dirs]")
			return 2
		}
		query = args[i]
		has_query = true
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"query":`)
	jsonx.write_string_literal(&b, query)
	if limit > 0 {
		fmt.sbprintf(&b, `,"limit":%d`, limit)
	}
	if dirs_only {
		strings.write_string(&b, `,"dirs_only":true`)
	}
	strings.write_string(&b, "}")
	return request(path, "files.search", strings.to_string(b))
}

// request sends one request, prints its result and returns the exit code.
@(private)
request :: proc(path, method, params_json: string) -> int {
	fd, ok := connect(path)
	if !ok {
		return 1
	}
	defer linux.close(fd)
	if !send_request(fd, method, params_json) {
		return 1
	}

	reader: Line_Reader
	prefix_result := fmt.tprintf(`{{"id":%d,"result":`, REQUEST_ID)
	prefix_id := fmt.tprintf(`{{"id":%d,`, REQUEST_ID)
	for {
		line, more := read_line(fd, &reader)
		if !more {
			fail("the daemon closed the connection without replying")
			return 1
		}
		if strings.has_prefix(line, prefix_result) && strings.has_suffix(line, "}") {
			fmt.println(line[len(prefix_result):len(line) - 1])
			return 0
		}
		if strings.has_prefix(line, prefix_id) {
			report_error(line)
			return 1
		}
		// Anything else is an event; this connection did not subscribe, so
		// skip it.
	}
}

@(private)
subscribe :: proc(path: string, topics: []string) -> int {
	b := strings.builder_make(context.temp_allocator)
	if len(topics) > 0 {
		strings.write_string(&b, `{"topics":[`)
		for t, i in topics {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			jsonx.write_string_literal(&b, t)
		}
		strings.write_string(&b, "]}")
	} else {
		strings.write_string(&b, "{}")
	}

	fd, ok := connect(path)
	if !ok {
		return 1
	}
	defer linux.close(fd)
	if !send_request(fd, "subscribe", strings.to_string(b)) {
		return 1
	}

	reader: Line_Reader
	prefix_id := fmt.tprintf(`{{"id":%d,`, REQUEST_ID)
	for {
		line, more := read_line(fd, &reader)
		if !more {
			return 0
		}
		if strings.has_prefix(line, prefix_id) {
			if strings.contains(line, `"error":`) {
				report_error(line)
				return 1
			}
			continue // the subscribe reply itself
		}
		fmt.println(line)
		free_all(context.temp_allocator)
	}
}

@(private)
connect :: proc(path: string) -> (linux.Fd, bool) {
	fd, err := unixsock.connect(path)
	if err != .NONE {
		fail(fmt.tprintf("cannot connect to %s (%v); is `saturnctl daemon` running?", path, err))
		return -1, false
	}
	return fd, true
}

@(private)
send_request :: proc(fd: linux.Fd, method, params_json: string) -> bool {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"id":%d,"method":`, REQUEST_ID)
	jsonx.write_string_literal(&b, method)
	strings.write_string(&b, `,"params":`)
	strings.write_string(&b, params_json)
	strings.write_string(&b, "}\n")
	if err := unixsock.write_all(fd, b.buf[:]); err != .NONE {
		fail(fmt.tprintf("cannot send the request: %v", err))
		return false
	}
	return true
}

@(private)
report_error :: proc(line: string) {
	v, err := jsonx.parse(line, context.temp_allocator)
	e, has_error := jsonx.get(v, "error")
	if err != nil || !has_error {
		fail(fmt.tprintf("unexpected reply: %s", line))
		return
	}
	fail(fmt.tprintf("%s: %s", jsonx.get_string(e, "code"), jsonx.get_string(e, "message")))
}

@(private)
fail :: proc(msg: string) {
	fmt.eprintfln("saturnctl: %s", msg)
}

@(private)
Line_Reader :: struct {
	buf:   [dynamic]u8,
	start: int,
}

// read_line returns the next line from a blocking socket; more is false at
// EOF or on error.
@(private)
read_line :: proc(fd: linux.Fd, r: ^Line_Reader) -> (line: string, more: bool) {
	if r.start > 0 {
		remove_range(&r.buf, 0, r.start)
		r.start = 0
	}
	scanned := 0
	for {
		for i in scanned ..< len(r.buf) {
			if r.buf[i] == '\n' {
				r.start = i + 1
				return string(r.buf[:i]), true
			}
		}
		scanned = len(r.buf)
		chunk: [8192]u8
		n, err := linux.read(fd, chunk[:])
		if err == .EINTR {
			continue
		}
		if err != .NONE || n == 0 {
			return "", false
		}
		append(&r.buf, ..chunk[:n])
	}
}
