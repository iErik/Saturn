package files

import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:thread"

DEBOUNCE_NS          :: 400_000_000 // 400ms coalescing for bursty fs changes
PERIODIC_RESCAN_SEC  :: 15 * 60     // 15m safety rescan for unwatched deep dirs

// Service owns the background indexer thread, the active immutable Snapshot
// (read lock-free on the daemon's main epoll thread), and the fds that wake
// the epoll loop on index completion, inotify events, and debounce timers.
Service :: struct {
	root:        string,
	snap:        ^Snapshot, // owned by main thread once handed off
	inotify_fd:  linux.Fd,  // active inotify fd watched by epoll (-1 if none)
	done_fd:     linux.Fd,  // eventfd signaled when worker finishes a Snapshot
	debounce_fd: linux.Fd,  // timerfd for coalescing inotify bursts & periodic refresh
	max_entries: int,
	max_depth:   int,
	max_watches: int,

	// Synchronized handoff between worker thread and main thread.
	mu:                 sync.Mutex,
	cond:               sync.Cond,
	stop:               bool,
	requested:          bool,
	indexing:           bool,
	pending_snap:       ^Snapshot,
	pending_inotify_fd: linux.Fd,
	worker:             ^thread.Thread,
}

Service_Options :: struct {
	root:        string, // "" defaults to $HOME
	max_entries: int,
	max_depth:   int,
	max_watches: int,
}

create :: proc(opts := Service_Options{}) -> ^Service {
	root := opts.root
	if root == "" {
		root = os.get_env("HOME", context.temp_allocator)
	}
	root = strings.trim_right(root, "/")
	if root == "" {
		return nil
	}

	efd, eerr := linux.eventfd(0, {.NONBLOCK, .CLOEXEC})
	if eerr != .NONE {
		log.warnf("files: eventfd failed: %v", eerr)
		return nil
	}

	tfd, terr := linux.timerfd_create(.MONOTONIC, {.NONBLOCK, .CLOEXEC})
	if terr != .NONE {
		linux.close(efd)
		log.warnf("files: timerfd_create failed: %v", terr)
		return nil
	}

	svc := new(Service)
	svc.root = strings.clone(root)
	svc.inotify_fd = -1
	svc.done_fd = efd
	svc.debounce_fd = tfd
	svc.pending_inotify_fd = -1
	svc.max_entries = opts.max_entries
	svc.max_depth = opts.max_depth
	svc.max_watches = opts.max_watches
	svc.requested = true
	svc.indexing = true

	arm_timer_sec(svc.debounce_fd, PERIODIC_RESCAN_SEC)

	svc.worker = thread.create_and_start_with_poly_data(svc, worker_loop)
	return svc
}

destroy :: proc(svc: ^Service) {
	if svc == nil {
		return
	}
	sync.mutex_lock(&svc.mu)
	sync.atomic_store_explicit(&svc.stop, true, .Release)
	sync.cond_signal(&svc.cond)
	sync.mutex_unlock(&svc.mu)

	if svc.worker != nil {
		thread.join(svc.worker)
		thread.destroy(svc.worker)
	}

	if svc.pending_snap != nil {
		destroy_snapshot(svc.pending_snap)
	}
	if svc.pending_inotify_fd >= 0 {
		linux.close(svc.pending_inotify_fd)
	}
	if svc.snap != nil {
		destroy_snapshot(svc.snap)
	}
	for fd in ([]linux.Fd{svc.inotify_fd, svc.done_fd, svc.debounce_fd}) {
		if fd >= 0 {
			linux.close(fd)
		}
	}
	delete(svc.root)
	free(svc)
}

done_fd :: proc(svc: ^Service) -> linux.Fd {
	return svc.done_fd if svc != nil else -1
}

debounce_fd :: proc(svc: ^Service) -> linux.Fd {
	return svc.debounce_fd if svc != nil else -1
}

inotify_fd :: proc(svc: ^Service) -> linux.Fd {
	return svc.inotify_fd if svc != nil else -1
}

// request_reindex asks the background worker for a fresh walk. Returns true if
// a new walk was scheduled, false if one is already pending.
request_reindex :: proc(svc: ^Service) -> bool {
	if svc == nil {
		return false
	}
	sync.mutex_lock(&svc.mu)
	defer sync.mutex_unlock(&svc.mu)
	if svc.requested {
		return false
	}
	svc.requested = true
	svc.indexing = true
	sync.cond_signal(&svc.cond)
	return true
}

// on_done is called on the daemon's main epoll thread when done_fd is readable.
// It swaps in the completed Snapshot and returns the old and new inotify fds so
// the daemon can update its epoll registration cleanly.
on_done :: proc(svc: ^Service) -> (old_ifd, new_ifd: linux.Fd, swapped: bool) {
	if svc == nil {
		return -1, -1, false
	}
	drain_u64(svc.done_fd)

	sync.mutex_lock(&svc.mu)
	next_snap := svc.pending_snap
	next_ifd := svc.pending_inotify_fd
	svc.pending_snap = nil
	svc.pending_inotify_fd = -1
	sync.mutex_unlock(&svc.mu)

	if next_snap == nil {
		if next_ifd >= 0 {
			linux.close(next_ifd)
		}
		return -1, -1, false
	}

	destroy_snapshot(svc.snap)
	svc.snap = next_snap
	old_ifd = svc.inotify_fd
	svc.inotify_fd = next_ifd
	arm_timer_sec(svc.debounce_fd, PERIODIC_RESCAN_SEC)
	log.debugf(
		"files: indexed %d entries (%d watches) under %s in %dms",
		len(next_snap.entries),
		next_snap.watches,
		next_snap.root,
		next_snap.build_ms,
	)
	return old_ifd, next_ifd, true
}

