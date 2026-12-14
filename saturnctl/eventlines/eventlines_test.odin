package eventlines

import "core:strings"
import "core:testing"

// relevant stands in for a Compositor Backend: lines starting with "+" change
// the Compositor Model.
@(private = "file")
relevant :: proc(line: string) -> bool {
	return strings.has_prefix(line, "+")
}

@(private = "file")
feed_str :: proc(l: ^Lines, s: string, max_line := 8) -> (dirty: bool, dropped: bool) {
	return feed(l, transmute([]u8)s, max_line, relevant)
}

@(test)
test_split_across_reads :: proc(t: ^testing.T) {
	l: Lines
	defer destroy(&l)

	dirty, dropped := feed_str(&l, "-a\n+b", 16)
	testing.expect(t, !dirty)
	testing.expect(t, !dropped)
	testing.expect_value(t, string(l.buf[:]), "+b")
	dirty, dropped = feed_str(&l, "cd\n-e\n", 16)
	testing.expect(t, dirty)
	testing.expect(t, !dropped)
	testing.expect_value(t, len(l.buf), 0)
}

@(test)
test_line_at_cap :: proc(t: ^testing.T) {
	l: Lines
	defer destroy(&l)

	// 8 bytes, the cap, split over two reads.
	dirty, dropped := feed_str(&l, "+abc")
	testing.expect(t, !dropped)
	dirty, dropped = feed_str(&l, "defg\n")
	testing.expect(t, dirty)
	testing.expect(t, !dropped)
	testing.expect_value(t, len(l.buf), 0)
}

// recorded collects the lines record is handed (only one test uses it).
@(private = "file")
recorded: [dynamic]string

@(private = "file")
record :: proc(line: string) -> bool {
	append(&recorded, line)
	return false
}

@(test)
test_long_complete_line_is_dropped :: proc(t: ^testing.T) {
	l: Lines
	defer destroy(&l)

	// The long line is dropped; the lines around it are read.
	defer delete(recorded)
	dirty, dropped := feed(&l, transmute([]u8)string("-a\n-0123456789\n-b\n"), 8, record)
	testing.expect(t, dirty)
	testing.expect(t, dropped)
	testing.expect_value(t, len(recorded), 2)
	testing.expect_value(t, recorded[0], "-a")
	testing.expect_value(t, recorded[1], "-b")
	testing.expect_value(t, len(l.buf), 0)
}

@(test)
test_long_unterminated_line_is_skipped :: proc(t: ^testing.T) {
	l: Lines
	defer destroy(&l)

	// A line growing past the cap over several reads: the buffer is dropped at
	// once, and the rest of the line up to its newline is skipped.
	dirty, dropped := feed_str(&l, "-01234")
	testing.expect(t, !dropped)
	dirty, dropped = feed_str(&l, "56789")
	testing.expect(t, dirty)
	testing.expect(t, dropped)
	testing.expect_value(t, len(l.buf), 0)
	dirty, dropped = feed_str(&l, strings.repeat("x", 100, context.temp_allocator))
	testing.expect(t, !dirty)
	testing.expect(t, !dropped)
	testing.expect_value(t, len(l.buf), 0)

	// The next line is read as usual.
	dirty, dropped = feed_str(&l, "xx\n+ok\n")
	testing.expect(t, dirty)
	testing.expect(t, !dropped)
	testing.expect_value(t, len(l.buf), 0)
	free_all(context.temp_allocator)
}
