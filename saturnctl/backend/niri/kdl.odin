package niri

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// A small reader for the KDL that niri's config is written in: nodes with
// arguments, properties and children; quoted, raw (`r#"…"#`, `#"…"#`) and
// bare values; `//`, `/* */` and `/-` comments; `\` line continuations. Type
// annotations are skipped. It reads both KDL 1 and 2 as far as niri's config
// uses them. Values keep their text; `quoted` says whether it was a string.

Kdl_Value :: struct {
	text:   string,
	quoted: bool,
}

Kdl_Prop :: struct {
	key:   string,
	value: Kdl_Value,
}

Kdl_Node :: struct {
	name:     string,
	args:     []Kdl_Value,
	props:    []Kdl_Prop,
	children: []Kdl_Node,
	line:     int, // the line its name is on, from 1
}

@(private = "file")
Kdl_Reader :: struct {
	src:       string,
	pos:       int,
	line:      int,
	allocator: runtime.Allocator,
	failed:    bool,
}

// kdl_parse reads a whole document. ok is false when the text is not KDL
// that this reader understands; what was read before the error is returned.
kdl_parse :: proc(src: string, allocator := context.allocator) -> (nodes: []Kdl_Node, ok: bool) {
	r := Kdl_Reader{src = strings.trim_prefix(src, "\xEF\xBB\xBF"), line = 1, allocator = allocator}
	list := read_nodes(&r, false)
	return list, !r.failed
}

@(private = "file")
read_nodes :: proc(r: ^Kdl_Reader, in_block: bool) -> []Kdl_Node {
	out := make([dynamic]Kdl_Node, 0, 8, r.allocator)
	for !r.failed {
		skip_space(r, true)
		if r.pos >= len(r.src) {
			if in_block {
				r.failed = true
			}
			break
		}
		c := r.src[r.pos]
		if c == '}' {
			if !in_block {
				r.failed = true
				break
			}
			r.pos += 1
			break
		}
		if c == ';' {
			r.pos += 1
			continue
		}
		skip := false
		if strings.has_prefix(r.src[r.pos:], "/-") {
			r.pos += 2
			skip_space(r, true)
			skip = true
		}
		node, ok := read_node(r)
		if !ok {
			r.failed = true
			break
		}
		if !skip {
			append(&out, node)
		}
	}
	return out[:]
}

@(private = "file")
read_node :: proc(r: ^Kdl_Reader) -> (node: Kdl_Node, ok: bool) {
	skip_type(r)
	name, nok := read_value(r)
	if !nok {
		return {}, false
	}
	node.name = name.text
	node.line = r.line
	args := make([dynamic]Kdl_Value, 0, 2, r.allocator)
	props := make([dynamic]Kdl_Prop, 0, 0, r.allocator)
	for {
		skip_space(r, false)
		if r.pos >= len(r.src) {
			break
		}
		c := r.src[r.pos]
		if c == '\n' || c == '\r' || c == ';' {
			r.pos += 1
			if c == '\n' {
				r.line += 1
			}
			break
		}
		if c == '}' {
			break
		}
		skip := false
		if strings.has_prefix(r.src[r.pos:], "/-") {
			r.pos += 2
			skip_space(r, false)
			skip = true
		}
		if r.pos < len(r.src) && r.src[r.pos] == '{' {
			r.pos += 1
			children := read_nodes(r, true)
			if r.failed {
				return {}, false
			}
			if !skip {
				node.children = children
			}
			continue
		}
		skip_type(r)
		v, vok := read_value(r)
		if !vok {
			return {}, false
		}
		if !v.quoted && r.pos < len(r.src) && r.src[r.pos] == '=' {
			r.pos += 1
			skip_type(r)
			pv, pok := read_value(r)
			if !pok {
				return {}, false
			}
			if !skip {
				append(&props, Kdl_Prop{v.text, pv})
			}
			continue
		}
		if !skip {
			append(&args, v)
		}
	}
	node.args = args[:]
	node.props = props[:]
	return node, true
}

// skip_space skips blanks, comments and line continuations; with newlines,
// line ends too.
@(private = "file")
skip_space :: proc(r: ^Kdl_Reader, newlines: bool) {
	for r.pos < len(r.src) {
		c := r.src[r.pos]
		switch {
		case c == ' ' || c == '\t':
			r.pos += 1
		case (c == '\n' || c == '\r') && newlines:
			if c == '\n' {
				r.line += 1
			}
			r.pos += 1
		case c == '\\':
			// A line continuation: `\`, maybe a comment, then the line end.
			r.pos += 1
			for r.pos < len(r.src) && (r.src[r.pos] == ' ' || r.src[r.pos] == '\t') {
				r.pos += 1
			}
			if strings.has_prefix(r.src[r.pos:], "//") {
				for r.pos < len(r.src) && r.src[r.pos] != '\n' {
					r.pos += 1
				}
			}
			if r.pos < len(r.src) && r.src[r.pos] == '\r' {
				r.pos += 1
			}
			if r.pos < len(r.src) && r.src[r.pos] == '\n' {
				r.pos += 1
				r.line += 1
			}
		case strings.has_prefix(r.src[r.pos:], "//"):
			for r.pos < len(r.src) && r.src[r.pos] != '\n' {
				r.pos += 1
			}
		case strings.has_prefix(r.src[r.pos:], "/*"):
			depth := 0
			for r.pos < len(r.src) {
				if strings.has_prefix(r.src[r.pos:], "/*") {
					depth += 1
					r.pos += 2
				} else if strings.has_prefix(r.src[r.pos:], "*/") {
					depth -= 1
					r.pos += 2
					if depth == 0 {
						break
					}
				} else {
					if r.src[r.pos] == '\n' {
						r.line += 1
					}
					r.pos += 1
				}
			}
		case:
			return
		}
	}
}