// on_inotify drains pending inotify events and arms the 400ms debounce timer
// if any non-ignored file or directory changed (or the queue overflowed).
on_inotify :: proc(svc: ^Service) -> bool {
	if svc == nil || svc.inotify_fd < 0 {
		return false
	}
	buf: [16 * 1024]u8
	relevant := false
	for {
		n, err := linux.read(svc.inotify_fd, buf[:])
		if err == .EINTR {
			continue
		}
		if err != .NONE || n <= 0 {
			break
		}
		offs := 0
		for offs + size_of(linux.Inotify_Event) <= n {
			ev := (^linux.Inotify_Event)(&buf[offs])
			step := size_of(linux.Inotify_Event) + int(ev.len)
			if step <= 0 || offs + step > n {
				break
			}
			if .Q_OVERFLOW in ev.mask || .DELETE_SELF in ev.mask || .MOVE_SELF in ev.mask {
				relevant = true
			} else if ev.len > 0 {
				raw := buf[offs + size_of(linux.Inotify_Event) : offs + step]
				name := cstr_slice(raw)
				if !is_ignored_name(name) {
					relevant = true
				}
			}
			offs += step
		}
	}
	if relevant {
		arm_timer_ns(svc.debounce_fd, DEBOUNCE_NS)
	}
	return relevant
}

// on_debounce fires either 400ms after the last inotify change or on the
// 15-minute periodic safety timer, scheduling a background refresh.
on_debounce :: proc(svc: ^Service) {
	if svc == nil {
		return
	}
	drain_u64(svc.debounce_fd)
	request_reindex(svc)
}

status :: proc(svc: ^Service) -> Status {
	if svc == nil {
		return {}
	}
	sync.mutex_lock(&svc.mu)
	indexing := svc.indexing
	sync.mutex_unlock(&svc.mu)

	if svc.snap == nil {
		return Status{
			ready    = false,
			indexing = indexing,
			root     = svc.root,
		}
	}
	return Status{
		ready      = true,
		indexing   = indexing,
		root       = svc.snap.root,
		count      = len(svc.snap.entries),
		watches    = svc.snap.watches,
		truncated  = svc.snap.truncated,
		indexed_at = svc.snap.indexed_at,
		build_ms   = svc.snap.build_ms,
	}
}

search :: proc(
	svc: ^Service,
	query: string,
	opts: Search_Options,
	allocator := context.allocator,
) -> Search_Response {
	if svc == nil {
		return {}
	}
	sync.mutex_lock(&svc.mu)
	indexing := svc.indexing
	sync.mutex_unlock(&svc.mu)

	if svc.snap == nil {
		return Search_Response{
			ready    = false,
			indexing = indexing,
		}
	}
	hits := search_snapshot(svc.snap, query, opts, allocator)
	return Search_Response{
		ready    = true,
		indexing = indexing,
		total    = len(svc.snap.entries),
		results  = hits,
	}
}

@(private)
worker_loop :: proc(svc: ^Service) {
	for {
		sync.mutex_lock(&svc.mu)
		for !svc.stop && !svc.requested {
			sync.cond_wait(&svc.cond, &svc.mu)
		}
		if svc.stop {
			svc.indexing = false
			sync.mutex_unlock(&svc.mu)
			return
		}
		svc.requested = false
		svc.indexing = true
		sync.mutex_unlock(&svc.mu)

		snap, ifd := walk_root(Walk_Options{
			root          = svc.root,
			max_entries   = svc.max_entries,
			max_depth     = svc.max_depth,
			max_watches   = svc.max_watches,
			watch_inotify = true,
			stop_flag     = &svc.stop,
		})

		sync.mutex_lock(&svc.mu)
		if svc.stop {
			svc.indexing = false
			sync.mutex_unlock(&svc.mu)
			if snap != nil {
				destroy_snapshot(snap)
			}
			if ifd >= 0 {
				linux.close(ifd)
			}
			return
		}
		if snap != nil {
			if svc.pending_snap != nil {
				destroy_snapshot(svc.pending_snap)
			}
			if svc.pending_inotify_fd >= 0 {
				linux.close(svc.pending_inotify_fd)
			}
			svc.pending_snap = snap
			svc.pending_inotify_fd = ifd
		} else if ifd >= 0 {
			linux.close(ifd)
		}
		if !svc.requested {
			svc.indexing = false
		}
		sync.mutex_unlock(&svc.mu)

		if snap != nil {
			signal_u64(svc.done_fd)
		}
		free_all(context.temp_allocator)
	}
}

@(private)
signal_u64 :: proc(fd: linux.Fd) {
	val: u64 = 1
	bytes := (^[8]u8)(&val)[:]
	for {
		_, err := linux.write(fd, bytes)
		if err != .EINTR {
			return
		}
	}
}

@(private)
drain_u64 :: proc(fd: linux.Fd) {
	buf: [8]u8
	for {
		_, err := linux.read(fd, buf[:])
		if err != .EINTR {
			return
		}
	}
}

@(private)
arm_timer_ns :: proc(fd: linux.Fd, ns: uint) {
	spec := linux.ITimer_Spec{
		value = {
			time_sec  = ns / 1_000_000_000,
			time_nsec = ns % 1_000_000_000,
		},
	}
	_ = linux.timerfd_settime(fd, {}, &spec, nil)
}

@(private)
arm_timer_sec :: proc(fd: linux.Fd, sec: uint) {
	spec := linux.ITimer_Spec{
		value = {time_sec = sec},
	}
	_ = linux.timerfd_settime(fd, {}, &spec, nil)
}

@(private)
cstr_slice :: proc(raw: []u8) -> string {
	n := 0
	for n < len(raw) && raw[n] != 0 {
		n += 1
	}
	return string(raw[:n])
}
