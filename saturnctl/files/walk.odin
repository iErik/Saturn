package files

import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"

DEFAULT_MAX_ENTRIES :: 250_000
DEFAULT_MAX_DEPTH   :: 16
DEFAULT_MAX_WATCHES :: 4096
MIN_WATCH_BUDGET    :: 256

WATCH_MASK :: linux.Inotify_Event_Mask{
	.CREATE,
	.DELETE,
	.MOVED_FROM,
	.MOVED_TO,
	.DELETE_SELF,
	.MOVE_SELF,
}

Walk_Options :: struct {
	root:          string,
	max_entries:   int,
	max_depth:     int,
	max_watches:   int, // <= 0 uses read_inotify_watch_budget()
	watch_inotify: bool,
	stop_flag:     ^bool, // optional cooperative cancellation pointer
}

// is_ignored_name returns true for filenames/directories that should never be
// indexed or trigger inotify rebuilds.
is_ignored_name :: proc(name: string) -> bool {
	if name == "" || name[0] == '.' {
		return true
	}
	switch name {
	case "node_modules", "__pycache__", "CMakeFiles", "zig-cache", "zig-out", "lost+found":
		return true
	}
	return false
}

// read_inotify_watch_budget inspects /proc/sys/fs/inotify/max_user_watches and
// claims at most 25% of it (clamped to [MIN_WATCH_BUDGET, DEFAULT_MAX_WATCHES])
// so the indexer never starves editors, browsers, or other desktop tools.
read_inotify_watch_budget :: proc() -> int {
	fd, err := linux.open("/proc/sys/fs/inotify/max_user_watches", {.CLOEXEC})
	if err != .NONE {
		return 1024
	}
	defer linux.close(fd)

	buf: [64]u8
	n, rerr := linux.read(fd, buf[:])
	if rerr != .NONE || n <= 0 {
		return 1024
	}
	limit, ok := strconv.parse_int(strings.trim_space(string(buf[:n])))
	if !ok || limit <= 0 {
		return 1024
	}
	return clamp(limit / 4, MIN_WATCH_BUDGET, DEFAULT_MAX_WATCHES)
}

@(private)
Dir_Job :: struct {
	abs_path: string,
	rel_path: string, // "" for root, else "Documents/Code"
	disp_dir: string, // "~" for root, else "~/Documents/Code"
	depth:    u16,    // 0 for root
}

