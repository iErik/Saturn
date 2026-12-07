// Package system provides the system-information Service: host details,
// uptime, load, memory and CPU usage, read from /proc and syscalls.
package system

import "core:strconv"
import "core:strings"
import "core:sys/linux"

Host_Info :: struct {
	hostname:       string,
	kernel:         string, // kernel release, e.g. "6.12.1-arch1-1"
	arch:           string, // machine, e.g. "x86_64"
	os_id:          string, // ID from os-release, e.g. "arch"
	os_name:        string, // NAME
	os_pretty_name: string, // PRETTY_NAME
	os_version:     string, // VERSION_ID; "" on rolling releases
}

// Memory sizes are in bytes.
Memory :: struct {
	total:      u64,
	available:  u64,
	used:       u64, // total - available
	free:       u64,
	cached:     u64,
	swap_total: u64,
	swap_free:  u64,
	swap_used:  u64,
}

Cpu :: struct {
	usage_percent: f64, // all cores, over the last sampling interval
	cores:         int,
}

Stats :: struct {
	uptime_seconds: i64,
	load:           [3]f64, // 1, 5 and 15 minute load averages
	cpu:            Cpu,
	memory:         Memory,
}

// Cpu_Sample is the aggregate "cpu" line of /proc/stat, in clock ticks.
Cpu_Sample :: struct {
	total: u64,
	idle:  u64, // idle + iowait
}

// Sampler keeps the previous /proc/stat sample so usage can be computed as a
// delta. Call sample periodically.
Sampler :: struct {
	prev:     Cpu_Sample,
	has_prev: bool,
	usage:    f64,
	cores:    int,
}

read_host :: proc(allocator := context.allocator) -> Host_Info {
	info: Host_Info
	uts: linux.UTS_Name
	if linux.uname(&uts) == .NONE {
		info.hostname = clone_cstr(uts.nodename[:], allocator)
		info.kernel = clone_cstr(uts.release[:], allocator)
		info.arch = clone_cstr(uts.machine[:], allocator)
	}
	buf := make([]u8, 16 * 1024, context.temp_allocator)
	text, ok := read_file("/etc/os-release", buf)
	if !ok {
		text, ok = read_file("/usr/lib/os-release", buf)
	}
	if ok {
		parse_os_release(text, &info, allocator)
	}
	return info
}

// sample reads /proc/stat and updates the CPU usage.
sample :: proc(s: ^Sampler) {
	buf := make([]u8, 64 * 1024, context.temp_allocator)
	text, ok := read_file("/proc/stat", buf)
	if !ok {
		return
	}
	cur, parsed := parse_cpu_sample(text)
	if !parsed {
		return
	}
	s.cores = count_cpus(text)
	if s.has_prev {
		s.usage = cpu_usage(s.prev, cur)
	}
	s.prev = cur
	s.has_prev = true
}

read_stats :: proc(s: ^Sampler) -> Stats {
	stats := Stats{cpu = {usage_percent = s.usage, cores = s.cores}}
	info: linux.Sys_Info
	if linux.sysinfo(&info) == .NONE {
		stats.uptime_seconds = i64(info.uptime)
	}
	buf := make([]u8, 16 * 1024, context.temp_allocator)
	if text, ok := read_file("/proc/loadavg", buf); ok {
		stats.load, _ = parse_loadavg(text)
	}
	if text, ok := read_file("/proc/meminfo", buf); ok {
		stats.memory = parse_meminfo(text)
	}
	return stats
}

// parse_os_release fills the os_* fields from os-release(5) text.
parse_os_release :: proc(text: string, info: ^Host_Info, allocator := context.allocator) {
	it := text
	for line in strings.split_lines_iterator(&it) {
		key, _, value := strings.partition(strings.trim_space(line), "=")
		if key == "" || strings.has_prefix(key, "#") {
			continue
		}
		v := unquote(value)
		switch key {
		case "ID":          info.os_id = strings.clone(v, allocator)
		case "NAME":        info.os_name = strings.clone(v, allocator)
		case "PRETTY_NAME": info.os_pretty_name = strings.clone(v, allocator)
		case "VERSION_ID":  info.os_version = strings.clone(v, allocator)
		}
	}
}

