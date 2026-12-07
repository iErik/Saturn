package daemon

import "core:log"
import "core:strings"
import "core:sys/linux"

import "../protocol"
import "../unixsock"

Topic :: enum {
	Compositor,
	System,
}

Topics :: bit_set[Topic]

Client :: struct {
	token:    u64,
	fd:       linux.Fd,
	in_buf:   [dynamic]u8,
	out_buf:  [dynamic]u8, // bytes the socket would not take yet
	want_out: bool,        // EPOLLOUT is registered
	topics:   Topics,
	eof:      bool,        // the peer stopped sending; close once replies are flushed
	dead:     bool,        // closed at the end of the loop iteration
}

@(private)
accept_clients :: proc(d: ^Daemon) {
	for {
		fd, err := unixsock.accept(d.listen_fd)
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			return
		}
		if err != .NONE {
			log.warnf("accept failed: %v", err)
			return
		}
		uid, ok := unixsock.peer_uid(fd)
		if !ok || uid != u32(linux.getuid()) {
			log.warnf("rejected a connection from uid %d", uid)
			linux.close(fd)
			continue
		}
		c := new(Client)
		c.token = d.next_token
		c.fd = fd
		d.next_token += 1
		d.clients[c.token] = c
		watch(d, fd, c.token)
		log.debugf("client %d connected", c.token)
	}
}

@(private)
on_client_event :: proc(d: ^Daemon, ev: linux.EPoll_Event) {
	c, found := d.clients[ev.data.u64]
	if !found || c.dead {
		return
	}
	if .OUT in ev.events {
		flush(d, c)
	}
	if .IN in ev.events {
		read_client(d, c)
	}
	if .HUP in ev.events || .ERR in ev.events {
		c.dead = true
	}
}

@(private)
read_client :: proc(d: ^Daemon, c: ^Client) {
	chunk: [16384]u8
	for {
		r, err := linux.read(c.fd, chunk[:])
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			break
		}
		if err != .NONE {
			c.dead = true
			break
		}
		if r == 0 {
			// The peer may have only shut down its write side (as
			// `socat` does at the end of its input), so answer what it
			// sent before closing.
			c.eof = true
			break
		}
		append(&c.in_buf, ..chunk[:r])
		if len(c.in_buf) > protocol.MAX_LINE {
			break
		}
	}

	start := 0
	for i in 0 ..< len(c.in_buf) {
		if c.in_buf[i] != '\n' {
			continue
		}
		line := strings.trim_space(string(c.in_buf[start:i]))
		start = i + 1
		if line != "" {
			handle_line(d, c, line)
		}
	}
	remove_range(&c.in_buf, 0, start)

	if len(c.in_buf) > protocol.MAX_LINE {
		b := strings.builder_make(context.temp_allocator)
		protocol.write_error(&b, nil, protocol.make_error(.Invalid_Request, "request line too long"))
		send(d, c, strings.to_string(b))
		c.dead = true
	}
	if c.eof {
		if len(c.out_buf) == 0 {
			c.dead = true
		} else {
			// A socket at EOF stays readable; watch only for writability
			// so the loop doesn't spin until the replies are flushed.
			set_want_out(d, c, true)
		}
	}
}

// send writes data to the client, keeping whatever the socket does not take
// for later. A client that falls too far behind is dropped.
@(private)
send :: proc(d: ^Daemon, c: ^Client, data: string) {
	if c.dead {
		return
	}
	rest := transmute([]u8)data
	if len(c.out_buf) == 0 {
		for len(rest) > 0 {
			n, err := linux.write(c.fd, rest)
			if err == .EINTR {
				continue
			}
			if err == .EAGAIN {
				break
			}
			if err != .NONE {
				c.dead = true
				return
			}
			rest = rest[n:]
		}
	}
	if len(rest) == 0 {
		return
	}
	if len(c.out_buf) + len(rest) > MAX_OUT_BUFFER {
		log.warnf("dropping client %d: it is not reading its events", c.token)
		c.dead = true
		return
	}
	append(&c.out_buf, ..rest)
	if !c.want_out {
		set_want_out(d, c, true)
	}
}

@(private)
flush :: proc(d: ^Daemon, c: ^Client) {
	written := 0
	for written < len(c.out_buf) {
		n, err := linux.write(c.fd, c.out_buf[written:])
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			break
		}
		if err != .NONE {
			c.dead = true
			return
		}
		written += n
	}
	remove_range(&c.out_buf, 0, written)
	if len(c.out_buf) == 0 {
		set_want_out(d, c, false)
		if c.eof {
			c.dead = true
		}
	}
}

@(private)
set_want_out :: proc(d: ^Daemon, c: ^Client, want: bool) {
	ev := linux.EPoll_Event{data = {u64 = c.token}}
	if !c.eof {
		ev.events += {.IN}
	}
	if want {
		ev.events += {.OUT}
	}
	if err := linux.epoll_ctl(d.epfd, .MOD, c.fd, &ev); err != .NONE {
		c.dead = true
		return
	}
	c.want_out = want
}

@(private)
close_client :: proc(d: ^Daemon, c: ^Client) {
	linux.epoll_ctl(d.epfd, .DEL, c.fd, nil)
	linux.close(c.fd)
	delete(c.in_buf)
	delete(c.out_buf)
	log.debugf("client %d disconnected", c.token)
	free(c)
}

@(private)
reap_clients :: proc(d: ^Daemon) {
	dead := make([dynamic]u64, 0, 4, context.temp_allocator)
	for token, c in d.clients {
		if c.dead {
			append(&dead, token)
		}
	}
	for token in dead {
		close_client(d, d.clients[token])
		delete_key(&d.clients, token)
	}
}

@(private)
has_subscribers :: proc(d: ^Daemon, topic: Topic) -> bool {
	for _, c in d.clients {
		if topic in c.topics && !c.dead {
			return true
		}
	}
	return false
}

// broadcast sends one event to every client subscribed to topic.
@(private)
broadcast :: proc(d: ^Daemon, topic: Topic, name, data_json: string) {
	if !has_subscribers(d, topic) {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	protocol.write_event(&b, name, data_json)
	line := strings.to_string(b)
	for _, c in d.clients {
		if topic in c.topics {
			send(d, c, line)
		}
	}
}