// walk_root traverses opts.root breadth-first into a fresh arena-backed
// Snapshot and optionally opens a fresh inotify fd watching shallow directories
// first up to the watch budget.
walk_root :: proc(opts: Walk_Options) -> (snap: ^Snapshot, inotify_fd: linux.Fd) {
	inotify_fd = -1
	start_ms := monotonic_ms()

	root := strings.trim_right(opts.root, "/")
	if root == "" {
		return nil, -1
	}

	max_entries := opts.max_entries if opts.max_entries > 0 else DEFAULT_MAX_ENTRIES
	max_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	max_watches := opts.max_watches
	if max_watches <= 0 {
		max_watches = read_inotify_watch_budget()
	}

	snap = new(Snapshot)
	snap.allocator = context.allocator
	if err := virtual.arena_init_growing(&snap.arena); err != nil {
		free(snap, snap.allocator)
		return nil, -1
	}
	a := virtual.arena_allocator(&snap.arena)
	snap.root = strings.clone(root, a)

	if opts.watch_inotify {
		if ifd, ierr := linux.inotify_init1({.NONBLOCK, .CLOEXEC}); ierr == .NONE {
			inotify_fd = ifd
		}
	}

	// Working queue lives in its own scratch arena so transient BFS strings
	// don't bloat the final Snapshot arena.
	scratch: virtual.Arena
	if err := virtual.arena_init_growing(&scratch); err != nil {
		if inotify_fd >= 0 {
			linux.close(inotify_fd)
		}
		destroy_snapshot(snap)
		return nil, -1
	}
	defer virtual.arena_destroy(&scratch)
	sa := virtual.arena_allocator(&scratch)

	queue := make([dynamic]Dir_Job, 0, 1024, sa)
	entries := make([dynamic]Entry, 0, 4096, a)

	append(&queue, Dir_Job{
		abs_path = snap.root,
		rel_path = "",
		disp_dir = strings.clone("~", a),
		depth    = 0,
	})

	dirent_buf := make([]u8, 64 * 1024, sa)
	watch_count := 0
	head := 0

	// Per-directory child list collected before emitting so marker files
	// (CACHEDIR.TAG, pyvenv.cfg, Cargo.toml, go.mod) can prune the directory
	// or specific build subdirectories cleanly.
	Raw_Child :: struct {
		name:   string,
		is_dir: bool,
		mtime:  i64,
	}
	children := make([dynamic]Raw_Child, 0, 128, sa)

	for head < len(queue) {
		if opts.stop_flag != nil && sync.atomic_load_explicit(opts.stop_flag, .Relaxed) {
			if inotify_fd >= 0 {
				linux.close(inotify_fd)
			}
			destroy_snapshot(snap)
			return nil, -1
		}

		job := queue[head]
		head += 1

		cdir := strings.clone_to_cstring(job.abs_path, sa)
		dfd, oerr := linux.open(cdir, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
		if oerr != .NONE {
			continue
		}

		clear(&children)
		skip_entire_dir := false
		has_cargo_toml := false
		has_go_mod := false

		for {
			n, gerr := linux.getdents(dfd, dirent_buf[:])
			if gerr == .EINTR {
				continue
			}
			if gerr != .NONE || n <= 0 {
				break
			}
			offs := 0
			for d in linux.dirent_iterate_buf(dirent_buf[:n], &offs) {
				name := linux.dirent_name(d)
				if name == "" || name == "." || name == ".." {
					continue
				}
				if name == "CACHEDIR.TAG" || name == "pyvenv.cfg" {
					skip_entire_dir = true
					break
				}
				if name == "Cargo.toml" {
					has_cargo_toml = true
				} else if name == "go.mod" {
					has_go_mod = true
				}
				if is_ignored_name(name) {
					continue
				}

				// Never follow symlinks when recursing; skip non-regular,
				// non-directory entries (sockets, fifos, devices).
				dtype := d.type
				if dtype == .LNK || dtype == .FIFO || dtype == .SOCK || dtype == .CHR || dtype == .BLK {
					continue
				}

				cname := strings.clone_to_cstring(name, sa)
				st: linux.Stat
				if ferr := linux.fstatat(dfd, cname, &st, {.SYMLINK_NOFOLLOW}); ferr != .NONE {
					continue
				}

				// Confirm type from stat mode (handles filesystems where d_type is UNKNOWN).
				ftype := transmute(u32)st.mode & S_IFMT
				is_dir := ftype == S_IFDIR
				is_reg := ftype == S_IFREG
				if !is_dir && !is_reg {
					continue
				}

				append(&children, Raw_Child{
					name   = strings.clone(name, sa),
					is_dir = is_dir,
					mtime  = i64(st.mtime.time_sec),
				})
			}
			if skip_entire_dir {
				break
			}
		}

		linux.close(dfd)

		if skip_entire_dir {
			continue
		}

		if inotify_fd >= 0 && watch_count < max_watches {
			if _, werr := linux.inotify_add_watch(inotify_fd, cdir, WATCH_MASK); werr == .NONE {
				watch_count += 1
			}
		}

		child_depth := job.depth + 1
		for ch in children {
			if ch.is_dir {
				if has_cargo_toml && ch.name == "target" {
					continue
				}
				if has_go_mod && ch.name == "vendor" {
					continue
				}
			}

			if len(entries) >= max_entries {
				snap.truncated = true
				break
			}

			abs_path := strings.concatenate({job.abs_path, "/", ch.name}, a)
			parent_slice := abs_path[:len(job.abs_path)]
			name_slice := abs_path[len(job.abs_path) + 1:]
			rel_path := ch.name if job.rel_path == "" else strings.concatenate({job.rel_path, "/", ch.name}, sa)
			name_lower := ascii_lower_clone(name_slice, a)
			rel_lower := ascii_lower_clone(rel_path, a)
			ext := "" if ch.is_dir else extract_ext_lower(name_lower)

			append(&entries, Entry{
				path       = abs_path,
				parent     = parent_slice,
				name       = name_slice,
				rel_dir    = job.disp_dir,
				name_lower = name_lower,
				rel_lower  = rel_lower,
				ext        = ext,
				kind       = classify_kind(ch.is_dir, ext),
				depth      = child_depth,
				mtime      = ch.mtime,
				is_dir     = ch.is_dir,
			})

			if ch.is_dir && int(child_depth) < max_depth {
				child_disp := strings.concatenate({"~/", rel_path}, a)
				append(&queue, Dir_Job{
					abs_path = abs_path,
					rel_path = rel_path,
					disp_dir = child_disp,
					depth    = child_depth,
				})
			}
		}

		if snap.truncated {
			break
		}
	}

	snap.entries = entries[:]
	snap.watches = watch_count
	snap.indexed_at = realtime_sec()
	snap.build_ms = max(monotonic_ms() - start_ms, 0)
	return snap, inotify_fd
}

@(private)
S_IFMT  :: u32(0o170000)
@(private)
S_IFDIR :: u32(0o040000)
@(private)
S_IFREG :: u32(0o100000)

@(private)
realtime_sec :: proc() -> i64 {
	if ts, err := linux.clock_gettime(.REALTIME); err == .NONE {
		return i64(ts.time_sec)
	}
	return 0
}

@(private)
monotonic_ms :: proc() -> i64 {
	if ts, err := linux.clock_gettime(.MONOTONIC); err == .NONE {
		return i64(ts.time_sec) * 1000 + i64(ts.time_nsec) / 1_000_000
	}
	return 0
}