@(private = "file")
skip_type :: proc(r: ^Kdl_Reader) {
	if r.pos < len(r.src) && r.src[r.pos] == '(' {
		for r.pos < len(r.src) && r.src[r.pos] != ')' {
			r.pos += 1
		}
		if r.pos < len(r.src) {
			r.pos += 1
		}
	}
}

@(private = "file")
is_bare :: proc(c: u8) -> bool {
	switch c {
	case ' ', '\t', '\n', '\r', '(', ')', '{', '}', '[', ']', '/', '\\', '"', ';', '=', ',', '<', '>':
		return false
	}
	return true
}

@(private = "file")
read_value :: proc(r: ^Kdl_Reader) -> (Kdl_Value, bool) {
	if r.pos >= len(r.src) {
		return {}, false
	}
	rest := r.src[r.pos:]
	// Raw strings: r"…", r#"…"# (KDL 1) and #"…"# (KDL 2).
	hashes := 0
	start := 0
	if rest[0] == 'r' && len(rest) > 1 && (rest[1] == '"' || rest[1] == '#') {
		start = 1
	}
	for start + hashes < len(rest) && rest[start + hashes] == '#' {
		hashes += 1
	}
	if (start == 1 || hashes > 0) && start + hashes < len(rest) && rest[start + hashes] == '"' {
		body_from := start + hashes + 1
		closing := strings.concatenate({"\"", strings.repeat("#", hashes, context.temp_allocator)}, context.temp_allocator)
		end := strings.index(rest[body_from:], closing)
		if end < 0 {
			return {}, false
		}
		text := rest[body_from:body_from + end]
		r.line += strings.count(text, "\n")
		r.pos += body_from + end + len(closing)
		return Kdl_Value{strings.clone(text, r.allocator), true}, true
	}
	if rest[0] == '"' {
		b := strings.builder_make(r.allocator)
		i := 1
		for i < len(rest) {
			c := rest[i]
			if c == '"' {
				r.pos += i + 1
				return Kdl_Value{strings.to_string(b), true}, true
			}
			if c == '\n' {
				r.line += 1
			}
			if c != '\\' {
				strings.write_byte(&b, c)
				i += 1
				continue
			}
			if i + 1 >= len(rest) {
				return {}, false
			}
			e := rest[i + 1]
			i += 2
			switch e {
			case 'n':  strings.write_byte(&b, '\n')
			case 't':  strings.write_byte(&b, '\t')
			case 'r':  strings.write_byte(&b, '\r')
			case 'b':  strings.write_byte(&b, '\b')
			case 'f':  strings.write_byte(&b, '\f')
			case 's':  strings.write_byte(&b, ' ')
			case '"':  strings.write_byte(&b, '"')
			case '\\': strings.write_byte(&b, '\\')
			case '/':  strings.write_byte(&b, '/')
			case 'u':
				close := strings.index_byte(rest[i:], '}')
				if i >= len(rest) || rest[i] != '{' || close < 0 {
					return {}, false
				}
				n, nok := strconv.parse_u64_of_base(rest[i + 1:i + close], 16)
				if !nok {
					return {}, false
				}
				buf, w := utf8.encode_rune(rune(n))
				strings.write_bytes(&b, buf[:w])
				i += close + 1
			case ' ', '\t', '\n', '\r':
				// A whitespace escape (KDL 2): drops the blanks that follow.
				i -= 1
				for i < len(rest) && (rest[i] == ' ' || rest[i] == '\t' || rest[i] == '\n' || rest[i] == '\r') {
					if rest[i] == '\n' {
						r.line += 1
					}
					i += 1
				}
			case:
				return {}, false
			}
		}
		return {}, false
	}
	i := 0
	for i < len(rest) && is_bare(rest[i]) {
		i += 1
	}
	if i == 0 {
		return {}, false
	}
	r.pos += i
	return Kdl_Value{strings.clone(rest[:i], r.allocator), false}, true
}

// kdl_write_value writes a value as KDL: quoted when it was a string or
// would not read back as the same bare word.
kdl_write_value :: proc(b: ^strings.Builder, v: Kdl_Value) {
	bare := !v.quoted && len(v.text) > 0
	if bare {
		for i in 0 ..< len(v.text) {
			if !is_bare(v.text[i]) {
				bare = false
				break
			}
		}
	}
	if bare {
		strings.write_string(b, v.text)
		return
	}
	strings.write_byte(b, '"')
	for c in transmute([]u8)v.text {
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\t': strings.write_string(b, `\t`)
		case '\r': strings.write_string(b, `\r`)
		case:
			if c < 0x20 {
				continue
			}
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

// kdl_write_node writes a node on one line, its children inside `{ … }`,
// without a trailing `;`.
kdl_write_node :: proc(b: ^strings.Builder, n: Kdl_Node) {
	kdl_write_value(b, Kdl_Value{n.name, false})
	for a in n.args {
		strings.write_byte(b, ' ')
		kdl_write_value(b, a)
	}
	for p in n.props {
		strings.write_byte(b, ' ')
		kdl_write_value(b, Kdl_Value{p.key, false})
		strings.write_byte(b, '=')
		kdl_write_value(b, p.value)
	}
	if len(n.children) > 0 {
		strings.write_string(b, " { ")
		for c in n.children {
			kdl_write_node(b, c)
			strings.write_string(b, "; ")
		}
		strings.write_byte(b, '}')
	}
}
