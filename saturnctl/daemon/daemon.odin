// Package daemon runs saturnctl's daemon: a single-threaded epoll loop that
// serves the protocol on a Unix socket, keeps a cached Compositor Model up to
// date from compositor events, and broadcasts changes to subscribers.
package daemon

import "base:intrinsics"
import "core:log"
import "core:strings"
import "core:sys/linux"

import "../backend"
import "../files"
import "../model"
import "../protocol"
import "../session"
import "../system"
import "../unixsock"

STATS_INTERVAL_SEC :: 2
MAX_OUT_BUFFER     :: 16 << 20
MAX_EVENTS         :: 64

// epoll tokens for the daemon's own fds. Clients get tokens from
// FIRST_CLIENT_TOKEN upwards and are never reused, so a stale event can't be
// applied to a newer client that got the same fd number.
TOKEN_LISTEN         :: 1
TOKEN_SIGNAL         :: 2
TOKEN_TIMER          :: 3
TOKEN_COMPOSITOR     :: 4
TOKEN_FILES_DONE     :: 5
TOKEN_FILES_DEBOUNCE :: 6
TOKEN_FILES_INOTIFY  :: 7
FIRST_CLIENT_TOKEN   :: 16

Options :: struct {
	socket_path: string, // "" uses protocol.socket_path's defaults
	compositor:  Maybe(model.Compositor_Kind),
	debug:       bool,
	no_files:    bool,
	files_root:  string, // "" defaults to $HOME
}

Daemon :: struct {
	epfd:               linux.Fd,
	lock_fd:            linux.Fd,
	listen_fd:          linux.Fd,
	signal_fd:          linux.Fd,
	timer_fd:           linux.Fd,
	socket_path:        string,
	session:            session.Session_Info,
	backend:            backend.Backend,
	compositor_version: string,
	clients:            map[u64]^Client,
	next_token:         u64,
	cache:              ^Cache, // nil until the first successful refresh
	sampler:            system.Sampler,
	host_json:          string,
	files:              ^files.Service,
	running:            bool,
	exit_code:          int,
}

run :: proc(opts: Options) -> int {
	context.logger = log.create_console_logger(.Debug if opts.debug else .Info, {.Level, .Time, .Terminal_Color})
	defer log.destroy_console_logger(context.logger)

	d: Daemon
	d.next_token = FIRST_CLIENT_TOKEN
	d.socket_path = protocol.socket_path(opts.socket_path)
	defer delete(d.socket_path)

	if !setup(&d, opts) {
		teardown(&d)
		return 1
	}
	log.infof("listening on %s", d.socket_path)

	d.running = true
	events: [MAX_EVENTS]linux.EPoll_Event
	for d.running {
		n, err := linux.epoll_wait(d.epfd, raw_data(events[:]), MAX_EVENTS, -1)
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			log.errorf("epoll_wait failed: %v", err)
			d.exit_code = 1
			break
		}
		dirty := false
		for ev in events[:n] {
			switch ev.data.u64 {
			case TOKEN_LISTEN:
				accept_clients(&d)
			case TOKEN_SIGNAL:
				drain(d.signal_fd)
				log.info("shutting down")
				d.running = false
			case TOKEN_TIMER:
				drain(d.timer_fd)
				on_timer(&d)
			case TOKEN_COMPOSITOR:
				changed, alive := backend.on_readable(d.backend)
				dirty ||= changed
				if !alive {
					log.error("lost the connection to the compositor")
					d.running = false
					d.exit_code = 1
				}
			case TOKEN_FILES_DONE:
				old_ifd, new_ifd, swapped := files.on_done(d.files)
				if swapped {
					if old_ifd >= 0 {
						_ = linux.epoll_ctl(d.epfd, .DEL, old_ifd, nil)
						linux.close(old_ifd)
					}
					if new_ifd >= 0 {
						watch(&d, new_ifd, TOKEN_FILES_INOTIFY)
					}
				}
			case TOKEN_FILES_DEBOUNCE:
				files.on_debounce(d.files)
			case TOKEN_FILES_INOTIFY:
				files.on_inotify(d.files)
			case:
				on_client_event(&d, ev)
			}
		}
		if dirty && d.running {
			refresh_cache(&d, broadcast_changes = true)
		}
		reap_clients(&d)
		free_all(context.temp_allocator)
	}

	teardown(&d)
	return d.exit_code
}

