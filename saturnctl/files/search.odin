package files

import "core:strings"

DEFAULT_SEARCH_LIMIT :: 20
MAX_SEARCH_LIMIT     :: 100

Search_Options :: struct {
	limit:     int,
	dirs_only: bool,
	now_sec:   i64, // Unix seconds for recency boost; 0 uses realtime_sec()
}

@(private)
Scored :: struct {
	idx:   int,
	score: int,
	mtime: i64,
}

// search_snapshot scans snap for entries matching query and returns up to
// opts.limit results ordered by relevance, recency, and path.
search_snapshot :: proc(
	snap: ^Snapshot,
	query: string,
	opts: Search_Options,
	allocator := context.allocator,
) -> []Search_Result {
	if snap == nil || len(snap.entries) == 0 {
		return nil
	}

	limit := opts.limit
	if limit <= 0 {
		limit = DEFAULT_SEARCH_LIMIT
	}
	if limit > MAX_SEARCH_LIMIT {
		limit = MAX_SEARCH_LIMIT
	}

	now_sec := opts.now_sec if opts.now_sec > 0 else realtime_sec()
	trimmed := strings.trim_space(query)
	q_lower := ascii_lower_clone(trimmed, context.temp_allocator)
	tokens := split_tokens(q_lower, context.temp_allocator)

	top := make([dynamic]Scored, 0, limit + 1, context.temp_allocator)

	if len(tokens) == 0 {
		// Empty query: surface shallow top-level folders and recently modified
		// files so opening the Files tab is immediately useful.
		for &e, i in snap.entries {
			if opts.dirs_only && !e.is_dir {
				continue
			}
			if e.depth > 2 {
				continue
			}
			score := 0
			if e.depth == 1 && e.is_dir {
				score += 300
			} else if e.depth == 1 {
				score += 200
			} else {
				score += 100
			}
			score += recency_bonus(e.mtime, now_sec) * 2
			insert_top(&top, limit, Scored{idx = i, score = score, mtime = e.mtime}, snap.entries)
		}
	} else {
		has_slash := strings.index_byte(q_lower, '/') >= 0
		for &e, i in snap.entries {
			if opts.dirs_only && !e.is_dir {
				continue
			}
			score, matched := score_entry(&e, q_lower, tokens, has_slash, now_sec)
			if !matched {
				continue
			}
			insert_top(&top, limit, Scored{idx = i, score = score, mtime = e.mtime}, snap.entries)
		}
	}

	if len(top) == 0 {
		return nil
	}

	results := make([]Search_Result, len(top), allocator)
	for hit, i in top {
		e := &snap.entries[hit.idx]
		results[i] = Search_Result{
			path   = e.path,
			name   = e.name,
			dir    = e.rel_dir,
			parent = e.parent,
			kind   = kind_name(e.kind),
			is_dir = e.is_dir,
			mtime  = e.mtime,
		}
	}
	return results
}

@(private)
score_entry :: proc(
	e: ^Entry,
	q_lower: string,
	tokens: []string,
	has_slash: bool,
	now_sec: i64,
) -> (score: int, matched: bool) {
	if len(tokens) == 1 && !has_slash {
		s, ok := score_single_token(e, tokens[0])
		if !ok {
			return 0, false
		}
		score = s
	} else {
		total := 0
		last_idx := len(tokens) - 1
		for tok, ti in tokens {
			ts := 0
			ok := false
			if strings.index_byte(tok, '/') >= 0 {
				ts, ok = score_path_token(e.rel_lower, tok)
			} else {
				ts, ok = score_single_token(e, tok)
			}
			if !ok {
				return 0, false
			}
			// Give extra weight when the final token matches the filename itself
			// (e.g. "saturn main" -> Saturn/.../main.odin).
			if ti == last_idx && strings.contains(e.name_lower, tok) {
				ts += 180
			}
			total += ts
		}
		score = total / len(tokens) + min(len(tokens) - 1, 3) * 40
	}

	// Smooth tie-breakers: shallow depth, recency, concise basename.
	depth_bonus := max(0, 60 - int(e.depth) * 7)
	short_bonus := max(0, 30 - len(e.name) / 2)
	score += depth_bonus + short_bonus + recency_bonus(e.mtime, now_sec)
	return score, true
}

@(private)
score_single_token :: proc(e: ^Entry, tok: string) -> (int, bool) {
	name := e.name_lower

	// 1. Exact filename match.
	if name == tok {
		return 1200 + (20 if e.is_dir else 0), true
	}

	// 2. Exact stem match (e.g. "notes" matches "notes.md").
	if !e.is_dir && len(e.ext) > 0 && len(name) == len(tok) + 1 + len(e.ext) {
		if strings.has_prefix(name, tok) && name[len(tok)] == '.' {
			return 1080, true
		}
	}

	// 3. Filename prefix match.
	if strings.has_prefix(name, tok) {
		return 880 + (15 if e.is_dir else 0), true
	}

	// 4. Contiguous substring match inside basename (word-boundary boosted).
	if pos := strings.index(name, tok); pos >= 0 {
		if is_word_boundary(e.name, pos) {
			return 680 - min(pos * 4, 80), true
		}
		return 460 - min(pos * 3, 90), true
	}

	// 5. Exact extension match (e.g. "pdf", "odin", "png").
	if !e.is_dir && e.ext != "" && e.ext == tok {
		return 340, true
	}

	// 6. Fuzzy subsequence match in basename (queries >= 2 chars).
	if len(tok) >= 2 {
		if fscore, ok := fuzzy_match_basename(e.name, name, tok); ok {
			return fscore, true
		}
	}

	// 7. Parent/relative path match.
	if pos := strings.index(e.rel_lower, tok); pos >= 0 {
		if pos == 0 || is_sep(e.rel_lower[pos - 1]) {
			return 240, true
		}
		return 150, true
	}

	return 0, false
}

