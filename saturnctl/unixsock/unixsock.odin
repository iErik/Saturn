// Package unixsock wraps the Linux syscalls saturnctl needs for Unix-domain
// stream sockets. Odin's core:net has no Unix-socket support.
package unixsock

import "base:intrinsics"
import "core:strings"
import "core:sys/linux"

Fd    :: linux.Fd
Errno :: linux.Errno

// make_addr builds a socket address for path. ok is false when the path does
// not fit in sun_path.
make_addr :: proc(path: string) -> (addr: linux.Sock_Addr_Un, ok: bool) {
	if len(path) == 0 || len(path) >= len(addr.sun_path) {
		return {}, false
	}
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], path)
	return addr, true
}

// connect opens a blocking connection to the socket at path. A non-zero
// timeout_ms bounds every later read and write on the socket.
connect :: proc(path: string, timeout_ms: int = 0) -> (fd: Fd, err: Errno) {
	addr, ok := make_addr(path)
	if !ok {
		return -1, .ENAMETOOLONG
	}
	fd = linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT) or_return
	if timeout_ms > 0 {
		set_timeout(fd, timeout_ms)
	}
	if cerr := linux.connect(fd, &addr); cerr != .NONE {
		linux.close(fd)
		return -1, cerr
	}
	return fd, .NONE
}

// listen binds a non-blocking listening socket at path, readable and writable
// only by the owner. The caller removes any stale file first.
listen :: proc(path: string, backlog: i32 = 16) -> (fd: Fd, err: Errno) {
	addr, ok := make_addr(path)
	if !ok {
		return -1, .ENAMETOOLONG
	}
	fd = linux.socket(.UNIX, .STREAM, {.CLOEXEC, .NONBLOCK}, .HOPOPT) or_return
	if berr := linux.bind(fd, &addr); berr != .NONE {
		linux.close(fd)
		return -1, berr
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	linux.chmod(cpath, {.IRUSR, .IWUSR})
	if lerr := linux.listen(fd, backlog); lerr != .NONE {
		linux.close(fd)
		return -1, lerr
	}
	return fd, .NONE
}

// accept takes one pending connection as a non-blocking socket.
accept :: proc(listen_fd: Fd) -> (Fd, Errno) {
	addr: linux.Sock_Addr_Un
	return linux.accept(listen_fd, &addr, {.CLOEXEC, .NONBLOCK})
}

set_timeout :: proc(fd: Fd, timeout_ms: int) {
	tv := linux.Time_Val{seconds = timeout_ms / 1000, microseconds = (timeout_ms % 1000) * 1000}
	linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.RCVTIMEO_OLD, &tv)
	linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.SNDTIMEO_OLD, &tv)
}

set_nonblocking :: proc(fd: Fd) -> Errno {
	flags, err := linux.fcntl(fd, linux.F_GETFL)
	if err != .NONE {
		return err
	}
	return linux.fcntl(fd, linux.F_SETFL, flags + {.NONBLOCK})
}

// write_all writes all of data to a blocking socket, retrying on EINTR.
write_all :: proc(fd: Fd, data: []u8) -> Errno {
	rest := data
	for len(rest) > 0 {
		n, err := linux.write(fd, rest)
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			return err
		}
		rest = rest[n:]
	}
	return .NONE
}

// read_until_eof reads a blocking socket until the peer closes it.
read_until_eof :: proc(fd: Fd, allocator := context.allocator) -> (data: []u8, err: Errno) {
	buf := make([dynamic]u8, 0, 4096, allocator)
	chunk: [4096]u8
	for {
		n, rerr := linux.read(fd, chunk[:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE {
			delete(buf)
			return nil, rerr
		}
		if n == 0 {
			break
		}
		append(&buf, ..chunk[:n])
	}
	return buf[:], .NONE
}

// read_line reads a blocking socket until the first newline and returns the
// line without it. Bytes after the newline are discarded, so use this only
// for one-reply connections.
read_line :: proc(fd: Fd, max_len: int, allocator := context.allocator) -> (line: string, err: Errno) {
	buf := make([dynamic]u8, 0, 4096, allocator)
	chunk: [4096]u8
	for {
		n, rerr := linux.read(fd, chunk[:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE {
			delete(buf)
			return "", rerr
		}
		if n == 0 {
			// The peer closed without a newline: return what arrived.
			return string(buf[:]), .NONE
		}
		start := len(buf)
		append(&buf, ..chunk[:n])
		for i in start ..< len(buf) {
			if buf[i] == '\n' {
				return string(buf[:i]), .NONE
			}
		}
		if len(buf) > max_len {
			delete(buf)
			return "", .EMSGSIZE
		}
	}
}

@(private)
Ucred :: struct {
	pid: i32,
	uid: u32,
	gid: u32,
}

// peer_uid returns the uid of the process on the other end of a connected
// socket (SO_PEERCRED).
peer_uid :: proc(fd: Fd) -> (uid: u32, ok: bool) {
	// core:sys/linux's getsockopt passes the size of the pointer rather than
	// the struct, which truncates ucred, so call the syscall directly.
	SOL_SOCKET  :: 1
	SO_PEERCRED :: 17
	cred: Ucred
	size := u32(size_of(Ucred))
	ret := intrinsics.syscall(linux.SYS_getsockopt, uintptr(fd), SOL_SOCKET, SO_PEERCRED, uintptr(&cred), uintptr(&size))
	if int(ret) < 0 {
		return 0, false
	}
	return cred.uid, true
}