@(private)
setup :: proc(d: ^Daemon, opts: Options) -> bool {
	d.epfd, d.lock_fd, d.listen_fd, d.signal_fd, d.timer_fd = -1, -1, -1, -1, -1

	// Only the Daemon holding the lock may replace the socket file, so two
	// starting at once can't unlink each other's live socket.
	lock := lock_path(d.socket_path, context.temp_allocator)
	lock_fd, lock_err := take_lock(lock)
	if lock_err == .EWOULDBLOCK {
		log.errorf("another saturnctl daemon is already running on %s", d.socket_path)
		return false
	}
	if lock_err != .NONE {
		log.errorf("cannot lock %s: %v", lock, lock_err)
		return false
	}
	d.lock_fd = lock_fd

	// The lock is ours, but a Daemon from before the lock existed could still
	// answer on the socket; otherwise any file there is stale.
	if fd, err := unixsock.connect(d.socket_path, 500); err == .NONE {
		linux.close(fd)
		log.errorf("another saturnctl daemon is already listening on %s", d.socket_path)
		return false
	}
	cpath := cstr(d.socket_path)
	linux.unlink(cpath)

	lfd, lerr := unixsock.listen(d.socket_path)
	if lerr != .NONE {
		log.errorf("cannot listen on %s: %v", d.socket_path, lerr)
		return false
	}
	d.listen_fd = lfd

	sfd, serr := make_signal_fd()
	if serr != .NONE {
		log.errorf("cannot set up signal handling: %v", serr)
		return false
	}
	d.signal_fd = sfd

	tfd, terr := make_timer_fd(STATS_INTERVAL_SEC)
	if terr != .NONE {
		log.errorf("cannot create the stats timer: %v", terr)
		return false
	}
	d.timer_fd = tfd

	epfd, eerr := linux.epoll_create1({.FDCLOEXEC})
	if eerr != .NONE {
		log.errorf("epoll_create1 failed: %v", eerr)
		return false
	}
	d.epfd = epfd
	watch(d, d.listen_fd, TOKEN_LISTEN)
	watch(d, d.signal_fd, TOKEN_SIGNAL)
	watch(d, d.timer_fd, TOKEN_TIMER)

	system.sample(&d.sampler)
	d.host_json = to_json(system.read_host(context.temp_allocator))

	if !opts.no_files {
		d.files = files.create({root = opts.files_root})
		if d.files != nil {
			watch(d, files.done_fd(d.files), TOKEN_FILES_DONE)
			watch(d, files.debounce_fd(d.files), TOKEN_FILES_DEBOUNCE)
		}
	}

	connect_compositor(d, opts.compositor)
	return true
}

@(private)
connect_compositor :: proc(d: ^Daemon, override: Maybe(model.Compositor_Kind)) {
	d.session = session.detect(session.gather_env(context.temp_allocator), override)
	if d.session.compositor == .None {
		log.info("no compositor detected; serving system information only")
		return
	}
	log.infof("compositor: %s (%s) at %s", model.kind_name(d.session.compositor), session.source_name(d.session.source), d.session.endpoint)

	b := backend.create(d.session)
	if err, failed := backend.start_events(b).?; failed {
		log.warnf("cannot reach %s: %s; serving system information only", model.kind_name(d.session.compositor), err.message)
		backend.destroy(b)
		return
	}
	d.backend = b
	d.compositor_version = backend.version(b)
	watch(d, backend.event_fd(b), TOKEN_COMPOSITOR)
	refresh_cache(d, broadcast_changes = false)
}

@(private)
teardown :: proc(d: ^Daemon) {
	for _, c in d.clients {
		close_client(d, c)
	}
	delete(d.clients)
	if d.files != nil {
		if ifd := files.inotify_fd(d.files); ifd >= 0 && d.epfd >= 0 {
			_ = linux.epoll_ctl(d.epfd, .DEL, ifd, nil)
		}
		files.destroy(d.files)
		d.files = nil
	}
	if d.backend != nil {
		backend.destroy(d.backend)
	}
	if d.cache != nil {
		destroy_cache(d.cache)
	}
	if d.listen_fd >= 0 {
		linux.close(d.listen_fd)
		linux.unlink(cstr(d.socket_path))
	}
	// The lock goes last, after the socket file is gone. Its file stays:
	// unlinking it would let a Daemon lock a file nobody else can open.
	for fd in ([]linux.Fd{d.signal_fd, d.timer_fd, d.epfd, d.lock_fd}) {
		if fd >= 0 {
			linux.close(fd)
		}
	}
	delete(d.host_json)
	delete(d.compositor_version)
}

