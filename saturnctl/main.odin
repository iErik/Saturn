// saturnctl is Saturn's daemon and its command-line client
// in one binary. `saturnctl daemon` runs the daemon; every
// other subcommand is a client.
package main

import "core:fmt"
import "core:os"

import "client"
import "daemon"
import "model"
import "protocol"

main :: proc() {
	os.exit(run(os.args[1:]))
}

run :: proc(args: []string) -> int {
	socket_flag := ""
	rest := args

	// Global flags come before the command.
	for len(rest) > 0 {
		switch rest[0] {
		case "-h", "--help", "help":
			client.print_usage()
			return 0
		case "-V", "--version":
			fmt.printfln(
				"%s %s (protocol %d)",
				protocol.NAME,
				protocol.VERSION,
				protocol.PROTOCOL_VERSION,
			)
			return 0
		case "--socket":
			if len(rest) < 2 {
				fmt.eprintln("saturnctl: --socket needs a path")
				return 2
			}
			socket_flag = rest[1]
			rest = rest[2:]
			continue
		}

		break
	}

	if len(rest) > 0 && rest[0] == "daemon" {
		opts, ok := parse_daemon_flags(rest[1:], socket_flag)
		if !ok {
			return 2
		}

		return daemon.run(opts)
	}

	return client.run(rest, socket_flag)
}

parse_daemon_flags :: proc(
	args: []string,
	socket_flag: string,
) -> (opts: daemon.Options, ok: bool) {
	opts.socket_path = socket_flag

	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--debug":
			opts.debug = true
		case "--no-files":
			opts.no_files = true
		case "--files-root":
			if i + 1 >= len(args) {
				fmt.eprintln("saturnctl: --files-root needs a path")
				return opts, false
			}
			i += 1
			opts.files_root = args[i]
		case "--socket":
			if i + 1 >= len(args) {
				fmt.eprintln("saturnctl: --socket needs a path")
				return opts, false
			}

			i += 1
			opts.socket_path = args[i]
		case "--compositor":
			if i + 1 >= len(args) {
				fmt.eprintln("saturnctl: --compositor needs niri, hyprland or none")
				return opts, false
			}

			i += 1
			kind, known := model.kind_from_name(args[i])
			if !known {
				fmt.eprintfln("saturnctl: unknown compositor %q (use niri, hyprland or none)", args[i])
				return opts, false
			}

			opts.compositor = kind
		case:
			fmt.eprintfln("saturnctl: unknown daemon flag %q", args[i])
			return opts, false
		}
	}
	return opts, true
}