@(private)
score_path_token :: proc(rel_lower, tok: string) -> (int, bool) {
	// Strip optional leading "~/" or "/".
	needle := tok
	if strings.has_prefix(needle, "~/") {
		needle = needle[2:]
	} else if strings.has_prefix(needle, "/") {
		needle = needle[1:]
	}
	if needle == "" {
		return 100, true
	}
	if rel_lower == needle {
		return 1150, true
	}
	if strings.has_prefix(rel_lower, needle) {
		return 820, true
	}
	if pos := strings.index(rel_lower, needle); pos >= 0 {
		if pos == 0 || rel_lower[pos - 1] == '/' {
			return 640, true
		}
		return 440, true
	}
	// Segment-wise ordered match for partial path queries like "sat/main".
	segs := strings.split(needle, "/", context.temp_allocator)
	cursor := 0
	for seg in segs {
		if seg == "" {
			continue
		}
		idx := strings.index(rel_lower[cursor:], seg)
		if idx < 0 {
			return 0, false
		}
		cursor += idx + len(seg)
	}
	return 320, true
}

// fuzzy_match_basename checks whether every byte of tok appears in order in
// name_lower, rewarding consecutive runs and word/camelCase boundaries.
@(private)
fuzzy_match_basename :: proc(orig_name, name_lower, tok: string) -> (int, bool) {
	if len(tok) > len(name_lower) {
		return 0, false
	}
	ti := 0
	prev := -2
	consec := 0
	score := 200
	for ni := 0; ni < len(name_lower) && ti < len(tok); ni += 1 {
		if name_lower[ni] != tok[ti] {
			continue
		}
		if ni == prev + 1 {
			consec += 1
			score += 22 + consec * 6
		} else {
			consec = 0
			if prev >= 0 {
				gap := ni - prev - 1
				score -= min(gap * 4, 24)
			}
		}
		if ni == 0 || is_word_boundary(orig_name, ni) {
			score += 28
		}
		prev = ni
		ti += 1
	}
	if ti < len(tok) {
		return 0, false
	}
	return clamp(score, 160, 420), true
}

@(private)
is_word_boundary :: proc(orig: string, pos: int) -> bool {
	if pos <= 0 || pos >= len(orig) {
		return pos == 0
	}
	prev := orig[pos - 1]
	cur := orig[pos]
	if is_sep(prev) {
		return true
	}
	// camelCase transition: lower -> upper
	if prev >= 'a' && prev <= 'z' && cur >= 'A' && cur <= 'Z' {
		return true
	}
	return false
}

@(private)
is_sep :: proc(c: u8) -> bool {
	return c == '/' || c == '-' || c == '_' || c == '.' || c == ' '
}

@(private)
recency_bonus :: proc(mtime, now_sec: i64) -> int {
	if mtime <= 0 || now_sec <= 0 || mtime > now_sec + 3600 {
		return 0
	}
	age := now_sec - mtime
	if age < 24 * 3600 {
		return 45
	}
	if age < 7 * 24 * 3600 {
		return 25
	}
	if age < 30 * 24 * 3600 {
		return 10
	}
	return 0
}

@(private)
split_tokens :: proc(s: string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	i := 0
	for i < len(s) {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i >= len(s) {
			break
		}
		start := i
		for i < len(s) && s[i] != ' ' && s[i] != '\t' {
			i += 1
		}
		append(&out, s[start:i])
	}
	return out[:]
}

@(private)
better_hit :: proc(a, b: Scored, entries: []Entry) -> bool {
	if a.score != b.score {
		return a.score > b.score
	}
	if a.mtime != b.mtime {
		return a.mtime > b.mtime
	}
	return entries[a.idx].path < entries[b.idx].path
}

@(private)
insert_top :: proc(top: ^[dynamic]Scored, limit: int, cand: Scored, entries: []Entry) {
	n := len(top)
	if n == limit && !better_hit(cand, top[n - 1], entries) {
		return
	}
	pos := n
	for pos > 0 && better_hit(cand, top[pos - 1], entries) {
		pos -= 1
	}
	if n < limit {
		append(top, cand)
		for j := n; j > pos; j -= 1 {
			top[j] = top[j - 1]
		}
		top[pos] = cand
	} else {
		for j := n - 1; j > pos; j -= 1 {
			top[j] = top[j - 1]
		}
		top[pos] = cand
	}
}
