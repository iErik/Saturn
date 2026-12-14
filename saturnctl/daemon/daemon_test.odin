package daemon

import "core:sys/linux"
import "core:testing"

@(test)
test_lock_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, lock_path("/run/user/1000/saturnctl.sock", context.temp_allocator), "/run/user/1000/saturnctl.sock.lock")
}

// flock locks belong to the open file description, so a second take_lock in
// the same process stands in for a second Daemon.
@(test)
test_take_lock_is_exclusive :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := "/tmp/saturnctl-daemon-test.lock"
	defer linux.unlink(cstr(path))

	first, err := take_lock(path)
	testing.expect_value(t, err, linux.Errno.NONE)

	_, err2 := take_lock(path)
	testing.expect_value(t, err2, linux.Errno.EWOULDBLOCK)

	linux.close(first)
	again, err3 := take_lock(path)
	testing.expect_value(t, err3, linux.Errno.NONE)
	linux.close(again)
}
