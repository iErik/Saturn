// Package eventlines splits a Compositor's event stream into lines, with a cap
// on a line's length so that a broken or hostile stream can't grow the
// Daemon's memory. It knows nothing about any Compositor: each Compositor
// Backend says what a line means.
package eventlines

import "core:bytes"

// Lines holds the part of the stream not yet split into lines: at most one
// unterminated line, never longer than the cap.
Lines :: struct {
	buf:      [dynamic]u8,
	skipping: bool, // inside a line that was too long: drop up to its '\n'
}

destroy :: proc(l: ^Lines) {
	delete(l.buf)
}

// feed takes data read from the stream and hands every complete line to
// on_line, which says whether that event may change the Compositor Model;
// dirty is true if one did. A line longer than max_line is dropped up to its
// newline instead, and the next line is read as usual: dropped is then true,
// and dirty too, since the event lost may have changed anything.
feed :: proc(l: ^Lines, data: []u8, max_line: int, on_line: proc(line: string) -> bool) -> (dirty: bool, dropped: bool) {
	rest := data
	for len(rest) > 0 {
		nl := bytes.index_byte(rest, '\n')
		if l.skipping {
			if nl < 0 {
				return
			}
			l.skipping = false
			rest = rest[nl + 1:]
			continue
		}
		if nl < 0 {
			// The start of a line, kept until its newline arrives.
			if len(l.buf) + len(rest) > max_line {
				clear(&l.buf)
				l.skipping = true
				dirty, dropped = true, true
				return
			}
			append(&l.buf, ..rest)
			return
		}
		piece := rest[:nl]
		rest = rest[nl + 1:]
		if len(l.buf) + len(piece) > max_line {
			clear(&l.buf)
			dirty, dropped = true, true
			continue
		}
		line := string(piece)
		if len(l.buf) > 0 {
			append(&l.buf, ..piece)
			line = string(l.buf[:])
		}
		if on_line(line) {
			dirty = true
		}
		clear(&l.buf)
	}
	return
}