// parse_meminfo reads /proc/meminfo, whose values are in KiB.
parse_meminfo :: proc(text: string) -> Memory {
	m: Memory
	it := text
	for line in strings.split_lines_iterator(&it) {
		key, _, rest := strings.partition(line, ":")
		fields := strings.fields(rest, context.temp_allocator)
		if len(fields) == 0 {
			continue
		}
		kib, ok := strconv.parse_u64(fields[0])
		if !ok {
			continue
		}
		bytes := kib * 1024
		switch key {
		case "MemTotal":     m.total = bytes
		case "MemAvailable": m.available = bytes
		case "MemFree":      m.free = bytes
		case "Cached":       m.cached = bytes
		case "SwapTotal":    m.swap_total = bytes
		case "SwapFree":     m.swap_free = bytes
		}
	}
	if m.total >= m.available {
		m.used = m.total - m.available
	}
	if m.swap_total >= m.swap_free {
		m.swap_used = m.swap_total - m.swap_free
	}
	return m
}

// parse_cpu_sample reads the aggregate "cpu" line of /proc/stat:
// user nice system idle iowait irq softirq steal [guest guest_nice].
// guest time is already counted in user/nice, so it is not added again.
parse_cpu_sample :: proc(text: string) -> (Cpu_Sample, bool) {
	it := text
	for line in strings.split_lines_iterator(&it) {
		if !strings.has_prefix(line, "cpu ") {
			continue
		}
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) < 5 {
			return {}, false
		}
		s: Cpu_Sample
		for f, i in fields[1:min(len(fields), 9)] {
			v, ok := strconv.parse_u64(f)
			if !ok {
				return {}, false
			}
			s.total += v
			if i == 3 || i == 4 { // idle, iowait
				s.idle += v
			}
		}
		return s, true
	}
	return {}, false
}

// cpu_usage is the busy percentage between two samples.
cpu_usage :: proc(prev, cur: Cpu_Sample) -> f64 {
	if cur.total <= prev.total || cur.idle < prev.idle {
		return 0
	}
	total := f64(cur.total - prev.total)
	idle := f64(cur.idle - prev.idle)
	return clamp((total - idle) / total * 100, 0, 100)
}

// count_cpus counts the per-core "cpuN" lines of /proc/stat.
count_cpus :: proc(text: string) -> int {
	n := 0
	it := text
	for line in strings.split_lines_iterator(&it) {
		if len(line) > 3 && strings.has_prefix(line, "cpu") && line[3] >= '0' && line[3] <= '9' {
			n += 1
		}
	}
	return n
}

parse_loadavg :: proc(text: string) -> (load: [3]f64, ok: bool) {
	fields := strings.fields(text, context.temp_allocator)
	if len(fields) < 3 {
		return {}, false
	}
	for i in 0 ..< 3 {
		load[i] = strconv.parse_f64(fields[i]) or_return
	}
	return load, true
}

// read_file reads a whole file into buf. /proc files report a size of zero,
// so this reads until EOF instead of trusting stat.
@(private)
read_file :: proc(path: string, buf: []u8) -> (string, bool) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd, err := linux.open(cpath, {})
	if err != .NONE {
		return "", false
	}
	defer linux.close(fd)
	n := 0
	for n < len(buf) {
		r, rerr := linux.read(fd, buf[n:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE {
			return "", false
		}
		if r == 0 {
			break
		}
		n += r
	}
	return string(buf[:n]), true
}

@(private)
unquote :: proc(s: string) -> string {
	if len(s) >= 2 && (s[0] == '"' || s[0] == '\'') && s[len(s) - 1] == s[0] {
		return s[1:len(s) - 1]
	}
	return s
}

@(private)
clone_cstr :: proc(b: []u8, allocator := context.allocator) -> string {
	n := 0
	for n < len(b) && b[n] != 0 {
		n += 1
	}
	return strings.clone(string(b[:n]), allocator)
}
