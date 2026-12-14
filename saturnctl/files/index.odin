// Package files provides a native in-memory file indexer and search engine
// for saturnctl. A background worker walks the user's home directory into an
// immutable arena-backed Snapshot and registers breadth-first inotify watches
// so filesystem changes trigger debounced refreshes without blocking the
// daemon's epoll loop.
package files

import "base:runtime"
import "core:mem/virtual"
import "core:strings"

File_Kind :: enum {
	File,
	Dir,
	Image,
	Video,
	Audio,
	Code,
	Text,
	Document,
	Archive,
}

kind_name :: proc(k: File_Kind) -> string {
	switch k {
	case .File:     return "file"
	case .Dir:      return "dir"
	case .Image:    return "image"
	case .Video:    return "video"
	case .Audio:    return "audio"
	case .Code:     return "code"
	case .Text:     return "text"
	case .Document: return "document"
	case .Archive:  return "archive"
	}
	return "file"
}

// Entry is one indexed file or directory stored inside a Snapshot's arena.
Entry :: struct {
	path:       string, // absolute path, e.g. "/home/u/Documents/notes.md"
	parent:     string, // slice of path up to parent dir, e.g. "/home/u/Documents"
	name:       string, // basename slice of path, e.g. "notes.md"
	rel_dir:    string, // display parent dir relative to root, e.g. "~/Documents"
	name_lower: string, // ASCII-lowercased basename
	rel_lower:  string, // ASCII-lowercased relative path (no leading slash)
	ext:        string, // ASCII-lowercased extension without '.', "" for dirs/none
	kind:       File_Kind,
	depth:      u16,    // 1 for direct children of root
	mtime:      i64,    // modification time in Unix seconds
	is_dir:     bool,
}

// Snapshot is an immutable, arena-owned file index. Swapping snapshots frees
// the previous arena in O(1) with zero fragmentation.
Snapshot :: struct {
	allocator:  runtime.Allocator,
	arena:      virtual.Arena,
	root:       string,
	entries:    []Entry,
	watches:    int,
	truncated:  bool,
	indexed_at: i64, // Unix seconds when the snapshot finished
	build_ms:   i64, // wall-clock milliseconds spent building this snapshot
}

// Search_Result is the JSON-ready item returned by files.search.
Search_Result :: struct {
	path:   string,
	name:   string,
	dir:    string,
	parent: string,
	kind:   string,
	is_dir: bool,
	mtime:  i64,
}

// Search_Response is the JSON-ready payload returned by files.search.
Search_Response :: struct {
	ready:    bool,
	indexing: bool,
	total:    int,
	results:  []Search_Result,
}

// Status is the JSON-ready payload returned by files.status.
Status :: struct {
	ready:      bool,
	indexing:   bool,
	root:       string,
	count:      int,
	watches:    int,
	truncated:  bool,
	indexed_at: i64,
	build_ms:   i64,
}

destroy_snapshot :: proc(s: ^Snapshot) {
	if s == nil {
		return
	}
	alloc := s.allocator
	virtual.arena_destroy(&s.arena)
	free(s, alloc)
}

classify_kind :: proc(is_dir: bool, ext_lower: string) -> File_Kind {
	if is_dir {
		return .Dir
	}
	switch ext_lower {
	case "png", "jpg", "jpeg", "webp", "gif", "svg", "bmp", "tif", "tiff", "avif", "ico", "heic", "heif", "jxl", "psd", "kra", "xcf":
		return .Image
	case "mp4", "mkv", "webm", "mov", "avi", "flv", "wmv", "m4v", "ogv":
		return .Video
	case "mp3", "flac", "wav", "ogg", "opus", "m4a", "aac", "wma", "aiff":
		return .Audio
	case "odin", "luau", "lua", "qml", "plm", "py", "rs", "go", "c", "h", "cc", "cpp", "cxx", "hpp",
	     "js", "mjs", "cjs", "ts", "tsx", "jsx", "nix", "sh", "bash", "zsh", "fish",
	     "wgsl", "glsl", "vert", "frag", "hlsl", "slang",
	     "html", "htm", "css", "scss", "json", "jsonc", "toml", "yaml", "yml", "xml", "kdl", "sql",
	     "java", "kt", "kts", "zig", "rb", "php", "swift", "cs", "makefile", "cmake", "conf", "ini":
		return .Code
	case "md", "markdown", "txt", "rst", "org", "log", "csv", "tsv", "rtf", "tex":
		return .Text
	case "pdf", "doc", "docx", "odt", "epub", "xls", "xlsx", "ods", "ppt", "pptx", "odp":
		return .Document
	case "zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "pin", "deb", "rpm", "appimage":
		return .Archive
	}
	return .File
}

// extract_ext_lower returns the lowercased file extension (without '.'), or "".
// Hidden files with a single leading dot (".bashrc") have no extension.
extract_ext_lower :: proc(name_lower: string) -> string {
	dot := strings.last_index_byte(name_lower, '.')
	if dot <= 0 || dot == len(name_lower) - 1 {
		return ""
	}
	return name_lower[dot + 1:]
}

// ascii_lower_clone returns an ASCII-lowercased copy of s allocated from allocator.
// Non-ASCII UTF-8 bytes are copied untouched.
ascii_lower_clone :: proc(s: string, allocator := context.allocator) -> string {
	buf := make([]u8, len(s), allocator)
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		buf[i] = c
	}
	return string(buf)
}

// format_display_dir turns an absolute parent directory under root into a
// compact human-readable form ("~" or "~/Documents/Code").
format_display_dir :: proc(abs_parent, root: string, allocator := context.allocator) -> string {
	if abs_parent == root {
		return strings.clone("~", allocator)
	}
	if strings.has_prefix(abs_parent, root) && len(abs_parent) > len(root) && abs_parent[len(root)] == '/' {
		return strings.concatenate({"~", abs_parent[len(root):]}, allocator)
	}
	return strings.clone(abs_parent, allocator)
}