// take_lock opens the lock file at path and takes an exclusive flock on it
// without waiting. The Daemon holds it for its whole lifetime and the kernel
// drops it when the process exits, however it exits. While it is held,
// another take_lock on the same path fails with EWOULDBLOCK.
@(private)
take_lock :: proc(path: string) -> (linux.Fd, linux.Errno) {
	fd, err := linux.open(cstr(path), {.RDWR, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if err != .NONE {
		return -1, err
	}
	for {
		err = linux.flock(fd, {.EX, .NB})
		if err != .EINTR {
			break
		}
	}
	if err != .NONE {
		linux.close(fd)
		return -1, err
	}
	return fd, .NONE
}

// lock_path is the lock file serializing Daemons on socket_path. Unlike the
// socket path, it isn't limited to 107 bytes.
@(private)
lock_path :: proc(socket_path: string, allocator := context.allocator) -> string {
	return strings.concatenate({socket_path, ".lock"}, allocator)
}

@(private)
on_timer :: proc(d: ^Daemon) {
	system.sample(&d.sampler)
	if has_subscribers(d, .System) {
		stats := system.read_stats(&d.sampler)
		broadcast(d, .System, "system.stats", to_json(stats, context.temp_allocator))
	}
}

@(private)
watch :: proc(d: ^Daemon, fd: linux.Fd, token: u64, out := false) {
	ev := linux.EPoll_Event{events = {.IN}, data = {u64 = token}}
	if out {
		ev.events += {.OUT}
	}
	if err := linux.epoll_ctl(d.epfd, .ADD, fd, &ev); err != .NONE {
		log.errorf("epoll_ctl(ADD) failed: %v", err)
	}
}

// drain reads and discards whatever is pending on a signalfd or timerfd.
@(private)
drain :: proc(fd: linux.Fd) {
	buf: [128]u8
	for {
		_, err := linux.read(fd, buf[:])
		if err != .EINTR {
			return
		}
	}
}

// make_signal_fd blocks SIGINT, SIGTERM, SIGHUP and SIGPIPE, and returns a
// signalfd for the first three. With SIGPIPE blocked, writing to a closed
// client socket returns EPIPE instead of killing the daemon.
@(private)
make_signal_fd :: proc() -> (linux.Fd, linux.Errno) {
	add :: proc(set: ^linux.Sig_Set, sig: linux.Signal) {
		bit := uint(sig) - 1
		set[bit / (8 * size_of(uint))] |= 1 << (bit % (8 * size_of(uint)))
	}
	block: linux.Sig_Set
	add(&block, .SIGINT)
	add(&block, .SIGTERM)
	add(&block, .SIGHUP)
	add(&block, .SIGPIPE)
	if err := linux.rt_sigprocmask(.SIG_BLOCK, &block, nil); err != .NONE {
		return -1, err
	}
	watched: linux.Sig_Set
	add(&watched, .SIGINT)
	add(&watched, .SIGTERM)
	add(&watched, .SIGHUP)
	// core:sys/linux has no signalfd wrapper. The flags are SFD_NONBLOCK and
	// SFD_CLOEXEC, which equal O_NONBLOCK and O_CLOEXEC.
	SFD_FLAGS :: 0o4000 | 0o2000000
	ret := int(intrinsics.syscall(linux.SYS_signalfd4, ~uintptr(0), uintptr(&watched), size_of(linux.Sig_Set), SFD_FLAGS))
	if ret < 0 {
		return -1, linux.Errno(-ret)
	}
	return linux.Fd(ret), .NONE
}

@(private)
make_timer_fd :: proc(interval_sec: uint) -> (linux.Fd, linux.Errno) {
	fd, err := linux.timerfd_create(.MONOTONIC, {.NONBLOCK, .CLOEXEC})
	if err != .NONE {
		return -1, err
	}
	spec := linux.ITimer_Spec{
		interval = {time_sec = interval_sec},
		value    = {time_sec = interval_sec},
	}
	if serr := linux.timerfd_settime(fd, {}, &spec, nil); serr != .NONE {
		linux.close(fd)
		return -1, serr
	}
	return fd, .NONE
}
