package system

import "core:math"
import "core:testing"

@(test)
test_parse_os_release :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)

	text := `NAME="Arch Linux"
PRETTY_NAME="Arch Linux"
# a comment
ID=arch
BUILD_ID=rolling
`
	info: Host_Info
	parse_os_release(text, &info)
	testing.expect_value(t, info.os_name, "Arch Linux")
	testing.expect_value(t, info.os_pretty_name, "Arch Linux")
	testing.expect_value(t, info.os_id, "arch")
	testing.expect_value(t, info.os_version, "")

	info2: Host_Info
	parse_os_release("ID='debian'\nVERSION_ID=\"12\"\n", &info2)
	testing.expect_value(t, info2.os_id, "debian")
	testing.expect_value(t, info2.os_version, "12")
}

@(test)
test_parse_meminfo :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	text := `MemTotal:       32000000 kB
MemFree:         1000000 kB
MemAvailable:   20000000 kB
Buffers:          500000 kB
Cached:          9000000 kB
SwapCached:            0 kB
SwapTotal:       8000000 kB
SwapFree:        6000000 kB
HugePages_Total:       0
`
	m := parse_meminfo(text)
	testing.expect_value(t, m.total, 32000000 * 1024)
	testing.expect_value(t, m.available, 20000000 * 1024)
	testing.expect_value(t, m.used, 12000000 * 1024)
	testing.expect_value(t, m.free, 1000000 * 1024)
	testing.expect_value(t, m.cached, 9000000 * 1024)
	testing.expect_value(t, m.swap_total, 8000000 * 1024)
	testing.expect_value(t, m.swap_used, 2000000 * 1024)
}

@(test)
test_cpu_sampling :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	first := `cpu  100 0 100 700 100 0 0 0 0 0
cpu0 50 0 50 350 50 0 0 0 0 0
cpu1 50 0 50 350 50 0 0 0 0 0
intr 12345
`
	second := `cpu  250 0 150 1000 100 0 0 0 0 0
cpu0 125 0 75 500 50 0 0 0 0 0
cpu1 125 0 75 500 50 0 0 0 0 0
`
	a, ok_a := parse_cpu_sample(first)
	b, ok_b := parse_cpu_sample(second)
	testing.expect(t, ok_a && ok_b)
	testing.expect_value(t, a.total, 1000)
	testing.expect_value(t, a.idle, 800)
	testing.expect_value(t, b.total, 1500)
	testing.expect_value(t, b.idle, 1100)
	// 500 ticks passed, 300 of them idle: 40% busy.
	testing.expect(t, math.abs(cpu_usage(a, b) - 40) < 1e-9)
	testing.expect_value(t, cpu_usage(b, a), 0)
	testing.expect_value(t, count_cpus(first), 2)

	_, bad := parse_cpu_sample("intr 1\n")
	testing.expect(t, !bad)
}

@(test)
test_parse_loadavg :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	load, ok := parse_loadavg("0.52 0.58 0.59 2/1234 56789\n")
	testing.expect(t, ok)
	testing.expect_value(t, load, [3]f64{0.52, 0.58, 0.59})

	_, bad := parse_loadavg("garbage")
	testing.expect(t, !bad)
}
